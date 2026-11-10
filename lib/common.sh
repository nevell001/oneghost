#!/usr/bin/env bash
# ===========================================================================
# webstack 公共库：系统检测 / 日志 / 依赖 / 备份 / 幂等写入 / 服务管理
# ---------------------------------------------------------------------------
# 设计要点：
#  1) 不使用 set -e。长流程里太多"预期返回非 0"的探测命令，set -e 会让脚本
#     在无关紧要的地方静默退出；改为显式检查，DEBUG 模式下额外挂 ERR trap。
#  2) 诊断信息一律写 stderr，stdout 只留给函数返回值，避免命令替换被日志污染。
#  3) 脚本生成的配置首行都含 MANAGED_MARKER；无该标记的文件一律视为用户资产，
#     绝不覆盖（除非 --force，且覆盖前仍备份）。
#  4) 每次配置写入都登记，nginx -t / php-fpm -t 失败时可按阶段回滚。
# ===========================================================================

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] webstack 公共库只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi

set -uo pipefail
shopt -s nullglob 2>/dev/null || true
WS_STARTED=0                     # 0=初始化阶段；1=已开始执行动作（die 据此分级提示）

WS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WS_LIB_DIR="$WS_ROOT/lib"
WS_TPL_DIR="$WS_ROOT/templates"
WS_CONFIG_DIR="$WS_ROOT/config"
WS_TOOLS_DIR="$WS_ROOT/tools"

MANAGED_MARKER="Managed by webstack.sh"
WS_TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
WS_LOG=""
WS_BACKUP_DIR=""
LOG_LEVEL="INFO"
WS_QUIET=0
FORCE=0
DRY_RUN=0
ASSUME_YES=0
WS_DEFER_DIRS=0              # 1=延迟创建日志/备份目录，直到用户确认安装清单之后
APT_UPDATED=0
# 空 = 尚未探测。惰性探测让不过 check_prerequisites 的动作（db-passwd / 卸载）
# 也能正确识别 systemd，而不是一律当成「非 systemd 环境」。
HAS_SYSTEMD=''

# 发行版 / 包管理器的探测结果。detect_os 负责填，未探测时保持空字符串 ——
# 不能留成「未定义」：本库是 set -u，任何 `case $PKG_MGR in` 都会当场崩掉。
# （卸载动作不走 check_prerequisites，就踩过 `PKG_MGR: unbound variable`）
OS_ID=""
OS_VERSION_ID=""
OS_CODENAME=""
OS_MAJOR=""
OS_LIKE=""
OS_FAMILY=""
PKG_MGR=""

WS_CHANGED_DST=()
WS_CHANGED_BAK=()

# ---------------------------------------------------------------------------
# 日志
# ---------------------------------------------------------------------------
log_raw() {
    local level=$1; shift
    local msg="$*" ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    # 向导阶段运行目录是延迟创建的：此时 WS_LOG 已有目标路径但文件还不存在。
    # 直接追加会让 bash 把 "No such file or directory" 打到终端（重定向错误
    # 不受命令自身 2>/dev/null 影响），用户会以为每一步都出错了。
    [[ -n $WS_LOG && -w $WS_LOG ]] && \
        printf '[%s] [%-5s] %s\n' "$ts" "$level" "$msg" >> "$WS_LOG" 2>/dev/null
    [[ ${WS_QUIET:-0} -eq 1 ]] && return 0
    local prefix color
    case $level in
        INFO)  prefix='[ OK ]'; color='\033[32m' ;;
        WARN)  prefix='[WARN]'; color='\033[33m' ;;
        ERROR) prefix='[FAIL]'; color='\033[31m' ;;
        DEBUG) prefix='[ DBG]'; color='\033[36m' ;;
        STEP)  prefix='[ >> ]'; color='\033[34m' ;;
        *)     prefix='[    ]'; color='\033[0m'  ;;
    esac
    if [[ -t 2 ]]; then
        printf "${color}%s\033[0m %s\n" "$prefix" "$msg" >&2
    else
        printf '%s %s\n' "$prefix" "$msg" >&2
    fi
}
log_info()  { log_raw INFO  "$@"; }
log_warn()  { log_raw WARN  "$@"; }
log_error() { log_raw ERROR "$@"; }
log_step()  { log_raw STEP  "$@"; }
log_debug() { [[ ${LOG_LEVEL:-INFO} == DEBUG ]] && log_raw DEBUG "$@"; return 0; }

die() {
    log_error "$*"
    die_finish
}

# die 的收尾段：单独拆出来，便于「先报原因、再附真实输出、最后统一收尾」
die_finish() {
    _ws_ticker_stop 2>/dev/null || true   # 先收掉心跳行，否则失败信息会被 \r 覆盖
    # 启动阶段（配置/模块加载、日志初始化）与执行阶段必须分开提示：
    # 前者没有日志可查、也没有"已完成的步骤"，混在一起会误导排查方向。
    if [[ -n ${WS_LOG:-} && ${WS_LOG:-} != /dev/null && -f ${WS_LOG:-} ]]; then
        log_error "操作已中止。排查日志：$WS_LOG"
    else
        log_error '操作已中止（日志尚未初始化，错误详情见上方输出）。'
    fi
    if (( ${WS_STARTED:-0} == 1 )); then
        log_error '修复后可重复执行同一命令；已完成的步骤会自动跳过，用户配置不会被覆盖。'
    else
        log_error '本次在启动阶段即失败，未对系统做任何变更；修正后重新运行即可。'
    fi
    exit 1
}

on_err() {
    local rc=$? lineno=${1:-?} cmd=${2:-?}
    [[ $rc -eq 0 ]] && return 0
    log_warn "DEBUG/未显式处理的失败（行 $lineno，退出码 $rc）：$cmd"
    return 0
}

# 统一的「取消」出口：任何阶段的 q / N / Ctrl-C 都走这里，保证话术一致、
# 退出码一致（130），并且绝不触发安装动作。trap 由主入口在任何交互之前挂上。
ws_cancel() {
    _ws_ticker_stop 2>/dev/null || true
    printf '\n[CANCEL] 操作已取消，脚本已退出（退出码 130）。\n' >&2
    if [[ ${WS_DEFER_DIRS:-0} -eq 1 ]]; then
        printf '[CANCEL] 未创建运行时目录、未安装任何组件、未修改任何系统配置，系统保持原样。\n' >&2
    else
        printf '[CANCEL] 未安装任何组件、未修改任何系统配置；最多只留下脚本自身的日志/备份空目录。\n' >&2
    fi
    printf '[CANCEL] 需要继续时重新运行同一命令即可，已确认过的选择不会被写入磁盘。\n' >&2
    # ask / menu_pick 常被 $(...) 调用：子 shell 里的 exit 只结束子 shell，
    # 父流程会拿着空结果继续往下走。$$ 在子 shell 中仍是顶层 shell 的 PID，
    # 因此用 USR1 通知顶层 shell 一起退出（顶层 trap 只做 exit，不重复打印）。
    if (( BASH_SUBSHELL > 0 )); then
        kill -USR1 "$$" 2>/dev/null || true
    fi
    exit 130
}
# 内部约定：USR1 只用于「子 shell 内取消 → 顶层同步退出」，不承载其它语义。
trap 'exit 130' USR1

# ---------------------------------------------------------------------------
# 文本匹配：等价于 `grep -q`，但没有 SIGPIPE 陷阱
# ---------------------------------------------------------------------------
# 不要写成 `printf '%s' "$t" | grep -q "$re"`：脚本开了 `set -o pipefail`，
# grep -q 一命中就退出，写端收到 SIGPIPE（141），管道整体被判为失败 ——
# 于是「明明匹配上了」却走 else 分支。线上实测就是它导致 db_detect_unit
# 永远返回硬编码的 mariadb，装 MySQL 却去 systemctl enable mariadb。
text_has() {
    local re=$1 text=${2-} line
    [[ -n $text ]] || return 1
    while IFS= read -r line; do
        [[ $line =~ $re ]] && return 0
    done <<< "$text"
    return 1
}

# 同上，忽略大小写（等价 grep -qi）
text_has_i() {
    local re=${1,,} text=${2-} line
    [[ -n $text ]] || return 1
    while IFS= read -r line; do
        [[ ${line,,} =~ $re ]] && return 0
    done <<< "$text"
    return 1
}

# ---------------------------------------------------------------------------
# 进度显示：阶段级进度条 + 长命令心跳
# ---------------------------------------------------------------------------
# 编译 Nginx、装 MySQL、签证书这些步骤动辄几分钟，中间一行输出都没有，用户会
# 以为脚本卡死。这里给两级反馈：
#   1) progress_step "标题" —— [3/7] ███████░░░░░ 43% 标题
#      百分比 = 已经真正完成的阶段，进入最后一步也不会先显示 100%。
#   2) 命令运行期间 —— 同一行原地刷新真实进度（下载字节 / 装包数量 / 编译目标），
#      进度条按阶段内实际完成度推进，而不是按阶段序号一格一格跳。
# 只在 stderr 是终端时显示进度条与心跳；重定向到文件时只写日志，不污染输出。
WS_TASK_TOTAL=0
WS_TASK_IDX=0
WS_TASK_START=0
WS_TASK_LAST=0
WS_PROGRESS_BAR=0
WS_TICKER_ON=0
WS_TICKER_PID=''
WS_TICK_SHOWN=0
# 当前阶段在整个进度条里的区间：进入时从 base 开始，真正做完才到 base+span
WS_STAGE_LABEL=''
WS_STAGE_BASE=0
WS_STAGE_SPAN=0
# 心跳里可以显示的真实进度来源（由调用方在命令前设置）：
#   file —— 正在写入的下载文件（配合 WS_LIVE_TOTAL 显示百分比 / 速度）
#   pkgs —— 正在安装的包清单（apt 另给出待下包数 WS_LIVE_DL_TOTAL）
#   make —— 编译产物 .o / 源文件 .c 的真实比例
#   tail —— 命令日志末尾一行（configure / 这类持续输出的命令）
#   ''   —— 只有「运行中 Xs」
WS_LIVE_KIND=''
WS_LIVE_FILE=''
WS_LIVE_TOTAL=0
WS_LIVE_PKGS=()
WS_LIVE_DL_TOTAL=0
WS_LIVE_TAIL_FILE=''
WS_LIVE_LABEL=''
# 无总量可算的阶段（configure / 编译安装）用显式阶段值推进，0-99
WS_LIVE_SUB=0
WS_LIVE_MAKE_SRC=''
WS_LIVE_MAKE_OBJ=''

