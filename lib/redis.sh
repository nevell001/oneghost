#!/usr/bin/env bash
# ===========================================================================
# Redis（缓存 / 消息队列）：发行版仓库安装 + 服务启停 + 状态 / 报表 / 卸载信息
# ---------------------------------------------------------------------------
# 设计取向：
#  1) 不引入第三方 Redis 仓库：Debian 12/13、Ubuntu、RHEL 系的官方仓库都带
#     redis-server，版本随系统安全更新。为了「可选版本」而长期维护一个外部源
#     得不偿失，因此 REDIS_VERSION_CHOICES 目前是 auto。
#  2) 绝不改写发行版的 /etc/redis/redis.conf：脚本只负责装包、启动、开机自启；
#     默认配置本就只监听 127.0.0.1，安全边界交给发行版。需要密码/绑定/端口时
#     用户改发行版配置，脚本只在报告里如实展示当前值。
#  3) 已存在的 Redis（用户自己装的）只确保服务在跑，不改包、不改配置、不写
#     「本脚本安装」的状态记录 —— 卸载时才会据此保留用户资产。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] webstack Redis 模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi

: "${REDIS_VERSION_CHOICES:=auto}"
: "${REDIS_VERSION_DEFAULT:=auto}"
: "${REDIS_PORT:=6379}"
: "${REDIS_BIND_ADDRESS:=127.0.0.1}"

# 包名候选：Debian/Ubuntu 是 redis-server；RHEL 系叫 redis（部分版本 redis-server）。
redis_pkg_candidates() {
    ensure_os 2>/dev/null || true
    case ${PKG_MGR:-} in
        apt) printf '%s\n' 'redis-server' ;;
        *)   printf '%s\n' 'redis' 'redis-server' ;;
    esac
}

# 已安装的 Redis 服务端包名（用于卸载时精确反装）；找不到返回 1。
redis_installed_pkg() {
    local c
    for c in $(redis_pkg_candidates); do
        pkg_installed "$c" && { printf '%s' "$c"; return 0; }
    done
    return 1
}

# Redis 是否已存在（包、命令行任一即可；客户端存在也说明系统里有 Redis）
redis_present() {
    redis_installed_pkg >/dev/null 2>&1 && return 0
    command -v redis-server >/dev/null 2>&1 && return 0
    command -v redis-cli >/dev/null 2>&1 && return 0
    return 1
}

# 已安装版本：优先问 redis-server 二进制，其次读本脚本状态记录。
redis_version_installed() {
    local bin out
    for bin in "$(command -v redis-server 2>/dev/null)" /usr/bin/redis-server /usr/local/bin/redis-server; do
        [[ -n $bin && -x $bin ]] || continue
        out=$("$bin" --version 2>/dev/null | head -n1 || true)
        [[ -n $out ]] || continue
        if [[ $out =~ v=([0-9]+\.[0-9]+\.[0-9]+) ]]; then
            printf '%s' "${BASH_REMATCH[1]}"
            return 0
        fi
        if [[ $out =~ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
            printf '%s' "${BASH_REMATCH[1]}"
            return 0
        fi
    done
    local f
    for f in "${STATE_DIR:-}/state"/redis-[0-9]*; do
        [[ -f $f ]] || continue
        printf '%s' "${f##*/redis-}"
        return 0
    done
    return 1
}

# 发行版服务单元名：Debian/Ubuntu 是 redis-server，RHEL 系是 redis。
redis_unit() {
    local u
    for u in redis-server redis; do
        if [[ -f /etc/systemd/system/$u.service || -f /usr/lib/systemd/system/$u.service \
              || -f /lib/systemd/system/$u.service || -f /etc/init.d/$u ]]; then
            printf '%s' "$u"
            return 0
        fi
    done
    if [[ -n ${REDIS_UNIT_OVERRIDE:-} ]]; then
        printf '%s' "$REDIS_UNIT_OVERRIDE"
        return 0
    fi
    # 包刚装完、systemd 还没扫到单元时也能给出预期名字
    case ${OS_FAMILY:-debian} in
        debian) printf 'redis-server' ;;
        *)      printf 'redis' ;;
    esac
}

