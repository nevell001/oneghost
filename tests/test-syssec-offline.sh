#!/usr/bin/env bash
# ===========================================================================
# 离线回归：防火墙放行 / SELinux 适配
# ---------------------------------------------------------------------------
# 用桩程序模拟 firewalld、ufw、getenforce / getsebool / setsebool：
#   1) 能识别活动防火墙与 80/443 缺口，且只读函数不产生写入；
#   2) FIREWALL_AUTO_OPEN=yes 时永久放行并 reload，关闭时不写；
#   3) SELinux Enforcing 时开启 httpd_can_network_connect_db、登记并恢复站点标签；
#   4) Permissive / Disabled 不做任何写入。
# 用法：bash tests/test-syssec-offline.sh
# ===========================================================================
set -uo pipefail
# 离线测试可能在真实终端里被跑（selfcheck 直接执行脚本）：
# 被测函数里有 `[[ -t 0 ]]` 二次确认，没有这个开关会一直等输入。
# 实测在 openEuler 真机终端里 test-syssec 卡到 900s 超时。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/syssec.sh"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-syssec.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
BIN=$TMP/bin; mkdir -p "$BIN"
CALLS=$TMP/calls.log; : >"$CALLS"
OG_LOG=$TMP/ws.log; : >"$OG_LOG"
SAVED_PATH=$PATH
PATH=$BIN:$PATH

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
has()  { case ${3:-} in *"$2"*) ok "$1" ;; *) bad "$1（未出现：$2）" ;; esac; }
hasnt(){ case ${3:-} in *"$2"*) bad "$1（不应出现：$2）" ;; *) ok "$1" ;; esac; }
eq()   { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }

mkstub() {
    local name=$1 body=$2
    printf '#!/bin/sh\n%s\n' "$body" >"$BIN/$name"
    chmod +x "$BIN/$name"
}

