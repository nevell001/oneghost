#!/usr/bin/env bash
# ===========================================================================
# tests/test-system-baseline-offline.sh —— 系统基线：sysctl / swap / 安全更新
# ---------------------------------------------------------------------------
# 锁死几件容易回退的事：
#   1) sysctl 只写托管文件，用户自定义文件不覆盖；关闭时可清理托管文件；
#   2) swap 幂等：重复执行不重复写 fstab，托管条目重复时自动去重；
#   3) 用户自己的 fstab swap 条目与 sysctl 文件不被误删；
#   4) dry-run 零写入；
#   5) 自动安全更新只写托管配置（RHEL 用 drop-in，不改发行版配置），可关闭；
#   6) health 能提示待安装的安全更新；
#   7) 卸载计划包含托管 sysctl / swap / 安全更新，且只清理托管内容。
#
# 用法：bash tests/test-system-baseline-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-sysbase.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
# 最小 Debian 容器没有 sysctl；放一个假命令，保证测试验证的是调用逻辑而不是宿主机工具。
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 0\n' >"$TMP/bin/sysctl"
chmod +x "$TMP/bin/sysctl"
# journalctl 只用于断言 --vacuum-size 被调用，不碰宿主机真实 journal。
{
    printf '#!/bin/sh\n'
    printf 'printf "%%s\\n" "$*" >>"%s"\n' "$TMP/journalctl.log"
} >"$TMP/bin/journalctl"
chmod +x "$TMP/bin/journalctl"
PATH="$TMP/bin:$PATH"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ ${2:-} == "${3:-}" ]]; then ok "$1"; else bad "$1（期望 '${3:-}'，实际 '${2:-}'）"; fi; }
has() { case ${2:-} in *"$3"*) ok "$1" ;; *) bad "$1（未出现：$3）" ;; esac; }
hasnt() { case ${2:-} in *"$3"*) bad "$1（不应出现：$3）" ;; *) ok "$1" ;; esac; }
count_has() { local f=$1 s=$2 n; n=$(grep -Fc -- "$s" "$f" 2>/dev/null || true); printf '%s' "${n:-0}"; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/sysbaseline.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/health.sh"

OG_LOG=$TMP/ws.log
: >"$OG_LOG"
OG_BACKUP_DIR=$TMP/backups
STATE_DIR=$TMP/state
SYSBASE_SYSCTL_FILE=$TMP/etc/99-oneghost.conf
SYSBASE_FSTAB=$TMP/etc/fstab
SYSBASE_SWAPFILE=$TMP/swapfile.oneghost
SYSBASE_APT_CONF=$TMP/etc/99-oneghost-security
SYSBASE_DNF_CONF=$TMP/etc/automatic.conf.oneghost
SYSBASE_DNF_DROPIN=$TMP/etc/dnf-automatic.dropin
SYSBASE_JOURNALD_DROPIN=$TMP/etc/journald-99-oneghost.conf
OUT=$TMP/out
RUN_LOG=$TMP/run.log
SYSTEMCTL_LOG=$TMP/systemctl.log

SYSCTL_TUNE=yes
SWAP_SIZE=''
AUTO_SECURITY_UPDATES=no
PKG_MGR=apt
OS_FAMILY=debian
DRY_RUN=0
SWAP_ACTIVE=0
PKG_MISSING=0
UNIT_ENABLED=1          # 1 = 未启用（systemctl is-enabled 返回非 0）
FAKE_SEC_COUNT=0

# ---- 可控接缝 --------------------------------------------------------------
has_systemd() { return 0; }
ensure_os() { :; }
pkg_installed() { [[ ${PKG_MISSING:-0} == 1 ]] && return 1; return 0; }
_sysbase_swap_active() { [[ ${SWAP_ACTIVE:-0} == 1 ]]; }
systemctl() {
    printf 'systemctl %s\n' "$*" >>"$SYSTEMCTL_LOG"
    case ${1:-} in
        is-enabled) return "${UNIT_ENABLED:-1}" ;;
    esac
    return 0
}
run_nofail() {
    printf 'run %s\n' "$*" >>"$RUN_LOG"
    case ${1:-} in
        fallocate)
            if [[ ${2:-} == -l ]]; then
                truncate -s "${3:-0}" "${4:-}"
            fi
            ;;
        dd|mkswap|sysctl) : ;;
        systemctl) systemctl "${@:2}" ;;
        swapon)  SWAP_ACTIVE=1 ;;
        swapoff) SWAP_ACTIVE=0 ;;
        pkg_install_raw) [[ ${PKG_MISSING:-0} == 1 ]] && PKG_MISSING=0 ;;
        *) "$@" >/dev/null 2>&1 || true ;;
    esac
    return 0
}
_health_security_updates_count() {
    [[ -n ${FAKE_SEC_COUNT:-} ]] || return 1
    printf '%s' "$FAKE_SEC_COUNT"
}

