#!/usr/bin/env bash
# ===========================================================================
# tests/test-memcached-offline.sh —— Memcached：配置 / drop-in / 端口 / 归属
# ---------------------------------------------------------------------------
# 不联网、不需要 root、不写系统目录：
#   * MEMCACHED_DROPIN / STATE_DIR / OG_LOG / OG_BACKUP_DIR 全部指向 mktemp 目录；
#   * 包管理器、服务启停、端口探测全部打桩；
#   * 假 memcached 二进制只输出版本号，用于版本探测与归属展示。
# 覆盖：
#   1) 配置默认值与组件注册；
#   2) 配置校验：回环绑定 / 端口 / 内存 / 连接数 / unit / drop-in 路径；
#   3) drop-in 渲染：托管标记、ExecStart 重置、回环监听、禁用 UDP；
#   4) dry-run 零写入；
#   5) 新装：装包 + 写 drop-in + 启服务 + 状态；幂等不重复装包；
#   6) 既有安装：只确保服务运行，不写配置、不接管；
#   7) 端口冲突拒绝；memcached 自身占用允许更新；
#   8) 启动失败回滚本次 drop-in；
#   9) 卸载：只停托管服务、卸本脚本包的、删托管 drop-in；
#  10) CLI / 向导 / 健康 / 升级 / 补全 / 配置接线。
#
# 用法：bash tests/test-memcached-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-memcached.XXXXXX")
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
. "$ROOT/lib/memcached.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/uninstall.sh"
# shellcheck source=/dev/null
. "$ROOT/config/versions.conf"

echo '== 0) config/versions.conf =='
eq "$MEMCACHED_PKG" 'memcached' '默认软件包'
eq "$MEMCACHED_UNIT" 'memcached' '默认 unit'
eq "$MEMCACHED_DROPIN" '/etc/systemd/system/memcached.service.d/99-oneghost.conf' '默认 drop-in 路径'
eq "$MEMCACHED_BIND_ADDRESS" '127.0.0.1' '默认只监听回环'
eq "$MEMCACHED_PORT" '11211' '默认端口 11211'
eq "$MEMCACHED_MEMORY_MB" '64' '默认内存 64 MB'
eq "$MEMCACHED_MAX_CONNECTIONS" '1024' '默认最大连接 1024'

# ===========================================================================
# 隔离环境
# ===========================================================================
export MEMCACHED_DROPIN="$TMP/etc/systemd/system/memcached.service.d/99-oneghost.conf"
export STATE_DIR="$TMP/state"
export OG_LOG="$TMP/oneghost.log"
export OG_BACKUP_DIR="$TMP/backup"
mkdir -p "$TMP/bin" "$STATE_DIR/state" "$OG_BACKUP_DIR"
: >"$OG_LOG"
DRY_RUN=0
FORCE=0
OG_QUIET=0
LOG_LEVEL=INFO
declare -A OPT=()
opt() { printf '%s' "${OPT[$1]-${2-}}"; }

PKG_FLAG="$TMP/pkg-installed"
PKG_LOG="$TMP/pkg.log"
SVC_LOG="$TMP/svc.log"
: >"$PKG_LOG"; : >"$SVC_LOG"
START_RC=0
PORT_OWNER=''
SAVED_PATH=$PATH
PATH="$TMP/bin:$PATH"
# 屏蔽宿主真实安装的 memcached。
# memcached_present 的第一步是 `command -v memcached`，宿主机装了 memcached
# （RHEL/Fedora 系很常见，本工具也可能装过）时它先命中，于是走「沿用既有安装」
# 分支：不装包、不写 state，后面所有卸载计划断言都拿到空输出。
# 光改 PATH 不够——/usr/bin 里就有真的 memcached，桩目录挡不住系统路径；
# 因此把 command -v 对 memcached 的可见性直接按需屏蔽，实现与 PATH 无关。
if [[ ${MEMCACHED_HOST_PRESENT:-0} != 1 ]]; then
    command() {
        if [[ $1 == -v && ${2:-} == memcached ]]; then
            [[ -x $TMP/bin/memcached ]] || return 1
        fi
        builtin command "$@"
    }
fi