redis_config_file() {
    local f
    # REDIS_CONFIG_FILE 仅用于离线测试 / 自定义部署注入，默认走发行版标准位置
    for f in ${REDIS_CONFIG_FILE:-} /etc/redis/redis.conf /etc/redis.conf; do
        [[ -n $f && -f $f ]] && { printf '%s' "$f"; return 0; }
    done
    return 1
}

# 从发行版配置里读一个指令值（只读，不改文件）；读不到输出默认值。
redis_config_value() {
    local key=$1 def=${2:-} f line v=''
    f=$(redis_config_file 2>/dev/null) || { printf '%s' "$def"; return 0; }
    while IFS= read -r line; do
        [[ $line =~ ^[[:space:]]*${key}[[:space:]]+([^[:space:]]+) ]] || continue
        v=${BASH_REMATCH[1]}
    done < "$f"
    [[ -n $v ]] || v=$def
    printf '%s' "$v"
}

redis_datadir() {
    local d
    d=$(redis_config_value dir '/var/lib/redis')
    [[ -n $d ]] || d='/var/lib/redis'
    printf '%s' "$d"
}

# 等待 redis-cli ping 通；连不上只告警，不中止（可能是用户自己配了密码/绑定）。
redis_ping_check() {
    local cli port host out
    cli=$(command -v redis-cli 2>/dev/null || printf '')
    [[ -n $cli ]] || return 0
    port=$(redis_config_value port "${REDIS_PORT:-6379}")
    host=$(redis_config_value bind "${REDIS_BIND_ADDRESS:-127.0.0.1}")
    host=${host%% *}
    [[ $host == '127.0.0.1' || $host == '0.0.0.0' || $host == '*' || $host == '::1' ]] || host=127.0.0.1
    if command -v timeout >/dev/null 2>&1; then
        out=$(timeout 3 "$cli" -h "$host" -p "$port" ping 2>/dev/null || true)
    else
        out=$("$cli" -h "$host" -p "$port" ping 2>/dev/null || true)
    fi
    [[ ${out^^} == *PONG* ]] && return 0
    log_warn "Redis 已启动，但 redis-cli ping 未返回 PONG（端口 $port）：可能配置了密码/绑定，属正常"
    return 0
}

