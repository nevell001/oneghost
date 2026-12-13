#!/usr/bin/env bash
# ===========================================================================
# Redis（缓存 / 消息队列）：发行版仓库 auto，或源码编译大版本 8 / 7
# ---------------------------------------------------------------------------
# 设计取向：
#  1) auto：用发行版官方包（Debian/Ubuntu/RHEL 都带 redis-server），版本随系统
#     安全更新，适合大多数场景；不引入第三方 Redis 仓库。
#  2) 8 / 7：源码编译最新 8.x / 7.x 到 /usr/local/redis/<版本>，使用独立
#     systemd 服务 redis-oneghost、独立配置与数据目录；绝不改写发行版配置。
#     必须独占 REDIS_PORT（默认 6379），若发行版 Redis 在跑会明确拒绝并给出停用命令。
#  3) 已存在的 Redis（用户自己装的）只确保服务在跑，不改包、不改配置、不写
#     「本脚本安装」的状态记录 —— 卸载时才会据此保留用户资产。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost Redis 模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi

: "${REDIS_VERSION_CHOICES:=auto 8 7}"
: "${REDIS_VERSION_DEFAULT:=auto}"
: "${REDIS_PATCH_8:=8.10.3}"
: "${REDIS_PATCH_7:=7.4.12}"
: "${REDIS_SOURCE_PREFIX:=/usr/local/redis}"
: "${REDIS_SOURCE_SERVICE:=redis-oneghost}"
: "${REDIS_SOURCE_USER:=redis}"
: "${REDIS_SOURCE_DATA_DIR:=/var/lib/redis-oneghost}"
: "${REDIS_SOURCE_CONF:=/etc/redis/oneghost.conf}"
: "${REDIS_SOURCE_BASES:=https://download.redis.io/releases https://repo.huaweicloud.com/redis}"
: "${REDIS_PORT:=6379}"
: "${REDIS_BIND_ADDRESS:=127.0.0.1}"
: "${REDIS_REQUIREPASS:=}"
: "${REDIS_ACL:=}"
: "${REDIS_MAXMEMORY:=256mb}"
: "${REDIS_MAXMEMORY_POLICY:=allkeys-lru}"
: "${REDIS_APPENDONLY:=no}"

# 状态读取：优先 state_get，离线测试可直接覆盖
_redis_state() {
    local key=${1:-}
    if declare -F state_get >/dev/null 2>&1; then
        state_get "$key" 2>/dev/null || true
    fi
}

_redis_state_set() {
    local key=${1:-} val=${2:-}
    if declare -F state_set >/dev/null 2>&1; then
        state_set "$key" "$val"
    fi
}

# 当前是否由本脚本以源码方式管理
redis_source_mode() {
    [[ $(_redis_state redis-mode) == source ]]
}

redis_source_version() {
    local v
    v=$(_redis_state redis-source-version)
    [[ -n $v ]] || v=$(_redis_state redis-version)
    printf '%s' "$v"
}

redis_source_prefix() {
    local p
    p=$(_redis_state redis-source-prefix)
    [[ -n $p ]] || p=$REDIS_SOURCE_PREFIX
    printf '%s' "${p%/}"
}

redis_source_bin() {
    printf '%s/current/bin/redis-server' "$(redis_source_prefix)"
}

# 源码模式下的服务名：优先状态记录，其次固定名
redis_source_service() {
    local s
    s=$(_redis_state redis-source-service)
    [[ -n $s ]] || s=$REDIS_SOURCE_SERVICE
    printf '%s' "$s"
}

# 把 8 / 7 解析成配置里的源码补丁基线；auto/完整版本原样返回
redis_resolve_version() {
    local ver=${1:-auto}
    case $ver in
        auto|'') printf 'auto' ;;
        8) printf '%s' "${REDIS_PATCH_8:-8.10.3}" ;;
        7) printf '%s' "${REDIS_PATCH_7:-7.4.12}" ;;
        *) printf '%s' "$ver" ;;
    esac
}

# 源码包 SHA256：只信任配置里内置的版本，未知版本拒绝安装（避免在线取 hash 的 TOFU）
redis_source_sha256() {
    local ver=${1:-}
    case $ver in
        "${REDIS_PATCH_8:-8.10.3}") printf '%s' "${REDIS_SOURCE_SHA256_8_10_3:-}" ;;
        "${REDIS_PATCH_7:-7.4.12}") printf '%s' "${REDIS_SOURCE_SHA256_7_4_12:-}" ;;
        *) printf '' ;;
    esac
}

# 包名候选：Debian/Ubuntu 是 redis-server；RHEL 9 及更早叫 redis（部分版本
# redis-server）；RHEL 10 起发行版改用 Valkey（Redis 协议兼容分支），只有 valkey。
redis_pkg_candidates() {
    ensure_os 2>/dev/null || true
    case ${PKG_MGR:-} in
        apt) printf '%s\n' 'redis-server' ;;
        *)   printf '%s\n' 'redis' 'redis-server' 'valkey' ;;
    esac
}

redis_installed_pkg() {
    local c
    for c in $(redis_pkg_candidates); do
        pkg_installed "$c" && { printf '%s' "$c"; return 0; }
    done
    return 1
}

