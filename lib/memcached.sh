#!/usr/bin/env bash
# ===========================================================================
# Memcached（本地缓存服务）：发行版包 + 托管 systemd drop-in
# ---------------------------------------------------------------------------
# 设计要点：
#  1) 只监听回环地址（默认 127.0.0.1:11211），不对外暴露；绑定地址只接受
#     127.x / ::1，避免把无认证的缓存服务开到公网；
#  2) 不改发行版配置（Debian /etc/memcached.conf、RHEL /etc/sysconfig/memcached），
#     只写托管 drop-in 覆盖 ExecStart；用户自己的配置与 unit 一律不碰；
#  3) 已存在 Memcached（用户自己装的）只确保服务在跑，不写托管配置、不接管为
#     脚本托管；卸载时据此保留；
#  4) 新装后发行版 postinst 可能自动拉起 memcached 并占用 11211：drop-in 写入后
#     restart 由 systemd 先停旧进程再启动；若端口被其它进程占用则明确拒绝；
#  5) 卸载只停本脚本托管的服务、卸本脚本安装的包、删带托管标记且路径吻合的
#     drop-in；发行版配置与用户 drop-in 保留。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] lib/memcached.sh 只能在 bash 下加载，请用 bash 执行主入口。' >&2
    exit 1
fi

# config/versions.conf 正常加载时会覆盖这里；单测 / 文档场景也能独立加载。
: "${MEMCACHED_PKG:=memcached}"
: "${MEMCACHED_UNIT:=memcached}"
: "${MEMCACHED_DROPIN:=/etc/systemd/system/memcached.service.d/99-oneghost.conf}"
: "${MEMCACHED_BIND_ADDRESS:=127.0.0.1}"
: "${MEMCACHED_PORT:=11211}"
: "${MEMCACHED_MEMORY_MB:=64}"
: "${MEMCACHED_MAX_CONNECTIONS:=1024}"

# ---------------------------------------------------------------------------
# 小工具：公共库缺失时优雅降级（测试可只 source 本文件）
# ---------------------------------------------------------------------------
_memcached_info() {
    if declare -F log_info >/dev/null 2>&1; then log_info "$*"
    else printf '[ OK ] %s\n' "$*" >&2; fi
    return 0
}
_memcached_warn() {
    if declare -F log_warn >/dev/null 2>&1; then log_warn "$*"
    else printf '[WARN] %s\n' "$*" >&2; fi
    return 0
}
_memcached_die() {
    if declare -F die >/dev/null 2>&1; then
        die "$*"
        return 1
    fi
    printf '[FAIL] %s\n' "$*" >&2
    return 1
}
_memcached_step() {
    declare -F progress_step >/dev/null 2>&1 || return 0
    progress_step "$*" || true
    return 0
}
_memcached_state_set() {
    declare -F state_set >/dev/null 2>&1 || return 0
    state_set "$1" "$2"
}
_memcached_state_get() {
    declare -F state_get >/dev/null 2>&1 || return 0
    state_get "$1"
}
_memcached_state_has() {
    declare -F state_has >/dev/null 2>&1 || return 1
    state_has "$1"
}
_memcached_state_del() {
    local k=${1:-} f
    [[ -n ${STATE_DIR:-} && -n $k ]] || return 0
    if declare -F state_key >/dev/null 2>&1; then
        f="$STATE_DIR/state/$(state_key "$k")"
    else
        f="$STATE_DIR/state/${k//[^A-Za-z0-9_.-]/_}"
    fi
    rm -f -- "$f" 2>/dev/null || true
}
_memcached_managed_file() {
    local f=${1:-}
    [[ -f $f ]] && grep -qF "${MANAGED_MARKER:-Managed by oneghost}" "$f" 2>/dev/null
}

memcached_pkg() { printf '%s' "${MEMCACHED_PKG:-memcached}"; }
memcached_unit() {
    local u=${MEMCACHED_UNIT:-memcached}
    printf '%s' "${u%.service}"
}
memcached_dropin() { printf '%s' "${MEMCACHED_DROPIN:-/etc/systemd/system/memcached.service.d/99-oneghost.conf}"; }

# Debian 包创建 memcache 账号，RHEL 系创建 memcached；按本机实际账号解析。
_memcached_service_user() {
    local u
    for u in memcached memcache; do
        if command -v getent >/dev/null 2>&1 && getent passwd "$u" >/dev/null 2>&1; then
            printf '%s' "$u"
            return 0
        fi
    done
    printf 'memcached'
}