reset_env() {
    rm -rf "$TMP/etc" "$TMP/state" "$TMP/backups" "$TMP/swapfile.oneghost" "$OUT"
    mkdir -p "$TMP/etc"
    printf '# /etc/fstab\nUUID=root / ext4 defaults 0 1\n' >"$SYSBASE_FSTAB"
    : >"$RUN_LOG"
    : >"$SYSTEMCTL_LOG"
    : >"$OG_LOG"
    : >"$OUT"
    SYSCTL_TUNE=yes
    SWAP_SIZE=''
    AUTO_SECURITY_UPDATES=no
    JOURNAL_MAX_USE=500M
    PKG_MGR=apt
    DRY_RUN=0
    SWAP_ACTIVE=0
    PKG_MISSING=0
    UNIT_ENABLED=1
    FAKE_SEC_COUNT=0
    : >"$TMP/journalctl.log"
    OG_BACKUP_DIR=$TMP/backups
    OG_CHANGED_DST=()
    OG_CHANGED_BAK=()
}
reset_env

# shellcheck disable=SC1091
. "$ROOT/lib/uninstall.sh"

# ===========================================================================
echo '== 1) sysctl：托管文件 / 应用 / 幂等 / 用户文件不覆盖 =='
reset_env
sysbase_apply_sysctl >"$OUT" 2>&1
eq 'sysctl 应用返回 0' "$?" 0
[[ -f $SYSBASE_SYSCTL_FILE ]] && ok '已生成托管 sysctl 文件' || bad '未生成托管 sysctl 文件'
SYSCTL_TEXT=$(cat "$SYSBASE_SYSCTL_FILE" 2>/dev/null || true)
has '文件带托管标记' "$SYSCTL_TEXT" "$MANAGED_MARKER"
# overcommit 只在需要 Redis 时写入（SYSCTL_OVERCOMMIT_FOR_REDIS=auto）：
# 本用例没有 Redis，默认不出现；显式 yes 时必须出现。
if grep -q 'vm.overcommit_memory = 1' <<<"$SYSCTL_TEXT"; then
    bad '未装 Redis 时不应写入 vm.overcommit_memory'
else
    ok '未装 Redis 时不写 vm.overcommit_memory'
fi
SYSCTL_OVERCOMMIT_FOR_REDIS=yes sysbase_apply_sysctl >"$OUT" 2>&1
if grep -q 'vm.overcommit_memory = 1' "$SYSBASE_SYSCTL_FILE" 2>/dev/null; then
    ok '显式 yes 时写入 overcommit'
else
    bad '显式 yes 时未写入 overcommit'
