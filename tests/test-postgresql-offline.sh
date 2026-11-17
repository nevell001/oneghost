#!/usr/bin/env bash
# ===========================================================================
# tests/test-postgresql-offline.sh —— PostgreSQL：配置 / 安装 / 备份 / 卸载
# ---------------------------------------------------------------------------
# 不联网、不需要 root、不写系统目录：
#   * STATE_DIR / WS_LOG / WS_BACKUP_DIR / POSTGRESQL_PHP_ETC 全指向 mktemp；
#   * 包管理器、服务启停、SQL、版本与端口探测全部打桩；
#   * 不执行真实 pg_ctlcluster / psql / pg_dumpall。
# 覆盖：
#   1) 配置默认值与组件注册；
#   2) 配置校验：只允许回环 / 端口 / unit / 包名；
#   3) dry-run 零写入；
#   4) 新装：装包 → 初始化 → 启服务 → ALTER SYSTEM → 重启 → 校验 → 状态；
#   5) 幂等：重跑不重复装包；
#   6) 既有安装：只确保服务运行，不接管、不写配置；
#   7) 端口冲突拒绝 / PostgreSQL 自己占用允许；
#   8) 启动失败保留可追踪状态；
#   9) PHP pdo_pgsql 自动补装并记录；
#  10) pg_dumpall 备份与未就绪失败；
#  11) 卸载：只停托管服务、卸本脚本包、数据默认保留、--purge-data 才删；
#  12) CLI / 健康 / 升级 / 备份 / 补全 / 配置 / 卸载接线。
#
# 用法：bash tests/test-postgresql-offline.sh
# ===========================================================================
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-postgresql.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${2:-} == "${3:-}" ]]; then ok "$1"; else bad "$1（期望：${3:-}，实际：${2:-}）"; fi; }
has() { if grep -qF -- "$2" <<<"${3:-}"; then ok "$1"; else bad "$1（输出里没有：$2）"; fi; }
hasnt() { if grep -qF -- "$2" <<<"${3:-}"; then bad "$1（不应出现：$2）"; else ok "$1"; fi; }
yes_path() { if [[ -e $2 ]]; then ok "$1"; else bad "$1（不存在：$2）"; fi; }
no_path()  { if [[ -e $2 ]]; then bad "$1（不应存在：$2）"; else ok "$1"; fi; }

# shellcheck source=/dev/null
. "$ROOT/lib/common.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/components.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/postgresql.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/uninstall.sh"
# shellcheck source=/dev/null
. "$ROOT/config/versions.conf"

echo '== 0) config/versions.conf =='
eq 'Debian 默认软件包' "$POSTGRESQL_PKG_DEBIAN" 'postgresql'
eq 'RHEL 默认软件包' "$POSTGRESQL_PKG_RHEL" 'postgresql-server'
eq '默认 unit' "$POSTGRESQL_UNIT" 'postgresql'
eq '默认只监听回环' "$POSTGRESQL_BIND_ADDRESS" '127.0.0.1'
eq '默认端口 5432' "$POSTGRESQL_PORT" '5432'
has "$PHP_EXT_CHOICES" 'pgsql' 'PHP 扩展清单包含 pgsql'

# ===========================================================================
# 隔离环境
# ===========================================================================
export STATE_DIR="$TMP/state"
export WS_LOG="$TMP/webstack.log"
export WS_BACKUP_DIR="$TMP/backup"
export POSTGRESQL_PHP_ETC="$TMP/php"
export PG_DUMP_ARGS_LOG="$TMP/dump.args"
mkdir -p "$TMP/bin" "$STATE_DIR/state" "$WS_BACKUP_DIR" "$TMP/pgdata" "$POSTGRESQL_PHP_ETC"
: >"$WS_LOG"
DRY_RUN=0
WS_QUIET=0
LOG_LEVEL=INFO
OS_FAMILY=debian
declare -A OPT=()
opt() { printf '%s' "${OPT[$1]-${2-}}"; }

