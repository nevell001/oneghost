#!/usr/bin/env bash
# ===========================================================================
# sysbaseline.sh —— 系统基线：sysctl / swap / 自动安全更新 / journald 上限
# ---------------------------------------------------------------------------
# 约定：
#   * sysctl 只写一个脚本托管文件（默认 /etc/sysctl.d/99-oneghost.conf），
#     不改编用户已有的 sysctl 配置；文件无托管标记时绝不覆盖。
#   * swap 只创建/启用脚本自己的 swapfile（默认 /swapfile.oneghost），
#     fstab 条目带托管标记；卸载时只删这一条，用户自己的 swap 配置不动。
#   * 自动安全更新只写托管 drop-in / 配置文件，且只做安全更新、不自动重启；
#     RHEL 系用 systemd drop-in 覆盖 dnf-automatic 的配置路径，不改发行版
#     /etc/dnf/automatic.conf。
#   * journald 上限只写托管 drop-in（默认 /etc/systemd/journald.conf.d/99-oneghost.conf），
#     JOURNAL_MAX_USE=none 时删除；卸载只清理带托管标记的文件。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] sysbaseline 模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# 路径（测试用环境变量覆盖，生产环境走默认值）
# ---------------------------------------------------------------------------
_sysbase_sysctl_file() { printf '%s' "${SYSBASE_SYSCTL_FILE:-/etc/sysctl.d/99-oneghost.conf}"; }
_sysbase_fstab_file() { printf '%s' "${SYSBASE_FSTAB:-/etc/fstab}"; }
_sysbase_swapfile() { printf '%s' "${SYSBASE_SWAPFILE:-/swapfile.oneghost}"; }
_sysbase_apt_conf() { printf '%s' "${SYSBASE_APT_CONF:-/etc/apt/apt.conf.d/99-oneghost-security}"; }
_sysbase_dnf_conf() { printf '%s' "${SYSBASE_DNF_CONF:-/etc/dnf/automatic.conf.oneghost}"; }
_sysbase_dnf_dropin() { printf '%s' "${SYSBASE_DNF_DROPIN:-/etc/systemd/system/dnf-automatic.service.d/99-oneghost.conf}"; }
_sysbase_journald_dropin() { printf '%s' "${SYSBASE_JOURNALD_DROPIN:-/etc/systemd/journald.conf.d/99-oneghost.conf}"; }

_sysbase_dnf_bin() {
    local b
    b=$(command -v dnf-automatic 2>/dev/null || true)
    printf '%s' "${b:-/usr/bin/dnf-automatic}"
}

_sysbase_managed_file() {
    [[ -f ${1:-} ]] && grep -qF "${MANAGED_MARKER:-Managed by oneghost}" "$1" 2>/dev/null
}

# 只删除带托管标记的文件；用户自己的同名文件原样保留。
_sysbase_remove_managed_file() {
    local file=$1 label=${2:-托管文件}
    _sysbase_managed_file "$file" || return 0
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将删除${label}：$file"
        return 0
    fi
    if rm -f -- "$file"; then
        log_info "已删除${label}：$file"
    else
        log_warn "删除失败：$file"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# sysctl
# ---------------------------------------------------------------------------
# Redis 启动时若检测到 vm.overcommit_memory=0 会打印告警并建议改成 1；这是 Redis
# 专有的内核行为需求，对没有 Redis 的机器没必要：overcommit 检查关掉后，同机其它
# 服务拿到内存不足时可能在写入时才被 OOM 杀掉，而不是在分配时失败。
_sysbase_wants_overcommit() {
    local want=${SYSCTL_OVERCOMMIT_FOR_REDIS:-auto}
    case $want in
        no|NO|false|0) return 1 ;;
        auto) ;;
        *) return 0 ;;          # yes / on / true / 1：一律开启
    esac
    # auto：只在本次要装 Redis、或本机已有 Redis 时开启
    case " ${OG_PLAN_COMPS:-} " in *" redis "*) return 0 ;; esac
    # OPT 关联数组由主入口声明；单测 / 只读调用里可能不存在，不能直接展开
    if declare -p OPT >/dev/null 2>&1; then
        case ${OPT[components]:-} in *redis*) return 0 ;; esac
    fi
    if declare -F redis_present >/dev/null 2>&1 && redis_present; then
        return 0
    fi
    return 1
}