# Debian 的软件包账号是 memcache，RHEL 系是 memcached；用桩模拟两种发行版。
DEBIAN_ACCOUNT=0
getent() {
    if (( DEBIAN_ACCOUNT )); then
        case "${1:-}:${2:-}" in
            passwd:memcache|group:memcache) return 0 ;;
        esac
    fi
    return 2
}

_fake_bin() {
    cat >"$TMP/bin/memcached" <<'EOF'
#!/bin/sh
echo 'memcached 1.6.39'
EOF
    chmod +x "$TMP/bin/memcached"
}

_memcached_pkg_installed() { [[ -f $PKG_FLAG ]]; }
pkg_available() { return 0; }
apt_update_once() { return 0; }
pkg_install() {
    printf 'install %s\n' "$*" >>"$PKG_LOG"
    : >"$PKG_FLAG"
    _fake_bin
    return 0
}
has_systemd() { return 1; }
_memcached_stop_disable() { printf 'stop-disable %s\n' "$(memcached_unit)" >>"$SVC_LOG"; return 0; }
service_start_soft() {
    printf 'start %s\n' "$1" >>"$SVC_LOG"
    return "$START_RC"
}
ws_port_owner() {
    [[ -n ${PORT_OWNER:-} ]] || return 1
    printf '%s' "$PORT_OWNER"
}

reset_env() {
    rm -f "$PKG_FLAG" "$TMP/bin/memcached"
    rm -rf "$STATE_DIR/state" "$TMP/etc"
    mkdir -p "$STATE_DIR/state"
    : >"$PKG_LOG"; : >"$SVC_LOG"
    DRY_RUN=0
    FORCE=0
    UN_KEEP_PKGS=0
    START_RC=0
    PORT_OWNER=''
    DEBIAN_ACCOUNT=0
    MEMCACHED_PKG='memcached'
    MEMCACHED_UNIT='memcached'
    MEMCACHED_DROPIN="$TMP/etc/systemd/system/memcached.service.d/99-oneghost.conf"
    MEMCACHED_BIND_ADDRESS='127.0.0.1'
    MEMCACHED_PORT='11211'
    MEMCACHED_MEMORY_MB='64'
    MEMCACHED_MAX_CONNECTIONS='1024'
}

# ===========================================================================
# 1) 注册表
# ===========================================================================
echo '== 1) 组件注册表 =='
reset_env
component_register_builtin
memcached_register_components
memcached_register_components   # 幂等
eq "$(component_ids | tr '\n' ' ' | sed 's/ $//')" 'nginx php mariadb mysql memcached' \
    'Memcached 注册在内置组件之后'
eq "$(component_kind memcached)" 'service' 'Memcached kind=service'
eq "${COMP_INSTALL_FN[memcached]}" 'memcached_install' '安装函数登记'
eq "$(component_version_opt memcached)" '' 'Memcached 无版本选择'
eq "$(component_selected_count 'nginx memcached')" '2' '--with 选择计数包含 memcached'

# ===========================================================================
# 2) 配置校验
# ===========================================================================
echo '== 2) 配置校验 =='
memcached_validate_config && ok '默认配置通过校验' || bad '默认配置未通过校验'
MEMCACHED_BIND_ADDRESS='0.0.0.0'
out=$(memcached_validate_config 2>&1); rc=$?
eq "$rc" '1' '非回环绑定被拒绝'
has "$out" '回环' '提示只能监听回环'
MEMCACHED_BIND_ADDRESS='127.0.0.1'
MEMCACHED_PORT='70000'
out=$(memcached_validate_config 2>&1); rc=$?
eq "$rc" '1' '端口越界被拒绝'
has "$out" 'MEMCACHED_PORT' '点名端口'
MEMCACHED_PORT='11211'
MEMCACHED_MEMORY_MB='0'
out=$(memcached_validate_config 2>&1); rc=$?
eq "$rc" '1' '内存为 0 被拒绝'
MEMCACHED_MEMORY_MB='64'
MEMCACHED_MAX_CONNECTIONS='abc'
out=$(memcached_validate_config 2>&1); rc=$?
eq "$rc" '1' '连接数非数字被拒绝'
MEMCACHED_MAX_CONNECTIONS='1024'
MEMCACHED_UNIT='bad unit'
out=$(memcached_validate_config 2>&1); rc=$?
eq "$rc" '1' 'unit 含空格被拒绝'
MEMCACHED_UNIT='memcached'
MEMCACHED_DROPIN='relative/path.conf'
out=$(memcached_validate_config 2>&1); rc=$?
eq "$rc" '1' '相对 drop-in 路径被拒绝'
MEMCACHED_DROPIN="$TMP/etc/systemd/system/memcached.service.d/99-oneghost.conf"
MEMCACHED_DROPIN="$TMP/etc/systemd/system/other.service.d/99-oneghost.conf"
out=$(memcached_validate_config 2>&1); rc=$?
eq "$rc" '1' 'drop-in 与 unit 不匹配被拒绝'
has "$out" 'memcached.service.d' '提示 drop-in 必须位于对应 unit 目录'
MEMCACHED_DROPIN="$TMP/etc/systemd/system/memcached.service.d/99-oneghost.conf"
memcached_validate_config && ok '恢复默认后重新通过校验' || bad '恢复默认后仍未通过校验'

