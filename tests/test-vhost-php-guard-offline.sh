#!/usr/bin/env bash
# ===========================================================================
# tests/test-vhost-php-guard-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：重跑 vhost 时不许把已有 PHP 站点静默降级成静态
#
# 线上风险：站点从 PHP 应用变成静态后，index.php 不再被解析 —— 轻则 404，
# 重则源码被当静态文件直接下载。这里锁死：
#   1) 新建站点、PHP 不可用 → 仍可降级为静态（首次建站，无现状可破坏）；
#   2) 已是 PHP 站点（状态记录 / 现有 vhost 引用 PHP 片段）→ 必须拒绝并保持原配置；
#   3) 同站点生成配置失败 → 拒绝 + 回滚，不落静态配置；
#   4) 切换 PHP 版本 / 改静态 → 清掉旧版本里脚本托管的同名 pool，别人的 pool 不动。
#
# 全程不联网、不需要 root、不碰真实 nginx / php。
# 用法：bash tests/test-vhost-php-guard-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-vhost.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/vhost.sh"

DRY_RUN=0
FORCE=0
STATE_DIR=$TMP/state
mkdir -p "$STATE_DIR/state"
WEB_ROOT_BASE=$TMP/www
NGINX_CONF=$TMP/nginx/nginx.conf
NGINX_VHOST_DIR=$TMP/nginx/conf.d
NGINX_SNIPPET_DIR=$TMP/nginx/snippets
NGINX_LOG_DIR=$TMP/nginx/log
mkdir -p "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR" "$NGINX_LOG_DIR" "$WEB_ROOT_BASE"
NGINX_BIN=$TMP/nginx/nginx
: >"$NGINX_BIN"; chmod +x "$NGINX_BIN"
OG_TPL_DIR=$ROOT/templates
OG_LOG=$TMP/ws.log
: >"$OG_LOG"
REWRITE_DEFAULT=wordpress
OG_CHANGED_DST=()
OG_CHANGED_BAK=()
OG_BACKUP_DIR=$TMP/backup
mkdir -p "$OG_BACKUP_DIR"

log_info()  { printf 'info:%s\n'  "$*" >>"$OG_LOG"; }
log_warn()  { printf 'warn:%s\n'  "$*" >>"$OG_LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$OG_LOG"; }
log_step()  { :; }
log_debug() { :; }
progress_step() { :; }

PHP_FPM_AVAILABLE=1
php_fpm_present() { [[ $PHP_FPM_AVAILABLE -eq 1 ]]; }
php_pool_dir()    { printf '%s/%s' "$TMP/pools" "$1"; }
php_fpm_unit()    { printf 'php%s-fpm' "$1"; }
php_socket_path() { printf '/run/php/php%s-fpm-%s.sock' "$2" "$1"; }
vhost_ensure_root() { mkdir -p "$2"; }
vhost_rewrite_custom_setup() { :; }
nginx_test_and_reload() { return 0; }
service_ctl() { printf 'service:%s:%s\n' "$1" "$2" >>"$TMP/services"; }
rollback_since() { printf 'rollback:%s\n' "$1" >>"$OG_LOG"; }

# 生成 PHP 站点配置的桩：成功时写片段并输出路径，失败时返回 1
PHP_SETUP_OK=1
vhost_php_setup() {
    local domain=$1 fd
    VHOST_PHP_FRAG=''
    fd=$(vhost_file_domain "$domain")
    (( PHP_SETUP_OK )) || return 1
    printf 'include fastcgi;\n' >"$NGINX_SNIPPET_DIR/php-${fd}.conf"
    VHOST_PHP_FRAG="$NGINX_SNIPPET_DIR/php-${fd}.conf"
    return 0
}

has() { if grep -qF -- "$2" "$OG_LOG" 2>/dev/null; then ok "$1"; else bad "$1（日志：$(tr '\n' ' ' <"$OG_LOG")）"; fi; }

echo '== 1) 新建站点 + PHP 不可用：允许降级为静态 =='
PHP_FPM_AVAILABLE=0
PHP_SETUP_OK=0
( vhost_add fresh.example.com "$WEB_ROOT_BASE/fresh.example.com" 8.4 0 yes wordpress ) \
    >"$TMP/fresh.out" 2>&1
