#!/usr/bin/env bash
# ===========================================================================
# tests/test-upgrade-offline.sh —— 升级计划：同分支补丁 / 范围 / 分发
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-up.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望 '${2:-}'，实际 '${1:-}'）"; fi; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未出现：$2）" ;; esac; }
not_has() { case ${1:-} in *"$2"*) bad "$3（不应出现：$2）" ;; *) ok "$3" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/upgrade.sh"
# shellcheck disable=SC1091
. "$ROOT/config/versions.conf"
# shellcheck disable=SC1091
. "$ROOT/config/runtimes.conf"

STATE_DIR=$TMP/state; mkdir -p "$STATE_DIR/state"
declare -A OPT=()
PKG_MGR=apt
DRY_RUN=0
LOG_LEVEL=ERROR
OG_LOG=$TMP/log; : >"$OG_LOG"
for k in nginx-1.30.6 php-8.4 php-8.4-pkgs db-mysql-8.4 db-mysql-8.4-pkg db-mysql-8.4-unit \
         runtime-node-24.22.2 runtime-jdk-21.0.13 runtime-maven-3.9.16 redis-pkg redis-8.0.2; do
    printf 'x\n' >"$STATE_DIR/state/$k"
done
printf 'php8.4-cli php8.4-fpm php8.4-common\n' >"$STATE_DIR/state/php-8.4-pkgs"
printf 'mysql-server\n' >"$STATE_DIR/state/db-mysql-8.4-pkg"
printf 'mysqld\n' >"$STATE_DIR/state/db-mysql-8.4-unit"
printf 'redis-server\n' >"$STATE_DIR/state/redis-pkg"

# ---- 桩：上游 / 本机 / 包候选 ----
version_check_latest() {
    case "$1:$2" in
        nginx:1.30) printf '1.30.7' ;;
        maven:3.9)  printf '3.9.17' ;;
        *) printf '' ;;
    esac
}
nginx_version_installed() { printf '1.30.6'; }
runtime_detect() { case $1 in node) printf '24.22.2' ;; jdk) printf '21.0.13' ;; maven) printf '3.9.16' ;; esac; }
_rt_resolve_version() { printf '24.23.0'; }
_rt_jdk_latest_version() { printf '21.0.14'; }
DB_BIN_VERSION=8.4.12
DB_STATE_VERSION=8.4.12
db_installed_version() { printf '%s' "$DB_STATE_VERSION"; }
db_server_binary_version() { printf '%s' "$DB_BIN_VERSION"; }
db_server_pkg() { printf 'mysql-server'; }
db_cred_password() { printf ''; }
db_root_login_ok() { return 0; }
db_root_socket_ok() { return 0; }
db_wait_ready() { printf 'wait:%s\n' "${1:-}" >>"$TMP/actions"; return 0; }
db_upgrade_system_tables() {
    [[ ${1:-} == mariadb ]] || return 0
    printf 'db_upgrade_system_tables:%s\n' "$1" >>"$TMP/actions"
}
redis_present() { return 0; }
redis_source_mode() { return 1; }
redis_version_installed() { printf '8.0.2'; }
redis_unit() { printf 'redis-server'; }
php_fpm_unit() { printf 'php%s-fpm' "$1"; }
service_ctl() { printf 'svc:%s\n' "$*" >>"$TMP/actions"; }
_up_pkg_candidate() {
    case $1 in
        php8.4-cli) printf '8.4.27' ;;
        mysql-server) printf '8.4.13' ;;
        redis-server) printf '8.0.6' ;;
        *) printf '' ;;
    esac
}

echo '== 1) 计划：只收同分支更新，跳过未托管组件 =='
out=$(upgrade_plan 2>&1)
has "$out" '升级计划' '输出计划标题'
has "$out" '1.30.6 → 1.30.7' 'Nginx 同 minor 补丁'
has "$out" 'PHP 8.4' 'PHP 分支升级'
has "$out" 'mysql' '数据库升级'
has "$out" 'node' 'Node.js 补丁'
has "$out" 'jdk' 'JDK 补丁'
has "$out" 'maven' 'Maven 补丁'
has "$out" 'Redis' 'Redis 包升级'
[[ "$out" == *'将执行'* ]] && ok '给出执行项数量' || bad '缺少执行项数量'

