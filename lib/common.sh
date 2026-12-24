#!/usr/bin/env bash
# ===========================================================================
# OneGhost 公共库：系统检测 / 日志 / 依赖 / 备份 / 幂等写入 / 服务管理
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
    printf '%s\n' '[FAIL] OneGhost 公共库只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi

set -uo pipefail
shopt -s nullglob 2>/dev/null || true
OG_STARTED=0                     # 0=初始化阶段；1=已开始执行动作（die 据此分级提示）

OG_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OG_LIB_DIR="$OG_ROOT/lib"
OG_TPL_DIR="$OG_ROOT/templates"
OG_CONFIG_DIR="$OG_ROOT/config"
OG_TOOLS_DIR="$OG_ROOT/tools"

MANAGED_MARKER="Managed by oneghost"
OG_TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
OG_LOG=""
OG_BACKUP_DIR=""
LOG_LEVEL="INFO"
OG_QUIET=0
FORCE=0
DRY_RUN=0
ASSUME_YES=0
OG_DEFER_DIRS=0              # 1=延迟创建日志/备份目录，直到用户确认安装清单之后
OG_DEPS_CHECK_ONLY=0         # 1=非安装动作：只检查依赖是否存在，绝不装包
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
OS_UBUNTU_CODENAME=""
OS_MAJOR=""
OS_LIKE=""
OS_FAMILY=""
PKG_MGR=""

OG_CHANGED_DST=()
OG_CHANGED_BAK=()
# safe_install 的显式结果：written / unchanged / skipped / dry-run。
# 返回码之外再给一个变量，调用方不必靠 `$? -eq 3` 猜「是不是只写了 .dist」；
# 关键配置（vhost / repo / php.ini）必须据此拒绝把「跳过」当成功。
SAFE_INSTALL_RESULT=''
# 本次实际加载的配置文件（透明横幅 / config 子命令 / 汇总里都会展示）。
OG_LOADED_CONFIGS=()
# --set KEY=VALUE 的输入与生效记录（由主入口解析，ws_init 里在配置加载后应用）。
OG_SET_KEYS=()
OG_RUN_START=0
# 1 = 只读动作（status / check）：不建日志/备份/状态目录，日志写临时文件。
OG_READONLY_RUN=${OG_READONLY_RUN:-0}

# ---------------------------------------------------------------------------
# 日志
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# 统一配色
# ---------------------------------------------------------------------------
# 全项目只用这几个颜色，含义固定，不要在各模块里再写裸 ANSI 码：
#   绿 成功 / 通过          黄 警告 / 需要注意但不阻断
#   红 失败 / 错误          蓝 步骤 / 进度
#   青 调试 / 次要信息      灰 禁用 / 不可选 / 注释
# 关闭条件：非终端、NO_COLOR、TERM=dumb、OG_NO_COLOR=1
#
# 完整规范（用法、常见错误、改动流程、核对方法）见 docs/color-style.md。
# 新增终端输出前先读那份文档；新增颜色类别时两处同步更新。
OG_CLR_OK='\033[32m'
OG_CLR_WARN='\033[33m'
OG_CLR_ERR='\033[31m'
OG_CLR_STEP='\033[34m'
OG_CLR_DEBUG='\033[36m'
OG_CLR_DIM='\033[90m'
OG_CLR_RST='\033[0m'

# og_color_ok <文本>：按状态给文本上色（终端不支持时原样返回）
# 状态取值与 log 级别一致：ok / warn / err / dim / step
og_colorize() {
    local status=${1:-} text=${2:-}
    [[ -n $text ]] || return 0
    if [[ ! -t 2 ]] || [[ ${NO_COLOR:-} != '' ]] || [[ ${TERM:-} == dumb ]] \
       || [[ ${OG_NO_COLOR:-0} == 1 ]]; then
        printf '%s' "$text"
        return 0
    fi
    local c=''
    case $status in
        ok)    c=$OG_CLR_OK ;;
        warn)  c=$OG_CLR_WARN ;;
        err)   c=$OG_CLR_ERR ;;
        step)  c=$OG_CLR_STEP ;;
        dim)   c=$OG_CLR_DIM ;;
        *)     c='' ;;
    esac
    # 用 %b 而不是 %s：OG_CLR_* 里存的是字面量 \033[32m（反斜杠 + 0 3 3），
    # %s 会原样输出成可见文本 "\033[32m"——用户看到的就是一串转义码。
    # （log_raw 里没踩到，是因为它把颜色拼进了 printf 的**格式串**，
    #   格式串里的反斜杠转义会被解释；这里颜色是作为 %s 参数传的，不会。）
    if [[ -n $c ]]; then
        printf '%b%s%b' "$c" "$text" "$OG_CLR_RST"
    else
        printf '%s' "$text"
    fi
}

log_raw() {
    local level=$1; shift
    local msg="$*" ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    # 向导阶段运行目录是延迟创建的：此时 OG_LOG 已有目标路径但文件还不存在。
    # 直接追加会让 bash 把 "No such file or directory" 打到终端（重定向错误
    # 不受命令自身 2>/dev/null 影响），用户会以为每一步都出错了。
    [[ -n $OG_LOG && -w $OG_LOG ]] && \
        printf '[%s] [%-5s] %s\n' "$ts" "$level" "$msg" >> "$OG_LOG" 2>/dev/null
    [[ ${OG_QUIET:-0} -eq 1 ]] && return 0
    # 心跳是原地刷新的单行：日志直接写会粘在心跳行尾，再被下一次刷新擦掉。
    # 有活动心跳时先清行，让日志独占一行（progress.sh 未加载时该函数不存在）。
    if declare -F _ws_ticker_active >/dev/null 2>&1 && _ws_ticker_active; then
        _ws_begin_line
    fi
    local prefix color
    case $level in
        INFO)  prefix='[ OK ]'; color=$OG_CLR_OK ;;
        WARN)  prefix='[WARN]'; color=$OG_CLR_WARN ;;
        ERROR) prefix='[FAIL]'; color=$OG_CLR_ERR ;;
        DEBUG) prefix='[ DBG]'; color=$OG_CLR_DEBUG ;;
        STEP)  prefix='[ >> ]'; color=$OG_CLR_STEP ;;
        *)     prefix='[    ]'; color=$OG_CLR_RST  ;;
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

# 生成的注释是 UTF-8：非 UTF-8 locale 下 vim 会按 latin1 打开并显示乱码。
# 只提示、不改系统 locale，避免影响机器上其他服务。
warn_non_utf8_locale() {
    local loc=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
    case $loc in
        *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) return 0 ;;
    esac
    log_warn "当前 locale 不是 UTF-8（${loc:-LANG 未设置}）：用 vim 编辑生成的中文注释会乱码；请用 LANG=C.UTF-8 vim <文件> 打开，或先 export LANG=C.UTF-8"
}

die() {
    log_error "$*"
    die_finish
}

# die 的收尾段：单独拆出来，便于「先报原因、再附真实输出、最后统一收尾」
die_finish() {
    _ws_ticker_stop 2>/dev/null || true   # 先收掉心跳行，否则失败信息会被 \r 覆盖
    # 启动阶段（配置/模块加载、日志初始化）与执行阶段必须分开提示：
    # 前者没有日志可查、也没有"已完成的步骤"，混在一起会误导排查方向。
    if [[ -n ${OG_LOG:-} && ${OG_LOG:-} != /dev/null && -f ${OG_LOG:-} ]]; then
        log_error "操作已中止。排查日志：$OG_LOG"
    else
        log_error '操作已中止（日志尚未初始化，错误详情见上方输出）。'
    fi
    if (( ${OG_STARTED:-0} == 1 )); then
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
    if [[ ${OG_DEFER_DIRS:-0} -eq 1 ]]; then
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
# 进度显示与命令捕获
# ---------------------------------------------------------------------------
# 实现已抽到 lib/progress.sh 并做了增强（终端宽度自适应 / CJK 显示宽度 /
# 颜色与字形降级 / 透明模式 OG_TRACE / 真实进度心跳）。公共 API 与全局变量
# 保持不变，调用方（nginx / php / db / https / uninstall / OneGhost）无需改动。
if [[ ! -f "$OG_LIB_DIR/progress.sh" ]]; then
    die "缺少模块：$OG_LIB_DIR/progress.sh（检查文件完整性、行尾是否为 LF、以及是否用 bash 执行）"
fi
# shellcheck disable=SC1091
. "$OG_LIB_DIR/progress.sh" || die "加载进度模块失败：$OG_LIB_DIR/progress.sh"

# 把捕获到的失败输出打到 stderr（与 [FAIL] 前缀对齐，便于直接复制去搜）
# 用法：ws_show_cmd_tail [文本]；省略参数时用最近一次捕获的 OG_CMD_TAIL
ws_show_cmd_tail() {
    local text=${1:-${OG_CMD_TAIL:-}}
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
    "$@" >>"$OG_LOG" 2>&1
    return $?
}

# 刷新仓库元数据：失败由调用方决定是否中止，但过程必须可见。
# 新写第三方仓库后首次 makecache 会下载整套元数据，弱网下能跑几分钟且无任何
# 输出——用户只能看到终端空白，通常直接断定脚本卡死（Rocky 10 实测）。
pkg_makecache_raw() {
    ensure_os
    case ${PKG_MGR:-} in
        dnf|yum) "${PKG_MGR:-}" makecache --setopt=timeout=120 --setopt=retries=3 ;;
        apt)     apt-get update -qq ;;
        *)       return 0 ;;
    esac
}

pkg_makecache() {
    local label=${1:-刷新软件源元数据}
    ensure_os
    [[ $DRY_RUN -eq 1 ]] && return 0
    case ${PKG_MGR:-} in
        apt) apt_update_once force; return 0 ;;
        dnf|yum) ;;
        *) return 0 ;;
    esac
    log_info "$label（新加仓库 / 首次刷新可能需要数分钟，命令输出见 $OG_LOG）"
    OG_CMD_LABEL="$label" OG_LIVE_KIND=tail _ws_run_capture pkg_makecache_raw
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
    # Ubuntu 衍生版（Mint / Pop!_OS 等）的 VERSION_CODENAME 是自己的代号，
    # UBUNTU_CODENAME 才是它对应的官方 Ubuntu 代号（仓库路径要用后者）。
    OS_UBUNTU_CODENAME=${UBUNTU_CODENAME:-}
    OS_MAJOR=${OS_VERSION_ID%%.*}
    OS_LIKE=${ID_LIKE:-}

    # 匹配 ID 与 ID_LIKE 两段。RHEL 系要认全衍生版：只靠 ID_LIKE 里的 rhel
    # 是不够的——openEuler 22.03 的 ID_LIKE 是空/只有 centos，Anolis 早期版本
    # 也一样，一旦 ID_LIKE 缺失就会在这里被判为「暂不支持」而直接 die，
    # 走不到后面的 preflight（那里还有更友好的提示）。
    # 与 lib/preflight.sh 的家族判定、lib/db.sh 的 EL 版本映射保持同一份名单。
    # 必须转小写再匹配：OS_ID 原样来自 /etc/os-release，
    # openEuler 的 ID 就是 "openEuler"（驼峰），EulerOS 是 "EulerOS"。
    # 不转小写时 *" openeuler "* / *" euleros "* 都匹配不上，会被判为不支持——
    # 而 preflight 那边做了小写转换，于是出现「体检能过、安装被拦」的错位。
    case " ${OS_ID,,} ${OS_LIKE,,} " in
        *" debian "*|*" ubuntu "*)
            PKG_MGR=apt; OS_FAMILY=debian ;;
        *" rhel "*|*" fedora "*|*" centos "*|*" rocky "*|*" almalinux "*|*" ol "*|*" redhat "*| \
        *" openeuler "*|*" euleros "*|*" anolis "*|*" tencentos "*|*" kylin "*|*" uos "*| \
        *" scientific "*|*" cloudlinux "*|*" virtuozzo "*|*" alios "*)
            OS_FAMILY=rhel
            if command -v dnf >/dev/null 2>&1; then PKG_MGR=dnf; else PKG_MGR=yum; fi ;;
        *)
            die "暂不支持的发行版：$OS_ID（支持 Debian/Ubuntu 与 RHEL/CentOS/Rocky/Alma/Fedora/openEuler/Anolis 等 EL 兼容系）" ;;
    esac
    [[ -n $OS_CODENAME ]] || OS_CODENAME=$(lsb_release -cs 2>/dev/null || printf '')
    log_debug "系统识别：$OS_ID $OS_VERSION_ID (codename=$OS_CODENAME, pkg=${PKG_MGR:-})"
}

# EL 兼容版本号：把发行版自己的版本号映射成「它兼容哪个 RHEL 大版本」。
# 第三方仓库（Remi / MariaDB / MySQL / PGDG）的目录只有 el8 / el9 / el10，
# 直接用 $OS_MAJOR 会拼出 el24（openEuler 24.03）这种不存在的路径，
# 结果是「仓库装不上」，而且报错只是一句 404，看不出根因是版本号写法。
#
# 用法：el=$(os_el_major 9)   # 9 = 无法判断时的兜底
# 输出第一个（最优）候选；需要多候选时用 os_el_candidates。
os_el_major() {
    local fallback=${1:-9} el
    el=$(os_el_candidates | head -n1)
    [[ -n $el ]] || el=$fallback
    printf '%s' "$el"
}

# EL 兼容版本候选（每行一个，最优在前）。非 RHEL 系返回空。
os_el_candidates() {
    [[ ${OS_FAMILY:-} == rhel ]] || return 0
    local major=${OS_MAJOR:-0} id=${OS_ID:-}
    id=${id,,}
    case $id in
        rhel|centos|rocky|almalinux|ol|oraclelinux|redhat)
            case $major in
                7|8|9|10) printf '%s\n' "$major" ;;
            esac
            return 0 ;;
        fedora)
            # Fedora 40+ 与 EL10 同时代，但没有一一对应关系；不猜
            return 0 ;;
        anolis)
            case $major in
                8)  printf '8\n' ;;
                23) printf '9\n8\n' ;;
            esac
            return 0 ;;
        openeuler|euleros)
            case $major in
                20|22) printf '8\n' ;;
                24|25) printf '9\n8\n' ;;
            esac
            return 0 ;;
        tencentos)
            case $major in
                3) printf '8\n' ;;
                4) printf '9\n' ;;
            esac
            return 0 ;;
    esac
    # 未知 RHEL 衍生版：版本号恰好是 8/9/10 时直接用
    case $major in
        8|9|10) printf '%s\n' "$major" ;;
    esac
    return 0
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

# ---------------------------------------------------------------------------
# 下载内容校验（防止把错误页 / 门户页当成真实数据）
# ---------------------------------------------------------------------------
# 教训：downloads.mariadb.com 在部分网络下对公钥地址返回 HTTP 200 + HTML
# 门户页（实测 688KB 的 <!DOCTYPE html>）。curl -f 只认状态码，200 即视为
# 成功；若只检查「文件非空」，网页就被当成公钥 / JSON / 压缩包使用，
# 后续报错方向与真实原因完全相反（报「指纹不符」而不是「下载到了网页」）。
#
# 下面几个函数统一做「内容像不像它该有的样子」的判断，下载后立即调用。

