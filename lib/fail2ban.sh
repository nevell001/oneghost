#!/usr/bin/env bash
# ===========================================================================
# fail2ban（入侵防护）：发行版包 + 托管 jail.d 配置
# ---------------------------------------------------------------------------
# 设计要点：
#  1) 只生成托管 /etc/fail2ban/jail.d/99-oneghost.local，不改发行版 jail.conf /
#     jail.local；用户自己的 jail 与配置一律不碰；
#  2) 默认 FAIL2BAN_ENABLE=no：装包、写托管 jail，但不启用服务（新装的包若被
#     发行版 postinst 自动拉起，会立刻停用并取消开机自启）；
#  3) 开启前检查 SSH 登录方式：检测到密码登录仍可能可用时中止，要求先用密钥
#     验证可登录，或显式加 --force / 在向导里二次确认，避免 fail2ban 误封锁死；
#  4) sshd / nginx-* jail 只在对应服务存在时启用（无 sshd 的容器、未装 Nginx
#     的机器不会因为缺日志导致 fail2ban 整体起不来）；
#  5) ignoreip / bantime / findtime / maxretry / jail 清单都来自配置，写文件前
#     逐项校验，禁止换行 / 分号等注入字符；
#  6) 卸载只停本脚本安装的服务、卸本脚本安装的包、删带托管标记且状态吻合的
#     jail 文件；用户 jail.local 与其它配置保留。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] lib/fail2ban.sh 只能在 bash 下加载，请用 bash 执行主入口。' >&2
    exit 1
fi

# config/versions.conf 正常加载时会覆盖这里；单测 / 文档场景也能独立加载。
: "${FAIL2BAN_ENABLE:=no}"
: "${FAIL2BAN_IGNOREIP:=127.0.0.1/8 ::1}"
: "${FAIL2BAN_BANTIME:=1h}"
: "${FAIL2BAN_FINDITIME:=10m}"
: "${FAIL2BAN_MAXRETRY:=5}"
: "${FAIL2BAN_JAILS:=sshd nginx-http-auth nginx-limit-req}"
# sshd jail 监视的端口：默认 ssh（22）。改过 SSH 端口的机器必须填实际端口号，
# 否则 jail 只盯 22，打真实端口的爆破不会被封。
: "${FAIL2BAN_SSH_PORT:=ssh}"
: "${FAIL2BAN_JAIL_FILE:=/etc/fail2ban/jail.d/99-oneghost.local}"
: "${FAIL2BAN_UNIT:=fail2ban}"
: "${FAIL2BAN_PKG:=fail2ban}"
: "${FAIL2BAN_SSH_CONFIRM:=no}"

# ---------------------------------------------------------------------------
# 小工具：公共库缺失时优雅降级（测试可只 source 本文件）
# ---------------------------------------------------------------------------
_fail2ban_info() {
    if declare -F log_info >/dev/null 2>&1; then log_info "$*"
    else printf '[ OK ] %s\n' "$*" >&2; fi
    return 0
}
_fail2ban_warn() {
    if declare -F log_warn >/dev/null 2>&1; then log_warn "$*"
    else printf '[WARN] %s\n' "$*" >&2; fi
    return 0
}
# 不可恢复错误：直接终止整个安装（die 内部会 exit 1）。
# 只用于「继续下去会把系统弄坏」的场景。
_fail2ban_die() {
    if declare -F die >/dev/null 2>&1; then
        die "$*"
        return 1
    fi
    printf '[FAIL] %s\n' "$*" >&2
    return 1
}

# 本机发行版是否根本不提供 fail2ban（用于阶段 2 的清单前置提示）。
# 判定遵循「只报确知」原则：
#   - 已知不提供的发行版（openEuler / Anolis / Kylin / UOS）→ 返回 0
#   - 包已装 / 仓库里有 → 返回 1（可用）
#   - 无法判断（dnf 不可用、缓存没建）→ 返回 1（不锁，交给安装时判定）
# 取发行版 ID：OS_ID 在交互向导阶段 2 尚未由 detect_os 填充，
# 直接读 os-release，避免 openEuler 上「阶段 2 不标不可选、装到最后才失败」。
fail2ban_os_id() {
    local id=${OS_ID:-} f=${ONEGHOST_OS_RELEASE_FILE:-/etc/os-release}
    if [[ -z $id && -r $f ]]; then
        id=$(sed -n 's/^ID=//p' "$f" 2>/dev/null | head -n1 | tr -d '\"' )
    fi
    printf '%s' "$id"
}

