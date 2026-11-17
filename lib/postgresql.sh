#!/usr/bin/env bash
# ===========================================================================
# PostgreSQL（本地数据库服务）：发行版包 + 最小化托管配置
# ---------------------------------------------------------------------------
# 设计要点：
#  1) 只监听回环地址（默认 127.0.0.1:5432）：初始化后不改 pg_hba.conf，
#     也不创建远程账号；需要对外时由用户自行配置认证与防火墙；
#  2) 不覆盖发行版 postgresql.conf / pg_hba.conf：监听地址与端口通过
#     `ALTER SYSTEM` 写入 postgresql.auto.conf，跨 Debian / RHEL 通用；
#  3) 已存在 PostgreSQL（用户自己装的）只确保服务在跑，不改配置、不接管；
#  4) 从 PostgreSQL 官方仓库装到发行版默认大版本，跨大版本只支持 dump/restore，
#     本模块不做原地 pg_upgrade；
#  5) 卸载只停本脚本安装的服务、卸本脚本安装的包、按 --purge-data 决定是否删
#     数据目录；用户配置与数据默认保留。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] lib/postgresql.sh 只能在 bash 下加载，请用 bash 执行主入口。' >&2
    exit 1
fi

# config/versions.conf 正常加载时会覆盖这里；单测 / 文档场景也能独立加载。
: "${POSTGRESQL_PKG_DEBIAN:=postgresql}"
: "${POSTGRESQL_PKG_RHEL:=postgresql-server}"
: "${POSTGRESQL_UNIT:=postgresql}"
: "${POSTGRESQL_BIND_ADDRESS:=127.0.0.1}"
: "${POSTGRESQL_PORT:=5432}"

# ---------------------------------------------------------------------------
# 小工具：公共库缺失时优雅降级（测试可只 source 本文件）
# ---------------------------------------------------------------------------
_postgresql_info() {
    if declare -F log_info >/dev/null 2>&1; then log_info "$*"
    else printf '[ OK ] %s\n' "$*" >&2; fi
    return 0
}
_postgresql_warn() {
    if declare -F log_warn >/dev/null 2>&1; then log_warn "$*"
    else printf '[WARN] %s\n' "$*" >&2; fi
    return 0
}
_postgresql_die() {
    if declare -F die >/dev/null 2>&1; then
        die "$*"
        return 1
    fi
    printf '[FAIL] %s\n' "$*" >&2
    return 1
}
_postgresql_step() {
    declare -F progress_step >/dev/null 2>&1 || return 0
    progress_step "$*" || true
    return 0
}
_postgresql_state_set() {
    declare -F state_set >/dev/null 2>&1 || return 0
    state_set "$1" "$2"
}
_postgresql_state_get() {
    declare -F state_get >/dev/null 2>&1 || return 0
    state_get "$1"
}
_postgresql_state_has() {
    declare -F state_has >/dev/null 2>&1 || return 1
    state_has "$1"
}

# ---------------------------------------------------------------------------
# 查询：包 / 版本 / 集群 / 数据目录
# ---------------------------------------------------------------------------
postgresql_pkg() {
    case ${OS_FAMILY:-debian} in
        rhel) printf '%s' "${POSTGRESQL_PKG_RHEL:-postgresql-server}" ;;
        *)    printf '%s' "${POSTGRESQL_PKG_DEBIAN:-postgresql}" ;;
    esac
}

postgresql_unit() {
    local u=${POSTGRESQL_UNIT:-postgresql}
    printf '%s' "${u%.service}"
}

_postgresql_pkg_installed() {
    if declare -F pkg_installed >/dev/null 2>&1; then
        pkg_installed "$(postgresql_pkg)"
        return $?
    fi
    command -v postgres >/dev/null 2>&1
}

postgresql_present() {
    command -v postgres >/dev/null 2>&1 && return 0
    command -v pg_ctl >/dev/null 2>&1 && return 0
    _postgresql_pkg_installed && return 0
    command -v psql >/dev/null 2>&1
}

postgresql_bin() {
    local b
    b=$(command -v psql 2>/dev/null || printf '')
    [[ -n $b ]] || b=/usr/bin/psql
    printf '%s' "$b"
}

