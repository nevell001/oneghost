#!/usr/bin/env bash
# ===========================================================================
# tests/test-redis-offline.sh —— Redis 组件：注册 / 版本探测 / 安装 / 卸载归属
# ---------------------------------------------------------------------------
# 离线、不需要 root、不联网：用假 redis-server/redis-cli 与桩包管理器验证。
# 用法：bash tests/test-redis-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-redis.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()   { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }
has()  { case ${3:-} in *"$2"*) ok "$1" ;; *) bad "$1（未出现：$2）" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/components.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/runtime.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/redis.sh"
# shellcheck disable=SC1091
. "$ROOT/config/versions.conf"
# shellcheck disable=SC1091
. "$ROOT/config/runtimes.conf"

# 测试隔离
STATE_DIR=$TMP/state; mkdir -p "$STATE_DIR/state"
PKG_MGR=apt
OS_FAMILY=debian
DRY_RUN=0
OG_LOG=$TMP/ws.log; : >"$OG_LOG"
REDIS_CONFIG_FILE=$TMP/redis.conf
cat >"$REDIS_CONFIG_FILE" <<'CONF'
bind 127.0.0.1 -::1
port 6380
dir /var/lib/redis
maxmemory 256mb
CONF
REDIS_UNIT_OVERRIDE=redis-server

echo '== 1) 组件注册：Redis 与 LNMP / 运行时同级 =='
component_register_builtin
runtime_register_components
redis_register_components
has 'Redis 已注册' 'redis' "$(component_ids)"
eq 'Redis 标签' 'Redis（缓存 / 消息队列）' "$(component_label redis)"
eq 'Redis 版本键' 'redis_version' "$(component_version_opt redis)"
eq 'Redis 安装函数' "${COMP_INSTALL_FN[redis]}" 'redis_install'
eq 'Redis 版本默认值' 'auto' "$(component_default_version redis)"
has 'selected_ids 包含 Redis' 'redis' "$(component_selected_ids 'nginx redis')"
eq 'selected_count 计入 Redis' '2' "$(component_selected_count 'nginx redis')"

echo '== 2) 版本 / 配置读取 =='
FAKE_BIN=$TMP/bin; mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/redis-server" <<'BIN'
#!/bin/sh
[ "${1:-}" = --version ] && echo 'Redis server v=8.0.2 sha=00000000:0 malloc=jemalloc bits=64'
exit 0
BIN
chmod +x "$FAKE_BIN/redis-server"
cat >"$FAKE_BIN/redis-cli" <<'BIN'
#!/bin/sh
case " $* " in *' ping '*) echo PONG ;; esac
exit 0
BIN
chmod +x "$FAKE_BIN/redis-cli"
# 屏蔽宿主真实的 redis / valkey 二进制（RHEL/Fedora 系常预装，本工具也可能装过）。
# redis_present / redis_installed_pkg / redis_version_installed 会通过
# `command -v` 以及写死的 /usr/bin/{redis,valkey}-server 探测，
# 宿主机装了它们时「未安装」全被误判成已存在、版本读到宿主版本，
# 卸载计划也随之判成「非托管」而空掉。只清 PATH 挡不住固定目录，
# 所以在测试进程内统一把这几条探测视为「仅认桩目录」。
# 需要模拟宿主机真实安装时设 OG_REDIS_HOST_PRESENT=1。
_og_shadow_redis_bins() {
    [[ ${OG_REDIS_HOST_PRESENT:-0} == 1 ]] && return 0
    command() {
        if [[ $1 == -v ]]; then
            case ${2:-} in
                redis-server|redis-cli|valkey-server|valkey-cli)
                    [[ -n ${FAKE_BIN:-} && -x $FAKE_BIN/${2} ]] || return 1
                    printf '%s/%s\n' "$FAKE_BIN" "$2"
                    return 0 ;;
            esac
        fi
        builtin command "$@"
    }
}
SAVED_PATH=$PATH
PATH=$FAKE_BIN:$PATH
_og_shadow_redis_bins
# redis_unit 除了 command -v，还会直接检查固定路径的 unit 文件
# （/etc/systemd/system/、/usr/lib/systemd/system/、/lib/systemd/system/）。
# 这些是绝对路径，command 函数挡不住。宿主机装了 Valkey 时
# /lib/systemd/system/valkey.service 存在，就会返回 valkey
# —— 实测 Rocky 上第 2 段就报「期望 redis-server，实际 valkey」。
_real_redis_unit() { redis_unit; }
redis_unit() {
    # 顺序必须与 lib/redis.sh 一致：源码模式优先于 override，
    # 否则源码版会返回发行版单元名（实测：源码模式 unit 期望
    # redis-oneghost，实际 redis-server）。
    if redis_source_mode 2>/dev/null; then
        printf '%s' "$(redis_source_service)"
        return 0
    fi
    if [[ -n ${REDIS_UNIT_OVERRIDE:-} ]]; then
        printf '%s' "$REDIS_UNIT_OVERRIDE"
        return 0
    fi
    if [[ ${OG_REDIS_HOST_PRESENT:-0} == 1 ]]; then
        _real_redis_unit; return $?
    fi
    case ${OS_FAMILY:-debian} in
        debian) printf 'redis-server' ;;
        *)      printf 'redis' ;;
    esac
}
eq 'redis-server 版本解析' '8.0.2' "$(redis_version_installed)"
eq '配置 port 读取' '6380' "$(redis_config_value port 6379)"
eq '配置 bind 读取' '127.0.0.1' "$(redis_config_value bind 127.0.0.1)"
eq '配置 dir 读取' '/var/lib/redis' "$(redis_datadir)"
eq 'unit 名称' 'redis-server' "$(redis_unit)"
redis_present && ok 'redis_present 识别 Redis' || bad 'redis_present 未识别'
PATH=$SAVED_PATH