# 组件安装入口：与 PHP / DB 一样，本函数正好占用一格进度。
redis_install() {
    progress_step "组件：Redis（发行版仓库）"
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        if declare -F mirror_enabled >/dev/null 2>&1 && mirror_enabled && is_true "${MIRROR_OS_REPOS:-yes}"; then
            log_info "[dry-run] 国内网络：Redis 将从已切换的国内系统软件源安装"
        else
            log_info "[dry-run] Redis 将从发行版官方软件源安装"
        fi
        log_info "[dry-run] 将从发行版仓库安装 Redis（版本自动），启动服务并设为开机自启"
        log_info "[dry-run] 不改写 /etc/redis/redis.conf；报表展示发行版默认 port/bind/dir"
        return 0
    fi
    local pkg='' adopted=0 ver='' unit=''
    local -a avail=()
    if redis_present; then
        adopted=1
        log_warn '检测到本机已有 Redis：跳过装包，只确保服务运行；不改发行版配置，也不接管为脚本托管'
    else
        # Redis 走发行版仓库：国内网络时 apt 源应已被 mirror_setup_os_repos 换成国内镜像，
        # 这里只做透明提示，不再额外引入 Redis 自建源。
        if declare -F mirror_enabled >/dev/null 2>&1 && mirror_enabled; then
            if is_true "${MIRROR_OS_REPOS:-yes}"; then
                log_info "国内网络：Redis 将从已切换的国内系统软件源安装"
            else
                log_warn "国内网络但 MIRROR_OS_REPOS=no：系统源仍是官方，Redis 下载可能较慢"
            fi
        else
            log_info "国际网络：Redis 从发行版官方软件源安装"
        fi
        [[ ${PKG_MGR:-} == apt ]] && apt_update_once
        local c
        for c in $(redis_pkg_candidates); do
            pkg_available "$c" && avail+=("$c")
        done
        if ((${#avail[@]} == 0)); then
            die "发行版仓库中找不到 Redis 服务端包（候选：$(redis_pkg_candidates | tr '\n' ' ')）。请先启用仓库 / 刷新索引后重跑"
        fi
        pkg=${avail[0]}
        log_info "安装 Redis 服务端包：$pkg"
        pkg_install "$pkg" || die "Redis 软件包安装失败：$pkg"
        if declare -F state_set >/dev/null 2>&1; then
            state_set redis-pkg "$pkg"
        fi
    fi

    ver=$(redis_version_installed 2>/dev/null || printf '')
    [[ -n $ver ]] || ver=${REDIS_VERSION_DEFAULT:-auto}
    if (( adopted == 0 )) && declare -F state_set >/dev/null 2>&1; then
        state_set "redis-${ver}" "$ver"
    fi

    unit=$(redis_unit)
    if declare -F service_start_soft >/dev/null 2>&1; then
        if service_start_soft "$unit"; then
            log_info "Redis 服务已启动并设为开机自启（unit=$unit）"
        else
            log_warn "Redis 服务 $unit 启动失败：请检查 systemctl status $unit / 日志后重跑（安装已完成，可单独修复）"
        fi
    else
        log_warn "未加载服务管理模块，无法自动启动 Redis（请手工 systemctl enable --now $unit）"
    fi
    redis_ping_check || true
    log_info "Redis ${ver} $( ((adopted)) && printf '沿用本机已有' || printf '安装完成' )：端口 $(redis_config_value port "${REDIS_PORT:-6379}") / 绑定 $(redis_config_value bind "${REDIS_BIND_ADDRESS:-127.0.0.1}")"
}

# 状态 / 报表片段
redis_status_line() {
    if ! redis_present; then
        printf 'Redis 未安装'
        return 0
    fi
    local ver unit state
    ver=$(redis_version_installed 2>/dev/null || printf '未知版本')
    unit=$(redis_unit)
    if declare -F has_systemd >/dev/null 2>&1 && has_systemd; then
        state=$(systemctl is-active "$unit" 2>/dev/null || printf 'unknown')
    else
        state='non-systemd'
    fi
    printf 'Redis %s  unit=%s  状态=%s' "$ver" "$unit" "$state"
}

redis_report_lines() {
    redis_present || return 0
    local ver cfg dir port bind unit
    ver=$(redis_version_installed 2>/dev/null || printf '未知版本')
    cfg=$(redis_config_file 2>/dev/null || printf '未找到（发行版默认位置）')
    dir=$(redis_datadir)
    port=$(redis_config_value port "${REDIS_PORT:-6379}")
    bind=$(redis_config_value bind "${REDIS_BIND_ADDRESS:-127.0.0.1}")
    unit=$(redis_unit)
    printf '版本 %s\n' "$ver"
    printf '主配置 %s（发行版配置，脚本不改写）\n' "$cfg"
    printf '数据目录 %s\n' "$dir"
    printf '监听 %s:%s\n' "${bind%% *}" "$port"
    printf '服务 %s\n' "$unit"
}

# 注册为组件：主菜单 / --with 与 LNMP 同级，进度预算自动 +1
redis_register_components() {
    if declare -F component_register >/dev/null 2>&1; then
        component_register redis 'Redis（缓存 / 消息队列）' service redis_version \
            REDIS_VERSION_CHOICES REDIS_VERSION_DEFAULT redis_install 1
    fi
}

# 卸载用：本脚本安装的包名（优先状态记录），非托管返回空
redis_managed_pkg() {
    local pkg=''
    if declare -F state_get >/dev/null 2>&1; then
        pkg=$(state_get redis-pkg 2>/dev/null || printf '')
    fi
    [[ -n $pkg ]] || pkg=$(redis_installed_pkg 2>/dev/null || printf '')
    printf '%s' "$pkg"
}

# 卸载用：本脚本的 Redis 状态键
redis_state_keys() {
    local d="${STATE_DIR:-}/state" f
    [[ -n ${STATE_DIR:-} && -d $d ]] || return 0
    for f in "$d"/redis-*; do
        [[ -f $f ]] || continue
        printf '%s\n' "${f##*/}"
    done
}