# ===========================================================================
# 3) drop-in 渲染
# ===========================================================================
echo '== 3) drop-in 渲染 =='
_fake_bin
RENDER="$TMP/render.conf"
memcached_render_dropin "$RENDER"
eq "$?" '0' '渲染返回 0'
CONTENT=$(cat "$RENDER")
has "$CONTENT" 'Managed by oneghost' '包含托管标记'
has "$CONTENT" '[Service]' '包含 Service 段'
has "$CONTENT" 'User=memcached' '默认以 memcached 用户运行'
has "$CONTENT" 'Group=memcached' '默认使用 memcached 组'
DEBIAN_ACCOUNT=1
memcached_render_dropin "$RENDER"
CONTENT=$(cat "$RENDER")
has "$CONTENT" 'User=memcache' 'Debian 账号解析为 memcache'
has "$CONTENT" 'Group=memcache' 'Debian 组解析为 memcache'
DEBIAN_ACCOUNT=0
has "$CONTENT" 'ExecStart=' '先清空发行版 ExecStart'
has "$CONTENT" "ExecStart=$TMP/bin/memcached -m 64 -p 11211 -l 127.0.0.1 -c 1024 -U 0" \
    '固定回环监听并禁用 UDP'
has "$CONTENT" 'Restart=on-failure' '异常退出自动重启'

# ===========================================================================
# 4) dry-run 零写入
# ===========================================================================
echo '== 4) dry-run =='
reset_env
DRY_RUN=1
out=$(memcached_install memcached 2>&1); rc=$?
eq "$rc" '0' 'dry-run 返回 0'
has "$out" '[dry-run]' 'dry-run 有明确提示'
has "$out" '127.0.0.1:11211' '展示监听地址'
eq "$(wc -l <"$PKG_LOG" | tr -d ' ')" '0' 'dry-run 不装包'
no_path 'dry-run 不写 drop-in' "$MEMCACHED_DROPIN"
eq "$(find "$STATE_DIR/state" -type f | wc -l | tr -d ' ')" '0' 'dry-run 不写状态'
DRY_RUN=0

# ===========================================================================
# 5) 新装 / 幂等
# ===========================================================================
echo '== 5) 新装与幂等 =='
reset_env
out=$(memcached_install memcached 2>&1); rc=$?
eq "$rc" '0' '新装成功'
has "$(cat "$PKG_LOG")" 'install memcached' '安装发行版包'
yes_path '写入托管 drop-in' "$MEMCACHED_DROPIN"
has "$(cat "$MEMCACHED_DROPIN")" 'Managed by oneghost' 'drop-in 带托管标记'
has "$(cat "$SVC_LOG")" 'start memcached' '启动 Memcached 服务'
eq "$(cat "$STATE_DIR/state/memcached-pkg" 2>/dev/null)" 'memcached' '记录包名'
eq "$(cat "$STATE_DIR/state/memcached-unit" 2>/dev/null)" 'memcached' '记录 unit'
eq "$(cat "$STATE_DIR/state/memcached-dropin" 2>/dev/null)" "$MEMCACHED_DROPIN" '记录 drop-in 路径'
eq "$(cat "$STATE_DIR/state/memcached-version" 2>/dev/null)" '1.6.39' '记录版本'
memcached_managed && ok '安装后可判定为脚本托管' || bad '安装后未记录归属'
has "$(memcached_status_line)" '脚本托管' '状态行标注脚本托管'
case $(memcached_status_line) in 'Memcached '*) bad '状态行重复组件名' ;; *) ok '状态行不重复组件名' ;; esac
has "$(memcached_report_lines)" '127.0.0.1:11211' '报表展示监听地址'

