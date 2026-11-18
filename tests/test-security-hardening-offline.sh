#!/usr/bin/env bash
# ===========================================================================
# tests/test-security-hardening-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：P2 安全加固
#   1) 配置 source 前校验权限 / 属主；
#   2) 第三方仓库公钥指纹校验（含 override 开关）；
#   3) vhost 静态资源 location 不再屏蔽 server 级安全头；
#   4) fail2ban nginx jail 显式 logpath + 文件后端；
#   5) --php-pool no 时明确提示丢失 open_basedir；
#   6) 卸载路径守卫增加系统目录前缀拦截 + 托管白名单；
#   7) 日志 / 状态 / 备份目录与日志文件权限收紧。
#
# 全程不联网、不写系统目录；gpg 用函数桩替代。
# 用法：bash tests/test-security-hardening-offline.sh
# ===========================================================================
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-sec.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }
has() { if grep -qF -- "$2" <<<"${1:-}"; then ok "$3"; else bad "$3（输出里没有：$2）"; fi; }
hasnt() { if grep -qF -- "$2" <<<"${1:-}"; then bad "$3（不应出现：$2）"; else ok "$3"; fi; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"

echo '== 1) 配置文件权限 / 属主校验 =='
CFG=$TMP/cfg
mkdir -p "$CFG"
printf 'X=1\n' >"$CFG/versions.conf"

run_guard() { # <file> [env...]
    local f=$1; shift
    env "$@" bash -c '
        . "$1/lib/common.sh"
        _ws_config_guard "$2" "测试配置"
        printf "loaded"
    ' _ "$ROOT" "$f" 2>&1
}

chmod 644 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -eq 0 && $out == *loaded* ]] && ok '644 正常加载' || bad "644 应放行（rc=$rc，$out）"

chmod 666 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -ne 0 ]] && ok '组/其他可写被拒绝' || bad "666 应拒绝（rc=$rc）"
has "$out" '拒绝加载' '拒绝提示明确'
has "$out" 'chmod go-w' '给出修复命令'
hasnt "$out" 'loaded' '被拒绝时没有继续 source'

out=$(run_guard "$CFG/versions.conf" WS_ALLOW_UNSAFE_CONFIG=1); rc=$?
[[ $rc -eq 0 ]] && ok 'WS_ALLOW_UNSAFE_CONFIG=1 可显式放行' || bad "override 应放行（rc=$rc，$out）"
has "$out" '已放行' 'override 有告警留痕'

chmod 664 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -ne 0 ]] && ok '组可写（664）同样拒绝' || bad "664 应拒绝（rc=$rc）"

chmod 600 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -eq 0 ]] && ok '600 正常加载' || bad "600 应放行（rc=$rc，$out）"

echo '== 2) 第三方公钥指纹校验 =='
# gpg 未安装也要能测：用函数桩提供 show-keys 输出
cat >"$TMP/fake-fpr" <<'EOF'
pub:u:255:22:ABCDEF0123456789:1::::
fpr:::::::::177F4010FE56CA3336300305F1656F24C74CD1D8:
EOF
gpg() { cat "$TMP/fake-fpr"; }
export -f gpg 2>/dev/null || true