echo '== 2) 范围限制 --with php =='
UP_ACTIONS=(); UP_ROWS=()
out=$(upgrade_plan php 2>&1)
[[ "$out" == *'Nginx'* ]] && bad 'PHP 范围仍出现 Nginx' || ok 'PHP 范围只处理 PHP'
[[ "$out" == *'PHP 8.4'* ]] && ok 'PHP 范围内保留 PHP' || bad 'PHP 范围丢失 PHP'

echo '== 3) 无更新时显示已是最新，不生成动作 =='
version_check_latest() { printf ''; }
_rt_resolve_version() { printf '24.22.2'; }
_rt_jdk_latest_version() { printf '21.0.13'; }
_up_pkg_candidate() { printf ''; }
UP_ACTIONS=(); UP_ROWS=()
upgrade_plan >"$TMP/plan.out" 2>&1
out=$(cat "$TMP/plan.out")
((${#UP_ACTIONS[@]} == 0)) && ok '无可用更新时动作数为 0' || bad "无更新仍产生动作：${UP_ACTIONS[*]-}"
has "$out" '无需升级' '明确提示无需升级'

echo '== 3b) remi 只有 php 命令时也能读出当前补丁版本（主版本必须匹配） =='
FAKE_BIN=$TMP/bin; mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/php" <<'EOS'
#!/usr/bin/env bash
if [[ ${1:-} == -v ]]; then
    printf 'PHP %s (cli) (built: test)\n' "${FAKE_PHP_VER:-8.4.20}"
fi
EOS
chmod +x "$FAKE_BIN/php"
PATH=$FAKE_BIN:$PATH
export PATH
UP_ACTIONS=(); UP_ROWS=()
out=$(FAKE_PHP_VER=8.4.20 upgrade_plan php 2>&1)
has "$out" '8.4.20' '分支 8.4 + php 8.4.20 → 回退读出真实补丁'
UP_ACTIONS=(); UP_ROWS=()
out=$(FAKE_PHP_VER=8.5.1 upgrade_plan php 2>&1)
case $out in
    *8.5.1*) bad 'php 主版本不匹配时仍被当成 8.4 的当前版本' ;;
    *) ok 'php 主版本不匹配时不张冠李戴' ;;
esac

echo '== 3c) DB 计划按实际二进制补丁比较，状态分支不触发重复升级 =='
DB_BIN_VERSION=8.4.13
DB_STATE_VERSION=8.4.12
_up_pkg_candidate() { case $1 in mysql-server) printf '8.4.13' ;; *) printf '' ;; esac; }
UP_ACTIONS=(); UP_ROWS=()
upgrade_plan db >"$TMP/plan.out" 2>&1
out=$(cat "$TMP/plan.out")
((${#UP_ACTIONS[@]} == 0)) && ok '实际版本已是最新时动作数为 0' || bad "实际版本已最新仍产生动作：${UP_ACTIONS[*]-}"
has "$out" '8.4.13 已是仓库最新' '计划显示实际补丁已是最新'

echo '== 3d) 读不到二进制版本时回退状态分支 =='
DB_BIN_VERSION=''
DB_STATE_VERSION=8.4
UP_ACTIONS=(); UP_ROWS=()
upgrade_plan db >"$TMP/plan.out" 2>&1
out=$(cat "$TMP/plan.out")
eq "${UP_ACTIONS[0]-}" 'db|mysql|8.4|8.4.13|mysql-server' '回退状态分支后仍生成升级动作'
has "$out" '8.4 → 8.4.13' '计划使用状态分支作为当前版本'

echo '== 3e) 仓库候选跨分支时 upgrade 不接管 =='
DB_BIN_VERSION=8.4.12
DB_STATE_VERSION=8.4.12
_up_pkg_candidate() { printf '9.7.1'; }
UP_ACTIONS=(); UP_ROWS=()
upgrade_plan db >"$TMP/plan.out" 2>&1
out=$(cat "$TMP/plan.out")
((${#UP_ACTIONS[@]} == 0)) && ok '跨分支候选不生成动作' || bad "跨分支仍生成动作：${UP_ACTIONS[*]-}"
has "$out" '跨分支' '提示改用 db-upgrade'

echo '== 4) 分发执行：函数 / 包 / 服务重启参数正确 =='
# 恢复上游桩，构造 7 项动作后只调 upgrade_apply（不真实安装）
version_check_latest() {
    case "$1:$2" in nginx:1.30) printf '1.30.7' ;; maven:3.9) printf '3.9.17' ;; *) printf '' ;; esac
}
_rt_resolve_version() { printf '24.23.0'; }
_rt_jdk_latest_version() { printf '21.0.14'; }
_up_pkg_candidate() { case $1 in php8.4-cli) printf '8.4.27' ;; mysql-server) printf '8.4.13' ;; redis-server) printf '8.0.6' ;; *) printf '' ;; esac; }
DB_BIN_VERSION=8.4.12
DB_STATE_VERSION=8.4.12
_up_collect_plan ''
: >"$TMP/actions"
nginx_install() { printf 'nginx_install:%s\n' "$1" >>"$TMP/actions"; }
runtime_install() { printf 'runtime_install:%s:%s\n' "$1" "$2" >>"$TMP/actions"; }
redis_install() { printf 'redis_install:%s:%s\n' "$1" "$2" >>"$TMP/actions"; }
_up_pkg_upgrade_ok() {
    printf 'pkg_upgrade:%s\n' "$*" >>"$TMP/actions"
    case ${1:-} in
        mysql-server) DB_BIN_VERSION=8.4.13 ;;
        mariadb-server) DB_BIN_VERSION=12.3.4 ;;
    esac
}
_up_pkg_upgrade() { _up_pkg_upgrade_ok "$@"; }
out=$(upgrade_apply 2>&1); rc=$?
eq "$rc" '0' 'upgrade_apply 返回 0'
ACTS=$(cat "$TMP/actions")
has "$ACTS" 'nginx_install:1.30.7' 'Nginx 分发'
has "$ACTS" 'runtime_install:node:24' 'Node 分发主版本'
has "$ACTS" 'runtime_install:jdk:21' 'JDK 分发主版本'
has "$ACTS" 'runtime_install:maven:3.9.17' 'Maven 分发完整补丁'
has "$ACTS" 'pkg_upgrade:php8.4' 'PHP 包升级'
has "$ACTS" 'pkg_upgrade:mysql-server' 'DB 包升级'
has "$ACTS" 'pkg_upgrade:redis-server' 'Redis 包升级'
has "$ACTS" 'php8.4-fpm' 'PHP-FPM 重启'
has "$ACTS" 'mysqld' 'MySQL 重启'
not_has "$ACTS" 'db_upgrade_system_tables' 'MySQL 补丁升级不跑 mariadb-upgrade'