fail2ban_distro_unavailable() {
    local pkg
    pkg=$(fail2ban_pkg 2>/dev/null || printf 'fail2ban')
    # 已经装了就不算「不提供」
    if declare -F pkg_installed >/dev/null 2>&1 && pkg_installed "$pkg"; then
        return 1
    fi
    local id
    id=$(fail2ban_os_id 2>/dev/null || printf '')
    id=${id,,}
    case $id in
        openeuler|euleros|anolis|kylin|uos) ;;
        *) return 1 ;;   # 其它发行版不预判，交给安装时的 pkg_available
    esac
    # 已知不提供的发行版上，若仓库里其实有（用户自己加了源），就不要锁
    if declare -F pkg_available >/dev/null 2>&1 && pkg_available "$pkg" 2>/dev/null; then
        return 1
    fi
    return 0
}

# 可恢复错误：只报错并返回非 0，不 exit。
# fail2ban 是可降级组件（见 component_register 的第 9 个参数），
# 它装不上不该让已装好的 Nginx/PHP/数据库全部作废。
# 主循环拿到非 0 后会记入 _soft_failed 并继续装其余组件。
_fail2ban_soft_die() {
    if declare -F log_error >/dev/null 2>&1; then
        log_error "$*"
    else
        printf '[FAIL] %s\n' "$*" >&2
    fi
    return 1
}
_fail2ban_step() {
    declare -F progress_step >/dev/null 2>&1 || return 0
    progress_step "$*" || true
    return 0
}
_fail2ban_state_set() {
    declare -F state_set >/dev/null 2>&1 || return 0
    state_set "$1" "$2"
}
_fail2ban_state_get() {
    declare -F state_get >/dev/null 2>&1 || return 0
    state_get "$1"
}
_fail2ban_state_has() {
    declare -F state_has >/dev/null 2>&1 || return 1
    state_has "$1"
}
_fail2ban_is_managed_file() {
    local f=${1:-}
    [[ -f $f ]] && grep -qF "${MANAGED_MARKER:-Managed by oneghost}" "$f" 2>/dev/null
}

fail2ban_jail_file() { printf '%s' "${FAIL2BAN_JAIL_FILE:-/etc/fail2ban/jail.d/99-oneghost.local}"; }
fail2ban_unit() { printf '%s' "${FAIL2BAN_UNIT:-fail2ban}"; }
fail2ban_pkg() { printf '%s' "${FAIL2BAN_PKG:-fail2ban}"; }

# ---------------------------------------------------------------------------
# 查询：安装 / 版本 / 归属
# ---------------------------------------------------------------------------
_fail2ban_pkg_installed() {
    if declare -F pkg_installed >/dev/null 2>&1; then
        pkg_installed "$(fail2ban_pkg)"
        return $?
    fi
    command -v fail2ban-client >/dev/null 2>&1
}

fail2ban_present() {
    command -v fail2ban-client >/dev/null 2>&1 && return 0
    _fail2ban_pkg_installed
}

fail2ban_installed_version() {
    local out=''
    command -v fail2ban-client >/dev/null 2>&1 || return 1
    out=$(fail2ban-client --version 2>/dev/null | head -n1) || return 1
    printf '%s' "$out" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1
}

fail2ban_config_enabled() {
    [[ ${FAIL2BAN_ENABLE:-no} == yes ]]
}

# 归属：state 记录的路径一致，且文件仍带托管标记。
# 用户手工改掉标记 / 换掉文件后不再视为托管，卸载时保留。
fail2ban_managed() {
    local file rec
    file=$(fail2ban_jail_file)
    [[ -f $file ]] || return 1
    rec=$(_fail2ban_state_get fail2ban-jail)
    [[ -n $rec && $rec == "$file" ]] || return 1
    _fail2ban_is_managed_file "$file"
}

