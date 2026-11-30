#!/usr/bin/env bash
# 离线回归：进度引擎（lib/progress.sh）
# ---------------------------------------------------------------------------
# 覆盖：
#   1) 既有输出契约（与 test-db-unit-offline.sh / test-https-fail-offline.sh 对齐）；
#   2) 终端宽度自适应（COLUMNS / OG_PROGRESS_WIDTH）与不折行；
#   3) CJK 显示宽度（中文 2 列）与 _ws_fit 按字符边界截断；
#   4) NO_COLOR / TERM=dumb / OG_ASCII_BAR / 显式非 UTF-8 locale 降级；
#   5) OG_TRACE=1 透明模式：实时镜像 + 完整落日志 + PIPESTATUS rc + 失败 tail；
#   6) 心跳 ticker 幂等、stderr 已关闭不产生 EBADF 噪音；
#   7) 重复 source 不重置状态（OG_PROGRESS_SH_LOADED 守卫）。
#
# 只依赖 bash + coreutils；不联网、不需要 root、不读真实终端。
# 用法：bash tests/test-progress-offline.sh
#
# 说明：本测试先 source lib/common.sh 再 source lib/progress.sh —— 后者覆盖
# 同名函数。这样在 Lead 把 progress.sh 接进 common.sh 之前 / 之后都能跑。

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/progress.sh"

# 显式 locale 的降级用例在各自 subshell 里设置，这里先恢复成「未显式指定」，
# 保证默认字形（█ ░ …）相关断言稳定。
unset LANG LC_ALL LC_CTYPE 2>/dev/null || true
# 下面会临时用桩替换这几个函数；留一份真实定义，用完必须还原
REAL_LOG_STEP_DEF=$(declare -f log_step)
REAL_PROGRESS_SUPPORTED_DEF=$(declare -f progress_supported)
REAL_PKG_QUIET_DEF=$(declare -f _ws_pkg_installed_quiet)

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${2-} == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }
has()  { case ${1-} in *"$2"*) ok "${3:-$1}" ;; *) bad "${3:-$1}（缺少：$2）" ;; esac; }
hasnt() { case ${1-} in *"$2"*) bad "${3:-$1}（不该出现：$2）" ;; *) ok "${3:-$1}" ;; esac; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-progress.XXXXXX")
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# 让默认状态可预期：测试自身的环境不要受调用者 shell 影响。
unset COLUMNS OG_PROGRESS_WIDTH OG_ASCII_BAR OG_TRACE OG_FORCE_ANSI NO_COLOR OG_NO_PROGRESS 2>/dev/null || true
OG_QUIET=0
OG_LOG=/dev/null
DRY_RUN=0
PKG_MGR=dnf
SECONDS=0