PKG_FLAG=$TMP/pkg-installed
PRESENT_FLAG=$TMP/present
READY_FLAG=$TMP/ready
PKG_LOG=$TMP/pkg.log
SVC_LOG=$TMP/svc.log
SQL_LOG=$TMP/sql.log
PORT_OWNER=''
START_RC=0
START_READY=1
INSTALL_RC=0
READY_PORTS=''
: >"$PKG_LOG"; : >"$SVC_LOG"; : >"$SQL_LOG"

# 释放测试对命令的依赖，避免调用到宿主真实环境。
postgresql_present() { [[ -f $PRESENT_FLAG ]]; }
postgresql_ready() {
    [[ -f $READY_FLAG ]] || return 1
    [[ -z ${READY_PORTS:-} ]] && return 0
    [[ " $READY_PORTS " == *" ${1:-$POSTGRESQL_PORT} "* ]]
}
postgresql_wait_ready() { postgresql_ready "${2:-}"; }
postgresql_data_dir() { printf '%s' "$TMP/pgdata"; }
postgresql_clusters() { return 1; }
postgresql_installed_version() { printf '17.4'; }
postgresql_psql() {
    local sql=${1:-}
    printf '%s\n' "$sql" >>"$SQL_LOG"
    case $sql in
        'SHOW listen_addresses;') printf '%s\n' "${POSTGRESQL_BIND_ADDRESS:-127.0.0.1}" ;;
        'SHOW port;') printf '%s\n' "${POSTGRESQL_PORT:-5432}" ;;
    esac
    return 0
}
postgresql_dump_bin() { printf '%s' "$TMP/bin/pg_dumpall"; }
runuser() {
    # runuser -u <user> -- <cmd...>
    shift 3
    "$@"
}
pg_createcluster() {
    printf 'createcluster %s\n' "$*" >>"$TMP/cluster.log"
    : >"$TMP/pgdata/PG_VERSION"
    return 0
}
pg_ctlcluster() {
    printf 'ctlcluster %s\n' "$*" >>"$TMP/cluster.log"
    : >"$READY_FLAG"
    return 0
}
service() {
    printf 'service %s\n' "$*" >>"$SVC_LOG"
    [[ ${1:-} == postgresql && ${2:-} == restart && $START_RC -eq 0 ]] && : >"$READY_FLAG"
    return "$START_RC"
}
service_start_soft() {
    printf 'start %s\n' "$1" >>"$SVC_LOG"
    (( START_RC == 0 && START_READY )) && : >"$READY_FLAG"
    return "$START_RC"
}
has_systemd() { return 1; }
ws_port_owner() {
    [[ -n ${PORT_OWNER:-} ]] || return 1
    printf '%s' "$PORT_OWNER"
}
pkg_available() { return 0; }
apt_update_once() { return 0; }
pkg_installed() { [[ ${1:-} == postgresql && -f $PKG_FLAG ]]; }
pkg_install() {
    printf 'install %s\n' "$*" >>"$PKG_LOG"
    (( INSTALL_RC == 0 )) || return "$INSTALL_RC"
    : >"$PKG_FLAG"
    : >"$PRESENT_FLAG"
    cat >"$TMP/bin/postgres" <<'EOF'
#!/bin/sh
echo 'postgres (PostgreSQL) 17.4'
EOF
    chmod +x "$TMP/bin/postgres"
    return 0
}
php_install_soft() {
    printf 'php-install %s\n' "$*" >>"$TMP/php.log"
    return 0
}
pkg_available() { return 0; }

cat >"$TMP/bin/pg_dumpall" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$PG_DUMP_ARGS_LOG"
echo '-- pg_dumpall test'
echo 'DROP ROLE IF EXISTS postgres;'
echo 'CREATE ROLE postgres;'
echo 'ALTER ROLE postgres WITH SUPERUSER;'
echo 'CREATE ROLE demo;'
EOF
chmod +x "$TMP/bin/pg_dumpall"