progress_supported() {
    (( ${WS_NO_PROGRESS:-0} == 1 )) && return 1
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

_ws_bar() {
    local done=$1 total=$2 width=${3:-22} filled i
    (( total > 0 )) || return 0
    filled=$(( done * width / total ))
    (( filled > width )) && filled=$width
    for (( i = 0; i < filled; i++ )); do printf '█'; done
    for (( i = filled; i < width; i++ )); do printf '░'; done
}

# 安装/卸载开始前调用一次，告诉进度条一共几个阶段
progress_init() {
    WS_TASK_TOTAL=${1:-0}
    WS_TASK_IDX=0
    WS_TASK_START=$SECONDS
    WS_TASK_LAST=$SECONDS
    WS_STAGE_LABEL=''
    WS_STAGE_BASE=0
    WS_STAGE_SPAN=0
    WS_LIVE_SUB=0
    if progress_supported; then
        WS_PROGRESS_BAR=1; WS_TICKER_ON=1
    else
        WS_PROGRESS_BAR=0; WS_TICKER_ON=0
    fi
    return 0
}

progress_step() {
    local label=$1 pct now=$SECONDS prev=''
    (( WS_TASK_TOTAL > 0 )) || { log_step "$label"; return 0; }
    # 上一步用了多久：慢在下载还是慢在编译，用户一眼能看出来
    if (( WS_TASK_LAST > 0 && now - WS_TASK_LAST > 0 )); then
        prev="（上一步 $(ws_human_time $(( now - WS_TASK_LAST )))）"
    fi
    WS_TASK_LAST=$now
    # 进入这一步时，只有前面的阶段真正完成了；这里显示的是「已完成工作量」。
    # 曾经按 WS_TASK_IDX 算，进入第 4 个组件就直接 100%，组件还没装就宣告完成。
    WS_STAGE_BASE=$(( WS_TASK_IDX * 100 / WS_TASK_TOTAL ))
    WS_TASK_IDX=$(( WS_TASK_IDX + 1 ))
    # 步骤数超预算说明调用方算漏了（曾经把站点/证书各算两次，进度条一路 [7/7] [8/8] 往上爬）。
    # 这里钉死总数，只在日志里留痕，终端不给用户看这种内部错乱。
    if (( WS_TASK_IDX > WS_TASK_TOTAL )); then
        [[ -n ${WS_LOG:-} ]] && printf '[%s] [WARN ] 步骤数超出预估总数（%d > %d）：%s\n' \
            "$(date '+%Y-%m-%d %H:%M:%S')" "$WS_TASK_IDX" "$WS_TASK_TOTAL" "$label" >> "$WS_LOG" 2>/dev/null
        WS_TASK_IDX=$WS_TASK_TOTAL
    fi
    WS_STAGE_SPAN=$(( WS_TASK_IDX * 100 / WS_TASK_TOTAL - WS_STAGE_BASE ))
    (( WS_STAGE_SPAN < 0 )) && WS_STAGE_SPAN=0
    WS_STAGE_LABEL=$label
    WS_LIVE_SUB=0
    # 阶段没做完最多给到 99%，100% 只留给 progress_finish
    pct=$WS_STAGE_BASE
    (( pct > 99 )) && pct=99
    [[ -n ${WS_LOG:-} ]] && printf '[%s] [STEP ] (%d/%d %d%%) %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$WS_TASK_IDX" "$WS_TASK_TOTAL" "$pct" "$label" >> "$WS_LOG" 2>/dev/null
    [[ ${WS_QUIET:-0} -eq 1 ]] && return 0
    if (( WS_PROGRESS_BAR )); then
        printf '\033[34m[%d/%d]\033[0m %s \033[36m%3d%%\033[0m  %s\033[90m%s\033[0m\n' \
            "$WS_TASK_IDX" "$WS_TASK_TOTAL" "$(_ws_bar "$pct" 100)" \
            "$pct" "$label" "$prev" >&2
    else
        printf '[%d/%d %3d%%] %s%s\n' "$WS_TASK_IDX" "$WS_TASK_TOTAL" "$pct" "$label" "$prev" >&2
    fi
    return 0
}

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
    WS_LIVE_PKGS=()
    for p in "$@"; do
        _ws_pkg_installed_quiet "$p" || WS_LIVE_PKGS+=("$p")
    done
    WS_LIVE_TOTAL=${#WS_LIVE_PKGS[@]}
}

# apt 的真实工作量：解完依赖后到底要装哪些包、其中多少需要下载。
# 这两次模拟只读索引、不安装；且只在终端显示进度时跑，非终端保持原路径，
# 不给 CI / 脚本化调用增加额外耗时。
_ws_apt_prepare() {
    local out uris
    if [[ ${PKG_MGR:-} != apt ]] || ! progress_supported; then
        _ws_live_pkgs "$@"
        WS_LIVE_DL_TOTAL=0
        return 0
    fi
    out=$(apt-get -s -y --no-install-recommends install "$@" 2>/dev/null) || out=''
    WS_LIVE_PKGS=()
    while read -r tag name _; do
        [[ $tag == Inst && -n ${name:-} ]] || continue
        WS_LIVE_PKGS+=("${name%%:*}")
    done <<< "$out"
    if (( ${#WS_LIVE_PKGS[@]} == 0 )); then
        # 模拟失败（索引缺失等）时退回逐包探测，至少还能显示安装阶段
        _ws_live_pkgs "$@"
        WS_LIVE_DL_TOTAL=0
        return 0
    fi
    WS_LIVE_TOTAL=${#WS_LIVE_PKGS[@]}
    uris=$(apt-get --print-uris -y --no-install-recommends install "$@" 2>/dev/null) || uris=''
    WS_LIVE_DL_TOTAL=$(grep -c "^'" <<< "$uris" 2>/dev/null || true)
    [[ ${WS_LIVE_DL_TOTAL:-} =~ ^[0-9]+$ ]] || WS_LIVE_DL_TOTAL=0
    return 0
}

# 清掉本次命令的实时进度来源，避免下一次心跳显示上一次的旧数据
_ws_live_reset() {
    WS_LIVE_KIND=''
    WS_LIVE_FILE=''
    WS_LIVE_TOTAL=0
    WS_LIVE_PKGS=()
    WS_LIVE_DL_TOTAL=0
    WS_LIVE_TAIL_FILE=''
    WS_LIVE_LABEL=''
    WS_LIVE_SUB=0
    WS_LIVE_MAKE_SRC=''
    WS_LIVE_MAKE_OBJ=''
}

# 已装上的包数：apt 用一次 dpkg-query 批量问，避免几十个包每秒 fork 几十次
_ws_pkgs_done() {
    local n=0 p
    if [[ ${PKG_MGR:-} == apt && ${#WS_LIVE_PKGS[@]} -gt 0 ]]; then
        n=$(dpkg-query -W -f='${Status}\n' "${WS_LIVE_PKGS[@]}" 2>/dev/null \
            | grep -c 'install ok installed' || true)
        if [[ ${n:-} =~ ^[0-9]+$ ]]; then printf '%s' "$n"; return 0; fi
    fi
    for p in "${WS_LIVE_PKGS[@]-}"; do
        [[ -n $p ]] || continue
        _ws_pkg_installed_quiet "$p" && n=$(( n + 1 ))
    done
    printf '%s' "$n"
}

# 心跳正文：把「真实在做什么」画成一行，同时推进外层进度条。
# sub = 当前阶段内的真实完成度（0-99），由下载字节 / 包数 / 编译目标数换算。
_ws_live_render() {
    local dur=$1 spd=${2:-0} label=${3:-} body='' bytes=0 total=0 pct=0 done=0 last=''
    local sub=0 overall=0 dl=0 dlt=0 dlf=100 instf=0 srcs=0 objs=0
    case ${WS_LIVE_KIND:-} in
        file)
            if [[ -n ${WS_LIVE_FILE:-} && -f ${WS_LIVE_FILE:-} ]]; then
                bytes=$(wc -c < "$WS_LIVE_FILE" 2>/dev/null || printf 0)
            fi
            [[ ${bytes:-} =~ ^[0-9]+$ ]] || bytes=0
            total=${WS_LIVE_TOTAL:-0}
            [[ ${total:-} =~ ^[0-9]+$ ]] || total=0
            if (( total > 0 )); then
                pct=$(( bytes * 100 / total )); (( pct > 100 )) && pct=100
                sub=$pct; (( sub > 99 )) && sub=99
                body="$(_ws_bar "$bytes" "$total" 12)  ${pct}%  $(ws_human_bytes "$bytes")/$(ws_human_bytes "$total")"
            else
                body="已下载 $(ws_human_bytes "$bytes")"
            fi
            (( spd > 0 )) && body="$body  $(ws_human_bytes "$spd")/s"
            body="${WS_LIVE_LABEL:-下载 $label}  $body  · $(ws_human_time "$dur")"
            ;;
        pkgs)
            total=${WS_LIVE_TOTAL:-0}
            [[ ${total:-} =~ ^[0-9]+$ ]] || total=0
            done=$(_ws_pkgs_done)
            [[ ${done:-} =~ ^[0-9]+$ ]] || done=0
            dlt=${WS_LIVE_DL_TOTAL:-0}
            [[ ${dlt:-} =~ ^[0-9]+$ ]] || dlt=0
            # apt 每下完一个包会打印一行 Get:，行数就是真实下载进度
            if [[ $dlt -gt 0 && -s ${WS_LIVE_TAIL_FILE:-} ]]; then
                dl=$(grep -c '^Get:' "$WS_LIVE_TAIL_FILE" 2>/dev/null || true)
                [[ ${dl:-} =~ ^[0-9]+$ ]] || dl=0
            fi
            if (( total > 0 )); then
                instf=$(( done * 100 / total )); (( instf > 100 )) && instf=100
                if (( dlt > 0 )); then
                    dlf=$(( dl * 100 / dlt )); (( dlf > 100 )) && dlf=100
                fi
                # 下载占 60%、解包安装占 40%，两个比例都来自 apt 的真实状态
                sub=$(( (60 * dlf + 40 * instf) / 100 ))
                (( sub > 99 )) && sub=99
                body="$(_ws_bar "$done" "$total" 12)  ${done}/${total} 个包"
                (( dlt > 0 )) && body="$body · 下载 ${dl}/${dlt}"
            else
                sub=90
                body="无需新装（已是最新）"
            fi
            body="${WS_LIVE_LABEL:-安装软件包}  $body  · $(ws_human_time "$dur")"
            ;;
        make)
            # 编译进度用真实文件数：源文件 .c 是总量，已生成的 .o 是完成量
            if [[ -n ${WS_LIVE_MAKE_SRC:-} ]]; then
                srcs=$(find "$WS_LIVE_MAKE_SRC" -type f -name '*.c' 2>/dev/null | wc -l | tr -d ' ')
            fi
            if [[ -n ${WS_LIVE_MAKE_OBJ:-} ]]; then
                objs=$(find "$WS_LIVE_MAKE_OBJ" -type f -name '*.o' 2>/dev/null | wc -l | tr -d ' ')
            fi
            [[ ${srcs:-} =~ ^[0-9]+$ ]] || srcs=0
            [[ ${objs:-} =~ ^[0-9]+$ ]] || objs=0
            if (( srcs > 0 )); then
                sub=$(( 40 + objs * 55 / srcs )); (( sub > 95 )) && sub=95
                body="$(_ws_bar "$objs" "$srcs" 12)  ${objs}/${srcs} 个目标"
            else
                sub=40
                body='编译中'
            fi
            if [[ -s ${WS_LIVE_TAIL_FILE:-} ]]; then
                last=$(tail -n 1 "$WS_LIVE_TAIL_FILE" 2>/dev/null | tr -d '\r')
                last=${last:0:60}
                [[ -n $last ]] && body="$body  最后输出：$last"
            fi
            body="${WS_LIVE_LABEL:-$label}  $body  · $(ws_human_time "$dur")"
            ;;
        tail)
            sub=${WS_LIVE_SUB:-0}
            [[ ${sub:-} =~ ^[0-9]+$ ]] || sub=0
            (( sub > 99 )) && sub=99
            if [[ -n ${WS_LIVE_TAIL_FILE:-} && -s ${WS_LIVE_TAIL_FILE:-} ]]; then
                last=$(tail -n 1 "$WS_LIVE_TAIL_FILE" 2>/dev/null | tr -d '\r')
                last=${last:0:72}
            fi
            if [[ -n $last ]]; then
                body="${WS_LIVE_LABEL:-$label}  $(ws_human_time "$dur")  最后输出：$last"
            else
                body="${WS_LIVE_LABEL:-$label}  运行中 $(ws_human_time "$dur")"
            fi
            ;;
        *)
            body="运行中 $(ws_human_time "$dur")（${WS_LIVE_LABEL:-$label}）"
            ;;
    esac
    # 有总阶段数时，把阶段内真实完成度折算进外层进度条；否则保持单行心跳
    if (( WS_TASK_TOTAL > 0 && WS_STAGE_SPAN > 0 )); then
        overall=$(( WS_STAGE_BASE + WS_STAGE_SPAN * sub / 100 ))
        (( overall > 99 )) && overall=99
        printf '\r\033[K\033[36m[%d/%d]\033[0m %s \033[36m%3d%%\033[0m  %s' \
            "$WS_TASK_IDX" "$WS_TASK_TOTAL" "$(_ws_bar "$overall" 100 14)" "$overall" "$body" >&2
    else
        printf '\r\033[K  \033[36m⋯\033[0m %s' "$body" >&2
    fi
}

_ws_ticker_start() {
    local label=$1 start=$SECONDS kind=${WS_LIVE_KIND:-}
    (( WS_TICKER_ON )) || return 1
    [[ ${WS_QUIET:-0} -eq 1 ]] && return 1
    (
        local prev_bytes=0 prev_t=$start cur now spd dur
        while :; do
            sleep 1
            now=$SECONDS
            dur=$(( now - start ))
            spd=0
            if [[ $kind == file ]]; then
                cur=0
                [[ -n ${WS_LIVE_FILE:-} && -f ${WS_LIVE_FILE:-} ]] && \
                    cur=$(wc -c < "$WS_LIVE_FILE" 2>/dev/null || printf 0)
                [[ ${cur:-} =~ ^[0-9]+$ ]] || cur=0
                (( now > prev_t )) && spd=$(( (cur - prev_bytes) / (now - prev_t) ))
                (( spd < 0 )) && spd=0
                prev_bytes=$cur; prev_t=$now
            fi
            _ws_live_render "$dur" "$spd" "$label"
        done
    ) &
    WS_TICKER_PID=$!
    WS_TICK_SHOWN=1
    return 0
}

_ws_ticker_stop() {
    [[ -n ${WS_TICKER_PID:-} ]] || return 0
    kill "$WS_TICKER_PID" 2>/dev/null
    wait "$WS_TICKER_PID" 2>/dev/null
    WS_TICKER_PID=''
    if (( WS_TICK_SHOWN )); then
        WS_TICK_SHOWN=0
        printf '\r\033[K' >&2
    fi
    return 0
}

# 全部阶段结束：给一行收尾，明确「不是卡住，是自己跑完了」
progress_finish() {
    (( WS_TASK_TOTAL > 0 )) || return 0
    local spent=$(( SECONDS - WS_TASK_START ))
    [[ -n ${WS_LOG:-} ]] && printf '[%s] [STEP ] 完成 %d 个阶段，总用时 %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$WS_TASK_TOTAL" "$(ws_human_time "$spent")" >> "$WS_LOG" 2>/dev/null
    [[ ${WS_QUIET:-0} -eq 1 ]] && return 0
    if (( WS_PROGRESS_BAR )); then
        printf '\033[32m[done]\033[0m %s \033[32m100%%\033[0m  %d 个阶段全部完成，总用时 %s\n' \
            "$(_ws_bar 1 1)" "$WS_TASK_TOTAL" "$(ws_human_time "$spent")" >&2
    else
        printf '[done 100%%] %d 个阶段全部完成，总用时 %s\n' "$WS_TASK_TOTAL" "$(ws_human_time "$spent")" >&2
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 命令捕获：完整输出仍写日志，但失败时把末尾若干行回显到终端
# ---------------------------------------------------------------------------
# 只写日志不显示的话，用户只能看到「命令失败（退出码 1）」——既不知道是包名
# 不存在、仓库不可达，还是 GPG/网络问题。这类不可诊断的失败是最难自助排查的。
WS_CMD_TAIL=''
_ws_run_capture() {
    local tmp rc label
    WS_CMD_TAIL=''
    tmp=$(mktemp "${TMPDIR:-/tmp}/webstack-cmd.XXXXXX" 2>/dev/null) || tmp=''
    if [[ -z $tmp ]]; then          # 连临时文件都建不了：退化为只写日志
        "$@" >>"$WS_LOG" 2>&1
        local rc0=$?
        _ws_live_reset
        return $rc0
    fi
    # 命令始终在前台跑（stdin、信号、Ctrl-C 行为与之前一致），
    # 只是旁边挂一个只负责刷心跳的子 shell，避免长时间静默让用户以为卡死。
    # 调用方可设 WS_CMD_LABEL 给心跳一个短标签（默认拼接完整命令）；
    # WS_LIVE_* 则决定心跳里显示哪种真实进度（下载字节 / 已装包数 / 日志末行）。
    label=${WS_CMD_LABEL:-$*}
    # 调用方用 `WS_CMD_LABEL=… _ws_run_capture` 传入，函数返回后该变量仍会留在当前 shell；
    # 不清掉的话，后面没带标签的命令会顶着上一条命令的名字刷心跳。
    WS_CMD_LABEL=''
    # 命令输出落到临时文件：tail 直接显示末行，pkgs 靠 Get: 行数算下载进度，
    # make 靠末行看正在编译哪个文件——都指向同一份捕获结果。
    WS_LIVE_TAIL_FILE=$tmp
    _ws_ticker_start "$label" || true
    "$@" >"$tmp" 2>&1
    rc=$?
    _ws_ticker_stop
    _ws_live_reset
    [[ -n ${WS_LOG:-} ]] && cat "$tmp" >>"$WS_LOG" 2>/dev/null
    if (( rc != 0 )); then
        WS_CMD_TAIL=$(tail -n "${WS_CMD_TAIL_LINES:-12}" -- "$tmp" 2>/dev/null || printf '')
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    return $rc
}

# 把捕获到的失败输出打到 stderr（与 [FAIL] 前缀对齐，便于直接复制去搜）
# 用法：ws_show_cmd_tail [文本]；省略参数时用最近一次捕获的 WS_CMD_TAIL
ws_show_cmd_tail() {
    local text=${1:-${WS_CMD_TAIL:-}}
    [[ -n ${text:-} ]] || return 0
    local line n=0
    while IFS= read -r line; do n=$((n + 1)); done <<< "$text"
    printf '       真实输出（末尾 %d 行）：\n' "$n" >&2
    while IFS= read -r line; do printf '         %s\n' "$line" >&2; done <<< "$text"
    return 0
}

# 包装外部命令：完整输出写日志，失败即中止（并回显真实报错）
run() {
    log_info "执行: $*"
    if [[ $DRY_RUN -eq 1 ]]; then log_info "[dry-run] 跳过"; return 0; fi
    local rc=0
    _ws_run_capture "$@" || rc=$?
    (( rc == 0 )) && return 0
    log_error "命令失败（退出码 $rc）：$*"
    ws_show_cmd_tail
    die_finish
}

# 同上，但失败只返回非 0，用于探测类命令
run_nofail() {
    log_debug "探测: $*"
    [[ $DRY_RUN -eq 1 ]] && return 0
    "$@" >>"$WS_LOG" 2>&1
    return $?
}

# ---------------------------------------------------------------------------
# 系统检测
# ---------------------------------------------------------------------------
detect_os() {
    [[ -r /etc/os-release ]] || die "无法读取 /etc/os-release，仅支持主流 systemd 化 Linux 发行版"
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID=${ID:-unknown}
    OS_VERSION_ID=${VERSION_ID:-0}
    OS_CODENAME=${VERSION_CODENAME:-}
    OS_MAJOR=${OS_VERSION_ID%%.*}
    OS_LIKE=${ID_LIKE:-}

    case "$OS_ID $OS_LIKE" in
        *debian*|*ubuntu*)
            PKG_MGR=apt; OS_FAMILY=debian ;;
        *rhel*|*fedora*|*centos*|*rocky*|*almalinux*|*ol*)
            OS_FAMILY=rhel
            if command -v dnf >/dev/null 2>&1; then PKG_MGR=dnf; else PKG_MGR=yum; fi ;;
        *)
            die "暂不支持的发行版：$OS_ID（支持 Debian/Ubuntu 与 RHEL/CentOS/Rocky/Alma/Fedora 系）" ;;
    esac
    [[ -n $OS_CODENAME ]] || OS_CODENAME=$(lsb_release -cs 2>/dev/null || printf '')
    log_debug "系统识别：$OS_ID $OS_VERSION_ID (codename=$OS_CODENAME, pkg=${PKG_MGR:-})"
}

# 惰性探测：任何动作只要用到包管理器，就先补齐 PKG_MGR，不再依赖
# 「调用方记得先 detect_os」（安装流程会，卸载 / 状态 / 备份不会）。
# 只按命令探测、不 die：只读或混装动作不该因为发行版不认识就整体中止；
# 真正需要严格判定的安装流程仍旧显式调 detect_os。
ensure_os() {
    [[ -n ${PKG_MGR:-} ]] && return 0
    if   command -v apt-get >/dev/null 2>&1; then PKG_MGR=apt
    elif command -v dnf     >/dev/null 2>&1; then PKG_MGR=dnf
    elif command -v yum     >/dev/null 2>&1; then PKG_MGR=yum
    else PKG_MGR=''
    fi
    if [[ -z ${OS_FAMILY:-} ]]; then
        case ${PKG_MGR:-} in
            apt)      OS_FAMILY=debian ;;
            dnf|yum)  OS_FAMILY=rhel ;;
        esac
    fi
    log_debug "包管理器探测（惰性）：${PKG_MGR:-未识别}"
    return 0
}

