#!/usr/bin/env bash
# ===========================================================================
# tests/test-fail2ban-offline.sh —— fail2ban：配置 / jail 渲染 / 开关 / 归属
# ---------------------------------------------------------------------------
# 不联网、不需要 root、不写系统目录：
#   * FAIL2BAN_JAIL_FILE / STATE_DIR / OG_LOG / OG_BACKUP_DIR 全部指向 mktemp 目录；
#   * 包管理器、服务启停与 SSH 登录方式探测全部打桩；
#   * 假 fail2ban-client 只输出版本号，用于版本探测与归属展示。
# 覆盖：
#   1) 配置默认值与组件注册；
#   2) 配置校验：开关 / ignoreip / 时间 / 重试 / jail 白名单 / 路径；
#   3) jail 渲染：托管标记、DEFAULT、ignoreip、三个默认 jail、缺服务自动跳过；
#   4) dry-run 零写入；
#   5) FAIL2BAN_ENABLE=no：装包 + 写 jail + 停用服务；
#   6) 幂等：重复安装不重复装包；开启后状态 / 服务启动；
#   7) SSH 密码登录未关闭时中止，密钥登录 / --force 才允许开启；
#   8) 卸载：只停本脚本安装的服务、卸本脚本安装的包、删托管 jail。
#
# 用法：bash tests/test-fail2ban-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-fail2ban.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }
# 用 stdin 传内容：内容超过约 128KB 时 <<<"$1" 会变成 grep 的命令行参数，
# 触发 "Argument list too long"，断言全部失败且原因极难看出
# （实测 oneghost 长到 132KB 后多个测试同时挂掉）。
# 两个坑叠在一起，必须同时避开：
#  1) <<<"$1" 在内容 >128KB 时变成 grep 命令行参数 → "Argument list too long"
#  2) `printf | grep -q` 在 pipefail 下：grep 命中即退出，printf 收到 SIGPIPE(141)，
#     管道整体判为失败 → 断言反向失败（看起来像「内容里没有」，实际是有的）
# 因此用 here-string 换成变量 + grep 直接读文件/stdin，不参与管道状态。
has() {
    local _content=${1:-} _pat=$2 _name=$3
    local _tmp
    _tmp=$(mktemp "${TMPDIR:-/tmp}/ws-assert.XXXXXX") || { bad "$_name（临时文件创建失败）"; return; }
    printf '%s' "$_content" >"$_tmp"
    if grep -qF -- "$_pat" "$_tmp"; then ok "$_name"; else bad "$_name（输出里没有：$_pat）"; fi
    rm -f "$_tmp"
}
hasnt() { if grep -qF -- "$2" <<<"${1:-}"; then bad "$3（不应出现：$2）"; else ok "$3"; fi; }
yes_path() { if [[ -e $2 ]]; then ok "$1"; else bad "$1（不存在：$2）"; fi; }
no_path()  { if [[ -e $2 ]]; then bad "$1（不应存在：$2）"; else ok "$1"; fi; }

# shellcheck source=/dev/null
. "$ROOT/lib/common.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/components.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/fail2ban.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/uninstall.sh"
# shellcheck source=/dev/null
. "$ROOT/config/versions.conf"

echo '== 0) config/versions.conf =='
eq "$FAIL2BAN_ENABLE" 'no' '默认不启用服务'
eq "$FAIL2BAN_IGNOREIP" '127.0.0.1/8 ::1' '默认 ignoreip 保留本机'
eq "$FAIL2BAN_BANTIME" '1h' '默认封禁时长'
eq "$FAIL2BAN_FINDITIME" '10m' '默认统计窗口'
eq "$FAIL2BAN_MAXRETRY" '5' '默认重试阈值'
eq "$FAIL2BAN_JAILS" 'sshd nginx-http-auth nginx-limit-req' '默认 jail 清单'
eq "$FAIL2BAN_JAIL_FILE" '/etc/fail2ban/jail.d/99-oneghost.local' '托管 jail 路径'