clear_stubs() { rm -f "$BIN"/*; : >"$CALLS"; }

# 屏蔽宿主真实的防火墙工具（RHEL 系自带且常运行 firewalld）。
# clear_stubs 只清自己的桩目录，系统路径里的 firewall-cmd / ufw 仍然可见：
# syssec_firewall_backend 会先 `command -v firewall-cmd` 再问 systemctl，
# 真机 firewalld 处于 active 时永远返回 firewalld，测试却期望 ufw。
# 这里把「本测试进程内能否看到它们」限定为只看桩目录。
# 需要模拟宿主真实防火墙时设 OG_SYSSEC_HOST_FIREWALL=1。
if [[ ${OG_SYSSEC_HOST_FIREWALL:-0} != 1 ]]; then
    command() {
        if [[ $1 == -v ]]; then
            case ${2:-} in
                firewall-cmd|ufw|nft|iptables)
                    [[ -x $BIN/${2} ]] || return 1
                    printf '%s/%s\n' "$BIN" "$2"
                    return 0 ;;
            esac
        fi
        builtin command "$@"
    }
fi
DRY_RUN=0
FIREWALL_AUTO_OPEN=yes
SELINUX_AUTO_ADAPT=yes

echo '== 1) 无活动防火墙 =='
clear_stubs
eq '识别为 none' "$(syssec_firewall_backend)" 'none'
syssec_firewall_web_allowed; eq '无防火墙返回 2' "$?" '2'
has '状态点明云安全组/nftables' '云安全组' "$(syssec_firewall_status_text)"
syssec_firewall_open_web >/dev/null 2>&1
eq '无防火墙不产生写入' "$(wc -l <"$CALLS" | tr -d ' ')" '0'

echo '== 2) firewalld：检测缺口并放行 =='
clear_stubs
mkstub systemctl 'echo active'
mkstub firewall-cmd 'echo "firewall-cmd $*" >>"$OG_CALL_LOG"'
export OG_CALL_LOG=$CALLS
export FIREWALL_HTTP_OPEN=0 FIREWALL_HTTPS_OPEN=0
# 查询按文件开关返回，便于模拟缺口
cat >"$BIN/firewall-cmd" <<'STUB'
#!/bin/sh
echo "firewall-cmd $*" >>"$OG_CALL_LOG"
case "$*" in
    *--query-service=http*)  [ "${FIREWALL_HTTP_OPEN:-0}" = 1 ] ;;
    *--query-service=https*) [ "${FIREWALL_HTTPS_OPEN:-0}" = 1 ] ;;
    *) exit 0 ;;
esac
STUB
chmod +x "$BIN/firewall-cmd"
eq '识别 firewalld' "$(syssec_firewall_backend)" 'firewalld'
syssec_firewall_web_allowed; eq '缺口返回 1' "$?" '1'
: >"$CALLS"
syssec_firewall_open_web >/dev/null 2>&1
has '放行 http' '--permanent --add-service=http' "$(cat "$CALLS")"
has '放行 https' '--permanent --add-service=https' "$(cat "$CALLS")"
has 'reload 生效' '--reload' "$(cat "$CALLS")"
FIREWALL_HTTP_OPEN=1 FIREWALL_HTTPS_OPEN=1
syssec_firewall_web_allowed; eq '已放行返回 0' "$?" '0'
: >"$CALLS"
syssec_firewall_open_web >/dev/null 2>&1
hasnt '重复执行不再 add' '--add-service' "$(cat "$CALLS")"
FIREWALL_HTTP_OPEN=0 FIREWALL_HTTPS_OPEN=0
FIREWALL_AUTO_OPEN=no
: >"$CALLS"
syssec_firewall_open_web >/dev/null 2>&1
eq '关闭自动放行后不写' "$(wc -l <"$CALLS" | tr -d ' ')" '0'
FIREWALL_AUTO_OPEN=yes

echo '== 3) ufw：识别与放行 =='
clear_stubs
cat >"$BIN/ufw" <<'STUB'
#!/bin/sh
echo "ufw $*" >>"$OG_CALL_LOG"
if [ "$1" = status ]; then
    echo 'Status: active'
    [ "${UFW_WEB_OPEN:-0}" = 1 ] && printf '80/tcp ALLOW Anywhere\n443/tcp ALLOW Anywhere\n'
fi
exit 0
STUB
chmod +x "$BIN/ufw"
eq '识别 ufw' "$(syssec_firewall_backend)" 'ufw'
export UFW_WEB_OPEN=0
syssec_firewall_web_allowed; eq 'ufw 缺口返回 1' "$?" '1'
: >"$CALLS"
syssec_firewall_open_web >/dev/null 2>&1
has 'ufw 放行 80' 'allow 80/tcp' "$(cat "$CALLS")"
has 'ufw 放行 443' 'allow 443/tcp' "$(cat "$CALLS")"
export UFW_WEB_OPEN=1
syssec_firewall_web_allowed; eq 'ufw 已放行返回 0' "$?" '0'

echo '== 4) SELinux Enforcing：布尔值 + 站点标签 =='
clear_stubs
mkstub getenforce 'echo Enforcing'
mkstub getsebool 'echo "httpd_can_network_connect_db --> ${SEBOOL_STATE:-off}"'
mkstub setsebool 'echo "setsebool $*" >>"$OG_CALL_LOG"'
mkstub semanage 'echo "semanage $*" >>"$OG_CALL_LOG"'
mkstub restorecon 'echo "restorecon $*" >>"$OG_CALL_LOG"'
export OG_CALL_LOG=$CALLS
export SEBOOL_STATE=off
eq '识别 Enforcing' "$(syssec_selinux_state)" 'Enforcing'
syssec_selinux_enforcing && ok 'enforcing 判定为真' || bad 'enforcing 判定失败'
eq '读取布尔值' "$(syssec_selinux_db_boolean)" 'off'
: >"$CALLS"
syssec_selinux_apply >/dev/null 2>&1
has '开启 DB 连接布尔值' 'setsebool -P httpd_can_network_connect_db on' "$(cat "$CALLS")"
: >"$CALLS"
syssec_selinux_label_root /var/www/example.com >/dev/null 2>&1
has '登记站点目录上下文' 'httpd_sys_content_t /var/www/example.com(/.*)?' "$(cat "$CALLS")"
has 'restorecon 立即生效' 'restorecon -R /var/www/example.com' "$(cat "$CALLS")"
# 可写子目录：建站时应用还没解压进来，目录不存在也要建出来并打标签，
# 否则 WordPress / Laravel 放进来后上传、插件更新全被 SELinux 拒绝
# （真机实测：WordPress 报「无法创建目录 wp-content/uploads/2026/12」）。
_selroot=$TMP/selroot; rm -rf "$_selroot"; mkdir -p "$_selroot"
: >"$CALLS"
syssec_selinux_label_root "$_selroot" >/dev/null 2>&1
for _s in wp-content/uploads wp-content/cache wp-content/upgrade storage bootstrap/cache runtime var/cache var/log; do
    [[ -d "$_selroot/$_s" ]] && ok "自动创建可写目录 $_s" || bad "未创建可写目录 $_s"
done
has 'wp-content/uploads 标为可写' "httpd_sys_rw_content_t ${_selroot}/wp-content/uploads(/.*)?" "$(cat "$CALLS")"
has 'bootstrap/cache 标为可写' "httpd_sys_rw_content_t ${_selroot}/bootstrap/cache(/.*)?" "$(cat "$CALLS")"
rm -rf "$_selroot"
export SEBOOL_STATE=on
: >"$CALLS"
syssec_selinux_apply >/dev/null 2>&1
hasnt '已开启时不重复 setsebool' 'setsebool' "$(cat "$CALLS")"

echo '== 5) Permissive / Disabled 不写入 =='
clear_stubs
mkstub getenforce 'echo Permissive'
mkstub setsebool 'echo "setsebool $*" >>"$OG_CALL_LOG"'
mkstub semanage 'echo "semanage $*" >>"$OG_CALL_LOG"'
mkstub restorecon 'echo "restorecon $*" >>"$OG_CALL_LOG"'
export OG_CALL_LOG=$CALLS
: >"$CALLS"
syssec_selinux_apply >/dev/null 2>&1
syssec_selinux_label_root /var/www/example.com >/dev/null 2>&1
eq 'Permissive 不做写入' "$(wc -l <"$CALLS" | tr -d ' ')" '0'
clear_stubs
mkstub getenforce 'echo Disabled'
: >"$CALLS"
syssec_selinux_apply >/dev/null 2>&1
eq 'Disabled 不做写入' "$(wc -l <"$CALLS" | tr -d ' ')" '0'

echo '== 6) 敏感监听告警 / 放行失败回滚 =='
clear_stubs
mkstub systemctl 'echo active'
cat >"$BIN/firewall-cmd" <<'STUB'
#!/bin/sh
echo "firewall-cmd $*" >>"$OG_CALL_LOG"
case "$*" in
    *--query-service=http*)  exit 1 ;;
    *--query-service=https*) exit 1 ;;
    *--add-service=https*)   exit 1 ;;
    *) exit 0 ;;
esac
STUB
chmod +x "$BIN/firewall-cmd"
export OG_CALL_LOG=$CALLS
FIREWALL_AUTO_OPEN=yes
syssec_sensitive_listeners() { printf '6379|0.0.0.0\n'; }
: >"$CALLS"
out=$(syssec_firewall_open_web 2>&1); rc=$?
eq '存在暴露面时警告后继续尝试放行（放行失败返回 1）' "$rc" '1'
has '显著警告敏感端口' '6379' "$out"
has '说明放行不会关闭该端口' '不会关闭这些端口' "$out"
has '回滚已添加的 http 规则' '--remove-service=http' "$(cat "$CALLS")"
has '回滚后 reload' '--reload' "$(cat "$CALLS")"

PATH=$SAVED_PATH
printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
