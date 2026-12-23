#!/usr/bin/env bash
# ===========================================================================
# 阶段 0：启动环境体检（只读）
# ---------------------------------------------------------------------------
# 目标：在「配置确认」与「组件选择」之前，自动采集并核对发行版、处理器架构、
#       当前用户身份与权限等基础信息，判断是否满足安装前置条件。
# 约定：
#   * 本文件顶层只定义函数与默认值，不输出、不创建目录、不装包、不改软件源；
#   * ws_probe_env()  只采集事实到 OG_ENV_*，不做判定、不退出；
#   * preflight_check() 才展示报告并判定，便于 preflight 只读动作与离线复测复用；
#   * 任一硬性条件不满足 → 打印「实测值 / 原因 / 影响 / 建议」并以退出码 3 终止，
#     此时尚未创建目录、尚未写入任何配置、尚未进入任何交互；
#   * 提醒项不阻断，但交互向导里必须显式确认才能继续；任何阶段都可取消。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 环境体检模块只能在 bash 下加载。' >&2
    exit 1
fi

OG_PRECHECK_DONE=0
OG_PREFLIGHT_NEED_ROOT=${OG_PREFLIGHT_NEED_ROOT:-1}
OG_PREFLIGHT_INTERACTIVE=${OG_PREFLIGHT_INTERACTIVE:-0}

declare -ga PF_FAIL_ITEM=()  PF_FAIL_REASON=()  PF_FAIL_FIX=()
declare -ga PF_WARN_ITEM=()  PF_WARN_REASON=() PF_WARN_FIX=()

# 报告统一走 stderr：stdout 只留给函数返回值，避免命令替换被报告文本污染。
pf_row()  { printf '  %-7s %-16s %s\n' "$1" "$2" "$3" >&2; }
pf_ok()   { pf_row '[ OK ]' "$1" "$2"; }
pf_fail() {
    PF_FAIL_ITEM+=("$1"); PF_FAIL_REASON+=("$2"); PF_FAIL_FIX+=("$3")
    pf_row '[FAIL]' "$1" "$2"
}
pf_warn() {
    PF_WARN_ITEM+=("$1"); PF_WARN_REASON+=("$2"); PF_WARN_FIX+=("$3")
    pf_row '[WARN]' "$1" "$2"
}

_ws_port_busy() {
    local p=$1 out=''
    if command -v ss >/dev/null 2>&1; then
        out=$(ss -ltn 2>/dev/null | awk '{print $4}')
    elif command -v netstat >/dev/null 2>&1; then
        out=$(netstat -ltn 2>/dev/null | awk '{print $4}')
    fi
    text_has "[:.]${p}$" "$out"
}