# ---------------------------------------------------------------------------
# 测试侧参考实现：显示宽度（不复用被测函数，避免自证）
# ---------------------------------------------------------------------------
# 先剥 ANSI，再把固定占 1 列的符号折成 ASCII；之后按 UTF-8 字节分类：
# ASCII 1、2 字节字符 1、3/4 字节字符 2、续字节 0。
disp_w() {
    local s=${1-} i n v w=0
    s=$(printf '%s' "$s" | sed $'s/\033\\[[0-9;]*[A-Za-z]//g')
    s=${s//█/B}
    s=${s//░/S}
    s=${s//…/.}
    s=${s//⋯/.}
    s=${s//·/.}
    s=${s//│/|}
    local LC_ALL=C
    n=${#s}
    for (( i = 0; i < n; i++ )); do
        v=$(printf '%d' "'${s:i:1}" 2>/dev/null || printf 0)
        if   (( v < 128 )); then w=$(( w + 1 ))
        elif (( v < 192 )); then :
        elif (( v < 224 )); then w=$(( w + 1 ))
        else w=$(( w + 2 ))
        fi
    done
    printf '%s' "$w"
}

has_ansi() { case ${1-} in *$'\033['*) return 0 ;; *) return 1 ;; esac; }

# 逐行检查显示宽度不超过 max
check_width() {   # $1=断言名 $2=文本 $3=最大宽度
    local desc=$1 text=$2 max=$3 line w n=0 over=0
    while IFS= read -r line; do
        line=${line%$'\r'}
        [[ -n $line ]] || continue
        n=$(( n + 1 ))
        w=$(disp_w "$line")
        if (( w > max )); then
            over=1
            printf '        超宽行（%s > %s 列）：%s\n' "$w" "$max" "$line"
        fi
    done <<< "$text"
    if (( n == 0 )); then
        bad "$desc（没有任何输出行）"
    elif (( over )); then
        bad "$desc（存在超宽行）"
    else
        ok "$desc"
    fi
}

echo '== 1) 基础格式化与进度条字形 =='
eq '进度条一半' "$( ( unset LC_ALL LC_CTYPE; _ws_bar 3 6 6 ) )" '███░░░'
eq '进度条空'   "$( ( unset LC_ALL LC_CTYPE; _ws_bar 0 6 6 ) )" '░░░░░░'
eq '进度条满'   "$( ( unset LC_ALL LC_CTYPE; _ws_bar 6 6 4 ) )" '████'
eq '进度条宽度为 0 时不输出' "$( _ws_bar 3 6 0 )" ''
eq '进度条总量为 0 时不输出' "$( _ws_bar 3 0 6 )" ''
eq '时长格式化：秒'   "$(ws_human_time 45)"   '45s'
eq '时长格式化：分秒' "$(ws_human_time 95)"   '1m35s'
eq '时长格式化：时分' "$(ws_human_time 3725)" '1h02m05s'
eq '字节格式化：B'    "$(ws_human_bytes 512)"        '512B'
eq '字节格式化：KB'   "$(ws_human_bytes 1536)"       '1KB'
eq '字节格式化：MB'   "$(ws_human_bytes 1048576)"    '1.0MB'
eq '字节格式化：GB'   "$(ws_human_bytes 1610612736)" '1.5GB'

echo '== 2) 既有阶段进度契约（宽度未知，保持旧输出语义） =='
out=$( { progress_init 4; progress_step '阶段一'; progress_step '阶段二'; } 2>&1 )
has "$out" '[2/4' '[2/4 在第 2 步出现]'
has "$out" '25%'  '百分比只算已完成的阶段'
has "$out" '阶段二' '标签原样输出'
out=$( { progress_init 4; progress_step a; progress_step b; progress_step c; progress_step 'MariaDB'; } 2>&1 )
has "$out"  '[4/4'     '最后一个阶段序号正确'
has "$out"  '75%'      '最后一个阶段开始时不提前显示 100%'
hasnt "$out" '100%'    '阶段未完成不出现 100%'

out=$( { progress_init 2; progress_step a; progress_step b; progress_finish; } 2>&1 )
has "$out" '100%'                '收尾行包含 100%'
has "$out" '2 个阶段全部完成'    '收尾行报告阶段数'
has "$out" '总用时'              '收尾行包含总用时'

# 每步附带上一步耗时（旧测试同款：直接用 SECONDS 推进）
out=$( { SECONDS=1000; progress_init 3
         SECONDS=1007; progress_step '下载 Nginx'
         SECONDS=1067; progress_step '编译 Nginx'; } 2>&1 )
has "$out" '上一步 7s'    '第一步附带上一步耗时（7s）'
has "$out" '上一步 1m00s' '第二步附带上一步耗时（1m00s）'

# 总用时格式
out=$( { SECONDS=1000; progress_init 2; SECONDS=1065; progress_finish; } 2>&1 )
has "$out" '总用时 1m05s' 'progress_finish 的总用时按人读格式输出'
SECONDS=0

# OG_TASK_TOTAL=0 时退化成 log_step 风格的普通步骤行
STEPLOG=$TMP/steplog
: >"$STEPLOG"
log_step() { printf 'step:%s\n' "$*" >>"$STEPLOG"; }
{ OG_TASK_TOTAL=0; progress_step '组件：Nginx'; } >/dev/null 2>&1
if grep -qF 'step:组件：Nginx' "$STEPLOG"; then
    ok '没有总格数时退化为普通步骤行'
else
    bad "退化为普通步骤行失败（实际：$(tr '\n' ' ' <"$STEPLOG")）"
fi
unset -f log_step
eval "$REAL_LOG_STEP_DEF"

# 超预算：钉死总数 + 日志留痕
OG_LOG=$TMP/over.log
: >"$OG_LOG"
out=$( { progress_init 2; progress_step A; progress_step B; progress_step C; } 2>&1 )
has "$out" '[2/2' '第三格仍显示 [2/2]'
hasnt "$out" '[3/3' '没有出现超预算的格数'
if grep -qF '步骤数超出预估总数' "$OG_LOG"; then
    ok '日志里留下超预算痕迹'
else
    bad "日志应记录超预算（实际：$(tr '\n' ' ' <"$OG_LOG")）"
fi
OG_LOG=/dev/null

echo '== 3) CJK 显示宽度与按字符边界截断 =='
eq '纯 ASCII 宽度' "$(_ws_display_width 'abc')" '3'
eq '中文按 2 列'   "$(_ws_display_width '中文')" '4'
eq '中英混排'      "$(_ws_display_width 'a中b')" '4'
eq '进度条字形按 1 列' "$( ( unset LC_ALL LC_CTYPE; _ws_display_width '█░…' ) )" '3'
eq '跳过 ANSI 转义' "$(_ws_display_width $'\033[36m中文\033[0m')" '4'
eq '空串宽度为 0'  "$(_ws_display_width '')" '0'
eq '全角标点按 2 列' "$(_ws_display_width '（上一步）')" '10'

eq '未超宽原样返回' "$( ( unset LC_ALL LC_CTYPE; _ws_fit 'abcdef' 10 ) )" 'abcdef'
eq 'ASCII 截断补 …' "$( ( unset LC_ALL LC_CTYPE; _ws_fit 'abcdef' 4 ) )" 'abc…'
eq '中文按显示宽度截断' "$( ( unset LC_ALL LC_CTYPE; _ws_fit '中文中文' 5 ) )" '中文…'
eq '窄到只放得下截断符' "$( ( unset LC_ALL LC_CTYPE; _ws_fit '中文' 1 ) )" '…'
eq '宽度 0 时返回空' "$( ( unset LC_ALL LC_CTYPE; _ws_fit 'abc' 0 ) )" ''
eq '显式 ASCII 截断符' "$( _ws_fit 'abcdef' 4 '...' )" 'a...'
# 截断不得切断 UTF-8 多字节字符：结果里每个字符都是完整序列
r=$( ( unset LC_ALL LC_CTYPE; _ws_fit '中文中文中' 4 ) )
if [[ $r == '中…' ]]; then ok '不切断中文字符（中…）'; else bad "中文截断结果不符：$r"; fi
# 带 ANSI 的字符串截断后仍应闭合颜色（不能把 \033[0m 所在尾部切掉）
r=$(_ws_fit $'\033[31mabcdefghij\033[0m' 5)
if (( $(disp_w "$r") <= 5 )) && [[ $r == *$'\033[0m'* ]]; then
    ok '带 ANSI 的截断不超宽且颜色闭合'
else
    bad "ANSI 截断异常：$r"
fi

echo '== 4) 宽度自适应：阶段行 / 心跳行 / ticker 行都不折行 =='
long_label='非常长的阶段名称用于验证宽度截断不会导致终端换行'
out=$( ( COLUMNS=60; progress_init 4; OG_PROGRESS_BAR=1
         progress_step '阶段一'; progress_step "$long_label" ) 2>&1 )
check_width 'COLUMNS=60 时带条阶段行不超宽' "$out" 60
has "$out" '[2/4' '截断后仍保留序号'
has "$out" '25%'  '截断后仍保留百分比'
has "$out" '…'    '截断标签用 … 结尾'

out=$( ( COLUMNS=60; progress_init 4
         progress_step '阶段一'; progress_step "$long_label" ) 2>&1 )
check_width 'COLUMNS=60 时无条阶段行不超宽' "$out" 60

part=$TMP/nginx.tar.gz.part
printf '%0100d' 0 >"$part"
out=$( ( COLUMNS=60; OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200
         OG_LIVE_LABEL='下载一个名字非常长的 Nginx 源码压缩包'
         _ws_live_render 5 50 ) 2>&1 )
check_width 'COLUMNS=60 时心跳行不超宽' "$out" 60
has "$out" '87%' '心跳行仍保留整体百分比'

out=$( ( COLUMNS=12; OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200
         OG_LIVE_LABEL='下载 Nginx' _ws_live_render 5 50 ) 2>&1 )
check_width '极窄终端（12 列）心跳行不超宽' "$out" 12

out=$( ( COLUMNS=20; progress_init 4; OG_PROGRESS_BAR=1
         progress_step '阶段一'; progress_step "$long_label" ) 2>&1 )
check_width '极窄终端（20 列）阶段行不超宽' "$out" 20
has "$out" '[2/4' '极窄终端仍保留阶段序号'

# 外层进度条：阶段 4/4 从 75% 起步，按下载字节推进（100/200 → 87%）
out=$( ( COLUMNS=40; SECONDS=0; progress_init 2; OG_PROGRESS_BAR=1; progress_finish ) 2>&1 )
check_width 'COLUMNS=40 时收尾行不超宽' "$out" 40
has "$out" '100%' '窄终端收尾行仍包含 100%'

# 预计剩余时间：已完成 >=2 步且后面还有步骤、宽度足够时才显示
out=$( ( COLUMNS=80; SECONDS=1000; progress_init 5; OG_PROGRESS_BAR=1
         SECONDS=1010; progress_step '甲'
         SECONDS=1020; progress_step '乙'
         SECONDS=1030; progress_step '丙' ) 2>&1 )
has "$out" '预计剩余' '宽度足够时附带预计剩余时间'
has "$out" '45s'      '预计剩余时间按已用平均耗时估算'
check_width '带预计剩余时间的阶段行不超宽' "$out" 80
# 最后一步不再显示「预计剩余」（没有后续步骤了）
out=$( ( COLUMNS=80; SECONDS=1000; progress_init 3; OG_PROGRESS_BAR=1
         SECONDS=1010; progress_step '甲'
         SECONDS=1020; progress_step '乙'
         SECONDS=1030; progress_step '丙' ) 2>&1 )
hasnt "$out" '预计剩余' '最后一步不显示预计剩余时间'
# 宽度未知时保持旧输出：不追加预计剩余，避免破坏既有模式匹配
out=$( { SECONDS=1000; progress_init 4
         SECONDS=1010; progress_step '甲'
         SECONDS=1020; progress_step '乙'
         SECONDS=1030; progress_step '丙'; } 2>&1 )
hasnt "$out" '预计剩余' '宽度未知时不追加预计剩余时间'

# OG_PROGRESS_WIDTH 优先级高于 COLUMNS；0 = 未知/不限制
eq 'OG_PROGRESS_WIDTH 优先于 COLUMNS' \
   "$( ( OG_PROGRESS_WIDTH=30; COLUMNS=60; _ws_term_width ) )" '30'
eq '没有 OG_PROGRESS_WIDTH 时用 COLUMNS' \
   "$( ( unset OG_PROGRESS_WIDTH; COLUMNS=60; _ws_term_width ) )" '60'
eq '显式 0 表示宽度未知/不限制' \
   "$( ( OG_PROGRESS_WIDTH=0; COLUMNS=60; _ws_term_width ) )" '0'
eq '非 tty 且无 COLUMNS 时宽度未知' \
   "$( ( unset COLUMNS OG_PROGRESS_WIDTH; _ws_term_width ) )" '0'

# 心跳行专用宽度：拿不到列宽时按 80 列兜底并预留最后一列，绝不折行
eq '心跳列宽：列宽未知时按 79 列兜底' \
   "$( ( unset COLUMNS OG_PROGRESS_WIDTH; _ws_live_width ) )" '79'
eq '心跳列宽：COLUMNS 预留最后一列' \
   "$( ( COLUMNS=60; _ws_live_width ) )" '59'
eq '心跳列宽：超宽终端上限 99' \
   "$( ( COLUMNS=240; _ws_live_width ) )" '99'
eq '心跳列宽：OG_PROGRESS_WIDTH 优先' \
   "$( ( OG_PROGRESS_WIDTH=30; COLUMNS=60; _ws_live_width ) )" '29'

# 列宽完全未知时，长标签也必须落在 80 列内（否则 \r\033[K 清不掉折行残留）
out=$( ( OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200
         OG_LIVE_LABEL='下载一个名字非常长用于验证默认兜底宽度的 Nginx 源码压缩包'
         _ws_live_render 5 50 ) 2>&1 )
check_width '列宽未知时心跳行按 80 列兜底不折行' "$out" 79

# ticker 行：用 OG_FORCE_ANSI=1 在无 tty 环境验证「先清整行再写」与不超宽
printf 'checking a very long line from make log that must be truncated safely\n' >"$TMP/make.log"
raw=$( ( OG_FORCE_ANSI=1 TERM=xterm COLUMNS=60 OG_TICKER_ON=1
        OG_LIVE_KIND=tail OG_LIVE_TAIL_FILE=$TMP/make.log
        OG_LIVE_LABEL='编译一个名字非常长的 Nginx'
        _ws_ticker_start 'Nginx make'; sleep 1.4; _ws_ticker_stop ) 2>&1 )
case $raw in
    $'\r\033[K'*) ok 'ticker 先清整行（\r\033[K）再写内容' ;;
    *) bad "ticker 未先清整行：$(printf '%s' "$raw" | head -c 60 | cat -v)" ;;
esac
ticker_lines=$(printf '%s' "$raw" | tr '\r' '\n')
check_width 'ticker 行按 COLUMNS=60 截断' "$ticker_lines" 60

# 日志末行：dnf 用 \r 原地刷新，make 用 Tab 对齐 —— 都要先清洗再显示
printf 'first\n(1/7): a\r(2/7): b\rCC\tsrc/x.c\n' >"$TMP/cr.log"
eq '末行先按 \\r 拆行' "$( _ws_tail_last_line "$TMP/cr.log" 60 )" 'CC src/x.c'
printf '(1/7): a\r(7/7): b' >"$TMP/cr2.log"
eq '只有 \\r 刷新时取最后一段' "$( _ws_tail_last_line "$TMP/cr2.log" 60 )" '(7/7): b'
eq '末行按显示宽度截断' "$( _ws_tail_last_line "$TMP/cr.log" 6 )" 'CC sr…'
eq '空文件不输出' "$( _ws_tail_last_line "$TMP/nonexistent.log" 60 )" ''

# 心跳占行时写日志：先清行，日志不能粘在心跳行尾
out=$( ( OG_FORCE_ANSI=1 TERM=xterm OG_TICK_SHOWN=1 OG_TICKER_PID=$$ COLUMNS=60
         log_info '一条日志' ) 2>&1 )
case $out in
    $'\r\033[K'*) ok '写日志前先清掉心跳行' ;;
    *) bad "写日志前未清心跳行：$(printf '%s' "$out" | cat -v)" ;;
esac
has "$out" '一条日志' '清行后日志内容完整'

echo '== 5) 颜色与字形降级 =='
eq 'OG_ASCII_BAR=1 时条用 #/-' "$( ( OG_ASCII_BAR=1; _ws_bar 3 6 6 ) )" '###---'
eq 'LC_ALL=C 时条用 #/-'       "$( ( LC_ALL=C; _ws_bar 3 6 6 ) )" '###---'
eq 'LC_CTYPE=C 时条用 #/-'     "$( ( LC_CTYPE=C; _ws_bar 3 6 6 ) )" '###---'
eq 'LC_ALL=C.UTF-8 不降级'     "$( ( LC_ALL=C.UTF-8; _ws_bar 3 6 6 ) )" '███░░░'
eq 'OG_ASCII_BAR=1 时截断符降级为 ...' "$( ( OG_ASCII_BAR=1; _ws_fit 'abcdef' 4 ) )" 'a...'
eq 'LANG 非 UTF-8 不触发降级（只看 LC_ALL/LC_CTYPE）' \
   "$( ( unset LC_ALL LC_CTYPE; LANG=C; _ws_bar 3 6 6 ) )" '███░░░'

# 默认（无 NO_COLOR / TERM=dumb / 非 tty）不输出 ANSI
out=$( ( OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200
         OG_LIVE_LABEL='下载 Nginx' _ws_live_render 5 50 ) 2>&1 )
if has_ansi "$out"; then bad '非 tty 下不应输出 ANSI 转义'; else ok '非 tty 下不输出 ANSI 转义'; fi

# OG_FORCE_ANSI=1 模拟 tty：应当有颜色（证明降级判断不是「永远关」）
out=$( ( OG_FORCE_ANSI=1 TERM=xterm; OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200
         OG_LIVE_LABEL='下载 Nginx' _ws_live_render 5 50 ) 2>&1 )
if has_ansi "$out"; then ok '强制 tty 路径会输出 ANSI 颜色'; else bad '强制 tty 路径丢了颜色'; fi

# NO_COLOR / TERM=dumb 即使在 tty 路径下也不输出 ANSI
out=$( ( OG_FORCE_ANSI=1 TERM=xterm NO_COLOR=1 OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200
         OG_LIVE_LABEL='下载 Nginx' _ws_live_render 5 50 ) 2>&1 )
if has_ansi "$out"; then bad 'NO_COLOR 下不应输出 ANSI 转义'; else ok 'NO_COLOR 下不输出 ANSI 转义'; fi
out=$( ( OG_FORCE_ANSI=1 TERM=dumb OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200
         OG_LIVE_LABEL='下载 Nginx' _ws_live_render 5 50 ) 2>&1 )
if has_ansi "$out"; then bad 'TERM=dumb 下不应输出 ANSI 转义'; else ok 'TERM=dumb 下不输出 ANSI 转义'; fi
out=$( ( OG_FORCE_ANSI=1 TERM=xterm NO_COLOR=1; progress_init 2; OG_PROGRESS_BAR=1
         progress_step '阶段一' ) 2>&1 )
if has_ansi "$out"; then bad 'NO_COLOR 下阶段行不应输出 ANSI 转义'; else ok 'NO_COLOR 下阶段行不输出 ANSI 转义'; fi
out=$( ( OG_ASCII_BAR=1; progress_init 2; OG_PROGRESS_BAR=1
         progress_step '阶段一'; progress_step '阶段二' ) 2>&1 )
has "$out" '###' '阶段行进度条跟随 OG_ASCII_BAR 降级'
hasnt "$out" '█' '阶段行不再出现 Unicode 条块'

echo '== 6) 心跳正文契约（file / pkgs / make / tail / 外层百分比） =='
out=$( OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200 \
       OG_LIVE_LABEL='下载 Nginx' _ws_live_render 5 50 2>&1 )
has "$out" '下载 Nginx'  'file：标签'
has "$out" '50%'         'file：阶段内百分比'
has "$out" '100B/200B'   'file：已下载/总量'
has "$out" '50B/s'       'file：速度'
has "$out" '5s'          'file：耗时'
out=$( OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=0 \
       OG_LIVE_LABEL='下载 Nginx' _ws_live_render 5 0 2>&1 )
has "$out" '已下载 100B' 'file：拿不到总大小时只报已下载字节'
hasnt "$out" '%'         'file：没有总大小时不出现百分比'

# pkgs：按「已装包数」推进（探测函数用桩替换，离线可跑）
_ws_pkg_installed_quiet() { [[ $1 == nginx ]]; }
PKG_MGR=dnf
_ws_live_pkgs nginx php
if [[ ${#OG_LIVE_PKGS[@]} -eq 1 && ${OG_LIVE_PKGS[0]} == php && $OG_LIVE_TOTAL -eq 1 ]]; then
    ok '待装清单剔除已装包'
else
    bad "待装清单未剔除已装包：total=$OG_LIVE_TOTAL pkgs=${OG_LIVE_PKGS[*]-}"
fi
OG_LIVE_KIND=pkgs
OG_LIVE_TOTAL=2
OG_LIVE_PKGS=(nginx php)
out=$(_ws_live_render 12 0 2>&1)
has "$out" '1/2 个包' 'pkgs：按已装数量推进'
has "$out" '12s'      'pkgs：耗时'
OG_LIVE_TOTAL=0
OG_LIVE_PKGS=()
out=$(_ws_live_render 3 0 2>&1)
has "$out" '无需新装（已是最新）' 'pkgs：全部已装不显示 0/0'
PKG_MGR=dnf

# 外层进度条：阶段 4/4 从 75% 起步，按下载字节推进（100/200 → 87%）
out=$( { OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200 OG_LIVE_LABEL='下载 Nginx'
         _ws_live_render 5 50; } 2>&1 )
has "$out" '[4/4'      '外层：阶段序号'
has "$out" '87%'       '外层：按下载字节推进到 87%'
has "$out" '100B/200B' '外层：保留内层进度'
out=$( { OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=101 OG_LIVE_LABEL='下载 Nginx'
         _ws_live_render 5 0; } 2>&1 )
has "$out" '99%'    '外层：阶段结束前封顶 99%'
hasnt "$out" '100%' '外层：阶段未结束不出现 100%'

# apt 下载进度：Get: 行数 / 待下包数（下载阶段按下载计数推进，不再停在「已装 0/N」）
printf 'Get:1 http://m/a.deb nginx 1 MB\nGet:2 http://m/b.deb php 1 MB\n' >"$TMP/apt.log"
out=$( { PKG_MGR=apt
         OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=pkgs OG_LIVE_TOTAL=2 OG_LIVE_PKGS=(nginx php) OG_LIVE_DL_TOTAL=4
         OG_LIVE_TAIL_FILE=$TMP/apt.log OG_LIVE_LABEL='安装 2 个包'
         _ws_live_render 12 0; } 2>&1 )
has "$out" '[4/4'          'pkgs 外层：阶段序号'
has "$out" '82%'           'pkgs 外层：下载 2/4 折算为 82%'
has "$out" '正在下载 2/4'  'pkgs 外层：明确说明正在下载'
has "$out" '12s'           'pkgs 外层：耗时'

# dnf 下载计数：(3/7): pkg 是真实下载进度，必须在心跳里说明「正在下载」
printf 'Downloading Packages:\n(2/7): mysql-community-server-8.4.13 aarch64 120 MB\n' >"$TMP/dnf.log"
out=$( { OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=pkgs OG_LIVE_TOTAL=2 OG_LIVE_PKGS=(mysql-community-server)
         OG_LIVE_DL_TOTAL=0 OG_LIVE_TAIL_FILE=$TMP/dnf.log OG_LIVE_LABEL='安装 2 个包'
         _ws_live_render 20 0; } 2>&1 )
has "$out" '正在下载 2/7'           'pkgs(dnf)：用 (n/m) 显示真实下载进度'
has "$out" 'mysql-community-server' 'pkgs(dnf)：指出当前包名'
hasnt "$out" '最后输出：'           'pkgs(dnf)：识别出阶段后不再贴原始末行'

# dnf 事务阶段：Installing 行数 / 事务总数
printf 'Running transaction\n  Installing : mysql-community-server-8.4.13  3/7\n  Installing : php-fpm-8.4.1  4/7\n' >"$TMP/dnf-tx.log"
out=$( { OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=pkgs OG_LIVE_TOTAL=7 OG_LIVE_PKGS=(mysql-community-server)
         OG_LIVE_DL_TOTAL=7 OG_LIVE_TAIL_FILE=$TMP/dnf-tx.log OG_LIVE_LABEL='安装 7 个包'
         _ws_live_render 30 0; } 2>&1 )
has "$out" '正在安装 2/7' 'pkgs(dnf)：事务阶段说明正在安装'
has "$out" 'php-fpm'      'pkgs(dnf)：安装阶段指出当前包名'

# dnf 清理阶段也要说清楚
printf 'Running transaction\n  Cleanup    : old-pkg-1.0  1/3\n' >"$TMP/dnf-clean.log"
out=$( { OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=pkgs OG_LIVE_TOTAL=3 OG_LIVE_PKGS=(nginx) OG_LIVE_DL_TOTAL=3
         OG_LIVE_TAIL_FILE=$TMP/dnf-clean.log OG_LIVE_LABEL='安装 3 个包'
         _ws_live_render 40 0; } 2>&1 )
has "$out" '正在清理' 'pkgs(dnf)：清理阶段说明正在清理'

# apt 解包/配置阶段：Unpacking / Setting up
printf 'Get:1 http://m/a.deb nginx 1 MB\nUnpacking nginx (1.24)\nSetting up nginx (1.24)\n' >"$TMP/apt-inst.log"
out=$( { PKG_MGR=apt
         OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=pkgs OG_LIVE_TOTAL=2 OG_LIVE_PKGS=(nginx php) OG_LIVE_DL_TOTAL=0
         OG_LIVE_TAIL_FILE=$TMP/apt-inst.log OG_LIVE_LABEL='安装 2 个包'
         _ws_live_render 15 0; } 2>&1 )
has "$out" '正在配置' 'pkgs(apt)：Setting up 阶段说明正在配置'

# 完全无法识别时保留「最后输出」，至少能看出命令在动
printf 'some opaque output line\n' >"$TMP/opaque.log"
out=$( { OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=pkgs OG_LIVE_TOTAL=2 OG_LIVE_PKGS=(nginx php)
         OG_LIVE_TAIL_FILE=$TMP/opaque.log OG_LIVE_LABEL='安装 2 个包'
         _ws_live_render 5 0; } 2>&1 )
has "$out" '最后输出：some opaque output line' 'pkgs：无阶段信息时退回日志末行'


# 编译进度：src 下 4 个 .c，objs 下 2 个 .o → 67%，外层 91%
mkdir -p "$TMP/build/src" "$TMP/build/objs"
: >"$TMP/build/src/a.c"; : >"$TMP/build/src/b.c"
: >"$TMP/build/src/c.c"; : >"$TMP/build/src/d.c"
: >"$TMP/build/objs/a.o"; : >"$TMP/build/objs/b.o"
printf 'CC src/a.c\n' >"$TMP/build/make.log"
out=$( { COLUMNS=100; OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=make OG_LIVE_MAKE_SRC=$TMP/build/src OG_LIVE_MAKE_OBJ=$TMP/build/objs
         OG_LIVE_TAIL_FILE=$TMP/build/make.log OG_LIVE_LABEL='Nginx'
         _ws_live_render 60 0; } 2>&1 )
has "$out" '91%'                    'make 外层：按 .o/.c 比例推进到 91%'
has "$out" '正在编译 Nginx'         'make：说明正在编译'
has "$out" '2/4 个目标'             'make：编译目标进度'
has "$out" '最后输出：CC src/a.c'   'make：显示最后一行编译输出'

# tail：编译类长命令显示日志末行，能看出卡在 configure 还是 make
printf 'checking for C compiler...\nobjs/ngx_modules.o\n' >"$TMP/tail.log"
out=$( OG_LIVE_KIND=tail OG_LIVE_TAIL_FILE=$TMP/tail.log OG_LIVE_LABEL='Nginx make' \
       _ws_live_render 90 0 2>&1 )
has "$out" 'Nginx make'                    'tail：标签'
has "$out" '1m30s'                         'tail：耗时'
has "$out" '最后输出：objs/ngx_modules.o'  'tail：日志末行'

# tail：阶段内完成度直接用 OG_LIVE_SUB 折算进外层百分比（75 + 25*50% = 87%）
out=$( { OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=tail OG_LIVE_SUB=50 OG_LIVE_TAIL_FILE=$TMP/tail.log
         OG_LIVE_LABEL='Nginx make'; _ws_live_render 90 0; } 2>&1 )
has "$out" '[4/4' 'tail 外层：阶段序号'
has "$out" '87%'  'tail 外层：按 OG_LIVE_SUB 折算'
has "$out" '1m30s' 'tail 外层：耗时'

# 远端大小取重定向后的最终响应；没有 Content-Length（chunked）时不瞎猜
curl() { printf 'HTTP/1.1 302 Found\r\nContent-Length: 10\r\nLocation: /b\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2048\r\n\r\n'; }
eq '远端大小取重定向后的最终响应' "$(_ws_http_size 'http://example.com/a')" '2048'
curl() { printf 'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n'; }
eq '无 Content-Length 时返回 0' "$(_ws_http_size 'http://example.com/a')" '0'
unset -f curl

# apt 逐包准备：Inst 清单（含依赖、去架构后缀）+ 待下载包数
apt-get() {
    case " $* " in
        *' -s '*) printf 'Inst nginx:arm64 (1.24 repo [arm64])\nInst php [8.4] (repo [arm64])\nRemv gone [1.0]\n' ;;
        *' --print-uris '*) printf "'http://m/a.deb' a.deb 100 SHA256:aa\n'http://m/b.deb' b.deb 200 SHA256:bb\n" ;;
        *) return 0 ;;
    esac
}
progress_supported() { return 0; }
PKG_MGR=apt
_ws_apt_prepare nginx
if [[ $OG_LIVE_TOTAL -eq 2 && ${OG_LIVE_PKGS[0]} == nginx && ${OG_LIVE_PKGS[1]} == php \
      && $OG_LIVE_DL_TOTAL -eq 2 ]]; then
    ok 'apt 模拟得到真实待装清单与待下包数'
else
    bad "apt 计划不符：total=$OG_LIVE_TOTAL dl=$OG_LIVE_DL_TOTAL pkgs=${OG_LIVE_PKGS[*]-}"
fi
apt-get() { return 1; }
_ws_apt_prepare nginx php
if [[ $OG_LIVE_TOTAL -eq 1 && ${OG_LIVE_PKGS[0]} == php && $OG_LIVE_DL_TOTAL -eq 0 ]]; then
    ok 'apt 模拟失败时退回逐包探测'
else
    bad "apt 回退不符：total=$OG_LIVE_TOTAL dl=$OG_LIVE_DL_TOTAL"
fi
unset -f apt-get
eval "$REAL_PROGRESS_SUPPORTED_DEF"
eval "$REAL_PKG_QUIET_DEF"
PKG_MGR=dnf

# _ws_live_reset 清空全部实时来源
OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200
OG_LIVE_PKGS=(nginx) OG_LIVE_TAIL_FILE=$TMP/tail.log OG_LIVE_LABEL=demo
OG_LIVE_DL_TOTAL=3 OG_LIVE_SUB=42 OG_LIVE_MAKE_SRC=$TMP/build/src OG_LIVE_MAKE_OBJ=$TMP/build/objs
_ws_live_reset
if [[ -z $OG_LIVE_KIND && -z $OG_LIVE_FILE && $OG_LIVE_TOTAL -eq 0 \
      && ${#OG_LIVE_PKGS[@]} -eq 0 && -z $OG_LIVE_TAIL_FILE && -z $OG_LIVE_LABEL \
      && $OG_LIVE_DL_TOTAL -eq 0 && $OG_LIVE_SUB -eq 0 \
      && -z $OG_LIVE_MAKE_SRC && -z $OG_LIVE_MAKE_OBJ ]]; then
    ok '命令结束后清空实时进度来源'
else
    bad '实时进度来源未清空，下一条命令会显示上一条的数据'
fi

echo '== 7) OG_NO_PROGRESS =='
( OG_NO_PROGRESS=1; progress_supported ) && bad 'OG_NO_PROGRESS=1 时 progress_supported 应为假' \
    || ok 'OG_NO_PROGRESS=1 时 progress_supported 为假'
( OG_NO_PROGRESS=1; progress_init 2; [[ $OG_PROGRESS_BAR -eq 0 && $OG_TICKER_ON -eq 0 ]] ) \
    && ok 'OG_NO_PROGRESS=1 时不开进度条/心跳' || bad 'OG_NO_PROGRESS=1 时仍开了进度条/心跳'
STEPLOG=$TMP/steplog2
: >"$STEPLOG"
log_step() { printf 'step:%s\n' "$*" >>"$STEPLOG"; }
out=$( ( OG_NO_PROGRESS=1; progress_init 2; progress_step '阶段一' ) 2>&1 )
case $out in
    *'[1/2'*) ok 'OG_NO_PROGRESS=1 时仍打印普通阶段行' ;;
    *) bad "OG_NO_PROGRESS=1 阶段行缺失：$out" ;;