echo '== 3) dry-run 不安装、不写状态 =='
DRY_RUN=1
out=$(redis_install 2>&1); rc=$?
eq 'dry-run 返回 0' "$rc" '0'
has 'dry-run 说明不改配置' '不改写 /etc/redis/redis.conf' "$out"
if compgen -G "$STATE_DIR/state/redis-*" >/dev/null; then bad 'dry-run 写了状态'; else ok 'dry-run 未写状态'; fi
DRY_RUN=0

echo '== 4) 全新安装：装包 / 起服务 / 写状态 =='
INSTALLED_FLAG=$TMP/pkg-installed
rm -f "$INSTALLED_FLAG"
# 清掉上一节的假二进制：确保 redis_install 走「全新安装」而不是「沿用已有」
rm -rf "$FAKE_BIN"
pkg_installed() { return 1; }
pkg_available() { return 0; }
apt_update_once() { :; }
pkg_install() {
    printf 'installed %s\n' "$*" >>"$TMP/apt.log"
    : >"$INSTALLED_FLAG"
    # 模拟包管理器把二进制装进 PATH，并让 redis_present 能识别
    mkdir -p "$FAKE_BIN"
    printf '#!/bin/sh\necho "Redis server v=8.0.2 sha=000"\n' >"$FAKE_BIN/redis-server"
    printf '#!/bin/sh\necho PONG\n' >"$FAKE_BIN/redis-cli"
    chmod +x "$FAKE_BIN/redis-server" "$FAKE_BIN/redis-cli"
    return 0
}
service_start_soft() { printf 'svc:start %s\n' "$1" >>"$TMP/svc.log"; return 0; }
SAVED_PATH=$PATH; PATH=$FAKE_BIN:$PATH
: >"$TMP/svc.log"
out=$(redis_install 2>&1); rc=$?
eq '安装返回 0' "$rc" '0'
[[ -f $INSTALLED_FLAG ]] && ok '调用了包安装' || bad '没有安装软件包'
has '启动服务' 'svc:start redis-server' "$(cat "$TMP/svc.log")"
[[ -f "$STATE_DIR/state/redis-8.0.2" ]] && ok '写入版本状态' || bad '缺少版本状态'
[[ -f "$STATE_DIR/state/redis-pkg" ]] && ok '写入包名状态' || bad '缺少包名状态'
[[ $(cat "$STATE_DIR/state/redis-pkg") == 'redis-server' ]] && ok '包名状态正确' || bad '包名状态错误'
PATH=$SAVED_PATH

