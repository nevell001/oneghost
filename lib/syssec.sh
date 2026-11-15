#!/usr/bin/env bash
# ===========================================================================
# 系统安全适配：防火墙放行 + SELinux（安装期写入，预检只读）
# ---------------------------------------------------------------------------
# 目标机是 RHEL/Rocky 时，默认 firewalld 只放行 SSH、SELinux 为 enforcing：
#   * 80/443 不放行 → 安装成功但站点不可达；
#   * PHP-FPM(httpd_t) 连本机 MySQL → 需要 httpd_can_network_connect_db。
# 这里只做「让这套 Web 栈能用」的最小改动，失败只告警，不阻断安装。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] webstack 安全适配模块只能在 bash 下加载。' >&2
    exit 1
fi

syssec_firewall_backend() {
    local out=''
    if command -v firewall-cmd >/dev/null 2>&1; then
        out=$(systemctl is-active firewalld 2>/dev/null || true)
        [[ $out == active ]] && { printf firewalld; return 0; }
    fi
    if command -v ufw >/dev/null 2>&1; then
        out=$(ufw status 2>/dev/null || true)
        text_has '^Status:[[:space:]]+active' "$out" && { printf ufw; return 0; }
    fi
    printf none
}

# 只读：80/443 是否都已放行。返回 0=已放行，1=有缺口，2=无活动防火墙。
syssec_firewall_web_allowed() {
    local be out h=0 s=0
    be=$(syssec_firewall_backend)
    case $be in
        firewalld)
            firewall-cmd --permanent --query-service=http >/dev/null 2>&1 && h=1
            firewall-cmd --permanent --query-service=https >/dev/null 2>&1 && s=1
            (( h && s )) && return 0
            return 1 ;;
        ufw)
            out=$(ufw status 2>/dev/null || true)
            text_has '(^|[[:space:]])80(/tcp)?([[:space:]]|$)' "$out" && h=1
            text_has '(^|[[:space:]])443(/tcp)?([[:space:]]|$)' "$out" && s=1
            (( h && s )) && return 0
            return 1 ;;
        *) return 2 ;;
    esac
}

syssec_firewall_status_text() {
    local be
    be=$(syssec_firewall_backend)
    case $be in
        firewalld)
            if syssec_firewall_web_allowed; then
                printf 'firewalld：http/https 已放行'
            else
                printf 'firewalld：http 或 https 未放行'
            fi ;;
        ufw)
            if syssec_firewall_web_allowed; then
                printf 'ufw：80/443 已放行'
            else
                printf 'ufw：80/443 未全部放行'
            fi ;;
        *) printf '未检测到活动的 firewalld / ufw（云安全组 / nftables 需自行放行 80/443）' ;;
    esac
}

# 安装/建站/HTTPS 时调用：按需放行 80/443。
# 返回 0=无需处理或已放行，1=检测到防火墙但放行失败（调用方只告警）。
syssec_firewall_open_web() {
    local be missing=0 svc
    be=$(syssec_firewall_backend)
    [[ $be == none ]] && { log_info '未检测到活动的 firewalld / ufw，跳过防火墙放行'; return 0; }
    if ! is_true "${FIREWALL_AUTO_OPEN:-yes}"; then
        log_warn "检测到 $be，但 FIREWALL_AUTO_OPEN 未开启：请自行放行 80/443"
        return 0
    fi
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将放行 $be 的 80/443"
        return 0
    fi
    case $be in
        firewalld)
            for svc in http https; do
                firewall-cmd --permanent --query-service="$svc" >/dev/null 2>&1 && continue
                if firewall-cmd --permanent --add-service="$svc" >/dev/null 2>&1; then
                    missing=1
                    log_info "firewalld：已永久放行 $svc"
                else
                    log_warn "firewalld：放行 $svc 失败，请手工执行 firewall-cmd --permanent --add-service=$svc"
                fi
            done
            if (( missing )); then
                run_nofail firewall-cmd --reload || log_warn 'firewalld reload 失败，规则可能未即时生效'
            fi ;;
        ufw)
            # ufw allow 是幂等的：重复执行只会提示 Skipping adding existing rule
            if run_nofail ufw allow 80/tcp && run_nofail ufw allow 443/tcp; then
                log_info 'ufw：已放行 80/443'
            else
                log_warn 'ufw：放行 80/443 失败，请手工执行 ufw allow 80,443/tcp'
            fi ;;
    esac
    return 0
}