# ===========================================================================
# 隔离环境
# ===========================================================================
export FAIL2BAN_JAIL_FILE="$TMP/etc/fail2ban/jail.d/99-oneghost.local"
export STATE_DIR="$TMP/state"
export OG_LOG="$TMP/oneghost.log"
export OG_BACKUP_DIR="$TMP/backup"
mkdir -p "$TMP/bin" "$STATE_DIR/state" "$OG_BACKUP_DIR"
: >"$OG_LOG"
DRY_RUN=0
FORCE=0
OG_QUIET=0
LOG_LEVEL=INFO
FAIL2BAN_ENABLE=no
FAIL2BAN_SSH_CONFIRM=no
declare -A OPT=()
opt() { printf '%s' "${OPT[$1]-${2-}}"; }

PKG_FLAG="$TMP/pkg-installed"
PKG_LOG="$TMP/pkg.log"
SVC_LOG="$TMP/svc.log"
: >"$PKG_LOG"; : >"$SVC_LOG"
SAVED_PATH=$PATH
PATH="$TMP/bin:$PATH"

_fail2ban_pkg_installed() { [[ -f $PKG_FLAG ]]; }
_fail2ban_sshd_available() { return 0; }
_fail2ban_nginx_available() { return 0; }
_fail2ban_ssh_password_state() { printf 'no'; }
fail2ban_ssh_login_summary() { printf '密码登录=已关闭；公钥登录=可用'; }
_fail2ban_service_active() { return 1; }
_fail2ban_stop_disable() { printf 'stop-disable %s\n' "$(fail2ban_unit)" >>"$SVC_LOG"; return 0; }

pkg_available() { return 0; }
apt_update_once() { return 0; }
pkg_install() {
    printf 'install %s\n' "$*" >>"$PKG_LOG"
    : >"$PKG_FLAG"
    cat >"$TMP/bin/fail2ban-client" <<'EOF'
#!/bin/sh
echo 'Fail2ban v1.1.0'
EOF
    chmod +x "$TMP/bin/fail2ban-client"
    return 0
}
service_start_soft() { printf 'start %s\n' "$1" >>"$SVC_LOG"; return 0; }
has_systemd() { return 1; }

reset_env() {
    rm -f "$PKG_FLAG" "$TMP/bin/fail2ban-client"
    rm -rf "$STATE_DIR/state" "$TMP/etc"
    mkdir -p "$STATE_DIR/state"
    : >"$PKG_LOG"; : >"$SVC_LOG"
    DRY_RUN=0
    FORCE=0
    UN_KEEP_PKGS=0
    FAIL2BAN_ENABLE=no
    FAIL2BAN_SSH_CONFIRM=no
    FAIL2BAN_IGNOREIP='127.0.0.1/8 ::1'
    FAIL2BAN_BANTIME='1h'
    FAIL2BAN_FINDITIME='10m'
    FAIL2BAN_MAXRETRY='5'
    FAIL2BAN_JAILS='sshd nginx-http-auth nginx-limit-req'
    _fail2ban_ssh_password_state() { printf 'no'; }
}

# ===========================================================================
# 1) 注册表
# ===========================================================================
echo '== 1) 组件注册表 =='
reset_env
component_register_builtin
fail2ban_register_components
fail2ban_register_components   # 幂等
eq "$(component_ids | tr '\n' ' ' | sed 's/ $//')" 'nginx php mariadb mysql fail2ban' \
    'fail2ban 注册在现有组件之后'
eq "$(component_kind fail2ban)" 'service' 'fail2ban kind=service'
eq "${COMP_INSTALL_FN[fail2ban]}" 'fail2ban_install' '安装函数登记'
eq "$(component_version_opt fail2ban)" '' 'fail2ban 无版本选择'
eq "$(component_selected_count 'nginx fail2ban')" '2' '--with 选择计数包含 fail2ban'