esac
[[ -s $STEPLOG ]] && bad 'OG_NO_PROGRESS=1 时不该退化为 log_step' || ok 'OG_NO_PROGRESS=1 时不走 log_step'
unset -f log_step
eval "$REAL_LOG_STEP_DEF"

echo '== 8) OG_TRACE=1 透明模式 =='
TRACE_OUT=$TMP/trace.out
: >"$TMP/trace.log"
OG_TRACE=1
OG_LOG=$TMP/trace.log
_ws_run_capture bash -c 'echo 实时输出A; echo 错误行B >&2; exit 3' 2>"$TRACE_OUT"
rc=$?
OG_TRACE=0
out=$(cat "$TRACE_OUT")
eq 'rc 用 PIPESTATUS 原样返回' "$rc" '3'
has "$out" '实时输出A' 'stdout 实时镜像到 stderr'
has "$out" '错误行B' 'stderr 实时镜像到 stderr'
if [[ $out == *$'\r'* ]]; then bad '透明模式不应输出 \r 覆盖行'; else ok '透明模式不输出 \r'; fi
if grep -qF '实时输出A' "$TMP/trace.log" && grep -qF '错误行B' "$TMP/trace.log"; then
    ok '透明模式完整写入 OG_LOG'
else
    bad "透明模式日志不完整：$(tr '\n' ' ' <"$TMP/trace.log")"