has_systemd() {
    if [[ -z ${HAS_SYSTEMD:-} ]]; then
        if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
            HAS_SYSTEMD=1
        else
            HAS_SYSTEMD=0
        fi
    fi
    [[ $HAS_SYSTEMD -eq 1 ]] && command -v systemctl >/dev/null 2>&1
}

pkg_installed() {
    local p=$1
    ensure_os
    case ${PKG_MGR:-} in
        apt) text_has 'ok installed' "$(dpkg-query -W -f='${Status}' "$p" 2>/dev/null)" ;;
        # RHEL 系有大量「虚拟提供」包名：pkgconfig ← pkgconf-pkg-config，
        # mysql-server ← mysql-community-server。只查 rpm -q 会永远判定缺失，
        # 于是每次安装都在「安装一个其实已经装好的包」，还容易整批失败。
        dnf|yum) rpm -q --whatprovides "$p" >/dev/null 2>&1 || rpm -q "$p" >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

apt_update_once() {
    [[ ${PKG_MGR:-} == apt ]] || return 0
    [[ $APT_UPDATED -eq 1 ]] && return 0
    export DEBIAN_FRONTEND=noninteractive
    run apt-get update -qq
    APT_UPDATED=1
}

# 真正的安装动作（不做诊断、不 die）：供捕获式调用复用
pkg_install_raw() {
    ensure_os
    case ${PKG_MGR:-} in
        apt) env DEBIAN_FRONTEND=noninteractive \
                 apt-get install -y --no-install-recommends "$@" ;;
        dnf) dnf install -y "$@" ;;
        yum) yum install -y "$@" ;;
        *)   return 1 ;;
    esac
}