echo '== 4b) MariaDB 补丁升级后：就绪验证 + 系统表升级 =='
DB_BIN_VERSION=12.3.3
printf 'mariadb\n' >"$STATE_DIR/state/db-mariadb-12.3-unit"
UP_ACTIONS=("db|mariadb|12.3.3|12.3.4|mariadb-server")
: >"$TMP/actions"
out=$(upgrade_apply 2>&1); rc=$?
eq "$rc" '0' 'MariaDB 补丁升级成功'
ACTS=$(cat "$TMP/actions")
has "$ACTS" 'pkg_upgrade:mariadb-server' '升级 MariaDB 服务端包'
has "$ACTS" 'svc:restart mariadb' '重启 MariaDB'
has "$ACTS" 'wait:60' '等待数据库就绪'
has "$ACTS" 'db_upgrade_system_tables:mariadb' '执行 mariadb-upgrade'
has "$out" '升级步骤完成：db → 12.3.4' '日志显示目标补丁版本'

echo '== 4c) 包升级后实际版本未达目标：失败且跳过系统表升级 =='
DB_BIN_VERSION=12.3.3
_up_pkg_upgrade() { printf 'pkg_upgrade:%s\n' "$*" >>"$TMP/actions"; return 0; }
UP_ACTIONS=("db|mariadb|12.3.3|12.3.4|mariadb-server")
: >"$TMP/actions"
out=$(upgrade_apply 2>&1); rc=$?
eq "$rc" '1' '版本未达目标返回失败'
has "$out" '未达到目标 12.3.4' '指出实际版本未达目标'
not_has "$(cat "$TMP/actions")" 'db_upgrade_system_tables' '版本未达目标不跑系统表升级'