reset_pg() {
    rm -f "$PKG_FLAG" "$PRESENT_FLAG" "$READY_FLAG"
    rm -rf "$STATE_DIR/state" "$TMP/pgdata" "$TMP/php" "$WS_BACKUP_DIR"
    mkdir -p "$STATE_DIR/state" "$TMP/pgdata" "$TMP/php" "$WS_BACKUP_DIR"
    : >"$PKG_LOG"; : >"$SVC_LOG"; : >"$SQL_LOG"; : >"$TMP/php.log"; : >"$TMP/cluster.log"
    : >"$TMP/psql.log"
    : >"$PG_DUMP_ARGS_LOG"
    PORT_OWNER=''; START_RC=0; START_READY=1; INSTALL_RC=0; DRY_RUN=0
    READY_PORTS=''
    POSTGRESQL_BIND_ADDRESS=127.0.0.1
    POSTGRESQL_PORT=5432
    POSTGRESQL_UNIT=postgresql
}

echo '== 1) 组件注册 =='
reset_pg
postgresql_register_components
eq '注册了 postgresql' "$(component_exists postgresql && printf yes)" 'yes'
eq '组件类型 db' "$(component_kind postgresql)" 'db'
eq '安装函数' "${COMP_INSTALL_FN[postgresql]}" 'postgresql_install'
eq '无版本选项' "$(component_version_opt postgresql)" ''

echo '== 2) 配置校验 =='
eq '默认配置通过' "$(postgresql_validate_config >/dev/null 2>&1; printf '%s' $?)" '0'
POSTGRESQL_BIND_ADDRESS=0.0.0.0
out=$(postgresql_validate_config 2>&1); rc=$?
eq '拒绝 0.0.0.0' "$rc" '1'
has '提示只允许回环' '必须是回环地址' "$out"
POSTGRESQL_BIND_ADDRESS=127.0.0.1
POSTGRESQL_PORT=70000
eq '拒绝非法端口' "$(postgresql_validate_config >/dev/null 2>&1; printf '%s' $?)" '1'
POSTGRESQL_PORT=5432
POSTGRESQL_UNIT='bad unit'
eq '拒绝非法 unit' "$(postgresql_validate_config >/dev/null 2>&1; printf '%s' $?)" '1'
POSTGRESQL_UNIT=postgresql
POSTGRESQL_PKG_DEBIAN='bad/pkg'
eq '拒绝非法包名' "$(postgresql_validate_config >/dev/null 2>&1; printf '%s' $?)" '1'
POSTGRESQL_PKG_DEBIAN=postgresql

echo '== 2b) 实际端口与 Debian meta unit =='
POSTGRESQL_PORT=5439
: >"$READY_FLAG"
READY_PORTS='5439'
postgresql_clusters() { printf '17|main|5432|online|postgres|%s\n' "$TMP/pgdata"; }
eq 'ALTER SYSTEM 后优先实际监听的配置端口（pg_lsclusters 仍显示旧端口）' "$(postgresql_running_port)" '5439'
READY_PORTS='5433'
printf '5433\n' >"$STATE_DIR/state/postgresql-port"
eq '配置端口未监听时用状态记录端口' "$(postgresql_running_port)" '5433'
rm -f "$STATE_DIR/state/postgresql-port"
READY_PORTS='5432'
eq '状态端口缺失时用集群实际监听端口' "$(postgresql_running_port)" '5432'
READY_PORTS=''
rm -f "$READY_FLAG"
eq '全部不可达时回退配置端口' "$(postgresql_running_port)" '5439'
postgresql_clusters() { return 1; }
POSTGRESQL_PORT=5432
reset_pg
START_READY=0
postgresql_clusters() { printf '17|main|5433|down|postgres|%s\n' "$TMP/pgdata"; }
postgresql_start 1 >/dev/null 2>&1; rc=$?
eq 'meta unit 未拉起集群时返回成功' "$rc" '0'
has '回退逐集群启动' 'ctlcluster 17 main start' "$(cat "$TMP/cluster.log")"
postgresql_clusters() { return 1; }