_sysbase_sysctl_content() {
    printf '# %s — DO NOT EDIT\n' "${MANAGED_MARKER:-Managed by oneghost}"
    printf '# 系统基线：Nginx 高并发与文件句柄（Redis 相关的 overcommit 按需追加）\n'
    if _sysbase_wants_overcommit; then
        printf 'vm.overcommit_memory = 1\n'
    fi
    printf 'net.core.somaxconn = 65535\n'
    # Nginx listen backlog 已放到 65535；SYN 队列不跟上，突发连接仍会在握手阶段丢。
    printf 'net.ipv4.tcp_max_syn_backlog = 65535\n'
    # 网卡收包队列：单队列网卡（虚拟机 / 云主机常见）默认 1000 包，突发会丢包。
    printf 'net.core.netdev_max_backlog = 16384\n'
    # 临时端口范围放大，高并发出站连接（PHP 连外部 API / 数据库）不易耗尽。
    printf 'net.ipv4.ip_local_port_range = 10240 65000\n'
    # TIME_WAIT 复用：服务端短连接多、或在 NAT 后面时能明显减少端口耗尽。
    printf 'net.ipv4.tcp_tw_reuse = 1\n'
    # 同一文件里遇到内核不支持的键（极老内核没有 bbr）会让 sysctl -p 中止，
    # 用 `-` 前缀标成「允许失败」，其余键仍会生效。

    # 建连与拥塞：网络抖动（移动端 / 跨境）下默认初值 10 太小，缓慢起步会拖慢首屏。
    printf 'net.ipv4.tcp_slow_start_after_idle = 0\n'
    printf 'net.ipv4.tcp_fastopen = 3\n'
    # 弱网丢包时 BBR 比 cubic 稳定，内核 5.4+ 均可用。
    printf -- '-net.ipv4.tcp_congestion_control = bbr\n'
    printf -- '-net.core.default_qdisc = fq\n'
    printf 'fs.file-max = 1048576\n'
    printf 'vm.swappiness = 10\n'
    # PHP / JDK / 数据库常见的 mmap 上限（Elasticsearch / 大库备份会撞到）。
    printf 'vm.max_map_count = 262144\n'
}

sysbase_apply_sysctl() {
    local file tmp
    file=$(_sysbase_sysctl_file)
    if ! is_true "${SYSCTL_TUNE:-yes}"; then
        _sysbase_remove_managed_file "$file" '系统基线 sysctl'
        log_info '系统基线 sysctl：已关闭（SYSCTL_TUNE=no）'
        return 0
    fi
    tmp=$(mktemp) || return 1
    _sysbase_sysctl_content >"$tmp" || { rm -f -- "$tmp"; return 1; }
    safe_install "$tmp" "$file" 0644 || [[ $? -eq 3 ]] || { rm -f -- "$tmp"; return 1; }
    rm -f -- "$tmp"

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将应用 sysctl：$file"
        return 0
    fi
    if ! _sysbase_managed_file "$file"; then
        log_warn "检测到用户自定义 sysctl 文件，未应用脚本基线：$file"
        return 0
    fi
    if ! command -v sysctl >/dev/null 2>&1; then
        log_warn '缺少 sysctl 命令：配置已写入，但未立即生效'
        return 0
    fi
    if run_nofail sysctl -p "$file"; then
        log_info "系统基线 sysctl 已应用：$file"
    else
        log_warn "sysctl -p $file 失败：配置已写入，重启后生效"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# swap
# ---------------------------------------------------------------------------
# 返回 MiB；裸数字按 MB 解释。格式错误或 0 返回 1。
_sysbase_size_mb() {
    local s=${1:-} num unit mb
    [[ $s =~ ^([0-9]+)([KkMmGgTt]?)$ ]] || return 1
    num=${BASH_REMATCH[1]}
    unit=${BASH_REMATCH[2]}
    case ${unit:-M} in
        ''|M|m) mb=$num ;;
        K|k)    mb=$(( (num + 1023) / 1024 )) ;;
        G|g)    mb=$(( num * 1024 )) ;;
        T|t)    mb=$(( num * 1024 * 1024 )) ;;
    esac
    (( mb > 0 )) || return 1
    printf '%s' "$mb"
}