: >"$PKG_LOG"; : >"$SVC_LOG"
out=$(memcached_install memcached 2>&1); rc=$?
eq "$rc" '0' '重复安装返回 0'
eq "$(wc -l <"$PKG_LOG" | tr -d ' ')" '0' '幂等时不重复装包'
has "$(cat "$SVC_LOG")" 'start memcached' '幂等时仍确保服务运行'

# ===========================================================================
# 6) 既有安装：不接管
# ===========================================================================
echo '== 6) 既有安装 =='
reset_env
: >"$PKG_FLAG"
_fake_bin
out=$(memcached_install memcached 2>&1); rc=$?
eq "$rc" '0' '既有安装返回 0'
has "$out" '沿用本机已有' '明确说明沿用既有安装'
no_path '既有安装不写托管 drop-in' "$MEMCACHED_DROPIN"
eq "$(find "$STATE_DIR/state" -type f | wc -l | tr -d ' ')" '0' '既有安装不写状态'
eq "$(wc -l <"$PKG_LOG" | tr -d ' ')" '0' '既有安装不重复装包'
has "$(cat "$SVC_LOG")" 'start memcached' '既有安装只确保服务运行'
hasnt "$(memcached_status_line)" '（脚本托管）' '状态行标注非托管'

# ===========================================================================
# 7) 端口占用
# ===========================================================================
echo '== 7) 端口占用 =='
reset_env
PORT_OWNER='42|/usr/sbin/nginx|nginx'
out=$(memcached_install memcached 2>&1); rc=$?
eq "$rc" '1' '端口被其它进程占用时拒绝安装'
has "$out" '11211' '提示冲突端口'
eq "$(wc -l <"$PKG_LOG" | tr -d ' ')" '0' '端口冲突时不装包'
no_path '端口冲突时不写 drop-in' "$MEMCACHED_DROPIN"

reset_env
PORT_OWNER='43|/usr/bin/memcached|memcached'
out=$(memcached_install memcached 2>&1); rc=$?
eq "$rc" '0' 'memcached 自身占用端口时允许更新'
yes_path '自身占用时写入 drop-in' "$MEMCACHED_DROPIN"

# ===========================================================================
# 8) 启动失败回滚
# ===========================================================================
echo '== 8) 启动失败回滚 =='
reset_env
START_RC=1
out=$(memcached_install memcached 2>&1); rc=$?
eq "$rc" '1' '服务启动失败返回非 0'
has "$out" '启动失败' '提示启动失败'
no_path '回滚删除本次 drop-in' "$MEMCACHED_DROPIN"
eq "$(cat "$STATE_DIR/state/memcached-pkg" 2>/dev/null)" 'memcached' '保留包归属，便于后续卸载'
no_path '回滚清理 drop-in 状态' "$STATE_DIR/state/memcached-dropin"
no_path '回滚清理 unit 状态' "$STATE_DIR/state/memcached-unit"
has "$(cat "$SVC_LOG")" 'stop-disable memcached' '回滚时撤销开机自启'
START_RC=0

# ===========================================================================
# 9) 卸载归属
# ===========================================================================
echo '== 9) 卸载归属 =='
reset_env
memcached_install memcached >/dev/null 2>&1
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_KEEP_PKGS=0
un_plan_memcached >/dev/null 2>&1
has "$(printf '%s\n' "${UN_ITEMS[@]-}")" 'unit|memcached|memcached|' '托管安装停止服务'
has "$(printf '%s\n' "${UN_ITEMS[@]-}")" "file|memcached|$MEMCACHED_DROPIN|" '托管安装删除托管 drop-in'
has "$(printf '%s\n' "${UN_ITEMS[@]-}")" 'pkg|memcached|memcached|' '托管安装卸载软件包'
has "${UN_STATES[*]-}" 'memcached-dropin' '卸载计划清理状态键'
has "${UN_KEEP[*]-}" '/etc/memcached.conf' '用户发行版配置明确保留'

UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_KEEP_PKGS=1
un_plan_memcached >/dev/null 2>&1
hasnt "$(printf '%s\n' "${UN_ITEMS[@]-}")" 'pkg|memcached|' '--keep-packages 不卸包'
has "${UN_KEEP[*]-}" '--keep-packages' '说明保留软件包'

# 非本脚本安装：保留服务 / 包 / 配置
reset_env
: >"$PKG_FLAG"
_fake_bin
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_KEEP_PKGS=0
un_plan_memcached >/dev/null 2>&1
eq "${#UN_ITEMS[@]}" '0' '非托管安装不产生删除项'
has "${UN_KEEP[*]-}" '不是本脚本托管' '非托管明确说明保留'

# 状态在但托管标记被改：不删 drop-in，仍停服务 / 卸包 / 清状态
reset_env
: >"$PKG_FLAG"
_fake_bin
mkdir -p "$(dirname "$MEMCACHED_DROPIN")"
printf '[Service]\nExecStart=/usr/bin/memcached -l 0.0.0.0\n' >"$MEMCACHED_DROPIN"
printf 'memcached\n' >"$STATE_DIR/state/memcached-pkg"
printf '%s\n' "$MEMCACHED_DROPIN" >"$STATE_DIR/state/memcached-dropin"
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_KEEP_PKGS=0
un_plan_memcached >/dev/null 2>&1
hasnt "$(printf '%s\n' "${UN_ITEMS[@]-}")" "file|memcached|$MEMCACHED_DROPIN|" '标记被改后不删 drop-in'
has "$(printf '%s\n' "${UN_ITEMS[@]-}")" 'unit|memcached|memcached|' '本脚本装的包仍停服务'
has "${UN_KEEP[*]-}" '标记已被修改' '说明保留被修改的 drop-in'
has "${UN_STATES[*]-}" 'memcached-dropin' '仍清理本脚本状态'

# ===========================================================================
# 10) 接线检查
# ===========================================================================
echo '== 10) 接线检查 =='
SW=$(cat "$ROOT/oneghost" 2>/dev/null || true)
CFG=$(cat "$ROOT/config/versions.conf" 2>/dev/null || true)
UN=$(cat "$ROOT/lib/uninstall.sh" 2>/dev/null || true)
CM=$(cat "$ROOT/lib/common.sh" 2>/dev/null || true)
WZ=$(cat "$ROOT/lib/wizard.sh" 2>/dev/null || true)
CP=$(cat "$ROOT/tools/oneghost-completion.bash" 2>/dev/null || true)
CC=$(cat "$ROOT/lib/config_cmd.sh" 2>/dev/null || true)
HL=$(cat "$ROOT/lib/health.sh" 2>/dev/null || true)
UP=$(cat "$ROOT/lib/upgrade.sh" 2>/dev/null || true)

# 只验证模块在加载列表里，不锁定相邻顺序：顺序会随模块增删变化，
# 原来的断言写死了「四个相邻模块名」，列表一变就误报（实测踩过）。
has "$(grep -E '^for m in ' "$ROOT/oneghost" | head -1)" ' memcached ' '模块循环加载 memcached.sh'
has "$SW" 'memcached_register_components' 'CLI 注册 memcached 组件'
has "$SW" 'memcached_status_line' '状态输出包含 Memcached'
has "$SW" 'list_contains "$comps" memcached' '安装计划包含 Memcached'
has "$CM" 'Memcached %s（%s）' '安装汇总包含 Memcached'
has "$CFG" 'MEMCACHED_BIND_ADDRESS="127.0.0.1"' '配置默认只监听回环'
has "$UN" 'nginx php mysql mariadb node jdk maven composer redis memcached postgresql fail2ban' '卸载 all 包含 memcached'
has "$UN" 'un_plan_memcached' '卸载识别 memcached 范围'
has "$UN" 'un_toggle_scope memcached' '卸载向导包含 Memcached'
has "$WZ" 'configure_memcached' '安装向导包含 Memcached'
has "$CP" 'memcached' '补全包含 memcached'
has 'config show 包含 Memcached 分组' "$CC" "'Memcached' 'MEMCACHED_PKG"
has "$HL" 'service-memcached' '健康检查包含 Memcached'
has "$UP" 'memcached-pkg' '升级计划包含 Memcached 包'

printf '\nPASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