# 整批安装：调用方已自行决定这是「必须成功」的动作，失败即中止
pkg_install() {
    local pkgs=("$@")
    ensure_os
    ((${#pkgs[@]} == 0)) && return 0
    [[ $DRY_RUN -eq 1 ]] && { log_info "[dry-run] 将安装: ${pkgs[*]}"; return 0; }
    [[ ${PKG_MGR:-} == apt ]] && apt_update_once
    local rc=0 n
    WS_LIVE_KIND=pkgs
    _ws_apt_prepare "${pkgs[@]}"
    n=${WS_LIVE_TOTAL:-0}
    (( n > 0 )) || n=${#pkgs[@]}
    WS_LIVE_LABEL="安装 $n 个包"
    _ws_run_capture pkg_install_raw "${pkgs[@]}" || rc=$?
    (( rc == 0 )) && return 0
    log_error "软件包安装失败（退出码 $rc）：${pkgs[*]}"
    ws_show_cmd_tail
    die_finish
}

# 包是否可安装（不同发行版包名有差异，缺哪个跳哪个，不让整批失败）
pkg_available() {
    ensure_os
    case ${PKG_MGR:-} in
        apt) apt-cache show "$1" >/dev/null 2>&1 ;;
        # dnf/yum 在「无匹配」时的返回码各版本不一致（有的 0 有的 1），
        # 只认退出码会把「空仓库」误判成「有包」，或反过来误报没有包。
        # 因此以输出行为准：一行完整的 <name>.<arch> <version> <repo> 才算命中。
        dnf|yum)
            "${PKG_MGR:-}" -q list --available "$1" 2>/dev/null \
                | awk 'NF >= 3 && $1 ~ /\.(noarch|x86_64|aarch64|arm64|i686|i386)$/ { f=1 } END { exit !f }'
            ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# 逻辑依赖：把「用途」和「包名」解耦
# ---------------------------------------------------------------------------
# 同一用途在各发行版/各版本里包名并不一致（pkgconfig / pkgconf-pkg-config、
# pcre2-devel / pcre-devel、cronie / cron）。按逻辑名声明需求，再逐个候选尝试，
# 才能既不漏装，也不因为一个名字不适用就把整批安装拖死。
pkg_candidates() {
    local logical=$1
    ensure_os
    local IFS=$' \t\n'
    case ${PKG_MGR:-} in
        apt) case $logical in
                 pkgconfig)  printf 'pkg-config' ;;
                 pcre-devel) printf 'libpcre2-dev' ;;
                 zlib-devel) printf 'zlib1g-dev' ;;
                 ssl-devel)  printf 'libssl-dev' ;;
                 cron)       printf 'cron' ;;
                 *)          printf '%s' "$logical" ;;
             esac ;;
        *)   case $logical in
                 pkgconfig)  printf 'pkgconf-pkg-config pkgconf pkgconfig' ;;
                 pcre-devel) printf 'pcre2-devel pcre-devel' ;;
                 zlib-devel) printf 'zlib-devel' ;;
                 ssl-devel)  printf 'openssl-devel' ;;
                 cron)       printf 'cronie cron' ;;
                 *)          printf '%s' "$logical" ;;
             esac ;;
    esac
}

# 头文件在 ≠ 能编译链接：dpkg/rpm 说「已安装」、/usr/include 下也有头文件，
# 但 .so 缺失或装成了别的架构时，nginx ./configure 的探测程序照样失败，
# 报错还只有一句「the HTTP rewrite module requires the PCRE library」。
# 这里按 configure 的方式真编译链接一次，结论才和它一致。
# 返回：0=通过；1=失败（DEP_CC_PROBE_ERR 保留编译器输出）；2=没有可用的 C 编译器
DEP_CC_PROBE_ERR=''
dep_cc_probe() {
    local code=$1 libs=${2:-} cc=${CC:-} out
    # CC 可能被设成一个并不存在的名字：能用才用，否则回落到 cc/gcc
    if [[ -n $cc ]] && command -v "$cc" >/dev/null 2>&1; then
        :
    else
        cc=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null) || return 2
    fi
    out=$(printf '%s\n' "$code" | "$cc" -x c - -o /dev/null $libs 2>&1) || {
        DEP_CC_PROBE_ERR=$out
        return 1
    }
    DEP_CC_PROBE_ERR=''
    return 0
}

# 编译期库的判定：头文件 + 链接探测。没有编译器时退回只看头文件
# （gcc 属 req 依赖，稍后一定会装，届时 post-check 会再探测一次）。
dep_lib_ok() {
    local logical=$1 rc
    case $logical in
        pcre-devel)
            dep_cc_probe '#define PCRE2_CODE_UNIT_WIDTH 8
#include <pcre2.h>
int main(void){pcre2_code *re = pcre2_compile(0, 0, 0, 0, 0, 0); return re == 0;}' '-lpcre2-8'
            rc=$?
            (( rc == 0 )) && return 0
            (( rc == 2 )) && return 2
            # 老系统可能只有 PCRE1
            dep_cc_probe '#include <pcre.h>
int main(void){pcre *re = pcre_compile(0, 0, 0, 0, 0); return re == 0;}' '-lpcre'
            rc=$?
            (( rc == 0 )) && return 0
            (( rc == 2 )) && return 2
            return 1 ;;
        zlib-devel)
            dep_cc_probe '#include <zlib.h>
int main(void){return zlibVersion() == 0;}' '-lz'
            rc=$?
            (( rc == 0 )) && return 0
            (( rc == 2 )) && return 2
            return 1 ;;
        ssl-devel)
            dep_cc_probe '#include <openssl/ssl.h>
int main(void){SSL_library_init(); return 0;}' '-lssl -lcrypto'
            rc=$?
            (( rc == 0 )) && return 0
            (( rc == 2 )) && return 2
            return 1 ;;
        *) return 1 ;;
    esac
}

# 逻辑依赖是否已满足：先看包（含虚拟提供），再看可执行文件/头文件
dep_satisfied() {
    local logical=$1 cand
    local IFS=$' \t\n'
    # 编译期库不能只信包管理器状态（见 dep_lib_ok），否则会在 configure 才炸
    case $logical in
        pcre-devel|zlib-devel|ssl-devel) dep_lib_ok "$logical"; return $? ;;
    esac
    for cand in $(pkg_candidates "$logical"); do
        pkg_installed "$cand" && return 0
    done
    case $logical in
        curl|wget|tar|gzip|make|gcc|socat) command -v "$logical" >/dev/null 2>&1 ;;
        openssl)    command -v openssl >/dev/null 2>&1 || [[ -f /usr/include/openssl/ssl.h ]] ;;
        pkgconfig)  command -v pkg-config >/dev/null 2>&1 ;;
        cron)       command -v crond >/dev/null 2>&1 || command -v cron >/dev/null 2>&1 ;;
        gnupg|gnupg2) command -v gpg >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

# 装一个逻辑依赖：候选名逐个试，任一成功即算通过；失败不 die，交给调用方分级
pkg_install_one() {
    local logical=$1 cand rc
    ensure_os
    local IFS=$' \t\n'
    [[ $DRY_RUN -eq 1 ]] && { log_info "[dry-run] 将安装: $logical"; return 0; }
    [[ ${PKG_MGR:-} == apt ]] && apt_update_once
    for cand in $(pkg_candidates "$logical"); do
        rc=0
        WS_LIVE_KIND=pkgs
        _ws_apt_prepare "$cand"
        WS_LIVE_LABEL="安装 $cand"
        _ws_run_capture pkg_install_raw "$cand" || rc=$?
        if (( rc == 0 )); then
            log_info "依赖就绪：$logical（包 $cand）"
            return 0
        fi
        log_debug "$logical 的候选包 $cand 安装失败，尝试下一个候选"
    done
    log_debug "依赖 $logical 的所有候选包均安装失败"
    return 1
}

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "缺少必需命令：$1（请先安装或检查 PATH）"; }

# 依赖规格：<逻辑名> <等级>，等级 req=必需 / build=仅编译 Nginx 需要 / opt=可选
_ws_dep_spec() {
    ensure_os
    case ${PKG_MGR:-} in
        apt) printf '%s\n' \
            'curl req' 'ca-certificates req' 'tar req' 'gzip req' 'make req' 'gcc req' 'libc6-dev req' \
            'pcre-devel build' 'zlib-devel build' 'ssl-devel build' \
            'openssl opt' 'socat opt' 'cron opt' 'gnupg opt' 'wget opt' 'pkgconfig opt' ;;
        *)   printf '%s\n' \
            'curl req' 'ca-certificates req' 'tar req' 'gzip req' 'make req' 'gcc req' 'glibc-devel req' \
            'pcre-devel build' 'zlib-devel build' 'ssl-devel build' \
            'openssl opt' 'socat opt' 'cron opt' 'gnupg2 opt' 'wget opt' 'pkgconfig opt' ;;
    esac
}

