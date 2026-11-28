#!/usr/bin/env bash
# ===========================================================================
# OneGhost 进度引擎：阶段级进度条 + 长命令心跳（从 common.sh 抽出并增强）
# ---------------------------------------------------------------------------
# 公共 API 与全局变量和旧实现 100% 兼容，调用方（nginx / php / db / https /
# uninstall / OneGhost）无需改动：
#   progress_supported  progress_init  progress_step  progress_finish
#   _ws_run_capture  _ws_ticker_start  _ws_ticker_stop
#   _ws_live_reset   _ws_live_render   _ws_bar
#   ws_human_time  ws_human_bytes  _ws_http_size  _ws_pkg_installed_quiet
#   _ws_live_pkgs  _ws_apt_prepare  _ws_pkgs_done
#   OG_TASK_TOTAL / OG_TASK_IDX / OG_TASK_START / OG_TASK_LAST / OG_PROGRESS_BAR
#   OG_TICKER_ON / OG_TICKER_PID / OG_TICK_SHOWN / OG_STAGE_LABEL / OG_STAGE_BASE
#   OG_STAGE_SPAN / OG_LIVE_* / OG_CMD_LABEL / OG_CMD_TAIL / OG_CMD_TAIL_LINES
#   OG_NO_PROGRESS
#
# 设计要点：
#  1) 不破坏既有输出契约：宽度未知（非 tty 且没有 COLUMNS）时输出与旧实现一致；
#     百分比 = 已完成阶段，最后一步没跑完绝不出现 100%；步骤超预算钉死总数。
#  2) 宽度自适应：_ws_term_width 按 OG_PROGRESS_WIDTH > COLUMNS > tput cols 取
#     终端宽度；宽度已知时阶段行 / 心跳行按显示宽度截断，条宽在 8..22 间伸缩，
#     心跳先清整行（\r\033[K）再写，保证不折行、不留残影；0 = 未知/不限制。
#  3) CJK 宽度：_ws_display_width / _ws_fit 按「中文/全角 2 列、ASCII 1 列」
#     计算（跳过 ANSI 转义），按 UTF-8 字符边界截断并以 … 结尾；纯 bash，
#     不依赖 python / perl / wc。
#  4) 颜色与字形降级：NO_COLOR、TERM=dumb、stderr 非 tty 时不输出 ANSI 转义；
#     LC_ALL / LC_CTYPE 显式为非 UTF-8（如 LC_ALL=C）或 OG_ASCII_BAR=1 时，
#     条用 # / -、截断符用 ...。LANG 未设置不触发降级（容器里默认即如此）。
#  5) 透明模式：OG_TRACE=1 时 _ws_run_capture 不挂心跳，边跑边把命令输出镜像到
#     stderr（不丢行、不写 \r），同时完整写 OG_LOG；rc 用 PIPESTATUS 原样返回，
#     失败仍填充 OG_CMD_TAIL（末尾 OG_CMD_TAIL_LINES 行）。
#  6) 健壮性：ticker 子 shell 在 stderr 已关闭时静默退出，不产生 EBADF 噪音；
#     _ws_ticker_stop 幂等；重复 source 不重置状态（OG_PROGRESS_SH_LOADED 守卫）；
#     兼容 bash 4.2（不用 nameref / ${var@Q} / ${var,,}），不 set -e；顶层只
#     定义函数与默认值，无输出无副作用，诊断一律 stderr。
# ===========================================================================

# 被非 bash 解释器 source 时尽早给出明确报错（与 common.sh 的守卫一致）
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 进度引擎只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi

# bash 4.2+：本文件依赖数组与 printf -v 等特性；更低版本给出明确报错而不是行为错乱
if (( ${BASH_VERSINFO[0]:-0} < 4 )) || \
   { (( ${BASH_VERSINFO[0]:-0} == 4 )) && (( ${BASH_VERSINFO[1]:-0} < 2 )); }; then
    printf '[FAIL] OneGhost 需要 bash 4.2+（当前 %s），请升级 bash 或用容器运行。\n' \
        "${BASH_VERSION}" >&2
    exit 1
fi

# 重复 source（例如 common.sh 已引入、测试又显式 source 一次）不重复初始化：
# 进度状态属于运行期数据，重置会丢掉 OG_TASK_* / OG_LIVE_*，这里直接整体跳过。
if [ -n "${OG_PROGRESS_SH_LOADED:-}" ]; then
    return 0
fi
OG_PROGRESS_SH_LOADED=1

# ---------------------------------------------------------------------------
# 全局状态（与旧 common.sh 完全同名同义）
# ---------------------------------------------------------------------------
OG_TASK_TOTAL=0
OG_TASK_IDX=0
OG_TASK_START=0
OG_TASK_LAST=0
OG_PROGRESS_BAR=0
OG_TICKER_ON=0
OG_TICKER_PID=''
OG_TICK_SHOWN=0
# 当前阶段在整个进度条里的区间：进入时从 base 开始，真正做完才到 base+span
OG_STAGE_LABEL=''
OG_STAGE_BASE=0
OG_STAGE_SPAN=0
# 心跳里可以显示的真实进度来源（由调用方在命令前设置）：
#   file —— 正在写入的下载文件（配合 OG_LIVE_TOTAL 显示百分比 / 速度）
#   pkgs —— 正在安装的包清单（apt 另给出待下包数 OG_LIVE_DL_TOTAL）
#   make —— 编译产物 .o / 源文件 .c 的真实比例
#   tail —— 命令日志末尾一行（configure / 这类持续输出的命令）
#   ''   —— 只有「运行中 Xs」
OG_LIVE_KIND=''
OG_LIVE_FILE=''
OG_LIVE_TOTAL=0
OG_LIVE_PKGS=()
OG_LIVE_DL_TOTAL=0
OG_LIVE_TAIL_FILE=''
OG_LIVE_LABEL=''
# 无总量可算的阶段（configure / 编译安装）用显式阶段值推进，0-99
OG_LIVE_SUB=0
OG_LIVE_MAKE_SRC=''
OG_LIVE_MAKE_OBJ=''
# 命令捕获 / 调试开关（保留旧全局，供调用方与测试设置）
OG_CMD_LABEL=''
OG_CMD_TAIL=''
: "${OG_CMD_TAIL_LINES:=12}"
: "${OG_NO_PROGRESS:=0}"
: "${OG_TRACE:=0}"
: "${OG_ASCII_BAR:=0}"
: "${OG_PROGRESS_WIDTH:=}"
# 内部状态：上一帧心跳的显示宽度（NO_COLOR 下用空格擦行）、单字节数值、字符度量
_WS_LAST_LINE_W=0
_WS_BV=0
_WS_CW=0
_WS_CN=0

# ---------------------------------------------------------------------------
# 能力探测：颜色 / 字形 / 终端宽度
# ---------------------------------------------------------------------------
# stderr 是否允许输出 ANSI：NO_COLOR、TERM=dumb、非 tty 一律降级（不写转义）。
# OG_FORCE_ANSI=1 是内部排错/测试钩子，用来在无 tty 环境验证带色/带清行路径。
_ws_ansi_allowed() {
    [[ -n ${NO_COLOR:-} ]] && return 1
    [[ ${TERM:-} == dumb ]] && return 1
    (( ${OG_FORCE_ANSI:-0} == 1 )) && return 0
    [[ -t 2 ]]
}