fi
SYSCTL_OVERCOMMIT_FOR_REDIS=auto sysbase_apply_sysctl >"$OUT" 2>&1
has 'somaxconn 已设置' "$SYSCTL_TEXT" 'net.core.somaxconn = 65535'
has 'SYN 队列已设置' "$SYSCTL_TEXT" 'net.ipv4.tcp_max_syn_backlog = 65535'
has 'fs.file-max 已设置' "$SYSCTL_TEXT" 'fs.file-max = 1048576'
has 'swappiness 已设置' "$SYSCTL_TEXT" 'vm.swappiness = 10'
has '立即应用 sysctl' "$(cat "$RUN_LOG")" "sysctl -p $SYSBASE_SYSCTL_FILE"

before=$(cksum "$SYSBASE_SYSCTL_FILE" 2>/dev/null)
sysbase_apply_sysctl >"$OUT" 2>&1
has '第二次执行提示无变化' "$(cat "$OUT")" '配置无变化，跳过'
eq '第二次执行文件不变' "$(cksum "$SYSBASE_SYSCTL_FILE" 2>/dev/null)" "$before"

reset_env
printf 'kernel.test = 1\n' >"$SYSBASE_SYSCTL_FILE"
sysbase_apply_sysctl >"$OUT" 2>&1
eq '用户 sysctl 文件不被覆盖' "$(cat "$SYSBASE_SYSCTL_FILE")" 'kernel.test = 1'
[[ -f ${SYSBASE_SYSCTL_FILE}.oneghost.dist ]] && ok '保留了 .oneghost.dist 参考文件' || bad '缺少 .oneghost.dist'
hasnt '用户文件不执行 sysctl -p' "$(cat "$RUN_LOG")" 'sysctl -p'

reset_env
sysbase_apply_sysctl >/dev/null 2>&1
SYSCTL_TUNE=no
sysbase_apply_sysctl >"$OUT" 2>&1
[[ ! -e $SYSBASE_SYSCTL_FILE ]] && ok 'SYSCTL_TUNE=no 清理托管文件' || bad 'SYSCTL_TUNE=no 未清理托管文件'
has '关闭提示' "$(cat "$OUT")" 'SYSCTL_TUNE=no'

# ===========================================================================
echo '== 2) swap：创建 / 启用 / fstab 幂等与去重 =='
reset_env
SWAP_SIZE=64M
sysbase_apply_swap >"$OUT" 2>&1
eq 'swap 应用返回 0' "$?" 0
[[ -f $SYSBASE_SWAPFILE ]] && ok '已创建 swapfile' || bad '未创建 swapfile'
eq 'swapfile 大小正确' "$(stat -c %s "$SYSBASE_SWAPFILE" 2>/dev/null || echo 0)" '67108864'
eq 'fstab 托管条目 1 条' "$(count_has "$SYSBASE_FSTAB" "$MANAGED_MARKER")" '1'
eq '记录 swapfile 状态' "$(state_get sysbase-swapfile 2>/dev/null)" "$SYSBASE_SWAPFILE"
has '执行 swapon' "$(cat "$RUN_LOG")" "swapon $SYSBASE_SWAPFILE"

sysbase_apply_swap >/dev/null 2>&1
eq '重复执行 fstab 仍 1 条' "$(count_has "$SYSBASE_FSTAB" "$MANAGED_MARKER")" '1'

printf '%s\n' "$(_sysbase_fstab_swap_line "$SYSBASE_SWAPFILE")" >>"$SYSBASE_FSTAB"
eq '预置重复托管条目' "$(count_has "$SYSBASE_FSTAB" "$MANAGED_MARKER")" '2'
sysbase_apply_swap >/dev/null 2>&1
eq '重复托管条目被去重' "$(count_has "$SYSBASE_FSTAB" "$MANAGED_MARKER")" '1'

reset_env
printf '/swapfile.customer none swap sw 0 0\n' >>"$SYSBASE_FSTAB"
SWAP_SIZE=32M
sysbase_apply_swap >/dev/null 2>&1
has '用户 swap 条目保留' "$(cat "$SYSBASE_FSTAB")" '/swapfile.customer none swap sw 0 0'
eq '新增托管条目 1 条' "$(count_has "$SYSBASE_FSTAB" "$MANAGED_MARKER")" '1'