# 是否像 ASCII-armored PGP 公钥或二进制公钥
ws_looks_like_pgp_key() {
    local f=${1:-}
    [[ -s $f ]] || return 1
    head -c 64 "$f" 2>/dev/null | grep -q 'BEGIN PGP PUBLIC KEY BLOCK' && return 0
    local b
    b=$(head -c 1 "$f" 2>/dev/null | od -An -tu1 2>/dev/null | tr -d '[:space:]')
    [[ $b == 153 || $b == 152 ]]
}

# 是否像 JSON（首个非空白字符是 { 或 [）
ws_looks_like_json() {
    local f=${1:-}
    [[ -s $f ]] || return 1
    local c
    c=$(tr -d '[:space:]' <"$f" 2>/dev/null | head -c 1)
    [[ $c == '{' || $c == '[' ]]
}

# 是否像 HTML（以 < 开头，或以 <!DOCTYPE / <html 开头）
ws_looks_like_html() {
    local f=${1:-}
    [[ -s $f ]] || return 1
    head -c 64 "$f" 2>/dev/null | tr '[:upper:]' '[:lower:]' \
        | grep -qE '^[[:space:]]*<(!doctype|html|head|body|\?xml)'
}

# 是否像 shell 脚本（有 shebang 或 <?php 等已知头）
# 下载后通用体检：是 HTML 就判失败（几乎总是被门户/重定向页替换）
# 返回 0=可用，1=是 HTML（调用方应换下一个地址）
ws_reject_html() {
    local f=${1:-} what=${2:-内容}
    if ws_looks_like_html "$f"; then
        log_warn "$what 下载到的不是预期内容，而是一个 HTML 页面（地址被门户页/重定向页替换？）"
        return 1
    fi
    return 0
}

# 域名是否解析到某地址（有 A 记录即可）。
# 放在 common.sh 而不是 https.sh：建站阶段就要判断 www 是否可达，
# 那时 https 模块未必已加载；而且 vhost 与 https 都需要它。
# 没有 getent 时返回 0（视为可解析）——宁可漏报，也不能因为工具缺失
# 把正常的建站/签发拦下来。
ws_domain_resolves() {
    local d=${1:-}
    d=${d#\*.}
    [[ -n $d ]] || return 1
    command -v getent >/dev/null 2>&1 || return 0
    getent ahostsv4 "$d" >/dev/null 2>&1
}

# 带超时的 systemctl 封装。
#
# 为什么需要：systemctl 在 D-Bus / socket 异常时会长时间阻塞（实测单个
# `is-active` 可拖到 20 秒以上）。安装流程里凡是用它「探活」的地方都应当限时，
# 否则用户看到的是「安装中途卡住，要按回车」——而那根本不是交互提示，
# 只是命令在等超时。默认 5 秒；超时按「非 active」处理。
# 注意：enable / start / restart 这类**有副作用**的动作也用同一个上限，
# 但给得宽一些（15 秒），避免正常启停被误判为失败。
# 实现说明：**不能用 `timeout N systemctl ...`** —— timeout 是外部命令，
# 只能执行 PATH 里的可执行文件，看不到 shell 函数。单元测试普遍用
# `systemctl() { ... }` 函数桩，包一层 timeout 会让它们全部失效（实测一次
# 改动打挂 71 条断言）。所以这里在后台起 systemctl 并自己计时。
_ws_systemctl_with_timeout() {
    local secs=$1; shift
    # 有 timeout(1) 且 systemctl 是外部命令时优先用它（精确、开销低）。
    # 若 systemctl 是 shell 函数（单元测试场景），timeout 看不到函数，
    # 必须退回纯 shell 计时，否则会把测试桩绕过、反而调到真实 systemctl。
    if command -v timeout >/dev/null 2>&1 && ! declare -F systemctl >/dev/null 2>&1; then
        timeout "$secs" systemctl "$@"
        return $?
    fi
    local pid rc
    systemctl "$@" &
    pid=$!
    # 用 wait -n 不可行（会捕获其它子进程），这里轮询 kill -0；
    # sleep 0.2 在 bash 5 可用，退化环境用整数秒
    local waited=0 limit=$(( secs * 5 ))
    while kill -0 "$pid" 2>/dev/null; do
        if (( waited >= limit )); then
            kill -TERM "$pid" 2>/dev/null || true
            sleep 0.2 2>/dev/null || sleep 1
            kill -KILL "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124            # 与 timeout(1) 的退出码一致
        fi
        sleep 0.2 2>/dev/null || sleep 1
        waited=$((waited + 1))
    done
    wait "$pid"; rc=$?
    return $rc
}

ws_systemctl_probe() {
    # 只读探活：is-active / is-enabled / status
    _ws_systemctl_with_timeout "${OG_SYSTEMCTL_PROBE_TIMEOUT:-5}" "$@"
}

# systemd 单元是否存在（含已 masked / disabled 的，它们也占一个单元文件）。
# 存在的理由：写成 `systemctl list-unit-files --no-legend X | grep -q .` 时，
# grep 命中即退出会让 systemctl 收到 SIGPIPE(141)，pipefail 下整条管道判失败，
# 于是「单元存在」被误报成「未注册」。项目里这个坑已经复发过四次，
# 统一用这个函数替代「命令 | grep -q」的写法。
ws_unit_exists() {
    local unit=${1:-} out=''
    [[ -n $unit ]] || return 1
    # 补全 .service 后缀：list-unit-files 接受裸名，但显式写更稳
    case $unit in
        *.*) ;;
        *) unit="${unit}.service" ;;
    esac
    if declare -F ws_systemctl_probe >/dev/null 2>&1; then
        out=$(ws_systemctl_probe list-unit-files --no-legend "$unit" 2>/dev/null || printf '')
    else
        out=$(systemctl list-unit-files --no-legend "$unit" 2>/dev/null || printf '')
    fi
    [[ -n $out ]]
}

ws_systemctl_mutate() {
    # 有副作用的动作：enable / disable / start / stop / restart
    _ws_systemctl_with_timeout "${OG_SYSTEMCTL_MUTATE_TIMEOUT:-15}" "$@"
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

# apt_update_once [force]：默认整个进程只刷新一次；force 用于「刚新建/改写软件源」之后，
# 否则前面的依赖安装已经把 APT_UPDATED 置 1，新仓库根本没进索引，
# pkg_available 会误报「仓库中找不到包」。线上真实踩过：先装可选依赖触发 update，
# 再配 PHP sury 源 → 不刷新 → php8.5-cli 被判不存在。
apt_update_once() {
    local force=${1:-}
    [[ ${PKG_MGR:-} == apt ]] || return 0
    [[ $APT_UPDATED -eq 1 && $force != force ]] && return 0
    export DEBIAN_FRONTEND=noninteractive
    # 用 apt 自身超时 + 外层限时双保险：弱网下 apt-get update 可能长时间挂住，
    # 而它拿不到索引又会把后续「包不存在」的判断引向错误结论。
    local -a apt_opts=(
        -o Acquire::http::Timeout=20
        -o Acquire::https::Timeout=20
        -o Acquire::Retries=1
    )
    local limit=${OG_APT_UPDATE_TIMEOUT:-300} rc=0
    if command -v timeout >/dev/null 2>&1 && ! declare -F apt-get >/dev/null 2>&1; then
        run timeout "$limit" apt-get update -qq "${apt_opts[@]}" || rc=$?
    else
        run apt-get update -qq "${apt_opts[@]}" || rc=$?
    fi
    # 124 = 超时：不置 APT_UPDATED，允许下次再试；但仍让调用方继续
    # （本地已有索引时 apt-get install 依然可用，只是可能拿到旧版本）
    if (( rc == 0 )); then
        APT_UPDATED=1
    elif (( rc == 124 )); then
        log_warn "apt-get update 超过 ${limit}s 未完成（网络慢？），先按现有索引继续"
    fi
    return 0
}

# 真正的安装动作（不做诊断、不 die）：供捕获式调用复用
pkg_install_raw() {
    ensure_os
    case ${PKG_MGR:-} in
        apt) env DEBIAN_FRONTEND=noninteractive \
                 apt-get install -y --no-install-recommends "$@" ;;
        dnf) dnf install -y --setopt=timeout=120 --setopt=retries=3 "$@" ;;
        yum) yum install -y --setopt=timeout=120 --setopt=retries=3 "$@" ;;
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
    OG_LIVE_KIND=pkgs
    _ws_apt_prepare "${pkgs[@]}"
    n=${OG_LIVE_TOTAL:-0}
    (( n > 0 )) || n=${#pkgs[@]}
    OG_LIVE_LABEL="安装 $n 个包"
    _ws_run_capture pkg_install_raw "${pkgs[@]}" || rc=$?
    (( rc == 0 )) && return 0
    log_error "软件包安装失败（退出码 $rc）：${pkgs[*]}"
    ws_show_cmd_tail
    die_finish
}

# 包是否可安装（不同发行版包名有差异，缺哪个跳哪个，不让整批失败）
# dnf/yum 的可用包索引：**整个进程只拉一次**全量列表，后续查询在内存里 grep。
#
# 为什么需要：原先每判断一个包就单独跑一次 `dnf list --available <pkg>`。
# 全项目有 19 处调用，而 dnf 每次都要重新解析元数据；在国内网络访问官方源时
# 单次查询就能卡到几十秒（实测 `dnf -q list --available 'php84*'` 跑 29s 未完），
# 于是脚本把「查询超时」误判成「仓库中没有这个包」，报出与事实相反的结论。
#
# 索引写临时文件而非变量：全量列表可达数万行，存在 shell 变量里既占内存，
# 也会因为每次 `${var}` 展开复制而变慢。文件 + grep 是 O(1) 内存。
_DNF_AVAIL_CACHE=''
dnf_avail_cache_init() {
    local force=${1:-}
    [[ -n $_DNF_AVAIL_CACHE && $force != force && -s $_DNF_AVAIL_CACHE ]] && return 0
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/ws-dnf-avail.XXXXXX") || return 1
    # --refresh 保证拿到最新元数据；超时/重试收紧，避免一次查询卡住整个安装
    if ! "${PKG_MGR:-dnf}" -q --refresh list --available \
            --setopt=timeout=30 --setopt=retries=1 >"$tmp" 2>/dev/null; then
        # --refresh 失败时退回不刷新（可能只是镜像暂时不可达，本地缓存仍可用）
        if ! "${PKG_MGR:-dnf}" -q list --available \
                --setopt=timeout=30 --setopt=retries=1 >"$tmp" 2>/dev/null; then
            rm -f "$tmp"
            return 1
        fi
    fi
    [[ -s $tmp ]] || { rm -f "$tmp"; return 1; }
    [[ -n $_DNF_AVAIL_CACHE && -f $_DNF_AVAIL_CACHE ]] && rm -f "$_DNF_AVAIL_CACHE" 2>/dev/null
    _DNF_AVAIL_CACHE=$tmp
    return 0
}

pkg_available() {
    ensure_os
    case ${PKG_MGR:-} in
        apt) apt-cache show "$1" >/dev/null 2>&1 ;;
        # dnf/yum 在「无匹配」时的返回码各版本不一致（有的 0 有的 1），
        # 只认退出码会把「空仓库」误判成「有包」，或反过来误报没有包。
        # 因此以输出行为准：一行完整的 <name>.<arch> <version> <repo> 才算命中。
        dnf|yum)
            # 索引建不起来（网络全不可达）才退回逐包查询，否则一直走缓存
            dnf_avail_cache_init || {
                "${PKG_MGR:-}" -q list --available "$1" \
                    --setopt=timeout=30 --setopt=retries=1 2>/dev/null \
                    | awk 'NF >= 3 && $1 ~ /\.(noarch|x86_64|aarch64|arm64|i686|i386)$/ { f=1 } END { exit !f }'
                return $?
            }
            # 包名在第 1 列，形如 php-cli.x86_64；用 ^name\. 精确锚定，
            # 避免 php-cli 被 php-cli-debuginfo 之类误命中。
            grep -qE "^${1//./\\.}\.(noarch|x86_64|aarch64|arm64|i686|i386)[[:space:]]" \
                "$_DNF_AVAIL_CACHE" 2>/dev/null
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
        OG_LIVE_KIND=pkgs
        _ws_apt_prepare "$cand"
        OG_LIVE_LABEL="安装 $cand"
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
# make / gcc / C 库头文件只服务「源码编译 Nginx」：只装 PHP / 数据库 / Node.js /
# JDK / Maven（后三者是官方 tarball，不需要本地编译）时不该要求 build-essential，
# 否则小机器会为一个用不到的编译器多装几百 MB，甚至因为装不上编译器而中止。
_ws_dep_spec() {
    ensure_os
    case ${PKG_MGR:-} in
        apt) printf '%s\n' \
            'curl req' 'ca-certificates req' 'tar req' 'gzip req' \
            'make build' 'gcc build' 'libc6-dev build' \
            'pcre-devel build' 'zlib-devel build' 'ssl-devel build' \
            'openssl opt' 'socat opt' 'cron opt' 'logrotate opt' 'gnupg opt' 'wget opt' 'pkgconfig opt' ;;
        *)   printf '%s\n' \
            'curl req' 'ca-certificates req' 'tar req' 'gzip req' \
            'make build' 'gcc build' 'glibc-devel build' \
            'pcre-devel build' 'zlib-devel build' 'ssl-devel build' \
            'openssl opt' 'socat opt' 'cron opt' 'logrotate opt' 'gnupg2 opt' 'wget opt' 'pkgconfig opt' ;;
    esac
}