rc=$?
[[ $rc -eq 0 ]] && ok '首次建站降级成功' || bad "首次建站应成功（实际 $rc）"
has '降级有明确提示' '自动降级为静态'
grep -q 'try_files $uri $uri/ =404;' "$NGINX_VHOST_DIR/fresh.example.com.conf" 2>/dev/null \
    && ok '生成了静态配置' || bad '未生成静态配置'
[[ $(state_get 'vhost-fresh.example.com-static') == 1 ]] && ok '状态记录为静态站点' \
    || bad '状态未记录为静态站点'

echo '== 2) 已有 PHP 站点 + 目标 FPM 不可用：拒绝降级并保留原配置 =='
state_set 'vhost-old.example.com-php' "$NGINX_SNIPPET_DIR/php-old.example.com.conf"
state_set 'vhost-old.example.com-static' 0
oldconf=$NGINX_VHOST_DIR/old.example.com.conf
cat >"$oldconf" <<'EOF'
# Managed by oneghost
server { listen 80; }
EOF
state_set 'vhost-old.example.com-rewrite' wordpress
before=$(cksum "$oldconf")
PHP_FPM_AVAILABLE=0
: >"$OG_LOG"
( vhost_add old.example.com "$WEB_ROOT_BASE/old.example.com" 8.4 0 yes wordpress ) \
    >"$TMP/old.out" 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok '拒绝降级（退出非 0）' || bad '已有 PHP 站点不该被降级'
has '拒绝原因明确' '已拒绝降级为静态'
eq_after=$(cksum "$oldconf")
[[ $eq_after == "$before" ]] && ok '拒绝时原配置未改写' || bad '拒绝时配置被改写'
[[ $(state_get 'vhost-old.example.com-static') == 0 ]] && ok '状态仍是 PHP 站点' \
    || bad '状态被错误改成静态'

echo '== 3) 无状态但现有 vhost 引用 PHP 片段：同样识别为 PHP 站点 =='
refconf=$NGINX_VHOST_DIR/ref.example.com.conf
cat >"$refconf" <<'EOF'
# Managed by oneghost
server {
    listen 80;
    include /x/php-ref.example.com.conf;
}
EOF
before=$(cksum "$refconf")
( vhost_add ref.example.com "$WEB_ROOT_BASE/ref.example.com" 8.4 0 yes wordpress ) \
    >"$TMP/ref.out" 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok '按现有配置识别出 PHP 站点并拒绝' || bad '未识别现有 PHP 站点'
[[ $(cksum "$refconf") == "$before" ]] && ok '现有 vhost 保持原样' || bad '现有 vhost 被改写'

echo '== 4) 已有 PHP 站点 + 本次配置生成失败：拒绝并回滚 =='
state_set 'vhost-fail.example.com-php' "$NGINX_SNIPPET_DIR/php-fail.example.com.conf"
state_set 'vhost-fail.example.com-static' 0
PHP_FPM_AVAILABLE=1
PHP_SETUP_OK=0
: >"$OG_LOG"
( vhost_add fail.example.com "$WEB_ROOT_BASE/fail.example.com" 8.4 0 yes wordpress ) \
    >"$TMP/fail.out" 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok '生成失败时中止' || bad '生成失败应中止'
has '说明拒绝并回滚' '已拒绝降级为静态并回滚'
has '确实执行了回滚' 'rollback:'
[[ ! -f $NGINX_VHOST_DIR/fail.example.com.conf ]] && ok '没有落下静态配置' \
    || bad '失败后仍写出了静态配置'

echo '== 5) 切换 PHP 版本：清掉旧版本里脚本托管的同名 pool =='
mkdir -p "$TMP/pools/8.3"
oldpool=$TMP/pools/8.3/switch.example.com.conf
printf '; Managed by oneghost — DO NOT EDIT\n[switch]\n' >"$oldpool"
state_set 'vhost-switch.example.com-php' "$NGINX_SNIPPET_DIR/php-switch.example.com.conf"
state_set 'vhost-switch.example.com-static' 0
state_set 'vhost-switch.example.com-phpver' 8.3
PHP_FPM_AVAILABLE=1
PHP_SETUP_OK=1
: >"$OG_LOG"
: >"$TMP/services"
( vhost_add switch.example.com "$WEB_ROOT_BASE/switch.example.com" 8.4 0 yes wordpress ) \
    >"$TMP/switch.out" 2>&1