reset_env
DRY_RUN=1
SWAP_SIZE=64M
sysbase_apply_swap >"$OUT" 2>&1
[[ ! -e $SYSBASE_SWAPFILE ]] && ok 'dry-run 不创建 swapfile' || bad 'dry-run 创建了 swapfile'
eq 'dry-run 不写 fstab' "$(count_has "$SYSBASE_FSTAB" "$MANAGED_MARKER")" '0'
[[ ! -e $STATE_DIR/state/sysbase-swapfile ]] && ok 'dry-run 不写状态' || bad 'dry-run 写了状态'
has 'dry-run 提示' "$(cat "$OUT")" '[dry-run]'

reset_env
printf '/swapfile.customer none swap sw 0 0\n' >>"$SYSBASE_FSTAB"
SWAP_SIZE=64M
sysbase_apply_swap >/dev/null 2>&1
sysbase_remove_swap >"$OUT" 2>&1
eq '卸载后 swap 已关闭' "${SWAP_ACTIVE:-0}" '0'
eq '卸载后移除托管 fstab 条目' "$(count_has "$SYSBASE_FSTAB" "$MANAGED_MARKER")" '0'
has '卸载后保留用户 fstab 条目' "$(cat "$SYSBASE_FSTAB")" '/swapfile.customer'
[[ ! -e $SYSBASE_SWAPFILE ]] && ok '卸载后删除 swapfile' || bad '卸载后未删除 swapfile'
[[ ! -e $STATE_DIR/state/sysbase-swapfile ]] && ok '卸载后清理 swap 状态' || bad '卸载后残留 swap 状态'
has '卸载提示 fstab 清理' "$(cat "$OUT")" '已移除 fstab 托管 swap 条目'

# ===========================================================================
echo '== 3) 自动安全更新（Debian / RHEL 托管配置）=='
reset_env
AUTO_SECURITY_UPDATES=yes
sysbase_apply_security_updates >"$OUT" 2>&1
[[ -f $SYSBASE_APT_CONF ]] && ok '已生成 APT 托管配置' || bad '未生成 APT 托管配置'
APT_TEXT=$(cat "$SYSBASE_APT_CONF" 2>/dev/null || true)
has 'APT 带托管标记' "$APT_TEXT" "$MANAGED_MARKER"
has 'APT 启用周期执行' "$APT_TEXT" 'APT::Periodic::Unattended-Upgrade "1";'
has 'APT 不自动重启' "$APT_TEXT" 'Unattended-Upgrade::Automatic-Reboot "false";'
has 'APT 仅安全源' "$APT_TEXT" 'Debian-Security'
eq 'APT 状态记录' "$(state_get sysbase-security 2>/dev/null)" 'unattended-upgrades'
has '启用 unattended-upgrades' "$(cat "$SYSTEMCTL_LOG")" 'enable --now unattended-upgrades.service'

reset_env
PKG_MISSING=1
AUTO_SECURITY_UPDATES=yes
sysbase_apply_security_updates >/dev/null 2>&1
has '缺失时安装 unattended-upgrades' "$(cat "$RUN_LOG")" 'pkg_install_raw unattended-upgrades'

reset_env
mkdir -p "$(dirname "$SYSBASE_APT_CONF")"
printf 'user apt config\n' >"$SYSBASE_APT_CONF"
AUTO_SECURITY_UPDATES=yes
sysbase_apply_security_updates >"$OUT" 2>&1
eq '用户 APT 配置不覆盖' "$(cat "$SYSBASE_APT_CONF")" 'user apt config'
has '提示无托管标记' "$(cat "$OUT")" '无托管标记'
[[ -z $(state_get sysbase-security 2>/dev/null) ]] && ok '不记录安全更新状态' || bad '错误记录了状态'