echo '== 4d) mariadb-upgrade 失败时 upgrade 返回失败 =='
_up_pkg_upgrade() { _up_pkg_upgrade_ok "$@"; }
db_upgrade_system_tables() {
    [[ ${1:-} == mariadb ]] || return 0
    printf 'db_upgrade_system_tables:%s\n' "$1" >>"$TMP/actions"
    log_error 'mariadb-upgrade 失败：系统表可能未完全升级（详见日志）'
    return 1
}
DB_BIN_VERSION=12.3.3
UP_ACTIONS=("db|mariadb|12.3.3|12.3.4|mariadb-server")
: >"$TMP/actions"
out=$(upgrade_apply 2>&1); rc=$?
eq "$rc" '1' 'mariadb-upgrade 失败向上返回'
has "$out" 'mariadb-upgrade 失败' '输出系统表升级失败'
db_upgrade_system_tables() {
    [[ ${1:-} == mariadb ]] || return 0
    printf 'db_upgrade_system_tables:%s\n' "$1" >>"$TMP/actions"
}
rm -f "$STATE_DIR/state"/db-mariadb-*
DB_BIN_VERSION=8.4.12

echo '== 4e) PHP 跨分支升级：upgrade --php-version 8.6 =='
printf '8.4\n' > "$STATE_DIR/state/vhost-www.example.com-phpver"
OPT[php_version]=8.6
UP_ACTIONS=(); UP_ROWS=()
upgrade_plan php >"$TMP/plan.out" 2>&1; out=$(cat "$TMP/plan.out")
has "$out" '跨分支' '计划标注跨分支'
has "$out" '8.4 → 8.6' '计划显示 8.4 → 8.6'
eq "$(printf '%s' "${UP_ACTIONS[0]-}" | cut -d'|' -f1,2,3)" 'php-branch|8.4|8.6' '生成 php-branch 动作'
has "$out" '1 个站点' '计划给出将切换的站点数'
: >"$TMP/actions"
php_install() { printf 'php_install:%s\n' "$*" >>"$TMP/actions"; printf 'x\n' > "$STATE_DIR/state/php-$1"; return 0; }
php_fpm_present() { return 0; }
_up_php_branch_live() { return 0; }
vhost_site_domain_from_fd() { printf '%s' "$1"; }
vhost_site_set() { printf 'vhost_set:%s:%s\n' "$1" "$2" >>"$TMP/actions"; return 0; }
out=$(upgrade_apply 2>&1); rc=$?
eq "$rc" '0' '跨分支 apply 返回 0'
ACTS=$(cat "$TMP/actions")
has "$ACTS" 'php_install:8.6' '先安装 PHP 8.6 分支'
has "$ACTS" 'vhost_set:www.example.com:8.6' '把 8.4 站点切到 8.6'
has "$out" '已将 1 个站点' '报告切换站点数'
# 切换后旧分支如果没有站点再用，再跑计划不应重复生成跨分支动作
printf '8.6\n' > "$STATE_DIR/state/vhost-www.example.com-phpver"
UP_ACTIONS=(); UP_ROWS=()
upgrade_plan php >"$TMP/plan.out" 2>&1; out=$(cat "$TMP/plan.out")
has "$out" '无托管站点使用' '旧分支无站点时跳过跨分支'
[[ ${#UP_ACTIONS[@]} -eq 0 ]] && ok '切完后不重复计划 8.4→8.6' || bad '切完后仍重复计划跨分支'
printf '8.4\n' > "$STATE_DIR/state/vhost-www.example.com-phpver"

# 模块流切到 8.6 后旧分支其实已不在：RHEL/remi 单版本布局下 php_fpm_present 会误报真
# 新分支 8.6 是真实存在的，旧分支 8.4 才是不存在的那个。
_up_php_branch_live() { [[ $1 == 8.6 ]]; }
UP_ACTIONS=("php-branch|8.4|8.6|跨分支 PHP")
out=$(upgrade_apply 2>&1); rc=$?
eq "$rc" '0' '旧分支失效场景 apply 返回 0'
[[ ! -f "$STATE_DIR/state/php-8.4" && ! -f "$STATE_DIR/state/php-8.4-pkgs" ]] && ok '旧分支确实不在时清掉 state' || bad '旧分支 state 未清理'
has "$out" '已清理其状态记录' '说明清理了旧分支状态'
# 还原 8.4 的 state 供后面的候选列表断言
printf 'x\n' > "$STATE_DIR/state/php-8.4"
printf 'php8.4-cli php8.4-fpm php8.4-common\n' > "$STATE_DIR/state/php-8.4-pkgs"

OPT[php_version]=8.2; UP_ACTIONS=(); UP_ROWS=()
upgrade_plan php >"$TMP/plan.out" 2>&1; out=$(cat "$TMP/plan.out")
has "$out" '不支持降级' '低于当前分支拒绝'
[[ ${#UP_ACTIONS[@]} -eq 0 ]] && ok '降级目标不生成动作' || bad '降级目标仍生成动作'
OPT[php_version]=9.9; UP_ACTIONS=(); UP_ROWS=()
upgrade_plan php >"$TMP/plan.out" 2>&1; out=$(cat "$TMP/plan.out")
has "$out" '不在 PHP_VERSION_CHOICES 内' '未知目标被拒绝'
printf 'pin\n' > "$STATE_DIR/state/version-php-policy"
OPT[php_version]=8.6; UP_ACTIONS=(); UP_ROWS=()
upgrade_plan php >"$TMP/plan.out" 2>&1; out=$(cat "$TMP/plan.out")
has "$out" 'pin 策略锁定' 'pin 策略不跨分支'
rm -f "$STATE_DIR/state/version-php-policy"
unset 'OPT[php_version]'
rm -f "$STATE_DIR/state/vhost-www.example.com-phpver"

echo '== 4e2) PHP 跨分支：Remi 不可用时不提供 / 不执行不可安装的分支 =='
php_cross_branch_supported() { return 1; }
OPT[php_version]=8.6; UP_ACTIONS=(); UP_ROWS=()
out=$(upgrade_plan php 2>&1)
has "$out" 'Remi 源不可用' '计划说明 PHP 跨分支不可用'
[[ ${#UP_ACTIONS[@]} -eq 0 ]] && ok '不可跨分支时不生成 php-branch 动作' || bad "不可跨分支仍生成动作：${UP_ACTIONS[*]-}"
out=$(_up_cross_candidates php 2>&1)
[[ -z $out ]] && ok '跨分支候选菜单不含不可安装的 PHP' || bad "候选菜单仍有 PHP：$out"
# 安装函数即使返回 0，实际版本不符也必须拒绝切站点。
_up_php_branch_live() { return 1; }
php_distro_version() { printf '8.3.37'; }
: >"$TMP/actions"
out=$(_up_php_branch_apply 8.4 8.6 2>&1); rc=$?
eq "$rc" '1' '实际版本不符时 _up_php_branch_apply 失败'
ACTS=$(cat "$TMP/actions")
not_has "$ACTS" 'vhost_set:' '实际版本不符时不切换站点'
has "$out" '实际版本不是 8.6' '失败原因说明实际版本不符'
rm -f "$STATE_DIR/state/php-8.6" "$STATE_DIR/state/php-8.6-pkgs"
unset -f php_cross_branch_supported php_distro_version

echo '== 4f) 跨分支：node / jdk / maven / nginx / redis =='
OPT[node_version]=26; UP_ACTIONS=(); UP_ROWS=()
upgrade_plan node >"$TMP/plan.out" 2>&1; out=$(cat "$TMP/plan.out")
has "$out" '24.22.2 → 26' 'node 跨分支计划'
eq "$(printf '%s' "${UP_ACTIONS[0]-}" | cut -d'|' -f1,2,3)" 'node-branch|24.22.2|26' 'node-branch 动作'
unset 'OPT[node_version]'
OPT[jdk_version]=25; UP_ACTIONS=(); UP_ROWS=()
upgrade_plan jdk >"$TMP/plan.out" 2>&1; out=$(cat "$TMP/plan.out")
has "$out" '21.0.13 → 25' 'jdk 跨分支计划'
unset 'OPT[jdk_version]'
OPT[maven_version]=3.10.3; UP_ACTIONS=(); UP_ROWS=()
upgrade_plan maven >"$TMP/plan.out" 2>&1; out=$(cat "$TMP/plan.out")
has "$out" '3.9.16 → 3.10.3' 'maven 跨分支计划'
unset 'OPT[maven_version]'
OPT[nginx_version]=1.31.11; UP_ACTIONS=(); UP_ROWS=()
upgrade_plan nginx >"$TMP/plan.out" 2>&1; out=$(cat "$TMP/plan.out")
has "$out" '1.30.6 → 1.31.11' 'nginx 跨分支计划'
eq "$(printf '%s' "${UP_ACTIONS[0]-}" | cut -d'|' -f1,2,3)" 'nginx-branch|1.30.6|1.31.11' 'nginx-branch 动作'
unset 'OPT[nginx_version]'
OPT[node_version]=22; UP_ACTIONS=(); UP_ROWS=()
upgrade_plan node >"$TMP/plan.out" 2>&1; out=$(cat "$TMP/plan.out")
has "$out" '不支持降级' 'node 低版本被拒'
unset 'OPT[node_version]'
_RT_V_NODE=24.22.2; _RT_V_JDK=21.0.13; _RT_V_MAVEN=3.9.16
runtime_detect() { case $1 in node) printf '%s' "$_RT_V_NODE" ;; jdk) printf '%s' "$_RT_V_JDK" ;; maven) printf '%s' "$_RT_V_MAVEN" ;; esac; }
runtime_install() { printf 'runtime_install:%s:%s\n' "$1" "$2" >>"$TMP/actions"; case $1 in node) _RT_V_NODE=26.15.0 ;; jdk) _RT_V_JDK=25.0.5.1 ;; maven) _RT_V_MAVEN=3.10.3 ;; esac; return 0; }
UP_ACTIONS=("node-branch|24.22.2|26|跨分支 node")
: >"$TMP/actions"
out=$(upgrade_apply 2>&1); rc=$?
eq "$rc" '0' 'node 跨分支 apply 返回 0'
has "$(cat "$TMP/actions")" 'runtime_install:node:26' '调用 runtime_install 指定 26'
has "$out" 'node 已切到 26.15.0' '回读确认新版本'
UP_ACTIONS=("maven-branch|3.9.16|3.10.3|跨分支 maven")
out=$(upgrade_apply 2>&1); rc=$?
eq "$rc" '0' 'maven 跨分支 apply 返回 0'
runtime_detect() { case $1 in node) printf '24.22.2' ;; jdk) printf '21.0.13' ;; maven) printf '3.9.16' ;; esac; }
runtime_install() { printf 'runtime_install:%s:%s\n' "$1" "$2" >>"$TMP/actions"; }
UP_ACTIONS=("nginx-branch|1.30.6|1.31.11|跨分支 nginx")
: >"$TMP/actions"
out=$(upgrade_apply 2>&1); rc=$?
eq "$rc" '0' 'nginx 跨分支 apply 返回 0'
has "$(cat "$TMP/actions")" 'nginx_install:1.31.11' 'nginx 跨分支调用 nginx_install'
redis_source_mode() { return 0; }
redis_source_version() { printf '7.4.12'; }
redis_resolve_version() { case $1 in 7) printf '7.4.12' ;; 8) printf '8.10.3' ;; *) printf '%s' "$1" ;; esac; }
redis_version_installed() { printf '7.4.12'; }
OPT[redis_version]=8; UP_ACTIONS=(); UP_ROWS=()
upgrade_plan redis >"$TMP/plan.out" 2>&1; out=$(cat "$TMP/plan.out")
has "$out" '跨分支' 'redis 源码跨分支计划'
has "$out" '8.10.3' 'redis 跨分支目标解析'
unset 'OPT[redis_version]'
redis_source_mode() { return 1; }
redis_version_installed() { printf '8.0.2'; }
unset -f redis_source_version