_memcached_service_group() {
    local g
    for g in memcached memcache; do
        if command -v getent >/dev/null 2>&1 && getent group "$g" >/dev/null 2>&1; then
            printf '%s' "$g"
            return 0
        fi
    done
    _memcached_service_user
}

# ---------------------------------------------------------------------------
# 查询：安装 / 版本 / 归属
# ---------------------------------------------------------------------------
_memcached_pkg_installed() {
    if declare -F pkg_installed >/dev/null 2>&1; then
        pkg_installed "$(memcached_pkg)"
        return $?
    fi
    command -v memcached >/dev/null 2>&1
}

memcached_present() {
    command -v memcached >/dev/null 2>&1 && return 0
    _memcached_pkg_installed
}

memcached_bin() {
    local b
    b=$(command -v memcached 2>/dev/null || printf '')
    [[ -n $b ]] || b=/usr/bin/memcached
    printf '%s' "$b"
}

memcached_installed_version() {
    local bin out='' v=''
    bin=$(memcached_bin)
    [[ -x $bin ]] || return 1
    # 版本号出没的位置随版本不同：多数在 `memcached -h` 的**首行**，但有些
    # 构建把它放在后面几行（实测 openEuler 上首行是用法提示，版本在更下面）。
    # 所以不要只取 head -n1，扫整个输出。
    out=$("$bin" -h 2>&1 || true)
    v=$(printf '%s\n' "$out" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
    if [[ -z $v ]]; then
        # 最后一招：rpm / dpkg 直接查
        if command -v rpm >/dev/null 2>&1; then
            v=$(rpm -q --qf '%{VERSION}\n' memcached 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
        elif command -v dpkg-query >/dev/null 2>&1; then
            v=$(dpkg-query -W -f='${Version}' memcached 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
        fi
    fi
    printf '%s' "${v:-}"
    [[ -n $v ]]
}

# 归属：state 记录的 drop-in 路径一致，且文件仍带托管标记。
memcached_managed() {
    local file rec
    file=$(memcached_dropin)
    [[ -f $file ]] || return 1
    rec=$(_memcached_state_get memcached-dropin)
    [[ -n $rec && $rec == "$file" ]] || return 1
    _memcached_managed_file "$file"
}

memcached_state_keys() {
    local d='' f=''
    d="${STATE_DIR:-}/state"
    [[ -n ${STATE_DIR:-} && -d $d ]] || return 0
    for f in "$d"/memcached-*; do
        [[ -f $f ]] || continue
        printf '%s\n' "${f##*/}"
    done
    return 0
}

# ---------------------------------------------------------------------------
# 配置校验与 drop-in 渲染
# ---------------------------------------------------------------------------
memcached_validate_config() {
    local ok=0 bind port mem max unit dropin pkg
    bind=${MEMCACHED_BIND_ADDRESS:-}
    port=${MEMCACHED_PORT:-}
    mem=${MEMCACHED_MEMORY_MB:-}
    max=${MEMCACHED_MAX_CONNECTIONS:-}
    unit=$(memcached_unit)
    dropin=$(memcached_dropin)
    pkg=$(memcached_pkg)

    case $bind in
        127.*|::1) ;;
        '') _memcached_warn 'MEMCACHED_BIND_ADDRESS 不能为空：无认证的缓存服务只能监听回环地址'; ok=1 ;;
        *) _memcached_warn "MEMCACHED_BIND_ADDRESS 必须是回环地址（127.x / ::1）：$bind（避免把无认证缓存暴露到网络）"; ok=1 ;;
    esac
    if [[ ! $port =~ ^[0-9]+$ ]] || (( 10#${port:-0} < 1 || 10#${port:-0} > 65535 )); then
        _memcached_warn "MEMCACHED_PORT 必须是 1-65535 的整数：${port:-空}"
        ok=1
    fi
    if [[ ! $mem =~ ^[0-9]+$ ]] || (( 10#${mem:-0} < 1 || 10#${mem:-0} > 65536 )); then
        _memcached_warn "MEMCACHED_MEMORY_MB 必须是 1-65536 的整数：${mem:-空}"
        ok=1
    fi
    if [[ ! $max =~ ^[0-9]+$ ]] || (( 10#${max:-0} < 1 || 10#${max:-0} > 100000 )); then
        _memcached_warn "MEMCACHED_MAX_CONNECTIONS 必须是 1-100000 的整数：${max:-空}"
        ok=1
    fi
    if [[ ! $unit =~ ^[A-Za-z0-9_.@-]+$ ]]; then
        _memcached_warn "MEMCACHED_UNIT 含非法字符：${unit:-空}"
        ok=1
    fi
    if [[ ! $pkg =~ ^[A-Za-z0-9][A-Za-z0-9+._-]*$ ]]; then
        _memcached_warn "MEMCACHED_PKG 含非法字符：${pkg:-空}"
        ok=1
    fi
    case $dropin in
        /*) ;;
        *) _memcached_warn "MEMCACHED_DROPIN 必须是绝对路径：${dropin:-空}"; ok=1 ;;
    esac
    case $dropin in
        *[[:space:]]*) _memcached_warn "MEMCACHED_DROPIN 不能包含空白字符：$dropin"; ok=1 ;;
    esac
    if [[ -n $unit && $dropin != *"/${unit}.service.d/"* ]]; then
        _memcached_warn "MEMCACHED_DROPIN 必须位于 ${unit}.service.d/ 下，否则不会生效：$dropin"
        ok=1
    fi
    return $ok
}

# 渲染托管 drop-in 到 $1；调用前应先通过 memcached_validate_config。
# ExecStart= 先清空发行版 unit 里的旧命令行，再写入本脚本的固定参数。
memcached_render_dropin() {
    local dest=${1:-} bin='' user='' group=''
    [[ -n $dest ]] || return 1
    bin=$(memcached_bin)
    user=$(_memcached_service_user)
    group=$(_memcached_service_group)
    {
        printf '# %s\n' "${MANAGED_MARKER:-Managed by oneghost}"
        printf '# Memcached 本地缓存：由 oneghost 生成，重跑 install / refresh 会覆盖。\n'
        printf '# 用户自己的配置请写 /etc/memcached.conf、/etc/sysconfig/memcached\n'
        printf '# 或其它 drop-in，不要改本文件。\n\n'
        printf '[Service]\n'
        printf 'User=%s\n' "$user"
        printf 'Group=%s\n' "$group"
        printf 'ExecStart=\n'
        printf 'ExecStart=%s -m %s -p %s -l %s -c %s -U 0\n' \
            "$bin" "$MEMCACHED_MEMORY_MB" "$MEMCACHED_PORT" "$MEMCACHED_BIND_ADDRESS" "$MEMCACHED_MAX_CONNECTIONS"
        # -c（最大连接）调大时句柄上限必须跟上，否则超过 1024 后连接被静默丢弃：
        # 默认 LimitNOFILE=1024，这里按 max_connections + 512 余量写死。
        printf 'LimitNOFILE=%s\n' "$(( 10#${MEMCACHED_MAX_CONNECTIONS:-1024} + 512 ))"
        printf 'Restart=on-failure\n'
        printf 'RestartSec=3s\n'
    } >"$dest"
}

# ---------------------------------------------------------------------------
# 服务启停
# ---------------------------------------------------------------------------
_memcached_stop_disable() {
    local unit
    unit=$(memcached_unit)
    if command -v systemctl >/dev/null 2>&1 && declare -F has_systemd >/dev/null 2>&1 && has_systemd; then
        systemctl disable --now "$unit" >/dev/null 2>&1 && return 0
    elif command -v service >/dev/null 2>&1; then
        service "$unit" stop >/dev/null 2>&1 && return 0
    fi
    return 1
}

# 端口占用者是否就是 memcached 本身：是则允许后续 restart 接管端口。
_memcached_owner_is_self() {
    local owner=${1:-} exe comm
    exe=${owner#*|}; comm=${exe#*|}; exe=${exe%%|*}
    [[ ${comm,,} == *memcached* ]] && return 0
    [[ ${exe##*/} == memcached ]] && return 0
    return 1
}

# ---------------------------------------------------------------------------
# 安装（component_install_one 以 memcached_install <id> <ver> 调用）
# ---------------------------------------------------------------------------
memcached_install() {
    local id=${1:-memcached} ver=${2:-}
    local pkg unit dropin owned=0 had=0 owner='' tmp='' rc=0
    pkg=$(memcached_pkg)
    unit=$(memcached_unit)
    dropin=$(memcached_dropin)
    _memcached_step 'Memcached'

    if ! memcached_validate_config; then
        _memcached_die 'Memcached 配置无效：请按上方告警修正 config/versions.conf 后重跑'
        return 1
    fi

    _memcached_state_has memcached-pkg && owned=1
    memcached_present && had=1

    # 已有安装但不是本脚本托管：只确保服务在跑，不覆盖任何配置。
    if (( had == 1 && owned == 0 )); then
        if [[ ${DRY_RUN:-0} -eq 1 ]]; then
            _memcached_info "[dry-run] 检测到本机已有 Memcached：将沿用，不写托管 drop-in、不接管配置"
            return 0
        fi
        ver=$(_memcached_state_get memcached-version)
        [[ -n $ver ]] || ver=$(memcached_installed_version 2>/dev/null || printf '已安装')
        _memcached_warn "检测到本机已有 Memcached ${ver}：沿用现有服务与配置，不写托管 drop-in，也不接管为脚本托管"
        if declare -F service_start_soft >/dev/null 2>&1; then
            service_start_soft "$unit" || _memcached_warn "Memcached 服务 $unit 启动失败：请查看 systemctl status $unit"
        fi
        _memcached_info "Memcached ${ver}（沿用本机已有，未改动配置）"
        return 0
    fi

    # 端口占用检查：允许当前 memcached 自己占着（restart 会先停后起）。
    if declare -F ws_port_owner >/dev/null 2>&1; then
        owner=$(ws_port_owner "$MEMCACHED_PORT" 2>/dev/null || printf '')
        if [[ -n $owner ]] && ! _memcached_owner_is_self "$owner"; then
            _memcached_die "端口 ${MEMCACHED_PORT} 已被占用（${owner#*|*}）；请先停用占用进程，或在 versions.conf 改 MEMCACHED_PORT 后重跑"
            return 1
        fi
    fi

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        if (( had )); then
            _memcached_info "[dry-run] 已安装 Memcached 包：更新托管 drop-in 并重启服务"
        else
            _memcached_info "[dry-run] 将安装软件包 $pkg"
        fi
        _memcached_info "[dry-run] 将写入托管 drop-in：$dropin"
        _memcached_info "[dry-run] 监听 ${MEMCACHED_BIND_ADDRESS}:${MEMCACHED_PORT}，内存 ${MEMCACHED_MEMORY_MB} MB，最大连接 ${MEMCACHED_MAX_CONNECTIONS}"
        _memcached_info "[dry-run] 启用并启动 ${unit}（首装会被发行版 postinst 自动拉起，随后由 restart 接管）"
        return 0
    fi

    if (( had == 0 )); then
        if declare -F apt_update_once >/dev/null 2>&1; then
            apt_update_once || true
        fi
        if declare -F pkg_available >/dev/null 2>&1 && ! pkg_available "$pkg"; then
            if [[ ${OS_FAMILY:-} == rhel ]]; then
                _memcached_die "软件源中找不到 $pkg：RHEL / Rocky 可先启用 EPEL（dnf install epel-release）后重跑"
            else
                _memcached_die "软件源中找不到 $pkg：请检查系统源后重跑"
            fi
            return 1
        fi
        if declare -F pkg_install >/dev/null 2>&1; then
            pkg_install "$pkg" || return 1
        else
            _memcached_die '包管理模块未加载，无法安装 Memcached'
            return 1
        fi
        _memcached_state_set memcached-pkg "$pkg"
    fi

    if ! declare -F has_systemd >/dev/null 2>&1 || ! has_systemd; then
        _memcached_warn '非 systemd 环境：托管 drop-in 不会生效，Memcached 将按发行版默认配置启动；请手工确认只监听回环地址'
    fi

    tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-memcached.XXXXXX" 2>/dev/null) || {
        _memcached_die '无法创建 Memcached drop-in 临时文件'
        return 1
    }
    if ! memcached_render_dropin "$tmp"; then
        rm -f -- "$tmp" 2>/dev/null || true
        _memcached_die "渲染 Memcached drop-in 失败：$dropin"
        return 1
    fi
    if declare -F safe_install >/dev/null 2>&1; then
        safe_install "$tmp" "$dropin" 0644 || rc=$?
        # 3 = 目标是无托管标记的用户文件，只写了 .dist；交给下面的托管检查提示。
        if (( rc == 3 )); then rc=0; fi
    else
        mkdir -p -- "$(dirname "$dropin")" 2>/dev/null || rc=1
        if (( rc == 0 )); then install -m 0644 -- "$tmp" "$dropin" || rc=$?; fi
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    if (( rc != 0 )); then
        _memcached_die "写入 Memcached drop-in 失败：$dropin"
        return 1
    fi
    if ! _memcached_managed_file "$dropin"; then
        _memcached_die "Memcached drop-in 未被写入（检测到用户自定义文件，未覆盖）：$dropin"
        return 1
    fi

    _memcached_state_set memcached-dropin "$dropin"
    _memcached_state_set memcached-unit "$unit"

    if declare -F service_start_soft >/dev/null 2>&1; then
        if ! service_start_soft "$unit"; then
            # 启动失败时撤掉本次写入的 drop-in，避免留下一个已知起不来的覆盖配置。
            rm -f -- "$dropin" 2>/dev/null || true
            _memcached_stop_disable || true
            _memcached_state_del memcached-dropin
            _memcached_state_del memcached-unit
            if command -v systemctl >/dev/null 2>&1 && declare -F has_systemd >/dev/null 2>&1 && has_systemd; then
                systemctl daemon-reload >/dev/null 2>&1 || true
            fi
            _memcached_die "Memcached 服务启动失败：已移除本次写入的 drop-in；请查看 journalctl -u $unit 后重跑"
            return 1
        fi
    else
        _memcached_warn "未加载服务管理模块，请手工 systemctl enable --now $unit"
    fi

    ver=$(memcached_installed_version 2>/dev/null || printf 'unknown')
    _memcached_state_set memcached-version "$ver"
    _memcached_info "Memcached ${ver} 已就绪：监听 ${MEMCACHED_BIND_ADDRESS}:${MEMCACHED_PORT}（unit=$unit）"
    return 0
}

# ---------------------------------------------------------------------------
# 状态 / 报表 / 注册 / 帮助
# ---------------------------------------------------------------------------
memcached_status_line() {
    local ver state='未运行' unit bind port
    if ! memcached_present; then
        printf '未安装'
        return 0
    fi
    ver=$(memcached_installed_version 2>/dev/null || printf '')
    unit=$(memcached_unit)
    if command -v systemctl >/dev/null 2>&1; then
        state=$(ws_systemctl_probe is-active "$unit" 2>/dev/null || printf '未运行')
    elif command -v service >/dev/null 2>&1; then
        service "$unit" status >/dev/null 2>&1 && state='运行中' || state='未运行'
    fi
    bind=${MEMCACHED_BIND_ADDRESS:-127.0.0.1}
    port=${MEMCACHED_PORT:-11211}
    if memcached_managed; then
        printf 'Memcached %s  服务 %s  %s:%s（脚本托管）' \
            "${ver:-已安装（版本探测失败）}" "$state" "$bind" "$port"
    else
        printf 'Memcached %s  服务 %s（非本脚本托管）' \
            "${ver:-已安装（版本探测失败）}" "$state"
    fi
    return 0
}

memcached_report_lines() {
    local ver unit dropin
    memcached_present || return 0
    ver=$(memcached_installed_version 2>/dev/null || printf '未知版本')
    unit=$(memcached_unit)
    dropin=$(memcached_dropin)
    printf '版本 %s\n' "$ver"
    printf '监听 %s:%s（内存 %s MB，最大连接 %s）\n' \
        "${MEMCACHED_BIND_ADDRESS:-127.0.0.1}" "${MEMCACHED_PORT:-11211}" \
        "${MEMCACHED_MEMORY_MB:-64}" "${MEMCACHED_MAX_CONNECTIONS:-1024}"
    printf '服务 %s\n' "$unit"
    if memcached_managed; then
        printf '托管 drop-in %s\n' "$dropin"
    else
        printf '配置：本机既有安装，脚本未接管（%s 不存在或非托管）\n' "$dropin"
    fi
    return 0
}

memcached_register_components() {
    if ! declare -F component_register >/dev/null 2>&1; then
        _memcached_warn '组件注册表（lib/components.sh）未加载：跳过 Memcached 注册'
        return 1
    fi
    component_register memcached 'Memcached（本地缓存）' service \
        '' '' '' memcached_install 1
    return 0
}