reset_env
AUTO_SECURITY_UPDATES=yes
sysbase_apply_security_updates >/dev/null 2>&1
AUTO_SECURITY_UPDATES=no
sysbase_apply_security_updates >"$OUT" 2>&1
[[ ! -e $SYSBASE_APT_CONF ]] && ok '关闭后删除 APT 托管配置' || bad '关闭后未删除 APT 配置'
[[ -z $(state_get sysbase-security 2>/dev/null) ]] && ok '关闭后清理状态' || bad '关闭后状态残留'

reset_env
PKG_MGR=dnf
UNIT_ENABLED=1
AUTO_SECURITY_UPDATES=yes
sysbase_apply_security_updates >/dev/null 2>&1
[[ -f $SYSBASE_DNF_CONF ]] && ok '已生成 dnf 托管配置' || bad '未生成 dnf 配置'
DNF_TEXT=$(cat "$SYSBASE_DNF_CONF" 2>/dev/null || true)
has 'dnf 仅安全更新' "$DNF_TEXT" 'upgrade_type = security'
has 'dnf 应用更新' "$DNF_TEXT" 'apply_updates = yes'
has 'dnf 不自动重启' "$DNF_TEXT" 'reboot = never'
[[ -f $SYSBASE_DNF_DROPIN ]] && ok '已生成 dnf-automatic drop-in' || bad '未生成 drop-in'
has 'drop-in 指向托管配置' "$(cat "$SYSBASE_DNF_DROPIN" 2>/dev/null || true)" "$SYSBASE_DNF_CONF"
eq 'dnf 状态记录' "$(state_get sysbase-security 2>/dev/null)" 'dnf-automatic'
eq '脚本启用的 timer 记录为 owned' "$(state_get sysbase-security-timer 2>/dev/null)" 'owned'
has '启用 dnf-automatic.timer' "$(cat "$SYSTEMCTL_LOG")" 'enable --now dnf-automatic.timer'
AUTO_SECURITY_UPDATES=no
sysbase_apply_security_updates >/dev/null 2>&1
[[ ! -e $SYSBASE_DNF_CONF && ! -e $SYSBASE_DNF_DROPIN ]] && ok '关闭后删除 dnf 托管配置' || bad '关闭后 dnf 配置残留'
has '关闭脚本启用的 timer' "$(cat "$SYSTEMCTL_LOG")" 'disable --now dnf-automatic.timer'

reset_env
PKG_MGR=dnf
UNIT_ENABLED=0
AUTO_SECURITY_UPDATES=yes
sysbase_apply_security_updates >/dev/null 2>&1
eq '原有 timer 记录为 preexisting' "$(state_get sysbase-security-timer 2>/dev/null)" 'preexisting'
AUTO_SECURITY_UPDATES=no
sysbase_apply_security_updates >/dev/null 2>&1
hasnt '不关闭原本已启用的 timer' "$(cat "$SYSTEMCTL_LOG")" 'disable --now dnf-automatic.timer'

# ===========================================================================
echo '== 3b) journald 上限：托管 drop-in / 立即生效 / 可关闭 =='
reset_env
JOURNAL_MAX_USE=500M
sysbase_apply_journald >"$OUT" 2>&1
eq 'journald 应用返回 0' "$?" 0
[[ -f $SYSBASE_JOURNALD_DROPIN ]] && ok '已生成 journald drop-in' || bad '未生成 journald drop-in'
JTEXT=$(cat "$SYSBASE_JOURNALD_DROPIN" 2>/dev/null || true)
has 'drop-in 带托管标记' "$JTEXT" "$MANAGED_MARKER"
has 'drop-in 写入 SystemMaxUse' "$JTEXT" 'SystemMaxUse=500M'
has '重载 systemd-journald' "$(cat "$RUN_LOG")" 'systemctl reload systemd-journald'
has '按新上限 vacuum 旧归档' "$(cat "$TMP/journalctl.log")" '--vacuum-size=500M'