syssec_selinux_state() {
    if command -v getenforce >/dev/null 2>&1; then
        getenforce 2>/dev/null || printf 'Unknown'
    else
        printf 'Disabled'
    fi
}

syssec_selinux_enforcing() {
    [[ $(syssec_selinux_state) == Enforcing ]]
}

# 只读：httpd_can_network_connect_db 的 on/off；未知输出 unknown。
syssec_selinux_db_boolean() {
    local out=''
    command -v getsebool >/dev/null 2>&1 || { printf 'unknown'; return 1; }
    out=$(getsebool httpd_can_network_connect_db 2>/dev/null || true)
    case $out in
        *'--> on'*)  printf 'on' ;;
        *'--> off'*) printf 'off' ;;
        *)           printf 'unknown'; return 1 ;;
    esac
}

# PHP-FPM 连本机数据库 + 站点目录打标签。失败只告警。
syssec_selinux_apply() {
    local state bool
    state=$(syssec_selinux_state)
    [[ $state == Enforcing ]] || return 0
    if ! is_true "${SELINUX_AUTO_ADAPT:-yes}"; then
        log_warn 'SELinux 处于 Enforcing，但 SELINUX_AUTO_ADAPT 未开启：请自行设置布尔值与站点标签'
        return 0
    fi
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info '[dry-run] 将设置 SELinux：httpd_can_network_connect_db=on，并为站点根目录打 httpd_sys_content_t'
        return 0
    fi
    bool=$(syssec_selinux_db_boolean)
    if [[ $bool != on ]]; then
        if command -v setsebool >/dev/null 2>&1; then
            if run_nofail setsebool -P httpd_can_network_connect_db on; then
                log_info 'SELinux：已开启 httpd_can_network_connect_db（PHP 连本机数据库）'
            else
                log_warn 'SELinux：设置 httpd_can_network_connect_db 失败；PHP 可能无法连数据库，请手工执行 setsebool -P httpd_can_network_connect_db on'
            fi
        else
            log_warn 'SELinux：缺少 setsebool，无法开启 httpd_can_network_connect_db'
        fi
    fi
    return 0
}

# 为站点根目录设置持久化文件上下文并立即恢复标签。
syssec_selinux_label_root() {
    local root=${1:-}
    [[ -n $root ]] || return 0
    syssec_selinux_enforcing || return 0
    is_true "${SELINUX_AUTO_ADAPT:-yes}" || return 0
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将设置 SELinux 标签：$root → httpd_sys_content_t"
        return 0
    fi
    if command -v semanage >/dev/null 2>&1; then
        semanage fcontext -a -t httpd_sys_content_t "${root}(/.*)?" >/dev/null 2>&1 || \
            semanage fcontext -m -t httpd_sys_content_t "${root}(/.*)?" >/dev/null 2>&1 || \
            log_warn "SELinux：登记 $root 的 httpd_sys_content_t 失败"
    else
        log_warn 'SELinux：缺少 semanage，站点目录标签只能临时用 chcon；建议安装 policycoreutils-python-utils'
    fi
    if command -v restorecon >/dev/null 2>&1; then
        run_nofail restorecon -R "$root" || log_warn "SELinux：restorecon $root 失败"
    else
        log_warn 'SELinux：缺少 restorecon，站点目录标签可能未生效'
    fi
    return 0
}