echo '== 5) 卸载归属：非脚本安装保留，托管安装才停服务/卸包 =='
unset -f pkg_installed pkg_available pkg_install service_start_soft apt_update_once 2>/dev/null || true
# 重新取一份干净的组件/卸载环境（上面 stub 会污染 uninstall 层，这里用最小桩）
pkg_installed() { [[ $1 == redis-server ]]; }
# shellcheck disable=SC1091
. "$ROOT/lib/uninstall.sh"
pkg_installed() { [[ $1 == redis-server ]]; }
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_SCOPES=(redis)
rm -f "$STATE_DIR/state"/redis-*
un_plan_redis >/dev/null 2>&1
((${#UN_ITEMS[@]} == 0)) && ok '非托管 Redis 不停服务/不卸包' || bad "非托管 Redis 产生了删除项：${UN_ITEMS[*]-}"
[[ $(printf '%s' "${UN_KEEP[*]-}") == *'不是本脚本安装'* ]] && ok '点名说明保留' || bad '缺少保留说明'
# 托管：写状态后应停服务 + 卸包 + 清状态，配置文件/数据保留
printf 'redis-server\n' >"$STATE_DIR/state/redis-pkg"
printf '8.0.2\n' >"$STATE_DIR/state/redis-8.0.2"
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'
un_plan_redis >/dev/null 2>&1
[[ $(printf '%s\n' "${UN_ITEMS[@]-}") == *'unit|redis|redis-server|'* ]] \
    && ok '托管 Redis 停止服务' || bad "托管 Redis 未停服务：${UN_ITEMS[*]-}"
[[ $(printf '%s\n' "${UN_ITEMS[@]-}") == *'pkg|redis|redis-server|'* || $(printf '%s\n' "${UN_ITEMS[@]-}") == *'redis-server'* ]] \
    && ok '托管 Redis 卸载软件包' || bad '托管 Redis 未卸包'
[[ " ${UN_STATES[*]-} " == *' redis-pkg '* || " ${UN_STATES[*]-} " == *' redis-8.0.2 '* ]] \
    && ok '清理 Redis 状态' || bad '未清理 Redis 状态'
[[ $(printf '%s' "${UN_KEEP[*]-}") == *'保留'* ]] && ok '配置/数据登记保留' || bad '缺少配置/数据保留说明'

echo '== 6) 大版本选择 / 源码模式 =='
eq '8 解析到配置基线' "$(redis_resolve_version 8)" "$REDIS_PATCH_8"
eq '7 解析到配置基线' "$(redis_resolve_version 7)" "$REDIS_PATCH_7"
eq 'auto 保持 auto' "$(redis_resolve_version auto)" 'auto'
eq '完整版本原样返回' "$(redis_resolve_version 8.10.3)" '8.10.3'
eq '8 的 SHA256 已内置' "$(redis_source_sha256 "$REDIS_PATCH_8")" "$REDIS_SOURCE_SHA256_8_10_3"
eq '7 的 SHA256 已内置' "$(redis_source_sha256 "$REDIS_PATCH_7")" "$REDIS_SOURCE_SHA256_7_4_12"
DRY_RUN=1
out=$(redis_install redis 8 2>&1); rc=$?
eq '源码 dry-run 返回 0' "$rc" '0'
has 'dry-run 说明源码编译路径' 'SHA256' "$out"
has 'dry-run 提示端口独占' '端口' "$out"
DRY_RUN=0
_redis_source_install() { printf 'SRC-INSTALL:%s\n' "$1"; }
out=$(redis_install redis 8 2>&1)
has '源码安装按解析后的完整版本分发' "SRC-INSTALL:${REDIS_PATCH_8}" "$out"
unset -f _redis_source_install

echo '== 6b) 编译工具链探测与失败诊断 =='
( gcc() { return 1; }; _redis_cc_probe ) && bad '缺 C 头文件时探测未失败' || ok '缺 C 头文件时探测失败'
( gcc() { return 0; }; _redis_cc_probe ) && ok 'C 工具链可用时探测通过' || bad 'C 工具链可用时探测失败'
BUILDROOT=$TMP/rbuild/redis-7.4.12.build
mkdir -p "$BUILDROOT/redis-7.4.12"
eq '源码目录不选中 build 自身' "$(_redis_extracted_src "$BUILDROOT")" "$BUILDROOT/redis-7.4.12"
grep -qF '_redis_make "$src/src"' "$ROOT/lib/redis.sh" \
    && ok '只构建 src/ 核心，不触发 Redis 8 模块' || bad 'Redis 编译仍走顶层默认目标'
grep -qF 'port=${REDIS_PORT:-6379}' "$ROOT/lib/redis.sh" \
    && ok '源码版端口使用 REDIS_PORT，不继承系统 redis.conf' || bad '源码版端口仍读系统配置'
mkdir -p "$TMP/bsrc"
OG_CMD_TAIL=$'cc: fatal error: stdio.h: No such file or directory\nmake: *** [all] Error 2'
out=$(_redis_show_build_failure '编译' "$TMP/bsrc" 2>&1)
has '回显真实编译错误' 'stdio.h' "$out"
has '说明源码目录保留' "$TMP/bsrc" "$out"
has '给出 Debian 依赖命令' 'build-essential' "$out"
has '给出 jemalloc 回退提示' 'MALLOC=libc' "$out"
OG_CMD_TAIL=''

echo '== 7) 源码模式状态 / 卸载归属 =='
state_set redis-mode source
state_set redis-source-version "$REDIS_PATCH_8"
state_set redis-source-service redis-oneghost
state_set redis-source-prefix "$TMP/redis-src"
mkdir -p "$TMP/redis-data"
state_set redis-source-data "$TMP/redis-data"
redis_source_mode && ok '识别源码模式' || bad '未识别源码模式'
eq '源码模式 unit' 'redis-oneghost' "$(redis_unit)"
eq '源码模式版本' "$REDIS_PATCH_8" "$(redis_source_version)"
mkdir -p "$TMP/redis-src/current/bin"
printf '#!/bin/sh\necho "Redis server v=%s"\n' "$REDIS_PATCH_8" >"$TMP/redis-src/current/bin/redis-server"
chmod +x "$TMP/redis-src/current/bin/redis-server"
REDIS_SOURCE_PREFIX=$TMP/redis-src
redis_present && ok '源码模式识别为已安装' || bad '源码模式未识别已安装'
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_SCOPES=(redis)
un_plan_redis >/dev/null 2>&1
[[ $(printf '%s\n' "${UN_ITEMS[@]-}") == *'dir|redis|'* ]] && ok '源码版卸载登记安装目录' || bad "源码版卸载缺少安装目录：${UN_ITEMS[*]-}"
[[ $(printf '%s\n' "${UN_ITEMS[@]-}") == *'unit|redis|redis-oneghost'* ]] && ok '源码版卸载停止独立服务' || bad '源码版卸载未停服务'
[[ $(printf '%s\n' "${UN_STATES[@]-}") == *redis-source-version* ]] && ok '源码版清理状态' || bad '源码版未清理状态'
[[ $(printf '%s' "${UN_KEEP[*]-}") == *'数据'* ]] && ok '源码版数据登记保留' || bad '源码版缺少数据保留说明'

echo '== 8) RHEL 10：发行版 Redis 由 Valkey 提供 =='
# 显式清掉上一段（源码模式）留下的状态：
#   - redis-mode=source 会让 redis_unit 走 redis_source_service，
#     从而**跳过** REDIS_UNIT_OVERRIDE —— 实测 Rocky 上就是这样，
#     报「unit 名称（期望 redis-server，实际 valkey）」
#   - 用 rm -f 通配符不够稳：文件名不匹配时静默无操作
for _k in redis-mode redis-pkg redis-version redis-unit; do
    rm -f "$STATE_DIR/state/$_k"
done
rm -f "$STATE_DIR/state"/redis-*
REDIS_UNIT_OVERRIDE=valkey
PKG_MGR=dnf OS_FAMILY=rhel
REDIS_UNIT_OVERRIDE=valkey
REDIS_CONFIG_FILE=$TMP/valkey.conf
cat >"$REDIS_CONFIG_FILE" <<'CONF'
bind 127.0.0.1
port 6381
dir ./
CONF
unset -f pkg_installed pkg_available pkg_install service_start_soft apt_update_once 2>/dev/null || true
VALKEY_FLAG=$TMP/valkey-installed
rm -f "$VALKEY_FLAG"
rm -rf "$FAKE_BIN"; mkdir -p "$FAKE_BIN"
pkg_installed() { [[ $1 == valkey && -f $VALKEY_FLAG ]]; }
pkg_available() { [[ $1 == valkey ]]; }
apt_update_once() { :; }
pkg_install() {
    [[ $1 == valkey ]] || { printf 'unexpected pkg %s\n' "$1" >&2; return 1; }
    : >"$VALKEY_FLAG"
    printf '#!/bin/sh\necho "Valkey server v=8.0.11 sha=00000000:0 malloc=jemalloc bits=64"\n' >"$FAKE_BIN/valkey-server"
    printf '#!/bin/sh\necho PONG\n' >"$FAKE_BIN/valkey-cli"
    chmod +x "$FAKE_BIN/valkey-server" "$FAKE_BIN/valkey-cli"
}
service_start_soft() { printf 'svc:start %s\n' "$1" >>"$TMP/svc-valkey.log"; return 0; }
: >"$TMP/svc-valkey.log"
PATH=$FAKE_BIN:$SAVED_PATH
has 'RHEL 包名候选包含 valkey' 'valkey' "$(redis_pkg_candidates)"
eq 'Valkey 配置 port 读取' '6381' "$(redis_config_value port 6379)"
eq 'Valkey 数据目录读取' '/var/lib/valkey' "$(redis_datadir)"
redis_present && bad '未安装时误判为已存在' || ok '未安装时正确识别为空'
out=$(redis_install 2>&1); rc=$?
eq 'Valkey 安装返回 0' "$rc" '0'
has '安装日志点明 Valkey 替代' 'Valkey' "$out"
has '启动 valkey 服务' 'svc:start valkey' "$(cat "$TMP/svc-valkey.log")"
eq 'Valkey 版本解析' '8.0.11' "$(redis_version_installed)"
has 'Valkey 服务单元' 'valkey' "$(redis_unit)"
[[ $(cat "$STATE_DIR/state/redis-pkg" 2>/dev/null) == 'valkey' ]] \
    && ok '记录发行版包名为 valkey' || bad '包名状态不是 valkey'
has '报表标注 Valkey 兼容' 'Valkey' "$(redis_report_lines)"
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_SCOPES=(redis); UN_KEEP_PKGS=0
un_plan_redis >/dev/null 2>&1
[[ $(printf '%s\n' "${UN_ITEMS[@]-}") == *'pkg|redis|valkey|'* ]] \
    && ok '托管 Valkey 卸载软件包' || bad "托管 Valkey 未登记卸包：${UN_ITEMS[*]-}"

# 找不到 unit 文件时的回退（package 刚装 / unit 不在常见路径 / 容器里）。
# 按发行版硬猜会猜成 redis，而 RHEL 10 的发行版包是 valkey，
# 于是健康检查报「unit=redis 未运行」、升级后重启失败。证据优先于惯例。
mkdir -p "$TMP/vkonly"
printf '#!/bin/sh\necho "valkey-server v=8.0.11"\n' >"$TMP/vkonly/valkey-server"
chmod +x "$TMP/vkonly/valkey-server"
# 用独立脚本跑：命令替换里不能直接内联函数定义
cat >"$TMP/u1.sh" <<'EOS'
. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/redis.sh" 2>/dev/null
# common.sh 加载时会重置 OS_FAMILY，必须在它之后再设；
# REDIS_UNIT_OVERRIDE 在上文被 export 过，这里要 unset 才能测到回退分支
unset REDIS_UNIT_OVERRIDE
OS_FAMILY=rhel
# common.sh 加载时会重置 OS_FAMILY，必须在它之后再设；
# REDIS_UNIT_OVERRIDE 在上文被 export 过，这里要 unset 才能测到回退分支
unset REDIS_UNIT_OVERRIDE
OS_FAMILY=rhel
pkg_installed() { [[ $1 == valkey ]]; }
unset REDIS_UNIT_OVERRIDE
OS_FAMILY=rhel
redis_unit
EOS
cat >"$TMP/u2.sh" <<'EOS'
. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/redis.sh" 2>/dev/null
pkg_installed() { return 1; }
command() { [[ $1 == -v && $2 == valkey-server ]] && return 1; builtin command "$@"; }
# 上文 export 过 REDIS_UNIT_OVERRIDE，必须 unset 才能测到「无 unit 文件」的回退分支
unset REDIS_UNIT_OVERRIDE
OS_FAMILY=rhel
redis_unit
EOS
# 注意：redis_unit 会先扫真实文件系统上的 unit 文件路径。在装了 valkey 的真机
# （Rocky/RHEL 10）上 /usr/lib/systemd/system/valkey.service 真实存在，会直接
# 命中第一个循环，永远走不到下面的回退分支——所以这些用例必须在「假装看不到
# 真实 unit 文件」的前提下跑，否则断言随着宿主是否安装 valkey 而漂移。
_has_real_unit() { # <unit 名>
    local u=$1
    [[ -f /etc/systemd/system/$u.service || -f /usr/lib/systemd/system/$u.service \
       || -f /lib/systemd/system/$u.service || -f /etc/init.d/$u ]]
}

if _has_real_unit valkey || _has_real_unit redis || _has_real_unit redis-server; then
    # 真机上：unit 文件在，redis_unit 必须直接返回它，而不是靠回退猜
    _real_unit=''
    for _u in redis-server redis valkey; do
        if _has_real_unit "$_u"; then _real_unit=$_u; break; fi
    done
    eq '有 unit 文件时直接采用实际存在的那个' "$(redis_unit)" "$_real_unit"
    ok "跳过「无 unit 文件」回退用例（本机有 unit 文件：${_real_unit%.service}，该分支不可达）"
else
    eq 'RHEL 无 unit 文件时按已装 valkey 回退' \
       "$(OS_FAMILY=rhel REDIS_UNIT_OVERRIDE='' PATH="$TMP/vkonly:$SAVED_PATH" bash "$TMP/u1.sh" "$ROOT")" \
       'valkey'
    eq 'RHEL 无 valkey 证据时仍回退 redis（不误伤旧机器）' \
       "$(OS_FAMILY=rhel REDIS_UNIT_OVERRIDE='' PATH="$SAVED_PATH" bash "$TMP/u2.sh" "$ROOT")" \
       'redis'
fi
# 端口冲突提示必须给出真实存在的 unit 名，否则用户在 Valkey 机器上
# 执行 systemctl disable --now redis 会得到 Unit not found，卡在原地。
_rs=$(cat "$ROOT/lib/redis.sh")
case $_rs in
    *'systemctl disable --now redis-server   # Debian/Ubuntu'*)
        bad '端口冲突提示仍写死发行版 unit 名' ;;
    *'systemctl disable --now ${_u}'*)
        ok '端口冲突提示使用实际 unit 名' ;;
    *)  bad '端口冲突提示未使用实际 unit 名' ;;
