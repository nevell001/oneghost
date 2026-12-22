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
#  4) 默认安装发行版仓库的大版本（POSTGRESQL_VERSION=auto）；显式指定大版本时，
#     若发行版没有该版本的版本化包则启用 PGDG 官方仓库（apt / yum），公钥按指纹
#     校验后导入；本机已有其它大版本时拒绝安装（跨大版本只支持 dump/restore，
#     本模块不做原地 pg_upgrade）；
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
: "${POSTGRESQL_VERSION:=auto}"
: "${POSTGRESQL_VERSION_CHOICES:=auto 18 17 16}"
: "${PGDG_APT_BASE:=https://apt.postgresql.org/pub/repos/apt}"
: "${PGDG_APT_KEY_URL:=https://www.postgresql.org/media/keys/ACCC4CF8.asc}"
: "${PGDG_APT_KEY_FINGERPRINT:=B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8}"
: "${PGDG_KEYRING:=/usr/share/keyrings/pgdg-oneghost.gpg}"
: "${PGDG_APT_LIST:=/etc/apt/sources.list.d/oneghost-pgdg.list}"
: "${PGDG_RPM_BASE:=https://download.postgresql.org/pub/repos/yum}"
: "${PGDG_RPM_KEY_URL:=https://download.postgresql.org/pub/repos/yum/keys/PGDG-RPM-GPG-KEY-RHEL}"
: "${PGDG_RPM_KEY_FINGERPRINT:=D4BF08AE67A0B4C7A1DBCCD240BCA2B408B40D20}"
: "${PGDG_RPM_KEY_FILE:=/etc/pki/rpm-gpg/RPM-GPG-KEY-PGDG}"
: "${PGDG_YUM_REPO:=/etc/yum.repos.d/oneghost-pgdg.repo}"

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
# 只取大版本；auto / 空 / none 输出空。17.5 这类写法按 17 处理，非法值原样返回
# 交给 postgresql_validate_config 报错。
postgresql_requested_version() {
    local v=${1-${POSTGRESQL_VERSION:-auto}}
    v=$(printf '%s' "$v" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    v=${v#postgresql}
    v=${v#-}
    case $v in ''|auto|default|distro|none) return 0 ;; esac
    if [[ $v =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
        printf '%s' "${v%%.*}"
    else
        printf '%s' "$v"
    fi
}

postgresql_major_of() {
    local v=${1:-}
    printf '%s' "${v%%.*}"
}

# 查询已安装实例时优先用配置里的显式版本；配置是 auto 但之前用 CLI 装过
# 版本化包时，退回状态里记录的 major（否则 status / 重跑会找不到 PGDG 实例）。
# 只认版本化包：发行版包安装也会记录 major，但它的 unit / 路径不是版本化的。
_postgresql_state_versioned_pkg() {
    local p
    p=$(_postgresql_state_get postgresql-pkg 2>/dev/null || true)
    case ${OS_FAMILY:-debian} in
        rhel) [[ $p =~ ^postgresql[0-9]+-server$ ]] ;;
        *)    [[ $p =~ ^postgresql-[0-9]+$ ]] ;;
    esac
}

# 版本化安装目录（PGDG / Debian 版本化包）里的可执行文件；发行版 meta 包不在其中。
_postgresql_versioned_bin() {
    local name=${1:-} p
    [[ -n $name ]] || return 1
    for p in /usr/pgsql-*/bin/$name /usr/lib/postgresql/*/bin/$name; do
        [[ -x $p ]] && { printf '%s' "$p"; return 0; }
    done
    return 1
}

# 从版本化服务器二进制推断大版本（多个时取最大）。用于 state 丢失或
# 配置 auto 时仍能识别 PGDG 安装，不能只靠 state。
_postgresql_versioned_major() {
    local p m
    for p in /usr/pgsql-*/bin/postgres /usr/lib/postgresql/*/bin/postgres; do
        [[ -x $p ]] || continue
        case $p in
            /usr/pgsql-*) m=${p#/usr/pgsql-}; m=${m%%/*} ;;
            /usr/lib/postgresql/*) m=${p#/usr/lib/postgresql/}; m=${m%%/*} ;;
            *) continue ;;
        esac
        [[ $m =~ ^[0-9]+$ ]] && printf '%s\n' "$m"
    done | sort -Vr | head -n1
}

_postgresql_active_major() {
    local m
    m=$(postgresql_requested_version)
    if [[ -z $m ]] && _postgresql_state_versioned_pkg; then
        m=$(_postgresql_state_get postgresql-major 2>/dev/null || true)
    fi
    if [[ -z $m ]]; then
        m=$(_postgresql_versioned_major 2>/dev/null || true)
    fi
    printf '%s' "$m"
}

# 优先取版本化安装目录里的工具（RHEL 的 PGDG 包只放 /usr/pgsql-<ver>/bin，
# 不写 /usr/bin），找不到再退回 PATH。
_postgresql_tool_path() {
    local name=$1 req p
    req=$(_postgresql_active_major)
    if [[ -n $req ]]; then
        for p in "/usr/pgsql-${req}/bin/${name}" "/usr/lib/postgresql/${req}/bin/${name}"; do
            [[ -x $p ]] && { printf '%s' "$p"; return 0; }
        done
    fi
    command -v "$name" 2>/dev/null || true
}

postgresql_pkg() {
    local req
    req=$(postgresql_requested_version)
    case ${OS_FAMILY:-debian} in
        rhel)
            if [[ -n $req ]]; then
                printf 'postgresql%s-server' "$req"
            else
                printf '%s' "${POSTGRESQL_PKG_RHEL:-postgresql-server}"
            fi ;;
        *)
            if [[ -n $req ]]; then
                printf 'postgresql-%s' "$req"
            else
                printf '%s' "${POSTGRESQL_PKG_DEBIAN:-postgresql}"
            fi ;;
    esac
}

postgresql_unit() {
    local u=${POSTGRESQL_UNIT:-postgresql} req
    req=$(_postgresql_active_major)
    # RHEL 的 PGDG 包使用版本化 unit（postgresql-16）；Debian 仍是 meta unit，
    # 真正干活的是 postgresql@<ver>-<cluster>，由 pg_ctlcluster 逐集群处理。
    # 显式版本但本机是发行版同大版本包时，发行版 unit 仍是 postgresql，不能套版本化名字。
    if [[ ${OS_FAMILY:-debian} == rhel && -n $req && $u == postgresql ]]; then
        if _postgresql_state_versioned_pkg || [[ -x "/usr/pgsql-${req}/bin/postgres" ]]; then
            u="postgresql-${req}"
        elif ! command -v postgres >/dev/null 2>&1; then
            u="postgresql-${req}"   # 全新安装，等 PGDG 包落地
        fi
    fi
    printf '%s' "${u%.service}"
}

_postgresql_pkg_installed() {
    local spkg
    spkg=$(_postgresql_state_get postgresql-pkg 2>/dev/null || true)
    if [[ -n $spkg ]] && declare -F pkg_installed >/dev/null 2>&1; then
        pkg_installed "$spkg" && return 0
    fi
    if declare -F pkg_installed >/dev/null 2>&1; then
        pkg_installed "$(postgresql_pkg)"
        return $?
    fi
    command -v postgres >/dev/null 2>&1
}

postgresql_present() {
    local req
    req=$(_postgresql_active_major)
    if [[ -n $req ]]; then
        # 显式版本时不要让「只有 psql 客户端」或其它大版本的实例冒充目标版本：
        # 先认该版本的服务端 / 包，再认本机已有集群（用于跨大版本冲突检测）。
        [[ -x "/usr/pgsql-${req}/bin/postgres" || -x "/usr/lib/postgresql/${req}/bin/postgres" ]] && return 0
        _postgresql_pkg_installed && return 0
        command -v postgres >/dev/null 2>&1 && return 0
        command -v pg_ctl >/dev/null 2>&1 && return 0
        [[ -n $(postgresql_clusters 2>/dev/null || true) ]] && return 0
        return 1
    fi
    command -v postgres >/dev/null 2>&1 && return 0
    command -v pg_ctl >/dev/null 2>&1 && return 0
    _postgresql_pkg_installed && return 0
    # PGDG / 版本化包的 postgres 在 /usr/pgsql-<ver>/bin，不在 PATH 里；
    # 只看 PATH 会把正在运行的版本化实例误判为未安装（state 丢失时也会）。
    [[ -n $(_postgresql_versioned_bin postgres 2>/dev/null || true) ]] && return 0
    # psql 只能作为最后兜底且不能单独成立「已装服务端」：只装客户端的机器
    # 走到这里就返回 1，install --with postgresql 才会真正去装服务端
    # （以前 client-only 会被当成已有安装沿用，结果什么都没装）。
    command -v psql >/dev/null 2>&1 && _postgresql_pkg_installed
}

# 只有数据目录（例如卸载后留下的 /var/lib/pgsql/data）不等于服务端已安装：
# 以前把它判成「已安装（版本探测失败）」，status / health / doctor 互相矛盾。
# 单独查出来供状态和体检提示，不再冒充已安装。
postgresql_residual_datadir() {
    local d
    postgresql_present 2>/dev/null && return 1
    local -a dirs=()
    if [[ -n ${OG_PG_DATADIRS:-} ]]; then
        # shellcheck disable=SC2206
        dirs=(${OG_PG_DATADIRS})
    else
        dirs=(/var/lib/pgsql/data /var/lib/pgsql/*/data /var/lib/postgresql/*/main)
    fi
    for d in "${dirs[@]}"; do
        [[ -n $d && -d $d && -f $d/PG_VERSION ]] || continue
        printf '%s' "$d"
        return 0
    done
    return 1
}

postgresql_bin() {
    local b
    b=$(_postgresql_tool_path psql)
    [[ -n $b ]] || b=/usr/bin/psql
    printf '%s' "$b"
}

postgresql_dump_bin() {
    _postgresql_tool_path pg_dumpall
}

# 集群清单：Ver|Cluster|Port|Status|Owner|DataDir
postgresql_clusters() {
    command -v pg_lsclusters >/dev/null 2>&1 || return 1
    pg_lsclusters --no-header 2>/dev/null | awk 'NF >= 6 { printf "%s|%s|%s|%s|%s|%s\n", $1, $2, $3, $4, $5, $6 }'
}

postgresql_data_dir() {
    local line req
    req=$(_postgresql_active_major)
    if command -v pg_lsclusters >/dev/null 2>&1; then
        # 显式版本时只认该大版本的集群，避免把机器上另一个大版本的数据目录当成目标
        if [[ -n $req ]]; then
            line=$(pg_lsclusters --no-header 2>/dev/null | awk -v v="$req" '$1 == v && $4 == "online" { print $6; exit }')
            [[ -n $line ]] || line=$(pg_lsclusters --no-header 2>/dev/null | awk -v v="$req" '$1 == v { print $6; exit }')
            if [[ -n $line ]]; then
                printf '%s' "$line"
                return 0
            fi
        fi
        line=$(pg_lsclusters --no-header 2>/dev/null | awk '$4 == "online" { print $6; exit }')
        [[ -n $line ]] || line=$(pg_lsclusters --no-header 2>/dev/null | awk 'NR == 1 { print $6 }')
        if [[ -n $line ]]; then
            printf '%s' "$line"
            return 0
        fi
    fi
    case ${OS_FAMILY:-debian} in
        rhel)
            if [[ -n ${POSTGRESQL_DATA_DIR:-} ]]; then
                printf '%s' "$POSTGRESQL_DATA_DIR"
            elif [[ -n $req ]] && { _postgresql_state_versioned_pkg || [[ -x "/usr/pgsql-${req}/bin/postgres" ]] || ! command -v postgres >/dev/null 2>&1; }; then
                printf '%s' "/var/lib/pgsql/${req}/data"
            else
                printf '%s' '/var/lib/pgsql/data'
            fi ;;
        *)
            line=$(find /var/lib/postgresql -maxdepth 3 -type f -name PG_VERSION -print 2>/dev/null | head -n1)
            if [[ -n $line ]]; then
                printf '%s' "$(dirname "$line")"
            else
                printf '%s' /var/lib/postgresql
            fi ;;
    esac
}

postgresql_installed_version() {
    local bin out='' req
    req=$(_postgresql_active_major)
    bin=$(postgresql_bin)
    if [[ -x $bin ]]; then
        out=$("$bin" --version 2>/dev/null || printf '')
    fi
    if [[ -z $out ]]; then
        bin=$(_postgresql_tool_path postgres)
        [[ -n $bin && -x $bin ]] && out=$("$bin" --version 2>/dev/null || printf '')
    fi
    if [[ -z $out ]]; then
        bin=$(_postgresql_versioned_bin postgres 2>/dev/null || true)
        [[ -n $bin && -x $bin ]] && out=$("$bin" --version 2>/dev/null || printf '')
    fi
    if [[ -z $out ]] && command -v postgres >/dev/null 2>&1; then
        out=$(postgres --version 2>/dev/null || printf '')
    fi
    if [[ -z $out ]] && command -v pg_lsclusters >/dev/null 2>&1; then
        if [[ -n $req ]]; then
            out=$(pg_lsclusters --no-header 2>/dev/null | awk -v v="$req" '$1 == v { print $1; exit }')
        fi
        [[ -n $out ]] || out=$(pg_lsclusters --no-header 2>/dev/null | awk 'NR == 1 { print $1 }')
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
    local ok=0 bind port unit pkg req choices
    bind=${POSTGRESQL_BIND_ADDRESS:-}
    port=${POSTGRESQL_PORT:-}
    unit=$(postgresql_unit)
    pkg=$(postgresql_pkg)
    req=$(postgresql_requested_version)
    choices=${POSTGRESQL_VERSION_CHOICES:-}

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
    if [[ -n $req ]]; then
        if [[ ! $req =~ ^[0-9]+$ ]]; then
            _postgresql_warn "POSTGRESQL_VERSION 只接受 auto 或大版本号（如 17）：${req}"
            ok=1
        elif [[ -n $choices && " $choices " != *" $req "* ]]; then
            _postgresql_warn "POSTGRESQL_VERSION='$req' 不在允许清单内：$choices（可在 versions.conf 调整 POSTGRESQL_VERSION_CHOICES）"
            ok=1
        fi
    fi
    return $ok
}

# ---------------------------------------------------------------------------
# 服务状态 / SQL
# ---------------------------------------------------------------------------
postgresql_ready() {
    local host=${POSTGRESQL_BIND_ADDRESS:-127.0.0.1} port=${1:-${POSTGRESQL_PORT:-5432}} bin
    bin=$(_postgresql_tool_path pg_isready)
    if [[ -z $bin ]]; then
        bin=$(command -v pg_isready 2>/dev/null || true)
    fi
    if [[ -n $bin ]]; then
        "$bin" -q -h "$host" -p "$port" >/dev/null 2>&1
        return $?
    fi
    bin=$(_postgresql_tool_path psql)
    if [[ -n $bin ]]; then
        "$bin" -X -Atqc 'SELECT 1' -d postgres -p "$port" >/dev/null 2>&1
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
    local sql=${1:-} db=${2:-postgres} port=${3:-} psql_bin
    [[ -n $sql ]] || return 1
    # 库名只允许常规标识符：它同时出现在 -d 参数与旧路径的命令串里，
    # 提前拦住异常值比事后转义更稳。
    [[ $db =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || {
        log_error "PostgreSQL 库名不合法：$db"; return 1
    }
    psql_bin=$(_postgresql_tool_path psql)
    [[ -n $psql_bin ]] || psql_bin=$(command -v psql 2>/dev/null || true)
    [[ -n $psql_bin ]] || return 1
    [[ -n $port ]] || port=$(postgresql_running_port)
    if [[ ${EUID:-0} -eq 0 ]]; then
        if command -v runuser >/dev/null 2>&1; then
            runuser -u postgres -- "$psql_bin" -X -v ON_ERROR_STOP=1 -d "$db" -p "$port" -Atqc "$sql"
            return $?
        fi
        if command -v su >/dev/null 2>&1; then
            # 不能把 $db / $sql 拼进 su -c 的命令串：库名或 SQL 里一个单引号 /
            # 反引号就会变成 postgres 账号下的任意命令执行（SQL 内容可能来自
            # 站点导入的元数据）。这里让 su 只包住 psql 本身，参数经环境变量按
            # 引用传给 shell，SQL 再走 stdin。
            OG_PG_BIN=$psql_bin OG_PG_DB=$db OG_PG_PORT=$port \
                su -s /bin/sh postgres -c 'exec "$OG_PG_BIN" -X -v ON_ERROR_STOP=1 -d "$OG_PG_DB" -p "$OG_PG_PORT" -Atq' <<<"$sql"
            return $?
        fi
        return 1
    fi
    "$psql_bin" -X -v ON_ERROR_STOP=1 -d "$db" -p "$port" -Atqc "$sql"
}

# 初始化实例：Debian 包会自动创建集群；RHEL 需要 postgresql-setup --initdb。
_postgresql_initdb() {
    local data req setup
    data=$(postgresql_data_dir)
    req=${1:-$(_postgresql_active_major)}
    [[ -f $data/PG_VERSION ]] && return 0
    case ${OS_FAMILY:-debian} in
        debian)
            if command -v pg_createcluster >/dev/null 2>&1; then
                local ver
                if [[ -n $req ]]; then
                    ver=$req
                else
                    ver=$(find /usr/lib/postgresql -maxdepth 1 -mindepth 1 -type d -printf '%f\n' 2>/dev/null \
                        | sort -V | tail -n1)
                fi
                if [[ -n $ver ]]; then
                    _postgresql_info "创建 PostgreSQL 集群：$ver/main"
                    pg_createcluster "$ver" main --start || return 1
                fi
            fi ;;
        *)
            if [[ -n $req ]]; then
                # PGDG 的版本化包：优先用随包安装的初始化脚本，把数据目录固定到该版本
                setup="/usr/pgsql-${req}/bin/postgresql-${req}-setup"
                if [[ -x $setup ]]; then
                    _postgresql_info "初始化 PostgreSQL ${req} 数据目录（${setup} initdb）"
                    "$setup" initdb || return 1
                    return 0
                fi
                if [[ -x "/usr/pgsql-${req}/bin/initdb" ]]; then
                    _postgresql_info "初始化 PostgreSQL ${req} 数据目录（initdb -D $data）"
                    install -d -m 0700 -o postgres -g postgres "$data" 2>/dev/null \
                        || install -d -m 0700 "$data" || return 1
                    if [[ ${EUID:-0} -eq 0 ]] && command -v runuser >/dev/null 2>&1; then
                        runuser -u postgres -- "/usr/pgsql-${req}/bin/initdb" -D "$data" || return 1
                    else
                        "/usr/pgsql-${req}/bin/initdb" -D "$data" || return 1
                    fi
                    return 0
                fi
                _postgresql_die "未找到 PostgreSQL ${req} 的初始化工具（postgresql-${req}-setup / initdb）"
                return 1
            fi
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
    local unit ver cluster status line port req
    unit=$(postgresql_unit)
    req=$(_postgresql_active_major)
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
            [[ -n $req && $ver != "$req" ]] && continue
            [[ $status == online ]] && continue
            pg_ctlcluster "$ver" "$cluster" start >>"${OG_LOG:-/dev/null}" 2>&1 || true
        done < <(postgresql_clusters)
        port=$(postgresql_running_port)
        postgresql_ready "$port" && return 0
    fi
    postgresql_wait_ready "${1:-30}" "$port"
}

postgresql_restart() {
    local unit rc=0 ver cluster status line req
    unit=$(postgresql_unit)
    req=$(_postgresql_active_major)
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
            [[ -n $req && $ver != "$req" ]] && continue
            [[ $status == online ]] || continue
            pg_ctlcluster "$ver" "$cluster" restart >>"${OG_LOG:-/dev/null}" 2>&1 || rc=1
        done < <(postgresql_clusters)
    fi
    if (( rc != 0 )) || { [[ ${OS_FAMILY:-debian} != debian ]] || ! command -v pg_ctlcluster >/dev/null 2>&1; }; then
        if command -v systemctl >/dev/null 2>&1 && declare -F has_systemd >/dev/null 2>&1 && has_systemd; then
            systemctl restart "$unit" >>"${OG_LOG:-/dev/null}" 2>&1 || rc=1
        elif command -v service >/dev/null 2>&1; then
            service "$unit" restart >>"${OG_LOG:-/dev/null}" 2>&1 || rc=1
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
# PGDG 官方仓库：只有发行版仓库拿不到版本化包时才启用
# ---------------------------------------------------------------------------
_postgresql_download() {
    local key=$1 dest=$2 label=$3 url=$4
    if declare -F mirror_download >/dev/null 2>&1; then
        if mirror_download "$key" "$dest" "$label"; then
            return 0
        fi
        _postgresql_warn "$label 镜像候选均不可用，回退官方地址"
    fi
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 2 --retry-delay 1 --connect-timeout 10 --max-time 120 \
            -o "$dest" "$url" >>"${OG_LOG:-/dev/null}" 2>&1
        return $?
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -q -O "$dest" "$url" >>"${OG_LOG:-/dev/null}" 2>&1
        return $?
    fi
    _postgresql_warn '未找到 curl / wget，无法下载仓库公钥'
    return 1
}

_postgresql_apt_base() {
    if declare -F mirror_enabled >/dev/null 2>&1 && mirror_enabled; then
        if declare -F mirror_pick >/dev/null 2>&1; then
            mirror_pick pgdg_apt "CODENAME=${OS_CODENAME:-}"
            return 0
        fi
    fi
    printf '%s' "${PGDG_APT_BASE:-https://apt.postgresql.org/pub/repos/apt}"
}

_postgresql_rpm_base() {
    if declare -F mirror_enabled >/dev/null 2>&1 && mirror_enabled; then
        if declare -F mirror_pick >/dev/null 2>&1; then
            mirror_pick pgdg_rpm
            return 0
        fi
    fi
    printf '%s' "${PGDG_RPM_BASE:-https://download.postgresql.org/pub/repos/yum}"
}

_postgresql_rpm_arch() {
    case $(uname -m 2>/dev/null || printf '') in
        x86_64|amd64)   printf 'x86_64' ;;
        aarch64|arm64)  printf 'aarch64' ;;
        ppc64le)        printf 'ppc64le' ;;
        s390x)          printf 's390x' ;;
        *)              printf '%s' "$(uname -m 2>/dev/null || printf 'x86_64')" ;;
    esac
}

_postgresql_apt_repo_setup() {
    local base=$1 suite=$2 keytmp src want
    local marker='# Managed by oneghost — DO NOT EDIT'
    [[ -n $OS_CODENAME ]] || {
        _postgresql_die '无法识别 Debian/Ubuntu 版本代号（/etc/os-release 缺少 VERSION_CODENAME），无法配置 PGDG 源'
        return 1
    }
    suite="${OS_CODENAME}-pgdg"

    if [[ ! -s $PGDG_KEYRING ]] || ! _postgresql_state_has postgresql-pgdg-keyring; then
        keytmp=$(mktemp 2>/dev/null) || { _postgresql_die '无法创建临时文件'; return 1; }
        if ! _postgresql_download pgdg_key "$keytmp" 'PGDG apt 签名公钥' "$PGDG_APT_KEY_URL"; then
            rm -f "$keytmp"
            _postgresql_die 'PGDG 公钥下载失败（检查网络，或加 --mirror cn 走国内镜像）'
            return 1
        fi
        if declare -F verify_key_fingerprint >/dev/null 2>&1; then
            if ! verify_key_fingerprint "$keytmp" "${PGDG_APT_KEY_FINGERPRINT:-}" 'PGDG apt 仓库公钥'; then
                rm -f "$keytmp"
                _postgresql_die 'PGDG apt 公钥指纹校验失败，已中止导入'
                return 1
            fi
        fi
        if ! gpg --dearmor -o "$PGDG_KEYRING" "$keytmp" >>"${OG_LOG:-/dev/null}" 2>&1; then
            rm -f "$keytmp" "$PGDG_KEYRING"
            _postgresql_die 'PGDG 公钥 dearmor 失败（检查 gnupg）'
            return 1
        fi
        chmod 0644 "$PGDG_KEYRING" 2>/dev/null || true
        _postgresql_state_set postgresql-pgdg-keyring "$PGDG_KEYRING"
        rm -f "$keytmp"
        _postgresql_info "已导入 PGDG apt 公钥：$PGDG_KEYRING"
    fi

    if [[ -f $PGDG_APT_LIST ]] && ! grep -qF "$marker" "$PGDG_APT_LIST" 2>/dev/null; then
        _postgresql_die "$PGDG_APT_LIST 已存在且不是本脚本托管，拒绝覆盖（请手工合并或改名后重跑）"
        return 1
    fi
    src=$(mktemp 2>/dev/null) || { _postgresql_die '无法创建临时文件'; return 1; }
    printf '%s\ndeb [signed-by=%s] %s %s main\n' "$marker" "$PGDG_KEYRING" "$base" "$suite" >"$src"
    if [[ -f $PGDG_APT_LIST ]] && cmp -s "$src" "$PGDG_APT_LIST"; then
        _postgresql_info "PGDG 源无变化，跳过：$PGDG_APT_LIST"
    else
        install -m 0644 -- "$src" "$PGDG_APT_LIST" || {
            rm -f "$src"
            _postgresql_die "写入 PGDG 源失败：$PGDG_APT_LIST"
            return 1
        }
        _postgresql_info "已配置 PGDG apt 源：$base $suite"
    fi
    rm -f "$src"
    _postgresql_state_set postgresql-pgdg-list "$PGDG_APT_LIST"
    APT_UPDATED=0
    if declare -F apt_update_once >/dev/null 2>&1; then
        apt_update_once force
    fi
    return 0
}

_postgresql_yum_repo_setup() {
    local req=$1 base arch osmajor el keytmp src marker
    marker='# Managed by oneghost — DO NOT EDIT'
    base=$(_postgresql_rpm_base)
    base=${base%/}
    arch=$(_postgresql_rpm_arch)
    osmajor=${OS_MAJOR:-}
    if [[ -z $osmajor ]]; then
        osmajor=$(sed -n 's/^VERSION_ID="\{0,1\}\([0-9][0-9]*\).*/\1/p' /etc/os-release 2>/dev/null | head -n1)
    fi
    if [[ -z $osmajor ]]; then
        _postgresql_die '无法识别 RHEL 系主版本号，无法配置 PGDG 源'
        return 1
    fi
    # PGDG 只提供 el8 / el9 / el10 目录：openEuler 24.03 这类衍生版的
    # OS_MAJOR=24，直接拼会得到 rhel-24 的死链（且 enabled=1 的坏源会
    # 让之后所有 dnf 事务都卡在 404）。必须先映射到兼容的 EL 大版本。
    el=$(os_el_major "$osmajor" 2>/dev/null) || el=$osmajor

    if [[ ! -s $PGDG_RPM_KEY_FILE ]] || ! _postgresql_state_has postgresql-pgdg-rpm-key; then
        keytmp=$(mktemp 2>/dev/null) || { _postgresql_die '无法创建临时文件'; return 1; }
        if ! _postgresql_download pgdg_rpm_key "$keytmp" 'PGDG RPM 签名公钥' "$PGDG_RPM_KEY_URL"; then
            rm -f "$keytmp"
            _postgresql_die 'PGDG RPM 公钥下载失败（检查网络，或加 --mirror cn 走国内镜像）'
            return 1
        fi
        if declare -F verify_key_fingerprint >/dev/null 2>&1; then
            if ! verify_key_fingerprint "$keytmp" "${PGDG_RPM_KEY_FINGERPRINT:-}" 'PGDG RPM 仓库公钥'; then
                rm -f "$keytmp"
                _postgresql_die 'PGDG RPM 公钥指纹校验失败，已中止导入'
                return 1
            fi
        fi
        install -d -m 0755 "$(dirname "$PGDG_RPM_KEY_FILE")" 2>/dev/null || true
        install -m 0644 -- "$keytmp" "$PGDG_RPM_KEY_FILE" || {
            rm -f "$keytmp"
            _postgresql_die "写入 PGDG 公钥失败：$PGDG_RPM_KEY_FILE"
            return 1
        }
        _postgresql_state_set postgresql-pgdg-rpm-key "$PGDG_RPM_KEY_FILE"
        rm -f "$keytmp"
        _postgresql_info "已导入 PGDG RPM 公钥：$PGDG_RPM_KEY_FILE"
    fi

    if [[ -f $PGDG_YUM_REPO ]] && ! grep -qF "$marker" "$PGDG_YUM_REPO" 2>/dev/null; then
        _postgresql_die "$PGDG_YUM_REPO 已存在且不是本脚本托管，拒绝覆盖（请手工合并或改名后重跑）"
        return 1
    fi
    src=$(mktemp 2>/dev/null) || { _postgresql_die '无法创建临时文件'; return 1; }
    {
        printf '%s\n' "$marker"
        printf '[pgdg-common]\nname=PostgreSQL common RPMs (OneGhost)\nbaseurl=%s/common/redhat/rhel-%s-%s\nenabled=1\ngpgcheck=1\ngpgkey=file://%s\n' \
            "$base" "$el" "$arch" "$PGDG_RPM_KEY_FILE"
        printf '[pgdg%s]\nname=PostgreSQL %s RPMs (OneGhost)\nbaseurl=%s/%s/redhat/rhel-%s-%s\nenabled=1\ngpgcheck=1\ngpgkey=file://%s\n' \
            "$req" "$req" "$base" "$req" "$el" "$arch" "$PGDG_RPM_KEY_FILE"
    } >"$src"
    if [[ -f $PGDG_YUM_REPO ]] && cmp -s "$src" "$PGDG_YUM_REPO"; then
        _postgresql_info "PGDG 源无变化，跳过：$PGDG_YUM_REPO"
    else
        install -m 0644 -- "$src" "$PGDG_YUM_REPO" || {
            rm -f "$src"
            _postgresql_die "写入 PGDG 源失败：$PGDG_YUM_REPO"
            return 1
        }
        _postgresql_info "已配置 PGDG yum 源：$req（el${el}/${arch}）"
    fi
    rm -f "$src"
    _postgresql_state_set postgresql-pgdg-yum-repo "$PGDG_YUM_REPO"
    # RHEL 8/9 的 AppStream 模块会挡住 PGDG 版本化包；RHEL 10 没有 modules，失败可忽略
    if [[ ${PKG_MGR:-} == dnf ]] && command -v dnf >/dev/null 2>&1; then
        dnf -qy module disable postgresql >>"${OG_LOG:-/dev/null}" 2>&1 || true
        dnf -q clean metadata >>"${OG_LOG:-/dev/null}" 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
        yum -qy module disable postgresql >>"${OG_LOG:-/dev/null}" 2>&1 || true
        yum -q clean metadata >>"${OG_LOG:-/dev/null}" 2>&1 || true
    fi
    return 0
}

# 确保指定大版本的软件包在仓库里可见；返回非 0 表示仓库配置失败。
postgresql_repo_setup() {
    local req=$1
    case ${OS_FAMILY:-debian} in
        debian) _postgresql_apt_repo_setup "$(_postgresql_apt_base)" "${OS_CODENAME:-}-pgdg" ;;
        rhel)   _postgresql_yum_repo_setup "$req" ;;
        *)      _postgresql_die "不支持的发行版族：${OS_FAMILY:-unknown}"; return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# 安装（component_install_one 以 postgresql_install <id> <ver> 调用）