echo '== 3) 状态在未安装 / 已安装时的表达 =='
eq '未安装状态' "$(postgresql_status_line)" '未安装'
: >"$PRESENT_FLAG"; : >"$READY_FLAG"
out=$(postgresql_status_line)
has '已安装显示版本' '17.4' "$out"
has '运行中' '运行中' "$out"
has '非托管标注' '非本脚本托管' "$out"
has '报告含监听' '127.0.0.1:5432' "$(postgresql_report_lines)"
has '报告含 pg_hba 说明' 'pg_hba.conf' "$(postgresql_report_lines)"
rm -f "$PRESENT_FLAG" "$READY_FLAG"

echo '== 4) dry-run：零写入 =='
reset_pg
DRY_RUN=1
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq 'dry-run 返回 0' "$rc" '0'
has '提示将安装软件包' '[dry-run] 将安装软件包 postgresql' "$out"
has '提示 ALTER SYSTEM' 'ALTER SYSTEM' "$out"
no_path 'dry-run 不装包' "$PKG_FLAG"
no_path 'dry-run 不写 SQL' "$STATE_DIR/state/postgresql-settings"
DRY_RUN=0

echo '== 5) 新装：包 → 初始化 → 启动 → ALTER SYSTEM → 重启 → 校验 =='
reset_pg
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '安装返回 0' "$rc" '0'
has '安装软件包' 'install postgresql' "$(cat "$PKG_LOG")"
has '启动服务' 'start postgresql' "$(cat "$SVC_LOG")"
has '写入 listen_addresses' "ALTER SYSTEM SET listen_addresses = '127.0.0.1';" "$(cat "$SQL_LOG")"
has '写入 port' 'ALTER SYSTEM SET port = 5432;' "$(cat "$SQL_LOG")"
eq '记录软件包归属' "$(state_get postgresql-pkg)" 'postgresql'
eq '记录版本' "$(state_get postgresql-version)" '17.4'
eq '记录监听设置' "$(state_get postgresql-settings)" 'listen_addresses,port'
eq '记录数据目录' "$(state_get postgresql-datadir)" "$TMP/pgdata"
has '完成提示' '已就绪' "$out"
eq '托管状态' "$(postgresql_managed && printf yes)" 'yes'

echo '== 6) 幂等：第二次安装不重复装包 =='
: >"$PKG_LOG"
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '重跑返回 0' "$rc" '0'
eq '未重复装包' "$(grep -c '^install' "$PKG_LOG")" '0'
has '重跑仍写配置' 'ALTER SYSTEM' "$(cat "$SQL_LOG")"

echo '== 7) 既有安装：不接管、不写配置 =='
reset_pg
: >"$PRESENT_FLAG"; : >"$READY_FLAG"
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '沿用安装返回 0' "$rc" '0'
has '提示沿用' '沿用现有服务与配置' "$out"
has '提示不改配置' '不修改 postgresql.conf / pg_hba.conf' "$out"
eq '未装包' "$(grep -c '^install' "$PKG_LOG" || true)" '0'
eq '未写 SQL' "$(wc -l <"$SQL_LOG" | tr -d ' ')" '0'
no_path '不创建归属状态' "$STATE_DIR/state/postgresql-pkg"
eq '状态标注非托管' "$(postgresql_managed || printf no)" 'no'

echo '== 8) 端口冲突 =='
reset_pg
PORT_OWNER='123|/usr/sbin/nginx|nginx'
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '冲突返回 1' "$rc" '1'
has '提示端口占用' '已被占用' "$out"
no_path '冲突不装包' "$PKG_FLAG"

echo '== 9) PostgreSQL 自己占用允许 =='
reset_pg
PORT_OWNER='123|/usr/lib/postgresql/17/bin/postgres|postgres'
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '自身占用返回 0' "$rc" '0'
has '继续安装' '已就绪' "$out"

echo '== 10) 启动失败保留可追踪状态 =='
reset_pg
START_RC=1
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '启动失败返回 1' "$rc" '1'
has '提示查看 journalctl' 'journalctl -u postgresql' "$out"
yes_path '包状态保留（可卸载）' "$STATE_DIR/state/postgresql-pkg"
no_path '未写版本状态' "$STATE_DIR/state/postgresql-version"