JOURNAL_MAX_USE=1G
sysbase_apply_journald >"$OUT" 2>&1
has '上限可改大' "$(cat "$SYSBASE_JOURNALD_DROPIN")" 'SystemMaxUse=1G'

JOURNAL_MAX_USE=bad
sysbase_apply_journald >"$OUT" 2>&1
has '非法值回落默认并告警' "$(cat "$OUT")" '回退 500M'
has '回落值已写入' "$(cat "$SYSBASE_JOURNALD_DROPIN")" 'SystemMaxUse=500M'

reset_env
JOURNAL_MAX_USE=500M
sysbase_apply_journald >/dev/null 2>&1
JOURNAL_MAX_USE=none
sysbase_apply_journald >"$OUT" 2>&1
[[ ! -e $SYSBASE_JOURNALD_DROPIN ]] && ok 'none 删除托管 drop-in' || bad 'none 未删除 drop-in'
has '关闭提示' "$(cat "$OUT")" '未启用'

reset_env
JOURNAL_MAX_USE=500M
sysbase_apply_journald >/dev/null 2>&1
JOURNAL_MAX_USE=''
sysbase_apply_journald >/dev/null 2>&1
[[ ! -e $SYSBASE_JOURNALD_DROPIN ]] && ok '显式空值同样关闭' || bad '显式空值未关闭'

reset_env
JOURNAL_MAX_USE=500M
sysbase_apply_journald >/dev/null 2>&1
DRY_RUN=1
JOURNAL_MAX_USE=none
sysbase_apply_journald >/dev/null 2>&1
[[ -e $SYSBASE_JOURNALD_DROPIN ]] && ok 'dry-run 不删除托管 drop-in' || bad 'dry-run 删除了 drop-in'
DRY_RUN=0

reset_env
mkdir -p "$(dirname "$SYSBASE_JOURNALD_DROPIN")"
printf '[Journal]\nSystemMaxUse=2G\n' >"$SYSBASE_JOURNALD_DROPIN"
JOURNAL_MAX_USE=500M
sysbase_apply_journald >"$OUT" 2>&1
eq '用户 drop-in 不被覆盖' "$(cat "$SYSBASE_JOURNALD_DROPIN")" $'[Journal]\nSystemMaxUse=2G'
has '提示未应用脚本上限' "$(cat "$OUT")" '用户自定义'

reset_env
DRY_RUN=1
JOURNAL_MAX_USE=500M
sysbase_apply_journald >"$OUT" 2>&1
[[ ! -e $SYSBASE_JOURNALD_DROPIN ]] && ok 'dry-run 不写 drop-in' || bad 'dry-run 写了 drop-in'
DRY_RUN=0

# ===========================================================================
echo '== 4) health：待安装安全更新提示 =='
reset_env
AUTO_SECURITY_UPDATES=no
health_reset
health_check_updates
eq '未启用时跳过' "${HEALTH_STATUS[0]:-}" 'skip'

AUTO_SECURITY_UPDATES=yes
state_set sysbase-security unattended-upgrades
FAKE_SEC_COUNT=3
health_reset
health_check_updates
eq '有更新时告警' "${HEALTH_STATUS[0]:-}" 'warn'
has '告警详情含数量' "${HEALTH_DETAILS[0]:-}" '3'

FAKE_SEC_COUNT=0
health_reset
health_check_updates
eq '无更新时正常' "${HEALTH_STATUS[0]:-}" 'ok'

FAKE_SEC_COUNT=''
health_reset
health_check_updates
eq '索引不可读时跳过' "${HEALTH_STATUS[0]:-}" 'skip'