echo '== 4g) 菜单候选列表：_up_cross_candidates =='
printf '8.4\n' > "$STATE_DIR/state/vhost-www.example.com-phpver"
_up_cross_candidates > "$TMP/cand.out" 2>/dev/null
_cand=$(cat "$TMP/cand.out")
has "$_cand" 'php_version|8.4|8.5' '候选含 PHP 8.4 → 8.5'
has "$_cand" 'php_version|8.4|8.6' '候选含 PHP 8.4 → 8.6'
has "$_cand" 'node_version|24.22.2|26' '候选含 node 26'
has "$_cand" 'jdk_version|21.0.13|25' '候选含 jdk 25'
has "$_cand" 'maven_version|3.9.16|3.10.3' '候选含 maven 3.10.3'
has "$_cand" 'nginx_version|1.30.6|1.31.11' '候选含 nginx 1.31.11'
# 无站点时：最高已装 PHP 分支仍应出现在候选（真机报告：PHP 候选不出现）
rm -f "$STATE_DIR"/state/vhost-*-phpver "$STATE_DIR/state/php-8.6"
_up_cross_candidates > "$TMP/cand2.out" 2>/dev/null
_c2=$(cat "$TMP/cand2.out")
has "$_c2" 'php_version|8.4|8.6' '无站点时最高 PHP 分支仍在候选'
printf '8.4\n' > "$STATE_DIR/state/vhost-www.example.com-phpver"
echo '== 5) dry-run 不改系统 =='
DRY_RUN=1
UP_ACTIONS=(); _up_collect_plan ''
: >"$TMP/actions"
out=$(do_upgrade 2>&1)
has "$out" 'dry-run' 'dry-run 提示'
[[ ! -s $TMP/actions ]] && ok 'dry-run 未执行任何升级动作' || bad 'dry-run 仍执行了动作'