_sysbase_swap_active() {
    local file=$1
    [[ -r /proc/swaps ]] || return 1
    awk -v f="$file" 'NR > 1 && $1 == f { found = 1 } END { exit !found }' /proc/swaps
}

_sysbase_fstab_swap_line() {
    printf '%s none swap sw 0 0 # %s\n' "$1" "${MANAGED_MARKER:-Managed by oneghost}"
}

# 追加托管 swap 条目；已有同文件的托管条目时先去掉再写，保证只有一条。
_sysbase_fstab_ensure() {
    local swap=$1 fstab line tmp count
    fstab=$(_sysbase_fstab_file)
    line=$(_sysbase_fstab_swap_line "$swap")
    [[ -f $fstab ]] || { log_warn "未找到 $fstab，swap 条目未持久化"; return 1; }
    count=$(awk -v f="$swap" -v m="${MANAGED_MARKER:-Managed by oneghost}" \
        'index($0, f) && index($0, m) { n++ } END { print n + 0 }' "$fstab")
    if [[ $count == 1 ]] && grep -Fxq -- "$line" "$fstab"; then
        return 0
    fi

    # 同一 swapfile 的非托管条目：保留用户配置，不再追加，避免 fstab 重复挂载。
    if [[ $count == 0 ]] && awk -v f="$swap" \
        'NF >= 3 && $1 == f && $3 == "swap" { found = 1 } END { exit !found }' "$fstab"; then
        log_warn "$fstab 已有 $swap 的非托管 swap 条目，保留用户配置，不再追加"
        return 0
    fi
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将写入 $fstab：$line"
        return 0
    fi
    backup_path "$fstab" >/dev/null || return 1
    tmp=$(mktemp) || return 1
    if ! awk -v f="$swap" -v m="${MANAGED_MARKER:-Managed by oneghost}" \
        '!(index($0, f) && index($0, m))' "$fstab" >"$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    printf '%s\n' "$line" >>"$tmp"
    chmod --reference="$fstab" "$tmp" 2>/dev/null || true
    if cat "$tmp" >"$fstab"; then
        log_info "已写入 swap 持久化条目：$fstab"
    else
        rm -f -- "$tmp"
        log_warn "写入 $fstab 失败"
        return 1
    fi
    rm -f -- "$tmp"
    return 0
}

_sysbase_fstab_remove() {
    local swap=$1 fstab tmp
    fstab=$(_sysbase_fstab_file)
    [[ -f $fstab ]] || return 0
    awk -v f="$swap" -v m="${MANAGED_MARKER:-Managed by oneghost}" \
        'index($0, f) && index($0, m) { found = 1 } END { exit !found }' "$fstab" || return 0
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将从 $fstab 移除托管 swap 条目：$swap"
        return 0
    fi
    backup_path "$fstab" >/dev/null || return 1
    tmp=$(mktemp) || return 1
    if ! awk -v f="$swap" -v m="${MANAGED_MARKER:-Managed by oneghost}" \
        '!(index($0, f) && index($0, m))' "$fstab" >"$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    chmod --reference="$fstab" "$tmp" 2>/dev/null || true
    if cat "$tmp" >"$fstab"; then
        log_info "已移除 fstab 托管 swap 条目：$swap"
    else
        log_warn "更新 $fstab 失败"
    fi
    rm -f -- "$tmp"
    return 0
}