# ===========================================================================
echo '== 5) 卸载计划：只列托管内容 =='
reset_env
sysbase_apply_sysctl >/dev/null 2>&1
SWAP_SIZE=64M
sysbase_apply_swap >/dev/null 2>&1
AUTO_SECURITY_UPDATES=yes
sysbase_apply_security_updates >/dev/null 2>&1
JOURNAL_MAX_USE=500M
sysbase_apply_journald >/dev/null 2>&1
UN_ITEMS=()
UN_KEEP=()
UN_STATES=()
UN_SEEN='|'
un_plan_baseline
plan=$(printf '%s\n' "${UN_ITEMS[@]-}")
has '计划含托管 sysctl' "$plan" "file|oneghost|$SYSBASE_SYSCTL_FILE"
has '计划含 swap 清理' "$plan" 'baseline|oneghost|'
has '计划含安全更新清理' "$plan" 'baseline-security|oneghost|auto-security-updates'
has '计划含 journald 上限清理' "$plan" "file|oneghost|$SYSBASE_JOURNALD_DROPIN"
has '计划登记 swap 状态清理' "${UN_STATES[*]-}" 'sysbase-swapfile'
has '计划登记安全更新状态清理' "${UN_STATES[*]-}" 'sysbase-security'

reset_env
printf 'kernel.test = 1\n' >"$SYSBASE_SYSCTL_FILE"
UN_ITEMS=()
UN_KEEP=()
UN_STATES=()
UN_SEEN='|'
un_plan_baseline
hasnt '用户 sysctl 不进卸载计划' "$(printf '%s\n' "${UN_ITEMS[@]-}")" "$SYSBASE_SYSCTL_FILE"

# ===========================================================================
echo '== 6) 接线与文档 =='
ONEGHOST_TEXT=$(cat "$ROOT/oneghost" 2>/dev/null || true)
SELFUPDATE_TEXT=$(cat "$ROOT/lib/selfupdate.sh" 2>/dev/null || true)
UNINSTALL_TEXT=$(cat "$ROOT/lib/uninstall.sh" 2>/dev/null || true)
HEALTH_TEXT=$(cat "$ROOT/lib/health.sh" 2>/dev/null || true)
CONFIG_TEXT=$(cat "$ROOT/config/versions.conf" 2>/dev/null || true)
CONFIG_CMD_TEXT=$(cat "$ROOT/lib/config_cmd.sh" 2>/dev/null || true)
README_TEXT=$(cat "$ROOT/README.md" 2>/dev/null || true)
has '主入口加载 sysbaseline' "$ONEGHOST_TEXT" 'sysbaseline'
has '安装流程调用系统基线' "$ONEGHOST_TEXT" 'sysbase_apply_all'
has 'refresh 重建系统基线' "$SELFUPDATE_TEXT" 'sysbase_apply_all'
has '卸载计划包含系统基线' "$UNINSTALL_TEXT" 'un_plan_baseline'
has 'health 检查安全更新' "$HEALTH_TEXT" 'health_check_updates'
has '配置含 SYSCTL_TUNE' "$CONFIG_TEXT" 'SYSCTL_TUNE='
has '配置含 SWAP_SIZE' "$CONFIG_TEXT" 'SWAP_SIZE='
has '配置含 AUTO_SECURITY_UPDATES' "$CONFIG_TEXT" 'AUTO_SECURITY_UPDATES='
has '配置含 JOURNAL_MAX_USE' "$CONFIG_TEXT" 'JOURNAL_MAX_USE='
has 'config show 含系统基线分组' "$CONFIG_CMD_TEXT" '系统基线'
has 'config show 含日志保留分组' "$CONFIG_CMD_TEXT" '日志保留'
has '系统基线入口包含 journald' "$(cat "$ROOT/lib/sysbaseline.sh")" 'sysbase_apply_journald'
has 'README 提及系统基线' "$README_TEXT" '系统基线'
has 'README 提及 journald 上限' "$README_TEXT" 'journald'

printf '\nPASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