echo '== 11) PHP pdo_pgsql 自动补装 =='
reset_pg
mkdir -p "$POSTGRESQL_PHP_ETC/8.4/fpm"
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '安装返回 0' "$rc" '0'
has '安装 php8.4-pgsql' 'php-install php8.4-pgsql' "$(cat "$TMP/php.log")"
eq '记录扩展包' "$(state_get postgresql-php-pkgs)" 'php8.4-pgsql'

echo '== 12) pg_dumpall 备份 =='
reset_pg
: >"$PRESENT_FLAG"; : >"$READY_FLAG"
postgresql_backup_dump "$TMP/pgbackup" '测试备份' >"$TMP/backup.out" 2>&1; rc=$?
out=$(cat "$TMP/backup.out")
eq '备份返回 0' "$rc" '0'
[[ -n ${PG_BACKUP_LAST_FILE:-} && -s ${PG_BACKUP_LAST_FILE:-} ]] && ok '生成非空备份' || bad '未生成备份'
has '输出文件路径' '测试备份已生成' "$out"
gzip -dc "${PG_BACKUP_LAST_FILE:-/dev/null}" 2>/dev/null | grep -q 'pg_dumpall test' && ok '备份内容正确' || bad '备份内容不正确'
dump_text=$(gzip -dc "${PG_BACKUP_LAST_FILE:-/dev/null}" 2>/dev/null || true)
hasnt '过滤 bootstrap 角色的 DROP' 'DROP ROLE IF EXISTS postgres;' "$dump_text"
hasnt '过滤 bootstrap 角色的 CREATE' 'CREATE ROLE postgres;' "$dump_text"
has '保留其它角色' 'CREATE ROLE demo;' "$dump_text"
dump_args=$(cat "$PG_DUMP_ARGS_LOG" 2>/dev/null || true)
has '排除 template0' '--exclude-database=template0' "$dump_args"
has '排除 template1' '--exclude-database=template1' "$dump_args"
eq '备份权限 600' "$(stat -c %a "${PG_BACKUP_LAST_FILE:-/dev/null}")" '600'
rm -f "$READY_FLAG"
postgresql_backup_dump "$TMP/pgbackup" '测试备份' >"$TMP/backup2.out" 2>&1; rc=$?
out=$(cat "$TMP/backup2.out")
eq '未就绪返回 1' "$rc" '1'
has '提示未就绪' '未就绪' "$out"

echo '== 12b) 恢复前断开活跃连接 =='
reset_pg
: >"$PRESENT_FLAG"; : >"$READY_FLAG"
printf 'SELECT 1;\n' | gzip -c >"$TMP/restore.sql.gz"
psql() {
    printf 'psql %s\n' "$*" >>"$TMP/psql.log"
    cat >/dev/null
    return 0
}
postgresql_restore_file "$TMP/restore.sql.gz" >"$TMP/restore.out" 2>&1; rc=$?
out=$(cat "$TMP/restore.out")
eq '恢复返回 0' "$rc" '0'
has '恢复前终止用户库连接' 'pg_terminate_backend' "$(cat "$SQL_LOG")"
has '保留 postgres 与模板库' "datname NOT IN ('postgres', 'template0', 'template1')" "$(cat "$SQL_LOG")"
has '按实际端口导入' '-p 5432' "$(cat "$TMP/psql.log")"
has '输出导入提示' '导入 PostgreSQL 备份' "$out"

echo '== 13) 卸载范围：默认保留数据 =='
reset_pg
: >"$PRESENT_FLAG"; : >"$READY_FLAG"
: >"$TMP/pgdata/PG_VERSION"
state_set postgresql-pkg postgresql
state_set postgresql-version 17.4
state_set postgresql-datadir "$TMP/pgdata"
state_set postgresql-php-pkgs 'php8.4-pgsql'
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'
UN_KEEP_PKGS=0; UN_PURGE_DATA=0
un_plan_postgresql
items=$(printf '%s\n' "${UN_ITEMS[@]}")
has '卸载 unit' 'unit|postgresql|postgresql|' "$items"
has '卸载软件包' 'pkg|postgresql|postgresql|' "$items"
has '卸载 PHP 扩展' 'pkg|postgresql|php8.4-pgsql|' "$items"
keeps=$(printf '%s\n' "${UN_KEEP[@]}")
has '保留数据目录' '默认保留' "$keeps"
has '保留发行版配置' 'pg_hba.conf' "$keeps"
has '状态进入清理清单' "$(printf '%s\n' "${UN_STATES[@]}")" 'postgresql-pkg'
eq '无 wipedir' "$(grep -c '^wipedir|' <<<"$items" || true)" '0'