# 非安装动作（backup / restore / renew / vhost / https）只做存在性检查：
# 缺依赖时给出修复命令并中止，不允许在用户没确认安装清单时悄悄装包。
ws_check_base_deps_present() {
    local name kind missing=()
    while read -r name kind; do
        [[ -n ${name:-} ]] || continue
        [[ $kind == req ]] || continue
        dep_satisfied "$name" && continue
        missing+=("$name")
    done < <(_ws_dep_spec)
    if ((${#missing[@]} == 0)); then
        return 0
    fi
    log_error "缺少基础依赖：${missing[*]}（本次是写操作检查，未自动安装）"
    case ${PKG_MGR:-} in
        apt) log_error "  修复：sudo apt-get install -y ${missing[*]}" ;;
        *)   log_error "  修复：sudo ${PKG_MGR:-dnf} install -y ${missing[*]}" ;;
    esac
    log_error '  或先执行 sudo bash oneghost install 让安装流程统一补齐依赖'
    return 1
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

# Nginx 仓库模式不需要本地编译器；源码模式或未明确时仍按需要准备。
_ws_nginx_build_needed() {
    local m=${NGINX_METHOD:-source}
    if declare -F opt >/dev/null 2>&1; then
        m=$(opt nginx_method "$m")
    fi
    [[ $m != repo ]]
}

ensure_base_deps() {
    local comps=${1:-} need_build=0 name kind miss_line=''
    local miss_req=() miss_build=() miss_opt=() bad_req=() bad_build=() bad_opt=()
    local batch=() cand fail_tail='' batch_tail='' n=0

    if [[ -z $comps ]] && declare -F opt >/dev/null 2>&1; then comps=$(opt components); fi
    # 组件清单是多处来源：向导写逗号（nginx,php）、--with 可能写逗号、
    # 内部计划用空格。不归一化就会漏判 nginx，整档编译依赖被跳过。
    comps=${comps//,/ }
    case " $comps " in *' nginx '*) _ws_nginx_build_needed && need_build=1 ;; esac
    # --all 时组件清单在计划阶段才展开，这里直接看开关，避免漏装编译依赖
    if declare -F flag >/dev/null 2>&1 && flag all; then _ws_nginx_build_needed && need_build=1; fi
    if [[ -z $comps && -n ${DEFAULT_COMPONENTS:-} ]]; then
        case " ${DEFAULT_COMPONENTS//,/ } " in *' nginx '*) _ws_nginx_build_needed && need_build=1 ;; esac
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
                OG_LIVE_KIND=pkgs
                _ws_apt_prepare "${batch[@]}"
                n=${OG_LIVE_TOTAL:-0}
                (( n > 0 )) || n=${#batch[@]}
                OG_LIVE_LABEL="安装 $n 个依赖包"
                if ! _ws_run_capture pkg_install_raw "${batch[@]}"; then
                    batch_tail=${OG_CMD_TAIL:-}
                    log_warn '整批安装未成功，改为逐个安装并按等级判定'
                fi
            fi
            # 逐个兜底：已装上的会直接跳过，只重试真正没装上的。
            # 失败瞬间就把报错存住 —— 后续成功的安装会把 OG_CMD_TAIL 清空。
            for name in "${miss_req[@]-}"; do
                [[ -n $name ]] || continue
                dep_satisfied "$name" && continue
                if ! pkg_install_one "$name"; then
                    bad_req+=("$name"); [[ -z $fail_tail && -n ${OG_CMD_TAIL:-} ]] && fail_tail=$OG_CMD_TAIL
                fi
            done
            for name in "${miss_build[@]-}"; do
                [[ -n $name ]] || continue
                dep_satisfied "$name" && continue
                if ! pkg_install_one "$name"; then
                    bad_build+=("$name"); [[ -z $fail_tail && -n ${OG_CMD_TAIL:-} ]] && fail_tail=$OG_CMD_TAIL
                fi
            done
            for name in "${miss_opt[@]-}"; do
                [[ -n $name ]] || continue
                dep_satisfied "$name" && continue
                if ! pkg_install_one "$name"; then
                    bad_opt+=("$name"); [[ -z $fail_tail && -n ${OG_CMD_TAIL:-} ]] && fail_tail=$OG_CMD_TAIL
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

    # 最后用「命令是否存在」复核一遍：包装上了但二进制没落到 PATH 的情况也拦一下。
    # 预演不该因为「还没装的工具」中止：dry-run 不执行安装，缺什么就如实提示。
    local c
    for c in curl tar; do
        if ! command -v "$c" >/dev/null 2>&1; then
            if [[ $DRY_RUN -eq 1 ]]; then
                log_warn "[dry-run] 缺少必需命令 $c：实装时会由依赖安装补齐"
            else
                die "缺少必需命令：$c（请先安装或检查 PATH）"
            fi
        fi
    done
    if (( need_build == 1 )); then
        for c in make gcc; do
            if ! command -v "$c" >/dev/null 2>&1; then
                if [[ $DRY_RUN -eq 1 ]]; then
                    log_warn "[dry-run] 缺少编译命令 $c：实装时会安装 build 依赖"
                else
                    die "缺少编译 Nginx 所需的命令：$c（请先安装或检查 PATH）"
                fi
            fi
        done
    fi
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

check_prerequisites() {
    # 阶段 0（只读体检）已在启动阶段完成；这里只做「确认清单之后」才允许的动作：
    # 解析镜像档位、按需改写系统源、安装编译依赖。发行版/架构/权限/端口/已有软件
    # 等判定不再重复一遍，避免用户在两个不同环节看到同样的告警。
    log_step "清单已确认：准备依赖（阶段 0 的只读体检已通过）"
    if [[ ${OG_PRECHECK_DONE:-0} -ne 1 ]] && declare -F preflight_check >/dev/null 2>&1; then
        preflight_check quiet
    fi
    if (( EUID != 0 )); then
        if [[ ${OG_ALLOW_READONLY_CHECK:-0} -ne 1 ]]; then
            die "需要 root 权限：sudo bash $OG_ROOT/oneghost <动作> [选项]（备份、systemd、软件源操作需要 root）"
        fi
        OG_READONLY_CHECK=1
    fi
    detect_os
    # check 动作与「非 root 只读检查」都不允许改系统源或装依赖
    if [[ ${OG_READONLY_CHECK:-0} -eq 1 ]]; then
        log_warn '只读前提检查：跳过软件源改写与依赖安装'
        log_info "只读前提检查完成（$OS_ID $OS_VERSION_ID / ${PKG_MGR:-}）"
        return 0
    fi
    # 非安装动作：只确认依赖在场，绝不因为「缺个 tar / curl」就替用户装包，
    # 也不改写软件源（用户可能只是想备份 / 续期 / 重建 vhost）。
    if [[ ${OG_DEPS_CHECK_ONLY:-0} -eq 1 ]]; then
        if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
            HAS_SYSTEMD=1
        else
            HAS_SYSTEMD=0
            log_warn '未检测到运行中的 systemd（容器？）：降级为 service 启动 + @reboot cron'
        fi
        # 仍然加载镜像 URL 表（https / renew 下载 acme.sh 需要），但不做 auto 探测、
        # 不持久化档位：临时按只读方式初始化，避免非安装动作写状态目录。
        local _ro_save=${OG_READONLY_RUN:-0}
        OG_READONLY_RUN=1
        declare -F mirror_init >/dev/null 2>&1 && mirror_init
        OG_READONLY_RUN=$_ro_save
        ws_check_base_deps_present || die '依赖检查未通过：本次未安装任何包、未修改软件源'
        log_info "依赖存在性检查通过（$OS_ID $OS_VERSION_ID / ${PKG_MGR:-}，未安装任何包）"
        return 0
    fi
    # 解析镜像档位（含 auto 探测与持久化）；默认 off 时不做任何额外网络请求
    mirror_init
    # 只有安装流程才允许改写系统软件源；check/status/vhost/https 均为只读
    if [[ ${OG_APPLY_MIRROR:-0} -eq 1 ]]; then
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
    dest="$OG_BACKUP_DIR/$rel"
    mkdir -p "$(dirname "$dest")" || die "无法创建备份目录 $(dirname "$dest")"
    cp -a -- "$p" "$dest" || die "备份失败：$p"
    # 同一次运行里同一原始路径可能被备份多次（回滚点、重跑同一阶段）。
    # 直接追加会让 MANIFEST 累积重复行，restore 时同一路径被反复覆盖。
    # 也不能用 grep 重写整个文件去重：MANIFEST 随条目增长，恢复阶段变成 O(n²)。
    # 改为先记进内存去重集合，落盘由 ws_manifest_flush 统一负责。
    _ws_manifest_add "$p" "$dest"
    log_info "已备份：$p → $dest"
    printf '%s' "$dest"
}

# MANIFEST 条目按「原始路径」去重：同一路径只保留最后一次备份副本。
# 用关联数组而不是每次重写文件，保证大面积配置备份（数百条）仍是 O(n)。
_ws_manifest_add() {
    local orig=$1 dest=$2
    [[ -n ${OG_BACKUP_DIR:-} ]] || return 0
    declare -gA _WS_MANIFEST_SEEN 2>/dev/null || true
    _WS_MANIFEST_SEEN["$orig"]=$dest
    _WS_MANIFEST_DIRTY=1
    return 0
}

# 把内存里的条目按「最后写入者胜出」落盘，保留文件原有的注释头。
# 幂等：重复调用只在有改动时写一次；没有备份目录（含 dry-run）时静默跳过。
ws_manifest_flush() {
    [[ -n ${OG_BACKUP_DIR:-} && -n ${_WS_MANIFEST_DIRTY:-} ]] || return 0
    local f="$OG_BACKUP_DIR/MANIFEST.txt" tmp orig
    [[ -d $OG_BACKUP_DIR ]] || return 0
    tmp=$(mktemp) || return 0
    # 注释头继承现有文件；文件还没建过时给一份默认头（与 ws_prepare_runtime_dirs 一致）。
    if [[ -f $f ]]; then
        grep '^#' -- "$f" >"$tmp" 2>/dev/null || :
    fi
    if [[ ! -s $tmp ]]; then
        printf '# OneGhost 备份清单  %s\n' "$(date -Iseconds)" >"$tmp"
        printf '# 原始路径\t->\t备份路径\n' >>"$tmp"
    fi
    # 关联数组的键顺序不保证稳定：排序换来可复现的 MANIFEST，便于比对两份备份。
    for orig in $(printf '%s\n' "${!_WS_MANIFEST_SEEN[@]}" | LC_ALL=C sort); do
        printf '%s\t->\t%s\n' "$orig" "${_WS_MANIFEST_SEEN[$orig]}" >>"$tmp"
    done
    if mv -f -- "$tmp" "$f" 2>/dev/null; then
        chmod 600 -- "$f" 2>/dev/null || true
        _WS_MANIFEST_DIRTY=0
    else
        rm -f -- "$tmp" 2>/dev/null || true
        log_warn "备份清单写入失败：$f（回滚时可能缺少条目）"
    fi
    return 0
}

# render_tpl <模板> <输出> KEY=VALUE ...
# 占位符用 {{KEY}}，不会误伤 nginx/php 配置里大量的 $变量。
render_tpl() {
    local tpl=$1 out=$2; shift 2
    [[ -f $tpl ]] || die "模板不存在：$tpl"
    local dir tmp kv key val esc left
    dir=$(dirname -- "$out")
    [[ -d $dir ]] || die "渲染目标目录不存在：$dir"
    # 临时文件必须与目标同目录，才能保证 mv 是同文件系统内的原子替换；
    # 用 mktemp 而不是可预测的 .tmp.$$，避免预创建 / 符号链接竞态。
    tmp=$(mktemp "${out}.tmp.XXXXXX") || die "无法创建渲染临时文件：${out}.tmp.XXXXXX"
    cp -f -- "$tpl" "$tmp" || { rm -f -- "$tmp"; die "无法读取模板：$tpl"; }
    chmod 0644 "$tmp" 2>/dev/null || true
    for kv in "$@"; do
        key=${kv%%=*}; val=${kv#*=}
        # sed 的替换语法无法安全承载裸换行 / 回车：值里带换行会注入额外配置行。
        case $val in
            *$'\n'*|*$'\r'*)
                rm -f -- "$tmp"
                die "模板变量 ${key} 含换行或回车，拒绝渲染：$tpl" ;;
        esac
        esc=$(printf '%s' "$val" | sed -e 's/[\\/&|]/\\&/g')
        sed -i "s|{{${key}}}|${esc}|g" "$tmp" \
            || { rm -f -- "$tmp"; die "渲染模板失败：$tpl ($key)"; }
    done
    left=$(grep -oE '\{\{[A-Za-z0-9_]+\}\}' "$tmp" 2>/dev/null | sort -u | tr '\n' ' ')
    [[ -n $left ]] && log_warn "模板 $tpl 仍有未替换占位符：$left"
    mv -f -- "$tmp" "$out" || { rm -f -- "$tmp"; die "无法写入渲染结果：$out"; }
    log_debug "渲染模板：$(basename "$tpl") → $out"
}

# 托管标记只认文件首行（可带 # / ; 注释前缀）。正文里出现同样的字符串
# （例如用户配置中的说明文字）不能被当成「本脚本可覆盖」的依据。
ws_is_managed_file() {
    local f=${1:-} mark=${MANAGED_MARKER:-Managed by oneghost} first
    [[ -f $f && ! -L $f ]] || return 1
    IFS= read -r first <"$f" 2>/dev/null || [[ -n ${first:-} ]] || return 1
    case $first in
        "$mark"*|"# $mark"*|"; $mark"*) return 0 ;;
    esac
    return 1
}

# systemd 单元里的 ExecStart 参数：双引号包裹，转义反斜杠 / 双引号，并把
# systemd 的 % 说明符与 $ 环境变量展开写成字面量。路径里有空格也不会被拆开。
ws_systemd_quote() {
    local s=${1-}
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//%/%%}
    s=${s//\$/\$\$}
    printf '"%s"' "$s"
}

# POSIX shell 单引号转义（cron / bash -c 使用）：内部的 ' 写成 '\''。
ws_sh_single_quote() {
    local s=${1-}
    s=${s//\'/\'\\\'\'}
    printf "'%s'" "$s"
}

# cron 命令字段：先做 shell 单引号转义，再把 % 转义成 \%（cron 会把裸 % 当换行）。
ws_cron_quote() {
    local s
    s=$(ws_sh_single_quote "${1-}")
    s=${s//%/\\%}
    printf '%s' "$s"
}

# OnCalendar / RandomizedDelaySec 只接受安全字符，拒绝换行、分号、$、引号等
# 可能破坏单元文件或注入额外指令的内容。
ws_valid_oncalendar() {
    local v=${1-}
    [[ -n $v && ${#v} -le 128 ]] || return 1
    [[ $v =~ ^[A-Za-z0-9*:.,_/~+-]+([[:space:]]+[A-Za-z0-9*:.,_/~+-]+)*$ ]]
}

ws_valid_timespan() {
    local v=${1-}
    [[ -n $v && ${#v} -le 64 ]] || return 1
    [[ $v =~ ^[0-9]+(us|ms|s|m|h|d|w|M|y)?([[:space:]]+[0-9]+(us|ms|s|m|h|d|w|M|y)?)*$ ]]
}

mark_changed() {
    OG_CHANGED_DST+=("$1")
    OG_CHANGED_BAK+=("$2")
}

# 只回滚「本次阶段」写入的文件（从下标 start 起），不影响更早完成的组件
rollback_since() {
    local start=${1:-0} i dst bak reload=0
    (( start < 0 )) && start=0
    ((${#OG_CHANGED_DST[@]} == 0 || start >= ${#OG_CHANGED_DST[@]})) && return 0
    log_warn "回滚本阶段写入的 $((${#OG_CHANGED_DST[@]} - start)) 个文件"
    for ((i=${#OG_CHANGED_DST[@]}-1; i>=start; i--)); do
        dst=${OG_CHANGED_DST[$i]}; bak=${OG_CHANGED_BAK[$i]}
        case $dst in /etc/systemd/system/*) reload=1 ;; esac
        if [[ -n $bak ]]; then
            if [[ -e $bak ]]; then
                if cp -a -- "$bak" "$dst"; then
                    log_info "已还原：$dst"
                else
                    log_error "还原失败：$dst（备份：$bak）"
                fi
            else
                # 备份记录存在但文件丢了（磁盘清理 / 手工删除）：不能把当前文件当新建文件删掉。
                log_error "备份缺失，保留当前文件：$dst（应存在的备份：$bak）"
            fi
        elif [[ -e $dst ]]; then
            rm -f -- "$dst" && log_info "已移除本次新建：$dst"
        fi
    done
    # 单元文件被还原后必须让 systemd 重新读取，否则内存里仍是回滚前的那份
    if (( reload == 1 )) && command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload >>"${OG_LOG:-/dev/null}" 2>&1 || true
        log_info '已重新加载 systemd 单元（回滚后）'
    fi
    if (( start == 0 )); then
        OG_CHANGED_DST=(); OG_CHANGED_BAK=()
    else
        local newdst=() newbak=()
        for ((i=0; i<start; i++)); do
            newdst+=("${OG_CHANGED_DST[$i]}")
            newbak+=("${OG_CHANGED_BAK[$i]}")
        done
        OG_CHANGED_DST=("${newdst[@]}")
        OG_CHANGED_BAK=("${newbak[@]}")
    fi
}
rollback() { rollback_since 0; }

# safe_install <生成好的文件> <目标路径> [权限]
# 已存在且带托管标记 → 内容相同则跳过，否则备份后更新
# 已存在但无标记     → 用户配置，默认绝不覆盖，只留 .oneghost.dist 供对比

# 原子写入：临时文件放在目标目录内，install 后核对权限，再用 mv 原子替换。
# 目标本身是符号链接时调用方必须先拒绝，否则 mv 会替换链接而不是链接指向。
ws_install_file_atomic() {
    local src=$1 dst=$2 mode=${3:-0644} dir tmp got want
    dir=$(dirname -- "$dst")
    tmp=$(mktemp "${dst}.tmp.XXXXXX") || {
        log_error "无法创建临时文件：${dst}.tmp.XXXXXX"
        return 1
    }
    if ! install -m "$mode" -- "$src" "$tmp" 2>>"${OG_LOG:-/dev/null}"; then
        rm -f -- "$tmp"
        log_error "写入临时文件失败：$tmp"
        return 1
    fi
    got=$(stat -c '%a' -- "$tmp" 2>/dev/null || printf '')
    want=$(printf '%o' "$((8#${mode:-644}))" 2>/dev/null || printf '%s' "${mode#0}")
    if [[ -z $got || $got != "$want" ]]; then
        rm -f -- "$tmp"
        log_error "临时文件权限不符合预期：$tmp（期望 $want，实际 ${got:-未知}）"
        return 1
    fi
    if ! mv -f -- "$tmp" "$dst"; then
        rm -f -- "$tmp"
        log_error "原子替换失败：$dst"
        return 1
    fi
    return 0
}

safe_install() {
    local src=$1 dst=$2 mode=${3:-0644} bak dir
    SAFE_INSTALL_RESULT=''
    [[ -f $src ]] || die "待安装的配置不存在：$src"
    [[ -n $dst ]] || die '待安装的配置目标为空'
    # dry-run 判定必须在 mkdir 之前：否则「预演」本身就在建目录
    [[ $DRY_RUN -eq 1 ]] && {
        SAFE_INSTALL_RESULT=dry-run
        log_info "[dry-run] 将写入配置：$dst"
        return 0
    }
    [[ -L $dst ]] && die "拒绝写入符号链接目标：$dst（请先删除链接并确认真实路径）"
    dir=$(dirname -- "$dst")
    mkdir -p "$dir" || die "无法创建目录 $dir"

    if [[ -e $dst || -L $dst ]]; then
        if ws_is_managed_file "$dst"; then
            if cmp -s "$src" "$dst"; then
                SAFE_INSTALL_RESULT=unchanged
                log_info "配置无变化，跳过：$dst"
                return 0
            fi
            bak=$(backup_path "$dst") || die "备份失败，拒绝覆盖：$dst"
            ws_install_file_atomic "$src" "$dst" "$mode" || die "写入失败：$dst"
            mark_changed "$dst" "$bak"
            SAFE_INSTALL_RESULT=written
            log_info "已更新（脚本托管）：$dst"
        else
            bak=$(backup_path "$dst") || die "备份失败，拒绝覆盖：$dst"
            if [[ $FORCE -eq 1 ]]; then
                ws_install_file_atomic "$src" "$dst" "$mode" || die "写入失败：$dst"
                mark_changed "$dst" "$bak"
                SAFE_INSTALL_RESULT=written
                log_warn "--force 已覆盖用户配置（原文件在备份目录）：$dst"
            else
                ws_install_file_atomic "$src" "${dst}.oneghost.dist" "$mode" \
                    || die "写入失败：${dst}.oneghost.dist"
                SAFE_INSTALL_RESULT=skipped
                log_warn "检测到用户自定义配置，未覆盖：$dst"
                log_warn "新版参考模板已放在 ${dst}.oneghost.dist；确认后可手工合并或加 --force"
                # 明确告知调用方「目标文件没有落盘」：仓库公钥 / repo 文件落到
                # .dist 时绝不能继续 rpm --import 或假装配置已生效。
                return 3
            fi
        fi
    else
        ws_install_file_atomic "$src" "$dst" "$mode" || die "写入失败：$dst"
        mark_changed "$dst" ""
        SAFE_INSTALL_RESULT=written
        log_info "已生成：$dst"
    fi
    # 新增/更新软件源后必须让下一次 apt 操作重新 refresh 索引（见 apt_update_once 注释）
    case $dst in
        /etc/apt/sources.list|/etc/apt/sources.list.d/*) APT_UPDATED=0 ;;
    esac
}

# 日志保留天数：auto = 各组默认（脚本/任务 30 天、PHP-FPM 与 DB 慢日志 8 周）。
# 显式正整数统一覆盖；模板同时写 rotate（份数）与 maxage（按天硬删）——只写
# rotate 时，若 logrotate 没按天跑，「保留 90 份」并不等于「保留 90 天」。
_log_keep_days() {  # <默认天数> <配置值> <配置名>
    local def=$1 v=${2:-auto} name=${3:-LOG_KEEP_DAYS}
    case $v in
        ''|auto) printf '%s' "$def"; return 0 ;;
    esac
    if [[ $v =~ ^[0-9]+$ ]] && (( 10#$v >= 1 )); then
        printf '%s' "$((10#$v))"
        return 0
    fi
    log_warn "$name=$v 非法（auto 或正整数天数），按默认 ${def} 天"
    printf '%s' "$def"
}

# 脚本日志 / 托管任务日志 / PHP-FPM pool 日志 / 数据库慢日志统一轮转；
# 只写一个 oneghost-core 文件，避免各组件安装时互相覆盖。
ws_logrotate_install() {
    local tmp db_user=mysql db_group=mysql
    local slow=${DB_SLOW_LOG_FILE:-/var/log/oneghost/db-slow.log}
    local logdir=${LOG_DIR:-/var/log/oneghost}
    local keep_script keep_weekly rotate_weekly
    # 发行版规则目录可覆盖（离线测试用；生产默认 /etc/logrotate.d）。
    local lr_distro=${LOG_ROTATE_DISTRO_DIR:-/etc/logrotate.d}
    [[ ${DRY_RUN:-0} -eq 1 ]] && { log_info '[dry-run] 将写入日志轮转规则：/etc/logrotate.d/oneghost-core'; return 0; }
    id -u "$db_user" >/dev/null 2>&1 || { db_user=root; db_group=root; }
    keep_script=$(_log_keep_days 30 "${LOG_KEEP_DAYS:-auto}" LOG_KEEP_DAYS)
    keep_weekly=$(_log_keep_days 56 "${LOG_KEEP_DAYS:-auto}" LOG_KEEP_DAYS)
    rotate_weekly=$(( (keep_weekly + 6) / 7 ))
    if (( rotate_weekly < 1 )); then rotate_weekly=1; fi
    tmp=$(mktemp) || return 1
    render_tpl "$OG_TPL_DIR/oneghost-logrotate.tpl" "$tmp" \
        "LOG_DIR=$logdir" \
        "RUN_USER=${RUN_USER:-www}" \
        "RUN_GROUP=${RUN_GROUP:-www}" \
        "DB_SLOW_LOG_FILE=$slow" \
        "DB_RUN_USER=$db_user" \
        "DB_RUN_GROUP=$db_group" \
        "LOG_ROTATE_SCRIPT=$keep_script" \
        "LOG_MAXAGE_SCRIPT=$keep_script" \
        "LOG_ROTATE_WEEKLY=$rotate_weekly" \
        "LOG_MAXAGE_WEEKLY=$keep_weekly"
    safe_install "$tmp" /etc/logrotate.d/oneghost-core 0644
    rm -f "$tmp"
    # PHP-FPM 站点日志的轮转拆成独立文件：RHEL 系 php-fpm 包自带
    # /etc/logrotate.d/php-fpm（同样覆盖 /var/log/php-fpm/*log），规则重叠会
    # duplicate log entry，logrotate 整体报错、一份都不执行。Debian 的
    # php<ver>-fpm 规则只管 /var/log/php<ver>-fpm.log，与我们的站点日志不重叠。
    # 只检查普通文件并限时：/etc/logrotate.d 下若混入 FIFO / 设备节点，
    # 裸 grep 会永久阻塞，refresh 看起来就像卡死。
    local php_rule=0 f grc
    compgen -G "$lr_distro/php*" >/dev/null 2>&1 && \
        log_info '检查发行版 PHP-FPM 轮转规则（最多 5 秒）'
    for f in "$lr_distro"/php*; do
        [[ -f $f ]] || continue
        if command -v timeout >/dev/null 2>&1; then
            timeout 5 grep -q '/var/log/php-fpm' "$f" 2>/dev/null
            grc=$?
            if (( grc == 0 )); then php_rule=1; break; fi
            if (( grc == 124 )); then
                # FIFO / 挂起文件系统：不能继续写 oneghost-php-fpm，避免与
                # 发行版规则重复；记录告警后按“已有规则”处理。
                log_warn "检查 $f 超时，跳过 oneghost-php-fpm 写入以避免规则重复"
                php_rule=1; break
            fi
        else
            grep -q '/var/log/php-fpm' "$f" 2>/dev/null && { php_rule=1; break; }
        fi
    done
    if (( php_rule == 0 )); then
        tmp=$(mktemp) || return 1
        render_tpl "$OG_TPL_DIR/oneghost-logrotate-php.tpl" "$tmp" \
            "RUN_USER=${RUN_USER:-www}" \
            "RUN_GROUP=${RUN_GROUP:-www}" \
            "LOG_ROTATE_WEEKLY=$rotate_weekly" \
            "LOG_MAXAGE_WEEKLY=$keep_weekly"
        safe_install "$tmp" /etc/logrotate.d/oneghost-php-fpm 0644
        rm -f "$tmp"
    else
        log_info '发行版已自带覆盖 /var/log/php-fpm 的轮转规则，跳过 oneghost-php-fpm'
    fi
    # 规则写进去不等于会执行：精简镜像 / 容器里经常没有 logrotate 包。
    if ! command -v logrotate >/dev/null 2>&1; then
        log_warn '未安装 logrotate：轮转规则已写入，但不会执行（日志会无限增长）；请安装 logrotate 后重跑'
    fi
}

state_key() { local k=${1//[^A-Za-z0-9_.-]/_}; printf '%s' "$k"; }
state_set() {
    local f
    if ! mkdir -p "$STATE_DIR/state" 2>/dev/null; then
        log_warn "无法创建状态目录：$STATE_DIR/state（状态未记录：$1）"
        return 1
    fi
    f="$STATE_DIR/state/$(state_key "$1")"
    if ! printf '%s\n' "${2:-$(date -Iseconds)}" > "$f" 2>/dev/null; then
        log_warn "无法写入状态文件：$f"
        return 1
    fi
    return 0
}
state_get() { local f="$STATE_DIR/state/$(state_key "$1")"; [[ -f $f ]] && cat "$f" || printf ''; }
state_has() { [[ -f "$STATE_DIR/state/$(state_key "$1")" ]]; }

# 站点根目录护栏：--root / --domain 在动系统之前先拦「明显危险」的路径。
# 站点目录会被 mkdir -p + chown -R，指到 /etc 或 / 这类位置后果不可逆。
# 第三参数 / OG_ALLOW_OUTSIDE_WEBROOT=1 必须由 --allow-outside-webroot 显式开启，
# 才允许站点目录落在 WEB_ROOT_BASE 之外。
ws_guard_site_root() {
    local p=${1:-} base=${2:-} allow_outside=${3:-${OG_ALLOW_OUTSIDE_WEBROOT:-0}} segs
    [[ -n $p ]] || return 0
    case $p in
        /*) : ;;
        *) log_error "站点根目录必须是绝对路径：$p"; return 1 ;;
    esac
    [[ $p != *[[:space:]]* ]] || { log_error "站点根目录不能包含空白字符：$p"; return 1; }
    case $p in
        *'/../'*|*/..|*'/./'*|*/.|*//*) log_error "站点根目录不能包含 . / .. / 连续斜杠：$p"; return 1 ;;
    esac
    case $p in
        /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var)
            log_error "拒绝把系统目录当作站点根目录：$p"; return 1 ;;
        /etc/*|/usr/*|/bin/*|/sbin/*|/boot/*|/dev/*|/proc/*|/sys/*|/lib/*|/lib64/*|/var/lib/*|/var/log/*|/var/cache/*|/var/backups/*)
            log_error "拒绝在系统目录下创建站点：$p（请用 /data/wwwroot、/var/www 这类专用目录）"; return 1 ;;
    esac
    p=${p%/}
    base=${base%/}
    if [[ -n $base && $p == "$base" ]]; then
        log_error "站点根目录不能等于站点根目录基址（$base）：请用 $base/<域名>"; return 1
    fi
    if [[ -n $base && $p != "$base"/* ]]; then
        if [[ $allow_outside == 1 ]]; then
            log_warn "站点根目录在 WEB_ROOT_BASE（$base）之外，已由 --allow-outside-webroot 显式放行：$p"
        else
            log_error "站点根目录不在 WEB_ROOT_BASE（$base）下：$p"
            log_error '如确需使用外部目录，请显式加 --allow-outside-webroot'
            return 1
        fi
    fi
    # 基址之外（或未配置基址时）要求层级足够深，避免 /data 这类宽目录被递归 chown。
    if [[ -z $base || $p != "$base"/* ]]; then
        segs=$(printf '%s' "${p#/}" | awk -F/ '{print NF}')
        if [[ ${segs:-0} =~ ^[0-9]+$ ]] && (( segs < 3 )); then
            log_error "站点根目录层级过浅（$p）：拒绝递归 chown / 写入，请指定更具体的目录"; return 1
        fi
    fi
    return 0
}

# ACME_WEBROOT 会参与 chown -R：只允许明确的站点目录根（本身或其子目录），
# 拒绝 /etc、/var、/usr/local 这类系统目录及其子目录，避免把系统文件交给
# Web 运行用户。返回 0 = 可信；1 = 拒绝（原因已写入日志）。
ws_guard_acme_webroot() {
    local p=${1:-} p2
    [[ -n $p ]] || { log_error 'ACME_WEBROOT 为空：拒绝递归 chown'; return 1; }
    case $p in
        /*) : ;;
        *) log_error "ACME_WEBROOT 必须是绝对路径：$p"; return 1 ;;
    esac
    [[ $p != *[[:space:]]* ]] || { log_error "ACME_WEBROOT 不能包含空白字符：$p"; return 1; }
    case $p in
        *'/../'*|*/..|*'/./'*|*/.|*//*) log_error "ACME_WEBROOT 不能包含 . / .. / 连续斜杠：$p"; return 1 ;;
    esac
    p2=${p%/}
    # 白名单是字符串匹配，符号链接能绕过它（/var/www -> /etc 会一路通过），
    # 所以还要把已存在的部分解析成真实路径后再判一次。
    local real
    real=$(realpath -m -- "$p2" 2>/dev/null) || real=''
    if [[ -n $real && $real != "$p2" ]]; then
        case $real in
            /data/wwwroot|/data/wwwroot/*|/var/www|/var/www/*|\
            /usr/share/nginx/html|/usr/share/nginx/html/*|\
            /www/wwwroot|/www/wwwroot/*|/srv/www|/srv/www/*) ;;
            *)
                log_error "ACME_WEBROOT 解析后指向白名单之外：$p → $real"
                log_error '符号链接可能把验证目录指到 /etc 等系统目录，拒绝'
                return 1 ;;
        esac
    fi
    case $p2 in
        /data/wwwroot|/data/wwwroot/*|/var/www|/var/www/*|\
        /usr/share/nginx/html|/usr/share/nginx/html/*|\
        /www/wwwroot|/www/wwwroot/*|/srv/www|/srv/www/*)
            return 0 ;;
    esac
    log_error "ACME_WEBROOT 不在允许的站点目录白名单内：$p"
    log_error '允许的根目录：/data/wwwroot、/var/www、/usr/share/nginx/html、/www/wwwroot、/srv/www（及其子目录）'
    log_error '拒绝 /etc、/var、/usr/local 等系统目录：递归 chown 会把系统文件交给 Web 用户'
    return 1
}

# Redis / 日志等运行目录要参与 chown / 创建。先把路径规范化，再按专用白名单判断；
# 绝不允许把 /var/lib、/var/log、/etc 这类父目录当成「服务数据目录」。
ws_guard_redis_data_dir() {
    local p=${1:-} real
    [[ -n $p ]] || { log_error 'Redis 数据目录为空：拒绝 chown'; return 1; }
    case $p in
        /*) : ;;
        *) log_error "Redis 数据目录必须是绝对路径：$p"; return 1 ;;
    esac
    [[ $p != *[[:space:]]* ]] || { log_error "Redis 数据目录不能包含空白字符：$p"; return 1; }
    real=$(realpath -m -- "$p" 2>/dev/null) || real=$p
    case $real in
        /var/lib/redis|/var/lib/redis/*|/var/lib/redis-*|\
        /var/lib/valkey|/var/lib/valkey/*)
            printf '%s' "$real"; return 0 ;;
    esac
    log_error "Redis 数据目录不在白名单内：$p（允许 /var/lib/redis*、/var/lib/valkey*）"
    return 1
}

# 数据库慢日志只允许落在 /var/log/oneghost/ 下的叶子文件；父目录不参与 chown。
ws_guard_oneghost_log_file() {
    local p=${1:-} real ld rl
    [[ -n $p ]] || { log_error '慢日志路径为空'; return 1; }
    case $p in
        /*) : ;;
        *) log_error "慢日志路径必须是绝对路径：$p"; return 1 ;;
    esac
    [[ $p != *[[:space:]]* ]] || { log_error "慢日志路径不能包含空白字符：$p"; return 1; }
    real=$(realpath -m -- "$p" 2>/dev/null) || real=$p
    case $real in
        /var/log/oneghost/*) : ;;
        *)
            # 允许配置的 LOG_DIR 下的日志文件，但 LOG_DIR 本身不能是宽系统目录。
            ld=${LOG_DIR:-}
            if [[ -n $ld ]]; then
                rl=$(realpath -m -- "$ld" 2>/dev/null) || rl=$ld
                case $rl in
                    /|/etc|/var|/usr|/home|/root|/tmp|/bin|/sbin|/lib|/lib64|/boot|/dev|/proc|/sys) ;;
                    *) [[ $real == "$rl"/* ]] && { printf '%s' "$real"; return 0; } ;;
                esac
            fi
            log_error "慢日志路径不在白名单内：$p（只允许 /var/log/oneghost/ 或 LOG_DIR 下的文件）"
            return 1 ;;
    esac
    [[ ! -L $p ]] || { log_error "拒绝把符号链接当慢日志文件：$p"; return 1; }
    printf '%s' "$real"
}

# 证书目录：要求 SSL_DIR 非空，子目录必须规范化后仍严格位于 SSL_DIR 之下；
# 拒绝把 /etc、/var 这类宽目录当证书根，也拒绝证书子目录本身是符号链接。
ws_guard_ssl_cert_dir() {
    local base=${1:-} dir=${2:-} rb rd
    [[ -n $base && -n $dir ]] || { log_error 'SSL_DIR 或证书子目录为空：拒绝推导证书路径'; return 1; }
    case $base in
        /*) : ;;
        *) log_error "SSL_DIR 必须是绝对路径：$base"; return 1 ;;
    esac
    case $dir in
        /*) : ;;
        *) log_error "证书目录必须是绝对路径：$dir"; return 1 ;;
    esac
    rb=$(realpath -m -- "$base" 2>/dev/null) || rb=$base
    rd=$(realpath -m -- "$dir" 2>/dev/null) || rd=$dir
    case $rb in
        /|/etc|/var|/usr|/home|/root|/tmp|/bin|/sbin|/lib|/lib64|/boot|/dev|/proc|/sys)
            log_error "SSL_DIR 不能是系统宽目录：$base"; return 1 ;;
    esac
    [[ $rd == "$rb"/* ]] || { log_error "证书目录越出 SSL_DIR：$dir（SSL_DIR=$base）"; return 1; }
    [[ ! -L $dir ]] || { log_error "拒绝把符号链接当证书目录：$dir"; return 1; }
    printf '%s' "$rd"
}

# ---------------------------------------------------------------------------
# 服务 / nginx 校验
# ---------------------------------------------------------------------------
ws_service_active() {
    local unit=$1
    has_systemd && { ws_systemctl_probe is-active --quiet "$unit" 2>/dev/null; return $?; }
    case $unit in
        nginx) [[ -f /run/nginx.pid ]] ;;
        *)     service "$unit" status >/dev/null 2>&1 ;;
    esac
}

service_ctl() {
    local action=$1 unit=$2
    if [[ $action == "enable-now" ]]; then
        if has_systemd; then
            run systemctl daemon-reload
            run systemctl enable "$unit"
            if ws_systemctl_probe is-active --quiet "$unit"; then
                run_nofail systemctl restart "$unit" || return 1
            else
                run_nofail systemctl start "$unit" || return 1
            fi
        else
            run_nofail service "$unit" start || log_warn "非 systemd 环境，请自行配置 $unit 开机自启"
        fi
        return 0
    fi
    # 配置已通过 -t 校验后使用：已运行则 reload 平滑加载，未运行才 start。
    # 建站等增量变更不应 restart，否则会打断同版本的所有 PHP 站点请求。
    if [[ $action == "enable-reload" ]]; then
        if has_systemd; then
            run systemctl daemon-reload
            run systemctl enable "$unit"
            if ws_systemctl_probe is-active --quiet "$unit"; then
                run_nofail systemctl reload "$unit" || return 1
            else
                run_nofail systemctl start "$unit" || return 1
            fi
        else
            run_nofail service "$unit" reload || run_nofail service "$unit" start \
                || log_warn "非 systemd 环境，请自行配置 $unit 开机自启"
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
        # 失败计数 / start-limit 命中时 systemctl 会直接拒绝启动，看起来像“没有原因”。
        run_nofail systemctl reset-failed "$unit" || true
        run_nofail systemctl enable "$unit" || log_warn "设置开机自启失败：$unit（服务仍会尝试启动）"
        if ws_systemctl_probe is-active --quiet "$unit"; then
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
    [[ -n ${OG_LOG:-} ]] && printf '%s\n' "$out" >>"$OG_LOG" 2>/dev/null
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
    local pidf=${NGINX_PID_FILE:-/run/nginx.pid} pid=''
    if has_systemd && ws_systemctl_probe is-active --quiet nginx 2>/dev/null; then
        systemctl reload nginx >>"$OG_LOG" 2>&1
    elif [[ -e $pidf ]]; then
        pid=$(cat "$pidf" 2>/dev/null || true)
        # systemd 停服后可能留下空 PID 文件；空值直接 kill 会报
        # "kill: '': not a pid"，把一次正常的配置写入误判成 reload 失败。
        if [[ $pid =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
            kill -HUP "$pid" >>"$OG_LOG" 2>&1
        else
            log_warn "nginx 未在运行（PID 文件为空或进程不存在），跳过 reload"
            return 0
        fi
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
    # 服务已停止时 systemctl reload 必然失败；配置已经校验通过，直接按新配置启动，
    # 否则站点已经写入却因为「没在运行」被回滚（2026-12-11 线上实测）。
    if has_systemd && ! ws_systemctl_probe is-active --quiet nginx 2>/dev/null; then
        if service_start_soft nginx; then
            log_info "nginx 未在运行，已按新配置启动"
            return 0
        fi
        log_error "nginx 未在运行，按新配置启动失败"
        return 1
    fi
    nginx_reload || { log_error "nginx reload 失败"; return 1; }
    log_info "nginx 配置校验通过并已 reload"
}

# ---------------------------------------------------------------------------
# 杂项
# ---------------------------------------------------------------------------
is_true() { case ${1:-} in 1|yes|YES|y|Y|true|TRUE|on|ON) return 0 ;; *) return 1 ;; esac; }
# 解包前校验 gzip tar：0=安全，1=含绝对路径 / .. 组件或危险成员类型，2=无法读取/损坏。
# 只允许普通文件与目录：符号链接、硬链接、设备、FIFO、socket 一律拒绝，避免
# 解包后借链接写到目标目录之外。不依赖 GNU tar 解包时的告警（可被环境变量关闭）。
ws_tar_validate() {
    local archive=${1:-} list types name line t
    [[ -n $archive && -f $archive && -r $archive ]] || return 2
    list=$(tar --list --gzip --file="$archive" 2>/dev/null) || return 2
    types=$(LC_ALL=C tar --list --verbose --gzip --file="$archive" 2>/dev/null) || return 2
    while IFS= read -r name; do
        while [[ $name == ./* ]]; do name=${name#./}; done
        [[ -z $name ]] && continue
        case $name in
            /*|..|../*|*/..|*/../*) return 1 ;;
        esac
    done <<< "$list"
    # 成员类型白名单：普通文件 / 目录 / 符号链接 / 硬链接。
    # 符号链接必须校验目标：Node.js 官方包用相对链接提供 bin/npm 等
    # （bin/npm -> ../lib/node_modules/npm/bin/npm-cli.js），一律拒绝会让
    # 正常安装包过不去；但绝对路径或逃出包根的链接仍要拒绝。
    #
    # 关键细节：成员名和链接目标都可能有空格，所以用 tab 分隔的字段而不是
    # 按空格切分——否则含空格的路径会被截断，校验形同虚设。
    local -a _fields
    while IFS= read -r line; do
        [[ -z $line ]] && continue
        # tar -tv 的输出形如：权限 属主/属组 大小 日期 时间 名称[ -> 目标]
        # 名称与目标之间是 " -> "；名称在日期时间之后。
        # _tar_member_type 必须 local：漏了会把这轮的值留在全局，干扰后续调用
        local _tar_member_type=${line:0:1} _tar_target=''
        case $_tar_member_type in
            -|d|h) ;;                       # 普通文件 / 目录 / 硬链接
            l)
                # 取 " -> " 之后的目标（目标自身可能含空格，按最后一个分隔符切）
                _tar_target=${line##* -> }
                if [[ $_tar_target == /* ]]; then
                    return 1                # 绝对路径链接：可指向包外任意位置
                fi
                ;;
            *) return 1 ;;                  # 设备文件 / FIFO / 未知类型：拒绝
        esac
    done <<< "$types"
    return 0
}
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
# Nginx 例外：源码包必须是完整补丁号（nginx-1.30.9.tar.gz），不要对它调用。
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
    # 严格匹配提示中的确认指令：只认完整的 y（大小写不敏感）。
    # 过去用 y*，输入 yes / yep / yolo 都会通过，与提示 [y/N] 不一致；
    # 删除类操作尤其不能因为多打几个字符就执行。
    [[ ${ans,,} == y ]]
}

# 建立本次运行的日志 / 备份 / 状态目录。交互向导会在阶段 1 里允许修改 LOG_DIR
# / BACKUP_ROOT 等路径，所以目录创建必须能在「确认清单之后」单独调用一次。
# dry-run 严格零系统写入：不建安装前缀 / 站点目录 / 备份目录 / 状态目录，
# 预演日志写到临时文件（仍然可查、可复制），避免「预演本身改机器」。
ws_prepare_runtime_dirs() {
    local d old_umask
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        OG_LOG=$(mktemp "${TMPDIR:-/tmp}/oneghost-dryrun.XXXXXX.log" 2>/dev/null) || OG_LOG=/dev/null
        OG_BACKUP_DIR=''
        log_info "dry-run：不创建日志 / 备份 / 状态目录（预演日志：$OG_LOG）"
        return 0
    fi
    # 先用 027 建目录（保守起点），再按内容敏感性逐个显式设置：
    #   备份 700 —— 含 dump、证书私钥、配置原文
    #   其余 755 —— 日志 / 状态 / 下载缓存都不含凭据，保持常规权限，
    #               便于运维和日志转发代理直接读取（见下方 chmod 处）
    old_umask=$(umask)
    umask 027
    for d in "$LOG_DIR" "$BACKUP_ROOT" "$STATE_DIR" "$SRC_CACHE_DIR"; do
        mkdir -p "$d" 2>/dev/null || log_warn "无法创建 $d（只读动作可忽略）"
    done
    OG_LOG="$LOG_DIR/oneghost-$(date +%Y%m%d).log"
    touch "$OG_LOG" 2>/dev/null || {
        OG_LOG="$OG_ROOT/.run/log/oneghost-$(date +%Y%m%d).log"
        mkdir -p "$OG_ROOT/.run/log" 2>/dev/null
        touch "$OG_LOG" 2>/dev/null || OG_LOG=/dev/null
    }
    # run 目录必须排他创建：同秒启动的两个进程共用 run-<时间戳> 会互相覆盖
    # MANIFEST 与备份副本。mktemp 带随机后缀，仍保持 run-* 命名供保留策略识别。
    if ! OG_BACKUP_DIR=$(mktemp -d "$BACKUP_ROOT/run-$OG_TIMESTAMP-XXXXXX" 2>/dev/null); then
        OG_BACKUP_DIR="$BACKUP_ROOT/run-$OG_TIMESTAMP-$$"
        mkdir "$OG_BACKUP_DIR" 2>/dev/null || log_warn '备份目录不可写，回滚能力受限'
    fi
    umask "$old_umask"
    # 权限口径（按「内容是否敏感」区分，而不是一刀切）：
    #   日志 755/644 —— 不含凭据（--set 的敏感键已脱敏），按常规日志权限即可，
    #                  便于运维 / 日志转发代理直接读取，不必 sudo
    #   状态 755     —— 只是「装过什么」的记录，无凭据
    #   备份 700     —— 会打包数据库 dump、证书私钥、配置原文，必须仅 root
    # 之前把日志也收紧到 750/640：既没有实际收益（内容不敏感），又让用户
    # 无法直接读日志、看不到为什么失败。真正的泄露点（--set 明文）已改为脱敏。
    chmod 755 "$LOG_DIR" "$STATE_DIR" "$SRC_CACHE_DIR" 2>/dev/null || true
    chmod 700 "$BACKUP_ROOT" "$OG_BACKUP_DIR" 2>/dev/null || true
    if [[ $OG_LOG != /dev/null ]]; then chmod 644 "$OG_LOG" 2>/dev/null || true; fi
    if [[ -d $OG_BACKUP_DIR && ! -f $OG_BACKUP_DIR/MANIFEST.txt ]]; then
        printf '# OneGhost 备份清单  %s\n' "$(date -Iseconds)" > "$OG_BACKUP_DIR/MANIFEST.txt"
        printf '# 原始路径\t备份路径\n' >> "$OG_BACKUP_DIR/MANIFEST.txt"
    fi
    log_info "日志：$OG_LOG   备份：$OG_BACKUP_DIR"
    return 0
}

# --set KEY=VALUE：命令行临时覆盖配置（优先级高于 versions.conf / runtimes.conf，
# 但不落盘）。只允许覆盖「配置文件里已定义过的变量」，避免拼错键名静默无效。
ws_apply_cli_sets() {
    local kv key val
    [[ ${OG_SET_KVS+x} ]] || return 0
    ((${#OG_SET_KVS[@]})) || return 0
    for kv in "${OG_SET_KVS[@]}"; do
        if [[ $kv != *=* ]]; then
            log_warn "--set 参数缺少 =：$kv（正确写法：--set KEY=VALUE）"
            continue
        fi
        key=${kv%%=*}; val=${kv#*=}
        if [[ ! $key =~ ^[A-Z][A-Z0-9_]*$ ]]; then
            log_warn "--set 键名不合法：$key（只允许大写字母、数字与下划线，且以字母开头）"
            continue
        fi
        if ! declare -p "$key" >/dev/null 2>&1; then
            log_warn "--set 未知配置键：$key（只能覆盖 versions.conf / mirrors.conf / runtimes.conf 等已定义变量）"
            continue
        fi
        # 白名单：必须是本次加载的配置文件里真正写过的键。否则 --set PATH=… / IFS=…
        # 这类内部变量也能被改，后续命令会莫名其妙失败。
        if [[ ${OG_LOADED_CONFIGS+x} ]] && ((${#OG_LOADED_CONFIGS[@]})) \
           && ! grep -hEq "^[[:space:]]*(export[[:space:]]+)?${key}=" "${OG_LOADED_CONFIGS[@]}" 2>/dev/null; then
            log_warn "--set $key 不是配置文件里定义的键，已忽略（配置文件：${OG_LOADED_CONFIGS[*]}）"
            continue
        fi
        if [[ $val == *$'\n'* || $val == *$'\r'* ]]; then
            log_warn "--set $key 的值不能包含换行符"
            continue
        fi
        printf -v "$key" '%s' "$val"
        OG_SET_KEYS+=("$key")
        # 敏感键的值不能进日志：日志会长期留存并被备份，明文密码留在里面
        # 等于把凭据抄了一份。原来靠「日志 640 only root」兜着，但那是隐藏
        # 而不是消除——root 之外的审计、备份、日志转发都会带出去。
        case ${key^^} in
            # webhook 地址里的 key 就是发送凭据、API/私钥同理：与 config_cmd
            # 的脱敏口径保持一致，否则 --set NOTIFY_WEBHOOK_URL=… 会把完整
            # URL（含 token）原样打进终端与 2>&1 的 tee 捕获里。
            *PASSWORD*|*PASSWD*|*SECRET*|*TOKEN*|*_KEY|*KEY_*|*CREDENTIAL*|*WEBHOOK_URL*|*API_KEY*|*PRIVATE_KEY*)
                log_info "--set 覆盖：$key=（已隐藏，${#val} 字符）（仅本次运行生效）" ;;
            *)
                log_info "--set 覆盖：$key=$val（仅本次运行生效）" ;;
        esac
    done
    return 0
}

# ---------------------------------------------------------------------------
# 进程互斥锁
# ---------------------------------------------------------------------------
# install 会连续改写 /etc/nginx、FPM pool、systemd 单元与状态目录；两个进程同时跑
# 会互相覆盖对方的半成品配置（线上站点直接 502）。这里用 flock 做整段互斥：
# 拿不到锁就立刻失败并告诉用户谁占着锁，绝不排队干等。
# 锁文件放在 /run/lock（tmpfs，重启自动清空）；不可用时退到 TMPDIR。
# 非 root 或没有 flock 时只告警不阻断——只读动作也可能走到这里。
ws_acquire_lock() {
    local name=${1:-install} fd_var=${2:-} file pid started secs
    if ! command -v flock >/dev/null 2>&1; then
        log_warn "未找到 flock，跳过 ${name} 并发锁"
        return 0
    fi
    file="/run/lock/oneghost-${name}.lock"
    # 不能用 `mkdir -p || 回退` 判可写：目录已存在时 mkdir 直接返回 0，
    # 即使当前用户没写权限。普通用户跑就会一路走到 exec 失败，于是并发锁
    # 被静默关掉（`ws_acquire_lock xxx && ok` 仍返回 0，看起来一切正常）。
    # 这里直接实测能否在其中建文件。
    if [[ -d /run/lock ]] && { : >"/run/lock/.oneghost-lock-probe.$$"; } 2>/dev/null; then
        rm -f "/run/lock/.oneghost-lock-probe.$$" 2>/dev/null
    else
        rm -f "/run/lock/.oneghost-lock-probe.$$" 2>/dev/null
        file="${TMPDIR:-/tmp}/oneghost-${name}.lock"
    fi
    [[ -n $fd_var ]] || { log_warn "内部错误：未指定锁 fd 变量名（${name}）"; return 0; }
    # 用动态 fd：调用方拿到的变量在调用前后不变，不会跟 self-update 的 fd 9 撞车
    local fd
    # 用 >> 追加打开：`>` 会先截断文件，没拿到锁的进程就会把占锁者写的 PID 清掉
    if ! exec {fd}>>"$file"; then
        log_warn "无法创建锁文件 $file，跳过 ${name} 并发锁"
        return 0
    fi
    if ! flock -n "$fd"; then
        # 先关掉自己的锁 fd 再单独读文件：flock -n 失败时命令替换可能继承该 fd，
        # 读到的会是「锁 fd 指向的偏移」而不是文件开头。
        exec {fd}>&-
        pid=$(head -n 1 "$file" 2>/dev/null | tr -dc '0-9')
        secs=''
        if [[ -n $pid && -d /proc/$pid ]]; then
            # 先取值再算：$(...) 里带 || 放进 (( )) 会被 bash 当成逻辑或解析
            started=$(stat -c %Y "/proc/$pid" 2>/dev/null) || started=''
            [[ $started =~ ^[0-9]+$ ]] && secs=$(( $(date +%s) - started ))
        fi
        local who="PID ${pid:-未知}"
        [[ -n $secs ]] && who="$who, 已运行 ${secs}s"
        log_error "另一个 ${name} 正在执行（${who}），本次不做任何变更"
        log_error "  等待对方结束后重跑；确认是僵死进程时：sudo kill ${pid:-PID}"
        log_error "  锁文件：$file"
        return 1
    fi
    # 拿到锁之后再写 PID：追加模式下文件会越来越长，这里整份重建（只留一行）
    printf '%s\n' "$$" >"$file" 2>/dev/null || true
    printf -v "$fd_var" '%s' "$fd"
    return 0
}

ws_release_lock() {
    local fd=${1:-}
    [[ -n $fd ]] || return 0
    # 必须用 { ...; } 包住：`exec {fd}>&- 2>/dev/null` 会把当前 shell 的
    # stderr 永久重定向到 /dev/null（exec 无命令时重定向作用于 shell 本身），
    # 之后菜单/汇总全部静默，表现为“卸载完了但卡住”。
    { exec {fd}>&-; } 2>/dev/null || true
    return 0
}

# ---------------------------------------------------------------------------
# 配置文件安全检查
# ---------------------------------------------------------------------------
# 配置文件在 root 下 source，等同于以 root 执行其中的任意 shell 代码。
# 因此 root 下要求属主为 root 且组/其他不可写；符号链接一律拒绝，避免把
# 加载目标偷换到任意用户可改的位置。确需在共享目录里运行时，可用
# OG_ALLOW_UNSAFE_CONFIG=1 显式放行（仅限用户主动选择，默认拒绝）。
_ws_config_mode() {
    stat -L -c '%a' -- "$1" 2>/dev/null || stat -L -f '%Lp' -- "$1" 2>/dev/null
}
_ws_config_uid() {
    stat -L -c '%u' -- "$1" 2>/dev/null || stat -L -f '%u' -- "$1" 2>/dev/null
}
# 在 git 工作区里、且该文件的内容与 HEAD 完全一致时，尝试把组/其他写位去掉。
# 依据：git 记录的内容没变，说明权限放宽不是有人改过文件，只是 umask 造成
# （Debian/Ubuntu 默认 umask 002，clone 出来就是 664）。这种情况下就地 chmod
# 是安全的，而直接 die 会把「克隆到 home 再 sudo」这条最常见路径挡死——实测
# 全新 clone 首次运行必然失败。
# 返回 0 = 已修正；1 = 不适用（非 git、内容有改动、或 chmod 失败）。
_ws_config_try_fix_mode() {
    local f=${1:?}
    command -v git >/dev/null 2>&1 || return 1
    local dir; dir=$(dirname "$f")
    # sudo 下仓库往往属于普通用户，git 会以 dubious ownership 拒绝——
    # 这里只读自身文件、不信任外部输入，允许把该目录加入 safe.directory。
    local -a g=(git -C "$dir" -c "safe.directory=$dir")
    "${g[@]}" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
    local root; root=$("${g[@]}" rev-parse --show-toplevel 2>/dev/null) || return 1
    # 关键：diff 必须在仓库根目录执行。若在子目录（如 lib/）执行，
    # pathspec `lib/common.sh` 会被解析成 `lib/lib/common.sh`，
    # 路径不存在时 diff 仍返回 0，导致“有本地改动也自动 chmod”的危险误判。
    local -a gl=(git -C "$dir" -c "safe.directory=$dir")
    local -a gr=(git -C "$root" -c "safe.directory=$root")
    local rel; rel=$("${gl[@]}" ls-files --full-name -- "$(basename "$f")" 2>/dev/null | head -n1)
    [[ -n $rel ]] || return 1
    # 内容必须与 HEAD 一致：有本地改动就说明文件可能真被动过，不能自作主张
    "${gr[@]}" diff --quiet HEAD -- "$rel" 2>/dev/null || return 1
    # 不用 `chmod --`：BSD/macOS 的 chmod 不认这个分隔符（脚本面向 Linux，
    # 但开发期在 macOS 上跑测试时会栽在这里）。路径来自本函数入参，非用户拼接。
    chmod go-w "$f" 2>/dev/null || return 1
    return 0
}

# 会被 source 的代码文件（lib/*.sh、公共库）与仓库目录：非 root 只确认文件
# 存在（开发/只读场景）；root 下要求「本机其他账户无法改写」——拒绝符号链接、
# 拒绝组/其他可写，且属主必须是 root 或调用 sudo 的用户（见 oneghost 顶部
# 内联守卫的同款判据）。OG_ALLOW_UNSAFE_CODE=1 可显式放行。
# 返回 0 = 可信；1 = 不可信，原因写入 _WS_TRUST_REASON。
_ws_trust_caller_uid() {
    # systemd timer 由 root 直接启动，没有 SUDO_UID；root 拥有的单元会写入
    # ONEGHOST_TRUST_UID=部署用户 UID，与 sudo 场景同口径。
    local u=${SUDO_UID:-${ONEGHOST_TRUST_UID:-0}}
    [[ $u =~ ^[0-9]+$ ]] || u=0
    printf '%s' "$u"
}

# 部署用户 UID（代码目录与 lib/common.sh 属主一致时才可信）；用于生成
# systemd timer 的 ONEGHOST_TRUST_UID。失败/不一致返回 0（即不额外放行）。
ws_code_trust_uid() {
    local root=${OG_ROOT:-.} a='' b=''
    a=$(stat -c '%u' -- "$root" 2>/dev/null || stat -f '%u' -- "$root" 2>/dev/null || printf '')
    b=$(stat -c '%u' -- "$root/lib/common.sh" 2>/dev/null || stat -f '%u' -- "$root/lib/common.sh" 2>/dev/null || printf '')
    if [[ -n $a && $a == "$b" ]]; then printf '%s' "$a"; else printf '0'; fi
}

_ws_source_trust_check() {
    local p=${1:?} mode uid caller
    _WS_TRUST_REASON=''
    [[ -e $p ]] || { _WS_TRUST_REASON='不存在'; return 1; }
    # 属主/权限只在 root 执行时构成提权边界；非 root 开发场景只保证文件存在。
    (( EUID == 0 )) || return 0
    if [[ -L $p ]]; then
        _WS_TRUST_REASON='是符号链接'
        return 1
    fi
    caller=$(_ws_trust_caller_uid)
    uid=$(_ws_config_uid "$p" || printf '')
    if [[ -z $uid ]]; then
        _WS_TRUST_REASON='无法读取属主'
        return 1
    fi
    mode=$(_ws_config_mode "$p") || { _WS_TRUST_REASON='无法读取权限'; return 1; }
    if [[ $mode =~ ^[0-7]+$ ]] && (( (8#$mode) & 8#022 )); then
        _WS_TRUST_REASON="权限为 $mode（组/其他可写）"
        return 1
    fi
    if (( uid != 0 && uid != caller )); then
        _WS_TRUST_REASON="属主为 UID $uid（既不是 root 也不是当前 sudo 用户）"
        return 1
    fi
    return 0
}

_ws_source_guard() {
    local p=${1:?} label=${2:-代码文件}
    if ! _ws_source_trust_check "$p"; then
        # 与 config 守卫同口径：文件在 git 工作区、内容与 HEAD 完全一致时，
        # 只是 umask 002 造成的 664/775，可以安全地就地去掉组/其他写位。
        # 有本地改动 / 未跟踪 / 非 git 仓库时不动，仍然拒绝。
        if [[ $_WS_TRUST_REASON == *'组/其他可写'* ]] && _ws_config_try_fix_mode "$p"; then
            log_info "$label 权限过宽（$p）：已按 git 记录自动修正为 go-w"
            _ws_source_trust_check "$p" && return 0
        fi
        # 符号链接、文件不存在、无法读取都属硬失败，OG_ALLOW_UNSAFE_CODE 不放行；
        # 该开关只针对「属主/权限」这类部署形态问题.
        case $_WS_TRUST_REASON in
            '是符号链接'|'不存在'|'无法读取属主'|'无法读取权限') ;;
            *)
                if [[ ${OG_ALLOW_UNSAFE_CODE:-0} == 1 ]]; then
                    log_warn "加载 $label：$p $_WS_TRUST_REASON；OG_ALLOW_UNSAFE_CODE=1 已放行"
                    return 0
                fi
                ;;
        esac
        die "拒绝加载 $label：$p ${_WS_TRUST_REASON}。以 root 运行时代码必须是普通文件、组/其他不可写，且属主为 root 或当前 sudo 用户（属主/权限例外放行：OG_ALLOW_UNSAFE_CODE=1）"
    fi
    return 0
}

_ws_config_guard() {
    local f=${1:?} label=${2:-配置文件} mode uid
    # 符号链接可能被任意用户替换指向，配置只接受实际存在的普通文件。
    [[ -L $f ]] && die "拒绝加载 $label：$f 是符号链接，配置文件必须是 root 拥有的普通文件"
    [[ -f $f ]] || die "$label 不是普通文件：$f"
    mode=$(_ws_config_mode "$f") || die "无法读取 $label 的权限：$f"
    uid=$(_ws_config_uid "$f" || printf '')
    if [[ $mode =~ ^[0-7]+$ ]] && (( (8#$mode) & 8#022 )); then
        if _ws_config_try_fix_mode "$f"; then
            log_info "$label 权限过宽（$f，原 $mode）：已按 git 记录自动修正为 go-w"
            mode=$(_ws_config_mode "$f")
        fi
    fi
    if [[ $mode =~ ^[0-7]+$ ]] && (( (8#$mode) & 8#022 )); then
        if [[ ${OG_ALLOW_UNSAFE_CONFIG:-0} == 1 ]]; then
            log_warn "$label 对其他用户可写（$f，权限 $mode）；OG_ALLOW_UNSAFE_CONFIG=1 已放行"
        else
            die "拒绝加载 $label：$f 权限为 $mode（组/其他用户可写），本机其他账户可注入以 root 执行的代码；请执行 chmod go-w $f 后重试（确需放行：OG_ALLOW_UNSAFE_CONFIG=1）"
        fi
    fi
    # 属主判定要与代码信任判定（_ws_source_trust_check）保持同一口径：
    #   「root」或「触发本次 sudo 的用户」都可接受。
    # 只认 root 会把 README 推荐的「git clone 到家目录 → sudo bash oneghost」
    # 整条路径挡死：那样 config/*.conf 的属主就是普通用户。这与之前修过的
    # 代码信任判定是同一个问题，配置这边漏改了。
    # 真正要堵的是「同机其他账户能改写」，所以：
    #   - 组/其他可写            → 拒绝（上面那段已处理）
    #   - 属主既非 root 也非 sudo 用户 → 拒绝
    if (( EUID == 0 )) && [[ -n $uid ]] && (( uid != 0 )); then
        local _cfg_caller=${SUDO_UID:-${ONEGHOST_TRUST_UID:-0}}
        [[ $_cfg_caller =~ ^[0-9]+$ ]] || _cfg_caller=0
        if (( uid != _cfg_caller )); then
            if [[ ${OG_ALLOW_UNSAFE_CONFIG:-0} == 1 ]]; then
                log_warn "$label 属主为 UID $uid（非 root、也非当前 sudo 用户）：$f；OG_ALLOW_UNSAFE_CONFIG=1 已放行"
            else
                die "拒绝加载 $label：$f 属主为 UID $uid（既不是 root 也不是当前 sudo 用户），该账户可改写配置后借 sudo 执行；请 chown root:root $f 或 chown 到部署用户后重试（确需放行：OG_ALLOW_UNSAFE_CONFIG=1）"
            fi
        elif (( uid != 0 )); then
            log_debug "$label 属主为当前 sudo 用户（UID $uid）：$f"
        fi
    fi
    return 0
}

# 校验第三方仓库公钥指纹。expect 为空时默认拒绝（可通过
# ALLOW_UNVERIFIED_REPO_KEYS=yes 显式放行）；指纹必须与上游公布值一致，
# 否则说明下载到的公钥被替换，不能导入 apt / rpm。
verify_key_fingerprint() {
    local f=${1:?} expect=${2:-} label=${3:-仓库公钥} fp
    if [[ -z $expect ]]; then
        if [[ ${ALLOW_UNVERIFIED_REPO_KEYS:-no} == yes ]]; then
            log_warn "未配置 $label 指纹，跳过校验（ALLOW_UNVERIFIED_REPO_KEYS=yes）"
            return 0
        fi
        log_error "未配置 $label 指纹：拒绝导入未校验的公钥"
        log_error '请在 config/versions.conf 或 local.conf 填写上游公布的 40 位指纹；确需临时放行可设 ALLOW_UNVERIFIED_REPO_KEYS=yes'
        return 1
    fi
    expect=${expect//[[:space:]]/}
    expect=${expect^^}
    if ! command -v gpg >/dev/null 2>&1; then
        if [[ ${ALLOW_UNVERIFIED_REPO_KEYS:-no} == yes ]]; then
            log_warn "未安装 gnupg，跳过 $label 指纹校验（ALLOW_UNVERIFIED_REPO_KEYS=yes）"
            return 0
        fi
        log_error "无法校验 $label 指纹：未安装 gnupg（可先装 gnupg，或设 ALLOW_UNVERIFIED_REPO_KEYS=yes 放行）"
        return 1
    fi
    fp=$(gpg --show-keys --with-colons -- "$f" 2>/dev/null \
        | awk -F: '/^fpr:/ {print $10; exit}')
    fp=${fp^^}
    if [[ -n $fp && $fp == "$expect" ]]; then
        log_info "$label 指纹校验通过：$fp"
        return 0
    fi
    if [[ ${ALLOW_UNVERIFIED_REPO_KEYS:-no} == yes ]]; then
        log_warn "$label 指纹不符（期望 $expect，实际 ${fp:-无法读取}）；ALLOW_UNVERIFIED_REPO_KEYS=yes 已放行"
        return 0
    fi
    log_error "$label 指纹不符：期望 $expect，实际 ${fp:-无法读取}"
    log_error '公钥可能被替换。确认上游确实轮换了密钥后，更新配置或设 ALLOW_UNVERIFIED_REPO_KEYS=yes 再执行'
    return 1
}

# ws_init <版本配置文件>：加载配置、（按需）建立运行目录、启用 DEBUG trap
ws_init() {
    local cfg=${1:-$OG_CONFIG_DIR/versions.conf}
    [[ -f $cfg ]] || die "找不到版本配置文件：$cfg"
    _ws_config_guard "$cfg" '版本配置'
    # shellcheck disable=SC1090
    . "$cfg"
    local cfgdir ncfg mcfg rcfg lcfg
    cfgdir=$(dirname "$cfg")
    ncfg="$OG_CONFIG_DIR/notify.conf"
    mcfg="$OG_CONFIG_DIR/mirrors.conf"
    rcfg="$OG_CONFIG_DIR/runtimes.conf"
    # --config 副本所在目录优先；同时接受 <name>.local.conf（README 推荐的本地副本写法），
    # 否则照文档复制出来的 mirrors.local.conf / notify.local.conf 永远不会被加载。
    local cand
    for cand in "$cfgdir/notify.conf" "$cfgdir/notify.local.conf"; do
        [[ -f $cand ]] && ncfg=$cand
    done
    for cand in "$cfgdir/mirrors.conf" "$cfgdir/mirrors.local.conf"; do
        [[ -f $cand ]] && mcfg=$cand
    done
    for cand in "$cfgdir/runtimes.conf" "$cfgdir/runtimes.local.conf"; do
        [[ -f $cand ]] && rcfg=$cand
    done
    # local.conf 是「只写要改的键」的覆盖层，最后加载、优先级最高（仅低于 --set）。
    # 与整文件复制的 *.local.conf 不同：它不需要包含全部键，可直接留空。
    lcfg="$cfgdir/local.conf"
    OG_LOADED_CONFIGS=("$cfg")
    # 运行时配置（Node.js / JDK / Maven）独立成文件：与 versions.conf 一起加载，
    # 默认值全部可被 --set / --config 副本覆盖。
    if [[ -f $rcfg ]]; then
        _ws_config_guard "$rcfg" '运行时配置'
        . "$rcfg"; OG_LOADED_CONFIGS+=("$rcfg")
    fi
    if [[ -f $ncfg ]]; then
        _ws_config_guard "$ncfg" '通知配置'
        . "$ncfg"; OG_LOADED_CONFIGS+=("$ncfg")
    fi
    if [[ -f $mcfg ]]; then
        _ws_config_guard "$mcfg" '镜像配置'
        . "$mcfg"; OG_LOADED_CONFIGS+=("$mcfg")
    fi
    if [[ -f $lcfg ]]; then
        _ws_config_guard "$lcfg" '本地覆盖配置'
        . "$lcfg"; OG_LOADED_CONFIGS+=("$lcfg")
    fi
    # 安全基线由方案版本统一维护，始终从仓库配置目录加载；不复制到自定义
    # --config 目录，避免副本里的版本停在复制当天。
    local scfg="$OG_CONFIG_DIR/security.conf"
    if [[ -f $scfg ]]; then
        _ws_config_guard "$scfg" '安全基线配置'
        . "$scfg"; OG_LOADED_CONFIGS+=("$scfg")
    fi
    # --set 覆盖在配置加载之后、任何路径计算之前应用，保证 LOG_DIR 之类的覆盖真实生效。
    ws_apply_cli_sets

    # 非 root（例如仅查看 status）时回落到工作区，避免直接失败
    if (( EUID != 0 )); then
        # 只读动作允许非 root：把全部运行目录回落到工作区，避免 mkdir /var/... 的告警
        LOG_DIR="$OG_ROOT/.run/log"
        BACKUP_ROOT="$OG_ROOT/.run/backup"
        SRC_CACHE_DIR="$OG_ROOT/.run/cache"
        STATE_DIR="$OG_ROOT/.run/state"
    fi
    # 交互向导：阶段 1 允许用户改 LOG_DIR / BACKUP_ROOT，且「确认清单之前零变更」，
    # 所以这里只算出路径、不创建目录；目录在阶段 3 确认后由 ws_prepare_runtime_dirs 建立。
    OG_LOG="$LOG_DIR/oneghost-$(date +%Y%m%d).log"
    OG_BACKUP_DIR="$BACKUP_ROOT/run-$OG_TIMESTAMP"
    OG_RUN_START=$SECONDS
    if [[ ${OG_READONLY_RUN:-0} -eq 1 ]]; then
        # status / check 声称只读：连日志目录都不该创建。日志写临时文件，退出即丢弃。
        OG_LOG=$(mktemp "${TMPDIR:-/tmp}/oneghost-readonly.XXXXXX.log" 2>/dev/null) || OG_LOG=/dev/null
        OG_BACKUP_DIR=''
        log_info "只读动作：不创建日志 / 备份 / 状态目录（临时日志：$OG_LOG）"
    elif [[ ${OG_DEFER_DIRS:-0} -eq 0 ]]; then
        ws_prepare_runtime_dirs
    else
        log_debug "运行目录已延迟创建：$LOG_DIR（确认安装清单后才落盘）"
    fi
    if [[ ${LOG_LEVEL:-INFO} == DEBUG ]]; then
        trap 'on_err "$LINENO" "$BASH_COMMAND"' ERR
    fi
    # 镜像层放在日志初始化之后：模块加载失败时 die 能给出真实日志路径，
    # 而不是 "<未初始化>"。镜像层只定义函数，真正初始化在 check_prerequisites。
    if [[ -f "$OG_LIB_DIR/mirror.sh" ]]; then
        # shellcheck disable=SC1091
        . "$OG_LIB_DIR/mirror.sh" || die "加载模块失败：mirror.sh（检查文件完整性、行尾是否为 LF、以及是否用 bash 执行）"
    fi
    OG_STARTED=1                 # 此后 die 才提示"可重复执行同一命令"
    log_step "OneGhost 启动（PID $$，代码版本 $(ws_code_version)，配置 ${OG_LOADED_CONFIGS[*]}）"
    if ((${#OG_SET_KEYS[@]})); then
        log_info "--set 生效项：${OG_SET_KEYS[*]}（仅本次运行，不写回配置文件）"
    fi
    if [[ ${OG_DEFER_DIRS:-0} -eq 1 ]]; then
        log_info "日志/备份目录将在阶段 3 确认清单后创建：$LOG_DIR"
    fi
}

# 当前代码版本（VERSION + git 短哈希）。服务器上最常见的一类误判是
# 「其实在跑旧代码」，启动横幅带上版本号，比对一眼就知道有没有更新到位。
# VERSION 取文件里的第一行；离线包没有 .git 时仍能显示版本号。
ws_version_value() {
    local f="$OG_ROOT/VERSION" v=''
    if [[ -f $f ]]; then
        v=$(sed -n '1{s/[[:space:]]//g;p;q;}' "$f" 2>/dev/null) || v=''
    fi
    printf '%s' "${v:-未标注版本}"
}

ws_code_version() {
    local ver v='' dirty=''
    ver=$(ws_version_value)
    if [[ -d $OG_ROOT/.git ]] && command -v git >/dev/null 2>&1; then
        # safe.directory 必须带上：README 推荐用户家目录 clone + sudo 运行，
        # 不带它 git 会以 dubious ownership 拒绝执行 → v 为空 → 正常 checkout
        # 被显示成「离线包」（self-update 的版本比对也随之失效）。
        # 测试桩（shell 函数 git）不认识 -c 参数：桩场景下保持原调用形态。
        if declare -F git >/dev/null 2>&1; then
            v=$(git -C "$OG_ROOT" rev-parse --short HEAD 2>/dev/null) || v=''
        else
            v=$(git -C "$OG_ROOT" -c safe.directory="$OG_ROOT" rev-parse --short HEAD 2>/dev/null) || v=''
        fi
        if [[ -n $v ]]; then
            # 用 sed 读第一行而不是 `| head`：pipefail 下 git 写满管道会 SIGPIPE。
            if declare -F git >/dev/null 2>&1; then
                dirty=$(git -C "$OG_ROOT" status --porcelain --untracked-files=no 2>/dev/null | sed -n '1p') || dirty=''
            else
                dirty=$(git -C "$OG_ROOT" -c safe.directory="$OG_ROOT" status --porcelain --untracked-files=no 2>/dev/null | sed -n '1p') || dirty=''
            fi
            if [[ -n $dirty ]]; then
                printf '%s+改动未提交 (%s)' "$ver" "$v"
                return 0
            fi
            printf '%s (%s)' "$ver" "$v"
            return 0
        fi
    fi
    if [[ -d $OG_ROOT/.git ]] && ! command -v git >/dev/null 2>&1; then
        printf '%s（未检测到 git）' "$ver"
        return 0
    fi
    printf '%s（离线包）' "$ver"
}

ws_summary() {
    local spent=$(( SECONDS - ${OG_RUN_START:-$SECONDS} ))
    log_step "本次执行结束"
    log_info "日志：$OG_LOG"
    if [[ -n ${OG_BACKUP_DIR:-} && -f $OG_BACKUP_DIR/MANIFEST.txt ]]; then
        log_info "配置备份清单：$OG_BACKUP_DIR/MANIFEST.txt"
    fi
    # 全程透明：列出本次实际写入/更新的文件，而不是只给一句「已完成」。
    if ((${#OG_CHANGED_DST[@]})); then
        log_info "本次写入/更新 ${#OG_CHANGED_DST[@]} 个文件："
        local f
        for f in "${OG_CHANGED_DST[@]}"; do log_info "  - $f"; done
    else
        log_info '本次没有写入或更新任何配置文件'
    fi
    if (( spent > 0 )); then
        log_info "本次运行用时：$(ws_human_time "$spent")"
    fi
    if [[ ${DB_DEGRADED:-0} -eq 1 ]]; then
        log_warn '数据库处于 degraded 状态：既有实例未能启动，本次未安装/未接管数据库'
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

    list_contains "${OG_PLAN_COMPS:-}" nginx && planned_nginx=1
    list_contains "${OG_PLAN_COMPS:-}" php && planned_php=1
    case ${OG_PLAN_DBTYPE:-none} in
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
    if (( planned_nginx )) && state_has "nginx-${OG_PLAN_NGVER:-$nginx_ver}"; then
        nginx_src='本次已就绪'
    else
        nginx_src='沿用本机已有'
    fi

    php_ver=${OG_PLAN_PHPVER:-}
    if (( ! planned_php )); then
        # 没装 PHP 时别拿默认版本冒充本机已有版本
        php_ver=''
        for php_dir in "${PHP_ETC:-/etc/php}"/*/fpm; do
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

    db_type=${OG_PLAN_DBTYPE:-}
    if db_server_present; then
        db_present=1
        if [[ -z $db_type || $db_type == none ]]; then
            db_type=$(db_installed_type 2>/dev/null || printf '')
            planned_db=0
        fi
    fi
    db_ver=${DB_INSTALLED_VERSION:-}
    [[ -n $db_ver ]] || db_ver=$(db_installed_version 2>/dev/null || printf '')
    if [[ -z $db_ver && ${DB_ADOPTED:-0} -ne 1 ]]; then
        db_ver=${OG_PLAN_DBVER:-}
    fi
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
        printf '             调优配置 %s/99-oneghost.cnf\n' "$(db_config_dir)" >&2
        for db_datadir in /var/lib/mysql /var/lib/mariadb; do
            [[ -d $db_datadir ]] && break
            db_datadir=''
        done
        [[ -n $db_datadir ]] && printf '             数据目录 %s\n' "$db_datadir" >&2
        [[ -n $db_unit ]] && printf '             服务 %s\n' "$db_unit" >&2
        local db_bind_scope='仅本机'
        case ${DB_BIND_ADDRESS:-127.0.0.1} in
            127.*|::1|localhost|'') ;;
            *) db_bind_scope='对外开放（请确认安全组/防火墙）' ;;
        esac
        printf '             监听 %s:3306（%s）\n' "${DB_BIND_ADDRESS:-127.0.0.1}" "$db_bind_scope" >&2
    else
        printf '    数据库   未安装\n' >&2
    fi

    # 运行时组件（Node.js / JDK / Maven）：只展示「本次计划安装」或「本机已存在」的，
    # 避免给只装 LNMP 的用户塞一屏无关信息。运行时模块未加载时整段跳过。
    local rt_id rt_any=0 rt_planned=0 rt_present=0 rt_ver='' rt_home=''
    if declare -F runtime_ids >/dev/null 2>&1; then
        local rt_ids; rt_ids=$(runtime_ids)
        for rt_id in $rt_ids; do
            rt_planned=0; rt_present=0
            list_contains "${OG_PLAN_COMPS:-}" "$rt_id" && rt_planned=1
            declare -F runtime_present >/dev/null 2>&1 && runtime_present "$rt_id" && rt_present=1
            (( rt_planned || rt_present )) || continue
            (( rt_any == 0 )) && printf '    运行时\n' >&2
            rt_any=1
            rt_ver=''; rt_home=''
            declare -F runtime_detect >/dev/null 2>&1 && rt_ver=$(runtime_detect "$rt_id" 2>/dev/null || printf '')
            declare -F runtime_home >/dev/null 2>&1 && rt_home=$(runtime_home "$rt_id" 2>/dev/null || printf '')
            if (( rt_present )); then
                printf '    %-9s %s（%s）\n' "$(component_label "$rt_id" 2>/dev/null || printf '%s' "$rt_id")" \
                    "${rt_ver:-已安装}" "本次已就绪" >&2
            else
                printf '    %-9s %s（本次未完成安装，请查看日志）\n' \
                    "$(component_label "$rt_id" 2>/dev/null || printf '%s' "$rt_id")" \
                    "${rt_ver:-未安装}" >&2
            fi
            [[ -n $rt_home ]] && printf '             目录 %s   bin %s/bin\n' "$rt_home" "$rt_home" >&2
            declare -F runtime_configured_profile >/dev/null 2>&1 && \
                printf '             环境脚本 %s（重新登录后生效）\n' \
                    "$(runtime_configured_profile "$rt_id" 2>/dev/null || printf '')" >&2
        done
    fi

    # 版本策略：明确哪些组件「跟随上游、重跑可能漂移」，避免把 branch/latest
    # 误当成可复现的精确版本。pin 项保持精确锁定，不做任何自动改动。
    local drift_comps='' pin_comps=''
    [[ ${NGINX_VERSION_POLICY:-} == branch ]] && drift_comps+='Nginx '
    [[ ${PHP_VERSION_POLICY:-} == branch ]] && drift_comps+='PHP '
    [[ ${NODE_VERSION_POLICY:-} == branch ]] && drift_comps+='Node.js '
    [[ ${JDK_VERSION_POLICY:-} == branch ]] && drift_comps+='JDK '
    [[ ${NGINX_VERSION_POLICY:-} == pin ]] && pin_comps+='Nginx '
    [[ ${PHP_VERSION_POLICY:-} == pin ]] && pin_comps+='PHP '
    [[ ${NODE_VERSION_POLICY:-} == pin ]] && pin_comps+='Node.js '
    [[ ${JDK_VERSION_POLICY:-} == pin ]] && pin_comps+='JDK '
    # Maven 的 branch/pin 都用完整版本号，实际效果等同精确安装。
    pin_comps+='Maven '
    if [[ -n $drift_comps || ${RUNTIME_PATCH_POLICY:-latest} == latest ]]; then
        printf '    版本策略\n' >&2
        [[ -n $drift_comps ]] && \
            printf '      跟随上游（重跑 install 可能漂移）：%s\n' "${drift_comps% }" >&2
        [[ ${RUNTIME_PATCH_POLICY:-latest} == latest ]] && \
            printf '      RUNTIME_PATCH_POLICY=latest：Node.js/JDK 重跑时解析上游最新补丁（可能升级）\n' >&2
        [[ -n $pin_comps ]] && printf '      精确固定：%s\n' "${pin_comps% }" >&2
        printf '      需要可复现锁定：对应 *_VERSION_POLICY 改 pin，或 RUNTIME_PATCH_POLICY=keep\n' >&2
        printf '      VERSION_POLICY_STRICT=yes 可让 version-check 在落后上游时返回非 0\n' >&2
    fi

    # Composer（可选组件）：单文件，版本与归属如实标注
    if declare -F composer_present >/dev/null 2>&1; then
        if composer_present 2>/dev/null; then
            local _cver _csrc
            _cver=$(composer_installed_version 2>/dev/null || printf '已安装')
            if composer_managed 2>/dev/null; then _csrc='本次已就绪'; else _csrc='本机已有、未改动'; fi
            printf '    Composer %s（%s）\n' "$_cver" "$_csrc" >&2
            # 补一行实际路径：排查「改的是哪个 composer」时版本号不够用
            local _cbin
            if declare -F _composer_bin >/dev/null 2>&1; then
                _cbin=$(_composer_bin 2>/dev/null || printf '')
                [[ -n $_cbin ]] && printf '             可执行 %s\n' "$_cbin" >&2
            fi
        elif list_contains "${OG_PLAN_COMPS:-}" composer; then
            printf '    Composer 未安装（本次选择安装但未找到，请查看日志）\n' >&2
        fi
    fi

    # Redis（可选组件）：版本 / 主配置 / 数据目录 / 监听 / 服务，来源如实标注
    if declare -F redis_present >/dev/null 2>&1 && redis_present 2>/dev/null; then
        local _rver _rsrc _rline
        _rver=$(redis_version_installed 2>/dev/null || printf '已安装')
        if declare -F state_get >/dev/null 2>&1 && [[ -n $(state_get redis-pkg 2>/dev/null) ]]; then
            _rsrc='本次已就绪'
        else
            _rsrc='沿用本机已有、未改动'
        fi
        printf '    Redis    %s（%s）\n' "$_rver" "$_rsrc" >&2
        while IFS= read -r _rline; do
            [[ -n $_rline ]] && printf '             %s\n' "$_rline" >&2
        done < <(redis_report_lines 2>/dev/null)
    elif list_contains "${OG_PLAN_COMPS:-}" redis; then
        printf '    Redis    未安装（本次选择安装但未找到，请查看日志）\n' >&2
    fi

    # Memcached（可选组件）：本脚本托管的 drop-in 与既有安装分开标注
    if declare -F memcached_present >/dev/null 2>&1; then
        if memcached_present 2>/dev/null; then
            local _mcver _mcsrc
            _mcver=$(memcached_installed_version 2>/dev/null || printf '已安装')
            if memcached_managed 2>/dev/null; then _mcsrc='本次已就绪'; else _mcsrc='沿用本机已有、未改动'; fi
            printf '    Memcached %s（%s）\n' "$_mcver" "$_mcsrc" >&2
            printf '             监听 %s:%s  托管 drop-in %s\n' \
                "${MEMCACHED_BIND_ADDRESS:-127.0.0.1}" "${MEMCACHED_PORT:-11211}" \
                "$(memcached_dropin)" >&2
        elif list_contains "${OG_PLAN_COMPS:-}" memcached; then
            printf '    Memcached 未安装（本次选择安装但未找到，请查看日志）\n' >&2
        fi
    fi

    # PostgreSQL（可选组件）：本脚本托管配置与既有安装分开标注
    if declare -F postgresql_present >/dev/null 2>&1; then
        if postgresql_present 2>/dev/null; then
            local _pgver _pgsrc _pgline
            _pgver=$(postgresql_installed_version 2>/dev/null || printf '已安装')
            if postgresql_managed 2>/dev/null; then _pgsrc='本次已就绪'; else _pgsrc='沿用本机已有、未改动'; fi
            printf '    PostgreSQL %s（%s）\n' "$_pgver" "$_pgsrc" >&2
            while IFS= read -r _pgline; do
                [[ -n $_pgline ]] && printf '             %s\n' "$_pgline" >&2
            done < <(postgresql_report_lines 2>/dev/null)
        elif list_contains "${OG_PLAN_COMPS:-}" postgresql; then
            printf '    PostgreSQL 未安装（本次选择安装但未找到，请查看日志）\n' >&2
        fi
    fi

    # fail2ban（可选组件）：如实标注服务是否由本次启用
    if declare -F fail2ban_present >/dev/null 2>&1; then
        if fail2ban_present 2>/dev/null; then
            local _fbver _fben _fbsrc
            _fbver=$(fail2ban_installed_version 2>/dev/null || printf '已安装')
            _fben=$(state_get fail2ban-enabled 2>/dev/null || printf '')
            if [[ $_fben == yes ]]; then _fbsrc='本次已启用'; else _fbsrc='未启用（只写配置）'; fi
            printf '    fail2ban %s（%s）\n' "$_fbver" "$_fbsrc" >&2
            # 补充运行中的 jail 列表：只写「托管 jail 路径」看不出到底生效了哪些
            if declare -F fail2ban_report_lines >/dev/null 2>&1; then
                local _fbl
                while IFS= read -r _fbl; do
                    [[ -n $_fbl ]] && printf '             %s\n' "$_fbl" >&2
                done < <(fail2ban_report_lines 2>/dev/null)
            else
                printf '             托管 jail %s\n' "$(fail2ban_jail_file)" >&2
            fi
        elif list_contains "${OG_PLAN_COMPS:-}" fail2ban; then
            printf '    fail2ban 未安装（本次选择安装但未找到，请查看日志）\n' >&2
        fi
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
                printf '    自动续期已启用（oneghost-renew，每日 %s）\n' "${RENEW_CHECK_TIME:-03:17}" >&2
            else
                printf '    HTTPS 已请求，但证书文件未找到：请检查日志定位签发失败原因\n' >&2
            fi
        else
            printf '    HTTPS 未启用：sudo bash %s/oneghost https --domain %s --email 你的邮箱\n' \
                "$script" "$domain" >&2
        fi
    else
        printf '    本次未创建站点\n' >&2
        printf '    创建站点：sudo bash %s/oneghost vhost --domain example.com\n' "$script" >&2
    fi

    # root 账号：密码只在这里打印，绝不进日志文件
    printf '  数据库 root 账号\n' >&2
    if (( db_present )); then
        cred=$(db_cred_file)
        if [[ ${DB_ADOPTED:-0} -eq 1 ]]; then
            printf '    本脚本未管理 root 密码（沿用既有实例，本次未改动）\n' >&2
        elif [[ -f $cred ]]; then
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
                printf '    连接 sudo mysql -uroot -p -h127.0.0.1 （密码见上，或从凭据文件读取；文件 600 仅 root 可读）\n' >&2
                printf '    提示 密码只显示在终端、不写入日志；请转存到密码管理器\n' >&2
            else
                printf '    root 密码未生效（自动改密失败，日志末尾有手工修复步骤）\n' >&2
                printf '    凭据文件 %s（600）\n' "$cred" >&2
                printf '    修复后重跑：sudo bash %s/oneghost install --with %s\n' \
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
    [[ -n ${RUNTIME_PREFIX:-} ]] && printf '    运行时根   %s（Node.js / JDK / Maven）\n' "$RUNTIME_PREFIX" >&2
    printf '    脚本日志   %s\n' "${LOG_DIR:-}" >&2
    printf '    配置备份   %s\n' "${BACKUP_ROOT:-}" >&2
    printf '    状态目录   %s   SSL %s\n' "${STATE_DIR:-}" "${SSL_DIR:-}" >&2

    printf '  常用命令\n' >&2
    printf '    查看状态   sudo bash %s/oneghost status\n' "$script" >&2
    printf '    校验 Nginx %s -t\n' "$NGINX_BIN" >&2
    (( db_present )) && \
        printf '    重置密码   sudo bash %s/oneghost db-passwd\n' "$script" >&2
    flag https && \
        printf '    手动续期   sudo bash %s/oneghost renew\n' "$script" >&2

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
    printf '    本次日志 %s\n' "$OG_LOG" >&2
    if [[ -n ${OG_BACKUP_DIR:-} && -f $OG_BACKUP_DIR/MANIFEST.txt ]]; then
        printf '    配置备份 %s/MANIFEST.txt\n' "$OG_BACKUP_DIR" >&2
    fi
    # 全程透明：把本次实际写入/更新的文件列出来（密码只走终端，不在此列出）
    printf '  本次写入\n' >&2
    if ((${#OG_CHANGED_DST[@]})); then
        printf '    共 %d 个文件（原文件备份在 %s）\n' "${#OG_CHANGED_DST[@]}" "${OG_BACKUP_DIR:-（dry-run 不备份）}" >&2
        local wf i
        for ((i=0; i<${#OG_CHANGED_DST[@]}; i++)); do
            wf=${OG_CHANGED_DST[$i]}
            printf '    - %s\n' "$wf" >&2
            (( i >= 11 && ${#OG_CHANGED_DST[@]} > 12 )) && { printf '    … 其余 %d 个见备份清单\n' "$(( ${#OG_CHANGED_DST[@]} - 12 ))" >&2; break; }
        done
    else
        printf '    无（首次安装没写配置，或全部沿用已有文件）\n' >&2
    fi
    printf '==============================\n\n' >&2
    return 0
}