fi
has "$OG_CMD_TAIL" '错误行B' '透明模式失败时填充 OG_CMD_TAIL'

# OG_CMD_TAIL_LINES 生效（只留末尾 N 行）
: >"$TMP/trace.log"
OG_TRACE=1
OG_LOG=$TMP/trace.log
OG_CMD_TAIL_LINES=2
_ws_run_capture bash -c 'for i in 1 2 3 4 5; do echo "L$i" >&2; done; exit 5' 2>"$TRACE_OUT"
rc=$?
OG_TRACE=0
OG_CMD_TAIL_LINES=12
out=$(cat "$TRACE_OUT")
eq '透明模式失败 rc 原样返回' "$rc" '5'
has   "$OG_CMD_TAIL" 'L5' '透明模式 tail 含末尾行 L5'
has   "$OG_CMD_TAIL" 'L4' '透明模式 tail 含末尾行 L4'
hasnt "$OG_CMD_TAIL" 'L3' '透明模式 tail 只保留 OG_CMD_TAIL_LINES 行'
has "$out" 'L1' '透明模式不丢行（首行也在终端）'

# 成功时 rc=0、tail 为空、不启动 ticker
: >"$TMP/trace.log"
OG_TICKER_PID=
OG_TRACE=1
OG_TICKER_ON=1
OG_LOG=$TMP/trace.log
_ws_run_capture true 2>"$TRACE_OUT"
rc=$?
OG_TRACE=0
eq '成功时 rc=0' "$rc" '0'
eq '成功时 OG_CMD_TAIL 为空' "$OG_CMD_TAIL" ''
eq '透明模式不启动 ticker' "${OG_TICKER_PID:-}" ''
# 透明模式也会清掉一次性标签
OG_CMD_LABEL='上一条命令'
OG_TRACE=1
OG_LOG=$TMP/trace.log
_ws_run_capture true >/dev/null 2>&1
OG_TRACE=0
eq '透明模式结束后清掉一次性标签' "${OG_CMD_LABEL:-}" ''