sysbase_apply_swap() {
    local size=${SWAP_SIZE:-} mb file
    if [[ -z $size || $size == 0 ]]; then
        log_info '系统基线 swap：未启用（SWAP_SIZE 为空）'
        return 0
    fi
    mb=$(_sysbase_size_mb "$size") || {
        log_warn "SWAP_SIZE 格式无效：$size（示例 2G，留空表示不创建）"
        return 0
    }
    file=$(_sysbase_swapfile)
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将创建/启用 ${mb}MB swapfile：$file，并写入 $(_sysbase_fstab_file)"
        return 0
    fi

    if [[ ! -e $file ]]; then
        mkdir -p "$(dirname "$file")" || { log_warn "无法创建 swapfile 目录：$(dirname "$file")"; return 0; }
        if ! run_nofail fallocate -l "${mb}M" "$file"; then
            log_warn 'fallocate 创建 swapfile 失败，改用 dd'
            if ! run_nofail dd if=/dev/zero of="$file" bs=1M count="$mb" status=none; then
                rm -f -- "$file"
                log_warn "创建 swapfile 失败：$file"
                return 0
            fi
        fi
        chmod 600 "$file" 2>/dev/null || true
        if ! run_nofail mkswap "$file"; then
            rm -f -- "$file"
            log_warn "mkswap 失败：$file（已删除未格式化的文件）"
            return 0
        fi
    else
        local actual want
        actual=$(stat -c %s "$file" 2>/dev/null || printf '0')
        want=$((mb * 1024 * 1024))
        if (( actual != want )); then
            log_warn "已有 swapfile 大小为 ${actual} 字节，与 SWAP_SIZE=${size} 不一致：保留现有文件，不重新格式化"
        fi
    fi

    if _sysbase_swap_active "$file"; then
        log_info "swap 已启用，跳过：$file"
    elif run_nofail swapon "$file"; then
        log_info "已启用 swap：$file（目标 ${mb}MB）"
    else
        # fallocate 在部分文件系统（Btrfs / fd 形式）上产出的文件含空洞，
        # swapon 会以 "swapon failed: Invalid argument" 拒绝；用 dd 实写一遍重试。
        log_warn "swapon $file 失败，改用 dd 实写重试"
        rm -f -- "$file" 2>/dev/null || true
        if ! run_nofail dd if=/dev/zero of="$file" bs=1M count="$mb" status=none; then
            rm -f -- "$file" 2>/dev/null || true
            log_warn "创建 swapfile 失败（dd）：$file"
            return 0
        fi
        chmod 600 "$file" 2>/dev/null || true
        if ! run_nofail mkswap "$file"; then
            rm -f -- "$file" 2>/dev/null || true
            log_warn "mkswap 失败：$file（已删除未格式化的文件）"
            return 0
        fi
        if ! run_nofail swapon "$file"; then
            log_warn "swapon $file 仍失败：请检查文件大小与内核支持（手工命令：swapon $file）"
            return 0
        fi
        log_info "已启用 swap：$file（dd 实写，目标 ${mb}MB）"
    fi
    _sysbase_fstab_ensure "$file" || log_warn 'swap 持久化条目写入失败：重启后可能不再启用'
    state_set sysbase-swapfile "$file"
    state_set sysbase-swap-size "$size"
    return 0
}

sysbase_swap_managed() {
    local file rec fstab
    file=$(_sysbase_swapfile)
    rec=$(state_get sysbase-swapfile 2>/dev/null || true)
    [[ -n $rec ]] && file=$rec
    if state_has sysbase-swapfile; then
        return 0
    fi
    fstab=$(_sysbase_fstab_file)
    [[ -f $fstab ]] || return 1
    awk -v f="$file" -v m="${MANAGED_MARKER:-Managed by oneghost}" \
        'index($0, f) && index($0, m) { found = 1 } END { exit !found }' "$fstab"
}