fail2ban_status_line() {
    local ver state='未运行'
    if ! fail2ban_present; then
        printf '未安装'
        return 0
    fi
    ver=$(fail2ban_installed_version 2>/dev/null || printf '')
    if command -v systemctl >/dev/null 2>&1; then
        # 探活一律限时：systemctl 在 D-Bus / socket 异常时可拖到 20 秒以上
        state=$(ws_systemctl_probe is-active "$(fail2ban_unit)" 2>/dev/null || printf '未运行')
    elif command -v service >/dev/null 2>&1; then
        service "$(fail2ban_unit)" status >/dev/null 2>&1 && state='运行中' || state='未运行'
    fi
    if fail2ban_managed; then
        printf 'fail2ban %s  服务 %s  %s（脚本托管）' \
            "${ver:-已安装（版本探测失败）}" "$state" "$(fail2ban_jail_file)"
    else
        printf 'fail2ban %s  服务 %s（非本脚本托管）' \
            "${ver:-已安装（版本探测失败）}" "$state"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 配置校验与 jail 渲染
# ---------------------------------------------------------------------------
_fail2ban_valid_jail() {
    case ${1:-} in
        sshd|nginx-http-auth|nginx-limit-req) return 0 ;;
    esac
    return 1
}

# 返回 0 表示配置可用；所有问题都已通过告警说明，调用方负责决定是否中止。
fail2ban_validate_config() {
    local ok=0 j seen=' '
    case ${FAIL2BAN_ENABLE:-} in
        yes|no) ;;
        *) _fail2ban_warn "FAIL2BAN_ENABLE 只能是 yes / no：${FAIL2BAN_ENABLE:-空}"; ok=1 ;;
    esac
    if [[ -z ${FAIL2BAN_IGNOREIP:-} ]]; then
        _fail2ban_warn 'FAIL2BAN_IGNOREIP 不能为空：至少保留 127.0.0.1/8 ::1，避免把本机锁死'
        ok=1
    elif [[ ! ${FAIL2BAN_IGNOREIP} =~ ^[A-Za-z0-9:._/-]+([[:space:]]+[A-Za-z0-9:._/-]+)*$ ]]; then
        _fail2ban_warn "FAIL2BAN_IGNOREIP 含非法字符：${FAIL2BAN_IGNOREIP}（只允许地址 / CIDR / 主机名，空格分隔）"
        ok=1
    fi
    if [[ ! ${FAIL2BAN_BANTIME:-} =~ ^-?[0-9]+[smhdw]?$ ]]; then
        _fail2ban_warn "FAIL2BAN_BANTIME 格式无效：${FAIL2BAN_BANTIME:-空}（如 1h / 600 / -1）"
        ok=1
    fi
    if [[ ! ${FAIL2BAN_FINDITIME:-} =~ ^[0-9]+[smhdw]?$ ]]; then
        _fail2ban_warn "FAIL2BAN_FINDITIME 格式无效：${FAIL2BAN_FINDITIME:-空}（如 10m / 600）"
        ok=1
    fi
    if [[ ! ${FAIL2BAN_MAXRETRY:-} =~ ^[0-9]+$ ]] || (( 10#${FAIL2BAN_MAXRETRY:-0} < 1 || 10#${FAIL2BAN_MAXRETRY:-0} > 100 )); then
        _fail2ban_warn "FAIL2BAN_MAXRETRY 必须是 1-100 的整数：${FAIL2BAN_MAXRETRY:-空}"
        ok=1
    fi
    # 端口号或服务名（fail2ban 的 port= 两者都接受）；带空格 / 分号会注入 jail 配置
    if [[ ! ${FAIL2BAN_SSH_PORT:-} =~ ^([0-9]{1,5}|[a-z][a-z0-9-]*)$ ]]; then
        _fail2ban_warn "FAIL2BAN_SSH_PORT 必须是端口号或服务名（如 ssh / 2222）：${FAIL2BAN_SSH_PORT:-空}"
        ok=1
    fi
    if [[ -z ${FAIL2BAN_JAILS:-} ]]; then
        _fail2ban_warn 'FAIL2BAN_JAILS 不能为空：至少启用 sshd'
        ok=1
    else
        for j in ${FAIL2BAN_JAILS}; do
            case $seen in *" $j "*) continue ;; esac
            seen="$seen$j "
            if ! _fail2ban_valid_jail "$j"; then
                _fail2ban_warn "FAIL2BAN_JAILS 含不支持的 jail：$j（可选 sshd / nginx-http-auth / nginx-limit-req）"
                ok=1
            fi
        done
    fi
    case $(fail2ban_jail_file) in
        /*) ;;
        *) _fail2ban_warn "FAIL2BAN_JAIL_FILE 必须是绝对路径：$(fail2ban_jail_file)"; ok=1 ;;
    esac
    case $(fail2ban_jail_file) in
        *[[:space:]]*) _fail2ban_warn "FAIL2BAN_JAIL_FILE 不能包含空白字符：$(fail2ban_jail_file)"; ok=1 ;;
    esac
    return $ok
}

_fail2ban_sshd_available() {
    [[ -f /etc/ssh/sshd_config ]] || command -v sshd >/dev/null 2>&1
}

_fail2ban_nginx_available() {
    [[ -x ${NGINX_BIN:-/usr/sbin/nginx} ]] && return 0
    command -v nginx >/dev/null 2>&1
}

# 按配置顺序输出本次真正可以启用的 jail（缺少对应服务时跳过并告警）。
fail2ban_active_jails() {
    local j
    for j in ${FAIL2BAN_JAILS:-}; do
        case $j in
            nginx-limit-req)
                # limit_req 未启用时 Nginx 不会产生 limit_req 日志，这个 jail
                # 永远不会触发，属于「假防护」：直接跳过并写 enabled=false。
                if ! is_true "${NGINX_LIMIT_ENABLE:-no}"; then
                    _fail2ban_warn "NGINX_LIMIT_ENABLE 未开启：跳过 nginx-limit-req（没有 limit_req 日志可匹配）"
                    continue
                fi
                if ! _fail2ban_nginx_available; then
                    _fail2ban_warn "未检测到 Nginx：跳过 $j（避免缺少 error.log 导致 fail2ban 起不来）"
                    continue
                fi ;;
            nginx-http-auth)
                if ! _fail2ban_nginx_available; then
                    _fail2ban_warn "未检测到 Nginx：跳过 $j（避免缺少 error.log 导致 fail2ban 起不来）"
                    continue
                fi ;;
            sshd)
                if ! _fail2ban_sshd_available; then
                    _fail2ban_warn "未检测到 sshd：跳过 sshd jail"
                    continue
                fi ;;
        esac
        printf '%s\n' "$j"
    done
    return 0
}

# 渲染托管 jail 文件到 $1；调用前应先通过 fail2ban_validate_config。
# 对未启用 / 因缺服务被跳过的已知 jail 显式写 enabled = false，覆盖发行版
# 默认配置（例如 Debian 的 defaults-debian.conf 默认启用 sshd）。
fail2ban_render_jail() {
    local dest=${1:-} j active=' '
    [[ -n $dest ]] || return 1
    while IFS= read -r j; do
        [[ -n $j ]] && active+="$j "
    done < <(fail2ban_active_jails)
    {
        printf '# %s\n' "${MANAGED_MARKER:-Managed by oneghost}"
        printf '# fail2ban 本地 jail：由 oneghost 生成，重跑 install / refresh 会覆盖。\n'
        printf '# 用户自己的 jail 请写在 jail.local 或其它 jail.d/*.conf，不要改本文件。\n'
        printf '# 注意：nginx-http-auth 只覆盖 HTTP Basic Auth；PHP / WordPress 等表单登录\n'
        printf '# 失败不会写进 nginx 错误日志，需要应用侧插件或自定义访问日志过滤器。\n\n'
        printf '[DEFAULT]\n'
        printf 'ignoreip = %s\n' "$FAIL2BAN_IGNOREIP"
        printf 'bantime = %s\n' "$FAIL2BAN_BANTIME"
        printf 'findtime = %s\n' "$FAIL2BAN_FINDITIME"
        printf 'maxretry = %s\n' "$FAIL2BAN_MAXRETRY"
        for j in ${FAIL2BAN_JAILS:-}; do
            [[ -n $j && $active == *" $j "* ]] || continue
            printf '\n[%s]\n' "$j"
            printf 'enabled = true\n'
            case $j in
                sshd) printf 'port = %s\n' "${FAIL2BAN_SSH_PORT:-ssh}" ;;
                nginx-http-auth|nginx-limit-req)
                    # 显式用文件后端：systemd 机器上 backend=auto 会改读 journal，
                    # 而 nginx 的错误日志不在 journal 里，jail 会静默失效。
                    printf 'backend = polling\n'
                    printf 'logpath = %s/*error.log\n' "${NGINX_LOG_DIR:-/var/log/nginx}"
                    ;;
            esac
        done
        for j in sshd nginx-http-auth nginx-limit-req; do
            [[ $active == *" $j "* ]] && continue
            # sshd 即使不在本次清单里也要显式关闭：发行版默认通常已启用。
            case " ${FAIL2BAN_JAILS:-} " in
                *" $j "*) ;;
                *) [[ $j == sshd ]] || continue ;;
            esac
            printf '\n[%s]\n' "$j"
            printf 'enabled = false\n'
        done
    } >"$dest"
}

# ---------------------------------------------------------------------------
# SSH 登录方式检查：避免开启 fail2ban 后把只有密码登录的用户锁死
# ---------------------------------------------------------------------------
_fail2ban_ssh_config_text() {
    local f
    for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
        [[ -f $f ]] && cat "$f" 2>/dev/null
    done
}

# 输出 yes / no / unset（只看显式赋值；unset 表示发行版默认值，通常是允许）。
_fail2ban_ssh_password_state() {
    local text yes no
    text=$(_fail2ban_ssh_config_text)
    [[ -n $text ]] || { printf 'unknown'; return 0; }
    yes=$(printf '%s\n' "$text" | grep -Eic '^[[:space:]]*PasswordAuthentication[[:space:]]+yes' || true)
    no=$(printf '%s\n' "$text" | grep -Eic '^[[:space:]]*PasswordAuthentication[[:space:]]+no' || true)
    if (( yes > 0 )); then
        printf 'yes'
    elif (( no > 0 )); then
        printf 'no'
    else
        printf 'unset'
    fi
}

fail2ban_ssh_login_summary() {
    local pw key
    pw=$(_fail2ban_ssh_password_state)
    key=$(printf '%s\n' "$(_fail2ban_ssh_config_text)" \
        | grep -Eic '^[[:space:]]*PubkeyAuthentication[[:space:]]+no' || true)
    case $pw in
        yes) pw='密码登录=显式开启' ;;
        no)  pw='密码登录=已关闭' ;;
        unset) pw='密码登录=未显式关闭（发行版默认通常允许）' ;;
        *) pw='未检测到 sshd 配置' ;;
    esac
    if (( key > 0 )); then
        printf '%s；公钥登录=已关闭' "$pw"
    else
        printf '%s；公钥登录=可用（未显式关闭）' "$pw"
    fi
}

# 返回 0 = 可以开启；非 0 = 需要用户先确认 / 改用 --force / 保持 FAIL2BAN_ENABLE=no。
fail2ban_ssh_guard() {
    local pw summary
    pw=$(_fail2ban_ssh_password_state)
    summary=$(fail2ban_ssh_login_summary)
    _fail2ban_info "SSH 登录方式检查：$summary"
    case $pw in
        no|unknown) return 0 ;;
    esac
    if [[ ${FAIL2BAN_SSH_CONFIRM:-no} == yes || ${FORCE:-0} -eq 1 ]]; then
        _fail2ban_warn '已确认 SSH 登录方式（或 --force）：继续启用 fail2ban；请确保另有一个可用会话，避免误封'
        return 0
    fi
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        _fail2ban_warn '[dry-run] 实际开启前会要求确认 SSH 登录方式：检测到密码登录仍可能可用，届时需先验证密钥登录或加 --force'
        return 0
    fi
    _fail2ban_warn "检测到 SSH 密码登录仍可能可用（$summary）"
    _fail2ban_warn 'fail2ban 误封会同时锁死密码登录。请先确认密钥登录可用的另一个会话，或保持 FAIL2BAN_ENABLE=no；确认继续请加 --force（向导内会二次确认）'
    return 1
}

# ---------------------------------------------------------------------------
# 服务启停
# ---------------------------------------------------------------------------
_fail2ban_service_active() {
    local unit
    unit=$(fail2ban_unit)
    command -v systemctl >/dev/null 2>&1 || return 1
    # 安装流程里的探活一律限时，超时按「未运行」处理
    ws_systemctl_probe is-active --quiet "$unit"
}

_fail2ban_stop_disable() {
    local unit
    unit=$(fail2ban_unit)
    if command -v systemctl >/dev/null 2>&1 && declare -F has_systemd >/dev/null 2>&1 && has_systemd; then
        ws_systemctl_mutate disable --now "$unit" >/dev/null 2>&1 && return 0
    elif command -v service >/dev/null 2>&1; then
        service "$unit" stop >/dev/null 2>&1 && return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# 安装（component_install_one 以 fail2ban_install <id> <ver> 调用）
# ---------------------------------------------------------------------------
fail2ban_install() {
    local id=${1:-fail2ban} ver=${2:-}
    local pkg unit jail had_pkg=0 owned=0 enabled=0 active_jails='' tmp='' rc=0
    pkg=$(fail2ban_pkg)
    unit=$(fail2ban_unit)
    jail=$(fail2ban_jail_file)
    _fail2ban_step 'fail2ban'

    if ! fail2ban_validate_config; then
        _fail2ban_soft_die 'fail2ban 配置无效：请按上方告警修正 config/versions.conf 后重跑'
        return 1
    fi

    enabled=0
    fail2ban_config_enabled && enabled=1
    _fail2ban_pkg_installed && had_pkg=1
    _fail2ban_state_has fail2ban-pkg && owned=1
    active_jails=$(fail2ban_active_jails 2>/dev/null | tr '\n' ' ' | sed 's/ $//')

    if (( enabled )); then
        fail2ban_ssh_guard || return 1
    fi

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        if (( had_pkg )); then
            _fail2ban_info "[dry-run] 已安装 fail2ban 包：跳过安装"
        else
            _fail2ban_info "[dry-run] 将安装软件包 $pkg"
        fi
        _fail2ban_info "[dry-run] 将写入托管 jail：$jail（jail：${active_jails:-无}）"
        _fail2ban_info "[dry-run] FAIL2BAN_ENABLE=${FAIL2BAN_ENABLE}：$([[ $enabled -eq 1 ]] && printf '启用并启动 %s' "$unit" || printf '只写配置，不启用服务')"
        return 0
    fi

    if (( had_pkg == 0 )); then
        if declare -F apt_update_once >/dev/null 2>&1; then
            apt_update_once || true
        fi
        if declare -F pkg_available >/dev/null 2>&1 && ! pkg_available "$pkg"; then
            if [[ ${OS_FAMILY:-} == rhel ]]; then
                # 先看看包是不是在「未启用」的仓库里（EPEL / openEuler 的 EPOL /
                # 其它自带额外包的仓库）。直接笼统地说「装 epel-release」在
                # openEuler 上是错的——它不用 EPEL。
                local _alt='' _altrepo=''
                if command -v dnf >/dev/null 2>&1; then
                    _alt=$(dnf -q list --available "$pkg" --setopt=timeout=20 --setopt=retries=1 2>/dev/null \
                           | awk 'NF>=3 && $1 ~ /\.(noarch|x86_64|aarch64|arm64)$/ { print $0; exit }') || _alt=''
                fi
                if [[ -n $_alt ]]; then
                    _altrepo=$(printf '%s' "$_alt" | awk '{ print $NF }')
                    _fail2ban_soft_die "软件源中找不到 $pkg：它在未启用的仓库 $_altrepo 里；先启用后重跑：
  sudo dnf config-manager --set-enabled $_altrepo   （或 dnf --enablerepo=$_altrepo install $pkg）"
                else
                    local _osid=${OS_ID:-}
                    _osid=${_osid,,}
                    case $_osid in
                        openeuler|euleros|anolis|kylin|uos)
                            _fail2ban_soft_die "软件源中找不到 $pkg：$OS_ID 的基础仓库与 EPOL 都不提供 fail2ban
  （本脚本不会跨发行版硬装 el9 包，那样装出来也可能跑不起来）
  可选：
    1) 跳过 fail2ban —— 重跑时在阶段 2 取消勾选 14) fail2ban
    2) 用 firewalld 的 ipset 方案做 SSH 防爆破（需自行配置）
    3) 换用受支持的发行版（Rocky / AlmaLinux / Debian / Ubuntu）" ;;
                        *)
                            _fail2ban_soft_die "软件源中找不到 $pkg
  RHEL / Rocky / Alma：先启用 EPEL —— sudo dnf install -y epel-release
  或在阶段 2 取消勾选 14) fail2ban 后重跑" ;;
                    esac
                fi
            else
                _fail2ban_soft_die "软件源中找不到 $pkg：请检查系统源后重跑"
            fi
            return 1
        fi
        pkg_install "$pkg" || return 1
        _fail2ban_state_set fail2ban-pkg "$pkg"
        owned=1
    fi

    tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-fail2ban.XXXXXX" 2>/dev/null) || {
        _fail2ban_die '无法创建 fail2ban jail 临时文件'
        return 1
    }
    if ! fail2ban_render_jail "$tmp"; then
        rm -f -- "$tmp" 2>/dev/null || true
        _fail2ban_die "渲染 fail2ban jail 失败：$jail"
        return 1
    fi
    if declare -F safe_install >/dev/null 2>&1; then
        safe_install "$tmp" "$jail" 0644 || rc=$?
        # 3 = 只写了 .oneghost.dist（用户自建 jail 未被覆盖），不算写入失败。
        if (( rc == 3 )); then rc=0; fi
    else
        mkdir -p -- "$(dirname "$jail")" 2>/dev/null || rc=1
        if (( rc == 0 )); then install -m 0644 -- "$tmp" "$jail" || rc=$?; fi
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    if (( rc != 0 )); then
        _fail2ban_die "写入 fail2ban jail 失败：$jail"
        return 1
    fi
    _fail2ban_state_set fail2ban-jail "$jail"
    _fail2ban_state_set fail2ban-version "$(fail2ban_installed_version 2>/dev/null || printf 'unknown')"

    if (( enabled )); then
        _fail2ban_state_set fail2ban-enabled yes
        if declare -F service_start_soft >/dev/null 2>&1; then
            service_start_soft "$unit" || {
                _fail2ban_die "fail2ban 服务启动失败：请查看 journalctl -u $unit"
                return 1
            }
        elif command -v systemctl >/dev/null 2>&1 && declare -F has_systemd >/dev/null 2>&1 && has_systemd; then
            systemctl enable "$unit" >/dev/null 2>&1 || _fail2ban_warn "设置 $unit 开机自启失败"
            systemctl restart "$unit" >/dev/null 2>&1 || {
                _fail2ban_die "fail2ban 服务启动失败：请查看 journalctl -u $unit"
                return 1
            }
        else
            _fail2ban_warn "未加载服务管理模块，请手工 systemctl enable --now $unit"
        fi
        _fail2ban_info "fail2ban 已启用：$unit（jail：${active_jails:-无}）"
    else
        _fail2ban_state_set fail2ban-enabled no
        if (( had_pkg == 0 )) || (( owned )); then
            if _fail2ban_service_active; then
                _fail2ban_stop_disable || _fail2ban_warn "无法停用 $unit：请手工 systemctl disable --now $unit"
            else
                _fail2ban_stop_disable || true
            fi
        fi
        _fail2ban_info "FAIL2BAN_ENABLE=no：已写入托管 jail，未启用 $unit（开启前会检查 SSH 登录方式）"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 状态 / 报表 / 卸载信息
# ---------------------------------------------------------------------------
fail2ban_state_keys() {
    local d='' f=''
    d="${STATE_DIR:-}/state"
    [[ -n ${STATE_DIR:-} && -d $d ]] || return 0
    for f in "$d"/fail2ban-*; do
        [[ -f $f ]] || continue
        printf '%s\n' "${f##*/}"
    done
    return 0
}