# 端口占用者描述：80(nginx pid=1234)。只写「80 被占用」用户不知道该停哪个服务。
_ws_port_desc() {
    local p=$1 owner pid comm
    if declare -F ws_port_owner >/dev/null 2>&1 && owner=$(ws_port_owner "$p" 2>/dev/null); then
        pid=${owner%%|*}; owner=${owner#*|}
        comm=${owner#*|}
        printf '%s(%s pid=%s)' "$p" "${comm:-?}" "$pid"
    else
        printf '%s' "$p"
    fi
}

# 端口占用者是不是「本脚本安装的 Nginx」。
# 判据（任一成立即可）：
#   1) 可执行文件路径等于脚本的安装前缀（源码版 /usr/local/nginx/sbin/nginx）
#   2) 进程名是 nginx（系统版 /usr/sbin/nginx），且本机确有本脚本托管的 Nginx
# 只有确认是自己人，才把「端口被占用」降级成正常状态。
_ws_port_owner_is_self_nginx() {
    local p=$1 owner pid comm exe prefix
    declare -F ws_port_owner >/dev/null 2>&1 || return 1
    owner=$(ws_port_owner "$p" 2>/dev/null) || return 1
    [[ -n $owner ]] || return 1
    # ws_port_owner 的输出格式是 "pid|exe|comm"
    pid=${owner%%|*}
    local rest=${owner#*|}
    exe=${rest%%|*}
    comm=${rest#*|}
    [[ -n $exe && $exe != 未知 ]] || exe=$(readlink -f "/proc/${pid}/exe" 2>/dev/null || printf '')
    prefix=${NGINX_PREFIX:-/usr/local/nginx}
    if [[ -n $exe && $exe == "${prefix%/}/sbin/nginx" ]]; then
        return 0
    fi
    # 系统版：/usr/sbin/nginx 或任意路径下 comm=nginx，且本机有本脚本的 Nginx
    if [[ ${comm:-} == nginx || ${exe##*/} == nginx ]]; then
        if [[ -x "${prefix%/}/sbin/nginx" ]] || [[ -x /usr/sbin/nginx ]]; then
            return 0
        fi
    fi
    return 1
}

_ws_pkg_installed() {
    local p=$1
    if command -v dpkg-query >/dev/null 2>&1; then
        text_has 'ok installed' "$(dpkg-query -W -f='${Status}' "$p" 2>/dev/null)"
    elif command -v rpm >/dev/null 2>&1; then
        # --whatprovides 才能命中 RHEL 系的虚拟提供包名（如 pkgconfig）
        rpm -q --whatprovides "$p" >/dev/null 2>&1 || rpm -q "$p" >/dev/null 2>&1
    else
        return 1
    fi
}

# 启用的软件仓库数量：为 0 时「清单确认后装依赖」必然失败，属于启动前就该知道的事。
# 先读缓存（-C）避免体检阶段拉远端索引；读不到再放开，且都有超时兜底。
# 注意：timeout 不可用 / 无法执行时必须回退到直接执行，否则会静默返回 0，
# 把「探测失败」误报成「没有仓库」。
_ws_tmo() {
    local secs=$1; shift
    if command -v timeout >/dev/null 2>&1; then timeout "$secs" "$@"; else "$@"; fi
}

# ---------------------------------------------------------------------------
# 已有组件现状（只读）
# ---------------------------------------------------------------------------
# 阶段 0 早于 ws_init，也早于 lib/db.sh / nginx.sh / php.sh 的加载，因此这里不能
# 复用 db_installed_type 等函数，只能做一份最小探测。所有外部命令都套 _ws_tmo：
# 个别机器上 systemctl / 数据库客户端可能卡住，不能让「体检」变成「卡死」。
# 路径与命令名都可通过变量覆盖，离线测试用临时目录复现各类本机状态。

_ws_db_state_dir() { printf '%s' "${OG_DB_STATE_DIR:-${STATE_DIR:-/var/lib/oneghost}/state}"; }
_ws_db_unit_dirs() {
    # shellcheck disable=SC2086
    printf '%s\n' ${OG_DB_UNIT_DIRS:-/etc/systemd/system /usr/lib/systemd/system /lib/systemd/system /run/systemd/system}
}
_ws_db_clients() {
    # shellcheck disable=SC2086
    printf '%s\n' ${OG_DB_CLIENTS:-mariadb mysql}
}

_ws_db_unit_candidates() {
    case ${1:-} in
        mysql)   printf '%s\n' mysqld mysql mariadb ;;
        mariadb) printf '%s\n' mariadb mysqld mysql ;;
        *)       printf '%s\n' mysqld mariadb mysql ;;
    esac
}

_ws_db_unit_exists() {
    local u=$1 d
    [[ -n $u ]] || return 1
    for d in $(_ws_db_unit_dirs); do
        [[ -f "$d/$u.service" || -f "$d/$u" ]] && return 0
    done
    [[ -f "${OG_DB_INITD_DIR:-/etc/init.d}/$u" ]] && return 0
    return 1
}

_ws_db_find_unit() {
    local want=${1:-} u
    for u in $(_ws_db_unit_candidates "$want"); do
        _ws_db_unit_exists "$u" && { printf '%s' "$u"; return 0; }
    done
    return 1
}

# 从客户端 / 包版本的文本里取 major.minor。
# MariaDB 客户端同时打印 "Ver 15.1"（客户端库）与 "Distrib 11.8.2-MariaDB"（服务端），
# 必须先认 Distrib，否则会把 15.1 当成数据库版本。
_ws_db_ver_text() {
    local text=$1 v=''
    if [[ $text =~ Distrib[[:space:]]+([0-9]+\.[0-9]+) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"; return 0
    fi
    v=$(printf '%s\n' "$text" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)
    [[ -n $v ]] || v=$(printf '%s\n' "$text" | grep -oE '[0-9]+\.[0-9]+' | head -n1 || true)
    [[ $v =~ ^([0-9]+\.[0-9]+) ]] || return 1
    printf '%s' "${BASH_REMATCH[1]}"
}

# 手装实例的客户端在 /usr/local/mysql/bin 这类目录，sudo 的 PATH 里通常没有。
_ws_db_client_dirs() {
    # shellcheck disable=SC2086
    printf '%s\n' ${OG_DB_CLIENT_DIRS:-/usr/local/mysql/bin /usr/local/mariadb/bin /opt/mysql/bin /opt/mariadb/bin /usr/local/bin /usr/bin}
}

_ws_db_client_paths() {
    local d n p
    for d in $(_ws_db_client_dirs); do
        for n in $(_ws_db_clients); do
            [[ -x "$d/$n" ]] && printf '%s\n' "$d/$n"
        done
    done
    for n in $(_ws_db_clients); do
        p=$(command -v "$n" 2>/dev/null) || p=''
        [[ -n $p ]] && printf '%s\n' "$p"
    done
}

_ws_db_client_bin() {
    local b
    b=$(_ws_db_client_paths | head -n1 || true)
    [[ -n $b ]] || return 1
    printf '%s' "$b"
}

_ws_db_client_ver() {
    local b out
    while IFS= read -r b; do
        [[ -n $b ]] || continue
        out=$(_ws_tmo 5 "$b" --version 2>/dev/null | head -n1 || true)
        [[ -n $out ]] || continue
        _ws_db_ver_text "$out" && return 0
    done < <(_ws_db_client_paths)
    return 1
}

# 服务端版本：手装实例没有包记录，但 mysqld/mariadbd 自己会报版本，
# 比发行版客户端（可能是另一个大版本）更可信。
_ws_db_server_bins() {
    # shellcheck disable=SC2086
    printf '%s\n' ${OG_DB_SERVER_BINS:-/usr/local/mysql/bin/mysqld /usr/local/mariadb/bin/mariadbd /usr/sbin/mysqld /usr/sbin/mariadbd /usr/local/sbin/mysqld /usr/local/sbin/mariadbd}
}

# 单元文件 / init.d 脚本可能是包卸载后的残留；服务端存在必须有可执行二进制或包记录。
_ws_db_server_bin_present() {
    local b
    for b in $(_ws_db_server_bins); do
        [[ -x $b ]] && return 0
    done
    command -v mariadbd >/dev/null 2>&1 || command -v mysqld >/dev/null 2>&1
}

_ws_db_server_ver() {
    local b out
    for b in $(_ws_db_server_bins); do
        [[ -x $b ]] || continue
        out=$(_ws_tmo 5 "$b" --version 2>/dev/null | head -n1 || true)
        [[ -n $out ]] || continue
        _ws_db_ver_text "$out" && return 0
    done
    return 1
}

# 主配置 + 片段目录（后面的覆盖前面的）；OG_DB_CONFIG_FILE 供离线测试注入。
_ws_db_config_files() {
    local d f
    if [[ -n ${OG_DB_CONFIG_FILE:-} ]]; then
        printf '%s\n' "$OG_DB_CONFIG_FILE"
        return 0
    fi
    printf '%s\n' /etc/my.cnf /etc/mysql/my.cnf
    for d in /etc/mysql/mariadb.conf.d /etc/mysql/mysql.conf.d /etc/my.cnf.d /etc/mysql/conf.d; do
        [[ -d $d ]] || continue
        for f in "$d"/*.cnf; do [[ -f $f ]] && printf '%s\n' "$f"; done
    done
}

_ws_db_cnf_value() {
    local key=$1 f line v found=''
    while IFS= read -r f; do
        [[ -f $f ]] || continue
        while IFS= read -r line; do
            [[ $line =~ ^[[:space:]]*${key}[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
            v=${BASH_REMATCH[1]}
            v=${v%%[[:space:]]#*}
            v=${v%"${v##*[![:space:]]}"}
            v=${v#\"}; v=${v%\"}; v=${v#\'}; v=${v%\'}
            [[ -n $v ]] && found=$v
        done < "$f"
    done < <(_ws_db_config_files)
    [[ -n $found ]] || return 1
    printf '%s' "$found"
}

_ws_db_pkg_ver() {
    local p=$1 out=''
    if command -v dpkg-query >/dev/null 2>&1; then
        out=$(_ws_tmo 5 dpkg-query -W -f='${Version}' "$p" 2>/dev/null) || out=''
    elif command -v rpm >/dev/null 2>&1; then
        out=$(_ws_tmo 5 rpm -q --qf '%{VERSION}' "$p" 2>/dev/null) || out=''
    fi
    [[ -n $out ]] || return 1
    _ws_db_ver_text "$out"
}

# systemctl 的返回值随 unit 状态变化（inactive 也是非 0），因此只取 stdout 并在
# 白名单里归一；容器 / 无 systemd 的机器统一回落 unknown，不把报错当状态。
_ws_db_unit_state() {
    local u=$1 out=''
    [[ -n $u ]] || { printf ''; return 0; }
    command -v systemctl >/dev/null 2>&1 || { printf 'unknown'; return 0; }
    out=$(_ws_tmo 5 systemctl is-active "$u" 2>/dev/null) || true
    out=${out//$'\r'/}; out=${out//$'\n'/}
    case $out in
        active|inactive|failed|activating|deactivating|reloading) printf '%s' "$out" ;;
        *) printf 'unknown' ;;
    esac
}

_ws_db_unit_enabled() {
    local u=$1 out=''
    [[ -n $u ]] || { printf ''; return 0; }
    command -v systemctl >/dev/null 2>&1 || { printf 'unknown'; return 0; }
    out=$(_ws_tmo 5 systemctl is-enabled "$u" 2>/dev/null) || true
    out=${out//$'\r'/}; out=${out//$'\n'/}
    case $out in
        enabled|disabled|static|masked|indirect|alias|generated|transient) printf '%s' "$out" ;;
        *) printf 'unknown' ;;
    esac
}

# 采集数据库事实，优先级与 db_installed_type 一致：
#   本脚本状态记录 → 服务端包 → 服务单元；最后用客户端补版本。
# 「只有客户端」单独标记，避免把客户端误报成已装服务端。
_ws_probe_db_state() {
    local sd f base pkg='' cand type='' ver='' unit='' src='' server=no client=no b datadir='' d bin_present=no
    sd=$(_ws_db_state_dir)
    for f in "$sd"/db-mariadb-* "$sd"/db-mysql-*; do
        [[ -f $f ]] || continue
        base=${f##*/db-}
        [[ $base =~ ^(mariadb|mysql)-([0-9]+\.[0-9]+)$ ]] || continue
        type=${BASH_REMATCH[1]}; ver=${BASH_REMATCH[2]}; src=state
        break
    done
    if [[ -z $type ]]; then
        for cand in mariadb-server mysql-community-server mysql-server; do
            _ws_pkg_installed "$cand" || continue
            case $cand in mariadb-server) type=mariadb ;; *) type=mysql ;; esac
            pkg=$cand; src=pkg; break
        done
    fi
    unit=$(_ws_db_find_unit "$type" 2>/dev/null) || unit=''
    # 只有在「此前没有任何线索」时才用单元反推类型与来源。
    # 之前这里只判 `-z $type`，但 src 的赋值跟着同一条 if——看着没错；
    # 真正的问题是：状态记录（src=state）与二进制残留都可能与「单元存在」
    # 不一致，靠单元反推会覆盖掉更可信的来源，掩盖「卸载残留」的情况。
    if [[ -z $type && -n $unit ]]; then
        [[ $unit == mariadb ]] && type=mariadb || type=mysql
        src=unit
    fi
    # 已有类型但没有包时，来源保持原样（state / pkg），不要被 unit 改写
    if [[ -z $src && -n $type ]]; then
        src=pkg
    fi
    _ws_db_server_bin_present && bin_present=yes
    # 判定「服务端可用」要同时满足：识别到数据库类型 + 有可管理的运行形态。
    # 只有二进制、没有 systemd unit / init.d 脚本时不算——那种残骸既起不来
    # 也管不了（systemctl 会报 unit not found），报成「已有实例」只会让人以为
    # 数据库还在跑（实测：卸载后留下 /usr/sbin/mariadbd 与状态记录，体检却
    # 显示「MariaDB 12.3 运行=未运行」，安装时又去 start 一个不存在的 unit）。
    # 「服务端可用」的真正判据是：能起、有数据、能管。三者缺一就不是可用实例。
    #   必须满足其一：包已安装（管理器能修复/重装） 或 数据目录非空（有东西可起）
    #   仅有二进制 / unit / 状态记录都不够——实测 Debian 13 卸载后留下
    #   mariadb-server-core（ii）+ /usr/sbin/mariadbd + 状态记录，
    #   mariadb-server 是 rc、/var/lib/mysql 已删，这种残骸起来必失败。
    local _datadir_present='' _d
    # 测试可覆盖：OG_DB_DATADIRS（空格分隔）
    for _d in ${OG_DB_DATADIRS:-/var/lib/mysql /var/lib/mariadb}; do
        if [[ -d $_d ]] && [[ -n $(find "$_d" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; then
            _datadir_present=1; break
        fi
    done
    if [[ -n $type ]] && { [[ -n $pkg ]] || [[ -n $_datadir_present ]]; }; then
        server=yes
    elif [[ -n $type ]]; then
        # 有类型线索但既没有包也没有数据目录 => 卸载残留
        src=residual
    fi

    # 版本优先级：包记录 → 服务端二进制 → 客户端。手装实例没有包记录，
    # 发行版客户端又可能是另一个大版本（例如 MySQL 8.4 装着 MariaDB 10.11 客户端）。
    if [[ -z $ver && -n $pkg ]]; then
        ver=$(_ws_db_pkg_ver "$pkg" 2>/dev/null) || ver=''
    fi
    if [[ -z $ver ]]; then
        ver=$(_ws_db_server_ver 2>/dev/null) || ver=''
    fi
    if [[ -z $ver ]]; then
        ver=$(_ws_db_client_ver 2>/dev/null) || ver=''
    fi

    b=$(_ws_db_client_bin 2>/dev/null) || b=''
    [[ -n $b ]] && client=yes
    if [[ -z $type && -n $b ]]; then
        [[ ${b##*/} == mariadb ]] && type=mariadb || type=mysql
        src=client
    fi

    # 数据目录即使没有服务端也记录：可能是卸载后残留，安装前必须让用户知道。
    datadir=$(_ws_db_cnf_value datadir 2>/dev/null) || datadir=''
    if [[ -z $datadir || ! -d $datadir ]]; then
        datadir=''
        for d in /var/lib/mysql /var/lib/mariadb; do
            [[ -d $d ]] && { datadir=$d; break; }
        done
    fi

    OG_ENV_DB_TYPE=$type
    OG_ENV_DB_VER=$ver
    OG_ENV_DB_UNIT=$unit
    OG_ENV_DB_SRC=$src
    OG_ENV_DB_SERVER=$server
    OG_ENV_DB_CLIENT=$client
    OG_ENV_DB_DATADIR=$datadir
    OG_ENV_DB_ACTIVE=$(_ws_db_unit_state "$unit")
    OG_ENV_DB_ENABLED=$(_ws_db_unit_enabled "$unit")
    return 0
}

# 源码安装按 configure --sbin-path 落到 NGINX_BIN（通常是 /usr/sbin/nginx），
# 不一定在 $NGINX_PREFIX/sbin；再用主配置的托管标记确认，避免误报「未安装」。
_ws_nginx_source_installed() {
    [[ -x ${NGINX_BIN:-/usr/sbin/nginx} ]] || return 1
    [[ -x ${NGINX_PREFIX:-/usr/local/nginx}/sbin/nginx ]] && return 0
    [[ -n ${MANAGED_MARKER:-} ]] \
        && grep -qF "$MANAGED_MARKER" "${NGINX_CONF:-/nonexistent}" 2>/dev/null
}

_ws_nginx_version() {
    local out='' b=${NGINX_BIN:-}
    if [[ -n $b && -x $b ]]; then
        out=$(_ws_tmo 5 "$b" -v 2>&1 | head -n1 || true)
    fi
    if [[ -z $out ]] && command -v nginx >/dev/null 2>&1; then
        out=$(_ws_tmo 5 nginx -v 2>&1 | head -n1 || true)
    fi
    [[ $out =~ nginx/([0-9]+\.[0-9]+\.[0-9]+) ]] || return 1
    printf '%s' "${BASH_REMATCH[1]}"
}

_ws_php_fpm_versions() {
    local d v
    for d in "${OG_PHP_ETC:-/etc/php}"/*/fpm; do
        [[ -d $d ]] || continue
        printf '%s\n' "$(basename "$(dirname "$d")")"
    done
    # RHEL 系（remi）只有一个 php-fpm，版本跟当前 php 二进制一致
    if [[ -f ${OG_PHP_FPM_CONF:-/etc/php-fpm.conf} ]]; then
        v=$(php -v 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+' | head -n1) || v=''
        printf '%s\n' "${v:-php-fpm}"
    fi
}

_ws_state_cn() {
    case ${1:-} in
        active)     printf '运行中' ;;
        inactive)   printf '未运行' ;;
        failed)     printf '启动失败' ;;
        activating|deactivating|reloading) printf '切换中' ;;
        enabled)    printf '是' ;;
        disabled)   printf '否' ;;
        static)     printf 'static（无自启）' ;;
        masked)     printf '已屏蔽' ;;
        alias|indirect|generated|transient) printf '%s' "$1" ;;
        *)          printf '未知' ;;
    esac
}

_ws_repo_lines() {
    local mgr=${OG_ENV_PKG_MGR:-unknown} out='' flags f
    case $mgr in
        dnf|yum)
            # 依次尝试：缓存优先 → 联网 → 直读 .repo 文件。
            # 实测 openEuler 24.03：`dnf -q repolist --enabled` 能正常列出
            # 三个仓库，但输出只有「repo id / repo name」两列（没有包数列），
            # 原来的 awk 'NF>2' 把它们全滤掉，于是误报「未检测到启用的仓库」。
            # 改为：表头之外的每一行都算一个仓库（>=2 列即可）。
            for flags in '-C' ''; do
                out=$(_ws_tmo 25 "$mgr" $flags -q repolist --enabled 2>/dev/null \
                      | awk 'NF>=2 && tolower($1) != "repo" && $1 !~ /^[Rr]epo/ { print }' || true)
                [[ -n $out ]] && break
            done
            # 两种 repolist 都空（元数据拉不到 / 命令异常）时直读仓库文件：
            # 有至少一个 [section] 就算配了仓库。
            if [[ -z $out ]]; then
                local _rf
                for _rf in /etc/yum.repos.d/*.repo; do
                    [[ -f $_rf && -r $_rf ]] || continue
                    if _ws_tmo 4 grep -qE '^[[:space:]]*\[' "$_rf" 2>/dev/null; then
                        out="${out}${_rf}"$'\n'
                    fi
                done
            fi ;;
        apt)
            # 只读普通文件并整体加超时：sources.list.d 里若有 FIFO、指向设备或
            # 网络挂载的符号链接，`grep -r` 会一直阻塞，向导看起来就像卡死在
            # 「包管理器」这一行（后面那行「软件仓库」永远打不出来）。
            local files=() list='' deb822=''
            [[ -f /etc/apt/sources.list ]] && files+=(/etc/apt/sources.list)
            # -H 只跟随命令行上的目录符号链接，-type f 排除 FIFO / 设备文件
            list=$(_ws_tmo 6 find -H /etc/apt/sources.list.d -maxdepth 2 -type f 2>/dev/null || true)
            while IFS= read -r f; do
                [[ -n $f && -f $f ]] && files+=("$f")
            done <<< "$list"
            if ((${#files[@]})); then
                out=$(_ws_tmo 8 grep -hE '^[[:space:]]*deb(-src)?[[:space:]]' \
                          "${files[@]}" 2>/dev/null || true)
                # Debian 12 / Ubuntu 24.04 起默认用 deb822（*.sources），里面没有
                # 传统的 "deb http://..." 行，只有 Types: / URIs: 字段。只按老格式
                # grep 会把一个完全正常的系统误报成「未检测到启用的软件仓库」。
                deb822=$(_ws_tmo 8 awk '
                    /^[[:space:]]*Types:/       { types=$0; next }
                    /^[[:space:]]*Enabled:[[:space:]]*[Nn][Oo]/ { types=""; next }
                    /^[[:space:]]*URIs:/        { if (types ~ /(^|[[:space:]])deb([[:space:]]|$)/) print $0 }
                    /^[[:space:]]*$/            { types="" }
                ' "${files[@]}" 2>/dev/null || true)
                [[ -n $deb822 ]] && out="${out}${out:+$'\n'}${deb822}"
            fi ;;
    esac
    printf '%s' "$out"
}

_ws_repo_count() {
    local n
    n=$(_ws_repo_lines | grep -c . || true)
    [[ ${n:-} =~ ^[0-9]+$ ]] || n=0
    printf '%s' "$n"
}

# ---------------------------------------------------------------------------
# 只采集，不判定
# ---------------------------------------------------------------------------
ws_probe_env() {
    local osfile='' line key val fam='' d c p tmp
    for osfile in "${ONEGHOST_OS_RELEASE_FILE:-/etc/os-release}" /etc/os-release /usr/lib/os-release; do
        [[ -n $osfile && -r $osfile ]] && break
        osfile=''
    done
    OG_ENV_OS_FILE=$osfile
    OG_ENV_OS_ID=unknown
    OG_ENV_OS_NAME=unknown
    OG_ENV_OS_VER=0
    OG_ENV_OS_CODENAME=''
    OG_ENV_OS_LIKE=''
    if [[ -n $osfile ]]; then
        # 逐行取值而不 source：os-release 里可能出现带空格 / 引号的值
        while IFS= read -r line || [[ -n $line ]]; do
            [[ $line == \#* || $line != *=* ]] && continue
            key=${line%%=*}; val=${line#*=}
            val=${val#\"}; val=${val%\"}; val=${val#\'}; val=${val%\'}
            case $key in
                ID)               OG_ENV_OS_ID=$val ;;
                NAME)             OG_ENV_OS_NAME=$val ;;
                VERSION_ID)       OG_ENV_OS_VER=$val ;;
                VERSION_CODENAME) OG_ENV_OS_CODENAME=$val ;;
                ID_LIKE)          OG_ENV_OS_LIKE=$val ;;
            esac
        done < "$osfile"
    fi

    # RHEL 系衍生版要认全：国内的 openEuler / Anolis / TencentOS / Kylin / UOS
    # 与国外的 Oracle Linux / CentOS Stream / Scientific / CloudLinux 都是
    # EL 兼容栈（dnf + rpm + systemd + EL 仓库），脚本里 db.sh 早就在按 EL
    # 版本号映射这些发行版了（openEuler 24.03 → EL9），但这里没认，
    # 于是 openEuler 被当成「不在支持清单内」直接阻断，两处实现不一致。
    #
    # 匹配来源：ID 与 ID_LIKE 都要看。openEuler 的 ID_LIKE 是
    # "anolis rhel centos fedora"（24.03 起），Anolis 是 "rhel centos fedora"，
    # 只匹配 rhel 也能过；但部分版本 ID_LIKE 可能为空，所以 ID 也要列全。
    case " ${OG_ENV_OS_ID,,} ${OG_ENV_OS_LIKE,,} " in
        *" debian "*|*" ubuntu "*) fam=debian ;;
        *" rhel "*|*" fedora "*|*" centos "*|*" rocky "*|*" almalinux "*|*" ol "*|*" redhat "*| \
        *" openeuler "*|*" euleros "*|*" anolis "*|*" tencentos "*|*" kylin "*|*" uos "*| \
        *" scientific "*|*" cloudlinux "*|*" virtuozzo "*|*" alios "*|*" anolis "*) fam=rhel ;;
        *) fam='' ;;
    esac
    OG_ENV_OS_FAMILY=$fam
    OG_ENV_OS_TESTED=no
    case "${OG_ENV_OS_ID,,}:${OG_ENV_OS_VER}" in
        debian:11|debian:12|debian:13|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04| \
        rhel:8*|rhel:9*|rocky:8*|rocky:9*|rocky:10*|almalinux:8*|almalinux:9*| \
        centos:8*|centos:9*|ol:8*|ol:9*|fedora:*) OG_ENV_OS_TESTED=yes ;;
    esac

    OG_ENV_KERNEL=$(uname -srm 2>/dev/null || printf 'unknown')
    OG_ENV_ARCH=$(uname -m 2>/dev/null || printf 'unknown')
    OG_ENV_BASH="${BASH_VERSINFO[0]:-0}.${BASH_VERSINFO[1]:-0}.${BASH_VERSINFO[2]:-0}"
    OG_ENV_USER=$(id -un 2>/dev/null || printf 'unknown')
    OG_ENV_UID=$(id -u 2>/dev/null || printf '%s' "$EUID")
    OG_ENV_GID=$(id -g 2>/dev/null || printf '0')
    OG_ENV_EUID=$EUID
    OG_ENV_HOME=${HOME:-unknown}

    if (( EUID == 0 )); then
        OG_ENV_SUDO='已是 root'
    elif command -v sudo >/dev/null 2>&1; then
        if sudo -n true >/dev/null 2>&1; then OG_ENV_SUDO='可免密 sudo'
        else OG_ENV_SUDO='已装 sudo，需输入密码'; fi
    else
        OG_ENV_SUDO='未安装 sudo'
    fi

    if command -v apt-get >/dev/null 2>&1; then OG_ENV_PKG_MGR=apt
    elif command -v dnf >/dev/null 2>&1;    then OG_ENV_PKG_MGR=dnf
    elif command -v yum >/dev/null 2>&1;    then OG_ENV_PKG_MGR=yum
    else OG_ENV_PKG_MGR=unknown; fi

    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        OG_ENV_INIT='systemd（运行中）'
    elif command -v systemctl >/dev/null 2>&1; then
        OG_ENV_INIT='systemd（未运行）'
    else
        OG_ENV_INIT='sysvinit / 其他'
    fi

    OG_ENV_WRITE_ETC=no;   [[ -w /etc ]]        && OG_ENV_WRITE_ETC=yes
    OG_ENV_WRITE_LOCAL=no; [[ -w /usr/local ]]  && OG_ENV_WRITE_LOCAL=yes

    OG_ENV_DISK_MB=0
    d=$(df -Pm /usr/local 2>/dev/null | awk 'NR==2{print $4}')
    [[ ${d:-} =~ ^[0-9]+$ ]] || d=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}')
    [[ ${d:-} =~ ^[0-9]+$ ]] && OG_ENV_DISK_MB=$d

    OG_ENV_MEM_MB=0
    if [[ -r /proc/meminfo ]]; then
        tmp=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
        [[ ${tmp:-} =~ ^[0-9]+$ ]] && OG_ENV_MEM_MB=$tmp
    fi

    OG_ENV_BUSY_PORTS=''
    for p in 80 443; do
        _ws_port_busy "$p" && OG_ENV_BUSY_PORTS="$OG_ENV_BUSY_PORTS $(_ws_port_desc "$p")"
    done
    OG_ENV_BUSY_PORTS=${OG_ENV_BUSY_PORTS# }

    OG_ENV_CORE_MISSING=''
    for c in awk sed grep df id uname date cat tr sort head install cp mkdir chmod; do
        command -v "$c" >/dev/null 2>&1 || OG_ENV_CORE_MISSING="$OG_ENV_CORE_MISSING $c"
    done
    OG_ENV_CORE_MISSING=${OG_ENV_CORE_MISSING# }
    OG_ENV_BUILD_MISSING=''
    for c in curl wget make gcc openssl; do
        command -v "$c" >/dev/null 2>&1 || OG_ENV_BUILD_MISSING="$OG_ENV_BUILD_MISSING $c"
    done
    OG_ENV_BUILD_MISSING=${OG_ENV_BUILD_MISSING# }

    OG_ENV_NGINX_PKG=no
    _ws_pkg_installed nginx && OG_ENV_NGINX_PKG=yes
    OG_ENV_NGINX_SRC=no
    _ws_nginx_source_installed && OG_ENV_NGINX_SRC=yes
    OG_ENV_NGINX_VER=$(_ws_nginx_version 2>/dev/null) || OG_ENV_NGINX_VER=''

    OG_ENV_PHP_FPM=''
    tmp=$(_ws_php_fpm_versions 2>/dev/null | tr '\n' ' ') || tmp=''
    OG_ENV_PHP_FPM=${tmp% }
    OG_ENV_PHP_CLI_VER=''
    if command -v php >/dev/null 2>&1; then
        tmp=$(_ws_tmo 5 php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null) || tmp=''
        [[ $tmp =~ ^[0-9]+\.[0-9]+$ ]] && OG_ENV_PHP_CLI_VER=$tmp
    fi

    OG_ENV_DB_PKG=''
    for c in mariadb-server mysql-server mysql-community-server; do
        _ws_pkg_installed "$c" && OG_ENV_DB_PKG="$OG_ENV_DB_PKG $c"
    done
    OG_ENV_DB_PKG=${OG_ENV_DB_PKG# }
    _ws_probe_db_state

    OG_ENV_APACHE=no
    { _ws_pkg_installed apache2 || _ws_pkg_installed httpd; } && OG_ENV_APACHE=yes
    OG_ENV_PANEL=no
    [[ -d /www/server/panel || -d /usr/local/btsoft ]] && OG_ENV_PANEL=yes

    OG_ENV_TIME_SYNC=unknown
    if command -v timedatectl >/dev/null 2>&1; then
        # 固定 C locale：中文系统上 timedatectl 可能输出本地化文本，
        # 直接匹配英文 synchronized: yes 会误判为「无法判定」。
        if text_has_i 'synchronized: yes' "$(LC_ALL=C timedatectl 2>/dev/null)"; then
            OG_ENV_TIME_SYNC=yes
        else
            OG_ENV_TIME_SYNC=no
        fi
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 展示报告 + 判定
# 用法：preflight_check [normal|quiet|report-only]
#   normal      向导模式：报告 + 提醒确认 + 「回车继续 / q 取消」暂停点
#   quiet       命令行模式：只报告与判定，不额外暂停（最后的清单确认仍可取消）
#   report-only preflight 动作：不要求 root、不暂停、不改变任何东西
# ---------------------------------------------------------------------------
preflight_check() {
    local mode=${1:-normal} i nf nw ans osline identity repos=0 dbdesc db_label
    local fwbe selinux selbool fw
    PF_FAIL_ITEM=();  PF_FAIL_REASON=();  PF_FAIL_FIX=()
    PF_WARN_ITEM=();  PF_WARN_REASON=();  PF_WARN_FIX=()

    if [[ $mode == report-only ]]; then
        printf '\n===== 阶段 0：系统环境体检（只读报告，不做任何变更）=====\n' >&2
    elif [[ $mode == normal ]]; then
        printf '\n===== 阶段 0：系统环境体检（自动采集，只读；共 3 步交互）=====\n' >&2
        printf '  说明：本阶段不创建目录、不安装依赖、不修改软件源、不写入任何配置。\n' >&2
    else
        printf '\n===== 阶段 0：系统环境体检（自动采集，只读）=====\n' >&2
    fi
    printf '  %-7s %-16s %s\n' '结论' '检测项' '实测值 / 说明' >&2
    printf '  %s\n' '----------------------------------------------------------------------------' >&2

    # 1) 发行版
    osline="$OG_ENV_OS_NAME ($OG_ENV_OS_ID $OG_ENV_OS_VER${OG_ENV_OS_CODENAME:+, $OG_ENV_OS_CODENAME}) / ${OG_ENV_OS_FAMILY:-未识别} 系 / $OG_ENV_PKG_MGR"
    if [[ -z $OG_ENV_OS_FILE ]]; then
        pf_fail '发行版' '无法读取 /etc/os-release 与 /usr/lib/os-release' \
            '仅支持 Debian/Ubuntu 与 RHEL 系；请确认系统文件完整，或换用受支持的发行版。'
    elif [[ -z $OG_ENV_OS_FAMILY ]]; then
        pf_fail '发行版' "$OG_ENV_OS_ID $OG_ENV_OS_VER 不在支持清单内" \
            '支持 Debian 11/12/13、Ubuntu 22.04/24.04、RHEL 8/9 及兼容发行版、Fedora；不支持 Alpine / Arch / SUSE。'
    elif [[ $OG_ENV_OS_TESTED == no ]]; then
        pf_warn '发行版' "$osline（该版本未列入已验证清单）" \
            '可继续，但第三方仓库包名可能不同；建议先在预发布机试跑。'
    else
        pf_ok '发行版' "$osline"
    fi

    # 2) 处理器架构与内核
    case $OG_ENV_ARCH in
        x86_64|aarch64|arm64) pf_ok '处理器架构' "$OG_ENV_ARCH  /  $OG_ENV_KERNEL" ;;
        *) pf_fail '处理器架构' "$OG_ENV_ARCH 不在支持清单（x86_64 / aarch64 / arm64）内" \
               '第三方 PHP/DB 仓库与源码编译参数只在这三类架构上验证过；请换用 x86_64 或 ARM64 主机。' ;;
    esac

    # 3) 当前用户身份与权限
    identity="$OG_ENV_USER (uid=$OG_ENV_UID, gid=$OG_ENV_GID, euid=$OG_ENV_EUID) / $OG_ENV_SUDO"
    if (( EUID != 0 )); then
        if [[ ${OG_PREFLIGHT_NEED_ROOT:-1} -eq 1 && $mode != report-only ]]; then
            pf_fail '用户与权限' "$identity —— 当前动作需要 root 权限" \
                "请改用 root 运行：sudo bash ${OG_ROOT}/oneghost <动作> [选项]（status / check / preflight 只读动作除外）。"
        else
            pf_warn '用户与权限' "$identity —— 只读体检无需 root" \
                '执行安装 / 修改类动作时必须切换到 root；脚本会在权限检查处直接中止。'
        fi
    else
        pf_ok '用户与权限' "$identity"
    fi

    # 4) 解释器
    if (( ${BASH_VERSINFO[0]:-0} > 4 )) || \
       { (( ${BASH_VERSINFO[0]:-0} == 4 )) && (( ${BASH_VERSINFO[1]:-0} >= 2 )); }; then
        pf_ok '解释器' "bash $OG_ENV_BASH（要求 >= 4.2）"
    else
        pf_fail '解释器' "bash $OG_ENV_BASH 过低" \
            '脚本使用关联数组、declare -g、${var,,} 等 bash 4.2+ 特性；请先升级 bash 或用 bash 运行而非 sh。'
    fi

    # 5) 包管理器与初始化系统
    if [[ $OG_ENV_PKG_MGR == unknown ]]; then
        pf_fail '包管理器' '未找到 apt-get / dnf / yum' \
            '请确认是受支持的发行版且包管理器已安装；脚本不会在未知包管理器上猜测包名。'
    else
        pf_ok '包管理器' "$OG_ENV_PKG_MGR  /  init=$OG_ENV_INIT"
        repos=$(_ws_repo_count)
        if (( repos == 0 )); then
            pf_warn '软件仓库' '未检测到启用的软件仓库（或元数据为空）' \
                '清单确认后的依赖安装会失败：请先确认 dnf repolist 能看到仓库 / apt-get update 正常；RHEL 订阅版需 subscription-manager register --auto-attach，或在阶段 1 改用 --no-mirror 排除改源问题。'
        else
            pf_ok '软件仓库' "已启用 ${repos} 个仓库"
        fi
    fi
    [[ $OG_ENV_INIT == 'systemd（运行中）' ]] || \
        pf_warn '初始化系统' "$OG_ENV_INIT" \
            '无运行中的 systemd 时，服务开机自启与证书续期会降级为 service + @reboot cron；功能可用但需自行核验。'

    # 6) 关键目录写权限
    if (( EUID == 0 )); then
        if [[ $OG_ENV_WRITE_ETC == yes && $OG_ENV_WRITE_LOCAL == yes ]]; then
            pf_ok '目录写权限' '/etc 可写  /  /usr/local 可写'
        else
            pf_fail '目录写权限' "/etc 可写=$OG_ENV_WRITE_ETC，/usr/local 可写=$OG_ENV_WRITE_LOCAL" \
                '请检查只读文件系统、容器挂载与 SELinux 策略；安装需要写入这两处。'
        fi
    else
        pf_ok '目录写权限' '非 root 只读体检，跳过写入权限判定'
    fi

    # 7) 磁盘与内存
    if (( OG_ENV_DISK_MB < 1024 )); then
        pf_fail '磁盘空间' "/usr/local 可用 ${OG_ENV_DISK_MB}MB，低于 1024MB 底线" \
            '请清理磁盘或扩容；编译 Nginx + 安装数据库至少需要 2GB 可用空间。'
    elif (( OG_ENV_DISK_MB < 2048 )); then
        pf_warn '磁盘空间' "/usr/local 可用 ${OG_ENV_DISK_MB}MB" \
            '低于建议值 2048MB；源码编译中途可能空间不足，建议先扩容。'
    else
        pf_ok '磁盘空间' "/usr/local 可用 ${OG_ENV_DISK_MB}MB"
    fi
    if (( OG_ENV_MEM_MB > 0 && OG_ENV_MEM_MB < 1024 )); then
        pf_warn '物理内存' "${OG_ENV_MEM_MB}MB" \
            '低于 1GB：编译 Nginx 或数据库启动可能失败，可在阶段 1 把「编译并发数」设为 1。'
    elif (( OG_ENV_MEM_MB > 0 )); then
        pf_ok '物理内存' "${OG_ENV_MEM_MB}MB"
    else
        pf_warn '物理内存' '无法读取 /proc/meminfo' \
            '无法预估编译并发；若内存较小，请在阶段 1 把「编译并发数」设为 1。'
    fi

    # 8) 端口占用
    # 若占用者就是本脚本安装的 Nginx（源码版 /usr/local/nginx 或系统版），
    # 那是正常状态——用户本来就装好了、现在来改配置或建站。此时不该报
    # 「端口被占用」这种听起来像故障的告警，否则每次重跑都要解释一遍。
    local _busy_foreign='' _busy_self='' _port _desc
    for _port in 80 443; do
        _ws_port_busy "$_port" || continue
        _desc=$(_ws_port_desc "$_port")
        if _ws_port_owner_is_self_nginx "$_port"; then
            _busy_self="$_busy_self $_desc"
        else
            _busy_foreign="$_busy_foreign $_desc"
        fi
    done
    _busy_self=${_busy_self# }
    _busy_foreign=${_busy_foreign# }
    if [[ -n $_busy_foreign ]]; then
        pf_warn '端口 80/443' "已被其他程序占用：${_busy_foreign}${_busy_self:+（另有本脚本 Nginx：$_busy_self）}" \
            '先停用占用者（systemctl stop <服务> 或 kill <PID>）再安装。HTTP-01 证书验证必须使用 80 端口。'
    elif [[ -n $_busy_self ]]; then
        pf_ok '端口 80/443' "由本脚本安装的 Nginx 占用（正常）：${_busy_self}"
    else
        pf_ok '端口 80/443' '空闲（或无法探测，安装时仍会复查）'
    fi

    # 8b) 防火墙 / SELinux：RHEL 系默认只放行 SSH、强制 SELinux，
    #     必须在装完之前就让用户知道 80/443 和 PHP→DB 是否会被拦。
    if declare -F syssec_firewall_backend >/dev/null 2>&1; then
        fwbe=$(syssec_firewall_backend)
        if [[ $fwbe == none ]]; then
            pf_ok '防火墙' "$(syssec_firewall_status_text)"
        elif syssec_firewall_web_allowed; then
            pf_ok '防火墙' "$(syssec_firewall_status_text)"
        else
            case $fwbe in
                firewalld) fw='firewall-cmd --permanent --add-service=http --add-service=https && firewall-cmd --reload' ;;
                ufw)       fw='ufw allow 80/tcp && ufw allow 443/tcp' ;;
                *)         fw='手工放行 80/443' ;;
            esac
            pf_warn '防火墙' "$(syssec_firewall_status_text)" \
                "安装/建站时会自动放行（FIREWALL_AUTO_OPEN=yes）；也可手工执行：$fw"
        fi
        selinux=$(syssec_selinux_state)
        case $selinux in
            Enforcing)
                selbool=$(syssec_selinux_db_boolean 2>/dev/null || printf 'unknown')
                if [[ $OG_ENV_DB_SERVER == yes && $selbool == off ]]; then
                    pf_warn 'SELinux' 'Enforcing，且 httpd_can_network_connect_db=off' \
                        'PHP-FPM 可能无法连接本机数据库；安装时会自动执行 setsebool -P httpd_can_network_connect_db on'
                elif [[ $selbool == unknown ]]; then
                    pf_warn 'SELinux' 'Enforcing，但无法读取布尔值（缺 getsebool）' \
                        '安装时需要 policycoreutils 才能自动适配；也可手工确认站点目录标签与 PHP→DB 连接'
                else
                    pf_ok 'SELinux' "Enforcing（httpd_can_network_connect_db=${selbool}）"
                fi ;;
            Permissive)
                pf_warn 'SELinux' 'Permissive（未强制）' \
                    '生产建议设为 Enforcing 并复测；脚本会按 Enforcing 逻辑设置布尔值与站点标签。' ;;
            *) pf_ok 'SELinux' "$selinux（未启用）" ;;
        esac
    fi

    # 9) 必需命令 / 可自动补齐的编译依赖
    if [[ -n $OG_ENV_CORE_MISSING ]]; then
        pf_fail '核心命令' "缺少：$OG_ENV_CORE_MISSING" \
            '这些是脚本自身运行必需的工具，请先手工安装后重试。'
    else
        pf_ok '核心命令' '齐备（awk/sed/grep/df/id/uname/date/install 等）'
    fi
    if [[ -n $OG_ENV_BUILD_MISSING ]]; then
        pf_warn '编译依赖' "缺少：$OG_ENV_BUILD_MISSING" \
            '不阻断：清单确认后脚本会自动安装基础依赖；若软件源不可用请预先安装。'
    else
        pf_ok '编译依赖' 'curl / wget / make / gcc / openssl 齐备'
    fi

    # 10) 已有组件现状：只读清点，安装阶段据此决定「新装 / 跳过 / 升级 / 沿用」。
    #     数据库单列，写明类型、版本、服务单元、运行状态与开机自启 ——
    #     「本机已经有实例」必须在装包之前就知道，而不是装完才靠接管逻辑兜底。
    if [[ $OG_ENV_NGINX_PKG == yes && $OG_ENV_NGINX_SRC == no ]]; then
        if [[ $(opt nginx_method "${NGINX_METHOD:-source}") == repo ]]; then
            pf_ok 'Nginx 现状' "官方仓库版${OG_ENV_NGINX_VER:+ ${OG_ENV_NGINX_VER}}（${NGINX_BIN:-/usr/sbin/nginx}；NGINX_METHOD=repo 将安装精确版本）"
        else
            pf_fail '已有软件' '检测到发行版仓库安装的 nginx 包，且未发现本脚本编译的 Nginx' \
                '源码版会与仓库版争抢 /etc/nginx 与 80 端口：请先卸载仓库版，或改用 NGINX_METHOD=repo，或本次只装 php / 数据库；脚本不会自动删除已有软件。'
        fi
    elif [[ $OG_ENV_NGINX_SRC == yes ]]; then
        pf_ok 'Nginx 现状' "本脚本源码版${OG_ENV_NGINX_VER:+ ${OG_ENV_NGINX_VER}}（${NGINX_BIN:-/usr/sbin/nginx}）"
    elif [[ $OG_ENV_NGINX_PKG == yes ]]; then
        pf_ok 'Nginx 现状' "发行版仓库版${OG_ENV_NGINX_VER:+ ${OG_ENV_NGINX_VER}}（${NGINX_BIN:-/usr/sbin/nginx}）"
    else
        pf_ok 'Nginx 现状' '未安装'
    fi

    if [[ -n $OG_ENV_PHP_FPM ]]; then
        pf_ok 'PHP 现状' "已装 PHP-FPM：${OG_ENV_PHP_FPM// /、}"
    elif [[ -n $OG_ENV_PHP_CLI_VER ]]; then
        pf_warn 'PHP 现状' "仅检测到 PHP CLI ${OG_ENV_PHP_CLI_VER}，未找到 PHP-FPM" \
            '本次选择 php 时会安装对应版本的 PHP-FPM 与扩展；只用 CLI 的场景可忽略。'
    else
        pf_ok 'PHP 现状' '未安装 PHP'
    fi

    if [[ $OG_ENV_DB_SERVER == yes ]]; then
        case $OG_ENV_DB_TYPE in
            mariadb) db_label='MariaDB' ;;
            mysql)   db_label='MySQL' ;;
            *)       db_label='数据库' ;;
        esac
        dbdesc="$db_label${OG_ENV_DB_VER:+ $OG_ENV_DB_VER}"
        [[ $OG_ENV_DB_SRC == state ]] && dbdesc="$dbdesc（本脚本安装记录）"
        [[ -n $OG_ENV_DB_UNIT ]] && dbdesc="$dbdesc  服务=$OG_ENV_DB_UNIT"
        dbdesc="$dbdesc  运行=$(_ws_state_cn "$OG_ENV_DB_ACTIVE")  自启=$(_ws_state_cn "$OG_ENV_DB_ENABLED")"
        [[ -n $OG_ENV_DB_DATADIR ]] && dbdesc="$dbdesc  数据目录=$OG_ENV_DB_DATADIR"
        [[ -n $OG_ENV_DB_PKG ]] && dbdesc="$dbdesc  包=$OG_ENV_DB_PKG"
        if [[ $OG_ENV_DB_ACTIVE == active ]]; then
            pf_ok '数据库现状' "$dbdesc"
            # 运行中但没设自启：常见于「以前执行过卸载 / 手工 start 过」的机器，
            # 重启后会静默停库，属于安装前就该知道的事。
            if [[ $OG_ENV_DB_ENABLED == disabled ]]; then
                pf_warn '数据库自启' "数据库正在运行，但未设置开机自启（unit=$OG_ENV_DB_UNIT）" \
                    "如需重启后仍可用：sudo systemctl enable ${OG_ENV_DB_UNIT:-mysqld}（或确认这是有意为之）"
            fi
        else
            pf_warn '数据库现状' "$dbdesc" \
                '已有实例当前未运行：若本次安装数据库，脚本只会确保它启动，绝不重置 root 密码或改写 my.cnf；若本次不装数据库，请自行启动后再使用。'
        fi
    elif [[ $OG_ENV_DB_SRC == residual ]]; then
        # 有二进制 / 状态记录，但没有 systemd unit 或 init.d：属于卸载残留，
        # 既起不来也管不了。必须明确说出来，否则用户会以为数据库还在。
        pf_warn '数据库现状' "检测到 ${OG_ENV_DB_TYPE:-数据库}${OG_ENV_DB_VER:+ $OG_ENV_DB_VER} 的残留（有二进制或状态记录，但无 systemd unit / init.d 脚本）" \
            '这份残留无法启动也无法管理：本次选择数据库时会按全新安装处理（不会复用残留数据）；如需保留旧数据，先备份数据目录再重装。'
    elif [[ -n $OG_ENV_DB_DATADIR && -n $(find "$OG_ENV_DB_DATADIR" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; then
        pf_warn '数据库现状' "检测到残留数据目录 ${OG_ENV_DB_DATADIR}，但未找到服务端（包 / 二进制 / unit）" \
            '数据可能来自已卸载的旧实例，数据字典版本可能更高：不要直接用低版本安装覆盖。先备份并恢复原版本服务端，或移走数据目录后重装。'
    elif [[ $OG_ENV_DB_CLIENT == yes ]]; then
        pf_warn '数据库现状' '只检测到 mysql / mariadb 客户端，没有服务端与数据目录' \
            '本次选择数据库时会从官方仓库安装服务端；现有客户端不受影响。'
    else
        pf_ok '数据库现状' '未安装 MySQL / MariaDB（选择数据库时会在安装阶段安装并初始化）'
    fi

    # 运行时现状（Node.js / JDK / Maven）：只读探测，安装清单据此判断「新装 / 跳过 / 升级」。
    # 运行时模块只在主入口加载；preflight.sh 单独被测试引用时自动跳过这段。
    if declare -F runtime_ids >/dev/null 2>&1; then
        local rid rver rlabel rlist='' rmissing='' rcnt=0
        for rid in $(runtime_ids); do
            rlabel=$(component_label "$rid" 2>/dev/null || printf '%s' "$rid")
            rver=$(runtime_detect "$rid" 2>/dev/null || printf '')
            if [[ -n $rver ]]; then
                rlist="$rlist $rlabel $rver"
                rcnt=$((rcnt + 1))
            else
                rmissing="$rmissing $rlabel"
            fi
        done
        if (( rcnt > 0 )); then
            pf_ok '运行时现状' "${rlist# }${rmissing:+（未装：${rmissing# }）}"
            if text_has 'Maven' "$rlist" && ! text_has 'JDK' "$rlist" \
               && ! command -v java >/dev/null 2>&1; then
                pf_warn '运行时依赖' '已装 Maven，但没有 JDK / java 命令' \
                    'Maven 运行需要 JDK：请安装 JDK（本脚本 --with maven 会自动补齐）或设置 JAVA_HOME。'
            fi
        else
            pf_ok '运行时现状' '未安装 Node.js / JDK / Maven（选择时会下载官方预编译包到 '"${RUNTIME_PREFIX:-/usr/local}"'）'
        fi
    fi

    if declare -F redis_present >/dev/null 2>&1; then
        if redis_present 2>/dev/null; then
            pf_ok 'Redis 现状' "$(redis_status_line 2>/dev/null || printf '已安装')"
        else
            pf_ok 'Redis 现状' '未安装（auto=发行版仓库；8/7=源码编译，需 6379 空闲）'
        fi
    fi

    if declare -F memcached_present >/dev/null 2>&1; then
        if memcached_present 2>/dev/null; then
            pf_ok 'Memcached 现状' "$(memcached_status_line 2>/dev/null || printf '已安装')"
        else
            pf_ok 'Memcached 现状' '未安装（发行版包 + 托管 drop-in，只监听 127.0.0.1:11211）'
        fi
    fi

    if declare -F postgresql_present >/dev/null 2>&1; then
        if postgresql_present 2>/dev/null; then
            pf_ok 'PostgreSQL 现状' "$(postgresql_status_line 2>/dev/null || printf '已安装')"
        else
            local _pgresid=''
            if declare -F postgresql_residual_datadir >/dev/null 2>&1; then
                _pgresid=$(postgresql_residual_datadir 2>/dev/null || printf '')
            fi
            if [[ -n $_pgresid ]]; then
                pf_warn 'PostgreSQL 现状' "检测到残留数据目录 ${_pgresid}，但未安装 PostgreSQL 服务端" \
                    '先备份该目录；装回原版本服务端或确认不再需要后再移走，不要直接删除'
            else
                pf_ok 'PostgreSQL 现状' '未安装（发行版包或显式大版本 + ALTER SYSTEM 回环监听，不改 pg_hba.conf）'
            fi
        fi
    fi

    if [[ $OG_ENV_APACHE == yes ]]; then
        pf_warn 'Web 服务冲突' '检测到 Apache/httpd' \
            'Apache 会占用 80/443，且配置目录与 Nginx 不同：启用 Nginx 前请先停用或卸载 Apache。'
    fi
    if [[ $OG_ENV_PANEL == yes ]]; then
        pf_warn '控制面板' '检测到宝塔等面板目录（/www/server/panel 或 /usr/local/btsoft）' \
            '面板自带 Nginx / PHP / MySQL 与独立配置路径，混装容易互相覆盖：建议在干净机器上使用本脚本。'
    fi

    # 11) 系统时钟
    case $OG_ENV_TIME_SYNC in
        yes) pf_ok '系统时钟' '已同步（timedatectl）' ;;
        no)  pf_warn '系统时钟' '未同步（timedatectl: synchronized: no）' \
                 'ACME 证书签发对时间敏感，建议启用 chrony / systemd-timesyncd 后重试。' ;;
        *)   pf_warn '系统时钟' '无法判定（缺少 timedatectl）' \
                 '签发证书前请手工确认 date 与网络时间一致。' ;;
    esac

    printf '  %s\n' '----------------------------------------------------------------------------' >&2
    nf=${#PF_FAIL_ITEM[@]}
    nw=${#PF_WARN_ITEM[@]}

    # 硬性失败：终止，且绝不进入后续配置 / 组件选择
    if (( nf > 0 )); then
        printf '\n[FAIL] 前置条件不满足，共 %d 项阻断，脚本已终止：\n' "$nf" >&2
        for ((i=0; i<nf; i++)); do
            printf '  %d) %s\n      实测/原因：%s\n      影响：本次无法安全安装组件与写入配置。\n      建议：%s\n' \
                "$((i+1))" "${PF_FAIL_ITEM[$i]}" "${PF_FAIL_REASON[$i]}" "${PF_FAIL_FIX[$i]}" >&2
        done
        printf '\n[FAIL] 未创建任何目录、未写入任何配置、未进入配置确认或组件选择，系统保持原样。\n' >&2
        printf '[FAIL] 可随时运行只读体检复核：bash oneghost preflight\n' >&2
        exit 3
    fi

    OG_PRECHECK_DONE=1
    if (( nw > 0 )); then
        printf '\n[WARN] 体检通过，但有 %d 项提醒（不阻断）：\n' "$nw" >&2
        for ((i=0; i<nw; i++)); do
            printf '  %d) %s：%s\n      处理：%s\n' "$((i+1))" \
                "${PF_WARN_ITEM[$i]}" "${PF_WARN_REASON[$i]}" "${PF_WARN_FIX[$i]}" >&2
        done
    else
        printf '\n[ OK ] 环境体检通过：0 项阻断、0 项提醒，前置条件全部满足。\n' >&2
    fi

    # 交互暂停点：让用户看得完报告，并提供明确的取消入口
    if [[ $mode == normal && ${ASSUME_YES:-0} -eq 0 && ${OG_PREFLIGHT_INTERACTIVE:-0} -eq 1 ]]; then
        if (( nw > 0 )); then
            # 提醒项不阻断：回车默认继续。之前的 [y/N] 让用户读报告时顺手一回车
            # 就把整个向导取消了；真正的取消入口在阶段 3，风险由那一关兜底。
            read -r -p '存在提醒项（不阻断），继续？[Y/n] ' ans || ws_cancel
            case ${ans,,} in
                n|no) ws_cancel ;;
            esac
        else
            read -r -p '按回车继续，输入 q 取消 > ' ans || ws_cancel
            case ${ans,,} in
                q|quit|exit|cancel) ws_cancel ;;
            esac
        fi
    fi
    return 0
}