echo '== 6) 升级快照：记录升级前版本，供回滚使用 =='
DRY_RUN=0
# 已装包的完整版本号（含发行版后缀）由包管理器给出
dpkg-query() {
    case ${*: -1} in
        php8.4-cli) printf '8.4.27-1+0~20260101.1' ;;
        php8.4-fpm) printf '8.4.27-1+0~20260101.1' ;;
        php8.4-common) printf '8.4.27-1+0~20260101.1' ;;
        redis-server) printf '8.0.2-1' ;;
        *) return 1 ;;
    esac
}
# 注意字段语义：php 行是 id|当前|目标|描述；redis-pkg 行是 id|当前|目标|**包名**。
# 这里给的是包名 redis-server（与 _up_collect_plan 生成的格式一致）。
UP_ACTIONS=("php|8.4|8.4.28|PHP 补丁 8.4 → 8.4.28" "redis-pkg|8.0.2|8.0.6|redis-server")
SNAP=$(_up_snapshot_write 20260301-090000)
[[ -f $SNAP ]] && ok '快照文件已写入' || bad '快照文件未写入'
SNAPTEXT=$(cat "$SNAP" 2>/dev/null)
has "$SNAPTEXT" 'SNAPSHOT_AT=20260301-090000' '快照含时间戳'
has "$SNAPTEXT" 'STEP=php|8.4|8.4.28' '快照含 PHP 升级步骤'
has "$SNAPTEXT" 'STEP=redis-pkg|8.0.2|8.0.6' '快照含 Redis 升级步骤'
# 关键：降级要按「包=完整版本」装回，只记上游版本号无法降级
has "$SNAPTEXT" 'PKG=php8.4-cli|8.4.27-1+0~20260101.1' '快照记录 PHP 包完整版本'
has "$SNAPTEXT" 'PKG=php8.4-fpm|8.4.27-1+0~20260101.1' '快照记录 fpm 包完整版本'
has "$SNAPTEXT" 'PKG=redis-server|8.0.2-1' '快照记录 Redis 包完整版本'
eq "$(stat -c %a "$SNAP" 2>/dev/null)" '600' '快照权限 600'