# 是否使用 Unicode 字形（█ ░ …）：只有「显式」非 UTF-8 locale 才降级。
# 注意不能用 LANG 判断：容器 / CI 里 LANG、LC_ALL 常常都没设，此时默认仍是
# 可用的 UTF-8 终端，降级会让 █ 测试与真实观感都变差。
_ws_unicode_ok() {
    (( ${OG_ASCII_BAR:-0} == 1 )) && return 1
    local lc
    for lc in "${LC_ALL:-}" "${LC_CTYPE:-}"; do
        [[ -n $lc ]] || continue
        case $lc in
            *[Uu][Tt][Ff]*8*) continue ;;
            *) return 1 ;;
        esac
    done
    return 0
}

# 截断符：Unicode 模式 …，降级模式 ...
# 心跳是否处于「原地刷新」模式：真 tty，或测试钩子强制开启
_ws_live_mode() {
    [[ -t 2 ]] && return 0
    (( ${OG_FORCE_ANSI:-0} == 1 ))
}

# 心跳是否正占着终端一行：日志 / 其它输出前要先清行，否则会粘在心跳行尾，
# 再被下一次刷新擦掉。common.sh 的 log_raw 通过 declare -F 探测后调用。
_ws_ticker_active() {
    (( ${OG_TICK_SHOWN:-0} == 1 )) && [[ -n ${OG_TICKER_PID:-} ]]
}

# 终端宽度：OG_PROGRESS_WIDTH > COLUMNS > （tty 时）tput cols；0 = 未知/不限制。
# 宽度未知时上层保持旧输出、不做截断 —— 这是既有测试稳定性的前提。
_ws_term_width() {
    local v
    if [[ -n ${OG_PROGRESS_WIDTH:-} ]]; then
        v=$OG_PROGRESS_WIDTH
        if [[ $v =~ ^[0-9]+$ ]]; then
            (( v > 0 )) && { printf '%s' "$v"; return 0; }
            printf '0'
            return 0
        fi
    fi
    if [[ -n ${COLUMNS:-} ]]; then
        v=$COLUMNS
        if [[ $v =~ ^[0-9]+$ ]]; then
            (( v > 0 )) && { printf '%s' "$v"; return 0; }
            printf '0'
            return 0
        fi
    fi
    if [[ -t 2 ]] && command -v tput >/dev/null 2>&1; then
        v=$(tput cols 2>/dev/null || printf '')
        if [[ ${v:-} =~ ^[0-9]+$ ]] && (( v > 0 )); then
            printf '%s' "$v"
            return 0
        fi
    fi
    printf '0'
}

# 心跳行的可用列宽（与 _ws_term_width 的差别都在这里，别混用）：
#   1) 优先问真实终端：COLUMNS 可能是 sudo / tmux 带进来的过期值；
#   2) 拿不到列宽时按 80 列保守处理 —— 心跳是 \r 原地覆盖，一旦折行，
#      \033[K 只清得掉最后一行，旧帧会一帧帧堆在屏幕上（用户看到的就是
#      「进度条从上到下铺满屏幕」）；
#   3) 预留最后一列，避免个别终端在最后一列就触发自动换行；
#   4) 超宽终端上限 100 列，一行内始终读得完。
_ws_live_width() {
    local cols=''
    if [[ -z ${OG_PROGRESS_WIDTH:-} && -t 2 ]] && command -v tput >/dev/null 2>&1; then
        cols=$(tput cols 2>/dev/null || true)
    fi
    if [[ ! ${cols:-} =~ ^[0-9]+$ ]] || (( cols <= 0 )); then
        cols=$(_ws_term_width)
    fi
    [[ ${cols:-} =~ ^[0-9]+$ ]] || cols=0
    (( cols <= 0 )) && cols=80
    (( cols > 100 )) && cols=100
    (( cols > 1 )) && cols=$(( cols - 1 ))
    printf '%s' "$cols"
}

# ---------------------------------------------------------------------------
# CJK 显示宽度：纯 bash 实现（不做任何外部命令调用，ticker 每秒都会用到）
# ---------------------------------------------------------------------------
# 单字节数值（'x 形式，C locale 下按字节取值）；结果写 _WS_BV，避免命令替换。
_ws_byte_value() {
    local LC_ALL=C c=${1-}
    _WS_BV=0
    [[ -n $c ]] || return 0
    printf -v _WS_BV '%d' "'$c" 2>/dev/null || _WS_BV=0
    return 0
}