echo '== 9) _ws_run_capture 正常模式 =='
: >"$TMP/cap.log"
OG_LOG=$TMP/cap.log
OG_CMD_TAIL=''
_ws_run_capture bash -c 'echo 正常行; echo 失败详情 >&2; exit 7' >/dev/null 2>&1
rc=$?
eq '失败时 rc 原样返回' "$rc" '7'
has "$OG_CMD_TAIL" '失败详情' '失败时填充 OG_CMD_TAIL'
if grep -qF '正常行' "$TMP/cap.log" && grep -qF '失败详情' "$TMP/cap.log"; then
    ok '正常模式完整写入 OG_LOG'
else
    bad "正常模式日志不完整：$(tr '\n' ' ' <"$TMP/cap.log")"
fi
_ws_run_capture true >/dev/null 2>&1
rc=$?
eq '成功时 rc=0' "$rc" '0'
eq '成功时 OG_CMD_TAIL 为空' "$OG_CMD_TAIL" ''
OG_CMD_LABEL='上一条命令'
_ws_run_capture true >/dev/null 2>&1
eq '命令结束后清掉一次性标签' "${OG_CMD_LABEL:-}" ''
OG_LOG=/dev/null

echo '== 10) ticker 幂等与健壮性 =='
_ws_ticker_stop && _ws_ticker_stop && ok '没有心跳时 stop 是幂等 no-op' || bad 'stop 幂等失败'
( OG_TICKER_ON=1; _ws_ticker_start 'demo' >/dev/null 2>&1; rc=0
  [[ -n $OG_TICKER_PID && $OG_TICK_SHOWN -eq 1 ]] || rc=1
  _ws_ticker_stop >/dev/null 2>&1; exit "$rc" ) \
    && ok 'start 后记录 ticker PID 与显示状态' || bad 'start 未记录 ticker 状态'
