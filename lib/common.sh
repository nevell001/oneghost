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
HAS_SYSTEMD=0

WS_CHANGED_DST=()
WS_CHANGED_BAK=()

# ---------------------------------------------------------------------------
# 日志
# ---------------------------------------------------------------------------
log_raw() {
    local level=$1; shift
    local msg="$*" ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    [[ -n $WS_LOG ]] && printf '[%s] [%-5s] %s\n' "$ts" "$level" "$msg" >> "$WS_LOG" 2>/dev/null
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

# 包装外部命令：完整输出写日志，失败即中止
run() {
    log_info "执行: $*"
    if [[ $DRY_RUN -eq 1 ]]; then log_info "[dry-run] 跳过"; return 0; fi
    "$@" >>"$WS_LOG" 2>&1
    local rc=$?
    (( rc == 0 )) || die "命令失败（退出码 $rc）：$*"
    return 0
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
    log_debug "系统识别：$OS_ID $OS_VERSION_ID (codename=$OS_CODENAME, pkg=$PKG_MGR)"
}

has_systemd() {
    [[ $HAS_SYSTEMD -eq 1 ]] && command -v systemctl >/dev/null 2>&1
}

pkg_installed() {
    case $PKG_MGR in
        apt) dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'ok installed' ;;
        dnf|yum) rpm -q "$1" >/dev/null 2>&1 ;;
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

pkg_install() {
    local pkgs=("$@")
    ((${#pkgs[@]} == 0)) && return 0
    [[ $DRY_RUN -eq 1 ]] && { log_info "[dry-run] 将安装: ${pkgs[*]}"; return 0; }
    case $PKG_MGR in
        apt) apt_update_once; run env DEBIAN_FRONTEND=noninteractive \
                 apt-get install -y --no-install-recommends "${pkgs[@]}" ;;
        dnf) run dnf install -y "${pkgs[@]}" ;;
        yum) run yum install -y "${pkgs[@]}" ;;
    esac
}

# 包是否可安装（不同发行版包名有差异，缺哪个跳哪个，不让整批失败）
pkg_available() {
    case $PKG_MGR in
        apt) apt-cache show "$1" >/dev/null 2>&1 ;;
        dnf) dnf list --available "$1" >/dev/null 2>&1 ;;
        yum) yum list available "$1" >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "缺少必需命令：$1（请先安装或检查 PATH）"; }

ensure_base_deps() {
    local deps=() d missing=()
    case $PKG_MGR in
        apt) deps=(curl wget ca-certificates gnupg tar gzip make gcc libc6-dev libpcre2-dev \
                   zlib1g-dev libssl-dev pkg-config cron socat openssl) ;;
        *)   deps=(curl wget ca-certificates gnupg2 tar gzip make gcc pcre2-devel \
                   zlib-devel openssl-devel pkgconfig cronie socat openssl) ;;
    esac
    for d in "${deps[@]}"; do pkg_installed "$d" || missing+=("$d"); done
    if ((${#missing[@]} > 0)); then
        log_step "安装基础/编译依赖：${missing[*]}"
        pkg_install "${missing[@]}"
    else
        log_info "基础依赖已齐备，跳过"
    fi
    for d in curl tar make gcc openssl; do need_cmd "$d"; done
}

check_disk_space() {
    local avail
    avail=$(df -Pm /usr/local 2>/dev/null | awk 'NR==2{print $4}')
    [[ ${avail:-0} =~ ^[0-9]+$ ]] || return 0
    (( avail < 2048 )) && log_warn "/usr/local 可用空间仅 ${avail}MB，编译 Nginx + 安装数据库建议 >= 2GB"
}

check_port_conflict() {
    command -v ss >/dev/null 2>&1 || return 0
    local p
    for p in 80 443; do
        if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}$"; then
            log_warn "端口 $p 已被占用；若不是本脚本管理的 Nginx，请先处理冲突（HTTP-01 需要 80 端口）"
        fi
    done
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
        log_info "只读前提检查完成（$OS_ID $OS_VERSION_ID / $PKG_MGR）"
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
    log_info "依赖准备完成（$OS_ID $OS_VERSION_ID / $PKG_MGR / systemd=$HAS_SYSTEMD）"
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
    local start=${1:-0} i dst bak
    (( start < 0 )) && start=0
    ((${#WS_CHANGED_DST[@]} == 0 || start >= ${#WS_CHANGED_DST[@]})) && return 0
    log_warn "回滚本阶段写入的 $((${#WS_CHANGED_DST[@]} - start)) 个文件"
    for ((i=${#WS_CHANGED_DST[@]}-1; i>=start; i--)); do
        dst=${WS_CHANGED_DST[$i]}; bak=${WS_CHANGED_BAK[$i]}
        if [[ -n $bak && -e $bak ]]; then
            cp -a -- "$bak" "$dst" && log_info "已还原：$dst"
        elif [[ -e $dst ]]; then
            rm -f -- "$dst" && log_info "已移除本次新建：$dst"
        fi
    done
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
    mkdir -p "$(dirname "$dst")" || die "无法创建目录 $(dirname "$dst")"
    [[ $DRY_RUN -eq 1 ]] && { log_info "[dry-run] 将写入配置：$dst"; return 0; }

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

NGINX_BIN=${NGINX_BIN:-/usr/sbin/nginx}
nginx_test() {
    [[ -x $NGINX_BIN ]] || die "找不到 nginx 可执行文件：$NGINX_BIN"
    "$NGINX_BIN" -c "${NGINX_CONF:-/etc/nginx/nginx.conf}" -t >>"$WS_LOG" 2>&1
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
        log_error "日志末尾：$(tail -n 15 "$WS_LOG" 2>/dev/null | tr '\n' '|')"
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
    log_step "webstack 启动（PID $$，配置 $cfg）"
    if [[ ${WS_DEFER_DIRS:-0} -eq 1 ]]; then
        log_info "日志/备份目录将在阶段 3 确认清单后创建：$LOG_DIR"
    fi
}

ws_summary() {
    log_step "本次执行结束"
    log_info "日志：$WS_LOG"
    if [[ -f $WS_BACKUP_DIR/MANIFEST.txt ]]; then
        log_info "配置备份清单：$WS_BACKUP_DIR/MANIFEST.txt"
    fi
}