# s 中下标 i 处若是 ANSI 转义，_WS_CN 设为整个转义序列的字节数；否则 _WS_CN=1。
_ws_escape_len() {
    local LC_ALL=C s=${1-} i=${2:-0} n b
    n=${#s}
    _WS_CN=1
    i=$(( i + 1 ))
    if [[ ${s:i:1} != '[' ]]; then
        (( i < n )) && _WS_CN=2
        return 0
    fi
    i=$(( i + 1 ))
    while (( i < n )); do
        b=${s:i:1}
        _ws_byte_value "$b"
        i=$(( i + 1 ))
        (( _WS_BV >= 64 && _WS_BV <= 126 )) && break
    done
    _WS_CN=$(( i - ${2:-0} ))
    return 0
}

# s 中从字节下标 i 开始的一个字符：_WS_CN = 字节数，_WS_CW = 显示列数。
# 规则：ASCII 1 列；2 字节字符（拉丁/希腊/西里尔）1 列；3 字节只有在 CJK /
# 全角区段才算 2 列（…、█、░ 这类符号仍是 1 列，否则进度条会被算宽一倍）；
# 4 字节（emoji / 扩展区）2 列；续字节不单独计宽。
_ws_char_metrics() {
    local LC_ALL=C s=${1-} i=${2:-0} b0 b1 b2 v0 v1 v2 cp
    _WS_CW=0
    _WS_CN=1
    b0=${s:i:1}
    [[ -n $b0 ]] || return 0
    _ws_byte_value "$b0"
    v0=$_WS_BV
    if (( v0 < 128 )); then
        _WS_CW=1
        (( v0 < 32 || v0 == 127 )) && _WS_CW=0
        return 0
    fi
    if (( v0 < 192 )); then
        return 0                     # 孤立续字节：不计宽
    fi
    if (( v0 < 224 )); then
        b1=${s:i+1:1}
        if [[ -n $b1 ]]; then _ws_byte_value "$b1"; v1=$_WS_BV; else v1=128; fi
        _WS_CN=2
        cp=$(( (v0 - 192) * 64 + (v1 - 128) ))
        # 谚文字母 U+1100..U+115F 在 2 字节区，按 2 列；其余 2 字节字符 1 列
        if (( cp >= 4352 && cp <= 4447 )); then _WS_CW=2; else _WS_CW=1; fi
        return 0
    fi
    if (( v0 < 240 )); then
        b1=${s:i+1:1}
        b2=${s:i+2:1}
        if [[ -n $b1 ]]; then _ws_byte_value "$b1"; v1=$_WS_BV; else v1=128; fi
        if [[ -n $b2 ]]; then _ws_byte_value "$b2"; v2=$_WS_BV; else v2=128; fi
        _WS_CN=3
        cp=$(( (v0 - 224) * 4096 + (v1 - 128) * 64 + (v2 - 128) ))
        _WS_CW=1
        if (( (cp >= 0x2E80 && cp <= 0x303E) || (cp >= 0x3041 && cp <= 0x33FF) || \
              (cp >= 0x3400 && cp <= 0x4DBF) || (cp >= 0x4E00 && cp <= 0x9FFF) || \
              (cp >= 0xA000 && cp <= 0xA4CF) || (cp >= 0xAC00 && cp <= 0xD7A3) || \
              (cp >= 0xF900 && cp <= 0xFAFF) || (cp >= 0xFE10 && cp <= 0xFE19) || \
              (cp >= 0xFE30 && cp <= 0xFE6F) || (cp >= 0xFF00 && cp <= 0xFF60) || \
              (cp >= 0xFFE0 && cp <= 0xFFE6) )); then
            _WS_CW=2
        fi
        return 0
    fi
    _WS_CN=4
    _WS_CW=2                          # emoji / 扩展区：统一按 2 列
    return 0
}

# 字符串显示宽度（跳过 ANSI 转义；中文/全角 2 列）
_ws_display_width() {
    local LC_ALL=C s=${1-} width=0 i n
    n=${#s}
    i=0
    while (( i < n )); do
        if [[ ${s:i:1} == $'\033' ]]; then
            _ws_escape_len "$s" "$i"
            i=$(( i + _WS_CN ))
            continue
        fi
        _ws_char_metrics "$s" "$i"
        width=$(( width + _WS_CW ))
        i=$(( i + _WS_CN ))
    done
    printf '%s' "$width"
}

# 按显示宽度截断：不超宽原样返回；超宽按 UTF-8 字符边界截断并补 …（ASCII 模式 ...）。
# 不切断多字节字符，也不把 ANSI 转义切坏。max<0 按 0 处理。
_ws_fit() {
    local s=${1-} max=${2:-0} marker=${3:-}
    local w n i out='' used=0 mw budget
    w=$(_ws_display_width "$s")
    (( max < 0 )) && max=0
    if (( w <= max )); then
        printf '%s' "$s"
        return 0
    fi
    if [[ -z $marker ]]; then
        if _ws_unicode_ok; then marker='…'; else marker='...'; fi
    fi
    mw=$(_ws_display_width "$marker")
    if (( mw > max )); then
        marker=''
        mw=0
    fi
    # 从这里开始按字节扫描；必须在字形判定（_ws_unicode_ok 会读取 LC_ALL）之后
    # 再切到 C locale —— bash 的 local 是动态作用域，提前设置会把「显式 locale」
    # 误判成 C，导致降级判断出错。
    local LC_ALL=C
    budget=$(( max - mw ))
    n=${#s}
    i=0
    while (( i < n )); do
        if [[ ${s:i:1} == $'\033' ]]; then
            _ws_escape_len "$s" "$i"
            out+=${s:i:_WS_CN}
            i=$(( i + _WS_CN ))
            continue
        fi
        _ws_char_metrics "$s" "$i"
        if (( _WS_CW > 0 && used + _WS_CW > budget )); then
            break
        fi
        out+=${s:i:_WS_CN}
        used=$(( used + _WS_CW ))
        i=$(( i + _WS_CN ))
    done
    # 截断点可能落在颜色序列中间：补一个 reset，避免颜色泄漏到后面的输出
    if [[ $out == *$'\033'* && $out != *$'\033[0m' ]]; then
        out+=$'\033[0m'
    fi
    printf '%s%s' "$out" "$marker"
}

# 日志末行：先按 \r 拆行再取最后一段。
# dnf 的下载进度是 \r 原地刷新的，直接 tail -n1 会把几百次刷新粘成一整行；
# make 的 "CC\tfile" 里的制表符在终端按 8 列渲染，但宽度计算只算 1 列。
_ws_tail_last_line() {
    local f=${1-} max=${2:-60} line
    [[ -n $f && -s $f ]] || return 0
    line=$(tail -c 262144 -- "$f" 2>/dev/null | LC_ALL=C tr '\r' '\n' | tail -n 1 2>/dev/null) || return 0
    line=${line//$'\t'/ }
    line=${line//$'\033'/}                       # 捕获文件里偶发的颜色转义残片
    while [[ $line == *'  '* ]]; do line=${line//  / }; done
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [[ -n $line ]] || return 0
    _ws_fit "$line" "$max"
}

# 把「当前包名 / 日志末行」这类细节接到心跳正文后面：放得下才接，
# 放不下就只丢细节 —— 阶段、计数、耗时永远保留在可见范围里。
_ws_with_detail() {
    local body=${1-} detail=${2-} avail=${3:-0} prefix=${4-'最后输出：'} room
    [[ -n $detail ]] || { printf '%s' "$body"; return 0; }
    room=$(( avail - $(_ws_display_width "$body") - 2 - $(_ws_display_width "$prefix") ))
    if (( room >= 8 )); then
        printf '%s  %s%s' "$body" "$prefix" "$(_ws_fit "$detail" "$room")"
    else
        printf '%s' "$body"
    fi
}

# 着色（仅在允许 ANSI 时）；用于低频的阶段行 / 收尾行，ticker 里不走这里。
# 语义色名 → ANSI 码。与 lib/common.sh 的 OG_CLR_* 一一对应，
# 这样 progress 里的调用点写 _ws_paint ok，而不是 _ws_paint 32。
_ws_paint() {
    local code=$1 text=${2-}
    case $code in
        ok|green)  code=32 ;;
        warn|yellow) code=33 ;;
        err|red)   code=31 ;;
        step|blue) code=34 ;;
        debug|cyan) code=36 ;;
        dim|gray)  code=90 ;;
        *)         code=${code//[!0-9]/} ;;
    esac
    if _ws_ansi_allowed; then
        printf '\033[%sm%s\033[0m' "$code" "$text"
    else
        printf '%s' "$text"
    fi
}

# 清掉上一帧心跳行：ANSI 可用时用 \r\033[K；NO_COLOR 等降级场景用空格擦除。
_ws_begin_line() {
    _ws_live_mode || return 0
    if _ws_ansi_allowed; then
        printf '\r\033[K' >&2
        return 0
    fi
    printf '\r' >&2
    if (( ${_WS_LAST_LINE_W:-0} > 0 )); then
        printf '%*s' "$_WS_LAST_LINE_W" '' >&2
    fi
    printf '\r' >&2
    return 0
}

# ---------------------------------------------------------------------------
# 基础格式化（输出契约被 tests/test-*-offline.sh 锁死，勿改）
# ---------------------------------------------------------------------------
progress_supported() {
    (( ${OG_NO_PROGRESS:-0} == 1 )) && return 1
    [[ -t 2 ]]
}

# 把秒数转成人读的时长：95s → 1m35s
ws_human_time() {
    local s=${1:-0}
    if (( s >= 3600 )); then
        printf '%dh%02dm%02ds' $(( s / 3600 )) $(( s % 3600 / 60 )) $(( s % 60 ))
    elif (( s >= 60 )); then
        printf '%dm%02ds' $(( s / 60 )) $(( s % 60 ))
    else
        printf '%ds' "$s"
    fi
}

# 字节数转人读：1536 → 1KB；1048576 → 1.0MB
ws_human_bytes() {
    local b=${1:-0}
    (( b >= 1073741824 )) && { printf '%d.%dGB' $(( b / 1073741824 )) $(( b % 1073741824 * 10 / 1073741824 )); return 0; }
    (( b >= 1048576 ))    && { printf '%d.%dMB' $(( b / 1048576 ))    $(( b % 1048576 * 10 / 1048576 )); return 0; }
    (( b >= 1024 ))       && { printf '%dKB'    $(( b / 1024 )); return 0; }
    printf '%dB' "$b"
}