postgresql_dump_bin() {
    command -v pg_dumpall 2>/dev/null || printf ''
}

# 集群清单：Ver|Cluster|Port|Status|Owner|DataDir
postgresql_clusters() {
    command -v pg_lsclusters >/dev/null 2>&1 || return 1
    pg_lsclusters --no-header 2>/dev/null | awk 'NF >= 6 { printf "%s|%s|%s|%s|%s|%s\n", $1, $2, $3, $4, $5, $6 }'
}

postgresql_data_dir() {
    local line
    if command -v pg_lsclusters >/dev/null 2>&1; then
        line=$(pg_lsclusters --no-header 2>/dev/null | awk '$4 == "online" { print $6; exit }')
        [[ -n $line ]] || line=$(pg_lsclusters --no-header 2>/dev/null | awk 'NR == 1 { print $6 }')
        if [[ -n $line ]]; then
            printf '%s' "$line"
            return 0
        fi
    fi
    case ${OS_FAMILY:-debian} in
        rhel) printf '%s' "${POSTGRESQL_DATA_DIR:-/var/lib/pgsql/data}" ;;
        *)
            line=$(find /var/lib/postgresql -maxdepth 3 -type f -name PG_VERSION -print 2>/dev/null | head -n1)
            if [[ -n $line ]]; then
                printf '%s' "$(dirname "$line")"
            else
                printf '%s' /var/lib/postgresql
            fi ;;
    esac
}

postgresql_conf_dir() {
    case ${OS_FAMILY:-debian} in
        rhel) printf '%s' "$(postgresql_data_dir)" ;;
        *)
            local f
            f=$(find /etc/postgresql -maxdepth 3 -type f -name postgresql.conf -print 2>/dev/null | head -n1)
            [[ -n $f ]] && printf '%s' "$(dirname "$f")" || printf '%s' /etc/postgresql ;;
    esac
}

postgresql_installed_version() {
    local bin out=''
    bin=$(postgresql_bin)
    if [[ -x $bin ]]; then
        out=$("$bin" --version 2>/dev/null || printf '')
    fi
    if [[ -z $out ]] && command -v postgres >/dev/null 2>&1; then
        out=$(postgres --version 2>/dev/null || printf '')
    fi
    if [[ -z $out ]] && command -v pg_lsclusters >/dev/null 2>&1; then
        out=$(pg_lsclusters --no-header 2>/dev/null | awk 'NR == 1 { print $1 }')
    fi
    printf '%s' "$out" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1
}

# 归属：state 里记录了本脚本安装的包，且本机仍能检测到实例。
postgresql_managed() {
    _postgresql_state_has postgresql-pkg || return 1
    postgresql_present
}

postgresql_state_keys() {
    local d='' f=''
    d="${STATE_DIR:-}/state"
    [[ -n ${STATE_DIR:-} && -d $d ]] || return 0
    for f in "$d"/postgresql-*; do
        [[ -f $f ]] || continue
        printf '%s\n' "${f##*/}"
    done
    return 0
}