# ===========================================================================
# 2) 配置校验
# ===========================================================================
echo '== 2) 配置校验 =='
fail2ban_validate_config && ok '默认配置通过校验' || bad '默认配置未通过校验'
FAIL2BAN_ENABLE=maybe
out=$(fail2ban_validate_config 2>&1); rc=$?
eq "$rc" '1' '非法开关被拒绝'
has "$out" 'FAIL2BAN_ENABLE' '提示非法开关'
FAIL2BAN_ENABLE=no
FAIL2BAN_IGNOREIP=''
out=$(fail2ban_validate_config 2>&1); rc=$?
eq "$rc" '1' '空 ignoreip 被拒绝'
has "$out" '不能为空' '提示 ignoreip 不能为空'
FAIL2BAN_IGNOREIP=$'127.0.0.1\n[sshd]'
out=$(fail2ban_validate_config 2>&1); rc=$?
eq "$rc" '1' 'ignoreip 换行注入被拒绝'
FAIL2BAN_IGNOREIP='127.0.0.1/8 ::1'
FAIL2BAN_MAXRETRY=0
out=$(fail2ban_validate_config 2>&1); rc=$?
eq "$rc" '1' 'maxretry=0 被拒绝'
FAIL2BAN_MAXRETRY=5
FAIL2BAN_JAILS='sshd evil-jail'
out=$(fail2ban_validate_config 2>&1); rc=$?
eq "$rc" '1' '未知 jail 被拒绝'
has "$out" 'evil-jail' '点名未知 jail'
FAIL2BAN_JAILS='sshd nginx-http-auth nginx-limit-req'
FAIL2BAN_BANTIME='abc'
out=$(fail2ban_validate_config 2>&1); rc=$?
eq "$rc" '1' '非法 bantime 被拒绝'
FAIL2BAN_BANTIME=1h
FAIL2BAN_JAIL_FILE='relative/path'
out=$(fail2ban_validate_config 2>&1); rc=$?
eq "$rc" '1' '相对 jail 路径被拒绝'
FAIL2BAN_JAIL_FILE="$TMP/etc/fail2ban/jail.d/99-oneghost.local"

# ===========================================================================
# 3) jail 渲染
# ===========================================================================
echo '== 3) jail 渲染 =='
RENDER="$TMP/render.conf"
NGINX_LIMIT_ENABLE=yes   # 限流关闭时 nginx-limit-req 会被主动跳过，单独在下方验证
fail2ban_render_jail "$RENDER"
eq "$?" '0' '渲染返回 0'
CONTENT=$(cat "$RENDER")
has "$CONTENT" 'Managed by oneghost' '包含托管标记'
has "$CONTENT" '[DEFAULT]' '包含 DEFAULT 段'
has "$CONTENT" 'ignoreip = 127.0.0.1/8 ::1' '写入 ignoreip'
has "$CONTENT" 'bantime = 1h' '写入 bantime'
has "$CONTENT" 'findtime = 10m' '写入 findtime'
has "$CONTENT" 'maxretry = 5' '写入 maxretry'
has "$CONTENT" '[sshd]' '启用 sshd jail'
has "$CONTENT" '[nginx-http-auth]' '启用 nginx-http-auth jail'
has "$CONTENT" '[nginx-limit-req]' '启用 nginx-limit-req jail'
eq "$(grep -c '^enabled = true$' "$RENDER")" '3' '三个默认 jail 全部启用'
hasnt "$CONTENT" 'evil' '不写入未请求的 jail'
has "$CONTENT" 'logpath = /var/log/nginx/*error.log' 'nginx jail 使用显式 logpath'
eq "$(grep -c '^backend = polling$' "$RENDER")" '2' 'nginx jail 强制文件后端（systemd 机器上 auto 会读 journal）'
has "$CONTENT" '表单登录' '明确 http-auth 不覆盖表单登录'

NGINX_LIMIT_ENABLE=no
fail2ban_render_jail "$RENDER"
eq "$(grep -A1 '^\[nginx-limit-req\]$' "$RENDER" | grep -c '^enabled = false$')" '1' \
    '未启用限流时显式关闭 limit-req jail（避免假防护）'
eq "$(grep -c '^enabled = true$' "$RENDER")" '2' '未启用限流时不启用 limit-req'
NGINX_LIMIT_ENABLE=yes
FAIL2BAN_JAILS='sshd nginx-http-auth nginx-limit-req'