# ---------------------------------------------------------------------------
postgresql_install() {
    local id=${1:-postgresql} ver=${2:-}
    local pkg unit data owned=0 had=0 owner='' rc=0 req curmajor=''
    # 组件版本一路由 --postgresql-version / POSTGRESQL_VERSION 传入；后续
    # postgresql_pkg / unit / data_dir 都读这个全局值，保证本次安装口径一致。
    [[ -n ${2:-} ]] && POSTGRESQL_VERSION=$2
    req=$(postgresql_requested_version)
    pkg=$(postgresql_pkg)
    unit=$(postgresql_unit)
    _postgresql_step 'PostgreSQL'

    if ! postgresql_validate_config; then
        _postgresql_die 'PostgreSQL 配置无效：请按上方告警修正 config/versions.conf 后重跑'
        return 1
    fi

    _postgresql_state_has postgresql-pkg && owned=1
    postgresql_present && had=1

    # 显式大版本时先核对现有实例：跨大版本不做原地升级，避免把另一个版本的
    # 数据目录当成目标、或让 ALTER SYSTEM 改到错误的实例上。
    if (( had )) && [[ -n $req ]]; then
        curmajor=$(postgresql_installed_version 2>/dev/null || printf '')
        curmajor=$(postgresql_major_of "$curmajor")
        if [[ -n $curmajor && $curmajor != "$req" ]]; then
            _postgresql_die "本机已安装 PostgreSQL ${curmajor}，与请求的大版本 ${req} 不一致；本脚本不做原地跨大版本升级，请先 pg_dumpall 备份、停用旧实例后再安装 ${req}"
            return 1
        fi
    fi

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
            if [[ -n $req ]]; then
                _postgresql_info "[dry-run] 将安装 PostgreSQL ${req}（软件包 $pkg；发行版仓库没有时启用 PGDG 官方仓库）"
            else
                _postgresql_info "[dry-run] 将安装软件包 $pkg（发行版默认大版本）"
            fi
        fi
        _postgresql_info "[dry-run] 监听 ${POSTGRESQL_BIND_ADDRESS}:${POSTGRESQL_PORT}（ALTER SYSTEM，不改发行版 postgresql.conf）"
        _postgresql_info "[dry-run] 启用并启动 ${unit}；RHEL 系首次会执行版本化 postgresql-setup --initdb"
        _postgresql_php_pdo
        return 0
    fi

    if (( had == 0 )); then
        if declare -F apt_update_once >/dev/null 2>&1; then
            apt_update_once || true
        fi
        if declare -F pkg_available >/dev/null 2>&1 && ! pkg_available "$pkg"; then
            if [[ -n $req ]]; then
                _postgresql_info "发行版仓库没有 $pkg：启用 PGDG 官方仓库（${OS_FAMILY:-debian}）"
                if ! postgresql_repo_setup "$req"; then
                    return 1
                fi
                if declare -F apt_update_once >/dev/null 2>&1; then
                    apt_update_once force
                fi
                # dnf 侧必须同步刷新 pkg_available 用的可用包快照：
                # 快照建于 PGDG 启用之前时不重建，下面的 pkg_available 仍查不到
                # postgresql<ver>-server，会以「软件源中仍找不到」误报收场。
                if declare -F dnf_avail_cache_init >/dev/null 2>&1; then
                    dnf_avail_cache_init force >/dev/null 2>&1 || true
                fi
            fi
        fi
        if declare -F pkg_available >/dev/null 2>&1 && ! pkg_available "$pkg"; then
            if [[ -n $req ]]; then
                _postgresql_die "软件源中仍找不到 $pkg：请检查网络 / 镜像，或在 versions.conf 调整 PGDG 仓库配置"
            else
                _postgresql_die "软件源中找不到 $pkg：请检查系统源后重跑（RHEL / Rocky 可显式加 --postgresql-version 启用 PGDG 版本化包）"
            fi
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

    if ! _postgresql_initdb "$req"; then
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
    curmajor=$(postgresql_major_of "$ver")
    [[ -n $curmajor ]] && _postgresql_state_set postgresql-major "$curmajor"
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
    [[ -n $dir ]] || dir="${OG_BACKUP_DIR:-${BACKUP_ROOT:-/root}/backups}/postgresql"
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
        runuser -u postgres -- "$dump" "${args[@]}" -p "$port" 2>>"${OG_LOG:-/dev/null}" \
            | sed -e '/^DROP ROLE IF EXISTS postgres;$/d' -e '/^CREATE ROLE postgres;$/d' \
            | gzip -c >"$file" || rc=$?
    else
        "$dump" "${args[@]}" -p "$port" 2>>"${OG_LOG:-/dev/null}" \
            | sed -e '/^DROP ROLE IF EXISTS postgres;$/d' -e '/^CREATE ROLE postgres;$/d' \
            | gzip -c >"$file" || rc=$?
    fi
    if (( rc != 0 )) || [[ ! -s $file ]]; then
        rm -f -- "$file" 2>/dev/null || true
        _postgresql_warn "PostgreSQL 备份失败（$dump 退出码 $rc）；详见 ${OG_LOG:-日志}"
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
        gzip -dc -- "$file" | runuser -u postgres -- psql -X -p "$port" -v ON_ERROR_STOP=1 -d postgres >>"${OG_LOG:-/dev/null}" 2>&1
    else
        gzip -dc -- "$file" | psql -X -p "$port" -v ON_ERROR_STOP=1 -d postgres >>"${OG_LOG:-/dev/null}" 2>&1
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
        local residual=''
        residual=$(postgresql_residual_datadir 2>/dev/null || true)
        if [[ -n $residual ]]; then
            printf '未安装（检测到残留数据目录 %s，服务端未安装）' "$residual"
        else
            printf '未安装'
        fi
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
        postgresql_version POSTGRESQL_VERSION_CHOICES POSTGRESQL_VERSION postgresql_install 1
    return 0
}