# ---------------------------------------------------------------------------
# 配置校验
# ---------------------------------------------------------------------------
postgresql_validate_config() {
    local ok=0 bind port unit pkg
    bind=${POSTGRESQL_BIND_ADDRESS:-}
    port=${POSTGRESQL_PORT:-}
    unit=$(postgresql_unit)
    pkg=$(postgresql_pkg)

    case $bind in
        127.*|::1) ;;
        '') _postgresql_warn 'POSTGRESQL_BIND_ADDRESS 不能为空：数据库默认只监听回环地址'; ok=1 ;;
        *) _postgresql_warn "POSTGRESQL_BIND_ADDRESS 必须是回环地址（127.x / ::1）：$bind（对外提供访问请自行配置 pg_hba.conf 与防火墙）"; ok=1 ;;
    esac
    if [[ ! $port =~ ^[0-9]+$ ]] || (( 10#${port:-0} < 1 || 10#${port:-0} > 65535 )); then
        _postgresql_warn "POSTGRESQL_PORT 必须是 1-65535 的整数：${port:-空}"
        ok=1
    fi
    if [[ ! $unit =~ ^[A-Za-z0-9_.@-]+$ ]]; then
        _postgresql_warn "POSTGRESQL_UNIT 含非法字符：${unit:-空}"
        ok=1
    fi
    if [[ ! $pkg =~ ^[A-Za-z0-9][A-Za-z0-9+._-]*$ ]]; then
        _postgresql_warn "POSTGRESQL 软件包名含非法字符：${pkg:-空}"
        ok=1
    fi
    return $ok
}

# ---------------------------------------------------------------------------
# 服务状态 / SQL
# ---------------------------------------------------------------------------
postgresql_ready() {
    local host=${POSTGRESQL_BIND_ADDRESS:-127.0.0.1} port=${1:-${POSTGRESQL_PORT:-5432}}
    if command -v pg_isready >/dev/null 2>&1; then
        pg_isready -q -h "$host" -p "$port" >/dev/null 2>&1
        return $?
    fi
    if command -v psql >/dev/null 2>&1; then
        psql -X -Atqc 'SELECT 1' -d postgres -p "$port" >/dev/null 2>&1
        return $?
    fi
    return 1
}

# 当前实例实际监听端口。pg_lsclusters 读的是发行版 postgresql.conf，
# 不会反映 ALTER SYSTEM 写入 auto.conf 的 port，因此必须实际连接探测：
# 依次尝试配置端口（期望值）、状态记录端口（上次托管成功的值）、集群端口
# （首次安装尚未 ALTER SYSTEM 时）；都不通时回退配置端口。
postgresql_running_port() {
    local configured=${POSTGRESQL_PORT:-5432} stated='' port=''
    stated=$(_postgresql_state_get postgresql-port 2>/dev/null || true)
    for port in "$configured" "$stated"; do
        [[ $port =~ ^[0-9]+$ ]] || continue
        postgresql_ready "$port" && { printf '%s' "$port"; return 0; }
    done
    while IFS='|' read -r _ver _cluster port _status _owner _data; do
        [[ $port =~ ^[0-9]+$ ]] || continue
        postgresql_ready "$port" && { printf '%s' "$port"; return 0; }
    done < <(postgresql_clusters 2>/dev/null || true)
    if [[ $configured =~ ^[0-9]+$ ]]; then
        printf '%s' "$configured"
    else
        printf '%s' "$stated"
    fi
}

postgresql_wait_ready() {
    local tries=${1:-30} port=${2:-${POSTGRESQL_PORT:-5432}} i
    for ((i = 0; i < tries; i++)); do
        postgresql_ready "$port" && return 0
        sleep 1
    done
    return 1
}

# 以 postgres 系统账号执行 SQL：本地 peer 认证，不需要密码，也不改 pg_hba.conf。
postgresql_psql() {
    local sql=${1:-} db=${2:-postgres} port=${3:-}
    [[ -n $sql ]] || return 1
    command -v psql >/dev/null 2>&1 || return 1
    [[ -n $port ]] || port=$(postgresql_running_port)
    if [[ ${EUID:-0} -eq 0 ]]; then
        if command -v runuser >/dev/null 2>&1; then
            runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -d "$db" -p "$port" -Atqc "$sql"
            return $?
        fi
        if command -v su >/dev/null 2>&1; then
            su -s /bin/sh postgres -c "psql -X -v ON_ERROR_STOP=1 -d '$db' -p '$port' -Atqc \"$sql\""
            return $?
        fi
        return 1
    fi
    psql -X -v ON_ERROR_STOP=1 -d "$db" -p "$port" -Atqc "$sql"
}

# 初始化实例：Debian 包会自动创建集群；RHEL 需要 postgresql-setup --initdb。
_postgresql_initdb() {
    local data
    data=$(postgresql_data_dir)
    [[ -f $data/PG_VERSION ]] && return 0
    case ${OS_FAMILY:-debian} in
        debian)
            if command -v pg_createcluster >/dev/null 2>&1; then
                local ver
                ver=$(find /usr/lib/postgresql -maxdepth 1 -mindepth 1 -type d -printf '%f\n' 2>/dev/null \
                    | sort -V | tail -n1)
                if [[ -n $ver ]]; then
                    _postgresql_info "创建 PostgreSQL 集群：$ver/main"
                    pg_createcluster "$ver" main --start || return 1
                fi
            fi ;;
        *)
            if command -v postgresql-setup >/dev/null 2>&1; then
                _postgresql_info '初始化 PostgreSQL 数据目录（postgresql-setup --initdb）'
                postgresql-setup --initdb || return 1
            elif [[ ! -f $data/PG_VERSION ]]; then
                _postgresql_warn "未找到 PostgreSQL 初始化工具，请手工初始化数据目录：$data"
            fi ;;
    esac
    return 0
}

