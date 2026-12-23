#!/usr/bin/env bash
# ===========================================================================
# tests/test-postgresql-offline.sh —— PostgreSQL：配置 / 安装 / 备份 / 卸载
# ---------------------------------------------------------------------------
# 不联网、不需要 root、不写系统目录：
#   * STATE_DIR / OG_LOG / OG_BACKUP_DIR / POSTGRESQL_PHP_ETC 全指向 mktemp；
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
#  12) 显式大版本：PGDG 仓库、公钥指纹、版本化包 / unit / 数据目录、冲突拒绝；
#  13) CLI / 健康 / 升级 / 备份 / 补全 / 配置 / 卸载接线。
#
# 用法：bash tests/test-postgresql-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-postgresql.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# 离线护栏：真机上 dnf/yum 存在。_postgresql_yum_repo_setup 会执行
# `dnf -qy module disable postgresql` / `dnf clean metadata`（或 yum 等价命令），
# 宿主机上会联网；弱网时测试会卡到 900s 超时（2026-12-19 真机实测）。
# 测试里任何真实 dnf/yum 调用都必须立刻失败，而不是等网络。
dnf() { return 1; }
yum() { return 1; }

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

# 屏蔽宿主真实安装的 PostgreSQL（真机很常见）。
# postgresql_present / postgresql_data_dir / postgresql_unit 都会通过
# `command -v postgres` 或写死的 /var/lib/pgsql 判定「发行版自带包」，
# 一旦宿主机装了 PG，RHEL 版本化场景测试就全部被判成「非版本化包」，
# 于是 unit 期望 postgresql-16 却得到 postgresql、数据目录也不对。
# 需要模拟宿主真实安装时设 OG_PG_HOST_PRESENT=1。
if [[ ${OG_PG_HOST_PRESENT:-0} != 1 ]]; then
    command() {
        if [[ $1 == -v ]]; then
            # 只屏蔽「宿主真实程序」。测试若已把 PATH 换成自己的桩目录
            # （如 $TMP/bin-cluster 下确实放了 pg_lsclusters 桩），
            # 那是在模拟「这台机器上装了什么」，必须让它生效。
            case ${2:-} in
                postgres|pg_ctl|psql|pg_lsclusters|initdb)
                    # 桩目录里放的同名程序照常可见（测试在模拟「装了」）；
                    # 只有落在系统目录里的真实程序才屏蔽。
                    local _p
                    _p=$(builtin type -P "${2}" 2>/dev/null || printf '')
                    case $_p in
                        "$TMP"/*) ;;
                        *) return 1 ;;
                    esac ;;
            esac
        fi
        builtin command "$@"
    }
fi

echo '== 0) config/versions.conf =='
eq 'Debian 默认软件包' "$POSTGRESQL_PKG_DEBIAN" 'postgresql'
eq 'RHEL 默认软件包' "$POSTGRESQL_PKG_RHEL" 'postgresql-server'
eq '默认 unit' "$POSTGRESQL_UNIT" 'postgresql'
eq '默认只监听回环' "$POSTGRESQL_BIND_ADDRESS" '127.0.0.1'
eq '默认端口 5432' "$POSTGRESQL_PORT" '5432'
eq '默认版本 auto' "$POSTGRESQL_VERSION" 'auto'
# 从配置读期望值，避免每次上游发新大版本都要改测试（实测加 19 时挂过一次）
_expected=$(grep -E '^POSTGRESQL_VERSION_CHOICES=' "$ROOT/config/versions.conf" | sed 's/.*="//;s/"$//')
has '版本可选清单' "$_expected" "$POSTGRESQL_VERSION_CHOICES"
eq 'PGDG apt 指纹已固定' "$PGDG_APT_KEY_FINGERPRINT" 'B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8'
eq 'PGDG RPM 指纹已固定' "$PGDG_RPM_KEY_FINGERPRINT" 'D4BF08AE67A0B4C7A1DBCCD240BCA2B408B40D20'
has 'PHP 扩展清单包含 pgsql' 'pgsql' "$PHP_EXT_CHOICES"

# ===========================================================================
# 隔离环境
# ===========================================================================
export STATE_DIR="$TMP/state"
export OG_LOG="$TMP/oneghost.log"
export OG_BACKUP_DIR="$TMP/backup"
export POSTGRESQL_PHP_ETC="$TMP/php"
export PG_DUMP_ARGS_LOG="$TMP/dump.args"
mkdir -p "$TMP/bin" "$STATE_DIR/state" "$OG_BACKUP_DIR" "$TMP/pgdata" "$POSTGRESQL_PHP_ETC"
: >"$OG_LOG"
DRY_RUN=0
OG_QUIET=0
LOG_LEVEL=INFO
OS_FAMILY=debian
OS_CODENAME=trixie
OS_MAJOR=''
POSTGRESQL_VERSION=auto
INSTALLED_VERSION=17.4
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
PKG_AVAIL_MODE=always
REPO_FLAG=''
KEY_FP_MODE=ok
KEY_FP_LOG=$TMP/key-fingerprint.log
DOWNLOAD_LOG=$TMP/download.log
PGDG_DIR=$TMP/pgdg
PGDG_KEYRING=$PGDG_DIR/pgdg.gpg
PGDG_APT_LIST=$PGDG_DIR/oneghost-pgdg.list
PGDG_RPM_KEY_FILE=$PGDG_DIR/RPM-GPG-KEY-PGDG
PGDG_YUM_REPO=$PGDG_DIR/oneghost-pgdg.repo
mkdir -p "$PGDG_DIR"
: >"$PKG_LOG"; : >"$SVC_LOG"; : >"$SQL_LOG"; : >"$KEY_FP_LOG"; : >"$DOWNLOAD_LOG"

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
postgresql_installed_version() { printf '%s' "${INSTALLED_VERSION:-17.4}"; }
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
pkg_available() {
    printf '%s\n' "$1" >>"$TMP/pkg-available.log"
    case ${PKG_AVAIL_MODE:-always} in
        always) return 0 ;;
        never)  return 1 ;;
        after-repo)
            [[ -n ${REPO_FLAG:-} && -f ${REPO_FLAG:-} ]] ;;
        *) return 1 ;;
    esac
}
apt_update_once() { return 0; }
pkg_installed() { case ${1:-} in postgresql*) [[ -f $PKG_FLAG ]] ;; *) return 1 ;; esac; }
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
# PGDG 仓库测试桩：只记录并落文件，不联网、不碰真实 keyring / 软件源。
verify_key_fingerprint() {
    printf '%s|%s|%s\n' "${1:-}" "${2:-}" "${3:-}" >>"$KEY_FP_LOG"
    [[ ${KEY_FP_MODE:-ok} == ok ]]
}
mirror_download() {
    printf 'download %s -> %s\n' "${1:-}" "${2:-}" >>"$DOWNLOAD_LOG"
    printf '%s\n' '-----BEGIN PGP PUBLIC KEY BLOCK-----' >"${2:?}"
    printf '%s\n' 'test-key' >>"${2:?}"
    return 0
}
gpg() {
    local dest=''
    while (($#)); do
        case $1 in
            -o) dest=${2:-}; shift 2 ;;
            *) shift ;;
        esac
    done
    [[ -n $dest ]] || return 1
    printf '%s\n' 'dearmored-key' >"$dest"
    return 0
}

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
    rm -rf "$STATE_DIR/state" "$TMP/pgdata" "$TMP/php" "$OG_BACKUP_DIR" "$PGDG_DIR"
    mkdir -p "$STATE_DIR/state" "$TMP/pgdata" "$TMP/php" "$OG_BACKUP_DIR" "$PGDG_DIR"
    : >"$PKG_LOG"; : >"$SVC_LOG"; : >"$SQL_LOG"; : >"$TMP/php.log"; : >"$TMP/cluster.log"
    : >"$TMP/psql.log"; : >"$TMP/pkg-available.log"; : >"$KEY_FP_LOG"; : >"$DOWNLOAD_LOG"
    : >"$PG_DUMP_ARGS_LOG"
    PORT_OWNER=''; START_RC=0; START_READY=1; INSTALL_RC=0; DRY_RUN=0
    READY_PORTS=''
    POSTGRESQL_BIND_ADDRESS=127.0.0.1
    POSTGRESQL_PORT=5432
    POSTGRESQL_UNIT=postgresql
    POSTGRESQL_VERSION=auto
    POSTGRESQL_VERSION_CHOICES='auto 19 18 17 16'
    OS_FAMILY=debian
    OS_CODENAME=trixie
    OS_MAJOR=''
    INSTALLED_VERSION=17.4
    PKG_AVAIL_MODE=always
    REPO_FLAG=''
    KEY_FP_MODE=ok
    PGDG_KEYRING=$PGDG_DIR/pgdg.gpg
    PGDG_APT_LIST=$PGDG_DIR/oneghost-pgdg.list
    PGDG_RPM_KEY_FILE=$PGDG_DIR/RPM-GPG-KEY-PGDG
    PGDG_YUM_REPO=$PGDG_DIR/oneghost-pgdg.repo
    APT_UPDATED=0
}

echo '== 1) 组件注册 =='
reset_pg
postgresql_register_components
eq '注册了 postgresql' "$(component_exists postgresql && printf yes)" 'yes'
eq '组件类型 db' "$(component_kind postgresql)" 'db'
eq '安装函数' "${COMP_INSTALL_FN[postgresql]}" 'postgresql_install'
eq '版本选项' "$(component_version_opt postgresql)" 'postgresql_version'
eq '版本清单' "$(component_choices postgresql)" 'auto 19 18 17 16'
eq '版本默认值' "$(component_default_version postgresql)" 'auto'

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

echo '== 2a) 版本归一化与校验 =='
reset_pg
eq 'auto 不指定大版本' "$(postgresql_requested_version auto)" ''
eq '空值不指定大版本' "$(postgresql_requested_version '')" ''
eq 'PostgreSQL-17 归一化' "$(postgresql_requested_version PostgreSQL-17)" '17'
eq '17.5 取大版本 17' "$(postgresql_requested_version 17.5)" '17'
eq '空白与大小写' "$(postgresql_requested_version '  16 ')" '16'
eq '非法值原样交给校验' "$(postgresql_requested_version banana)" 'banana'
POSTGRESQL_VERSION=17
eq '清单内版本通过' "$(postgresql_validate_config >/dev/null 2>&1; printf '%s' $?)" '0'
# 用一个不可能存在的大版本验证拒绝路径：19 已经是合法版本（2026-11 发布），
# 拿它当「清单外」会随着上游发版而失效。
POSTGRESQL_VERSION=99
out=$(postgresql_validate_config 2>&1); rc=$?
eq '清单外版本拒绝' "$rc" '1'
has '提示允许清单' '不在允许清单内' "$out"
POSTGRESQL_VERSION=banana
out=$(postgresql_validate_config 2>&1); rc=$?
eq '非数字版本拒绝' "$rc" '1'
has '提示只接受大版本号' '只接受 auto 或大版本号' "$out"
POSTGRESQL_VERSION=16
eq 'Debian 版本化包名' "$(postgresql_pkg)" 'postgresql-16'
eq 'Debian 仍用 meta unit' "$(postgresql_unit)" 'postgresql'
OS_FAMILY=rhel
eq 'RHEL 版本化包名' "$(postgresql_pkg)" 'postgresql16-server'
eq 'RHEL 版本化 unit' "$(postgresql_unit)" 'postgresql-16'
eq 'RHEL 版本化数据目录' "$(unset -f postgresql_data_dir; . "$ROOT/lib/postgresql.sh"; postgresql_data_dir)" '/var/lib/pgsql/16/data'
mkdir -p "$TMP/bin-client" "$TMP/bin-cluster"
printf '#!/bin/sh\nexit 0\n' >"$TMP/bin-client/psql"
printf '#!/bin/sh\nprintf "15 main 5432 online postgres /var/lib/postgresql/15/main\\n"\n' >"$TMP/bin-cluster/pg_lsclusters"
ln -s "$(command -v awk)" "$TMP/bin-cluster/awk"
ln -s "$(command -v tr)" "$TMP/bin-client/tr"
ln -s "$(command -v tr)" "$TMP/bin-cluster/tr"
chmod +x "$TMP/bin-client/psql" "$TMP/bin-cluster/pg_lsclusters"
eq '显式版本不把 psql 客户端当成已安装' \
    "$(unset -f postgresql_present; . "$ROOT/lib/postgresql.sh"; export PATH="$TMP/bin-client"; postgresql_present; printf '%s' $?)" '1'
eq '显式版本能识别其它大版本的已有集群（用于冲突检测）' \
    "$(unset -f postgresql_present postgresql_clusters; . "$ROOT/lib/postgresql.sh"; export PATH="$TMP/bin-cluster"; postgresql_present; printf '%s' $?)" '0'
reset_pg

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
case $out in 'PostgreSQL '*) bad '状态行重复组件名' ;; *) ok '状态行不重复组件名' ;; esac
has '已安装显示版本' '17.4' "$out"
has '运行中' '运行中' "$out"
has '非托管标注' '非本脚本托管' "$out"
has '报告含监听' '127.0.0.1:5432' "$(postgresql_report_lines)"
has '报告含 pg_hba 说明' 'pg_hba.conf' "$(postgresql_report_lines)"
rm -f "$PRESENT_FLAG" "$READY_FLAG"

echo '== 3b) 只有残留数据目录不算已安装；状态与体检口径一致 =='
rm -f "$PRESENT_FLAG"
mkdir -p "$TMP/pgdata"
: >"$TMP/pgdata/PG_VERSION"
eq '有残留数据目录但无服务端时状态不是已安装' \
   "$(OG_PG_DATADIRS=$TMP/pgdata postgresql_status_line)" \
   "未安装（检测到残留数据目录 $TMP/pgdata，服务端未安装）"
eq '没有数据目录时状态为未安装' \
   "$(OG_PG_DATADIRS=$TMP/no-such-pgdir postgresql_status_line)" '未安装'
eq '残留数据目录函数返回目录' \
   "$(OG_PG_DATADIRS=$TMP/pgdata postgresql_residual_datadir)" "$TMP/pgdata"
rm -f "$TMP/pgdata/PG_VERSION"
if OG_PG_DATADIRS=$TMP/pgdata postgresql_residual_datadir >/dev/null 2>&1; then
    bad '空目录不应算残留数据目录'
else
    ok '空目录不算残留数据目录'
fi
# 存在性判断不能再把数据目录当服务端：只有 serv 二进制/包/集群才算
_pg_present_fn=$(sed -n '/^postgresql_present()/,/^}/p' "$ROOT/lib/postgresql.sh")
hasnt 'postgresql_present 不再用 /var/lib/pgsql/data 冒充已安装' ' /var/lib/pgsql/data' "$_pg_present_fn"
has 'postgresql_present 识别版本化二进制' '_postgresql_versioned_bin postgres' "$_pg_present_fn"
# doctor / health / preflight 的口径
_doc_fn=$(sed -n '/^doctor_check_postgresql()/,/^}/p' "$ROOT/lib/doctor.sh")
has 'doctor 先判断服务端是否安装' 'postgresql_present' "$_doc_fn"
has 'doctor 使用解析后的 psql（兼容 PGDG 路径）' 'postgresql_bin' "$_doc_fn"
has 'health 提示残留数据目录' 'postgresql_residual_datadir' "$(cat "$ROOT/lib/health.sh")"
has 'preflight 提示残留数据目录' 'postgresql_residual_datadir' "$(cat "$ROOT/lib/preflight.sh")"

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

echo '== 16) 显式 Debian 大版本：PGDG 源 + 版本化包 =='
reset_pg
POSTGRESQL_VERSION=16
INSTALLED_VERSION=16.4
DRY_RUN=1
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq 'dry-run 返回 0' "$rc" '0'
has '提示安装指定大版本' '[dry-run] 将安装 PostgreSQL 16' "$out"
has '提示 PGDG 回退' 'PGDG 官方仓库' "$out"
no_path 'dry-run 不写 PGDG 源' "$PGDG_APT_LIST"
no_path 'dry-run 不写 PGDG 公钥' "$PGDG_KEYRING"
no_path 'dry-run 不记录仓库状态' "$STATE_DIR/state/postgresql-pgdg-list"
DRY_RUN=0

PKG_AVAIL_MODE=after-repo
REPO_FLAG=$PGDG_APT_LIST
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '显式版本安装返回 0' "$rc" '0'
has '装版本化包' 'install postgresql-16' "$(cat "$PKG_LOG")"
has '按指定版本建集群' 'createcluster 16 main --start' "$(cat "$TMP/cluster.log")"
eq '启动 meta unit' 'start postgresql' "$(cat "$SVC_LOG")"
yes_path '写入 PGDG keyring' "$PGDG_KEYRING"
yes_path '写入 PGDG 源' "$PGDG_APT_LIST"
pgdg_src=$(cat "$PGDG_APT_LIST" 2>/dev/null || true)
has '源使用签名校验' "signed-by=$PGDG_KEYRING" "$pgdg_src"
has '源 suite 带 -pgdg' 'trixie-pgdg' "$pgdg_src"
has '源使用 PGDG 地址' 'apt.postgresql.org/pub/repos/apt' "$pgdg_src"
has '源带托管标记' 'Managed by oneghost' "$pgdg_src"
has '校验 apt 公钥指纹' "B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8" "$(cat "$KEY_FP_LOG")"
has '下载 apt 公钥' 'download pgdg_key' "$(cat "$DOWNLOAD_LOG")"
eq '记录 PGDG keyring' "$(state_get postgresql-pgdg-keyring)" "$PGDG_KEYRING"
eq '记录 PGDG 源' "$(state_get postgresql-pgdg-list)" "$PGDG_APT_LIST"
eq '记录版本化包' "$(state_get postgresql-pkg)" 'postgresql-16'
eq '记录实际版本' "$(state_get postgresql-version)" '16.4'
eq '记录大版本' "$(state_get postgresql-major)" '16'
eq '记录 unit' "$(state_get postgresql-unit)" 'postgresql'
has '完成提示带版本' 'PostgreSQL 16.4 已就绪' "$out"
: >"$KEY_FP_LOG"
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '重跑返回 0' "$rc" '0'
eq '重跑不重复装包' "$(grep -c '^install' "$PKG_LOG")" '1'
eq '重跑不重复下载公钥' "$(grep -c '^download' "$DOWNLOAD_LOG")" '1'
eq '重跑不重复校验指纹' "$(wc -l <"$KEY_FP_LOG" | tr -d ' ')" '0'

echo '== 17) PGDG 公钥指纹不符：中止且不落源 =='
reset_pg
POSTGRESQL_VERSION=16
PKG_AVAIL_MODE=after-repo
REPO_FLAG=$PGDG_APT_LIST
KEY_FP_MODE=fail
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '指纹失败返回 1' "$rc" '1'
has '提示指纹校验失败' 'PGDG apt 公钥指纹校验失败' "$out"
has '提示已中止' '已中止导入' "$out"
eq '未装包' "$(grep -c '^install' "$PKG_LOG" || true)" '0'
no_path '未写入 PGDG 源' "$PGDG_APT_LIST"
no_path '未写入 keyring' "$PGDG_KEYRING"

echo '== 18) 跨大版本冲突：拒绝原地切换 =='
reset_pg
: >"$PRESENT_FLAG"
INSTALLED_VERSION=17.4
POSTGRESQL_VERSION=16
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '冲突返回 1' "$rc" '1'
has '拒绝跨大版本' '与请求的大版本 16 不一致' "$out"
has '提示先备份' 'pg_dumpall' "$out"
eq '冲突不装包' "$(grep -c '^install' "$PKG_LOG" || true)" '0'
no_path '冲突不写 PGDG 源' "$PGDG_APT_LIST"

echo '== 19) 显式 RHEL 大版本：版本化 RPM / unit / 数据目录 =='
reset_pg
OS_FAMILY=rhel
state_set postgresql-pkg postgresql16-server
state_set postgresql-major 16
POSTGRESQL_VERSION=auto
eq '配置 auto 时按状态识别 unit' "$(postgresql_unit)" 'postgresql-16'
state_set postgresql-pkg postgresql-server
printf '#!/bin/sh\nexit 0\n' >"$TMP/bin/postgres"; chmod +x "$TMP/bin/postgres"
PATH="$TMP/bin:$PATH"
eq '发行版包不按状态误用版本化 unit' "$(postgresql_unit)" 'postgresql'
eq '发行版包使用默认数据目录' "$(unset -f postgresql_data_dir; . "$ROOT/lib/postgresql.sh"; postgresql_data_dir)" '/var/lib/pgsql/data'
PATH=${PATH#"$TMP/bin:"}
reset_pg
POSTGRESQL_VERSION=16
OS_FAMILY=rhel
OS_MAJOR=10
INSTALLED_VERSION=16.4
PKG_AVAIL_MODE=after-repo
REPO_FLAG=$PGDG_YUM_REPO
_postgresql_initdb() { return 0; }
out=$(postgresql_install postgresql '' 2>&1); rc=$?
unset -f _postgresql_initdb
arch=$(_postgresql_rpm_arch)
eq '显式 RHEL 安装返回 0' "$rc" '0'
has '装版本化 RPM' 'install postgresql16-server' "$(cat "$PKG_LOG")"
has '启动版本化 unit' 'start postgresql-16' "$(cat "$SVC_LOG")"
yes_path '写入 RPM 公钥' "$PGDG_RPM_KEY_FILE"
yes_path '写入 yum 源' "$PGDG_YUM_REPO"
rpm_src=$(cat "$PGDG_YUM_REPO" 2>/dev/null || true)
has '源含 common 仓库' '[pgdg-common]' "$rpm_src"
has '源含版本仓库' '[pgdg16]' "$rpm_src"
has '源指向 el10' "rhel-10-$arch" "$rpm_src"
has 'RPM 源开启 gpgcheck' 'gpgcheck=1' "$rpm_src"
has 'RPM 源绑定公钥' "gpgkey=file://$PGDG_RPM_KEY_FILE" "$rpm_src"
has '校验 RPM 公钥指纹' 'D4BF08AE67A0B4C7A1DBCCD240BCA2B408B40D20' "$(cat "$KEY_FP_LOG")"
eq '记录版本化包' "$(state_get postgresql-pkg)" 'postgresql16-server'
eq '记录大版本' "$(state_get postgresql-major)" '16'
eq '记录版本化 unit' "$(state_get postgresql-unit)" 'postgresql-16'
no_path '不写 apt 源' "$PGDG_APT_LIST"

echo '== 20) 非托管 PGDG 源文件拒绝覆盖 =='
reset_pg
POSTGRESQL_VERSION=16
PKG_AVAIL_MODE=never
printf '%s\n' 'deb http://user.example/pgdg trixie main' >"$PGDG_APT_LIST"
before=$(cat "$PGDG_APT_LIST")
out=$(postgresql_install postgresql '' 2>&1); rc=$?
eq '拒绝覆盖返回 1' "$rc" '1'
has '提示非本脚本托管' '不是本脚本托管，拒绝覆盖' "$out"
eq '原文件保持不变' "$(cat "$PGDG_APT_LIST")" "$before"
eq '未装包' "$(grep -c '^install' "$PKG_LOG" || true)" '0'

echo '== 21) 卸载清理脚本托管的 PGDG 文件 =='
reset_pg
: >"$PRESENT_FLAG"; : >"$READY_FLAG"; : >"$TMP/pgdata/PG_VERSION"
POSTGRESQL_VERSION=auto
state_set postgresql-pkg postgresql-16
state_set postgresql-version 16.4
state_set postgresql-major 16
state_set postgresql-datadir "$TMP/pgdata"
printf '%s\n' '# Managed by oneghost — DO NOT EDIT' >"$PGDG_APT_LIST"
printf '%s\n' '# Managed by oneghost — DO NOT EDIT' >"$PGDG_YUM_REPO"
printf '%s\n' 'keyring' >"$PGDG_KEYRING"
printf '%s\n' 'rpm-key' >"$PGDG_RPM_KEY_FILE"
state_set postgresql-pgdg-list "$PGDG_APT_LIST"
state_set postgresql-pgdg-yum-repo "$PGDG_YUM_REPO"
state_set postgresql-pgdg-keyring "$PGDG_KEYRING"
state_set postgresql-pgdg-rpm-key "$PGDG_RPM_KEY_FILE"
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'
UN_KEEP_PKGS=0; UN_PURGE_DATA=0
un_plan_postgresql
items=$(printf '%s\n' "${UN_ITEMS[@]}")
has '卸载 apt 源文件' "file|postgresql|$PGDG_APT_LIST|" "$items"
has '卸载 yum 源文件' "file|postgresql|$PGDG_YUM_REPO|" "$items"
has '卸载 apt 公钥' "file|postgresql|$PGDG_KEYRING|" "$items"
has '卸载 RPM 公钥' "file|postgresql|$PGDG_RPM_KEY_FILE|" "$items"
has '卸载版本化包' 'pkg|postgresql|postgresql-16|' "$items"

echo '== 22) 接线：CLI / 健康 / 升级 / 备份 / 配置 / 向导 / 补全 =='
has 'oneghost 组件清单' 'postgresql' "$(grep -- '--with, --components' "$ROOT/oneghost")"
has 'oneghost 模块循环' 'postgresql' "$(grep '^for m in ' "$ROOT/oneghost")"
has 'oneghost 注册调用' 'postgresql_register_components' "$(grep -F 'postgresql_register_components' "$ROOT/oneghost")"
has 'oneghost 状态行' 'postgresql_status_line' "$(cat "$ROOT/oneghost")"
has 'oneghost 计划区' 'PostgreSQL:' "$(cat "$ROOT/oneghost")"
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
has 'wizard 菜单项' "menu_item 6 'PostgreSQL" "$(cat "$ROOT/lib/wizard.sh")"
has 'wizard 配置函数' 'configure_postgresql' "$(cat "$ROOT/lib/wizard.sh")"
has 'wizard 询问版本' 'wizard_pick_version' "$(sed -n '/^configure_postgresql()/,/^}/p' "$ROOT/lib/wizard.sh")"
has 'wizard 记录版本选项' 'OPT[postgresql_version]' "$(cat "$ROOT/lib/wizard.sh")"
has 'CLI 版本参数' '--postgresql-version' "$(cat "$ROOT/oneghost")"
has 'CLI 版本校验' 'PostgreSQL 版本' "$(cat "$ROOT/oneghost")"
has '补全版本参数' '--postgresql-version' "$(cat "$ROOT/tools/oneghost-completion.bash")"
has '配置默认版本键' 'POSTGRESQL_VERSION="auto"' "$(cat "$ROOT/config/versions.conf")"
has '补全清单' 'postgresql' "$(grep '_ONEGHOST_COMPONENTS_DEFAULT=' "$ROOT/tools/oneghost-completion.bash")"

echo
printf 'postgresql 离线测试：PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
((FAIL == 0))