# 必需依赖装不上：把真实报错、可能原因、下一步一次给全，别只丢一句「失败」
_deps_fail_exit() {
    local label=$1 tail=${2:-}
    ensure_os
    shift
    (( $# > 0 )) && shift
    log_error "必需依赖安装失败（$label）：$*"
    ws_show_cmd_tail "$tail"
    log_error '可能原因与处理：'
    case ${PKG_MGR:-} in
        dnf|yum)
            log_error '  1) 软件仓库未启用 / 不可达：sudo dnf repolist --all 查看；必要时 sudo dnf config-manager --set-enabled <repo>'
            log_error '  2) 包名不适用于当前系统版本：sudo dnf search <关键字> 确认真实包名后再装'
            log_error '  3) 订阅型 RHEL 未注册：sudo subscription-manager status；注册后 sudo dnf makecache' ;;
        apt)
            log_error '  1) 索引过期 / 仓库不可达：sudo apt-get update 后重试'
            log_error '  2) 包名不适用于当前系统版本：apt-cache search <关键字> 确认真实包名后再装' ;;
    esac
    if [[ ${MIRROR_PROFILE:-off} != off && ${MIRROR_OS_REPOS:-yes} == yes ]]; then
        log_error "  4) 本次启用了国内镜像（档位 ${MIRROR_PROFILE}）：可用 --no-mirror 重跑，排除改源导致的仓库不可达"
    fi
    # 按报错特征给定向提示，比通用清单有用得多
    if [[ -n $tail ]]; then
        local pkgmgr=${PKG_MGR:-dnf}
        if text_has_i 'conflict|transaction check|nothing provides' "$tail"; then
            log_error "  提示：输出里有依赖冲突 / 缺少提供者。可试 sudo $pkgmgr install -y --allowerasing <包>（会移除冲突包，执行前先确认没有关键业务依赖）"
        fi
        if text_has_i 'gpg|signature|nokey' "$tail"; then
            log_error '  提示：GPG 签名校验失败。检查仓库密钥（rpm --import / apt-key）与系统时间是否正确'
        fi
        if text_has_i 'could not resolve host|connection refused|timed out|failed to download|temporary failure' "$tail"; then
            log_error '  提示：网络不可达。检查 DNS / 出网策略与代理设置，或换镜像档位（--mirror cn / --no-mirror）后重试'
        fi
        if text_has_i 'no space left|磁盘空间' "$tail"; then
            log_error '  提示：磁盘空间不足。清理后重试，编译 Nginx + 数据库建议 ≥2GB 可用'
        fi
    fi
    log_error '手工装好上述包后重新运行同一命令即可，已完成的步骤会自动跳过。'
    log_error '未安装任何组件、未创建站点、未写入 Nginx / PHP / 数据库配置'
    die_finish
}