( OG_TICKER_ON=1; _ws_ticker_start 'demo' >/dev/null 2>&1; _ws_ticker_stop; _ws_ticker_stop
  [[ -z $OG_TICKER_PID && $OG_TICK_SHOWN -eq 0 ]] ) \
    && ok 'stop 清空 PID，重复调用仍成功' || bad 'stop 不幂等'
# 已在跑时再次 start 不应叠加两个心跳（start 幂等）
( OG_TICKER_ON=1; _ws_ticker_start 'demo1' >/dev/null 2>&1; first=$OG_TICKER_PID
  _ws_ticker_start 'demo2' >/dev/null 2>&1; second=$OG_TICKER_PID
  _ws_ticker_stop
  [[ -n $first && -n $second && $first != "$second" && -z $OG_TICKER_PID ]] ) \
    && ok '重复 start 不叠加心跳' || bad '重复 start 叠加了心跳'
# stderr 已被关闭：心跳应立即退出，不产生 EBADF 噪音、不挂住父进程
out=$( ( exec 2>&-; OG_TICKER_ON=1; _ws_ticker_start 'demo'; sleep 1.2; _ws_ticker_stop; printf 'ok\n' ) )
case $out in
    *ok*) ok 'stderr 关闭时 ticker 静默退出且 stop 正常' ;;
    *) bad "stderr 关闭时行为异常：$out" ;;
esac

echo '== 11) 重复 source 不重置状态 =='
OG_TASK_TOTAL=7
OG_TASK_IDX=3
# shellcheck disable=SC1091
. "$ROOT/lib/progress.sh"
eq '重复 source 保留进度总数' "$OG_TASK_TOTAL" '7'
eq '重复 source 保留当前步骤' "$OG_TASK_IDX" '3'
eq '重复 source 设置加载标记' "${OG_PROGRESS_SH_LOADED:-}" '1'
eq '重复 source 后 API 仍可用' "$( ( unset LC_ALL LC_CTYPE; _ws_bar 3 6 6 ) )" '███░░░'
OG_TASK_TOTAL=0

echo
printf ' 结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