# 卸载 / 关闭：只处理脚本自己的 swapfile 与带托管标记的 fstab 条目。
sysbase_remove_swap() {
    local file rec
    file=$(_sysbase_swapfile)
    rec=$(state_get sysbase-swapfile 2>/dev/null || true)
    [[ -n $rec ]] && file=$rec
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将关闭 swap、移除托管 fstab 条目并删除：$file"
        return 0
    fi
    if _sysbase_swap_active "$file"; then
        if run_nofail swapoff "$file"; then
            log_info "已关闭 swap：$file"
        else
            log_warn "swapoff $file 失败，请手工检查"
        fi
    fi
    _sysbase_fstab_remove "$file"
    if [[ -f $file ]] && { state_has sysbase-swapfile || [[ $file == *.oneghost ]]; }; then
        if rm -f -- "$file"; then
            log_info "已删除 swapfile：$file"
        else
            log_warn "删除 swapfile 失败：$file"
        fi
    fi
    [[ -n ${STATE_DIR:-} ]] && rm -f -- \
        "$STATE_DIR/state/$(state_key sysbase-swapfile)" \
        "$STATE_DIR/state/$(state_key sysbase-swap-size)"
    return 0
}

# ---------------------------------------------------------------------------
# 自动安全更新
# ---------------------------------------------------------------------------
_sysbase_security_apt_content() {
    printf '# %s — DO NOT EDIT\n' "${MANAGED_MARKER:-Managed by oneghost}"
    printf 'APT::Periodic::Update-Package-Lists "1";\n'
    printf 'APT::Periodic::Unattended-Upgrade "1";\n'
    printf 'Unattended-Upgrade::Automatic-Reboot "false";\n'
    printf 'Unattended-Upgrade::Origins-Pattern {\n'
    printf '%s\n' '        "origin=Debian,codename=${distro_codename},label=Debian-Security";'
    printf '%s\n' '        "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";'
    printf '%s\n' '        "origin=Ubuntu,archive=${distro_codename}-security";'
    printf '};\n'
}

_sysbase_security_dnf_content() {
    printf '# %s — DO NOT EDIT\n' "${MANAGED_MARKER:-Managed by oneghost}"
    printf '[commands]\n'
    printf 'upgrade_type = security\n'
    printf 'apply_updates = yes\n'
    printf 'reboot = never\n'
}

_sysbase_security_dnf_dropin() {
    printf '# %s — DO NOT EDIT\n' "${MANAGED_MARKER:-Managed by oneghost}"
    printf '[Service]\n'
    printf 'ExecStart=\n'
    printf 'ExecStart=%s %s --timer\n' "$(_sysbase_dnf_bin)" "$(_sysbase_dnf_conf)"
}

sysbase_security_managed() {
    _sysbase_managed_file "$(_sysbase_apt_conf)" && return 0
    _sysbase_managed_file "$(_sysbase_dnf_conf)" && return 0
    _sysbase_managed_file "$(_sysbase_dnf_dropin)" && return 0
    [[ -n $(state_get sysbase-security 2>/dev/null || true) ]]
}

sysbase_remove_security_updates() {
    local kind timer changed=0
    kind=$(state_get sysbase-security 2>/dev/null || true)
    timer=$(state_get sysbase-security-timer 2>/dev/null || true)
    if _sysbase_managed_file "$(_sysbase_apt_conf)"; then
        _sysbase_remove_managed_file "$(_sysbase_apt_conf)" '自动安全更新配置（APT）'
        changed=1
    fi
    if _sysbase_managed_file "$(_sysbase_dnf_conf)"; then
        _sysbase_remove_managed_file "$(_sysbase_dnf_conf)" '自动安全更新配置（dnf）'
        changed=1
    fi
    if _sysbase_managed_file "$(_sysbase_dnf_dropin)"; then
        _sysbase_remove_managed_file "$(_sysbase_dnf_dropin)" 'dnf-automatic systemd drop-in'
        changed=1
    fi
    if [[ $kind == dnf-automatic && $timer == owned ]] && has_systemd; then
        if [[ ${DRY_RUN:-0} -eq 1 ]]; then
            log_info '[dry-run] 将停止并禁用 dnf-automatic.timer'
        else
            run_nofail systemctl disable --now dnf-automatic.timer || true
        fi
        changed=1
    fi
    if (( changed )) && [[ ${DRY_RUN:-0} -eq 0 ]] && has_systemd; then
        run_nofail systemctl daemon-reload || true
    fi
    [[ -n ${STATE_DIR:-} ]] && rm -f -- \
        "$STATE_DIR/state/$(state_key sysbase-security)" \
        "$STATE_DIR/state/$(state_key sysbase-security-timer)"
    return 0
}