# ---------------------------------------------------------------------------
# 注册 / 帮助
# ---------------------------------------------------------------------------
fail2ban_register_components() {
    if ! declare -F component_register >/dev/null 2>&1; then
        _fail2ban_warn '组件注册表（lib/components.sh）未加载：跳过 fail2ban 注册'
        return 1
    fi
    # 第 9 个参数 optional=1：fail2ban 缺失只影响 SSH/Nginx 的暴力破解防护，
    # 不影响站点运行。部分发行版（实测 openEuler 24.03）根本不提供这个包，
    # 不能因此让已经装好的 Nginx / PHP / 数据库全部作废。
    component_register fail2ban 'fail2ban（SSH / Nginx 防护）' service \
        '' '' '' fail2ban_install 1 1
    return 0
}
fail2ban_report_lines() {
    local ver enabled jails
    fail2ban_present || return 0
    ver=$(fail2ban_installed_version 2>/dev/null || printf '')
    enabled=$(_fail2ban_state_get fail2ban-enabled)
    jails=$(fail2ban_active_jails 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
    printf '版本 %s；服务启用=%s；托管 jail=%s\n' \
        "${ver:-未知}" "${enabled:-未记录}" "$(fail2ban_jail_file)"
    printf 'jail：%s\n' "${jails:-无}"
    return 0
}