_fail2ban_nginx_available() { return 1; }
out=$(fail2ban_render_jail "$RENDER" 2>&1)
CONTENT=$(cat "$RENDER")
has "$CONTENT" '[nginx-http-auth]' '未装 Nginx 时仍写 http-auth 段'
has "$CONTENT" '[nginx-limit-req]' '未装 Nginx 时仍写 limit-req 段'
eq "$(grep -A1 '^\[nginx-http-auth\]$' "$RENDER" | grep -c '^enabled = false$')" '1' \
    '未装 Nginx 时显式关闭 http-auth jail（覆盖发行版默认）'
eq "$(grep -A1 '^\[nginx-limit-req\]$' "$RENDER" | grep -c '^enabled = false$')" '1' \
    '未装 Nginx 时显式关闭 limit-req jail'
eq "$(grep -c '^enabled = true$' "$RENDER")" '1' '未装 Nginx 时仅 sshd 保持启用'

_fail2ban_sshd_available() { return 1; }
fail2ban_render_jail "$RENDER"
eq "$(grep -A1 '^\[sshd\]$' "$RENDER" | grep -c '^enabled = false$')" '1' \
    '未装 sshd 时显式关闭 sshd jail'
eq "$(grep -c '^enabled = true$' "$RENDER")" '0' '缺服务时没有误启用的 jail'
_fail2ban_sshd_available() { return 0; }
_fail2ban_nginx_available() { return 0; }

FAIL2BAN_JAILS='nginx-limit-req'
fail2ban_render_jail "$RENDER"
eq "$(grep -A1 '^\[sshd\]$' "$RENDER" | grep -c '^enabled = false$')" '1' \
    '清单未含 sshd 时关闭发行版默认 sshd'
eq "$(grep -A1 '^\[nginx-limit-req\]$' "$RENDER" | grep -c '^enabled = true$')" '1' \
    '自定义清单只启用请求的 jail'
hasnt "$(cat "$RENDER")" '[nginx-http-auth]' '未请求且非发行版默认的 jail 不干预'
FAIL2BAN_JAILS='sshd nginx-http-auth nginx-limit-req'

# ===========================================================================
# 4) dry-run 零写入
# ===========================================================================
echo '== 4) dry-run =='
reset_env
DRY_RUN=1
FAIL2BAN_ENABLE=yes
_fail2ban_ssh_password_state() { printf 'yes'; }
fail2ban_ssh_login_summary() { printf '密码登录=显式开启；公钥登录=可用'; }
out=$(fail2ban_install fail2ban 2>&1); rc=$?
eq "$rc" '0' 'dry-run 返回 0'
has "$out" '[dry-run]' 'dry-run 有明确提示'
has "$out" '实际开启前会要求确认 SSH 登录方式' 'dry-run 仍检查 SSH 登录方式'
eq "$(wc -l <"$PKG_LOG" | tr -d ' ')" '0' 'dry-run 不装包'
no_path 'dry-run 不写 jail' "$FAIL2BAN_JAIL_FILE"
eq "$(find "$STATE_DIR/state" -type f | wc -l | tr -d ' ')" '0' 'dry-run 不写状态'
DRY_RUN=0

# ===========================================================================
# 5) 默认关闭：装包 + 写 jail + 停用服务
# ===========================================================================
echo '== 5) FAIL2BAN_ENABLE=no =='
reset_env
out=$(fail2ban_install fail2ban 2>&1); rc=$?
eq "$rc" '0' '关闭状态下安装成功'
has "$(cat "$PKG_LOG")" 'install fail2ban' '安装 fail2ban 包'
yes_path '写入托管 jail' "$FAIL2BAN_JAIL_FILE"
has "$(cat "$FAIL2BAN_JAIL_FILE")" 'Managed by oneghost' 'jail 带托管标记'
has "$out" '未启用' '明确提示未启用服务'
has "$(cat "$SVC_LOG")" 'stop-disable fail2ban' '新装后停用发行版自动启动的服务'
hasnt "$(cat "$SVC_LOG")" 'start fail2ban' '关闭状态不启动服务'
eq "$(cat "$STATE_DIR/state/fail2ban-pkg" 2>/dev/null)" 'fail2ban' '记录包名'
eq "$(cat "$STATE_DIR/state/fail2ban-jail" 2>/dev/null)" "$FAIL2BAN_JAIL_FILE" '记录 jail 路径'
eq "$(cat "$STATE_DIR/state/fail2ban-enabled" 2>/dev/null)" 'no' '记录服务未启用'
fail2ban_managed && ok '安装后可判定为脚本托管' || bad '安装后未记录归属'
has "$(fail2ban_status_line)" '脚本托管' '状态行标注脚本托管'
case $(fail2ban_status_line) in 'fail2ban '*) bad '状态行重复组件名' ;; *) ok '状态行不重复组件名' ;; esac
eq "$(fail2ban_installed_version)" '1.1.0' '版本探测正确'