sysbase_apply_security_updates() {
    local pkg file tmp
    if ! is_true "${AUTO_SECURITY_UPDATES:-no}"; then
        sysbase_remove_security_updates
        log_info '自动安全更新：未启用（AUTO_SECURITY_UPDATES=no）'
        return 0
    fi
    [[ -n ${PKG_MGR:-} ]] || ensure_os
    case ${PKG_MGR:-} in
        apt)     pkg=unattended-upgrades ;;
        dnf|yum) pkg=dnf-automatic ;;
        *)       log_warn "未知包管理器（${PKG_MGR:-空}），跳过自动安全更新"; return 0 ;;
    esac

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将安装 $pkg，并配置仅安全更新、不自动重启"
        return 0
    fi
    if ! pkg_installed "$pkg"; then
        log_info "安装自动安全更新工具：$pkg"
        if ! run_nofail pkg_install_raw "$pkg"; then
            log_warn "安装 $pkg 失败，自动安全更新未启用"
            return 0
        fi
    fi

    if [[ $pkg == unattended-upgrades ]]; then
        file=$(_sysbase_apt_conf)
        tmp=$(mktemp) || return 1
        _sysbase_security_apt_content >"$tmp"
        safe_install "$tmp" "$file" 0644 || [[ $? -eq 3 ]] || { rm -f -- "$tmp"; return 1; }
        rm -f -- "$tmp"
        if ! _sysbase_managed_file "$file"; then
            log_warn "$file 已存在且无托管标记，未启用自动安全更新"
            return 0
        fi
        if has_systemd; then
            run_nofail systemctl enable --now unattended-upgrades.service || \
                log_warn '启用 unattended-upgrades.service 失败'
            run_nofail systemctl enable --now apt-daily.timer || true
            run_nofail systemctl enable --now apt-daily-upgrade.timer || true
        else
            log_info '未检测到 systemd：配置已写入，apt 定时器启用后生效'
        fi
    else
        tmp=$(mktemp) || return 1
        _sysbase_security_dnf_content >"$tmp"
        safe_install "$tmp" "$(_sysbase_dnf_conf)" 0644 || [[ $? -eq 3 ]] || { rm -f -- "$tmp"; return 1; }
        rm -f -- "$tmp"
        tmp=$(mktemp) || return 1
        _sysbase_security_dnf_dropin >"$tmp"
        safe_install "$tmp" "$(_sysbase_dnf_dropin)" 0644 || [[ $? -eq 3 ]] || { rm -f -- "$tmp"; return 1; }
        rm -f -- "$tmp"
        if ! _sysbase_managed_file "$(_sysbase_dnf_dropin)"; then
            log_warn 'dnf-automatic drop-in 已存在且无托管标记，未启用自动安全更新'
            return 0
        fi
        if has_systemd; then
            if systemctl is-enabled --quiet dnf-automatic.timer 2>/dev/null; then
                state_set sysbase-security-timer preexisting
            else
                state_set sysbase-security-timer owned
            fi
            run_nofail systemctl daemon-reload || true
            run_nofail systemctl enable --now dnf-automatic.timer || \
                log_warn '启用 dnf-automatic.timer 失败'
        else
            log_info '未检测到 systemd：dnf-automatic 配置已写入，服务启用后生效'
        fi
    fi
    state_set sysbase-security "$pkg"
    log_info "自动安全更新已启用：$pkg（仅安全更新，不自动重启）"
    return 0
}

# ---------------------------------------------------------------------------
# journald 持久日志上限
# ---------------------------------------------------------------------------
# Node / Java 应用（stdout/stderr）、Redis 等都写 journald；默认上限是 /var 的
# 10%（最多 4G），大盘机器上相当于没有上限。这里只写托管 drop-in，限制
# SystemMaxUse，并在改完后 vacuum 一次让新上限对已有归档立即生效。
journald_managed() {
    _sysbase_managed_file "$(_sysbase_journald_dropin)"
}