echo '== 7) 回滚：按快照降级软件包 =='
# 记录将执行的 apt 命令；--allow-downgrades 缺了 apt 会拒绝降级
apt-get() { printf 'apt:%s\n' "$*" >>"$TMP/actions"; return 0; }
export DEBIAN_FRONTEND=noninteractive
: >"$TMP/actions"
DRY_RUN=1
out=$(upgrade_rollback 2>&1); rc=$?
eq "$rc" '0' 'dry-run 回滚返回 0'
has "$out" '将回退软件包：php8.4-cli → 8.4.27-1+0~20260101.1' 'dry-run 列出 PHP 包降级'
has "$out" '将回退软件包：redis-server → 8.0.2-1' 'dry-run 列出 Redis 包降级'
[[ ! -s $TMP/actions ]] && ok 'dry-run 回滚未执行安装' || bad 'dry-run 回滚执行了安装'

DRY_RUN=0
ASSUME_YES=1
confirm() { return 0; }
: >"$TMP/actions"
upgrade_rollback >/dev/null 2>&1; rc=$?
eq "$rc" '0' '回滚返回 0'
ACT=$(cat "$TMP/actions" 2>/dev/null)
has "$ACT" 'apt:install -y --allow-downgrades --allow-change-held-packages php8.4-cli=8.4.27-1+0~20260101.1' \
    'PHP 包按精确版本降级（含 --allow-downgrades）'