: >"$PKG_LOG"; : >"$SVC_LOG"
out=$(fail2ban_install fail2ban 2>&1); rc=$?
eq "$rc" '0' '重复安装返回 0'
eq "$(wc -l <"$PKG_LOG" | tr -d ' ')" '0' '幂等时不重复装包'

# ===========================================================================
# 6) SSH 登录方式检查
# ===========================================================================
echo '== 6) SSH 登录保护 =='
reset_env
FAIL2BAN_ENABLE=yes
_fail2ban_ssh_password_state() { printf 'yes'; }
fail2ban_ssh_login_summary() { printf '密码登录=显式开启；公钥登录=可用'; }
out=$(fail2ban_install fail2ban 2>&1); rc=$?
eq "$rc" '1' '密码登录未关闭时拒绝开启'
has "$out" '密码登录' '提示检测到密码登录'
has "$out" '--force' '提示需要显式确认'
eq "$(wc -l <"$PKG_LOG" | tr -d ' ')" '0' '拒绝开启时不装包'
no_path '拒绝开启时不写 jail' "$FAIL2BAN_JAIL_FILE"

FAIL2BAN_SSH_CONFIRM=yes
out=$(fail2ban_install fail2ban 2>&1); rc=$?
eq "$rc" '0' '向导二次确认后允许开启'
eq "$(cat "$STATE_DIR/state/fail2ban-enabled" 2>/dev/null)" 'yes' '记录服务已启用'
has "$(cat "$SVC_LOG")" 'start fail2ban' '启用时启动服务'

reset_env
FAIL2BAN_ENABLE=yes
FORCE=1
_fail2ban_ssh_password_state() { printf 'yes'; }
fail2ban_ssh_login_summary() { printf '密码登录=显式开启；公钥登录=可用'; }
out=$(fail2ban_install fail2ban 2>&1); rc=$?
eq "$rc" '0' '--force 可显式跳过 SSH 确认'

reset_env
FAIL2BAN_ENABLE=yes
_fail2ban_ssh_password_state() { printf 'no'; }
fail2ban_ssh_login_summary() { printf '密码登录=已关闭；公钥登录=可用'; }
out=$(fail2ban_install fail2ban 2>&1); rc=$?
eq "$rc" '0' '仅密钥登录时直接启用'
eq "$(cat "$STATE_DIR/state/fail2ban-enabled" 2>/dev/null)" 'yes' '服务启用状态正确'
has "$(cat "$SVC_LOG")" 'start fail2ban' '启动 fail2ban 服务'

# ===========================================================================
# 7) 卸载归属
# ===========================================================================
echo '== 7) 卸载归属 =='
# 托管安装：停服务 + 卸包 + 删 jail + 清状态，用户配置保留
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_KEEP_PKGS=0
un_plan_fail2ban >/dev/null 2>&1
has "$(printf '%s\n' "${UN_ITEMS[@]-}")" 'unit|fail2ban|fail2ban|' '托管安装停止服务'
has "$(printf '%s\n' "${UN_ITEMS[@]-}")" "file|fail2ban|$FAIL2BAN_JAIL_FILE|" '托管安装删除托管 jail'
has "$(printf '%s\n' "${UN_ITEMS[@]-}")" 'pkg|fail2ban|fail2ban|' '托管安装卸载软件包'
has "${UN_STATES[*]-}" 'fail2ban-jail' '卸载计划清理状态键'
has "${UN_KEEP[*]-}" '/etc/fail2ban/jail.local' '用户 jail.local 明确保留'

UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_KEEP_PKGS=1
un_plan_fail2ban >/dev/null 2>&1
hasnt "$(printf '%s\n' "${UN_ITEMS[@]-}")" 'pkg|fail2ban|' '--keep-packages 不卸包'
has "${UN_KEEP[*]-}" '--keep-packages' '说明保留软件包'

# 全量卸载计划也包含 fail2ban scope
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_SCOPES=(fail2ban); UN_KEEP_PKGS=0
un_plan_build >/dev/null 2>&1
has "$(printf '%s\n' "${UN_ITEMS[@]-}")" "file|fail2ban|$FAIL2BAN_JAIL_FILE|" 'un_plan_build 接入 fail2ban'

# 非本脚本安装：保留服务 / 包 / 配置（即使 jail 文件恰好存在）
reset_env
: >"$PKG_FLAG"
mkdir -p "$(dirname "$FAIL2BAN_JAIL_FILE")"
printf '# Managed by oneghost\n[DEFAULT]\n' >"$FAIL2BAN_JAIL_FILE"
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_KEEP_PKGS=0
un_plan_fail2ban >/dev/null 2>&1
eq "${#UN_ITEMS[@]}" '0' '非托管 fail2ban 不产生删除项'
has "${UN_KEEP[*]-}" '不是本脚本安装' '非托管明确说明保留'

# 状态在但托管标记被改：不删配置，仍清理本脚本状态
reset_env
: >"$PKG_FLAG"
mkdir -p "$(dirname "$FAIL2BAN_JAIL_FILE")"
printf '[DEFAULT]\nignoreip = 127.0.0.1/8\n' >"$FAIL2BAN_JAIL_FILE"
printf 'fail2ban\n' >"$STATE_DIR/state/fail2ban-pkg"
printf '%s\n' "$FAIL2BAN_JAIL_FILE" >"$STATE_DIR/state/fail2ban-jail"
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_KEEP_PKGS=0
un_plan_fail2ban >/dev/null 2>&1
hasnt "$(printf '%s\n' "${UN_ITEMS[@]-}")" "file|fail2ban|$FAIL2BAN_JAIL_FILE|" '标记被改后不删 jail'
has "$(printf '%s\n' "${UN_ITEMS[@]-}")" 'unit|fail2ban|fail2ban|' '本脚本装的包仍停服务'
has "${UN_KEEP[*]-}" '标记已被修改' '说明保留被修改的 jail'
has "${UN_STATES[*]-}" 'fail2ban-jail' '仍清理本脚本状态'

# ===========================================================================
# 8) 接线检查
# ===========================================================================
echo '== 8) 接线检查 =='
SW=$(cat "$ROOT/oneghost" 2>/dev/null || true)
CFG=$(cat "$ROOT/config/versions.conf" 2>/dev/null || true)
UN=$(cat "$ROOT/lib/uninstall.sh" 2>/dev/null || true)
CM=$(cat "$ROOT/lib/common.sh" 2>/dev/null || true)
WZ=$(cat "$ROOT/lib/wizard.sh" 2>/dev/null || true)
CP=$(cat "$ROOT/tools/oneghost-completion.bash" 2>/dev/null || true)
CC=$(cat "$ROOT/lib/config_cmd.sh" 2>/dev/null || true)
# 只验证模块在加载列表里，不锁定相邻顺序：顺序会随模块增删变化，
# 原来的断言写死了「四个相邻模块名」，列表一变就误报（实测踩过）。
has "$(grep -E '^for m in ' "$ROOT/oneghost" | head -1)" ' fail2ban ' '模块循环加载 fail2ban.sh'
has "$SW" 'fail2ban_register_components' 'CLI 注册 fail2ban 组件'
has "$SW" 'fail2ban_status_line' '状态输出包含 fail2ban'
has "$SW" 'list_contains "$comps" fail2ban' '安装计划包含 fail2ban'
has "$CM" 'fail2ban %s（%s）' '安装汇总包含 fail2ban'
has "$CFG" 'FAIL2BAN_ENABLE="no"' '配置默认关闭'
has "$CFG" 'FAIL2BAN_JAILS="sshd nginx-http-auth nginx-limit-req"' '配置默认 jail'
has "$UN" 'nginx php mysql mariadb node jdk maven composer redis memcached postgresql fail2ban' '卸载 all 包含 fail2ban'
has "$UN" 'un_plan_fail2ban' '卸载识别 fail2ban 范围'
has "$UN" 'un_toggle_scope fail2ban' '卸载向导包含 fail2ban'
has "$WZ" 'configure_fail2ban' '安装向导包含 fail2ban'
has "$CP" 'fail2ban' '补全包含 fail2ban'
has 'config show 包含 fail2ban 分组' "$CC" "'fail2ban' 'FAIL2BAN_ENABLE"