echo '== 14) --purge-data 且确认归本脚本时才删 =='
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'
UN_KEEP_PKGS=0; UN_PURGE_DATA=1
un_plan_postgresql
items=$(printf '%s\n' "${UN_ITEMS[@]}")
has 'purge 生成 wipedir' "wipedir|postgresql|$TMP/pgdata|" "$items"

echo '== 15) 既有非托管安装：不卸包、不删数据 =='
reset_pg
: >"$PRESENT_FLAG"; : >"$READY_FLAG"
: >"$TMP/pgdata/PG_VERSION"
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'
UN_KEEP_PKGS=0; UN_PURGE_DATA=1
un_plan_postgresql
items=$(printf '%s\n' "${UN_ITEMS[@]}")
keeps=$(printf '%s\n' "${UN_KEEP[@]}")
eq '无卸载项' "$(grep -c '^\(unit\|pkg\|wipedir\)|' <<<"$items" || true)" '0'
has '提示非托管' '但不是本脚本托管' "$keeps"

echo '== 16) 接线：CLI / 健康 / 升级 / 备份 / 配置 / 向导 / 补全 =='
has 'webstack 组件清单' 'postgresql' "$(grep -- '--with, --components' "$ROOT/webstack.sh")"
has 'webstack 模块循环' 'postgresql' "$(grep '^for m in ' "$ROOT/webstack.sh")"
has 'webstack 注册调用' 'postgresql_register_components' "$(grep -F 'postgresql_register_components' "$ROOT/webstack.sh")"
has 'webstack 状态行' 'postgresql_status_line' "$(cat "$ROOT/webstack.sh")"
has 'webstack 计划区' 'PostgreSQL:' "$(cat "$ROOT/webstack.sh")"
has 'preflight 现状' 'PostgreSQL 现状' "$(cat "$ROOT/lib/preflight.sh")"
has 'health 服务检查' 'service-postgresql' "$(cat "$ROOT/lib/health.sh")"
has 'common 安装汇总' 'PostgreSQL 未安装' "$(cat "$ROOT/lib/common.sh")"
has 'upgrade 包升级' 'postgresql-pkg' "$(cat "$ROOT/lib/upgrade.sh")"
has 'upgrade 升级前备份' 'postgresql_backup_dump' "$(cat "$ROOT/lib/upgrade.sh")"
has 'backup 元数据字段' 'BACKUP_PG_FILE' "$(cat "$ROOT/lib/backup.sh")"
has 'backup 恢复导入' 'postgresql_restore_file' "$(cat "$ROOT/lib/backup.sh")"
has 'config 分组' "'PostgreSQL'" "$(cat "$ROOT/lib/config_cmd.sh")"
has 'config 校验' 'POSTGRESQL_BIND_ADDRESS' "$(cat "$ROOT/lib/config_cmd.sh")"
has 'uninstall 范围解析' 'postgresql' "$(grep '未知卸载范围' "$ROOT/lib/uninstall.sh")"
has 'uninstall 向导项' "menu_item 11 'PostgreSQL" "$(cat "$ROOT/lib/uninstall.sh")"
has 'wizard 菜单项' "menu_item 15 'PostgreSQL" "$(cat "$ROOT/lib/wizard.sh")"
has 'wizard 配置函数' 'configure_postgresql' "$(cat "$ROOT/lib/wizard.sh")"
has '补全清单' 'postgresql' "$(grep '_WEBSTACK_COMPONENTS_DEFAULT=' "$ROOT/tools/webstack-completion.bash")"

echo
printf 'postgresql 离线测试：PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
((FAIL == 0))
