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
    printf '%s\n' '[FAIL] OneGhost 安全适配模块只能在 bash 下加载。' >&2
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

# ufw status 里某端口是否存在「放行入站」规则。
# 简式输出（ufw status）是 "80/tcp ALLOW Anywhere"（没有 IN），verbose 才有
# "ALLOW IN"；只匹配端口数字则会把 DENY 行当放行。因此同时满足：
# 端口匹配 + 有独立的 ALLOW 词 + 不含 DENY/REJECT/BLOCK + 不是 ALLOW OUT。
_syssec_ufw_port_allowed() {
    local out=$1 port=$2
    printf '%s\n' "$out" | awk -v p="$port" '
        $0 ~ "(^|[^0-9])" p "(/tcp)?([[:space:]]|$)" \
        && $0 ~ /(^|[[:space:]])ALLOW([[:space:]]|$)/ \
        && $0 !~ /(DENY|REJECT|BLOCK)/ \
        && $0 !~ /ALLOW[[:space:]]+OUT/ { found = 1 }
        END { exit !found }'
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
            _syssec_ufw_port_allowed "$out" 80 && h=1
            _syssec_ufw_port_allowed "$out" 443 && s=1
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

# 只读：所有 LISTEN 的 端口|地址（地址去掉 IPv6 方括号）。ss 不可用时返回空。
syssec_listen_summary() {
    command -v ss >/dev/null 2>&1 || return 0
    ss -lntH 2>/dev/null | awk '
        {
            addr = $4
            n = split(addr, a, ":")
            if (n < 2) next
            port = a[n]
            if (port !~ /^[0-9]+$/) next
            host = addr
            sub(":" port "$", "", host)
            gsub(/^\[/, "", host)
            gsub(/\]$/, "", host)
            print port "|" host
        }' | awk '!seen[$0]++'
}

# 敏感端口绑到非回环地址：放行 80/443 时一并暴露，需要在动作前显著提醒。
# 33060 是 MySQL X Protocol：它不跟随 bind-address，必须单独点名。
syssec_sensitive_listeners() {
    syssec_listen_summary | awk -F'|' '
        $1 == "3306" || $1 == "33060" || $1 == "5432" || $1 == "6379" || $1 == "11211" || $1 == "27017" {
            host = $2
            loop = 0
            if (host ~ /^127\./) loop = 1
            else if (host == "::1") loop = 1
            else if (host ~ /^::ffff:127\./) loop = 1
            if (!loop) print
        }'
}

_syssec_warn_exposure() {
    local rows row port host
    rows=$(syssec_sensitive_listeners)
    [[ -n $rows ]] || return 0
    log_warn '################ 安全警告 ################'
    log_warn '检测到数据库 / 缓存等敏感服务监听在非回环地址：'
    while IFS='|' read -r port host; do
        [[ -n $port ]] || continue
        log_warn "  - ${host}:${port}（通常是 MySQL/PostgreSQL/Redis/Memcached/MongoDB）"
    done <<<"$rows"
    log_warn '放行 80/443 不会关闭这些端口；请先收紧 bind（DB_BIND_ADDRESS / REDIS_BIND_ADDRESS）或限制来源。'
    log_warn '##########################################'
    # 交互环境二次确认；非交互安装保持警告后继续，避免无人值守任务被卡死。
    # OG_NONINTERACTIVE=1 用于测试脚本与自动化：
    # 离线测试以真实终端运行时会因为这里等输入而挂死（实测 test-syssec
    # 在 openEuler 真机终端里跑了 900s 超时，在容器里因为没有 tty 反而正常）。
    # 这个变量的语义就是「别问」，与 ASSUME_YES 同效，但不动业务语义。
    if [[ -t 0 && ${ASSUME_YES:-0} -ne 1 && ${OG_NONINTERACTIVE:-0} -ne 1 ]] \
       && declare -F confirm >/dev/null 2>&1; then
        confirm '仍要继续自动放行 80/443？' || return 1
    fi
    return 0
}

_syssec_firewalld_rollback() {
    local svc
    for svc in "$@"; do
        firewall-cmd --permanent --remove-service="$svc" >/dev/null 2>&1 || true
    done
    run_nofail firewall-cmd --reload || true
}

# 安装/建站/HTTPS 时调用：按需放行 80/443。
# 返回 0=无需处理或已放行，1=检测到防火墙但放行失败（调用方只告警）。
syssec_firewall_open_web() {
    local be svc rows port host out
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
    rows=$(syssec_listen_summary)
    if [[ -n $rows ]]; then
        log_info '放行前监听地址汇总：'
        while IFS='|' read -r port host; do
            [[ -n $port ]] || continue
            log_info "  - ${host}:${port}"
        done <<<"$rows"
    fi
    if ! _syssec_warn_exposure; then
        log_warn '已取消自动放行 80/443；请先收紧敏感服务监听地址'
        return 1
    fi
    case $be in
        firewalld)
            local -a added=()
            for svc in http https; do
                firewall-cmd --permanent --query-service="$svc" >/dev/null 2>&1 && continue
                if firewall-cmd --permanent --add-service="$svc" >/dev/null 2>&1; then
                    added+=("$svc")
                    log_info "firewalld：已永久放行 $svc"
                else
                    log_warn "firewalld：放行 $svc 失败，请手工执行 firewall-cmd --permanent --add-service=$svc"
                    if ((${#added[@]})); then
                        _syssec_firewalld_rollback "${added[@]}"
                        log_warn "firewalld：已回滚本次新增的 ${added[*]}"
                    fi
                    return 1
                fi
            done
            if ((${#added[@]})); then
                if ! run_nofail firewall-cmd --reload; then
                    log_warn 'firewalld reload 失败，正在回滚本次规则'
                    _syssec_firewalld_rollback "${added[@]}"
                    return 1
                fi
            fi ;;
        ufw)
            # ufw allow 是幂等的：重复执行只会提示 Skipping adding existing rule
            local -a added_ufw=()
            out=$(ufw status 2>/dev/null || true)
            for port in 80 443; do
                if _syssec_ufw_port_allowed "$out" "$port"; then
                    continue
                fi
                if run_nofail ufw allow "$port/tcp"; then
                    added_ufw+=("$port")
                else
                    log_warn "ufw：放行 ${port}/tcp 失败，请手工执行 ufw allow 80,443/tcp"
                    for svc in "${added_ufw[@]}"; do
                        run_nofail ufw delete allow "$svc/tcp" || true
                    done
                    ((${#added_ufw[@]})) && log_warn "ufw：已回滚本次新增的 ${added_ufw[*]}"
                    return 1
                fi
            done
            log_info 'ufw：已放行 80/443' ;;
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

# 应用需要写的子目录（相对站点根）。列表要覆盖常见 PHP 应用：
#   WordPress   wp-content/uploads、wp-content/cache、wp-content/upgrade
#   Laravel     storage、bootstrap/cache
#   ThinkPHP    runtime
#   Symfony     var/cache、var/log
# 少一个，Enforcing 下对应的功能就会「看起来像权限问题」但实际是 SELinux。
SELINUX_RW_SUBDIRS='uploads wp-content/uploads wp-content/cache wp-content/upgrade storage bootstrap/cache runtime cache temp var/cache var/log'

# 为站点根目录设置持久化文件上下文并立即恢复标签。
# 根目录用只读的 httpd_sys_content_t；上面那批「应用要写」的目录单独给
# httpd_sys_rw_content_t，否则 Enforcing 下 WordPress 上传、Laravel storage、
# ThinkPHP runtime 会全部被拒绝写。
syssec_selinux_label_root() {
    local root=${1:-} sub writable=''
    [[ -n $root ]] || return 0
    syssec_selinux_enforcing || return 0
    is_true "${SELINUX_AUTO_ADAPT:-yes}" || return 0
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将设置 SELinux 标签：$root → httpd_sys_content_t（可写子目录 → httpd_sys_rw_content_t）"
        return 0
    fi
    if command -v semanage >/dev/null 2>&1; then
        semanage fcontext -a -t httpd_sys_content_t "${root}(/.*)?" >/dev/null 2>&1 || \
            semanage fcontext -m -t httpd_sys_content_t "${root}(/.*)?" >/dev/null 2>&1 || \
            log_warn "SELinux：登记 $root 的 httpd_sys_content_t 失败"
        for sub in $SELINUX_RW_SUBDIRS; do
            # 建站时应用还没解压进来，这些目录根本不存在；跳过的话标签永远打不上，
            # 等 WordPress / Laravel 放进来就变成「上传失败、插件更新失败」
            # （真机实测：WordPress 报「无法创建目录 wp-content/uploads/2026/12」）。
            if [[ ! -d "$root/$sub" ]]; then
                mkdir -p -- "$root/$sub" 2>/dev/null || continue
                # 属主跟站点根保持一致；建站时根目录已按 RUN_USER 设过。
                chown --reference="$root" -- "$root/$sub" 2>/dev/null || true
                chmod 2775 -- "$root/$sub" 2>/dev/null || true
            fi
            semanage fcontext -a -t httpd_sys_rw_content_t "${root}/${sub}(/.*)?" >/dev/null 2>&1 || \
                semanage fcontext -m -t httpd_sys_rw_content_t "${root}/${sub}(/.*)?" >/dev/null 2>&1 || \
                log_warn "SELinux：登记 ${root}/${sub} 的 httpd_sys_rw_content_t 失败"
            writable+=" ${sub}"
        done
    else
        log_warn 'SELinux：缺少 semanage，站点目录标签只能临时用 chcon；建议安装 policycoreutils-python-utils'
    fi
    if command -v restorecon >/dev/null 2>&1; then
        run_nofail restorecon -R "$root" || log_warn "SELinux：restorecon $root 失败"
    else
        log_warn 'SELinux：缺少 restorecon，站点目录标签可能未生效'
    fi
    [[ -n $writable ]] && log_info "SELinux：已把可写目录标记为 httpd_sys_rw_content_t：${writable# }"
    return 0
}