has "$ACT" 'apt:install -y --allow-downgrades --allow-change-held-packages redis-server=8.0.2-1' \
    'Redis 包按精确版本降级'
has "$ACT" 'svc:' '回滚后重启服务'

echo '== 8) 回滚失败与边界 =='
# 旧版本已不在仓库：必须如实报失败，不能假装成功
apt-get() { return 100; }
: >"$TMP/actions"
( upgrade_rollback ) >/dev/null 2>&1; rc=$?
eq "$rc" '1' '降级失败时回滚返回非 0'
# 没有快照
mv -f "$SNAP" "$SNAP.bak"
( upgrade_rollback ) >/dev/null 2>&1; rc=$?
eq "$rc" '1' '无快照时回滚返回非 0'
mv -f "$SNAP.bak" "$SNAP"
# 快照里没有记录到版本的包：跳过并告警，不算失败
printf 'SNAPSHOT_AT=x\nPKG=brokenpkg|\n' >"$SNAP"
apt-get() { printf 'apt:%s\n' "$*" >>"$TMP/actions"; return 0; }
: >"$TMP/actions"
( upgrade_rollback ) >/dev/null 2>&1; rc=$?
eq "$rc" '0' '空版本条目跳过不失败'
[[ ! -s $TMP/actions ]] && ok '空版本条目未触发安装' || bad '空版本条目触发了安装'

echo '== 9) 失败时按配置决定是否自动回滚 =='
UP_ACTIONS=("php|8.4|8.4.28|PHP 补丁")
SNAP=$(_up_snapshot_write 20260301-100000)
upgrade_apply() { return 1; }
upgrade_plan() { :; }
db_backup_dump() { return 0; }
apt_update_once() { return 0; }
ws_cancel() { :; }
confirm() { return 0; }
# 默认 no：只提示，不回滚
UPGRADE_AUTO_ROLLBACK=no
ASSUME_YES=1
: >"$TMP/actions"
out=$(do_upgrade 2>&1); rc=$?
eq "$rc" '1' '升级失败返回非 0'
has "$out" 'upgrade --rollback' '失败时提示可回滚'
[[ ! -s $TMP/actions ]] && ok '默认不自动回滚' || bad '默认却自动回滚了'
# yes：自动回滚
UPGRADE_AUTO_ROLLBACK=yes
: >"$TMP/actions"
out=$(do_upgrade 2>&1); rc=$?
eq "$rc" '1' '自动回滚后仍返回非 0（升级本身失败）'
has "$(cat "$TMP/actions" 2>/dev/null)" 'apt:install' '自动回滚执行了降级'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