_sysbase_journald_content() {
    printf '# %s — DO NOT EDIT\n' "${MANAGED_MARKER:-Managed by oneghost}"
    printf '# 系统基线：限制 journald 持久日志体积，避免应用 / 系统日志涨满磁盘\n'
    printf '[Journal]\n'
    printf 'SystemMaxUse=%s\n' "$1"
}

sysbase_apply_journald() {
    local file dir value tmp rc=0
    file=$(_sysbase_journald_dropin)
    # 用 ${VAR-默认} 而不是 ${VAR:-默认}：显式设空串表示「不启用脚本上限」，
    # 与未设置（老配置）走 500M 默认区分开。
    value=${JOURNAL_MAX_USE-500M}
    case $value in
        ''|none|NONE|None|off|OFF|Off)
            if journald_managed; then
                _sysbase_remove_managed_file "$file" 'journald 日志上限'
                if [[ ${DRY_RUN:-0} -eq 0 ]] && has_systemd \
                   && ws_systemctl_probe is-active --quiet systemd-journald 2>/dev/null; then
                    run_nofail systemctl restart systemd-journald \
                        || log_warn '重启 systemd-journald 失败：上限配置已删除，重启后恢复发行版默认'
                fi
            fi
            log_info 'journald 日志上限：未启用（JOURNAL_MAX_USE 为空 / none）'
            return 0
            ;;
    esac
    if [[ ! $value =~ ^[0-9]+([KMGTP]?)$ ]]; then
        log_warn "JOURNAL_MAX_USE=$value 非法（正整数 + K/M/G/T/P 单位，或 none），回退 500M"
        value=500M
    fi
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将写入 journald 上限：$file（SystemMaxUse=$value）"
        return 0
    fi
    dir=$(dirname -- "$file")
    mkdir -p "$dir" 2>/dev/null || { log_error "无法创建 journald drop-in 目录：$dir"; return 1; }
    tmp=$(mktemp) || return 1
    _sysbase_journald_content "$value" >"$tmp" || { rm -f -- "$tmp"; return 1; }
    safe_install "$tmp" "$file" 0644
    rc=$?
    rm -f -- "$tmp"
    if (( rc == 3 )); then
        log_warn "检测到用户自定义 journald drop-in，未应用脚本上限：$file"
        return 0
    elif (( rc != 0 )); then
        log_error "写入 journald 上限失败：$file"
        return 1
    fi
    if ! has_systemd; then
        log_info "journald 上限已写入：SystemMaxUse=$value（非 systemd 环境，暂不生效）"
        return 0
    fi
    if ws_systemctl_probe is-active --quiet systemd-journald 2>/dev/null; then
        # journald 的 reload 会重新读 journald.conf.d；老版本没有 ExecReload 时退回 restart
        run_nofail systemctl reload systemd-journald \
            || run_nofail systemctl restart systemd-journald \
            || log_warn '重载 systemd-journald 失败：配置已写入，重启后生效'
        if [[ $value != 0 ]] && command -v journalctl >/dev/null 2>&1; then
            run_nofail journalctl --vacuum-size="$value" \
                || log_warn "journalctl --vacuum-size=$value 失败：旧归档会在下次轮转时清理"
        fi
    else
        log_warn 'systemd-journald 未运行：上限配置已写入，服务启动后生效'
    fi
    log_info "journald 持久日志上限已设置：SystemMaxUse=$value"
    return 0
}

# ---------------------------------------------------------------------------
# 入口：install / refresh 共用；每项失败只告警，不阻断其它项
# ---------------------------------------------------------------------------
sysbase_apply_all() {
    log_step '系统基线：sysctl / swap / 自动安全更新 / journald 上限'
    sysbase_apply_sysctl || log_warn '系统基线 sysctl 配置失败'
    sysbase_apply_swap || log_warn '系统基线 swap 配置失败'
    sysbase_apply_security_updates || log_warn '自动安全更新配置失败'
    sysbase_apply_journald || log_warn 'journald 日志上限配置失败'
    return 0
}