redis_present() {
    redis_source_mode && [[ -x $(redis_source_bin) ]] && return 0
    redis_installed_pkg >/dev/null 2>&1 && return 0
    # 只认服务端二进制：只装了 redis-cli / valkey-cli 客户端的机器不算
    # 「已有安装」，否则 install --with redis 会沿用「已有安装」而什么都不装。
    command -v redis-server >/dev/null 2>&1 && return 0
    command -v valkey-server >/dev/null 2>&1 && return 0
    return 1
}

# 已安装版本：源码模式优先问源码二进制；否则问发行版二进制 / 状态记录。
redis_version_installed() {
    local bin out f
    local -a _to=()
    command -v timeout >/dev/null 2>&1 && _to=(timeout 8)
    if redis_source_mode; then
        bin=$(redis_source_bin)
        if [[ -x $bin ]]; then
            out=$("${_to[@]}" "$bin" --version 2>/dev/null </dev/null | head -n1 || true)
            if [[ $out =~ v=([0-9]+\.[0-9]+\.[0-9]+) ]]; then
                printf '%s' "${BASH_REMATCH[1]}"
                return 0
            fi
        fi
        out=$(redis_source_version)
        [[ -n $out ]] && { printf '%s' "$out"; return 0; }
    fi
    # 版本探测顺序：源码模式 → 与本机实际安装/调优包匹配的二进制 → 其余。
    # 实测 Rocky 10：valkey 包同时提供 valkey-server 与 redis-server 两个名字，
    # 固定写死 valkey 在前会在只装 redis 的机器上报出残留 valkey 的版本，
    # 固定写死 redis 在前则相反——所以先问「本机装的是哪个包」。
    local _order=''
    case "$(redis_installed_pkg 2>/dev/null || printf '')" in
        redis*) _order='redis valkey' ;;
        valkey*) _order='valkey redis' ;;
        # 包管理器探测不到时退到第一个「单独存在」的名字。
        *) if command -v valkey-server >/dev/null 2>&1 && ! command -v redis-server >/dev/null 2>&1; then
               _order='valkey redis'
           else
               _order='redis valkey'
           fi ;;
    esac
    local _n
    for _n in $_order; do
        case $_n in
            redis)  for bin in "$(command -v redis-server 2>/dev/null)" /usr/bin/redis-server /usr/local/bin/redis-server; do
                        [[ -n $bin && -x $bin ]] || continue
                        out=$("${_to[@]}" "$bin" --version 2>/dev/null </dev/null | head -n1 || true)
                        [[ -n $out ]] || continue
                        if [[ $out =~ v=([0-9]+\.[0-9]+\.[0-9]+) ]]; then printf '%s' "${BASH_REMATCH[1]}"; return 0; fi
                    done ;;
            valkey) for bin in "$(command -v valkey-server 2>/dev/null)" /usr/bin/valkey-server; do
                        [[ -n $bin && -x $bin ]] || continue
                        out=$("${_to[@]}" "$bin" --version 2>/dev/null </dev/null | head -n1 || true)
                        [[ -n $out ]] || continue
                        if [[ $out =~ v=([0-9]+\.[0-9]+\.[0-9]+) ]]; then printf '%s' "${BASH_REMATCH[1]}"; return 0; fi
                    done ;;
        esac
    done
    for bin in "$(command -v valkey-server 2>/dev/null)" /usr/bin/valkey-server \
               "$(command -v redis-server 2>/dev/null)" /usr/bin/redis-server /usr/local/bin/redis-server; do
        [[ -n $bin && -x $bin ]] || continue
        out=$("${_to[@]}" "$bin" --version 2>/dev/null </dev/null | head -n1 || true)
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
    for f in "${STATE_DIR:-}/state"/redis-[0-9]*; do
        [[ -f $f ]] || continue
        printf '%s' "${f##*/redis-}"
        return 0
    done
    return 1
}

# 服务单元：源码模式用 redis-oneghost，否则发行版 redis-server / redis。
redis_unit() {
    local u
    if redis_source_mode; then
        printf '%s' "$(redis_source_service)"
        return 0
    fi
    local d
    if [[ -n ${REDIS_UNIT_OVERRIDE:-} ]]; then
        printf '%s' "$REDIS_UNIT_OVERRIDE"
        return 0
    fi
    for u in redis-server redis valkey; do
        for d in ${REDIS_UNIT_DIRS:-/etc/systemd/system /usr/lib/systemd/system /lib/systemd/system}; do
            if [[ -f "$d/$u.service" || -f "$d/$u" ]]; then
                printf '%s' "$u"
                return 0
            fi
        done
        [[ -f "/etc/init.d/$u" ]] && { printf '%s' "$u"; return 0; }
    done
    # 走到这里说明没找到 unit 文件（package 刚装、unit 目录不在上述路径，或在容器里）。
    # 不能按发行版硬猜名字：RHEL 10 / Rocky 10 的发行版包是 valkey，
    # 猜成 redis 会让健康检查报「unit=redis 未运行」、升级后重启失败。
    # 改为按「实际装了什么」判断，证据优先于惯例。
    if declare -F pkg_installed >/dev/null 2>&1 && pkg_installed valkey 2>/dev/null; then
        printf 'valkey'
        return 0
    fi
    if command -v valkey-server >/dev/null 2>&1 && ! command -v redis-server >/dev/null 2>&1; then
        printf 'valkey'
        return 0
    fi
    case ${OS_FAMILY:-debian} in
        debian) printf 'redis-server' ;;
        *)      printf 'redis' ;;
    esac
}