rc=$?
[[ $rc -eq 0 ]] && ok '切换版本成功' || bad "切换版本应成功（实际 $rc）"
[[ -f $oldpool ]] && bad '旧版本 pool 仍残留' || ok '旧版本 pool 已删除'
has '说明移除了旧 pool' '已移除旧 PHP 8.3 的站点 pool'
grep -q 'service:reload:php8.3-fpm' "$TMP/services" && ok '旧 FPM 已 reload' \
    || bad '旧 FPM 未 reload'
[[ $(state_get 'vhost-switch.example.com-phpver') == 8.4 ]] && ok '状态记录新版本' \
    || bad '状态未记录新版本'

echo '== 6) 同名 pool 没有脚本标记：属于用户，绝不删除 =='
mkdir -p "$TMP/pools/8.3"
userpool=$TMP/pools/8.3/keep.example.com.conf
printf '[keep]\nuser = someone\n' >"$userpool"
state_set 'vhost-keep.example.com-php' "$NGINX_SNIPPET_DIR/php-keep.example.com.conf"
state_set 'vhost-keep.example.com-static' 0
state_set 'vhost-keep.example.com-phpver' 8.3
( vhost_add keep.example.com "$WEB_ROOT_BASE/keep.example.com" 8.4 0 yes wordpress ) \
    >"$TMP/keep.out" 2>&1
[[ $? -eq 0 ]] && ok '切换版本成功' || bad '切换版本应成功'
[[ -f $userpool ]] && ok '用户自己的 pool 保留' || bad '误删了用户的 pool'

echo '== 6) 函数直接写 stdout 不会污染片段路径 =='
# 结果已改为全局变量 VHOST_PHP_FRAG；即使函数往 stdout 打调试信息，也不该被
# 当成路径拼进 include。这里模拟多余输出，验证站点仍正常生成 PHP include。
PHP_FPM_AVAILABLE=1
eval "orig_pool_setup$(declare -f vhost_php_setup | sed '1s/^vhost_php_setup//')"
vhost_php_setup() { echo 'STRAY-OUTPUT'; orig_pool_setup "$@"; }

# 6a) 已有 PHP 站点：正常重建，且污染内容不进入 vhost
state_set 'vhost-poll.example.com-php' "$NGINX_SNIPPET_DIR/php-poll.example.com.conf"
state_set 'vhost-poll.example.com-static' 0
pollconf=$NGINX_VHOST_DIR/poll.example.com.conf
cat >"$pollconf" <<'EOF'
# Managed by oneghost
server { listen 80; }
EOF
before_poll=$(cksum "$pollconf")
: >"$OG_LOG"
( vhost_add poll.example.com "$WEB_ROOT_BASE/poll.example.com" 8.4 0 yes wordpress ) \
    >"$TMP/poll.out" 2>&1
if [[ $? -eq 0 ]]; then
    ok '已有 PHP 站点：额外 stdout 不影响成功'
else
    bad '已有 PHP 站点因额外 stdout 被误判失败'
fi
grep -q 'STRAY-OUTPUT' "$pollconf" && bad '污染内容写进了 vhost' || ok '污染内容未进入 vhost'
grep -q "include .*php-poll[.]example[.]com[.]conf" "$pollconf" \
    && ok '已有 PHP 站点保留 PHP include' || bad '已有 PHP 站点丢失 PHP include'
[[ $(state_get 'vhost-poll.example.com-static') == 0 ]] && ok '污染时状态仍为 PHP' \
    || bad '污染时状态被错误改成静态'

# 6b) 新站点：同样不受额外 stdout 影响
newconf=$NGINX_VHOST_DIR/fresh.example.com.conf
: >"$OG_LOG"
( vhost_add fresh.example.com "$WEB_ROOT_BASE/fresh.example.com" 8.4 0 yes wordpress ) \
    >"$TMP/fresh.out" 2>&1
if [[ -f $newconf ]]; then
    if grep -q 'STRAY-OUTPUT' "$newconf"; then
        bad '污染内容写进了 vhost'
    else
        ok '污染内容未进入 vhost'
    fi
    grep -q "include .*php-fresh[.]example[.]com[.]conf" "$newconf" \
        && ok '新站点正常写入 PHP include' || bad '新站点未写 PHP include'
else
    bad '新站点未生成配置'
fi
unset -f vhost_php_setup
vhost_php_setup() { orig_pool_setup "$@"; }

echo
printf ' 结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
