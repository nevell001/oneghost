#!/usr/bin/env bash
# 离线回归：refresh --vhosts 只重建带托管标记的站点，并按状态传参。
set -uo pipefail
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-refresh-vhosts.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == ${2:-} ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }

NGINX_VHOST_DIR=$TMP/vhost
STATE_DIR=$TMP/state
mkdir -p "$NGINX_VHOST_DIR" "$STATE_DIR/state"
PHP_VERSION_DEFAULT=8.4
CALLS=$TMP/calls
: >"$CALLS"

is_managed() { head -n 1 "$1" 2>/dev/null | grep -qF 'Managed by oneghost'; }
vhost_file_domain() { local f=${1##*/}; printf '%s' "${f%.conf}"; }
log_step() { :; }
log_warn() { :; }
log_info() { :; }
state_get() {
    case ${1:-} in
        vhost-a.com-root)     printf '%s' "$TMP/www/a.com" ;;
        vhost-a.com-phpver)   printf '%s' '8.4' ;;
        vhost-a.com-static)   printf '%s' '0' ;;
        vhost-a.com-php-pool) printf '%s' 'yes' ;;
        vhost-a.com-rewrite)  printf '%s' 'wordpress' ;;
        *) printf '' ;;
    esac
}
vhost_add() {
    printf '%s|%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5" "$6" >>"$CALLS"
    [[ ${VHOST_ADD_RC:-0} -eq 0 ]]
}

# shellcheck disable=SC1091
. "$ROOT/lib/selfupdate.sh"

printf 'Managed by oneghost — DO NOT EDIT\n' >"$NGINX_VHOST_DIR/a.com.conf"
printf 'user vhost\n' >"$NGINX_VHOST_DIR/user.conf"

ws_refresh_managed_vhosts
eq "$?" '0' '托管 vhost 重建返回 0'
eq "$(wc -l <"$CALLS")" '1' '只重建带托管标记的站点'
eq "$(cat "$CALLS")" "a.com|$TMP/www/a.com|8.4|0|yes|wordpress" '按状态传域名/root/PHP/静态/pool/伪静态'

: >"$CALLS"
VHOST_ADD_RC=1 ws_refresh_managed_vhosts
eq "$?" '1' 'vhost_add 失败时返回非 0'

printf '\n合计：%d 通过 / %d 失败\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