keyf=$TMP/key.asc
printf 'dummy\n' >"$keyf"
out=$(ALLOW_UNVERIFIED_REPO_KEYS=no verify_key_fingerprint "$keyf" '177F4010FE56CA3336300305F1656F24C74CD1D8' '测试公钥' 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok '指纹一致通过' || bad "一致应通过（rc=$rc，$out）"
has "$out" '指纹校验通过' '通过时有留痕'

out=$(ALLOW_UNVERIFIED_REPO_KEYS=no verify_key_fingerprint "$keyf" '0000000000000000000000000000000000000000' '测试公钥' 2>&1); rc=$?
[[ $rc -ne 0 ]] && ok '指纹不符默认拒绝' || bad "不符应拒绝（rc=$rc）"
has "$out" '指纹不符' '错误信息说明原因'
has "$out" 'ALLOW_UNVERIFIED_REPO_KEYS=yes' '给出 override 方式'

out=$(ALLOW_UNVERIFIED_REPO_KEYS=yes verify_key_fingerprint "$keyf" '0000000000000000000000000000000000000000' '测试公钥' 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok 'override 可放行' || bad "override 应放行（rc=$rc）"
has "$out" '已放行' 'override 有告警'

out=$(verify_key_fingerprint "$keyf" '' '测试公钥' 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok '期望值为空时跳过（MySQL 年度轮换）' || bad "空期望应跳过（rc=$rc）"
unset -f gpg

echo '== 3) 静态资源 location 安全头 =='
https_tpl=$ROOT/templates/vhost-https.tpl
http_tpl=$ROOT/templates/vhost-http.tpl
hasnt "$(cat "$https_tpl")" 'add_header Cache-Control' 'https 静态 location 不再覆盖 add_header'
hasnt "$(cat "$http_tpl")" 'add_header Cache-Control' 'http 静态 location 不再覆盖 add_header'
has "$(cat "$https_tpl")" 'expires 30d;' '仍保留 30 天缓存'
hasnt "$(cat "$https_tpl")" 'immutable"' '不再对非哈希文件名标 immutable'
hasnt "$(cat "$http_tpl")" 'immutable"' 'http 站点同样不标 immutable'

echo '== 4) fail2ban nginx jail =='
JAIL=$TMP/jail.conf
export NGINX_LOG_DIR=/srv/www/logs
# shellcheck disable=SC1091
. "$ROOT/lib/fail2ban.sh"
FAIL2BAN_JAILS='sshd nginx-http-auth nginx-limit-req'
fail2ban_active_jails() { printf '%s\n' sshd nginx-http-auth nginx-limit-req; }
fail2ban_render_jail "$JAIL"
jailtext=$(cat "$JAIL")
has "$jailtext" 'logpath = /srv/www/logs/*error.log' 'nginx jail 使用显式 logpath'
eq "$(grep -c '^backend = polling$' "$JAIL")" '2' '两个 nginx jail 都指定文件后端'
has "$jailtext" '表单登录' '文件里说明 http-auth 不覆盖表单登录'
has "$jailtext" '[sshd]' 'sshd jail 仍启用'
hasnt "$jailtext" '/var/log/nginx' '不再依赖发行版默认路径'

echo '== 5) --php-pool no 隔离告警 =='
out=$(DRY_RUN=0 bash -c '
    . "$1/lib/common.sh"
    . "$1/lib/vhost.sh"
    STATE_DIR=$2/state; mkdir -p "$STATE_DIR/state"
    NGINX_CONF=$2/nginx/nginx.conf
    NGINX_SNIPPET_DIR=$2/nginx/snippets; mkdir -p "$NGINX_SNIPPET_DIR"
    WS_TPL_DIR=$1/templates
    WS_LOG=$2/vhost.log; : >"$WS_LOG"
    log_info()  { printf "info:%s\n"  "$*" >>"$WS_LOG"; }
    log_warn()  { printf "warn:%s\n"  "$*" >>"$WS_LOG"; }
    log_error() { printf "error:%s\n" "$*" >>"$WS_LOG"; }
    log_debug() { :; }
    php_fpm_present() { return 0; }
    command() {
        if [[ $1 == -v && $2 == php-fpm* ]]; then return 1; fi
        builtin command "$@"
    }
    vhost_php_setup no-pool.example.com "$2/www" 8.4 no >/dev/null 2>&1
    cat "$WS_LOG"
' _ "$ROOT" "$TMP" 2>&1)
has "$out" '复用发行版默认 pool' '保留原有提示'
has "$out" 'open_basedir' '明确说明丢失 open_basedir'
has "$out" '进程级隔离' '明确说明丢失隔离'
has "$out" '--php-pool yes' '给出生产建议'

echo '== 6) 卸载路径前缀守卫 =='
# shellcheck disable=SC1091
. "$ROOT/lib/uninstall.sh"
NGINX_BIN=/usr/sbin/nginx
ACME_HOME=/root/.acme.sh
guard_ok() { if un_path_guard "$1" "${3:-dir}" >/dev/null 2>&1; then ok "$2"; else bad "$2（$UN_GUARD_MSG）"; fi; }
guard_no() { if un_path_guard "$1" "${3:-dir}" >/dev/null 2>&1; then bad "$2"; else ok "$2"; fi; }

guard_no /etc/nginx '精确系统目录仍拒绝'
guard_no /etc/nginx/../ '含 .. 拒绝'
guard_no /etc/ssh '系统目录下非托管子树拒绝'
guard_no /etc/foo '二级未知配置目录拒绝' dir
guard_no /root dir '根用户目录本身拒绝'
guard_no /root/other '非 acme 的 root 子目录拒绝'
guard_no /usr/sbin '系统二进制目录本身拒绝'
guard_no /usr/sbin/sshd '非托管系统二进制拒绝' file
guard_ok /etc/nginx/sites-enabled 'nginx 托管子树放行'
guard_ok /etc/php/8.4/fpm/pool.d 'PHP 托管子树放行'
guard_ok /root/.acme.sh 'acme.sh 目录放行'
guard_ok /usr/sbin/nginx '脚本编译的 nginx 二进制放行' file
guard_ok /usr/local/node/24.11.0 '运行时托管目录放行'
guard_no /etc/cron.d/evil/.. '路径穿越仍拒绝' file

echo '== 7) 日志 / 状态 / 备份权限 =='
out=$(LOG_DIR=$TMP/run/log BACKUP_ROOT=$TMP/run/backup STATE_DIR=$TMP/run/state \
      SRC_CACHE_DIR=$TMP/run/src WS_ROOT=$TMP/run/ws WS_TIMESTAMP=test DRY_RUN=0 \
      bash -c '
        . "$1/lib/common.sh"
        LOG_DIR=$2/run/log BACKUP_ROOT=$2/run/backup
        STATE_DIR=$2/run/state SRC_CACHE_DIR=$2/run/src
        WS_ROOT=$2/run/ws WS_TIMESTAMP=test
        log_info() { :; }; log_warn() { printf "warn:%s\n" "$*" >&2; }
        ws_prepare_runtime_dirs
        stat -c "%a %n" "$LOG_DIR" "$STATE_DIR" "$BACKUP_ROOT" "$WS_BACKUP_DIR" "$WS_LOG"
' _ "$ROOT" "$TMP" 2>&1)
has "$out" '750 ' '日志 / 状态目录 750'
eq "$(grep -c '^750 ' <<<"$out")" '2' '日志与状态目录各一条 750'
has "$out" '700 ' '备份根目录与本次目录 700'
eq "$(grep -c '^700 ' <<<"$out")" '2' '备份根与 run 目录各一条 700'
has "$out" '640 ' '日志文件 640'
eq "$(grep -c '^755 ' <<<"$out")" '0' '不再创建 755 目录'
eq "$(grep -c '^644 ' <<<"$out")" '0' '不再创建 644 日志'

echo
printf 'security-hardening: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