ensure_base_deps() {
    local comps=${1:-} need_build=0 name kind miss_line=''
    local miss_req=() miss_build=() miss_opt=() bad_req=() bad_build=() bad_opt=()
    local batch=() cand fail_tail='' batch_tail='' n=0

    if [[ -z $comps ]] && declare -F opt >/dev/null 2>&1; then comps=$(opt components); fi
    # 组件清单是多处来源：向导写逗号（nginx,php）、--with 可能写逗号、
    # 内部计划用空格。不归一化就会漏判 nginx，整档编译依赖被跳过。
    comps=${comps//,/ }
    case " $comps " in *' nginx '*) need_build=1 ;; esac
    # --all 时组件清单在计划阶段才展开，这里直接看开关，避免漏装编译依赖
    if declare -F flag >/dev/null 2>&1 && flag all; then need_build=1; fi
    if [[ -z $comps && -n ${DEFAULT_COMPONENTS:-} ]]; then
        case " ${DEFAULT_COMPONENTS//,/ } " in *' nginx '*) need_build=1 ;; esac
    fi

    while read -r name kind; do
        [[ -n ${name:-} ]] || continue
        if [[ $kind == build ]] && (( need_build == 0 )); then continue; fi
        dep_satisfied "$name" && continue
        case $kind in
            req)   miss_req+=("$name") ;;
            build) miss_build+=("$name") ;;
            *)     miss_opt+=("$name") ;;
        esac
    done < <(_ws_dep_spec)

    if (( ${#miss_req[@]} + ${#miss_build[@]} + ${#miss_opt[@]} == 0 )); then
        log_info '基础依赖已齐备，跳过安装'
    else
        miss_line="${miss_req[*]-} ${miss_build[*]-} ${miss_opt[*]-}"
        miss_line=$(printf '%s' "$miss_line" | tr -s ' ' | sed -e 's/^ //' -e 's/ $//')
        log_step "补齐依赖（必需 ${#miss_req[@]} / 编译 ${#miss_build[@]} / 可选 ${#miss_opt[@]}）：$miss_line"
        if [[ $DRY_RUN -eq 1 ]]; then
            log_info "[dry-run] 跳过依赖安装"
        else
            # 先整批一次事务装（最快，也让包管理器自己解依赖）；失败再逐个降级，
            # 避免「一个包名不适用」把整批 17 个包全部拖下水。
            for name in "${miss_req[@]-}" "${miss_build[@]-}" "${miss_opt[@]-}"; do
                [[ -n $name ]] || continue
                cand=$(pkg_candidates "$name" | awk '{print $1}')
                [[ -n $cand ]] && batch+=("$cand")
            done
            if ((${#batch[@]})); then
                [[ ${PKG_MGR:-} == apt ]] && apt_update_once
                log_info "整批尝试（一次事务）：${batch[*]}"
                WS_LIVE_KIND=pkgs
                _ws_apt_prepare "${batch[@]}"
                n=${WS_LIVE_TOTAL:-0}
                (( n > 0 )) || n=${#batch[@]}
                WS_LIVE_LABEL="安装 $n 个依赖包"
                if ! _ws_run_capture pkg_install_raw "${batch[@]}"; then
                    batch_tail=${WS_CMD_TAIL:-}
                    log_warn '整批安装未成功，改为逐个安装并按等级判定'
                fi
            fi
            # 逐个兜底：已装上的会直接跳过，只重试真正没装上的。
            # 失败瞬间就把报错存住 —— 后续成功的安装会把 WS_CMD_TAIL 清空。
            for name in "${miss_req[@]-}"; do
                [[ -n $name ]] || continue
                dep_satisfied "$name" && continue
                if ! pkg_install_one "$name"; then
                    bad_req+=("$name"); [[ -z $fail_tail && -n ${WS_CMD_TAIL:-} ]] && fail_tail=$WS_CMD_TAIL
                fi
            done
            for name in "${miss_build[@]-}"; do
                [[ -n $name ]] || continue
                dep_satisfied "$name" && continue
                if ! pkg_install_one "$name"; then
                    bad_build+=("$name"); [[ -z $fail_tail && -n ${WS_CMD_TAIL:-} ]] && fail_tail=$WS_CMD_TAIL
                fi
            done
            for name in "${miss_opt[@]-}"; do
                [[ -n $name ]] || continue
                dep_satisfied "$name" && continue
                if ! pkg_install_one "$name"; then
                    bad_opt+=("$name"); [[ -z $fail_tail && -n ${WS_CMD_TAIL:-} ]] && fail_tail=$WS_CMD_TAIL
                fi
            done
        fi
    fi

    if (( ${#bad_opt[@]} > 0 )); then
        log_warn "可选依赖未装上（不影响主流程，相关功能降级）：${bad_opt[*]}"
        ws_show_cmd_tail "${fail_tail:-$batch_tail}"
    fi
    if (( ${#bad_build[@]} > 0 )); then
        _deps_fail_exit '编译 Nginx 所需的开发库缺失' "${fail_tail:-$batch_tail}" "${bad_build[@]}"
    fi
    if (( ${#bad_req[@]} > 0 )); then
        _deps_fail_exit '基础依赖缺失' "${fail_tail:-$batch_tail}" "${bad_req[@]}"
    fi

    # 最后用「命令是否存在」复核一遍：包装上了但二进制没落到 PATH 的情况也拦一下
    local c
    for c in curl tar make gcc; do need_cmd "$c"; done
    # 编译 Nginx 需要「头文件 + 可链接的库」。只查头文件会漏掉 dev 包不完整 /
    # 装错架构的情况，最后在 ./configure 里以「requires the PCRE library」收场。
    if (( need_build == 1 )) && [[ $DRY_RUN -eq 0 ]]; then
        local lib_bad='' line cc_err=''
        dep_satisfied pcre-devel || lib_bad="$lib_bad pcre2"
        dep_satisfied zlib-devel || lib_bad="$lib_bad zlib"
        dep_satisfied ssl-devel  || lib_bad="$lib_bad openssl"
        if [[ -n $lib_bad ]]; then
            log_error "Nginx 编译依赖不可用（${lib_bad# }）：依赖包可能已装，但编译链接测试没通过"
            cc_err=${DEP_CC_PROBE_ERR:-}
            if [[ -n $cc_err ]]; then
                while IFS= read -r line; do
                    [[ -n $line ]] && log_error "  编译器输出：$line"
                done < <(printf '%s\n' "$cc_err" | tail -n 5)
            fi
            case ${PKG_MGR:-} in
                apt) log_error '  处理：sudo apt-get install --reinstall -y libpcre2-dev zlib1g-dev libssl-dev' ;;
                *)   log_error "  处理：sudo ${PKG_MGR:-dnf} reinstall -y pcre2-devel zlib-devel openssl-devel" ;;
            esac
            die "缺少 Nginx 编译依赖（${lib_bad# }），已在 ./configure 之前中止；按上面提示修复后重跑"
        fi
    fi
}

check_disk_space() {
    local avail
    avail=$(df -Pm /usr/local 2>/dev/null | awk 'NR==2{print $4}')
    [[ ${avail:-0} =~ ^[0-9]+$ ]] || return 0
    (( avail < 2048 )) && log_warn "/usr/local 可用空间仅 ${avail}MB，编译 Nginx + 安装数据库建议 >= 2GB"
}

check_port_conflict() {
    local p owner pid comm
    for p in 80 443; do
        [[ -n $p ]] || continue
        owner=$(ws_port_owner "$p" 2>/dev/null) || continue
        pid=${owner%%|*}; comm=${owner#*|}; comm=${comm#*|}
        log_warn "端口 $p 已被占用（${comm:-未知进程} pid=$pid）；若不是本脚本管理的 Nginx，请先处理冲突（HTTP-01 需要 80 端口）"
    done
    return 0
}

check_existing_stack() {
    # 发行版包安装的 nginx 会与源码版争抢 /etc/nginx 与 80 端口，必须显式拦截
    if pkg_installed nginx && [[ ! -x ${NGINX_PREFIX:-/usr/local/nginx}/sbin/nginx ]]; then
        die "检测到发行版仓库安装的 nginx 包。请先卸载，或仅执行 install --with php,mariadb；脚本不会自动删除已有软件。"
    fi
    if pkg_installed apache2 || pkg_installed httpd; then
        log_warn "检测到 Apache/httpd，可能占用 80 端口，请自行确认"
    fi
    if pkg_installed mariadb-server || pkg_installed mysql-server || pkg_installed mysql-community-server; then
        log_warn "检测到已安装的数据库服务：本次将跳过安装，绝不重置 root 密码或改写已有 my.cnf"
    fi
    if [[ -d /www/server/panel || -d /usr/local/btsoft ]]; then
        log_warn "检测到其他面板目录，配置路径可能冲突，建议仅在干净机器上使用"
    fi
}

check_prerequisites() {
    # 阶段 0（只读体检）已在启动阶段完成；这里只做「确认清单之后」才允许的动作：
    # 解析镜像档位、按需改写系统源、安装编译依赖。发行版/架构/权限/端口/已有软件
    # 等判定不再重复一遍，避免用户在两个不同环节看到同样的告警。
    log_step "清单已确认：准备依赖（阶段 0 的只读体检已通过）"
    if [[ ${WS_PRECHECK_DONE:-0} -ne 1 ]] && declare -F preflight_check >/dev/null 2>&1; then
        preflight_check quiet
    fi
    if (( EUID != 0 )); then
        if [[ ${WS_ALLOW_READONLY_CHECK:-0} -ne 1 ]]; then
            die "需要 root 权限：sudo bash $WS_ROOT/webstack.sh <动作> [选项]（备份、systemd、软件源操作需要 root）"
        fi
        WS_READONLY_CHECK=1
    fi
    detect_os
    # check 动作与「非 root 只读检查」都不允许改系统源或装依赖
    if [[ ${WS_READONLY_CHECK:-0} -eq 1 ]]; then
        log_warn '只读前提检查：跳过软件源改写与依赖安装'
        log_info "只读前提检查完成（$OS_ID $OS_VERSION_ID / ${PKG_MGR:-}）"
        return 0
    fi
    # 解析镜像档位（含 auto 探测与持久化）；默认 off 时不做任何额外网络请求
    mirror_init
    # 只有安装流程才允许改写系统软件源；check/status/vhost/https 均为只读
    if [[ ${WS_APPLY_MIRROR:-0} -eq 1 ]]; then
        mirror_setup_os_repos || true
    fi
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        HAS_SYSTEMD=1
    else
        HAS_SYSTEMD=0
        log_warn "未检测到运行中的 systemd（容器？）：降级为 service 启动 + @reboot cron"
    fi
    ensure_base_deps
    log_info "依赖准备完成（$OS_ID $OS_VERSION_ID / ${PKG_MGR:-} / systemd=$HAS_SYSTEMD）"
}

# ---------------------------------------------------------------------------
# 备份 / 幂等写入 / 按阶段回滚
# ---------------------------------------------------------------------------
backup_path() {
    local p=$1 rel dest
    [[ -e $p || -L $p ]] || return 0
    rel=${p#/}; rel=${rel//\//__}
    dest="$WS_BACKUP_DIR/$rel"
    mkdir -p "$(dirname "$dest")" || die "无法创建备份目录 $(dirname "$dest")"
    cp -a -- "$p" "$dest" || die "备份失败：$p"
    printf '%s\t->\t%s\n' "$p" "$dest" >> "$WS_BACKUP_DIR/MANIFEST.txt"
    log_info "已备份：$p → $dest"
    printf '%s' "$dest"
}

# render_tpl <模板> <输出> KEY=VALUE ...
# 占位符用 {{KEY}}，不会误伤 nginx/php 配置里大量的 $变量。
render_tpl() {
    local tpl=$1 out=$2; shift 2
    [[ -f $tpl ]] || die "模板不存在：$tpl"
    local tmp="${out}.tmp.$$" kv key val esc left
    cp -f -- "$tpl" "$tmp" || die "无法读取模板：$tpl"
    for kv in "$@"; do
        key=${kv%%=*}; val=${kv#*=}
        esc=$(printf '%s' "$val" | sed -e 's/[\\/&|]/\\&/g')
        sed -i "s|{{${key}}}|${esc}|g" "$tmp" || die "渲染模板失败：$tpl ($key)"
    done
    left=$(grep -oE '\{\{[A-Za-z0-9_]+\}\}' "$tmp" 2>/dev/null | sort -u | tr '\n' ' ')
    [[ -n $left ]] && log_warn "模板 $tpl 仍有未替换占位符：$left"
    mv -f "$tmp" "$out" || die "无法写入渲染结果：$out"
    log_debug "渲染模板：$(basename "$tpl") → $out"
}

mark_changed() {
    WS_CHANGED_DST+=("$1")
    WS_CHANGED_BAK+=("$2")
}

# 只回滚「本次阶段」写入的文件（从下标 start 起），不影响更早完成的组件
rollback_since() {
    local start=${1:-0} i dst bak reload=0
    (( start < 0 )) && start=0
    ((${#WS_CHANGED_DST[@]} == 0 || start >= ${#WS_CHANGED_DST[@]})) && return 0
    log_warn "回滚本阶段写入的 $((${#WS_CHANGED_DST[@]} - start)) 个文件"
    for ((i=${#WS_CHANGED_DST[@]}-1; i>=start; i--)); do
        dst=${WS_CHANGED_DST[$i]}; bak=${WS_CHANGED_BAK[$i]}
        case $dst in /etc/systemd/system/*) reload=1 ;; esac
        if [[ -n $bak && -e $bak ]]; then
            cp -a -- "$bak" "$dst" && log_info "已还原：$dst"
        elif [[ -e $dst ]]; then
            rm -f -- "$dst" && log_info "已移除本次新建：$dst"
        fi
    done
    # 单元文件被还原后必须让 systemd 重新读取，否则内存里仍是回滚前的那份
    if (( reload == 1 )) && command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload >>"${WS_LOG:-/dev/null}" 2>&1 || true
        log_info '已重新加载 systemd 单元（回滚后）'
    fi
    if (( start == 0 )); then
        WS_CHANGED_DST=(); WS_CHANGED_BAK=()
    else
        local newdst=() newbak=()
        for ((i=0; i<start; i++)); do
            newdst+=("${WS_CHANGED_DST[$i]}")
            newbak+=("${WS_CHANGED_BAK[$i]}")
        done
        WS_CHANGED_DST=("${newdst[@]}")
        WS_CHANGED_BAK=("${newbak[@]}")
    fi
}
rollback() { rollback_since 0; }

# safe_install <生成好的文件> <目标路径> [权限]
# 已存在且带托管标记 → 内容相同则跳过，否则备份后更新
# 已存在但无标记     → 用户配置，默认绝不覆盖，只留 .webstack.dist 供对比
safe_install() {
    local src=$1 dst=$2 mode=${3:-0644} bak
    [[ -f $src ]] || die "待安装的配置不存在：$src"
    # dry-run 判定必须在 mkdir 之前：否则「预演」本身就在建目录
    [[ $DRY_RUN -eq 1 ]] && { log_info "[dry-run] 将写入配置：$dst"; return 0; }
    mkdir -p "$(dirname "$dst")" || die "无法创建目录 $(dirname "$dst")"

    if [[ -e $dst || -L $dst ]]; then
        if grep -qF "$MANAGED_MARKER" "$dst" 2>/dev/null; then
            if cmp -s "$src" "$dst"; then
                log_info "配置无变化，跳过：$dst"
                return 0
            fi
            bak=$(backup_path "$dst")
            install -m "$mode" -- "$src" "$dst" || die "写入失败：$dst"
            mark_changed "$dst" "$bak"
            log_info "已更新（脚本托管）：$dst"
        else
            bak=$(backup_path "$dst")
            if [[ $FORCE -eq 1 ]]; then
                install -m "$mode" -- "$src" "$dst" || die "写入失败：$dst"
                mark_changed "$dst" "$bak"
                log_warn "--force 已覆盖用户配置（原文件在备份目录）：$dst"
            else
                install -m "$mode" -- "$src" "${dst}.webstack.dist" || die "写入失败：${dst}.webstack.dist"
                log_warn "检测到用户自定义配置，未覆盖：$dst"
                log_warn "新版参考模板已放在 ${dst}.webstack.dist；确认后可手工合并或加 --force"
                return 0
            fi
        fi
    else
        install -m "$mode" -- "$src" "$dst" || die "写入失败：$dst"
        mark_changed "$dst" ""
        log_info "已生成：$dst"
    fi
}

state_key() { local k=${1//[^A-Za-z0-9_.-]/_}; printf '%s' "$k"; }
state_set() {
    mkdir -p "$STATE_DIR/state" 2>/dev/null || return 0
    printf '%s\n' "${2:-$(date -Iseconds)}" > "$STATE_DIR/state/$(state_key "$1")"
}
state_get() { local f="$STATE_DIR/state/$(state_key "$1")"; [[ -f $f ]] && cat "$f" || printf ''; }
state_has() { [[ -f "$STATE_DIR/state/$(state_key "$1")" ]]; }

# ---------------------------------------------------------------------------
# 服务 / nginx 校验
# ---------------------------------------------------------------------------
service_ctl() {
    local action=$1 unit=$2
    if [[ $action == "enable-now" ]]; then
        if has_systemd; then
            run systemctl daemon-reload
            run systemctl enable "$unit"
            if systemctl is-active --quiet "$unit"; then
                run systemctl restart "$unit"
            else
                run systemctl start "$unit"
            fi
        else
            run_nofail service "$unit" start || log_warn "非 systemd 环境，请自行配置 $unit 开机自启"
        fi
        return 0
    fi
    if has_systemd; then
        run_nofail systemctl "$action" "$unit"
    else
        run_nofail service "$unit" "$action"
    fi
}

# 启动 + 开机自启，失败只返回非 0：调用方要负责「先诊断再回滚」，
# 不能像 run 那样直接 die —— 否则用户只看到退出码，看不到真实原因。
service_start_soft() {
    local unit=$1
    if has_systemd; then
        run_nofail systemctl daemon-reload
        run_nofail systemctl enable "$unit" || log_warn "设置开机自启失败：$unit（服务仍会尝试启动）"
        if systemctl is-active --quiet "$unit"; then
            run_nofail systemctl restart "$unit" || return 1
        else
            run_nofail systemctl start "$unit" || return 1
        fi
    else
        run_nofail service "$unit" start || return 1
    fi
    return 0
}

# 查占用指定 TCP 端口的进程：输出 "pid|可执行文件|进程名"，未占用/无法探测返回 1。
# 只报「端口被占用」没有意义——用户需要知道是哪个进程才能停掉它。
ws_port_owner() {
    local p=$1 line='' pid='' exe='' comm=''
    if command -v ss >/dev/null 2>&1; then
        line=$(ss -ltnp 2>/dev/null | awk -v p="$p" '$4 ~ (":" p "$") {print; exit}')
        pid=$(printf '%s' "$line" | grep -oE 'pid=[0-9]+' | head -n1 | cut -d= -f2)
    fi
    if [[ -z $pid ]] && command -v lsof >/dev/null 2>&1; then
        pid=$(lsof -nP -iTCP:"$p" -sTCP:LISTEN -t 2>/dev/null | head -n1)
    fi
    [[ ${pid:-} =~ ^[0-9]+$ ]] || return 1
    exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || printf '')
    # 二进制被升级替换后，运行中进程的 exe 会带 " (deleted)" 后缀，去掉才能比对
    exe=${exe% (deleted)}
    comm=$(cat "/proc/$pid/comm" 2>/dev/null || printf '')
    printf '%s|%s|%s' "$pid" "${exe:-未知}" "${comm:-未知}"
}

NGINX_BIN=${NGINX_BIN:-/usr/sbin/nginx}
NGINX_TEST_OUT=''
# 校验结果同时留一份在 NGINX_TEST_OUT：只写日志的话，用户在终端只能看到
# systemd 的「Job for nginx.service failed」，真正的报错行（哪个 include 找不到）
# 埋在日志文件里，等于没有提示。
nginx_test() {
    local out='' rc=0
    [[ -x $NGINX_BIN ]] || die "找不到 nginx 可执行文件：$NGINX_BIN"
    out=$("$NGINX_BIN" -c "${NGINX_CONF:-/etc/nginx/nginx.conf}" -t 2>&1) || rc=$?
    NGINX_TEST_OUT=$out
    [[ -n ${WS_LOG:-} ]] && printf '%s\n' "$out" >>"$WS_LOG" 2>/dev/null
    return $rc
}

# 把最近一次 nginx -t 的真实输出逐行打到 stderr（带前缀，便于直接复制去搜）
nginx_test_report() {
    local line
    [[ -n ${NGINX_TEST_OUT:-} ]] || return 0
    while IFS= read -r line; do
        [[ -n $line ]] && log_error "  nginx -t: $line"
    done <<< "$NGINX_TEST_OUT"
    return 0
}
nginx_reload() {
    if has_systemd && systemctl is-active --quiet nginx 2>/dev/null; then
        systemctl reload nginx >>"$WS_LOG" 2>&1
    elif [[ -f /run/nginx.pid ]]; then
        kill -HUP "$(cat /run/nginx.pid)" >>"$WS_LOG" 2>&1
    else
        log_warn "nginx 未在运行，跳过 reload"
        return 0
    fi
}
# 校验通过才 reload；失败由调用方决定是否 rollback_since
nginx_test_and_reload() {
    if ! nginx_test; then
        log_error "nginx -t 校验未通过，拒绝 reload（避免把线上站点打挂）"
        nginx_test_report
        return 1
    fi
    nginx_reload || { log_error "nginx reload 失败"; return 1; }
    log_info "nginx 配置校验通过并已 reload"
}

# ---------------------------------------------------------------------------
# 杂项
# ---------------------------------------------------------------------------
is_true() { case ${1:-} in 1|yes|YES|y|Y|true|TRUE|on|ON) return 0 ;; *) return 1 ;; esac; }
# 注意：调用方常用 `local IFS=','` 来解析逗号清单，而 bash 的 local 是动态作用域，
# IFS 会一路传进被调用函数，导致这里「按空格分词」失效（组件名被连成一个词）。
# 因此显式固定 IFS 并兼容逗号输入，让调用方不必关心自己的 IFS 状态。
list_contains() {
    local IFS=$' \t\n'
    local list=${1//,/ } item=$2 x
    for x in $list; do [[ $x == "$item" ]] && return 0; done
    return 1
}
normalize_list() {
    local IFS=$' \t\n'
    local raw=${1//,/ } x out=()
    for x in $raw; do
        x=$(printf '%s' "$x" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
        [[ -z $x ]] && continue
        list_contains "${out[*]-}" "$x" || out+=("$x")
    done
    printf '%s' "${out[*]-}"
}
# PHP / MariaDB / MySQL 的包名、仓库路径和状态键只认 major.minor（php8.4-fpm、
# mariadb-12.3、mysql-8.4-community）。多写的补丁号静默截断，DEBUG 下留一行记录。
# Nginx 例外：源码包必须是完整补丁号（nginx-1.30.6.tar.gz），不要对它调用。
version_branch() {
    local orig v
    v=$(printf '%s' "${1:-}" | tr -d '[:space:]')
    orig=$v
    while [[ $v == *.*.* ]]; do v=${v%.*}; done
    if [[ $v != "$orig" ]]; then
        log_debug "版本号只取分支：$orig → $v"
    fi
    printf '%s' "$v"
}
confirm() {
    [[ $ASSUME_YES -eq 1 ]] && return 0
    local ans
    read -r -p "$1 [y/N] " ans || return 1
    [[ ${ans,,} == y* ]]
}

# 建立本次运行的日志 / 备份 / 状态目录。交互向导会在阶段 1 里允许修改 LOG_DIR
# / BACKUP_ROOT 等路径，所以目录创建必须能在「确认清单之后」单独调用一次。
ws_prepare_runtime_dirs() {
    local d
    for d in "$LOG_DIR" "$BACKUP_ROOT" "$STATE_DIR" "$SRC_CACHE_DIR"; do
        mkdir -p "$d" 2>/dev/null || log_warn "无法创建 $d（只读动作可忽略）"
    done
    WS_LOG="$LOG_DIR/webstack-$(date +%Y%m%d).log"
    touch "$WS_LOG" 2>/dev/null || {
        WS_LOG="$WS_ROOT/.run/log/webstack-$(date +%Y%m%d).log"
        mkdir -p "$WS_ROOT/.run/log" 2>/dev/null
        touch "$WS_LOG" 2>/dev/null || WS_LOG=/dev/null
    }
    WS_BACKUP_DIR="$BACKUP_ROOT/run-$WS_TIMESTAMP"
    mkdir -p "$WS_BACKUP_DIR" 2>/dev/null || log_warn '备份目录不可写，回滚能力受限'
    if [[ -d $WS_BACKUP_DIR ]]; then
        printf '# webstack 备份清单  %s\n' "$(date -Iseconds)" > "$WS_BACKUP_DIR/MANIFEST.txt"
        printf '# 原始路径\t备份路径\n' >> "$WS_BACKUP_DIR/MANIFEST.txt"
    fi
    log_info "日志：$WS_LOG   备份：$WS_BACKUP_DIR"
    return 0
}

# ws_init <版本配置文件>：加载配置、（按需）建立运行目录、启用 DEBUG trap
ws_init() {
    local cfg=${1:-$WS_CONFIG_DIR/versions.conf}
    [[ -f $cfg ]] || die "找不到版本配置文件：$cfg"
    # shellcheck disable=SC1090
    . "$cfg"
    local cfgdir ncfg mcfg
    cfgdir=$(dirname "$cfg")
    ncfg="$WS_CONFIG_DIR/notify.conf"
    mcfg="$WS_CONFIG_DIR/mirrors.conf"
    [[ -f "$cfgdir/notify.conf" ]]  && ncfg="$cfgdir/notify.conf"
    [[ -f "$cfgdir/mirrors.conf" ]] && mcfg="$cfgdir/mirrors.conf"
    [[ -f $ncfg ]] && . "$ncfg"
    [[ -f $mcfg ]] && . "$mcfg"

    # 非 root（例如仅查看 status）时回落到工作区，避免直接失败
    if (( EUID != 0 )); then
        # 只读动作允许非 root：把全部运行目录回落到工作区，避免 mkdir /var/... 的告警
        LOG_DIR="$WS_ROOT/.run/log"
        BACKUP_ROOT="$WS_ROOT/.run/backup"
        SRC_CACHE_DIR="$WS_ROOT/.run/cache"
        STATE_DIR="$WS_ROOT/.run/state"
    fi
    # 交互向导：阶段 1 允许用户改 LOG_DIR / BACKUP_ROOT，且「确认清单之前零变更」，
    # 所以这里只算出路径、不创建目录；目录在阶段 3 确认后由 ws_prepare_runtime_dirs 建立。
    WS_LOG="$LOG_DIR/webstack-$(date +%Y%m%d).log"
    WS_BACKUP_DIR="$BACKUP_ROOT/run-$WS_TIMESTAMP"
    if [[ ${WS_DEFER_DIRS:-0} -eq 0 ]]; then
        ws_prepare_runtime_dirs
    else
        log_debug "运行目录已延迟创建：$LOG_DIR（确认安装清单后才落盘）"
    fi
    if [[ ${LOG_LEVEL:-INFO} == DEBUG ]]; then
        trap 'on_err "$LINENO" "$BASH_COMMAND"' ERR
    fi
    # 镜像层放在日志初始化之后：模块加载失败时 die 能给出真实日志路径，
    # 而不是 "<未初始化>"。镜像层只定义函数，真正初始化在 check_prerequisites。
    if [[ -f "$WS_LIB_DIR/mirror.sh" ]]; then
        # shellcheck disable=SC1091
        . "$WS_LIB_DIR/mirror.sh" || die "加载模块失败：mirror.sh（检查文件完整性、行尾是否为 LF、以及是否用 bash 执行）"
    fi
    WS_STARTED=1                 # 此后 die 才提示"可重复执行同一命令"
    log_step "webstack 启动（PID $$，代码版本 $(ws_code_version)，配置 $cfg）"
    if [[ ${WS_DEFER_DIRS:-0} -eq 1 ]]; then
        log_info "日志/备份目录将在阶段 3 确认清单后创建：$LOG_DIR"
    fi
}

# 当前代码版本（短哈希）。服务器上最常见的一类误判是「其实在跑旧代码」，
# 启动横幅带上版本号，比对一眼就知道有没有 git pull 到位。
ws_code_version() {
    local v='' dirty=''
    if [[ -d $WS_ROOT/.git ]] && command -v git >/dev/null 2>&1; then
        v=$(git -C "$WS_ROOT" rev-parse --short HEAD 2>/dev/null || printf '')
        if [[ -n $v ]]; then
            dirty=$(git -C "$WS_ROOT" status --porcelain 2>/dev/null | head -n 1)
            [[ -n $dirty ]] && v="$v+改动未提交"
        fi
    fi
    printf '%s' "${v:-未纳入 git（离线包）}"
}

ws_summary() {
    log_step "本次执行结束"
    log_info "日志：$WS_LOG"
    if [[ -f $WS_BACKUP_DIR/MANIFEST.txt ]]; then
        log_info "配置备份清单：$WS_BACKUP_DIR/MANIFEST.txt"
    fi
    # 数据库 root 密码是本脚本代为设置的产物：结束时必须给一句明确结论，
    # 否则用户只能自己猜「到底设上了没有」。db.sh 未加载时静默跳过。
    if declare -F db_cred_brief >/dev/null 2>&1; then
        db_cred_brief || true
    fi
    return 0
}

# 安装结束的完整信息汇总：装了什么、装到哪、账号密码、配置在哪、下一步做什么。
# 与 ws_summary 分开：成功收尾要给一份能直接照做的清单，而不是只有日志与备份路径。
# 密码只 printf 到终端，绝不经过 log_*（日志文件权限更宽，写进去等于泄露）。
ws_install_report() {
    local planned_nginx=0 planned_php=0 planned_db=0
    local nginx_present=0 php_present=0 php_fpm_ok=0 db_present=0
    local nginx_ver='' nginx_src='' php_ver='' php_src='' php_ini=''
    local php_dir=''
    local db_type='' db_ver='' db_label='' db_src='' db_unit='' db_datadir=''
    local domain='' root='' fd='' vhost_conf='' url=''
    local cert='' key='' cred='' cred_status='' cred_pass=''
    local step=1
    local script=${SCRIPT_DIR:-.}

    list_contains "${WS_PLAN_COMPS:-}" nginx && planned_nginx=1
    list_contains "${WS_PLAN_COMPS:-}" php && planned_php=1
    case ${WS_PLAN_DBTYPE:-none} in
        mysql|mariadb) planned_db=1 ;;
    esac

    if [[ -x ${NGINX_BIN:-} ]]; then
        nginx_present=1
        nginx_ver=$("$NGINX_BIN" -v 2>&1 | sed -n 's#^nginx version: nginx/##p')
    elif command -v nginx >/dev/null 2>&1; then
        nginx_present=1
        nginx_ver=$(nginx -v 2>&1 | sed -n 's#^nginx version: nginx/##p')
    fi
    # 状态标记代表「本脚本装过」；二进制存在但没标记的是本机原有，不能冒充本次安装
    if (( planned_nginx )) && state_has "nginx-${WS_PLAN_NGVER:-$nginx_ver}"; then
        nginx_src='本次已就绪'
    else
        nginx_src='沿用本机已有'
    fi

    php_ver=${WS_PLAN_PHPVER:-}
    if (( ! planned_php )); then
        # 没装 PHP 时别拿默认版本冒充本机已有版本
        php_ver=''
        for php_dir in /etc/php/*/fpm; do
            [[ -d $php_dir ]] || continue
            php_ver=$(basename "$(dirname "$php_dir")")
            break
        done
        [[ -n $php_ver ]] || \
            php_ver=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || printf '')
    fi
    if php_fpm_present "$php_ver"; then
        php_present=1
        php_fpm_ok=1
    elif command -v php >/dev/null 2>&1; then
        php_present=1
    fi
    if (( planned_php )) && state_has "php-${php_ver}"; then
        php_src='本次已就绪'
    else
        php_src='沿用本机已有'
    fi

    db_type=${WS_PLAN_DBTYPE:-}
    if db_server_present; then
        db_present=1
        if [[ -z $db_type || $db_type == none ]]; then
            db_type=$(db_installed_type 2>/dev/null || printf '')
            planned_db=0
        fi
    fi
    db_ver=${DB_INSTALLED_VERSION:-}
    [[ -n $db_ver ]] || db_ver=$(db_installed_version 2>/dev/null || printf '')
    [[ -n $db_ver ]] || db_ver=${WS_PLAN_DBVER:-}
    case $db_type in
        mariadb) db_label='MariaDB' ;;
        mysql)   db_label='MySQL' ;;
        *)       db_label=${db_type:-数据库} ;;
    esac
    # 别人装的实例会在 db_install 里被整体跳过（不改密码、不写状态标记）
    if (( planned_db )) && state_has "db-${db_type}-${db_ver}"; then
        db_src='本次已就绪'
    else
        db_src='沿用本机已有、未改动'
    fi

    domain=$(opt domain)
    root=$(opt web_root "${WEB_ROOT_BASE}${domain:+/$domain}")
    if [[ -n $domain ]]; then
        fd=$(vhost_file_domain "$domain")
        vhost_conf=$(vhost_conf_path "$fd")
        url="http://$domain"
        if flag https; then
            url="https://$domain"
            cert="$SSL_DIR/$fd/fullchain.pem"
            key="$SSL_DIR/$fd/privkey.pem"
        fi
    fi

    printf '\n========== 安装完成 ==========\n' >&2

    # 组件与版本
    printf '  组件\n' >&2
    if (( nginx_present )); then
        printf '    Nginx    %s（%s）\n' "${nginx_ver:-已安装}" "$nginx_src" >&2
        printf '             程序 %s\n' "$NGINX_BIN" >&2
        printf '             主配置 %s\n' "$NGINX_CONF" >&2
        printf '             站点配置 %s   片段 %s\n' "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR" >&2
        printf '             访问日志 %s/access.log\n' "$NGINX_LOG_DIR" >&2
    else
        printf '    Nginx    未安装\n' >&2
    fi

    if (( php_present )); then
        printf '    PHP      %s（%s）\n' "${php_ver:-已安装}" "$php_src" >&2
        if (( php_fpm_ok )); then
            case ${OS_FAMILY:-debian} in
                debian) php_ini="/etc/php/$php_ver/fpm/php.ini" ;;
                *)      php_ini=/etc/php.ini ;;
            esac
            printf '             主配置 %s\n' "$php_ini" >&2
            printf '             服务 %s   pool 目录 %s\n' \
                "$(php_fpm_unit "$php_ver")" "$(php_pool_dir "$php_ver")" >&2
            if (( planned_php )); then
                printf '             缓存 %s\n' "$(opt php_cache "${PHP_CACHE_DEFAULT:-}")" >&2
                printf '             扩展 %s\n' "$(opt php_ext "${PHP_EXT_DEFAULT:-}")" >&2
            fi
        else
            printf '             仅检测到 PHP CLI，未找到 PHP-FPM\n' >&2
        fi
    else
        printf '    PHP      未安装\n' >&2
    fi

    if (( db_present )); then
        db_unit=$(db_detect_unit "$db_type" 2>/dev/null || printf '')
        printf '    数据库   %s%s（%s）\n' "$db_label" "${db_ver:+ $db_ver}" "$db_src" >&2
        printf '             调优配置 %s/99-webstack.cnf\n' "$(db_config_dir)" >&2
        for db_datadir in /var/lib/mysql /var/lib/mariadb; do
            [[ -d $db_datadir ]] && break
            db_datadir=''
        done
        [[ -n $db_datadir ]] && printf '             数据目录 %s\n' "$db_datadir" >&2
        [[ -n $db_unit ]] && printf '             服务 %s\n' "$db_unit" >&2
        printf '             监听 %s:3306（仅本机）\n' "${DB_BIND_ADDRESS:-127.0.0.1}" >&2
    else
        printf '    数据库   未安装\n' >&2
    fi

    # 站点与证书
    printf '  站点\n' >&2
    if [[ -n $domain ]]; then
        printf '    地址 %s → %s\n' "$url" "$root" >&2
        printf '    Nginx 配置 %s\n' "$vhost_conf" >&2
        if flag https; then
            if [[ -s $cert ]]; then
                printf '    证书 %s\n' "$cert" >&2
                printf '    私钥 %s（600）\n' "$key" >&2
                printf '    自动续期已启用（webstack-renew，每日 %s）\n' "${RENEW_CHECK_TIME:-03:17}" >&2
            else
                printf '    HTTPS 已请求，但证书文件未找到：请检查日志定位签发失败原因\n' >&2
            fi
        else
            printf '    HTTPS 未启用：sudo bash %s/webstack.sh https --domain %s --email 你的邮箱\n' \
                "$script" "$domain" >&2
        fi
    else
        printf '    本次未创建站点\n' >&2
        printf '    创建站点：sudo bash %s/webstack.sh vhost --domain example.com\n' "$script" >&2
    fi

    # root 账号：密码只在这里打印，绝不进日志文件
    printf '  数据库 root 账号\n' >&2
    if (( db_present )); then
        cred=$(db_cred_file)
        if [[ -f $cred ]]; then
            cred_status=$(db_cred_status "$cred" 2>/dev/null || printf '')
            if [[ $cred_status == ok* ]]; then
                cred_pass=$(db_cred_password "$cred" 2>/dev/null || printf '')
                printf '    账号 root@localhost\n' >&2
                if [[ -n $cred_pass ]]; then
                    printf '    密码 %s\n' "$cred_pass" >&2
                else
                    printf '    密码 见下方凭据文件\n' >&2
                fi
                printf '    凭据 %s（600，仅 root 可读）\n' "$cred" >&2
                printf '    连接 mysql -uroot -p （密码见上，或从凭据文件读取）\n' >&2
                printf '    提示 密码只显示在终端、不写入日志；请转存到密码管理器\n' >&2
            else
                printf '    root 密码未生效（自动改密失败，日志末尾有手工修复步骤）\n' >&2
                printf '    凭据文件 %s（600）\n' "$cred" >&2
                printf '    修复后重跑：sudo bash %s/webstack.sh install --with %s\n' \
                    "$script" "$db_type" >&2
            fi
        else
            printf '    本脚本未管理 root 密码（检测到既有实例，未改动其密码）\n' >&2
        fi
    else
        printf '    未安装数据库\n' >&2
    fi

    # 目录与收尾信息
    printf '  目录\n' >&2
    printf '    站点根目录 %s\n' "$WEB_ROOT_BASE" >&2
    printf '    脚本日志   %s\n' "${LOG_DIR:-}" >&2
    printf '    配置备份   %s\n' "${BACKUP_ROOT:-}" >&2
    printf '    状态目录   %s   SSL %s\n' "${STATE_DIR:-}" "${SSL_DIR:-}" >&2

    printf '  常用命令\n' >&2
    printf '    查看状态   sudo bash %s/webstack.sh status\n' "$script" >&2
    printf '    校验 Nginx %s -t\n' "$NGINX_BIN" >&2
    (( db_present )) && \
        printf '    重置密码   sudo bash %s/webstack.sh db-passwd\n' "$script" >&2
    flag https && \
        printf '    手动续期   sudo bash %s/webstack.sh renew\n' "$script" >&2

    printf '  下一步\n' >&2
    if [[ -n $domain ]]; then
        printf '    %d. 把网站文件放到 %s（属主 %s:%s），默认 index.html 可直接替换\n' \
            "$step" "$root" "${RUN_USER:-www}" "${RUN_GROUP:-www}" >&2
        step=$((step + 1))
        printf '    %d. 确认 %s 的 DNS 已指向本机，再访问 %s\n' "$step" "$domain" "$url" >&2
        step=$((step + 1))
    else
        printf '    %d. 把网站文件放到站点根目录下的站点目录，属主 %s:%s\n' \
            "$step" "${RUN_USER:-www}" "${RUN_GROUP:-www}" >&2
        step=$((step + 1))
    fi
    printf '    %d. 改完配置先校验再 reload：%s -t（PHP 为 php-fpm -t）\n' "$step" "$NGINX_BIN" >&2

    printf '  日志与备份\n' >&2
    printf '    本次日志 %s\n' "$WS_LOG" >&2
    if [[ -f $WS_BACKUP_DIR/MANIFEST.txt ]]; then
        printf '    配置备份 %s/MANIFEST.txt\n' "$WS_BACKUP_DIR" >&2
    fi
    printf '==============================\n\n' >&2
    return 0
}