postgresql_start() {
    local unit ver cluster status line port
    unit=$(postgresql_unit)
    if declare -F service_start_soft >/dev/null 2>&1; then
        service_start_soft "$unit" || true
    fi
    port=$(postgresql_running_port)
    postgresql_ready "$port" && return 0
    # Debian 的 postgresql.service 是 meta unit，systemctl start 不会拉起集群；
    # 先把 offline 集群拉起来，再按集群实际端口等待。
    if [[ ${OS_FAMILY:-debian} == debian ]] && command -v pg_ctlcluster >/dev/null 2>&1; then
        while IFS= read -r line; do
            [[ -n $line ]] || continue
            ver=${line%%|*}; line=${line#*|}
            cluster=${line%%|*}; line=${line#*|}
            line=${line#*|}
            status=${line%%|*}
            [[ $status == online ]] && continue
            pg_ctlcluster "$ver" "$cluster" start >>"${WS_LOG:-/dev/null}" 2>&1 || true
        done < <(postgresql_clusters)
        port=$(postgresql_running_port)
        postgresql_ready "$port" && return 0
    fi
    postgresql_wait_ready "${1:-30}" "$port"
}

postgresql_restart() {
    local unit rc=0 ver cluster status line
    unit=$(postgresql_unit)
    # Debian 的 postgresql.service 只是 meta unit，真正干活的是 postgresql@<ver>-<cluster>：
    # 用 pg_ctlcluster 逐集群重启，避免 systemctl restart postgresql 只重启一个空壳。
    # 只重启 online 集群，不把用户刻意停掉的其它集群顺手拉起来。
    if [[ ${OS_FAMILY:-debian} == debian ]] && command -v pg_ctlcluster >/dev/null 2>&1; then
        while IFS= read -r line; do
            [[ -n $line ]] || continue
            ver=${line%%|*}; line=${line#*|}
            cluster=${line%%|*}; line=${line#*|}
            line=${line#*|}
            status=${line%%|*}
            [[ $status == online ]] || continue
            pg_ctlcluster "$ver" "$cluster" restart >>"${WS_LOG:-/dev/null}" 2>&1 || rc=1
        done < <(postgresql_clusters)
    fi
    if (( rc != 0 )) || { [[ ${OS_FAMILY:-debian} != debian ]] || ! command -v pg_ctlcluster >/dev/null 2>&1; }; then
        if command -v systemctl >/dev/null 2>&1 && declare -F has_systemd >/dev/null 2>&1 && has_systemd; then
            systemctl restart "$unit" >>"${WS_LOG:-/dev/null}" 2>&1 || rc=1
        elif command -v service >/dev/null 2>&1; then
            service "$unit" restart >>"${WS_LOG:-/dev/null}" 2>&1 || rc=1
        fi
    fi
    postgresql_wait_ready "${1:-30}"
}

# 通过 ALTER SYSTEM 写 postgresql.auto.conf：不改发行版 postgresql.conf，
# 跨 Debian / RHEL 使用同一路径；listen_addresses / port 都要重启后生效。
postgresql_apply_settings() {
    local bind=${POSTGRESQL_BIND_ADDRESS:-127.0.0.1} port=${POSTGRESQL_PORT:-5432}
    if ! postgresql_psql "ALTER SYSTEM SET listen_addresses = '$bind';" >/dev/null 2>&1; then
        _postgresql_warn '写入 listen_addresses 失败：请确认 postgres 账号可本地登录（peer 认证）'
        return 1
    fi
    if ! postgresql_psql "ALTER SYSTEM SET port = $port;" >/dev/null 2>&1; then
        _postgresql_warn '写入 port 失败：请确认 postgres 账号可本地登录（peer 认证）'
        return 1
    fi
    _postgresql_state_set postgresql-settings 'listen_addresses,port'
    return 0
}

postgresql_verify_settings() {
    local bind port cur_bind cur_port
    bind=${POSTGRESQL_BIND_ADDRESS:-127.0.0.1}
    port=${POSTGRESQL_PORT:-5432}
    cur_bind=$(postgresql_psql 'SHOW listen_addresses;' 2>/dev/null | tr -d '[:space:]')
    cur_port=$(postgresql_psql 'SHOW port;' 2>/dev/null | tr -d '[:space:]')
    [[ $cur_bind == "$bind" && $cur_port == "$port" ]]
}

# ---------------------------------------------------------------------------
# 端口占用
# ---------------------------------------------------------------------------
_postgresql_owner_is_self() {
    local owner=${1:-} exe comm
    exe=${owner#*|}; comm=${exe#*|}; exe=${exe%%|*}
    [[ ${comm,,} == *postgres* ]] && return 0
    [[ ${exe##*/} == postgres ]] && return 0
    [[ ${exe##*/} == postmaster ]] && return 0
    return 1
}

# ---------------------------------------------------------------------------
# 安装（component_install_one 以 postgresql_install <id> <ver> 调用）
# ---------------------------------------------------------------------------
postgresql_install() {
    local id=${1:-postgresql} ver=${2:-}
    local pkg unit data owned=0 had=0 owner='' rc=0
    pkg=$(postgresql_pkg)
    unit=$(postgresql_unit)
    _postgresql_step 'PostgreSQL'

    if ! postgresql_validate_config; then
        _postgresql_die 'PostgreSQL 配置无效：请按上方告警修正 config/versions.conf 后重跑'
        return 1
    fi

    _postgresql_state_has postgresql-pkg && owned=1
    postgresql_present && had=1

    # 已有安装但不是本脚本托管：只确保服务在跑，不覆盖任何配置。
    if (( had == 1 && owned == 0 )); then
        if [[ ${DRY_RUN:-0} -eq 1 ]]; then
            _postgresql_info "[dry-run] 检测到本机已有 PostgreSQL：将沿用，不改监听配置、不接管"
            return 0
        fi
        ver=$(postgresql_installed_version 2>/dev/null || printf '已安装')
        _postgresql_warn "检测到本机已有 PostgreSQL ${ver}：沿用现有服务与配置，不修改 postgresql.conf / pg_hba.conf，也不接管为脚本托管"
        if declare -F service_start_soft >/dev/null 2>&1; then
            service_start_soft "$unit" || _postgresql_warn "PostgreSQL 服务 $unit 启动失败：请查看 systemctl status $unit"
        fi
        _postgresql_php_pdo
        _postgresql_info "PostgreSQL ${ver}（沿用本机已有，未改动配置）"
        return 0
    fi

    # 端口占用检查：允许当前 PostgreSQL 自己占着（后面会重启）。
    if declare -F ws_port_owner >/dev/null 2>&1; then
        owner=$(ws_port_owner "$POSTGRESQL_PORT" 2>/dev/null || printf '')
        if [[ -n $owner ]] && ! _postgresql_owner_is_self "$owner"; then
            _postgresql_die "端口 ${POSTGRESQL_PORT} 已被占用（${owner#*|*}）；请先停用占用进程，或在 versions.conf 改 POSTGRESQL_PORT 后重跑"
            return 1
        fi
    fi

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        if (( had )); then
            _postgresql_info "[dry-run] 已安装 PostgreSQL：更新回环监听配置并重启服务"
        else
            _postgresql_info "[dry-run] 将安装软件包 $pkg"
        fi
        _postgresql_info "[dry-run] 监听 ${POSTGRESQL_BIND_ADDRESS}:${POSTGRESQL_PORT}（ALTER SYSTEM，不改发行版 postgresql.conf）"
        _postgresql_info "[dry-run] 启用并启动 ${unit}；RHEL 系首次会执行 postgresql-setup --initdb"
        _postgresql_php_pdo
        return 0
    fi

    if (( had == 0 )); then
        if declare -F apt_update_once >/dev/null 2>&1; then
            apt_update_once || true
        fi
        if declare -F pkg_available >/dev/null 2>&1 && ! pkg_available "$pkg"; then
            _postgresql_die "软件源中找不到 $pkg：请检查系统源后重跑（RHEL / Rocky 需启用 postgresql 模块）"
            return 1
        fi
        if declare -F pkg_install >/dev/null 2>&1; then
            pkg_install "$pkg" || return 1
        else
            _postgresql_die '包管理模块未加载，无法安装 PostgreSQL'
            return 1
        fi
        _postgresql_state_set postgresql-pkg "$pkg"
    fi

    if ! declare -F has_systemd >/dev/null 2>&1 || ! has_systemd; then
        _postgresql_warn '非 systemd 环境：请手工确认 PostgreSQL 只监听回环地址并设置开机自启'
    fi

    if ! _postgresql_initdb; then
        _postgresql_die 'PostgreSQL 数据目录初始化失败；请查看日志后重跑'
        return 1
    fi

    if ! postgresql_start; then
        _postgresql_die "PostgreSQL 服务启动失败：请查看 journalctl -u $unit 后重跑"
        return 1
    fi

    if ! postgresql_apply_settings; then
        _postgresql_die 'PostgreSQL 监听配置写入失败；服务已安装但未完成配置，请查看日志后重跑'
        return 1
    fi
    if ! postgresql_restart; then
        _postgresql_die "PostgreSQL 重启后未就绪：请查看 journalctl -u $unit 后重跑"
        return 1
    fi
    if ! postgresql_verify_settings; then
        _postgresql_die "PostgreSQL 监听配置未生效（期望 ${POSTGRESQL_BIND_ADDRESS}:${POSTGRESQL_PORT}）；请查看日志后重跑"
        return 1
    fi

    ver=$(postgresql_installed_version 2>/dev/null || printf 'unknown')
    data=$(postgresql_data_dir 2>/dev/null || printf '')
    _postgresql_state_set postgresql-version "$ver"
    _postgresql_state_set postgresql-unit "$unit"
    _postgresql_state_set postgresql-port "$POSTGRESQL_PORT"
    [[ -n $data ]] && _postgresql_state_set postgresql-datadir "$data"
    _postgresql_php_pdo
    _postgresql_info "PostgreSQL ${ver} 已就绪：监听 ${POSTGRESQL_BIND_ADDRESS}:${POSTGRESQL_PORT}（unit=$unit）"
    return 0
}

# ---------------------------------------------------------------------------
# PHP 扩展：pdo_pgsql（检测已安装的 PHP-FPM 小版本，按发行版映射包名）
# ---------------------------------------------------------------------------
_postgresql_php_pdo() {
    local d ver pkg installed=() x
    local -a found=()
    local php_etc=${POSTGRESQL_PHP_ETC:-/etc/php}
    for d in "$php_etc"/*/fpm; do
        [[ -d $d ]] || continue
        ver=$(basename "$(dirname "$d")")
        [[ $ver =~ ^[0-9]+\.[0-9]+$ ]] || continue
        found+=("$ver")
    done
    if ((${#found[@]} == 0)); then
        if [[ ${DRY_RUN:-0} -eq 1 ]]; then
            _postgresql_info '[dry-run] 未检测到 PHP-FPM：跳过 pdo_pgsql 扩展'
        fi
        return 0
    fi
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        _postgresql_info "[dry-run] 将安装 PHP pdo_pgsql 扩展（PHP ${found[*]}）"
        return 0
    fi
    for ver in "${found[@]}"; do
        case ${OS_FAMILY:-debian} in
            debian) pkg="php${ver}-pgsql" ;;
            *)      pkg=php-pgsql ;;
        esac
        if declare -F pkg_installed >/dev/null 2>&1 && pkg_installed "$pkg"; then
            continue
        fi
        if declare -F pkg_available >/dev/null 2>&1 && ! pkg_available "$pkg"; then
            _postgresql_warn "仓库中找不到 $pkg：PHP ${ver} 的 pdo_pgsql 未安装，可稍后手工补装"
            continue
        fi
        if declare -F php_install_soft >/dev/null 2>&1; then
            php_install_soft "$pkg" || { _postgresql_warn "$pkg 安装失败；可稍后手工补装"; continue; }
        elif declare -F pkg_install >/dev/null 2>&1; then
            pkg_install "$pkg" || { _postgresql_warn "$pkg 安装失败；可稍后手工补装"; continue; }
        else
            continue
        fi
        installed+=("$pkg")
    done
    if ((${#installed[@]})); then
        local old merged=()
        old=$(_postgresql_state_get postgresql-php-pkgs)
        for x in $old "${installed[@]}"; do
            [[ " ${merged[*]-} " == *" $x "* ]] || merged+=("$x")
        done
        _postgresql_state_set postgresql-php-pkgs "${merged[*]}"
        _postgresql_info "已安装 PHP pdo_pgsql：${installed[*]}"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 备份 / 恢复：pg_dumpall，逻辑备份，跨大版本恢复也走这条路
# ---------------------------------------------------------------------------
postgresql_backup_dump() {
    local dir=${1:-} label=${2:-PostgreSQL 备份} dump file rc=0 port
    PG_BACKUP_LAST_FILE=''
    postgresql_present || { _postgresql_info '未检测到 PostgreSQL 服务端，跳过 PostgreSQL 备份'; return 0; }
    dump=$(postgresql_dump_bin)
    if [[ -z $dump ]]; then
        _postgresql_warn '未找到 pg_dumpall，无法备份 PostgreSQL'
        return 1
    fi
    port=$(postgresql_running_port)
    if ! postgresql_ready "$port"; then
        _postgresql_warn 'PostgreSQL 未就绪，无法生成一致的逻辑备份'
        return 1
    fi
    [[ -n $dir ]] || dir="${WS_BACKUP_DIR:-${BACKUP_ROOT:-/root}/backups}/postgresql"
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        _postgresql_info "[dry-run] 将备份 PostgreSQL 到 $dir（$dump，端口 $port）"
        return 0
    fi
    mkdir -p "$dir" || { _postgresql_warn "无法创建 PostgreSQL 备份目录：$dir"; return 1; }
    chmod 700 "$dir" 2>/dev/null || true
    file="$dir/pg-all-$(date +%Y%m%d-%H%M%S).sql.gz"
    # 排除 postgres / template0 / template1：
    #   * postgres：--clean 时无法在当前连接的库里 DROP 自己；
    #   * template0 / template1：模板库不能 DROP / 覆盖，恢复时会直接报错。
    # 同时过滤 postgres 角色的 DROP / CREATE：恢复会话就是 postgres，不能删除自己；
    # CREATE 也会因角色已存在而失败。其它角色与密码仍完整备份。
    local -a args=(--clean --if-exists --exclude-database=postgres \
        --exclude-database=template0 --exclude-database=template1)
    if [[ ${EUID:-0} -eq 0 ]] && command -v runuser >/dev/null 2>&1; then
        runuser -u postgres -- "$dump" "${args[@]}" -p "$port" 2>>"${WS_LOG:-/dev/null}" \
            | sed -e '/^DROP ROLE IF EXISTS postgres;$/d' -e '/^CREATE ROLE postgres;$/d' \
            | gzip -c >"$file" || rc=$?
    else
        "$dump" "${args[@]}" -p "$port" 2>>"${WS_LOG:-/dev/null}" \
            | sed -e '/^DROP ROLE IF EXISTS postgres;$/d' -e '/^CREATE ROLE postgres;$/d' \
            | gzip -c >"$file" || rc=$?
    fi
    if (( rc != 0 )) || [[ ! -s $file ]]; then
        rm -f -- "$file" 2>/dev/null || true
        _postgresql_warn "PostgreSQL 备份失败（$dump 退出码 $rc）；详见 ${WS_LOG:-日志}"
        return 1
    fi
    chmod 600 "$file" 2>/dev/null || true
    PG_BACKUP_LAST_FILE=$file
    _postgresql_info "${label}已生成：$file"
    return 0
}

postgresql_restore_file() {
    local file=${1:-} port
    [[ -f $file ]] || { _postgresql_warn "PostgreSQL 备份文件不存在：$file"; return 1; }
    postgresql_present || { _postgresql_warn '未检测到 PostgreSQL 服务端，无法恢复'; return 1; }
    port=$(postgresql_running_port)
    postgresql_ready "$port" || { _postgresql_warn 'PostgreSQL 未就绪：请先启动服务再恢复'; return 1; }
    # 备份会 DROP / 重建所有用户库；活跃连接会让 DROP DATABASE 失败。
    # 恢复动作本身已经确认覆盖数据，这里先断开其它用户库连接（保留 postgres / 模板库和当前会话）。
    _postgresql_info '恢复前断开其它用户库的现有连接'
    postgresql_psql "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IS NOT NULL AND datname NOT IN ('postgres', 'template0', 'template1') AND pid <> pg_backend_pid();" >/dev/null 2>&1 \
        || _postgresql_warn '无法断开现有数据库连接；恢复可能因活跃连接中止'
    _postgresql_info "导入 PostgreSQL 备份：$file（端口 $port）"
    if [[ ${EUID:-0} -eq 0 ]] && command -v runuser >/dev/null 2>&1; then
        gzip -dc -- "$file" | runuser -u postgres -- psql -X -p "$port" -v ON_ERROR_STOP=1 -d postgres >>"${WS_LOG:-/dev/null}" 2>&1
    else
        gzip -dc -- "$file" | psql -X -p "$port" -v ON_ERROR_STOP=1 -d postgres >>"${WS_LOG:-/dev/null}" 2>&1
    fi
    if ((${PIPESTATUS[1]} != 0)); then
        _postgresql_warn 'PostgreSQL 恢复失败；详见日志'
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 状态 / 报表 / 注册 / 帮助
# ---------------------------------------------------------------------------
postgresql_status_line() {
    local ver bind port state
    if ! postgresql_present; then
        printf '未安装'
        return 0
    fi
    ver=$(postgresql_installed_version 2>/dev/null || printf '')
    bind=${POSTGRESQL_BIND_ADDRESS:-127.0.0.1}
    port=$(postgresql_running_port)
    if postgresql_ready "$port" 2>/dev/null; then state='运行中'; else state='未运行'; fi
    if postgresql_managed; then
        printf 'PostgreSQL %s  服务 %s  %s:%s（脚本托管）' \
            "${ver:-已安装（版本探测失败）}" "$state" "$bind" "$port"
    else
        printf 'PostgreSQL %s  服务 %s（非本脚本托管）' \
            "${ver:-已安装（版本探测失败）}" "$state"
    fi
    return 0
}

postgresql_report_lines() {
    local ver data port
    postgresql_present || return 0
    ver=$(postgresql_installed_version 2>/dev/null || printf '未知版本')
    data=$(postgresql_data_dir 2>/dev/null || printf '')
    port=$(postgresql_running_port)
    printf '版本 %s\n' "$ver"
    printf '监听 %s:%s（仅回环；认证仍走发行版 pg_hba.conf）\n' \
        "${POSTGRESQL_BIND_ADDRESS:-127.0.0.1}" "$port"
    printf '服务 %s\n' "$(postgresql_unit)"
    [[ -n $data ]] && printf '数据目录 %s\n' "$data"
    if postgresql_managed; then
        printf '配置：listen_addresses / port 由本脚本通过 ALTER SYSTEM 写入\n'
    else
        printf '配置：本机既有安装，脚本未接管（未修改 postgresql.conf / pg_hba.conf）\n'
    fi
    return 0
}

postgresql_register_components() {
    if ! declare -F component_register >/dev/null 2>&1; then
        _postgresql_warn '组件注册表（lib/components.sh）未加载：跳过 PostgreSQL 注册'
        return 1
    fi
    component_register postgresql 'PostgreSQL（本地数据库）' db \
        '' '' '' postgresql_install 1
    return 0
}

postgresql_help_text() {
    printf '  postgresql                  随 --with postgresql 安装发行版 PostgreSQL，\n'
    printf '                              默认只监听 127.0.0.1:5432；不改 pg_hba.conf，\n'
    printf '                              跨大版本请用 pg_dumpall / restore 迁移\n'
    return 0
}