redis_config_file() {
    local f
    if redis_source_mode; then
        local sc; sc=$(_redis_state redis-source-config)
        [[ -n $sc ]] || sc=$REDIS_SOURCE_CONF
        [[ -n $sc && -f $sc ]] && { printf '%s' "$sc"; return 0; }
    fi
    for f in ${REDIS_CONFIG_FILE:-} /etc/redis/redis.conf /etc/redis.conf /etc/valkey/valkey.conf; do
        [[ -n $f && -f $f ]] && { printf '%s' "$f"; return 0; }
    done
    return 1
}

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
    if redis_source_mode; then
        d=$(_redis_state redis-source-data)
        [[ -n $d ]] || d=$REDIS_SOURCE_DATA_DIR
        printf '%s' "$d"
        return 0
    fi
    d=$(redis_config_value dir '')
    if [[ -z $d || $d == . || $d == ./* ]]; then
        local base rel=${d#./}
        [[ $(redis_unit) == valkey ]] && base='/var/lib/valkey' || base='/var/lib/redis'
        rel=${rel%/}
        [[ -n $rel ]] && d="$base/$rel" || d=$base
    fi
    printf '%s' "$d"
}

redis_ping_check() {
    local cli port host out
    cli=$(command -v redis-cli 2>/dev/null || command -v valkey-cli 2>/dev/null || printf '')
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
    log_warn "Redis 已启动，但 $(basename "$cli") ping 未返回 PONG（端口 $port）：可能配置了密码/绑定，属正常"
    return 0
}

# 源码下载候选：优先采用 config 里的 REDIS_SOURCE_BASES（用户可指向内网镜像）；
# 留空才按网络档位推导（国内先华为云，再官方；国际只官方）。
_redis_source_bases() {
    local b seen=' ' base_list=${REDIS_SOURCE_BASES:-}
    if [[ -z $base_list ]] && declare -F _rt_mirror_preferred >/dev/null 2>&1 && _rt_mirror_preferred; then
        base_list='https://repo.huaweicloud.com/redis https://download.redis.io/releases'
    fi
    [[ -n $base_list ]] || base_list='https://download.redis.io/releases'
    for b in $base_list; do
        [[ -n $b ]] || continue
        case $seen in *" $b "*) continue ;; esac
        seen+="$b "
        printf '%s\n' "$b"
    done
}

_redis_source_download() {
    local ver=${1:-} dest=${2:-} part='' base='' url='' rc=0 got='' want=''
    [[ -n $ver && -n $dest ]] || return 1
    want=$(redis_source_sha256 "$ver")
    if [[ -z $want ]]; then
        log_error "Redis 源码 ${ver} 没有内置 SHA256：拒绝在线取 hash（TOFU）。请更新 versions.conf 的 REDIS_PATCH_* / REDIS_SOURCE_SHA256_*"
        return 1
    fi
    part="${dest}.part"
    if ! mkdir -p -- "$(dirname "$dest")" 2>/dev/null; then
        log_error "无法创建 Redis 源码缓存目录：$(dirname "$dest")"
        return 1
    fi
    while IFS= read -r base; do
        [[ -n $base ]] || continue
        url="${base%/}/redis-${ver}.tar.gz"
        rm -f -- "$part" 2>/dev/null || true
        log_info "下载 Redis 源码：$url"
        rc=0
        if declare -F _ws_run_capture >/dev/null 2>&1; then
            OG_LIVE_KIND=file OG_LIVE_FILE="$part" OG_CMD_LABEL="下载 Redis ${ver} 源码" \
                _ws_run_capture curl -fsSL -L --retry 2 --connect-timeout 15 --max-time 900 -o "$part" "$url" || rc=$?
        else
            curl -fsSL -L --retry 2 --connect-timeout 15 --max-time 900 -o "$part" "$url" >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
        fi
        if (( rc == 0 )) && [[ -s $part ]]; then
            got=$(sha256sum "$part" 2>/dev/null | awk '{print $1}' || true)
            if [[ ${got,,} == "${want,,}" ]]; then
                mv -f -- "$part" "$dest" 2>/dev/null || { rm -f -- "$part"; continue; }
                log_info "Redis 源码 SHA256 校验通过：$(basename "$dest")"
                return 0
            fi
            log_error "Redis 源码 SHA256 不匹配（期望 ${want:0:12}…，实际 ${got:0:12}…）：已删除 $part"
            rm -f -- "$part" 2>/dev/null || true
            return 1
        fi
        log_warn "源码下载源不可用，尝试下一个：$url"
        rm -f -- "$part" 2>/dev/null || true
    done < <(_redis_source_bases)
    log_error "全部 Redis 源码下载源失败：${ver}"
    return 1
}

# 编译前探测 C 工具链：gcc 命令存在不代表 libc 头文件齐全（Debian 上
# `apt install --no-install-recommends gcc` 就可能没有 stdio.h）。
_redis_cc_probe() {
    local d rc
    d=$(mktemp -d) || return 1
    printf '#include <stdio.h>\nint main(void){return 0;}\n' >"$d/t.c"
    gcc -x c "$d/t.c" -o "$d/t" >/dev/null 2>&1
    rc=$?
    rm -rf -- "$d"
    return $rc
}

_redis_make() {
    local src=$1; shift
    if declare -F _ws_run_capture >/dev/null 2>&1; then
        _ws_run_capture make -C "$src" "$@"
    else
        make -C "$src" "$@" >>"${OG_LOG:-/dev/null}" 2>&1
    fi
}

_redis_show_build_failure() {
    local label=${1:-编译} src=${2:-}
    log_error "Redis ${label}失败（完整日志：${OG_LOG:-未初始化}）"
    if declare -F ws_show_cmd_tail >/dev/null 2>&1; then
        ws_show_cmd_tail
    fi
    [[ -n $src ]] && log_error "  源码目录保留：$src（可进去手工 make 排查）"
    log_error '  Debian/Ubuntu：sudo apt-get install -y build-essential'
    log_error '  RHEL 系：sudo dnf install -y gcc gcc-c++ make'
    log_error '  若错误来自 jemalloc，可手工重试：make MALLOC=libc'
}

_redis_extracted_src() {
    # -mindepth 1 必须保留：build 目录本身叫 redis-<ver>.build，也会匹配 redis-*。
    find "$1" -mindepth 1 -maxdepth 1 -type d -name 'redis-*' -print -quit 2>/dev/null
}

# 源码版默认没有 requirepass：只允许回环监听。0.0.0.0 暴露出去等于把缓存
# （以及 CONFIG / FLUSHALL 等命令）开放给所有人，必须在使用前拦下。
# 显式配置了认证（REDIS_REQUIREPASS / REDIS_ACL）时允许非回环监听，但保留告警。
redis_validate_source_net() {
    local host=${REDIS_BIND_ADDRESS:-127.0.0.1} port=${REDIS_PORT:-6379} addr
    local -a addrs=()
    read -r -a addrs <<<"$host"
    ((${#addrs[@]})) || { log_error 'REDIS_BIND_ADDRESS 不能为空'; return 1; }
    local has_auth=0
    [[ -n ${REDIS_REQUIREPASS:-} || -n ${REDIS_ACL:-} ]] && has_auth=1
    for addr in "${addrs[@]}"; do
        if [[ $addr == localhost || $addr == ::1 || $addr =~ ^127(\.[0-9]{1,3}){3}$ ]]; then
            continue
        fi
        if (( has_auth )); then
            log_warn "REDIS_BIND_ADDRESS 含非回环地址（$addr）：已启用认证；请确认防火墙 / 云安全组只放行可信来源"
            continue
        fi
        log_error "源码版 Redis 只允许监听回环地址（当前：$addr）：默认无密码，监听公网等于把缓存完全开放"
        log_error '  请把 REDIS_BIND_ADDRESS 改回 127.0.0.1；确需远程访问请先设置 REDIS_REQUIREPASS，'
        log_error '  并用防火墙 / 安全组限制来源，或改走 SSH 隧道 / 内网代理'
        return 1
    done
    if [[ ! $port =~ ^[0-9]+$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
        log_error "REDIS_PORT 必须是 1-65535 的整数（当前：$port）"
        return 1
    fi
    if [[ -n ${REDIS_REQUIREPASS:-} && $REDIS_REQUIREPASS == *[[:space:]#]* ]]; then
        log_error 'REDIS_REQUIREPASS 不能包含空白或 #（会破坏 redis.conf 语法）；请改用无空白的强随机密码'
        return 1
    fi
    if [[ -n ${REDIS_ACL:-} ]]; then
        if [[ $REDIS_ACL == *[#]* || $REDIS_ACL == *$'\n'* || $REDIS_ACL == *$'\r'* ]]; then
            log_error 'REDIS_ACL 不能包含 # 或换行（会破坏 redis.conf 语法）；多条规则请写成一行空格分隔'
            return 1
        fi
    fi
    return 0
}

# 源码版 maxmemory：接受 Redis 的字节 / kb / mb / gb 写法，非法值回退 256mb。
# 留空 = 不设上限（返回空串，配置里不写 maxmemory 行）。
redis_source_maxmemory() {
    local v=${REDIS_MAXMEMORY-256mb}
    if [[ -z $v ]]; then
        printf ''
        return 0
    fi
    if [[ $v =~ ^[0-9]+(b|k|kb|m|mb|g|gb)?$ ]]; then
        printf '%s' "${v,,}"
    else
        log_warn "REDIS_MAXMEMORY 非法（${v}），回退为 256mb" >&2
        printf '256mb'
    fi
}

redis_source_maxmemory_policy() {
    local v=${REDIS_MAXMEMORY_POLICY:-allkeys-lru}
    case $v in
        volatile-lru|allkeys-lru|volatile-lfu|allkeys-lfu|volatile-random|allkeys-random|volatile-ttl|noeviction)
            printf '%s' "$v" ;;
        *)
            log_warn "REDIS_MAXMEMORY_POLICY 非法（${v}），回退为 allkeys-lru" >&2
            printf 'allkeys-lru' ;;
    esac
}

redis_source_appendonly() {
    is_true "${REDIS_APPENDONLY:-no}" && printf 'yes' || printf 'no'
}

# 源码编译安装：独占端口；不碰发行版 redis 的包 / 配置 / 数据
_redis_source_install() {
    local ver=${1:-} rev='' bin='' service='' port='' host='' build='' src='' jobs='' conf='' unit='' data='' _rp=''
    local maxmem='' policy='' appendonly='' auth_lines='' auth_env='' envfile='' conf_mode=0644
    local archive='' rc=0 skip_build=0
    redis_validate_source_net || return 1
    ver=$(redis_resolve_version "$ver")
    rev=${ver%.*}.${ver##*.}
    bin=$(redis_source_bin)
    service=$(redis_source_service)
    # 源码版有自己的托管配置，不能沿用发行版 / 其它实例的 redis.conf 端口。
    port=${REDIS_PORT:-6379}
    host=${REDIS_BIND_ADDRESS:-127.0.0.1}
    data=$REDIS_SOURCE_DATA_DIR
    # 数据目录会参与 chown：先规范化并按 /var/lib/redis*、/var/lib/valkey* 白名单
    # 校验，绝不把 /var/lib 这类父目录当成 Redis 数据目录。
    data=$(ws_guard_redis_data_dir "$data") || return 1
    REDIS_SOURCE_DATA_DIR=$data

    # 升级 / 同版本重跑：同版本时跳过编译但仍要刷新托管配置——
    # 改了 REDIS_REQUIREPASS / REDIS_MAXMEMORY / REDIS_APPENDONLY 等配置后
    # 重跑 install 必须把新值落盘（以前这里直接 return，改配置等于没生效）。
    if redis_source_mode; then
        local old; old=$(redis_source_version)
        if [[ $old == "$ver" && -x $bin ]]; then
            log_info "Redis ${ver}（源码）已安装 → 跳过编译，刷新托管配置与服务"
            skip_build=1
        else
            log_info "Redis 源码升级：${old:-?} → ${ver}（旧目录保留）"
            if declare -F service_stop_soft >/dev/null 2>&1; then
                service_stop_soft "$service" || true
            else
                systemctl stop "$service" 2>/dev/null || true
            fi
        fi
    fi

    # 端口必须空闲：源码版与发行版 Redis 不能抢 6379。
    # 同版本重跑时端口由本脚本自己的服务占着，属正常，跳过检查（稍后 restart 接管）。
    if (( skip_build == 0 )) && declare -F ws_port_owner >/dev/null 2>&1; then
        local owner=''
        owner=$(ws_port_owner "$port" 2>/dev/null || printf '')
        if [[ -n $owner ]]; then
            log_error "源码版 Redis 需要独占 ${host}:${port}，当前端口被占用：${owner}"
            # 提示里必须给出「这台机器上真实存在的 unit 与数据目录」：
            # RHEL 10 / Rocky 10 装的是 valkey，写死 redis 会让人执行一条
            # 必然报 Unit not found 的命令，卡在原地没法继续。
            local _u _d
            _u=$(redis_unit 2>/dev/null || printf 'redis-server')
            _d=$(redis_datadir 2>/dev/null || printf '/var/lib/redis')
            log_error "  如要继续，请先停止发行版 Redis/Valkey（数据在 ${_d}，不会被删）："
            log_error "    systemctl disable --now ${_u}"
            log_error "  或继续用 --redis-version auto（发行版仓库）"
            return 1
        fi
    fi

    if (( skip_build == 0 )); then
        # 编译依赖
        local miss=''
        command -v gcc >/dev/null 2>&1 || miss="$miss gcc"
        command -v make >/dev/null 2>&1 || miss="$miss make"
        if [[ -n $miss ]]; then
            log_info "补齐 Redis 编译依赖：${miss# }"
            pkg_install $miss || { log_error "Redis 编译依赖安装失败：${miss# }"; return 1; }
        fi
        if ! _redis_cc_probe; then
            log_warn 'gcc 存在但无法编译 C 程序（通常缺 libc 开发头文件）'
            case ${OS_FAMILY:-} in
                debian) pkg_install build-essential ;;
                *)      pkg_install gcc gcc-c++ make ;;
            esac || { log_error 'Redis 编译工具链安装失败'; return 1; }
            if ! _redis_cc_probe; then
                log_error 'C 工具链仍不可用：请手工安装 build-essential 后重跑'
                return 1
            fi
        fi

        if ! mkdir -p -- "${REDIS_SOURCE_PREFIX%/}/${ver}" "$data" 2>/dev/null; then
            log_error "无法创建 Redis 源码安装目录"
            return 1
        fi
        build="${SRC_CACHE_DIR:-/var/cache/oneghost/src}/redis-${ver}.build"
        rm -rf -- "$build" 2>/dev/null || true
        if ! mkdir -p -- "$build" 2>/dev/null; then
            log_error "无法创建 Redis 编译目录：$build"
            return 1
        fi
        archive="${SRC_CACHE_DIR:-/var/cache/oneghost/src}/redis-${ver}.tar.gz"
        if ! _redis_source_download "$ver" "$archive"; then
            return 1
        fi
        ws_tar_validate "$archive"; rc=$?
        if (( rc != 0 )); then
            rm -f -- "$archive" 2>/dev/null || true
            if (( rc == 1 )); then
                log_error "Redis 源码包包含绝对路径或 .. 成员，拒绝解包（已删除缓存）：$archive"
            else
                log_error "Redis 源码包损坏（tar 无法读取），已删除缓存：$archive"
            fi
            return 1
        fi
        log_info "解压 Redis 源码"
        tar -xzf "$archive" -C "$build" --no-same-owner --no-same-permissions || {
            log_error "Redis 源码解压失败"; return 1; }
        src=$(_redis_extracted_src "$build")
        [[ -n $src ]] || { log_error "Redis 源码目录结构异常：$build"; return 1; }
        jobs=${BUILD_JOBS:-$(nproc 2>/dev/null || printf '2')}
        log_info "编译 Redis ${ver}（make -C src -j${jobs}，日志见 $OG_LOG）"
        # 只构建 src/ 核心：Redis 8 的顶层默认目标会额外尝试构建 RedisJSON /
        # RediSearch 等模块（需要 Rust/Cargo 子模块），本脚本只用 redis-server /
        # redis-cli，模块失败不应阻断安装。src/Makefile 在 7.x / 8.x 都存在。
        if ! _redis_make "$src/src" -j"$jobs"; then
            _redis_show_build_failure '编译' "$src"
            return 1
        fi
        if ! _redis_make "$src/src" PREFIX="${REDIS_SOURCE_PREFIX%/}/${ver}" install; then
            _redis_show_build_failure '安装' "$src"
            return 1
        fi
        rm -rf -- "$build" 2>/dev/null || true
    else
        mkdir -p -- "${REDIS_SOURCE_PREFIX%/}/${ver}" "$data" 2>/dev/null || true
    fi

    # 运行用户（若发行版已建 redis 用户则复用；卸载不删用户，避免影响系统）
    if ! id -u "$REDIS_SOURCE_USER" >/dev/null 2>&1; then
        if command -v useradd >/dev/null 2>&1; then
            useradd --system --user-group --home-dir "$data" --shell "$(command -v nologin || printf /usr/sbin/nologin)" \
                "$REDIS_SOURCE_USER" 2>/dev/null || true
            _redis_state_set redis-user-created yes
        else
            log_warn "未找到 useradd，Redis 将以 root 运行（不推荐）；请手工创建 redis 用户"
        fi
    fi
    if id -u "$REDIS_SOURCE_USER" >/dev/null 2>&1; then
        # 只设置专用数据目录本身及其中一级条目；一级子目录内部再按需修属主，
        # 但绝不递归 chown 父目录，也不跟随符号链接。
        chown -h "$REDIS_SOURCE_USER:$REDIS_SOURCE_USER" "$data" 2>/dev/null || true
        while IFS= read -r -d '' _rp; do
            chown -h "$REDIS_SOURCE_USER:$REDIS_SOURCE_USER" "$_rp" 2>/dev/null || true
            if [[ -d $_rp && ! -L $_rp ]]; then
                find "$_rp" -xdev -exec chown -h "$REDIS_SOURCE_USER:$REDIS_SOURCE_USER" {} + 2>/dev/null || true
            fi
        done < <(find "$data" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
        chmod 750 "$data" 2>/dev/null || true
    fi

    # 当前版本软链
    ln -sfn "${REDIS_SOURCE_PREFIX%/}/${ver}" "${REDIS_SOURCE_PREFIX%/}/current" 2>/dev/null || true

    maxmem=$(redis_source_maxmemory)
    policy=$(redis_source_maxmemory_policy)
    appendonly=$(redis_source_appendonly)
    local mem_line
    if [[ -n $maxmem ]]; then
        mem_line="maxmemory ${maxmem}"
    else
        mem_line='# maxmemory 未设置（REDIS_MAXMEMORY 留空）：按物理内存使用，无上限；'
        mem_line+=$'\n'# OOM 风险自行评估，建议内存紧张时设置上限 + 淘汰策略。
    fi
    if [[ -n ${REDIS_REQUIREPASS:-} ]]; then
        auth_lines="requirepass ${REDIS_REQUIREPASS}"
        conf_mode=0640
        # 密码不进 unit（systemctl show -p Environment 普通用户可读）：
        # 放 0600 的 EnvironmentFile，由 systemd（root）读取注入。
        envfile="/etc/oneghost/redis/${service}.env"
        mkdir -p -- "$(dirname "$envfile")" 2>/dev/null || true
        ( umask 077; printf 'REDISCLI_AUTH=%s\n' "$REDIS_REQUIREPASS" >"$envfile" ) \
            || log_warn "无法写入认证环境文件：$envfile（ExecStop 将无法带认证 shutdown）"
        chmod 600 "$envfile" 2>/dev/null || true
        auth_env="EnvironmentFile=${envfile}"
    else
        # 兼容默认：不设置密码，但把风险直接写进配置，避免误以为已经加固。
        auth_lines='# 安全告警：REDIS_REQUIREPASS 未设置，Redis 无认证。仅允许回环绑定；
# 如需远程 / 多用户访问，请在 versions.conf 设置 REDIS_REQUIREPASS 或 REDIS_ACL 后重跑 install。'
    fi
    if [[ -n ${REDIS_ACL:-} ]]; then
        auth_lines+=$'\n'"${REDIS_ACL}"
        # ACL 规则通常含 >密码：配置一并收紧，避免凭据全局可读。
        conf_mode=0640
    fi

    # lazyfree 系列从 Redis 4.0 开始提供，Valkey 全系都有；低于 4 的大版本不写，
    # 免得一个有单词不认就让整个配置起不来。
    local lazyfree_line=''
    case ${ver%%.*} in
        ''|auto) lazyfree_line='lazyfree-lazy-eviction yes'$'\n''lazyfree-lazy-expire yes'$'\n''lazyfree-lazy-server-del yes' ;;
        0|1|2|3) lazyfree_line='' ;;
        *) lazyfree_line='lazyfree-lazy-eviction yes'$'\n''lazyfree-lazy-expire yes'$'\n''lazyfree-lazy-server-del yes' ;;
    esac

    # 托管配置（不改发行版 /etc/redis/redis.conf）
    local tmp; tmp=$(mktemp)
    cat > "$tmp" <<CONF
# ${MANAGED_MARKER:-Managed by oneghost} — DO NOT EDIT
# Redis ${ver}（源码版）；由 oneghost 管理，修改请改 versions.conf 后重跑
bind ${host}
port ${port}
protected-mode yes
daemonize no
supervised no
dir ${data}
logfile ""
pidfile /run/${service}/redis-server.pid
save 900 1
save 300 10
save 60 10000
# appendonly=no 只用 RDB 快照：恢复快、写放大低；宕机可能丢最后一次快照后的数据。
# 需要更强持久性时设 REDIS_APPENDONLY=yes（AOF 会持续写盘，需预留磁盘与重写开销）。
appendonly ${appendonly}
${mem_line}
maxmemory-policy ${policy}
# 大 key 删除时后台释放：避免 DEL 一个大集合时阻塞事件循环（毫秒级→秒级差异）。
# Redis 4.0+ / Valkey 都支持 lazyfree 系列；旧版本会拒绝该行，故按大版本判断后写入。
${lazyfree_line}
tcp-keepalive 300
# 副本链路缓冲 8MB：主从抖动时不必立刻全量重同步。
repl-backlog-size 8mb
${auth_lines}
CONF
    # safe_install 返回 3 表示目标已存在且无托管标记，只写了 .oneghost.dist；
    # 这里沿用旧语义继续（由后续托管状态检查提示用户），不算写入失败。
    safe_install "$tmp" "$REDIS_SOURCE_CONF" "$conf_mode"; local rc=$?
    if (( rc != 0 && rc != 3 )); then
        rm -f "$tmp"; return 1
    fi
    if (( rc == 0 )) && (( conf_mode == 0640 )) && id -u "$REDIS_SOURCE_USER" >/dev/null 2>&1; then
        chgrp "$REDIS_SOURCE_USER" "$REDIS_SOURCE_CONF" 2>/dev/null || true
    fi
    rm -f "$tmp"

    # 托管 systemd 单元（unit 本身不含密钥；密钥在 0600 的 EnvironmentFile 里）
    local host_first=${host%% *}
    tmp=$(mktemp)
    cat > "$tmp" <<UNIT
# ${MANAGED_MARKER:-Managed by oneghost} — DO NOT EDIT
[Unit]
Description=Redis ${ver} (OneGhost source build)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${REDIS_SOURCE_USER}
Group=${REDIS_SOURCE_USER}
ExecStart=${REDIS_SOURCE_PREFIX%/}/current/bin/redis-server ${REDIS_SOURCE_CONF}
${auth_env}
# -h 必须显式指定：bind 配成 ::1 / 127.0.0.2 时默认连 127.0.0.1 会 shutdown 失败，
# systemd 超时后 SIGKILL，等于总是被强杀。
ExecStop=${REDIS_SOURCE_PREFIX%/}/current/bin/redis-cli -h ${host_first} -p ${port} shutdown
Restart=always
LimitNOFILE=65535
RuntimeDirectory=${service}
RuntimeDirectoryMode=0750
NoNewPrivileges=true
ProtectSystem=full
ReadWritePaths=${data}
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT
    safe_install "$tmp" "/etc/systemd/system/${service}.service" 0644; rc=$?
    if (( rc != 0 && rc != 3 )); then
        rm -f "$tmp"; return 1
    fi
    rm -f "$tmp"

    _redis_state_set redis-mode source
    _redis_state_set redis-source-version "$ver"
    _redis_state_set redis-source-prefix "${REDIS_SOURCE_PREFIX%/}"
    _redis_state_set redis-source-service "$service"
    _redis_state_set redis-source-config "$REDIS_SOURCE_CONF"
    _redis_state_set redis-source-data "$data"
    state_set "redis-${ver}" "$ver" 2>/dev/null || true

    if declare -F service_start_soft >/dev/null 2>&1; then
        systemctl daemon-reload 2>/dev/null || true
        if service_start_soft "$service"; then
            log_info "Redis ${ver}（源码）已启动并设为开机自启（unit=$service，端口 $port）"
        else
            log_warn "Redis ${ver} 已安装，但服务 $service 启动失败：请检查 systemctl status $service"
        fi
    else
        log_warn "未加载服务管理模块，无法自动启动 Redis（请手工 systemctl enable --now $service）"
    fi
    redis_ping_check || true
    log_info "Redis ${ver}（源码）安装完成：${REDIS_SOURCE_PREFIX%/}/${ver}，当前软链 ${REDIS_SOURCE_PREFIX%/}/current"
    return 0
}

redis_install() {
    local ver=${2:-auto}
    ver=$(redis_resolve_version "$ver")
    if [[ $ver != auto ]]; then
        # 校验在 dry-run 之前：预演也应该暴露「配置会监听公网」这种高危错误
        redis_validate_source_net || return 1
        progress_step "组件：Redis ${ver}（源码编译）"
        if [[ ${DRY_RUN:-0} -eq 1 ]]; then
            if declare -F _rt_mirror_preferred >/dev/null 2>&1 && _rt_mirror_preferred; then
                log_info "[dry-run] 国内网络：Redis ${ver} 源码优先华为云镜像，失败回落 download.redis.io"
            else
                log_info "[dry-run] 国际网络：Redis ${ver} 源码直连 download.redis.io"
            fi
            log_info "[dry-run] 将校验 SHA256、编译并安装到 ${REDIS_SOURCE_PREFIX%/}/${ver}，使用独立服务 ${REDIS_SOURCE_SERVICE}"
            log_info "[dry-run] 源码版需要端口 ${REDIS_PORT} 空闲；若发行版 Redis 正在运行会拒绝"
            return 0
        fi
        _redis_source_install "$ver"
        return $?
    fi

    if redis_source_mode; then
        die "当前 Redis 是源码版（$(redis_source_version)），不能直接切回 auto：先执行 uninstall --with redis（保留数据），再重跑 --redis-version auto 或直接选 8 / 7 升级"
    fi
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
    local pkg='' adopted=0 ver_inst='' unit=''
    local -a avail=()
    if redis_present; then
        adopted=1
        log_warn '检测到本机已有 Redis：跳过装包，只确保服务运行；不改发行版配置，也不接管为脚本托管'
    else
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
            die "发行版仓库中找不到 Redis/Valkey 服务端包（候选：$(redis_pkg_candidates | tr '\n' ' ')）。请启用仓库 / 刷新索引后重跑，或改选 --redis-version 8 / 7 源码安装"
        fi
        pkg=${avail[0]}
        if [[ $pkg == valkey ]]; then
            log_info '该发行版已用 Valkey 替代 Redis（Redis 协议兼容分支），安装发行版包 valkey'
        fi
        log_info "安装 Redis 服务端包：$pkg"
        pkg_install "$pkg" || die "Redis 软件包安装失败：$pkg"
        state_set redis-pkg "$pkg" 2>/dev/null || true
    fi

    ver_inst=$(redis_version_installed 2>/dev/null || printf '')
    [[ -n $ver_inst ]] || ver_inst=${REDIS_VERSION_DEFAULT:-auto}
    if (( adopted == 0 )); then
        state_set "redis-${ver_inst}" "$ver_inst" 2>/dev/null || true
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
    log_info "Redis ${ver_inst} $( ((adopted)) && printf '沿用本机已有' || printf '安装完成' )：端口 $(redis_config_value port "${REDIS_PORT:-6379}") / 绑定 $(redis_config_value bind "${REDIS_BIND_ADDRESS:-127.0.0.1}")"
}

redis_status_line() {
    if ! redis_present; then
        printf 'Redis 未安装'
        return 0
    fi
    local ver unit state mode='' pkg=''
    ver=$(redis_version_installed 2>/dev/null || printf '未知版本')
    unit=$(redis_unit)
    if redis_source_mode; then
        mode='（源码）'
    else
        pkg=$(redis_installed_pkg 2>/dev/null || printf '')
        [[ $pkg == valkey ]] && mode='（Valkey，Redis 协议兼容）'
    fi
    if declare -F has_systemd >/dev/null 2>&1 && has_systemd; then
        state=$(systemctl is-active "$unit" 2>/dev/null || printf 'unknown')
    else
        state='non-systemd'
    fi
    printf 'Redis %s%s  unit=%s  状态=%s' "$ver" "$mode" "$unit" "$state"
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
    if redis_source_mode; then
        printf '安装方式 源码编译（大版本 %s）\n' "${ver%%.*}"
        printf '安装前缀 %s/%s，current 软链 %s/current\n' "$(redis_source_prefix)" "$ver" "$(redis_source_prefix)"
    elif [[ $(redis_installed_pkg 2>/dev/null || printf '') == valkey ]]; then
        printf '安装方式 发行版仓库（auto，Valkey，Redis 协议兼容）\n'
    else
        printf '安装方式 发行版仓库（auto）\n'
    fi
    printf '版本 %s\n' "$ver"
    printf '主配置 %s（%s）\n' "$cfg" "$(redis_source_mode && printf '脚本托管，不改发行版配置' || printf '发行版配置，脚本不改写')"
    printf '数据目录 %s\n' "$dir"
    printf '监听 %s:%s\n' "${bind%% *}" "$port"
    printf '服务 %s\n' "$unit"
}

redis_register_components() {
    if declare -F component_register >/dev/null 2>&1; then
        component_register redis 'Redis（缓存 / 消息队列）' service redis_version \
            REDIS_VERSION_CHOICES REDIS_VERSION_DEFAULT redis_install 1
    fi
}

redis_managed_pkg() {
    local pkg=''
    if declare -F state_get >/dev/null 2>&1; then
        pkg=$(state_get redis-pkg 2>/dev/null || printf '')
    fi
    [[ -n $pkg ]] || pkg=$(redis_installed_pkg 2>/dev/null || printf '')
    printf '%s' "$pkg"
}

redis_state_keys() {
    local d="${STATE_DIR:-}/state" f
    [[ -n ${STATE_DIR:-} && -d $d ]] || return 0
    for f in "$d"/redis-*; do
        [[ -f $f ]] || continue
        printf '%s\n' "${f##*/}"
    done
}