# 进度条：_ws_bar 已完成 总量 宽度；字形每格 1 列（宽字符区段不适用于块元素）。
_ws_bar() {
    local done=$1 total=$2 width=${3:-22} filled i
    local on='█' off='░'
    (( total > 0 )) || return 0
    [[ ${width:-} =~ ^[0-9]+$ ]] || width=22
    (( width < 1 )) && return 0
    if ! _ws_unicode_ok; then
        on='#'
        off='-'
    fi
    filled=$(( done * width / total ))
    (( filled < 0 )) && filled=0
    (( filled > width )) && filled=$width
    for (( i = 0; i < filled; i++ )); do printf '%s' "$on"; done
    for (( i = filled; i < width; i++ )); do printf '%s' "$off"; done
}

# ---------------------------------------------------------------------------
# 阶段进度
# ---------------------------------------------------------------------------
# 安装/卸载开始前调用一次，告诉进度条一共几个阶段
progress_init() {
    OG_TASK_TOTAL=${1:-0}
    [[ ${OG_TASK_TOTAL:-} =~ ^[0-9]+$ ]] || OG_TASK_TOTAL=0
    OG_TASK_IDX=0
    OG_TASK_START=$SECONDS
    OG_TASK_LAST=$SECONDS
    OG_STAGE_LABEL=''
    OG_STAGE_BASE=0
    OG_STAGE_SPAN=0
    OG_LIVE_SUB=0
    if progress_supported; then
        OG_PROGRESS_BAR=1
        OG_TICKER_ON=1
    else
        OG_PROGRESS_BAR=0
        OG_TICKER_ON=0
    fi
    return 0
}

