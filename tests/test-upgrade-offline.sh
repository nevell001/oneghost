#!/usr/bin/env bash
# ===========================================================================
# tests/test-upgrade-offline.sh —— 升级计划：同分支补丁 / 范围 / 分发
# ===========================================================================
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-up.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望 '${2:-}'，实际 '${1:-}'）"; fi; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未出现：$2）" ;; esac; }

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
WS_LOG=$TMP/log; : >"$WS_LOG"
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
db_installed_version() { printf '8.4.12'; }
db_server_pkg() { printf 'mysql-server'; }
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
out=$(upgrade_plan 2>&1)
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

echo '== 4) 分发执行：函数 / 包 / 服务重启参数正确 =='
# 恢复上游桩，构造 7 项动作后只调 upgrade_apply（不真实安装）
version_check_latest() {
    case "$1:$2" in nginx:1.30) printf '1.30.7' ;; maven:3.9) printf '3.9.17' ;; *) printf '' ;; esac
}
_rt_resolve_version() { printf '24.23.0'; }
_rt_jdk_latest_version() { printf '21.0.14'; }
_up_pkg_candidate() { case $1 in php8.4-cli) printf '8.4.27' ;; mysql-server) printf '8.4.13' ;; redis-server) printf '8.0.6' ;; *) printf '' ;; esac; }
_up_collect_plan ''
: >"$TMP/actions"
nginx_install() { printf 'nginx_install:%s\n' "$1" >>"$TMP/actions"; }
runtime_install() { printf 'runtime_install:%s:%s\n' "$1" "$2" >>"$TMP/actions"; }
redis_install() { printf 'redis_install:%s:%s\n' "$1" "$2" >>"$TMP/actions"; }
_up_pkg_upgrade() { printf 'pkg_upgrade:%s\n' "$*" >>"$TMP/actions"; }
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

echo '== 5) dry-run 不改系统 =='
DRY_RUN=1
UP_ACTIONS=(); _up_collect_plan ''
: >"$TMP/actions"
out=$(do_upgrade 2>&1)
has "$out" 'dry-run' 'dry-run 提示'
[[ ! -s $TMP/actions ]] && ok 'dry-run 未执行任何升级动作' || bad 'dry-run 仍执行了动作'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