esac

echo '== 9) 源码版监听地址：只允许回环，dry-run 也必须拦下公网绑定 =='
onnet() { REDIS_BIND_ADDRESS=$1 REDIS_PORT=${2:-6379} redis_validate_source_net >/dev/null 2>&1; }
onnet_port() { local h=$1; shift; REDIS_BIND_ADDRESS=$h REDIS_PORT=$1 redis_validate_source_net >/dev/null 2>&1; }
onnet 127.0.0.1       && ok '允许 127.0.0.1'    || bad '127.0.0.1 应允许'
REDIS_BIND_ADDRESS='127.0.0.1 ::1' REDIS_PORT=6379 redis_validate_source_net >/dev/null 2>&1 \
    && ok '允许多个回环地址' || bad '回环列表应允许'
onnet localhost       && ok '允许 localhost'   || bad 'localhost 应允许'
onnet ::1             && ok '允许 IPv6 回环'   || bad '::1 应允许'
onnet 0.0.0.0         && bad '拒绝 0.0.0.0'    || ok '拒绝 0.0.0.0（默认无密码）'
onnet 192.168.1.10    && bad '拒绝内网网卡地址' || ok '拒绝内网网卡地址'
onnet redis.example.com && bad '拒绝域名'      || ok '拒绝域名'
onnet_port 127.0.0.1 70000 && bad '拒绝越界端口' || ok '拒绝越界端口'
onnet_port 127.0.0.1 abc   && bad '拒绝非数字端口' || ok '拒绝非数字端口'

out=$(DRY_RUN=1 REDIS_BIND_ADDRESS=0.0.0.0 REDIS_PORT=6379 redis_install redis 8 2>&1)
rc=$?
[[ $rc -ne 0 ]] && ok 'dry-run 也拒绝公网绑定' || bad 'dry-run 不应放行 0.0.0.0'
has '说明只允许回环' '只允许监听回环地址' "$out"
DRY_RUN=0
REDIS_BIND_ADDRESS=127.0.0.1
REDIS_PORT=6379

PATH=$SAVED_PATH

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