progress_step() {
    local label=${1-} pct='' now=$SECONDS prev='' width=0 eta='' idxpart pctpart
    local completed elapsed avg remain line pre avail
    (( OG_TASK_TOTAL > 0 )) || { log_step "$label"; return 0; }
    # 上一步用了多久：慢在下载还是慢在编译，用户一眼能看出来
    if (( OG_TASK_LAST > 0 && now - OG_TASK_LAST > 0 )); then
        prev="（上一步 $(ws_human_time $(( now - OG_TASK_LAST )))）"
    fi
    OG_TASK_LAST=$now
    # 进入这一步时，只有前面的阶段真正完成了；这里显示的是「已完成工作量」。
    # 曾经按 OG_TASK_IDX 算，进入第 4 个组件就直接 100%，组件还没装就宣告完成。
    OG_STAGE_BASE=$(( OG_TASK_IDX * 100 / OG_TASK_TOTAL ))
    OG_TASK_IDX=$(( OG_TASK_IDX + 1 ))
    # 步骤数超预算说明调用方算漏了（曾经把站点/证书各算两次，进度条一路
    # [7/7] [8/8] 往上爬）。这里钉死总数，只在日志里留痕，终端不给用户看。
    if (( OG_TASK_IDX > OG_TASK_TOTAL )); then
        [[ -n ${OG_LOG:-} ]] && printf '[%s] [WARN ] 步骤数超出预估总数（%d > %d）：%s\n' \
            "$(date '+%Y-%m-%d %H:%M:%S')" "$OG_TASK_IDX" "$OG_TASK_TOTAL" "$label" >> "$OG_LOG" 2>/dev/null
        OG_TASK_IDX=$OG_TASK_TOTAL
    fi
    OG_STAGE_SPAN=$(( OG_TASK_IDX * 100 / OG_TASK_TOTAL - OG_STAGE_BASE ))
    (( OG_STAGE_SPAN < 0 )) && OG_STAGE_SPAN=0
    OG_STAGE_LABEL=$label
    OG_LIVE_SUB=0
    # 阶段没做完最多给到 99%，100% 只留给 progress_finish
    pct=$OG_STAGE_BASE
    (( pct > 99 )) && pct=99
    [[ -n ${OG_LOG:-} ]] && printf '[%s] [STEP ] (%d/%d %d%%) %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$OG_TASK_IDX" "$OG_TASK_TOTAL" "$pct" "$label" >> "$OG_LOG" 2>/dev/null
    [[ ${OG_QUIET:-0} -eq 1 ]] && return 0
    printf -v idxpart '[%d/%d]' "$OG_TASK_IDX" "$OG_TASK_TOTAL"
    printf -v pctpart '%3d%%' "$pct"
    width=$(_ws_term_width)
    # 预计剩余时间：只在「已完成 >= 2 步、后面还有步骤、宽度足够」时附在行尾，
    # 避免在旧测试 / 窄终端上引入不必要的变化。
    completed=$(( OG_TASK_IDX - 1 ))
    if (( width > 0 && completed >= 2 && OG_TASK_TOTAL > OG_TASK_IDX && now > OG_TASK_START )); then
        elapsed=$(( now - OG_TASK_START ))
        avg=$(( elapsed / completed ))
        remain=$(( avg * (OG_TASK_TOTAL - completed) ))
        (( remain > 0 )) && eta="（预计剩余 ~$(ws_human_time "$remain")）"
    fi
    if (( OG_PROGRESS_BAR )); then
        local barw=22 tail=$prev tailw labelw need
        if (( width > 0 )); then
            # 布局：[i/n] + 空格 + 条 + 空格 + 百分比 + 两空格 + 标签 + 尾部
            local fixed=$(( ${#idxpart} + 1 + 1 + 4 + 2 ))
            if (( width < fixed + 8 )); then
                # 窄到连最短进度条都放不下：退化成一条压缩行，保证不折行
                line="$idxpart $pctpart  $label$prev"
                printf '%s\n' "$(_ws_fit "$line" "$width")" >&2
                return 0
            fi
            # 尾部（上一步耗时）优先保留；放不下时先丢 ETA，再压条，最后才截标签
            while :; do
                tailw=$(( $(_ws_display_width "$prev") + $(_ws_display_width "$eta") ))
                need=$(( fixed + 8 + 6 + tailw ))     # 最短条 8 + 标签至少 6
                (( need <= width )) && break
                if [[ -n $eta ]]; then eta=''; continue; fi
                prev=''
                tail=''
                break
            done
            tail=$prev$eta
            tailw=$(_ws_display_width "$tail")
            # 条宽在 8..22 间按可用空间伸缩，给标签至少留 6 列
            barw=22
            local cap=$(( width - fixed - 6 - tailw ))
            (( barw > cap )) && barw=$cap
            (( barw > 22 )) && barw=22
            (( barw < 8 )) && barw=8
            labelw=$(( width - fixed - barw - tailw ))
            if (( labelw < 0 )); then
                # 极端窄（尾部太长）：丢掉尾部，只保证关键信息（序号/百分比/标签）
                tail=''
                tailw=0
                labelw=$(( width - fixed - barw ))
            fi
            (( labelw < 0 )) && labelw=0
            label=$(_ws_fit "$label" "$labelw")
        else
            barw=22
            tail=$prev
        fi
        if _ws_ansi_allowed; then
            printf '%s %s %s  %s%s\n' \
                "$(_ws_paint step "$idxpart")" "$(_ws_bar "$pct" 100 "$barw")" \
                "$(_ws_paint debug "$pctpart")" "$label" "$(_ws_paint dim "$tail")" >&2
        else
            printf '%s %s %s  %s%s\n' \
                "$idxpart" "$(_ws_bar "$pct" 100 "$barw")" "$pctpart" "$label" "$tail" >&2
        fi
    else
        pre="[$OG_TASK_IDX/$OG_TASK_TOTAL $pctpart] "
        if (( width > 0 )); then
            local prew tailw2 avail2
            prew=$(_ws_display_width "$pre")
            tailw2=$(_ws_display_width "$prev")
            avail2=$(( width - prew - tailw2 ))
            if (( avail2 < 0 )); then
                line=$(_ws_fit "${pre}${label}${prev}" "$width")
            else
                line="${pre}$(_ws_fit "$label" "$avail2")${prev}"
            fi
            printf '%s\n' "$line" >&2
        else
            printf '%s%s%s\n' "$pre" "$label" "$prev" >&2
        fi
    fi
    return 0
}

# 全部阶段结束：给一行收尾，明确「不是卡住，是自己跑完了」
progress_finish() {
    (( OG_TASK_TOTAL > 0 )) || return 0
    local spent=$(( SECONDS - OG_TASK_START ))
    local width barw=22 tail txt fixed avail
    [[ -n ${OG_LOG:-} ]] && printf '[%s] [STEP ] 完成 %d 个阶段，总用时 %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$OG_TASK_TOTAL" "$(ws_human_time "$spent")" >> "$OG_LOG" 2>/dev/null
    [[ ${OG_QUIET:-0} -eq 1 ]] && return 0
    tail="$OG_TASK_TOTAL 个阶段全部完成，总用时 $(ws_human_time "$spent")"
    width=$(_ws_term_width)
    if (( OG_PROGRESS_BAR )); then
        if (( width > 0 )); then
            fixed=$(( 6 + 1 + 1 + 4 + 2 ))     # [done] + 空格 + 条 + 空格 + 100% + 两空格
            avail=$(( width - fixed - 8 ))
            if (( avail < 8 )); then
                txt="[done] 100%  $tail"
                printf '%s\n' "$(_ws_fit "$txt" "$width")" >&2
                return 0
            fi
            barw=22
            (( barw > avail )) && barw=$avail
            (( barw < 8 )) && barw=8
            tail=$(_ws_fit "$tail" "$(( width - fixed - barw ))")
        fi
        if _ws_ansi_allowed; then
            printf '%s %s %s  %s\n' \
                "$(_ws_paint ok '[done]')" "$(_ws_bar 1 1 "$barw")" \
                "$(_ws_paint ok '100%')" "$tail" >&2
        else
            printf '[done] %s 100%%  %s\n' "$(_ws_bar 1 1 "$barw")" "$tail" >&2
        fi
    else
        txt="[done 100%] $tail"
        if (( width > 0 )); then
            txt=$(_ws_fit "$txt" "$width")
        fi
        printf '%s\n' "$txt" >&2
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 静默探测 / 远端大小 / 待装清单（从 common.sh 原样保留）
# ---------------------------------------------------------------------------
# 静默探测某个具体包名是否已装：心跳每秒调用一次，不能走 ensure_os / 日志
_ws_pkg_installed_quiet() {
    local st
    case ${PKG_MGR:-} in
        # 不用管道 + grep -q：grep 命中即退出会让 dpkg-query 收到 SIGPIPE，
        # pipefail 下被误判成「没装」（与 systemctl | grep 的老坑同源）
        apt)
            st=$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) || return 1
            [[ $st == *'install ok installed'* ]] ;;
        dnf|yum) rpm -q "$1" >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

# 远端文件大小：用于下载进度百分比；取最后一个 Content-Length（重定向后的最终响应）
_ws_http_size() {
    local url=$1 len
    len=$(curl -fsSIL --connect-timeout 5 --max-time 10 "$url" 2>/dev/null \
          | tr -d '\r' | awk 'tolower($1)=="content-length:" { v=$2 } END { if (v != "") print v }')
    [[ ${len:-} =~ ^[0-9]+$ ]] && printf '%s' "$len" || printf '0'
}

# 待装清单只算真正还没装的：整批里多数包已存在时，进度不能一上来就「17/17」
_ws_live_pkgs() {
    local p
    OG_LIVE_PKGS=()
    for p in "$@"; do
        _ws_pkg_installed_quiet "$p" || OG_LIVE_PKGS+=("$p")
    done
    OG_LIVE_TOTAL=${#OG_LIVE_PKGS[@]}
}

# apt 的真实工作量：解完依赖后到底要装哪些包、其中多少需要下载。
# 这两次模拟只读索引、不安装；且只在终端显示进度时跑，非终端保持原路径，
# 不给 CI / 脚本化调用增加额外耗时。
_ws_apt_prepare() {
    local out uris
    if [[ ${PKG_MGR:-} != apt ]] || ! progress_supported; then
        _ws_live_pkgs "$@"
        OG_LIVE_DL_TOTAL=0
        return 0
    fi
    out=$(apt-get -s -y --no-install-recommends install "$@" 2>/dev/null) || out=''
    OG_LIVE_PKGS=()
    while read -r tag name _; do
        [[ $tag == Inst && -n ${name:-} ]] || continue
        OG_LIVE_PKGS+=("${name%%:*}")
    done <<< "$out"
    if (( ${#OG_LIVE_PKGS[@]} == 0 )); then
        # 模拟失败（索引缺失等）时退回逐包探测，至少还能显示安装阶段
        _ws_live_pkgs "$@"
        OG_LIVE_DL_TOTAL=0
        return 0
    fi
    OG_LIVE_TOTAL=${#OG_LIVE_PKGS[@]}
    uris=$(apt-get --print-uris -y --no-install-recommends install "$@" 2>/dev/null) || uris=''
    OG_LIVE_DL_TOTAL=$(grep -c "^'" <<< "$uris" 2>/dev/null || true)
    [[ ${OG_LIVE_DL_TOTAL:-} =~ ^[0-9]+$ ]] || OG_LIVE_DL_TOTAL=0
    return 0
}

# 清掉本次命令的实时进度来源，避免下一次心跳显示上一次的旧数据
_ws_live_reset() {
    OG_LIVE_KIND=''
    OG_LIVE_FILE=''
    OG_LIVE_TOTAL=0
    OG_LIVE_PKGS=()
    OG_LIVE_DL_TOTAL=0
    OG_LIVE_TAIL_FILE=''
    OG_LIVE_LABEL=''
    OG_LIVE_SUB=0
    OG_LIVE_MAKE_SRC=''
    OG_LIVE_MAKE_OBJ=''
    _WS_PHASE='' _WS_PHASE_VERB='' _WS_PHASE_PKG=''
    _WS_PHASE_CUR=0 _WS_PHASE_TOTAL=0
    _WS_DL_CUR=0 _WS_DL_TOTAL=0
}

# 已装上的包数：apt 用一次 dpkg-query 批量问，避免几十个包每秒 fork 几十次
_ws_pkgs_done() {
    local n=0 p
    if [[ ${PKG_MGR:-} == apt && ${#OG_LIVE_PKGS[@]} -gt 0 ]]; then
        n=$(dpkg-query -W -f='${Status}\n' "${OG_LIVE_PKGS[@]}" 2>/dev/null \
            | grep -c 'install ok installed' || true)
        if [[ ${n:-} =~ ^[0-9]+$ ]]; then printf '%s' "$n"; return 0; fi
    fi
    for p in "${OG_LIVE_PKGS[@]-}"; do
        [[ -n $p ]] || continue
        _ws_pkg_installed_quiet "$p" && n=$(( n + 1 ))
    done
    printf '%s' "$n"
}

# ---------------------------------------------------------------------------
# 装包阶段识别：现在到底在下载、安装、配置还是清理
# ---------------------------------------------------------------------------
# 结果写 _WS_* 全局，避免 _ws_live_render 里再做多次子 shell 回传。
_WS_PHASE='' _WS_PHASE_VERB='' _WS_PHASE_PKG=''
_WS_PHASE_CUR=0 _WS_PHASE_TOTAL=0
_WS_DL_CUR=0 _WS_DL_TOTAL=0

# 从捕获日志判断「现在正在下载 / 安装 / 配置 / 清理」，顺带取当前包名。
# 只看日志尾部：dnf 每次刷新下载进度都写一行，完整日志可能很大。
_ws_pkgs_scan() {
    local f=${OG_LIVE_TAIL_FILE:-} flat n unpack setup tx clean pkgline verb
    _WS_PHASE='' _WS_PHASE_VERB='' _WS_PHASE_PKG=''
    _WS_PHASE_CUR=0 _WS_PHASE_TOTAL=0
    _WS_DL_CUR=0 _WS_DL_TOTAL=${OG_LIVE_DL_TOTAL:-0}
    [[ ${_WS_DL_TOTAL:-} =~ ^[0-9]+$ ]] || _WS_DL_TOTAL=0
    [[ -n $f && -s $f ]] || return 0
    # dnf 的下载进度用 \r 原地刷新；不拆行的话「末行」是几百次刷新粘成的一整行
    flat=$(tail -c 262144 -- "$f" 2>/dev/null | LC_ALL=C tr '\r' '\n') || return 0
    [[ -n $flat ]] || return 0
    case ${PKG_MGR:-} in
        apt)
            _WS_DL_CUR=$(grep -c '^Get:' <<<"$flat" 2>/dev/null || true)
            unpack=$(grep -c '^Unpacking ' <<<"$flat" 2>/dev/null || true)
            setup=$(grep -c '^Setting up ' <<<"$flat" 2>/dev/null || true)
            [[ ${_WS_DL_CUR:-} =~ ^[0-9]+$ ]] || _WS_DL_CUR=0
            [[ ${unpack:-} =~ ^[0-9]+$ ]] || unpack=0
            [[ ${setup:-} =~ ^[0-9]+$ ]] || setup=0
            if (( setup > 0 )); then
                _WS_PHASE='config' _WS_PHASE_VERB='配置'
                _WS_PHASE_CUR=$setup
            elif (( unpack > 0 )); then
                _WS_PHASE='config' _WS_PHASE_VERB='安装'
                _WS_PHASE_CUR=$(( unpack + setup ))
            elif (( _WS_DL_CUR > 0 )); then
                _WS_PHASE='download' _WS_PHASE_VERB='下载'
                _WS_PHASE_CUR=$_WS_DL_CUR
                _WS_PHASE_TOTAL=$_WS_DL_TOTAL
            fi
            ;;
        *)
            # dnf4：(3/12): pkg.rpm 逐包刷新；dnf5：[ 3/12] 事务进度
            n=$(grep -oE '\([0-9]+/[0-9]+\):' <<<"$flat" 2>/dev/null | tail -n 1 || true)
            if [[ -z ${n:-} ]]; then
                n=$(grep -oE '^\[ *[0-9]+/[0-9]+\]' <<<"$flat" 2>/dev/null | tail -n 1 || true)
            fi
            if [[ ${n:-} =~ ([0-9]+)/([0-9]+) ]]; then
                _WS_DL_CUR=${BASH_REMATCH[1]}
                _WS_DL_TOTAL=${BASH_REMATCH[2]}
            fi
            tx=$(grep -cE '^[[:space:]]*(Installing|Upgrading|Downgrading|Reinstalling)[[:space:]]+: ' \
                 <<<"$flat" 2>/dev/null || true)
            clean=$(grep -cE '^[[:space:]]*Cleanup[[:space:]]+: ' <<<"$flat" 2>/dev/null || true)
            [[ ${tx:-} =~ ^[0-9]+$ ]] || tx=0
            [[ ${clean:-} =~ ^[0-9]+$ ]] || clean=0
            if (( clean > 0 )); then
                _WS_PHASE='cleanup' _WS_PHASE_VERB='清理'
                _WS_PHASE_CUR=$clean
                _WS_PHASE_TOTAL=$tx
            elif (( tx > 0 )); then
                _WS_PHASE='install' _WS_PHASE_VERB='安装'
                _WS_PHASE_CUR=$tx
                _WS_PHASE_TOTAL=$_WS_DL_TOTAL
            elif (( _WS_DL_CUR > 0 )); then
                _WS_PHASE='download' _WS_PHASE_VERB='下载'
                _WS_PHASE_CUR=$_WS_DL_CUR
                _WS_PHASE_TOTAL=$_WS_DL_TOTAL
            fi
            pkgline=$(grep -E '\([0-9]+/[0-9]+\):[[:space:]]*[^[:space:]]+|^[[:space:]]*(Installing|Upgrading|Downgrading|Reinstalling|Cleanup)[[:space:]]*:[[:space:]]*[^[:space:]]+' \
                      <<<"$flat" 2>/dev/null | tail -n 1 || true)
            if [[ -n ${pkgline:-} ]]; then
                pkgline=${pkgline#*:}
                pkgline=${pkgline#"${pkgline%%[![:space:]]*}"}
                pkgline=${pkgline%%[[:space:]]*}      # 只留包名，去掉行尾的 3/7 计数
                verb=$(_ws_fit "$pkgline" 28)
                _WS_PHASE_PKG=$verb
            fi
            ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# 心跳正文：把「真实在做什么」画成一行，同时推进外层进度条
# ---------------------------------------------------------------------------
# sub = 当前阶段内的真实完成度（0-99），由下载字节 / 包计数 / 编译目标数换算。
# 进度条只有一条（外层阶段条）：正文只负责回答「现在在下载、安装、编译还是复制」。
_ws_live_render() {
    local dur=$1 spd=${2:-0} label=${3:-} body='' bytes=0 total=0 pct=0 done=0 last=''
    local sub=0 overall=0 dl=0 dlt=0 dlf=0 instf=0 srcs=0 objs=0 phase='' pdone=0 ptotal=0
    local width barw head pctpart avail desc detail='' has_outer=0
    # 有外层阶段条时不再画内层小条：一条完整的条 + 一句「在干什么」更清楚
    (( OG_TASK_TOTAL > 0 && OG_STAGE_SPAN > 0 )) && has_outer=1
    case ${OG_LIVE_KIND:-} in
        file)
            if [[ -n ${OG_LIVE_FILE:-} && -f ${OG_LIVE_FILE:-} ]]; then
                bytes=$(wc -c < "$OG_LIVE_FILE" 2>/dev/null || printf 0)
            fi
            [[ ${bytes:-} =~ ^[0-9]+$ ]] || bytes=0
            total=${OG_LIVE_TOTAL:-0}
            [[ ${total:-} =~ ^[0-9]+$ ]] || total=0
            if (( total > 0 )); then
                pct=$(( bytes * 100 / total ))
                (( pct > 100 )) && pct=100
                sub=$pct
                (( sub > 99 )) && sub=99
                if (( has_outer )); then
                    body="${pct}%  $(ws_human_bytes "$bytes")/$(ws_human_bytes "$total")"
                else
                    body="$(_ws_bar "$bytes" "$total" 12)  ${pct}%  $(ws_human_bytes "$bytes")/$(ws_human_bytes "$total")"
                fi
            else
                body="已下载 $(ws_human_bytes "$bytes")"
            fi
            (( spd > 0 )) && body="$body  $(ws_human_bytes "$spd")/s"
            # 调用方有的传「下载 X」，有的只传对象名：统一成「正在下载 …」，但不重复动词
            desc=${OG_LIVE_LABEL:-${label:-}}
            case $desc in
                正在*) ;;
                下载*) desc="正在${desc}" ;;
                '') desc='正在下载' ;;
                *) desc="正在下载 $desc" ;;
            esac
            body="$desc  $body  · $(ws_human_time "$dur")"
            ;;
        pkgs)
            total=${OG_LIVE_TOTAL:-0}
            [[ ${total:-} =~ ^[0-9]+$ ]] || total=0
            done=$(_ws_pkgs_done)
            [[ ${done:-} =~ ^[0-9]+$ ]] || done=0
            _ws_pkgs_scan
            dlt=${_WS_DL_TOTAL:-0}
            dl=${_WS_DL_CUR:-0}
            phase=${_WS_PHASE:-}
            if (( total > 0 )); then
                instf=$(( done * 100 / total ))
                (( instf > 100 )) && instf=100
                # 心跳只说「现在在干什么」：下载按下载计数、安装按事务计数推进，
                # 不再拿「已装 0/N 个包」冒充进度（下载大包期间它一动不动）。
                case $phase in
                    install|config|cleanup)
                        pdone=${_WS_PHASE_CUR:-0}
                        ptotal=${_WS_PHASE_TOTAL:-0}
                        (( ptotal > 0 )) || ptotal=$total
                        (( pdone > ptotal )) && pdone=$ptotal
                        sub=$(( 60 + 39 * pdone / ptotal ))
                        (( sub > 99 )) && sub=99
                        body="正在${_WS_PHASE_VERB} ${pdone}/${ptotal}"
                        ;;
                    *)
                        if (( dlt > 0 )); then
                            dlf=$(( dl * 100 / dlt ))
                            (( dlf > 100 )) && dlf=100
                            sub=$(( 60 * dlf / 100 ))
                            (( sub > 59 )) && sub=59
                            body="正在下载 ${dl}/${dlt}"
                        else
                            # 日志里还没有可识别的进度：把末行摆出来，避免 0/N 像卡死
                            sub=$(( 39 * instf / 100 ))
                            body="${done}/${total} 个包"
                            detail=$(_ws_tail_last_line "${OG_LIVE_TAIL_FILE:-}" 48)
                        fi
                        ;;
                esac
                [[ -n ${_WS_PHASE_PKG:-} ]] && body="$body  ${_WS_PHASE_PKG}"
            else
                sub=90
                body="${OG_LIVE_LABEL:-安装软件包}  无需新装（已是最新）"
            fi
            body="$body  · $(ws_human_time "$dur")"
            ;;
        make)
            # 编译进度用真实文件数：源文件 .c 是总量，已生成的 .o 是完成量
            if [[ -n ${OG_LIVE_MAKE_SRC:-} ]]; then
                srcs=$(find "$OG_LIVE_MAKE_SRC" -type f -name '*.c' 2>/dev/null | wc -l | tr -d ' ')
            fi
            if [[ -n ${OG_LIVE_MAKE_OBJ:-} ]]; then
                objs=$(find "$OG_LIVE_MAKE_OBJ" -type f -name '*.o' 2>/dev/null | wc -l | tr -d ' ')
            fi
            [[ ${srcs:-} =~ ^[0-9]+$ ]] || srcs=0
            [[ ${objs:-} =~ ^[0-9]+$ ]] || objs=0
            if (( srcs > 0 )); then
                sub=$(( 40 + objs * 55 / srcs ))
                (( sub > 95 )) && sub=95
                body="${objs}/${srcs} 个目标"
            else
                sub=40
                body='编译中'
            fi
            last=$(_ws_tail_last_line "${OG_LIVE_TAIL_FILE:-}" 48)
            detail=$last
            body="正在编译 ${OG_LIVE_LABEL:-${label:-Nginx}}  $body  · $(ws_human_time "$dur")"
            ;;
        tail)
            sub=${OG_LIVE_SUB:-0}
            [[ ${sub:-} =~ ^[0-9]+$ ]] || sub=0
            (( sub > 99 )) && sub=99
            detail=$(_ws_tail_last_line "${OG_LIVE_TAIL_FILE:-}" 60)
            desc=${OG_LIVE_LABEL:-${label:-执行中}}
            if [[ -n $detail ]]; then
                body="$desc  $(ws_human_time "$dur")"
            else
                body="$desc  运行中 $(ws_human_time "$dur")"
            fi
            ;;
        *)
            body="运行中 $(ws_human_time "$dur")（${OG_LIVE_LABEL:-$label}）"
            ;;
    esac
    width=$(_ws_live_width)
    # 有总阶段数时，把阶段内真实完成度折算进外层进度条；否则保持单行心跳
    if (( OG_TASK_TOTAL > 0 && OG_STAGE_SPAN > 0 )); then
        overall=$(( OG_STAGE_BASE + OG_STAGE_SPAN * sub / 100 ))
        (( overall > 99 )) && overall=99
        printf -v head '[%d/%d]' "$OG_TASK_IDX" "$OG_TASK_TOTAL"
        printf -v pctpart '%3d%%' "$overall"
        barw=14
        # 固定部分：[i/n] + 空格 + 条 + 空格 + 百分比 + 两空格
        local fixed=$(( ${#head} + 1 + 1 + 4 + 2 ))
        # _ws_live_width 一定返回正数（拿不到真实列宽时按 80 列保守处理），
        # 这里始终按可用宽度截断，保证原地刷新时不会折行。
        if (( width < fixed + 8 + 6 )); then
            # 极窄：只保留正文
            avail=$width
            head=''
            barw=0
        else
            local cap=$(( width - fixed - 6 ))
            (( barw > cap )) && barw=$cap
            (( barw > 14 )) && barw=14
            (( barw < 8 )) && barw=8
            avail=$(( width - fixed - barw ))
            (( avail < 0 )) && avail=0
        fi
        body=$(_ws_fit "$body" "$avail")
        body=$(_ws_with_detail "$body" "$detail" "$avail")
        _ws_begin_line
        local wrc=0
        if [[ -n $head ]] && _ws_ansi_allowed; then
            printf '%s %s %s  %s' \
                "$(_ws_paint debug "$head")" "$(_ws_bar "$overall" 100 "$barw")" \
                "$(_ws_paint debug "$pctpart")" "$body" >&2 || wrc=1
        elif [[ -n $head ]]; then
            printf '%s %s %s  %s' "$head" "$(_ws_bar "$overall" 100 "$barw")" "$pctpart" "$body" >&2 || wrc=1
        else
            printf '%s' "$body" >&2 || wrc=1
        fi
        if _ws_live_mode && ! _ws_ansi_allowed; then
            if [[ -n $head ]]; then
                _WS_LAST_LINE_W=$(( ${#head} + 8 + barw + $(_ws_display_width "$body") ))
            else
                _WS_LAST_LINE_W=$(_ws_display_width "$body")
            fi
        fi
        return "$wrc"
    else
        head='  ⋯ '
        if (( width < 4 )); then
            avail=$width
            head=''
        else
            avail=$(( width - 4 ))
        fi
        body=$(_ws_fit "$body" "$avail")
        body=$(_ws_with_detail "$body" "$detail" "$avail")
        _ws_begin_line
        local wrc2=0
        if [[ -n $head ]] && _ws_ansi_allowed; then
            # 用 _ws_paint 而不是手拼转义：单引号里的 \033 是四个普通字符，
            # 不是 ESC，拼出来会变成字面量 "\033[36m"（实测就显示成了这样）。
            printf '  %s⋯%s %s' \
                "$(_ws_paint debug '')" "$(_ws_paint dim '')" "$body" >&2 || wrc2=1
        elif [[ -n $head ]]; then
            printf '  ⋯ %s' "$body" >&2 || wrc2=1
        else
            printf '%s' "$body" >&2 || wrc2=1
        fi
        if _ws_live_mode && ! _ws_ansi_allowed; then
            if [[ -n $head ]]; then
                _WS_LAST_LINE_W=$(( 4 + $(_ws_display_width "$body") ))
            else
                _WS_LAST_LINE_W=$(_ws_display_width "$body")
            fi
        fi
        return "$wrc2"
    fi
}

# ---------------------------------------------------------------------------
# 心跳 ticker：后台子 shell 每秒刷新一次，停止时清掉这一行
# ---------------------------------------------------------------------------
# stderr 是否仍然打开：父进程 `exec 2>&-` 之后心跳继续写会不断产生 EBADF
# 噪音（bash 的 write error 在部分场景会落到终端）。探测目录不存在时按「打开」
# 处理，避免把不认识 /proc 的环境误判成关闭。
_ws_fd2_open() {
    if [[ -d /dev/fd ]]; then
        [[ -e /dev/fd/2 ]]
        return
    fi
    if [[ -d /proc/self/fd ]]; then
        [[ -e /proc/self/fd/2 ]]
        return
    fi
    return 0
}

_ws_ticker_start() {
    local label=${1-} start=$SECONDS kind=${OG_LIVE_KIND:-}
    (( ${OG_TICKER_ON:-0} )) || return 1
    [[ ${OG_QUIET:-0} -eq 1 ]] && return 1
    # 透明模式不画心跳：真实输出本身就是进度，二者混在一起只会互相覆盖
    (( ${OG_TRACE:-0} == 1 )) && return 1
    # 已经在跑：先停掉旧的，避免两个心跳叠加（start 幂等）
    [[ -n ${OG_TICKER_PID:-} ]] && _ws_ticker_stop
    (
        # stderr 已被关闭：直接退出，后续任何 printf 都只会制造 EBADF 噪音
        _ws_fd2_open || exit 0
        local prev_bytes=0 prev_t=$start cur now spd dur
        while :; do
            sleep 1
            _ws_fd2_open || exit 0
            now=$SECONDS
            dur=$(( now - start ))
            spd=0
            if [[ $kind == file ]]; then
                cur=0
                [[ -n ${OG_LIVE_FILE:-} && -f ${OG_LIVE_FILE:-} ]] && \
                    cur=$(wc -c < "$OG_LIVE_FILE" 2>/dev/null || printf 0)
                [[ ${cur:-} =~ ^[0-9]+$ ]] || cur=0
                (( now > prev_t )) && spd=$(( (cur - prev_bytes) / (now - prev_t) ))
                (( spd < 0 )) && spd=0
                prev_bytes=$cur
                prev_t=$now
            fi
            # 渲染失败（stderr 刚被关掉、管道已断等）立即退出，绝不刷屏
            _ws_live_render "$dur" "$spd" "$label" || exit 0
        done
    ) &
    OG_TICKER_PID=$!
    OG_TICK_SHOWN=1
    return 0
}

# 幂等：没有心跳在跑时也是成功的 no-op；重复调用不会重复清行。
_ws_ticker_stop() {
    local pid=${OG_TICKER_PID:-}
    OG_TICKER_PID=''
    if [[ -n $pid ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    if (( ${OG_TICK_SHOWN:-0} )); then
        OG_TICK_SHOWN=0
        if _ws_live_mode; then
            if _ws_ansi_allowed; then
                printf '\r\033[K' >&2
            else
                printf '\r%*s\r' "${_WS_LAST_LINE_W:-0}" '' >&2
            fi
        fi
        _WS_LAST_LINE_W=0
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 命令捕获：完整输出仍写日志，失败时把末尾若干行回显到终端
# ---------------------------------------------------------------------------
# 只写日志不显示的话，用户只能看到「命令失败（退出码 1）」——既不知道是包名
# 不存在、仓库不可达，还是 GPG/网络问题。这类不可诊断的失败是最难自助排查的。
# 调用方可设 OG_CMD_LABEL 给心跳一个短标签（默认拼接完整命令）；
# OG_LIVE_* 则决定心跳里显示哪种真实进度（下载字节 / 已装包数 / 日志末行）。
# OG_TRACE=1 时走透明模式：不挂心跳，命令输出实时镜像到 stderr 并完整写日志。
_ws_run_capture() {
    local tmp rc label
    OG_CMD_TAIL=''
    if (( ${OG_TRACE:-0} == 1 )); then
        _ws_run_capture_trace "$@"
        return $?
    fi
    tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-cmd.XXXXXX" 2>/dev/null) || tmp=''
    if [[ -z $tmp ]]; then          # 连临时文件都建不了：退化为只写日志
        "$@" >>"$OG_LOG" 2>&1
        local rc0=$?
        _ws_live_reset
        return $rc0
    fi
    # 命令始终在前台跑（stdin、信号、Ctrl-C 行为与之前一致），
    # 只是旁边挂一个只负责刷心跳的子 shell，避免长时间静默让用户以为卡死。
    label=${OG_CMD_LABEL:-$*}
    # 调用方用 `OG_CMD_LABEL=… _ws_run_capture` 传入，函数返回后该变量仍会留在当前 shell；
    # 不清掉的话，后面没带标签的命令会顶着上一条命令的名字刷心跳。
    OG_CMD_LABEL=''
    # 命令输出落到临时文件：tail 直接显示末行，pkgs 靠 Get: 行数算下载进度，
    # make 靠末行看正在编译哪个文件——都指向同一份捕获结果。
    OG_LIVE_TAIL_FILE=$tmp
    _ws_ticker_start "$label" || true
    "$@" >"$tmp" 2>&1
    rc=$?
    _ws_ticker_stop
    _ws_live_reset
    [[ -n ${OG_LOG:-} ]] && cat "$tmp" >>"$OG_LOG" 2>/dev/null
    if (( rc != 0 )); then
        OG_CMD_TAIL=$(tail -n "${OG_CMD_TAIL_LINES:-12}" -- "$tmp" 2>/dev/null || printf '')
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    return $rc
}

# 透明模式：stdout+stderr 合并后既实时镜像到 stderr，又完整落日志。
# 走管道拿不到原进程树，但 rc 用 PIPESTATUS 原样返回；失败时仍填 OG_CMD_TAIL。
_ws_run_capture_trace() {
    local tmp rc lines
    OG_CMD_TAIL=''
    OG_CMD_LABEL=''
    tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-trace.XXXXXX" 2>/dev/null) || tmp=''
    if [[ -z $tmp ]]; then
        # 建不了临时文件：仍然实时镜像 + 直接追加日志，只是没有失败 tail
        "$@" 2>&1 | tee -a "${OG_LOG:-/dev/null}" >&2
        rc=${PIPESTATUS[0]}
        _ws_live_reset
        return $rc
    fi
    "$@" 2>&1 | tee -- "$tmp" >&2
    rc=${PIPESTATUS[0]}
    [[ -n ${OG_LOG:-} ]] && cat "$tmp" >>"$OG_LOG" 2>/dev/null
    if (( rc != 0 )); then
        lines=${OG_CMD_TAIL_LINES:-12}
        OG_CMD_TAIL=$(tail -n "$lines" -- "$tmp" 2>/dev/null || printf '')
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    _ws_live_reset
    return $rc
}
