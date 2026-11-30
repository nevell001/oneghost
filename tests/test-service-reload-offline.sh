#!/usr/bin/env bash
# ===========================================================================
# tests/test-service-reload-offline.sh —— service_ctl 的重载策略
# ---------------------------------------------------------------------------
# 1) enable-reload：已运行 -> reload，未运行 -> start，不 restart；
# 2) enable-now 仍保持「已运行则 restart」的安装语义；
# 3) 非 systemd 环境回退 service reload / start。
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-svc.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ ${2:-} == "${3:-}" ]]; then ok "$1"; else bad "$1（期望 '${3:-}'，实际 '${2:-}'）"; fi; }
has() { case ${3:-} in *"$2"*) ok "$1" ;; *) bad "$1（未出现：$2）" ;; esac; }
hasnt() { case ${3:-} in *"$2"*) bad "$1（不应出现：$2）" ;; *) ok "$1" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"

OG_LOG=$TMP/ws.log; : >"$OG_LOG"
DRY_RUN=0
SYSLOG=$TMP/systemctl.log; SVC_LOG=$TMP/service.log
: >"$SYSLOG"; : >"$SVC_LOG"
HAS_SYSTEMD=1
ACTIVE_RC=0
RELOAD_FAIL=0
has_systemd() { [[ ${HAS_SYSTEMD:-1} == 1 ]]; }
systemctl() {
    printf '%s\n' "$*" >>"$SYSLOG"
    [[ $1 == is-active ]] && return "${ACTIVE_RC:-0}"
    return 0
}
service() {
    printf '%s\n' "$*" >>"$SVC_LOG"
    [[ $2 == reload && ${RELOAD_FAIL:-0} == 1 ]] && return 1
    return 0
}

reset_logs() {
    : >"$SYSLOG"; : >"$SVC_LOG"
    HAS_SYSTEMD=1; ACTIVE_RC=0; RELOAD_FAIL=0
}

echo '== 1) systemd：已运行 -> reload =='
reset_logs
service_ctl enable-reload php8.4-fpm
eq '返回 0' "$?" '0'
log=$(cat "$SYSLOG")
has 'daemon-reload' 'daemon-reload' "$log"
has '设置开机自启' 'enable php8.4-fpm' "$log"
has '执行 reload' 'reload php8.4-fpm' "$log"
hasnt '不 restart' 'restart php8.4-fpm' "$log"
hasnt '不 start' 'start php8.4-fpm' "$log"

echo '== 2) systemd：未运行 -> start =='
reset_logs
ACTIVE_RC=1
service_ctl enable-reload php8.4-fpm
log=$(cat "$SYSLOG")
has '未运行时 start' 'start php8.4-fpm' "$log"
hasnt '未运行时仍不 restart' 'restart php8.4-fpm' "$log"
hasnt '未运行时也不 reload' 'reload php8.4-fpm' "$log"

echo '== 3) enable-now 保持安装语义（已运行则 restart）=='
reset_logs
service_ctl enable-now php8.4-fpm
log=$(cat "$SYSLOG")
has 'enable-now 仍 restart' 'restart php8.4-fpm' "$log"
hasnt 'enable-now 不 reload' 'reload php8.4-fpm' "$log"

echo '== 4) 非 systemd：reload 失败回退 start =='
HAS_SYSTEMD=0; RELOAD_FAIL=1
: >"$SVC_LOG"
service_ctl enable-reload php8.4-fpm
svc=$(cat "$SVC_LOG")
has '先尝试 reload' 'php8.4-fpm reload' "$svc"
has 'reload 失败后 start' 'php8.4-fpm start' "$svc"

echo '== 5) vhost 使用 enable-reload =='
has 'vhost 调用 enable-reload' 'service_ctl enable-reload' "$(cat "$ROOT/lib/vhost.sh")"

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