echo '== openEuler：阶段 2 不必等 detect_os 就能标出 fail2ban 不可选 =='
# 真机日志：阶段 2 菜单里 fail2ban 显示为可加入清单（当时 OS_ID 尚未初始化），
# 一直装到最后一步才报「软件源中找不到 fail2ban」。这里锁死 read os-release 的路径。
osrel=$TMP/os-release-openeuler
printf 'ID=openEuler\nVERSION_ID="24.03"\n' >"$osrel"
out=$( (
    pkg_installed() { return 1; }
    pkg_available() { return 1; }
    OS_ID=''
    ONEGHOST_OS_RELEASE_FILE=$osrel
    fail2ban_distro_unavailable
    printf 'rc=%s' "$?"
) 2>/dev/null )
eq "$out" 'rc=0' 'OS_ID 为空时仍能从 os-release 识别 openEuler 不提供 fail2ban'
out=$( (
    pkg_installed() { return 1; }
    pkg_available() { return 1; }
    OS_ID=''
    ONEGHOST_OS_RELEASE_FILE=$osrel
    fail2ban_os_id
) 2>/dev/null )
eq "$out" 'openEuler' 'fallback 读取 os-release 的 ID'
osrel2=$TMP/os-release-rocky
printf 'ID=rocky\nVERSION_ID="10.0"\n' >"$osrel2"
out=$( (
    pkg_installed() { return 1; }
    pkg_available() { return 1; }
    OS_ID=''
    ONEGHOST_OS_RELEASE_FILE=$osrel2
    fail2ban_distro_unavailable
    printf 'rc=%s' "$?"
) 2>/dev/null )
eq "$out" 'rc=1' '其它发行版不预判为不可用'
has "$(cat "$ROOT/lib/wizard.sh")" 'fail2ban_os_id' '向导阶段 2 用同一份发行版识别'
has "$(cat "$ROOT/lib/wizard.sh")" '本机发行版不提供 fail2ban' '阶段 2 会标明不可选'
has "$(cat "$ROOT/lib/wizard.sh")" 'fail2ban 已锁定' '向导文案明确说明已锁定'

echo '== 锁定后输入 14 也不能进入选择 =='
_cfg_src=$(sed -n '/^configure_fail2ban()/,/^}/p' "$ROOT/lib/wizard.sh")
_cfg_out=$(bash -c '
    log_warn() { printf "warn:%s\n" "$*"; }
    log_info() { printf "info:%s\n" "$*"; }
    fail2ban_distro_unavailable() { return 0; }
    fail2ban_os_id() { printf openEuler; }
    eval "$1"
    configure_fail2ban
' _ "$_cfg_src" 2>&1)
has "$_cfg_out" 'fail2ban 已锁定' '不可用时 configure_fail2ban 直接拒绝'
has "$_cfg_out" 'openEuler' '提示里带发行版名'
hasnt "$_cfg_out" '已加入清单' '不会加入清单'
has "$(cat "$ROOT/lib/wizard.sh")" '已从安装清单移除' '默认/预设/撤销带入时也会移除'

printf '\nPASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
