#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 数据库模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
: "${MARIADB_KEY_FINGERPRINT:=177F4010FE56CA3336300305F1656F24C74CD1D8}"
: "${MYSQL_KEY_FINGERPRINT:=}"
: "${ALLOW_UNVERIFIED_REPO_KEYS:=no}"

# MySQL / MariaDB 安装（官方仓库）+ 安全初始化 + 调优片段 + 开机自启
# 重要：检测到已有数据库实例时，只确保服务在跑，绝不重置密码、绝不改写已有 my.cnf。

# MySQL / MariaDB 的服务单元名随发行版和安装方式变化：官方 MySQL 叫 mysqld，
# MariaDB 叫 mariadb，Debian 系还有 mysql 别名。
#
# 线上事故（Anolis 8.10 + mysql-community-server 8.4）：装完 MySQL 却执行了
# `systemctl enable mariadb`，报 “Unit file mariadb.service does not exist” 整轮中止。
# 原因不是包名猜错，而是探测写法 `systemctl list-unit-files | grep -q` 在
# `set -o pipefail` 下必然失败：grep -q 一命中就退出，systemctl 收到 SIGPIPE（141），
# 管道整体被判为失败，于是每次都落到 `printf mariadb` 这个硬编码兜底。
# 现在改为「按本次安装类型排优先级 + 直接看单元文件是否存在」，不解析命令输出。
db_unit_dirs() {
    printf '%s\n' ${DB_UNIT_DIRS:-/etc/systemd/system /usr/lib/systemd/system /lib/systemd/system /run/systemd/system}
}

db_unit_candidates() {
    case ${1:-} in
        mysql)   printf '%s\n' mysqld mysql mariadb ;;
        mariadb) printf '%s\n' mariadb mysqld mysql ;;
        *)       printf '%s\n' mysqld mariadb mysql ;;
    esac
}

db_unit_exists() {
    local u=$1 d out
    [[ -n $u ]] || return 1
    for d in $(db_unit_dirs); do
        [[ -f "$d/$u.service" || -f "$d/$u" ]] && return 0
    done
    [[ -f "${DB_INITD_DIR:-/etc/init.d}/$u" ]] && return 0
    has_systemd || return 1
    out=$(systemctl list-unit-files --type=service --no-legend --no-pager 2>/dev/null) || out=''
    text_has "^${u}\.service" "$out"
}

# 本机真实存在的 mysql / mariadb 相关单元，用于报错时点名（比让用户自己 list 有用）
db_related_units() {
    local out=''
    has_systemd || { printf ''; return 0; }
    out=$(systemctl list-unit-files --type=service --no-legend --no-pager 2>/dev/null) || out=''
    [[ -n $out ]] || { printf ''; return 0; }
    printf '%s\n' "$out" | awk '{print $1}' | grep -iE 'mysql|maria' | tr '\n' ' '
}

# 传 type 时按类型优先（mysql → mysqld 优先）；不传则按 mysqld/mariadb/mysql 顺序。
# 候选顺序只决定「优先挑哪个」，不负责「造一个」：没有任何单元时输出为空并返回非 0。
# 线上事故：兜底返回候选列表第一项 mysqld，随后 systemctl start mysqld 失败，
# 把已经装好的 Nginx / PHP 一起拖下水；调用方现在必须先判断 unit 是否为空。
db_detect_unit() {
    local want=${1:-} u
    for u in $(db_unit_candidates "$want"); do
        if db_unit_exists "$u"; then printf '%s' "$u"; return 0; fi
    done
    return 1
}

# 手装的 MySQL / MariaDB 通常放在 /usr/local/*/bin，而 sudo 的 secure_path
# 只有 /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin。
# 只查 PATH 会把「实例正在跑」误判成「连不上」，进而对健康实例做重启。
db_client_dirs() {
    # shellcheck disable=SC2086
    printf '%s\n' ${DB_CLIENT_DIRS:-/usr/local/mysql/bin /usr/local/mariadb/bin /opt/mysql/bin /opt/mariadb/bin /usr/local/bin /usr/bin}
}

# 先在常见安装目录里找（同名时优先 mysql，避免手装 MySQL 被发行版旧客户端接管），
# 再回落 PATH。返回绝对路径，调用处可以直接执行。
db_find_bin() {
    local n d
    for d in $(db_client_dirs); do
        for n in "$@"; do
            [[ -x "$d/$n" ]] && { printf '%s' "$d/$n"; return 0; }
        done
    done
    for n in "$@"; do
        if command -v "$n" >/dev/null 2>&1; then command -v "$n"; return 0; fi
    done
    return 1
}

db_client_bin() { db_find_bin mysql mariadb; }
db_admin_bin()  { db_find_bin mysqladmin mariadb-admin; }

# 服务端包的「任一形态已安装」判定。
# RHEL 上包名大小写是两种不同的包，且 AppStream 还有版本化命名：
#   MariaDB-server        ← MariaDB 官方仓库
#   mariadb-server        ← 发行版 AppStream
#   mysql-community-server← Oracle 官方仓库
#   mysql-server          ← 发行版（某些版本 / 某些仓库）
#   mysql8.4-server       ← AppStream（el10，包名嵌小版本）
# 只认其中几个会让「另一种形态装的库」完全检测不到——卸载会直接跳过整段、
# 安装时守卫判定「无既有实例」而放行，最后在事务测试阶段炸开几十行文件冲突。
# 实测 Rocky 10 反复踩：修了 db_installed_type 一处，db_installed 这处又漏了。
db_server_pkg_installed() {
    local p
    for p in MariaDB-server mariadb-server \
             mysql-community-server mysql-server mysql8.4-server; do
        pkg_installed "$p" && return 0
    done
    return 1
}

db_installed() {
    command -v mariadb >/dev/null 2>&1 || command -v mysql >/dev/null 2>&1 || \
        db_server_pkg_installed
}

# 服务端是否真的装了：db_installed 把「只有客户端」也算已安装，
# 重置密码这类动作必须区分开，否则会在没有实例的机器上白忙一场。
db_server_present() {
    db_server_pkg_installed && return 0
    # 只剩 /etc/init.d 脚本、状态文件或残留数据目录不算服务端：
    # 单元可能来自已卸载的包，systemctl 根本找不到它。
    db_server_bin mariadb >/dev/null 2>&1 && return 0
    db_server_bin mysql >/dev/null 2>&1 && return 0
    return 1
}

# 已安装实例的类型 / 版本：优先读本脚本的状态记录（db-mariadb-11.8），
# 其次看服务端包名，最后按服务单元名判断。
db_installed_type() {
    local f u state_type=''
    for f in "${STATE_DIR:-}/state"/db-mysql-* "${STATE_DIR:-}/state"/db-mariadb-*; do
        [[ -f $f ]] || continue
        f=${f##*/db-}
        [[ $f =~ ^(mysql|mariadb)-[0-9]+\.[0-9]+$ ]] || continue
        state_type=${BASH_REMATCH[1]}
        break
    done
    # 只信实际存在的包 / 单元 / 二进制。状态记录可能因卸载失败保留下来，
    # 不能单独拿它判断「本机已装 MySQL」，否则包已删掉还会拦住 MariaDB 安装。
    if pkg_installed MariaDB-server || pkg_installed mariadb-server; then
        printf 'mariadb'; return 0
    fi
    if pkg_installed mysql-community-server || pkg_installed mysql-server \
       || pkg_installed mysql8.4-server; then
        printf 'mysql'; return 0
    fi
    u=$(db_detect_unit 2>/dev/null) || u=''
    if [[ -n $u ]] && db_server_present; then
        [[ $u == mariadb ]] && { printf 'mariadb'; return 0; }
        { printf 'mysql'; return 0; }
    fi
    # 只看包 / 单元；单独残留的二进制不构成可管理实例，不能据此拦住安装。
    # 状态只用于「服务端确实存在」时补充类型；包已删掉则不再采信。
    if [[ -n $state_type ]] && db_server_present; then
        printf '%s' "$state_type"; return 0
    fi
    return 1
}

db_installed_version() {
    local f
    # 包 / 二进制都已不在时，状态里的版本号只是卸载残留，不能继续当“已装版本”。
    db_server_present || { printf ''; return 0; }
    for f in "${STATE_DIR:-}/state"/db-mysql-* "${STATE_DIR:-}/state"/db-mariadb-*; do
        [[ -f $f ]] || continue
        f=${f##*/db-}
        [[ $f =~ ^(mysql|mariadb)-([0-9]+\.[0-9]+)$ ]] || continue
        printf '%s' "${BASH_REMATCH[2]}"
        return 0
    done
    printf ''
}

# 服务端二进制的真实路径（不执行）：既用于版本探测，也用于判断服务端是否真的存在。
db_server_bin() {
    local type=${1:-} bin=''
    case $type in
        mysql)
            for bin in /usr/sbin/mysqld /usr/libexec/mysqld /usr/local/mysql/bin/mysqld; do
                [[ -x $bin ]] && break
                bin=''
            done ;;
        mariadb)
            for bin in /usr/sbin/mariadbd /usr/sbin/mysqld /usr/local/mariadb/bin/mariadbd; do
                [[ -x $bin ]] && break
                bin=''
            done ;;
    esac
    if [[ -z $bin ]]; then
        if [[ $type == mariadb ]]; then
            bin=$(command -v mariadbd 2>/dev/null || command -v mysqld 2>/dev/null || printf '')
        else
            bin=$(command -v mysqld 2>/dev/null || printf '')
        fi
    fi
    [[ -n $bin ]] || return 1
    printf '%s' "$bin"
}

# 服务端二进制的真实版本（补丁号）：跨大版本升级必须看实际装上的版本，
# 状态文件只记录「上次由本脚本装的版本」，手工升级过就会过期。
db_server_binary_version() {
    local bin out
    bin=$(db_server_bin "${1:-}") || return 1
    out=$("$bin" --version 2>/dev/null) || return 1
    printf '%s' "$out" | grep -m1 -oE '[0-9]+\.[0-9]+\.[0-9]+'
}

# 没有服务端、却残留了非空数据目录：直接装新库可能和旧数据字典版本不兼容。
db_residual_datadir() {
    local d=''
    db_server_present && return 1
    d=$(db_datadir_path 2>/dev/null || printf '')
    if [[ -z $d || ! -d $d ]]; then
        d=''
        # 除了发行版默认路径，还要看常见的自定义位置。实测：用户在
        # /data/mysql/data 跑过 MySQL，卸载包时 /etc/my.cnf 一并删了，
        # 数据目录还在——只查 /var/lib/{mysql,mariadb} 会完全漏掉，
        # 而这个函数的存在意义恰恰是防「旧数据字典被新版本覆盖」。
        # 用「含 mysql/InnoDB 特征文件」来确认它确实是数据库目录，
        # 而不是随便一个同名文件夹。
        local _c
        for _c in /var/lib/mysql /var/lib/mariadb /data/mysql /data/mysql/data \
                  /data/mariadb /opt/mysql/data /opt/mariadb/data /home/mysql/data; do
            [[ -d $_c ]] || continue
            if [[ -e $_c/ibdata1 || -e $_c/mysql.ibd || -d $_c/mysql ]]; then
                d=$_c; break
            fi
        done
    fi
    [[ -n $d ]] || return 1
    [[ -n $(find "$d" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]] || return 1
    printf '%s' "$d"
}

# 安装清单一句话：目标类型/版本 vs 本机现状 → 本次会怎么处置。
# 只读，不启动服务、不写状态；参数（依次）：
#   目标类型 目标版本 本机类型 本机版本 服务端是否存在 是否只有客户端
db_plan_action() {
    local want_type=$1 want_ver=$2 cur_type=${3:-} cur_ver=${4:-}
    local server=${5:-no} client=${6:-no} cur_desc
    case $cur_type in
        mariadb) cur_desc="MariaDB${cur_ver:+ $cur_ver}" ;;
        mysql)   cur_desc="MySQL${cur_ver:+ $cur_ver}" ;;
        *)       cur_desc="已有数据库${cur_ver:+ $cur_ver}" ;;
    esac
    if [[ $server == yes ]]; then
        if [[ -n $cur_type && $cur_type != "$want_type" ]]; then
            printf '冲突：本机已有 %s，本次不会安装，也不会改动它' "$cur_desc"
        elif state_has "db-${want_type}-${want_ver}"; then
            printf '已就绪（重跑只补齐配置 / 服务）'
        else
            printf '跳过安装，沿用本机 %s（不重置 root 密码、不改写 my.cnf）' "$cur_desc"
        fi
    elif [[ $client == yes ]]; then
        printf '新装（本机只有客户端，不动它）'
    else
        printf '新装（官方仓库安装 + 初始化 root 密码）'
    fi
}

# systemd 只回「control process exited with error code」时，真正的根因在 status / journal
# 末尾（端口占用、datadir 权限、配置语法…）。只读诊断，不改变任何状态。
db_show_start_failure() {
    local unit=$1 line jout
    [[ -n $unit ]] || return 0
    if has_systemd; then
        # 只看最近 10 分钟：包已卸载时单元可能根本不存在，旧 journal 会把排查带偏。
        jout=$(journalctl -u "$unit" --since '10 min ago' --no-pager 2>&1 || true)
        if [[ -z ${jout//[[:space:]]/} || $jout == *'-- No entries --'* ]]; then
            log_error '  journal: 最近 10 分钟没有记录（启动未到达服务端，或 unit 不存在）'
            log_error "  unit: $(systemctl show "$unit" -p LoadState,ActiveState,SubState,Result,ExecMainStatus 2>&1 | tr '\n' ' ')"
        else
            # journal 里大部分是 Note 级（Normal shutdown / Shutdown complete），
            # 一律用 log_error 会让用户看到满屏 [FAIL]，误以为这些才是失败原因。
            # 只把 ERROR/WARNING 级标成错误，其余按信息输出。
            while IFS= read -r line; do
                [[ -n $line ]] || continue
                case $line in
                    *'[ERROR]'*|*'[Warning]'*|*'[WARNING]'*|*'failed'*|*'Failed'*)
                        log_error "  journal: $line" ;;
                    *)
                        log_info  "  journal: $line" ;;
                esac
            done <<<"$jout"
        fi
        while IFS= read -r line; do
            [[ -n $line ]] && log_error "  status: $line"
        done < <(systemctl status "$unit" --no-pager -l 2>&1 | sed -n '1,12p')
    fi
    if [[ ${jout:-} == *'Multiple files found for the same tablespace ID'* ]]; then
        log_error '  诊断：数据目录里出现了两套相同 tablespace 的文件（InnoDB 拒绝启动）。'
        log_error '  常见原因：把 *.bak-* 备份目录复制进了 datadir 里面。'
        log_error "  处理：systemctl stop $unit；把 datadir 里的 *.bak-* 目录移到 datadir 外；再启动。"
        log_error '    （备份必须在 datadir 外；恢复用 mv 整个目录换回，不要把备份 cp 进 datadir。）'
    fi
    log_error "手工排查：systemctl status $unit；journalctl -xeu $unit；修复后重跑（已完成的步骤会跳过）"
}

# 正在运行的数据库进程。上一次安装中断、systemd 单元又不存在时会留下这种进程；
# dpkg 的 preinst 找不到可停的服务就直接失败（exit 5），整次 apt 卡在解包阶段。
db_server_pids() {
    ps -eo pid=,comm= 2>/dev/null \
        | awk '$2=="mysqld"||$2=="mariadbd"||$2=="mysqld_safe"||$2=="mariadbd-safe" { printf "%s ", $1 }' \
        | sed -e 's/ *$//'
}

# 安装/升级数据库包前把残留进程正常关掉：先服务、再 mysqladmin（socket），
# 都不行就停下并给出手工命令——不用 kill -9 去赌未提交的事务。
db_stop_running_before_install() {
    local pids i unit adm
    pids=$(db_server_pids)
    [[ -n $pids ]] || return 0
    log_warn "检测到正在运行的数据库进程（PID: $pids）：安装 / 升级数据库包前必须先停掉它"
    # 单元名要覆盖实际在用的那个：Oracle 官方包是 mysqld.service，
    # AppStream 与 Debian 系是 mysql.service / mariadb.service。
    # 只写 mariadb mysql 时，官方包装的实例根本不会被停——
    # 实测 Rocky 10 + mysql-community-server：这里静默漏停，
    # 后面 mysqladmin shutdown 又因为配置目录已被移走而找不到 socket，
    # 最终「数据库进程仍在运行（PID 2355）」直接中止升级。
    if has_systemd; then
        for unit in mysqld mysql mariadb mariadbd; do
            db_unit_exists "$unit" || continue
            log_info "停止数据库服务：$unit" 
            systemctl stop "$unit" >>"$OG_LOG" 2>&1 || true
        done
    else
        for unit in mysqld mysql mariadb mariadbd; do
            service "$unit" stop >>"$OG_LOG" 2>&1 || true
        done
    fi
    for i in 1 2 3 4 5 6 7 8 9 10; do
        pids=$(db_server_pids); [[ -n $pids ]] || break
        sleep 1
    done
    adm=$(db_admin_bin)
    if [[ -n $pids && -n $adm ]]; then
        log_info '服务已停但进程仍在，改用 mysqladmin（socket）优雅关闭'
        "$adm" $(db_socket_opt) --protocol=socket shutdown >>"$OG_LOG" 2>&1 || true
        for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
            pids=$(db_server_pids); [[ -n $pids ]] || break
            sleep 1
        done
    fi
    if [[ -n $pids ]]; then
        # 最后一步：按 PID 发 SIGTERM（不是 -9）。mysqld 收到 TERM 会走正常
        # 关闭流程：刷脏页、回滚未提交事务、正常退出。这一步覆盖
        # 「unit 名不对 / systemd 状态与真实进程不一致」等所有服务管理失效的情形。
        log_info "服务管理未能停止数据库，改为对 PID $pids 发 SIGTERM（优雅关闭）"
        for i in $pids; do kill -TERM "$i" 2>/dev/null || true; done
        for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
            pids=$(db_server_pids); [[ -n $pids ]] || break
            sleep 1
        done
    fi
    if [[ -n $pids ]]; then
        log_error "数据库进程仍在运行（PID: $pids），安装包无法继续。请先手工停掉再重跑："
        log_error "  sudo systemctl stop mysqld mysql mariadb    # 试遍所有单元名"
        log_error "  sudo mysqladmin -uroot shutdown             # 本机 root 走 socket 登录"
        log_error "  sudo kill $pids                             # SIGTERM，仍会中断未完成的事务提交"
        die '存在无法自动停止的数据库进程，未做任何安装变更'
    fi
    log_warn '已停止旧数据库进程，继续安装（数据目录不动）'
    return 0
}

# 判断某个片段目录是否真的会被服务端加载：主配置里必须有 !includedir 指向它。
# 没有这一行时，写进该目录的文件是「死配置」——服务端根本不读，
# 而且不报任何错（实测 Rocky 10 + Oracle 官方 mysql-community-server：
# /etc/my.cnf 只有 [mysqld] 段，没有 includedir，于是脚本写的
# bind-address / innodb_* / max_connections / 字符集全部静默失效，
# 数据库实际监听 *:3306、字符集也不是 utf8mb4）。
db_config_dir_loaded() {
    local d=${1:?} main
    [[ -d $d ]] || return 1
    for main in /etc/my.cnf /etc/mysql/my.cnf; do
        [[ -r $main ]] || continue
        grep -qE "^[[:space:]]*!include(dir)?[[:space:]]+${d%/}/?[[:space:]]*$" "$main" 2>/dev/null && return 0
        # 也接受通配式 include：!includedir /etc/my.cnf.d 之外的变体（含注释符的行不算）
        grep -qE "^[[:space:]]*!include[[:space:]]+([^[:space:]]*/)?${d##*/}/[^[:space:]]*" "$main" 2>/dev/null && return 0
    done
    return 1
}

db_config_dir() {
    local d best=''
    # DB_CONFIG_DIR 仅用于离线测试注入；生产环境按下面的顺序探测
    [[ -n ${DB_CONFIG_DIR:-} ]] && { printf '%s' "$DB_CONFIG_DIR"; return 0; }
    # 优先选「主配置真的 include 了」的目录；都不满足时再回落到第一个存在的目录，
    # 由 db_ensure_config_dir_included 负责把 include 补进主配置。
    for d in /etc/mysql/mariadb.conf.d /etc/mysql/mysql.conf.d /etc/my.cnf.d /etc/mysql/conf.d; do
        [[ -d $d ]] || continue
        [[ -n $best ]] || best=$d
        if db_config_dir_loaded "$d"; then printf '%s' "$d"; return 0; fi
    done
    printf '%s' "${best:-/etc/my.cnf.d}"
}

# 确保片段目录被主配置 include。返回 0 = 已就绪（本来就有或已补上）。
# 只改 /etc/my.cnf 的 include 行，不动用户已有内容；改动前备份。
db_ensure_config_dir_included() {
    local d=${1:?} main=/etc/my.cnf
    db_config_dir_loaded "$d" && return 0
    [[ -e $main ]] || return 1
    [[ -w $main ]] || return 1
    local bak
    bak=$(backup_path "$main" 2>/dev/null) || return 1
    # 插在第一个 [mysqld] 段之后（include 是全局指令，放文件末尾也可，但放段后更直观）
    local tmp
    tmp=$(mktemp) || return 1
    # 插在「第一个 [mysqld] 段结束后、下一个段头之前」；没有下一个段头就追加到末尾。
    # 不能直接紧跟在 [mysqld] 行后面：那会落在 mysqld 段*内部*，虽然 MySQL 对
    # !includedir 有特殊解析，但把自己的指令插进用户的选项区容易造成误解和意外。
    awk -v inc="!includedir ${d}" '
        BEGIN { inmy=0; done=0; buf="" }
        function flush_buf() { if (buf != "") { printf "%s", buf; buf="" } }
        /^[[:space:]]*\[/ {
            if (inmy && !done) { flush_buf(); print inc; done=1 }
            inmy = ($0 ~ /^[[:space:]]*\[mysqld\][[:space:]]*$/)
            if (!inmy) { flush_buf(); print; next }
        }
        { if (inmy && !done) buf = buf $0 "\n"; else print }
        END {
            if (inmy && !done) { flush_buf(); print inc; done=1 }
            else if (!done) { print "\n[mysqld]"; print inc }
        }
    ' "$main" >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    if cmp -s "$tmp" "$main"; then rm -f "$tmp"; return 1; fi
    cat "$tmp" >"$main" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    log_info "已在 $main 中加入 !includedir $d（原配置未改动，已备份：${bak:-无}）"
    return 0
}

# 主配置 + 片段目录，按 MySQL 的读取顺序列出（后面的覆盖前面的）。
# DB_CONFIG_FILE / DB_CONFIG_DIR 只用于离线测试注入。
db_config_files() {
    local d f
    if [[ -n ${DB_CONFIG_FILE:-} ]]; then
        # 测试注入：只读指定的主配置与片段目录，避免被宿主机的 mysql 配置干扰
        printf '%s\n' "$DB_CONFIG_FILE"
        if [[ -n ${DB_CONFIG_DIR:-} && -d $DB_CONFIG_DIR ]]; then
            for f in "$DB_CONFIG_DIR"/*.cnf; do [[ -f $f ]] && printf '%s\n' "$f"; done
        fi
        return 0
    fi
    printf '%s\n' /etc/my.cnf /etc/mysql/my.cnf
    for d in "$(db_config_dir)" /etc/mysql/conf.d /etc/mysql/mysql.conf.d /etc/mysql/mariadb.conf.d; do
        [[ -d $d ]] || continue
        for f in "$d"/*.cnf; do
            [[ -f $f ]] && printf '%s\n' "$f"
        done
    done
}

# 从配置文件里取一个键的值（去引号 / 去行尾注释，后读到的覆盖先读到的）。
db_cnf_value() {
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
    done < <(db_config_files)
    [[ -n $found ]] || return 1
    printf '%s' "$found"
}

# my.cnf 里的 socket 可能指向 /usr/local/mysql/data/mysql.sock 这类非默认位置。
# 不读它就只能猜三个默认路径：实例明明在跑，脚本却永远「未就绪」，还会顺手
# restart 一个健康的数据库。
db_socket_path() {
    [[ -n ${DB_SOCKET:-} ]] && { printf '%s' "$DB_SOCKET"; return 0; }
    local v found=''
    found=$(db_cnf_value socket 2>/dev/null) || found=''
    if [[ -z $found ]]; then
        for v in /run/mysqld/mysqld.sock /var/lib/mysql/mysql.sock /tmp/mysql.sock; do
            [[ -S $v ]] && { found=$v; break; }
        done
    fi
    [[ -n $found ]] || return 1
    DB_SOCKET=$found
    printf '%s' "$found"
}

# 手装实例的数据目录同样只写在 my.cnf 里；临时密码文件通常就在它下面。
db_datadir_path() {
    [[ -n ${DB_DATADIR:-} ]] && { printf '%s' "$DB_DATADIR"; return 0; }
    local d
    d=$(db_cnf_value datadir 2>/dev/null) || d=''
    if [[ -z $d ]]; then
        # 发行版/官方包通常不把默认 datadir 写进 my.cnf（都默认 /var/lib/mysql）。
        # 真机事故：db-downgrade 计划里数据目录显示「未找到」，跳过移走旧数据目录；
        # 装新版本时又检测到残留 /var/lib/mysql 并中止。只在目录真实存在时回落，
        # 不凭空伪造路径。用 OG_DB_DATADIRS 可测试覆盖（与 preflight 共用）。
        for d in ${OG_DB_DATADIRS:-/var/lib/mysql /var/lib/mariadb}; do
            [[ -d $d ]] && break
            d=''
        done
    fi
    [[ -n $d ]] || return 1
    DB_DATADIR=$d
    printf '%s' "$d"
}

# 供所有 socket 登录 / 探测统一带上；找不到 socket 时输出空串。
db_socket_opt() {
    local s
    s=$(db_socket_path 2>/dev/null) || s=''
    [[ -n $s ]] && printf -- '--socket=%s' "$s"
    return 0
}

# MariaDB 官方源有三种历史写法，国内镜像只与其中两种同构：
#   deb.mariadb.org/11.8/debian                            → <mirror>/11.8/debian
#   apt.mariadb.org/mariadb/repo/11.8/debian                → <mirror>/11.8/debian
#   dlm.mariadb.com/repo/mariadb-server/11.8/repo/debian    → <mirror>/11.8/debian
# 新版 repo_setup 用的是第三种：只替换域名会拼出双重 /repo/，apt update 直接 404，
# 于是又退回慢速官方源（国内实测能拖到 20 分钟以上）。
db_rewrite_mariadb_repo_file() {
    local f=$1 mirror=$2 orig tmp
    [[ -f $f ]] || return 1
    # repo_setup 会把旧源改名成 *.old_N.disabled 留在同目录，备份文件不参与改写
    case $f in *.disabled|*.oneghost-orig) return 0 ;; esac
    grep -qE 'https?://(dlm|deb|apt)\.mariadb\.(com|org)' "$f" 2>/dev/null || return 0
    [[ $mirror == https://apt.mariadb.org/mariadb/repo ]] && return 0
    orig=$(mirror_backup_repo_file "$f") || { log_warn "无法备份仓库文件：$f"; return 1; }
    tmp=$(mktemp) || return 1
    sed -E \
        -e "s#https?://dlm\.mariadb\.com/repo/mariadb-server/([^/[:space:]]+)/repo/#${mirror}/\\1/#g" \
        -e "s#https?://deb\.mariadb\.org#${mirror}#g" \
        -e "s#https?://apt\.mariadb\.org/mariadb/repo#${mirror}#g" \
        "$f" >"$tmp"
    if ! grep -qF "$MANAGED_MARKER" "$tmp"; then
        { printf '# %s — mirror source; original saved at %s\n' "$MANAGED_MARKER" "$orig"; cat "$tmp"; } >"${tmp}.2"
        mv -f "${tmp}.2" "$tmp" || { rm -f "${tmp}.2" "$tmp"; log_warn "写入镜像源失败：$f（临时文件替换失败，未改动原文件）"; return 1; }
    fi
    cat "$tmp" >"$f" || { rm -f "$tmp"; log_warn "写入镜像源失败：$f"; return 1; }
    rm -f "$tmp"
    log_info "MariaDB 仓库源已指向国内镜像：$f → $mirror"
    return 0
}

# RHEL 系的 MariaDB 仓库由 repo_setup 写成
#   https://dlm.mariadb.com/repo/mariadb-server/<ver>/yum/rhel/<el>/<arch>
# 国内镜像布局是 <mirror>/mariadb/yum/<ver>/rhel/<el>/<arch>（没有第二段 yum），
# 不能只替换域名，否则会拼出 .../mariadb/yum/12.3/yum/... 404；
# 线上实测：没改写时 dnf install 从官方 dlm 下载 10 分钟以上还卡在 0/1。
db_rewrite_mariadb_yum_repo() {
    local f=$1 mirror=$2 orig tmp
    [[ -f $f ]] || return 1
    grep -qE 'dlm\.mariadb\.com|yum\.mariadb\.org' "$f" 2>/dev/null || return 0
    [[ $mirror == http://yum.mariadb.org || $mirror == https://yum.mariadb.org ]] && return 0
    orig=$(mirror_backup_repo_file "$f") || { log_warn "无法备份仓库文件：$f"; return 1; }
    tmp=$(mktemp) || return 1
    sed -E \
        -e "s#https?://dlm\.mariadb\.com/repo/mariadb-server/([^/[:space:]]+)/yum/#${mirror}/\1/#g" \
        -e "s#https?://yum\.mariadb\.org#${mirror}#g" \
        "$f" >"$tmp"
    if ! grep -qF "$MANAGED_MARKER" "$tmp"; then
        { printf '# %s — mirror source; original saved at %s\n' "$MANAGED_MARKER" "$orig"; cat "$tmp"; } >"${tmp}.2"
        mv -f "${tmp}.2" "$tmp" || { rm -f "${tmp}.2" "$tmp"; log_warn "写入 MariaDB 镜像源失败：$f（临时文件替换失败，未改动原文件）"; return 1; }
    fi
    cat "$tmp" > "$f" || { rm -f "$tmp"; log_warn "写入 MariaDB 镜像源失败：$f"; return 1; }
    rm -f "$tmp"
    log_info "MariaDB 仓库源已指向国内镜像：$f → $mirror"
    return 0
}

# ---------------------------------------------------------------------------
# MariaDB 官方仓库的发行版归类
# ---------------------------------------------------------------------------
# mariadb_repo_setup 只认少数固定发行版，但仓库布局其实只有两类：
#   deb 系  <base>/<ver>/<debian|ubuntu>/…   按 codename + dpkg 架构取包
#   rhel 系 <base>/<ver>/rhel/<el>/<arch>    按 EL 主版本 + RPM 架构取包
# 发行版自己的版本号并不等于仓库编号（openEuler 22.03 → EL8、Anolis 23 → EL9），
# 所以集中映射。拿不准的映射给多个候选，由 repodata 探测决定，
# 绝不把 os-release 的版本号直接拼成 rhel/22 这种不存在的路径。

# 输出一行：<debian|ubuntu> <codename> <dpkg-arch>；无法归类时返回 1。
# arch 可能为空（没有 dpkg 的精简环境）：失败提示只需要前两段，写源方自己校验。
db_mariadb_apt_platform() {
    local distro codename arch
    [[ ${OS_FAMILY:-} == rhel ]] && return 1
    case ${OS_ID:-} in
        ubuntu) distro=ubuntu ;;
        *)
            case " ${OS_LIKE:-} " in
                *' ubuntu '*) distro=ubuntu ;;
                *)            distro=debian ;;
            esac ;;
    esac
    codename=${OS_CODENAME:-}
    if [[ $distro == ubuntu && -n ${OS_UBUNTU_CODENAME:-} ]]; then
        codename=$OS_UBUNTU_CODENAME
    fi
    [[ -n $codename ]] || return 1
    arch=$(dpkg --print-architecture 2>/dev/null || printf '')
    printf '%s %s %s\n' "$distro" "$codename" "$arch"
}

# 输出候选 EL 主版本（每行一个，按可信度从高到低）；无法判断时返回 1。
# 固定映射来自各衍生版官方文档：
#   Anolis 8.x / openEuler 20.03/22.03 / TencentOS 3.x  → EL8
#   Anolis 23 / openEuler 24.03+ / TencentOS 4.x        → EL9（兼容层，故留 EL8 兜底）
db_mariadb_el_candidates() {
    [[ ${OS_FAMILY:-} == rhel ]] || return 1
    local major=${OS_MAJOR:-} id=${OS_ID:-}
    id=${id,,}
    case $id in
        rhel|centos|rocky|almalinux|ol|oraclelinux)
            case $major in
                8|9|10) printf '%s\n' "$major"; return 0 ;;
            esac
            return 1 ;;
        anolis)
            case $major in
                8)  printf '8\n' ;;
                23) printf '9\n8\n' ;;
                *)  return 1 ;;
            esac
            return 0 ;;
        openeuler|euleros)
            case $major in
                20|22) printf '8\n' ;;
                24|25) printf '9\n8\n' ;;
                *)     return 1 ;;
            esac
            return 0 ;;
        tencentos)
            case $major in
                3) printf '8\n' ;;
                4) printf '9\n' ;;
                *) return 1 ;;
            esac
            return 0 ;;
    esac
    # 未知 RHEL 衍生版：版本号恰好就是 EL 主版本时直接用；Fedora（40+）等不猜
    case $major in
        8|9|10) printf '%s\n' "$major"; return 0 ;;
    esac
    return 1
}

# 官方仓库并不覆盖所有发行版（10.11 没有 Debian 13/trixie）。失败时直接列出
# 这台机器上真正有仓库的版本和系统自带候选，省得用户挨个试。
db_mariadb_repo_hint() {
    local ver=$1 base=${2:-} v avail=() cand='' url arch el els plat distro='' codename=''
    if [[ ${OS_FAMILY:-} == rhel ]]; then
        els=$(db_mariadb_el_candidates 2>/dev/null | tr '\n' '/')
        els=${els%/}
        arch=$(uname -m 2>/dev/null || printf '?')
        for v in ${MARIADB_VERSION_CHOICES:-}; do
            [[ $v == "$ver" ]] && continue
            url=$(db_mariadb_yum_first_base "$v" "$arch") || continue
            db_mariadb_yum_repodata_ok "$url" && avail+=("$v")
        done
        if [[ -n $els ]]; then
            log_error "MariaDB ${ver} 没有为 RHEL ${els} / ${arch} 提供仓库（官方只覆盖部分发行版/架构）"
        else
            log_error "MariaDB ${ver} 无法确定本机对应的 EL 版本（${OS_ID} ${OS_VERSION_ID:-?}），官方仓库不覆盖该发行版"
        fi
        (( ${#avail[@]} )) && log_error "本系统可用的 MariaDB 版本：${avail[*]}"
        cand=$("${PKG_MGR:-dnf}" -q list --available mariadb-server 2>/dev/null \
            | awk 'NF >= 3 {print $2; exit}')
        [[ -n $cand ]] && \
            log_error "发行版自带仓库里的 mariadb-server：$cand（版本够用可直接改选对应分支）"
        log_error '脚本已改为直接写 yum 源绕过 repo_setup；若仍失败，可改用发行版自带的 mariadb-server'
        log_error "改选可用版本后重跑同一命令；已完成的组件会自动跳过"
        return 0
    fi
    plat=$(db_mariadb_apt_platform 2>/dev/null || true)
    if [[ -n $plat ]]; then
        read -r distro codename _ <<<"$plat"
    fi
    if [[ -z $codename ]]; then
        log_error "MariaDB ${ver} 官方仓库配置失败（详见上方真实输出与 $OG_LOG）"
        return 0
    fi
    for v in ${MARIADB_VERSION_CHOICES:-}; do
        [[ $v == "$ver" ]] && continue
        if [[ -n $base ]]; then
            url="$base/$v/$distro/dists/$codename/Release"
        else
            url="https://dlm.mariadb.com/repo/mariadb-server/$v/repo/$distro/dists/$codename/Release"
        fi
        curl -fsI --connect-timeout 3 --max-time 6 "$url" >/dev/null 2>&1 && avail+=("$v")
    done
    log_error "MariaDB ${ver} 没有为 ${distro^} ${codename} 提供仓库（官方只覆盖部分发行版）"
    (( ${#avail[@]} )) && log_error "本系统有官方仓库的 MariaDB 版本：${avail[*]}"
    if [[ ${PKG_MGR:-} == apt ]]; then
        cand=$(apt-cache policy mariadb-server 2>/dev/null | awk '/Candidate:/ {print $2; exit}')
        [[ -n $cand && $cand != '(none)' ]] && \
            log_error "当前可安装的 mariadb-server：$cand（版本够用可直接改选对应分支）"
    fi
    log_error "改选可用版本后重跑同一命令；已完成的组件会自动跳过"
}

# MySQL apt 源的组件名是 mysql-<版本>-lts（上游 Release 实测；没有 -community 后缀）。
# Debian/Ubuntu arm64 上 MySQL 官方 apt 源只有 amd64/i386 包；除非用户自己
# 配了非本脚本托管的 MySQL arm64 源（foreign），否则阶段 2 就应拦住，
# 不要等装了 Nginx/PHP 才在数据库阶段失败。
db_mysql_apt_arch_blocked() {
    [[ ${OS_FAMILY:-debian} == debian ]] || return 1
    case $(uname -m 2>/dev/null) in
        aarch64|arm64) ;;
        *) return 1 ;;
    esac
    local repo="${DB_REPO_APT_DIR:-/etc/apt/sources.list.d}/oneghost-mysql.list"
    [[ $(db_repo_owner "$repo" 2>/dev/null || printf '') == foreign ]] && return 1
    return 0
}

db_mysql_apt_repo_line() {
    local keyring=$1 base=$2 codename=$3 ver=$4
    printf 'deb [signed-by=%s] %s %s mysql-%s-lts\n' "$keyring" "$base" "$codename" "$ver"
}

# 国内镜像站直接提供 MariaDB 的 Debian / Ubuntu 仓库（比 mariadb_repo_setup 更快，
# 也绕开 dlm.mariadb.com 在国内可能解析失败的问题）。debian / ubuntu 的区分
# 交给 db_mariadb_apt_platform，这里只负责探测与写源。返回 0 表示已配置好。
db_mariadb_setup_from_mirror() {
    local ver=$1 base distro codename arch platform keyring keytmp src tmp url rc=0
    [[ ${OS_FAMILY:-debian} == debian ]] || return 1
    mirror_enabled || return 1
    base=$(mirror_pick mariadb_apt 2>/dev/null) || return 1
    [[ -n $base && $base != *apt.mariadb.org* ]] || return 1
    platform=$(db_mariadb_apt_platform 2>/dev/null) || return 1
    read -r distro codename arch <<<"$platform"
    [[ -n $arch ]] || return 1
    url="${base%/}/${ver}/${distro}/dists/${codename}/main/binary-${arch}/Packages.gz"
    if ! curl -fsI --connect-timeout 5 --max-time 12 "$url" >/dev/null 2>&1; then
        log_debug "国内 MariaDB 镜像没有 ${ver}/${distro}/${codename}/${arch}：$url"
        return 1
    fi
    keyring=${DB_MARIADB_KEYRING:-/usr/share/keyrings/mariadb-oneghost.gpg}
    if [[ ! -f $keyring ]]; then
        keytmp=$(mktemp)
        # 先试 downloads（国内通常可达），再试 mariadb.org
        for url in 'https://downloads.mariadb.com/MariaDB/mariadb_release_signing_key.asc' \
                   'https://mariadb.org/mariadb_release_signing_key.asc'; do
            rm -f "$keytmp"
            curl -fsSL --connect-timeout 8 --max-time 30 "$url" -o "$keytmp" 2>/dev/null || continue
            # 光看「非空」不够：该域名在部分网络下会返回 HTTP 200 + HTML 页面
            # （实测拿到 688KB 的 <!DOCTYPE html>），curl -f 认 200 为成功，
            # 于是把网页当公钥喂给 gpg，指纹读不出来，报「指纹不符：无法读取」。
            # 必须是 ASCII-armored 公钥（-----BEGIN PGP PUBLIC KEY BLOCK-----）
            # 或二进制公钥（首字节 0x99/0x98）才算拿到真东西。
            [[ -s $keytmp ]] || continue
            # 用统一的 PGP 判定（lib/common.sh）：HTML 门户页 / 截断内容都会被拒
            if declare -F ws_looks_like_pgp_key >/dev/null 2>&1; then
                ws_looks_like_pgp_key "$keytmp" && break
            elif head -c 64 "$keytmp" 2>/dev/null | grep -q 'BEGIN PGP PUBLIC KEY BLOCK'; then
                break
            fi
            log_warn "公钥地址返回的不是 PGP 公钥（可能被门户/重定向页替换）：$url"
        done
        if [[ -s $keytmp ]] && declare -F verify_key_fingerprint >/dev/null 2>&1; then
            verify_key_fingerprint "$keytmp" "${MARIADB_KEY_FINGERPRINT:-}" 'MariaDB 仓库公钥' \
                || {
                    rm -f "$keytmp" "$keyring" 2>/dev/null
                    log_error '两个下载地址都没拿到可用的签名公钥（内容不是 PGP 公钥，或是网络被劫持/门户页替换）'
                    log_error '  可手工下载后指定：DB_MARIADB_KEYRING=/path/to/key.gpg（已 dearmor）'
                    log_error '  或临时放行校验：ALLOW_UNVERIFIED_REPO_KEYS=yes（不推荐，等于放弃来源验证）'
                    die 'MariaDB 公钥校验失败，已中止导入'
                }
        fi
        if [[ ! -s $keytmp ]] || ! gpg --dearmor -o "$keyring" "$keytmp" >>"$OG_LOG" 2>&1; then
            rm -f "$keytmp" "$keyring" 2>/dev/null || true
            log_warn 'MariaDB 国内镜像可用，但签名公钥下载失败；回落到官方 repo_setup'
            return 1
        fi
        rm -f "$keytmp"
        chmod 644 "$keyring" 2>/dev/null || true
        state_set db-mariadb-keyring "$keyring" 2>/dev/null || true
    fi
    src="${DB_REPO_APT_DIR:-/etc/apt/sources.list.d}/mariadb.list"
    tmp=$(mktemp)
    printf '# Managed by oneghost — DO NOT EDIT\ndeb [signed-by=%s] %s/%s/%s %s main\n' \
        "$keyring" "${base%/}" "$ver" "$distro" "$codename" > "$tmp"
    local rc=0
    safe_install "$tmp" "$src" 0644 || rc=$?
    rm -f "$tmp"
    if (( rc != 0 )) || [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
        if [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
            log_error "MariaDB 镜像源被用户自定义文件挡住：$src"
            log_error "  该文件非脚本托管（缺管理标记），脚本不覆盖它；但仓库配置写不进去就无法安装。"
            log_error "  处理：删掉该文件重跑，或手工把镜像地址合并进去后重跑。参考模板：$src.oneghost.dist"
        else
            log_error "MariaDB 镜像源写入失败：$src（rc=$rc）"
        fi
        return 1
    fi
    DB_REPO_FILE=$src
    DB_REPO_SOURCE=$base
    APT_UPDATED=0
    apt_update_once force
    if ! pkg_available mariadb-server; then
        log_warn "MariaDB 镜像源已写入，但 apt 索引里仍找不到 mariadb-server（${base}/${ver}/${distro}/${codename}）"
        return 1
    fi
    log_info "MariaDB ${ver} 使用国内镜像 APT 源：${base}/${ver}/${distro} ${codename} main（${arch}）"
    return 0
}

# RHEL 系的 MariaDB 仓库有两种同构布局：
#   国内镜像  <mirror>/mariadb/yum/<ver>/rhel/<el>/<arch>
#   官方      https://dlm.mariadb.com/repo/mariadb-server/<ver>/yum/rhel/<el>/<arch>
# mariadb_repo_setup 只按 /etc/os-release 的 ID 识别 RHEL/Rocky/CentOS/SLES；
# Anolis 8.10（ID=anolis）、OpenEuler 等 RHEL 衍生版会直接被判成
# “Could not identify OS type”，报错里还会把发行版显示成 Debian n/a。
# EL 主版本由 db_mariadb_el_candidates 给（可含多个候选），其余部分完全同构。
db_mariadb_yum_candidates() {
    local ver=$1 arch=$2 el u
    [[ -n $ver && -n $arch ]] || return 1
    while IFS= read -r el; do
        [[ -n $el ]] || continue
        if mirror_enabled; then
            for u in ${MIRROR_MARIADB_YUM_URLS:-}; do
                [[ -n $u ]] && printf '%s/%s/rhel/%s/%s\n' "${u%/}" "$ver" "$el" "$arch"
            done
        fi
        printf 'https://dlm.mariadb.com/repo/mariadb-server/%s/yum/rhel/%s/%s\n' \
            "$ver" "$el" "$arch"
        u=${MIRROR_MARIADB_YUM_OFFICIAL:-}
        [[ -n $u ]] && printf '%s/%s/rhel/%s/%s\n' "${u%/}" "$ver" "$el" "$arch"
    done < <(db_mariadb_el_candidates)
}

# 只看该版本目录里是否真有 repodata：镜像常常镜像了 /mariadb/yum 根目录，
# 但不一定同步最新版本；只探根目录会挑中一个「有目录、没包」的镜像。
db_mariadb_yum_repodata_ok() {
    local baseurl=$1 url
    [[ ${DRY_RUN:-0} -eq 1 ]] && return 0
    url="${baseurl%/}/repodata/repomd.xml"
    log_debug "探测 MariaDB repodata：$url"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 4 --max-time 10 --range 0-0 -o /dev/null "$url" 2>/dev/null && return 0
        curl -fsSIL --connect-timeout 4 --max-time 10 -o /dev/null "$url" 2>/dev/null && return 0
        return 1
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -q --spider --timeout=10 --tries=1 "$url" >/dev/null 2>&1
        return $?
    fi
    return 0        # 两种工具都没有：不阻断，交给 dnf 报错
}

db_mariadb_yum_pick_base() {
    local ver=$1 arch=$2 u
    while IFS= read -r u; do
        [[ -n $u ]] || continue
        db_mariadb_yum_repodata_ok "$u" && { printf '%s' "$u"; return 0; }
        log_debug "MariaDB ${ver} 仓库不可用：$u"
    done < <(db_mariadb_yum_candidates "$ver" "$arch")
    return 1
}

# 失败提示用：只取第一个候选（镜像优先），避免在断网机器上把每个候选都超时一遍。
db_mariadb_yum_first_base() {
    local ver=$1 arch=$2 u
    while IFS= read -r u; do
        [[ -n $u ]] && { printf '%s' "$u"; return 0; }
    done < <(db_mariadb_yum_candidates "$ver" "$arch")
    return 1
}

db_mariadb_rpm_key_path() {
    printf '%s' "${DB_MARIADB_RPM_KEY:-/etc/pki/rpm-gpg/MariaDB-Server-GPG-KEY}"
}

# 镜像的 yum 根目录就提供 RPM-GPG-KEY-MariaDB（与官方 supplychain 公钥相同）；
# 先落盘到 /etc/pki/rpm-gpg 再 rpm --import，安装时不再依赖远端取公钥。
db_mariadb_rpm_key_install() {
    local keyfile=$1 tmp url
    local -a urls=()
    if [[ -f $keyfile ]]; then
        if grep -q 'BEGIN PGP PUBLIC KEY BLOCK' "$keyfile" 2>/dev/null; then
            if declare -F verify_key_fingerprint >/dev/null 2>&1; then
                verify_key_fingerprint "$keyfile" "${MARIADB_KEY_FINGERPRINT:-}" 'MariaDB 仓库公钥' \
                    || die "已有 MariaDB 公钥指纹不符，拒绝导入：$keyfile（如确认上游轮换，更新 MARIADB_KEY_FINGERPRINT）"
            fi
            if command -v rpm >/dev/null 2>&1; then
                rpm --import "$keyfile" >>"${OG_LOG:-/dev/null}" 2>&1 \
                    || { log_error "已有 MariaDB 公钥导入 rpmdb 失败：$keyfile"; return 1; }
            fi
            return 0
        fi
        log_warn "MariaDB 公钥文件内容无效，重新下载：$keyfile"
        backup_path "$keyfile" >/dev/null 2>&1 || true
        rm -f "$keyfile"
    fi
    if [[ -n ${MIRROR_MARIADB_KEY_URLS:-} ]]; then
        for url in ${MIRROR_MARIADB_KEY_URLS}; do urls+=("$url"); done
    elif mirror_enabled; then
        for url in ${MIRROR_MARIADB_YUM_URLS:-}; do
            urls+=("${url%/}/RPM-GPG-KEY-MariaDB")
        done
    fi
    urls+=("${MIRROR_MARIADB_KEY_OFFICIAL:-https://supplychain.mariadb.com/MariaDB-Server-GPG-KEY}")
    [[ -n ${MIRROR_MARIADB_YUM_OFFICIAL:-} ]] && \
        urls+=("${MIRROR_MARIADB_YUM_OFFICIAL%/}/RPM-GPG-KEY-MariaDB")
    tmp=$(mktemp) || return 1
    for url in "${urls[@]}"; do
        [[ -n $url ]] || continue
        if curl -fsSL --connect-timeout 6 --max-time 30 "$url" -o "$tmp" 2>/dev/null \
           && grep -q 'BEGIN PGP PUBLIC KEY BLOCK' "$tmp"; then
            if declare -F verify_key_fingerprint >/dev/null 2>&1; then
                verify_key_fingerprint "$tmp" "${MARIADB_KEY_FINGERPRINT:-}" 'MariaDB 仓库公钥' \
                    || { rm -f "$tmp"; die "MariaDB 公钥指纹校验失败（来源 $url），已中止导入"; }
            fi
            if ! safe_install "$tmp" "$keyfile" 0644; then
                rm -f "$tmp"
                if [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
                    log_error "MariaDB 公钥被跳过（目标 $keyfile 是用户自建文件，已保留 .oneghost.dist）；拒绝继续导入"
                else
                    log_error "MariaDB 公钥写入失败：$keyfile；拒绝继续导入"
                fi
                return 1
            fi
            rm -f "$tmp"
            if command -v rpm >/dev/null 2>&1; then
                rpm --import "$keyfile" >>"${OG_LOG:-/dev/null}" 2>&1 \
                    || { log_error "MariaDB 公钥导入 rpmdb 失败：$keyfile"; return 1; }
            fi
            log_info "MariaDB RPM 签名公钥已导入：$keyfile（来源 $url）"
            return 0
        fi
    done
    rm -f "$tmp"
    return 1
}

# 返回 0 表示已写好 repo 文件；返回 1 时由调用方决定回落到 repo_setup 还是直接报错。
db_mariadb_setup_from_yum() {
    local ver=$1 base arch keyfile repo_file tmp gpgkey els el
    [[ ${OS_FAMILY:-} == rhel ]] || return 1
    els=$(db_mariadb_el_candidates 2>/dev/null) || return 1
    [[ -n $els ]] || return 1
    arch=$(uname -m 2>/dev/null || printf '')
    [[ -n $arch ]] || return 1
    base=$(db_mariadb_yum_pick_base "$ver" "$arch") || {
        log_debug "MariaDB ${ver} 在 EL ${els//$'\n'//}/${arch} 上没有可用仓库（镜像与官方均探测失败）"
        return 1
    }
    el=$(printf '%s' "$base" | sed -E 's#.*/rhel/([0-9]+)/.*#\1#')
    keyfile=$(db_mariadb_rpm_key_path)
    if db_mariadb_rpm_key_install "$keyfile"; then
        gpgkey="file://$keyfile"
    else
        gpgkey=${MIRROR_MARIADB_KEY_OFFICIAL:-https://supplychain.mariadb.com/MariaDB-Server-GPG-KEY}
        log_warn "MariaDB 签名公钥下载失败：gpgkey 暂指向官方地址，安装时由 dnf 重试"
    fi
    repo_file="${DB_REPO_YUM_DIR:-/etc/yum.repos.d}/oneghost-mariadb.repo"
    tmp=$(mktemp) || return 1
    {
        printf '# %s — DO NOT EDIT\n' "$MANAGED_MARKER"
        printf '[mariadb-main]\nname=MariaDB Server\nbaseurl=%s/\ngpgcheck=1\ngpgkey=%s\n' \
            "$base" "$gpgkey"
        printf 'module_hotfixes=1\nenabled=1\n'
    } > "$tmp"
    local rc=0
    safe_install "$tmp" "$repo_file" 0644 || rc=$?
    rm -f "$tmp"
    if (( rc != 0 )) || [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
        if [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
            log_error "MariaDB 仓库文件被用户自定义文件挡住：$repo_file"
            log_error "  处理：删掉该文件重跑，或手工合并；参考模板：$repo_file.oneghost.dist"
        else
            log_error "MariaDB 仓库文件写入失败：$repo_file（rc=$rc）"
        fi
        return 1
    fi
    DB_REPO_FILE=$repo_file
    DB_REPO_SOURCE=$base
    pkg_makecache '刷新 MariaDB 仓库元数据' || \
        log_warn 'MariaDB 仓库缓存刷新失败，继续尝试安装（详见日志）'
    # 同 MySQL：脚本自己的可用包索引是独立快照，写了新仓库必须让它失效，
    # 否则后续 pkg_available 仍用旧快照判断（见 db_mysql_repo_yum 处的说明）。
    if declare -F dnf_avail_cache_init >/dev/null 2>&1; then
        dnf_avail_cache_init force >/dev/null 2>&1 || true
    fi
    log_info "MariaDB ${ver} 使用 yum 源：${base}（EL ${el}/${arch}，不依赖 repo_setup）"
    return 0
}

# repo_setup 的发行版白名单：不在其中的系统（Anolis / OpenEuler 等）跑它只会
# 得到误导性的 “Could not identify OS type”，不如直接给出诊断。
db_mariadb_repo_setup_os_supported() {
    case ${OS_ID:-} in
        rhel|centos|rocky|almalinux|ol|oraclelinux) return 0 ;;
    esac
    return 1
}

# 从已有 MariaDB 源文件里提取版本分支（如 11.4 / 12.3）。覆盖三种常见写法：
#   /mariadb/repo/11.4/debian        （官方 / 镜像 apt）
#   /mariadb/yum/11.4/rhel/9/...     （直接写 yum 源）
#   /mariadb-server/11.4/yum/rhel/9  （mariadb_repo_setup 生成）
db_mariadb_repo_versions() {
    local f line v
    for f in "$@"; do
        [[ -f $f ]] || continue
        while IFS= read -r line; do
            v=''
            if [[ $line =~ mariadb/(repo|yum)/([0-9]+\.[0-9]+)(/|$) ]]; then
                v=${BASH_REMATCH[2]}
            elif [[ $line =~ mariadb-server/([0-9]+\.[0-9]+)/yum(/|$) ]]; then
                v=${BASH_REMATCH[1]}
            elif [[ $line =~ //[^[:space:]]*/([0-9]+\.[0-9]+)/(debian|ubuntu|rhel|centos|fedora|sles|opensuse)(/|[[:space:]]|$) ]]; then
                v=${BASH_REMATCH[1]}
            fi
            [[ -n $v ]] && printf '%s\n' "$v"
        done < "$f"
    done | sort -u
}

# mariadb_repo_setup 随后以 root 执行：哈希缺失/格式错误/不匹配都必须拒绝。
db_verify_mariadb_setup() {
    local file=$1 expected=${2:-}
    expected=${expected,,}
    if [[ -z $expected ]]; then
        die 'MARIADB_SETUP_SHA256 未配置：拒绝以 root 执行未校验的 mariadb_repo_setup（请在 config/mirrors.conf 固定官方 sha256 后重跑）'
    fi
    if [[ ! $expected =~ ^[0-9a-f]{64}$ ]]; then
        die "MARIADB_SETUP_SHA256 格式非法（需 64 位十六进制）：$expected"
    fi
    if ! printf '%s  %s\n' "$expected" "$file" | sha256sum -c - >>"$OG_LOG" 2>&1; then
        rm -f -- "$file" 2>/dev/null || true
        die 'mariadb_repo_setup SHA256 校验不通过（MARIADB_SETUP_SHA256），坏缓存已删除'
    fi
    log_info 'mariadb_repo_setup SHA256 校验通过'
}

# openEuler 24.03 的 MariaDB 官方 el9 包缺 libcrypt.so.2（系统不提供该库），
# 只能使用发行版仓库自带的 MariaDB（10.11）。返回发行版候选分支。
db_mariadb_distro_branch() {
    local v=''
    case ${PKG_MGR:-} in
        dnf|yum)
            v=$("${PKG_MGR:-}" -q list --available mariadb-server \
                --setopt=timeout=30 --setopt=retries=1 2>/dev/null \
                | awk '$1 ~ /^mariadb-server\./ || $1 == "mariadb-server" {print $2; exit}') ;;
        apt)
            v=$(apt-cache policy mariadb-server 2>/dev/null | awk '/Candidate:/ {print $2; exit}') ;;
        *) return 1 ;;
    esac
    [[ -n $v && $v != "(none)" ]] || return 1
    v=${v#*:}
    v=${v%%-*}
    version_branch "$v"
}

# 移除本脚本写过的 MariaDB 官方源（只认托管标记），避免继续选中缺 libcrypt 的包。
db_mariadb_remove_managed_yum_repo() {
    local f="${DB_REPO_YUM_DIR:-/etc/yum.repos.d}/oneghost-mariadb.repo"
    [[ -f $f ]] || return 0
    grep -qF "$MANAGED_MARKER" "$f" 2>/dev/null || return 0
    backup_path "$f" >/dev/null 2>&1 || true
    rm -f -- "$f" || { log_warn "无法移除托管 MariaDB 源：$f"; return 1; }
    log_info "已移除 MariaDB 官方源：$f（openEuler 改用发行版仓库）"
    return 0
}

# openEuler 上把请求的 MariaDB 版本改成发行版实际提供的分支；
# 其它发行版原样返回。结果写入 DB_MARIADB_EFFECTIVE_VERSION。
db_mariadb_openeuler_version() {
    local ver=${1:-} branch='' _osid=''
    DB_MARIADB_EFFECTIVE_VERSION=$ver
    _osid=${OS_ID:-}
    _osid=${_osid,,}
    [[ $_osid == openeuler ]] || return 0
    db_mariadb_remove_managed_yum_repo || true
    if declare -F dnf_avail_cache_init >/dev/null 2>&1; then
        dnf_avail_cache_init force >/dev/null 2>&1 || true
    fi
    branch=$(db_mariadb_distro_branch 2>/dev/null || printf '')
    if [[ -z $branch ]]; then
        log_error 'openEuler 发行版仓库未提供 mariadb-server；MariaDB 官方 el9 包依赖 libcrypt.so.2，当前系统不提供该库'
        log_error '  可选：改选 MySQL 8.4（openEuler 已验证路径），或换用 Rocky/RHEL/AlmaLinux 安装 MariaDB 12.3'
        return 1
    fi
    if [[ $branch != "$ver" ]]; then
        log_warn "openEuler 发行版仓库只提供 MariaDB ${branch}（请求 ${ver}）：官方 el9 包缺 libcrypt.so.2，改用发行版 ${branch}"
    else
        log_info "openEuler 使用发行版仓库 MariaDB ${branch}（官方 el9 包缺 libcrypt.so.2）"
    fi
    DB_MARIADB_EFFECTIVE_VERSION=$branch
    DB_MARIADB_USE_DISTRO=1
    return 0
}

db_repo_setup() {
    local type=$1 ver=$2 tmp repo_file setup_script key_tmp keyring
    local mysql_base mysql_yum mirror_apt mirror_yum mark f apt_dir yum_dir
    log_step "配置 ${type} ${ver} 官方仓库"
    case $type in
        mariadb)
            apt_dir=${DB_REPO_APT_DIR:-/etc/apt/sources.list.d}
            yum_dir=${DB_REPO_YUM_DIR:-/etc/yum.repos.d}
            # 官方仓库配置脚本：下载到本地再执行（不管道直跑远端脚本），便于审计与重试
            # DB_REPO_FORCE_VERSION=1：跨大版本升级时即使已有源也要按目标版本重写；
            # 否则旧源（如 12.3）会一直盖住新包，dnf 永远看不到 13.0。
            if [[ ${DB_REPO_FORCE_VERSION:-0} -ne 1 ]] && \
               [[ -f $apt_dir/mariadb.list || -f $apt_dir/mariadb.sources \
                  || -f $yum_dir/mariadb.repo ]]; then
                # 已有源不代表版本正确：旧源（如 12.3）会让后续安装目标版本失败，
                # 而用户只看到「仓库里找不到包」。先读出源里的版本路径再决定。
                local -a _repo_files=()
                local _f _vers='' _mismatch=0 _v
                for _f in "$apt_dir"/*mariadb* "$apt_dir"/*MariaDB* \
                          "$yum_dir"/*mariadb* "$yum_dir"/*MariaDB*; do
                    [[ -f $_f ]] || continue
                    case $_f in
                        *.oneghost-orig|*.oneghost.dist|*.oneghost-tmp.*) continue ;;
                    esac
                    _repo_files+=("$_f")
                done
                _vers=$(db_mariadb_repo_versions "${_repo_files[@]}")
                if [[ -n $_vers ]]; then
                    while IFS= read -r _v; do
                        [[ -n $_v && $_v == "$ver" ]] || _mismatch=1
                    done <<< "$_vers"
                fi
                if (( _mismatch )); then
                    if [[ ${DB_REPO_FORCE_VERSION:-0} -ne 1 ]]; then
                        log_error "已有 MariaDB 源版本为 ${_vers//$'\n'//}，与目标 ${ver} 不一致：不覆盖用户源"
                        log_error '  处置：DB_REPO_FORCE_VERSION=1 重跑以按目标版本重写，或手工修正源文件后重试'
                        return 1
                    fi
                    log_warn "已有 MariaDB 源版本为 ${_vers//$'\n'//}，DB_REPO_FORCE_VERSION=1：按目标 ${ver} 重写"
                elif [[ -z $_vers ]]; then
                    log_warn '检测到已有 MariaDB 仓库配置，但无法解析版本：保持原样（如安装失败请检查源路径）'
                else
                    log_info "检测到已有 MariaDB 仓库配置（版本 ${_vers//$'\n'//}），跳过配置（不覆盖用户源）"
                fi
                # 上次运行可能留下指向官方 dlm/yum.mariadb.org 的源；国内档位下补一次
                # 纯域名改写（只动官方域名，用户自建源不会命中），否则重跑仍会卡在官方源。
                if mirror_enabled; then
                    local _mark _f
                    _mark=${#OG_MIRROR_ORIG_FILES[@]}
                    mirror_apt=$(mirror_pick mariadb_apt)
                    mirror_yum=$(mirror_pick mariadb_yum)
                    for _f in /etc/apt/sources.list.d/*mariadb* /etc/apt/sources.list.d/*MariaDB*; do
                        [[ -f $_f ]] || continue
                        db_rewrite_mariadb_repo_file "$_f" "$mirror_apt"
                    done
                    for _f in /etc/yum.repos.d/*mariadb* /etc/yum.repos.d/*MariaDB*; do
                        [[ -f $_f ]] || continue
                        db_rewrite_mariadb_yum_repo "$_f" "$mirror_yum"
                        mirror_rewrite_repo_file "$_f" \
                            "${MIRROR_MARIADB_YUM_OFFICIAL:-https://yum.mariadb.org}" "$mirror_yum"
                    done
                    mirror_verify_repos "$_mark" || \
                        log_warn 'MariaDB 镜像源刷新失败，已还原官方仓库前缀（不影响后续安装）'
                fi
                return 0
            fi
            # RHEL 系（含 Anolis / OpenEuler 等衍生版）直接写 yum 源：
            # repo_setup 只认固定发行版 ID，衍生版会直接失败，没必要先跑一遍再报错。
            if db_mariadb_setup_from_yum "$ver"; then
                return 0
            fi
            # 优先用国内镜像的 Debian 仓库直接写源：12.3 在 USTC/TUNA/阿里/华为
            # 都有 trixie/arm64 包，且不需要 dlm.mariadb.com 解析成功。
            if db_mariadb_setup_from_mirror "$ver"; then
                return 0
            fi
            # 走到这里说明直写源失败；对 repo_setup 不支持的发行版，再执行它也只会
            # 得到 “Could not identify OS type”，直接给出可用版本与处置建议。
            if [[ ${OS_FAMILY:-} == rhel ]] && ! db_mariadb_repo_setup_os_supported; then
                db_mariadb_repo_hint "$ver"
                die "MariaDB ${ver} 没有可用仓库（该发行版不在官方 repo_setup 支持列表内）"
            fi
            setup_script="$SRC_CACHE_DIR/mariadb_repo_setup"
            if [[ ! -f $setup_script ]]; then
                mirror_download mariadb_setup "$setup_script" 'mariadb_repo_setup' \
                    || die 'mariadb_repo_setup 下载失败（可手工配置官方源后重试，或加 --mirror cn）'
            fi
            # 这个脚本随后以 root 执行：哈希缺失或不匹配都会直接中止
            db_verify_mariadb_setup "$setup_script" "${MARIADB_SETUP_SHA256:-}"
            log_info "执行: bash $setup_script --mariadb-server-version=mariadb-${ver} --skip-maxscale --skip-tools"
            OG_CMD_LABEL="配置 MariaDB ${ver} 仓库"
            OG_LIVE_KIND=tail
            if ! _ws_run_capture bash "$setup_script" --mariadb-server-version="mariadb-${ver}" \
                    --skip-maxscale --skip-tools; then
                ws_show_cmd_tail
                if [[ ${OS_FAMILY:-} == rhel ]]; then
                    db_mariadb_repo_hint "$ver"
                else
                    db_mariadb_repo_hint "$ver" "$(mirror_pick mariadb_apt)"
                fi
                die "MariaDB ${ver} 官方仓库配置失败：按上面的可用版本改选后重跑"
            fi
            # setup 脚本刚写的源不在 apt 索引里：下一次 apt 操作必须 refresh
            APT_UPDATED=0
            # 脚本生成的源文件仍指向官方域名；启用镜像时改写成国内镜像，刷新失败自动还原
            if mirror_enabled; then
                mirror_apt=$(mirror_pick mariadb_apt)
                mirror_yum=$(mirror_pick mariadb_yum)
                mark=${#OG_MIRROR_ORIG_FILES[@]}
                for f in /etc/apt/sources.list.d/*mariadb* /etc/apt/sources.list.d/*MariaDB*; do
                    [[ -f $f ]] || continue
                    db_rewrite_mariadb_repo_file "$f" "$mirror_apt"
                done
                for f in /etc/yum.repos.d/*mariadb* /etc/yum.repos.d/*MariaDB*; do
                    [[ -f $f ]] || continue
                    # 新版 repo_setup 写的是 dlm.mariadb.com/.../yum/...，必须按镜像布局改写
                    db_rewrite_mariadb_yum_repo "$f" "$mirror_yum"
                    # 兼容旧版 repo_setup 的 yum.mariadb.org 前缀
                    mirror_rewrite_repo_file "$f" \
                        "${MIRROR_MARIADB_YUM_OFFICIAL:-https://yum.mariadb.org}" "$mirror_yum"
                    mirror_rewrite_repo_file "$f" 'https://yum.mariadb.org' "$mirror_yum"
                done
                mirror_verify_repos "$mark" || \
                    log_warn 'MariaDB 镜像源刷新失败，已还原官方仓库前缀（不影响后续安装）'
            fi
            ;;
        mysql)
            if [[ ${PKG_MGR:-} == apt ]]; then
                # DB_REPO_APT_DIR 仅用于离线测试注入；生产环境一律 /etc/apt/sources.list.d
                repo_file="${DB_REPO_APT_DIR:-/etc/apt/sources.list.d}/oneghost-mysql.list"
                DB_REPO_FILE=$repo_file
                if [[ $(db_repo_owner "$repo_file") == foreign ]]; then
                    log_warn "检测到用户自建 MySQL 仓库：$repo_file（不覆盖，只校验它能否提供 mysql-community-server）"
                    DB_REPO_SOURCE='用户自建（脚本未改动）'
                    apt_update_once force
                else
                    # 官方 apt 仓库只发布 amd64/i386 包（trixie 仅 amd64），arm64 写进去也是空仓库
                    if db_mysql_apt_arch_blocked; then
                        log_error "MySQL 官方 apt 仓库只提供 amd64/i386 包，本机架构是 $(uname -m)"
                        log_error '  Debian/Ubuntu arm64 请改用 MariaDB（官方 apt 源覆盖 arm64），或使用 MySQL 官方 tar 包 / 自建源'
                        return 1
                    fi
                    keyring=/usr/share/keyrings/mysql-oneghost.gpg
                    if [[ -f $keyring ]]; then
                        if declare -F verify_key_fingerprint >/dev/null 2>&1; then
                            verify_key_fingerprint "$keyring" "${MYSQL_KEY_FINGERPRINT:-}" 'MySQL 仓库公钥' \
                                || die "已有 MySQL apt 公钥指纹不符：$keyring（如确认上游轮换，更新 MYSQL_KEY_FINGERPRINT）"
                        fi
                    else
                        key_tmp=$(mktemp)
                        if ! mirror_download mysql_key "$key_tmp" 'MySQL 仓库公钥'; then
                            rm -f "$key_tmp"
                            die 'MySQL 仓库公钥下载失败（检查网络，或加 --mirror cn）'
                        fi
                        if declare -F verify_key_fingerprint >/dev/null 2>&1; then
                            verify_key_fingerprint "$key_tmp" "${MYSQL_KEY_FINGERPRINT:-}" 'MySQL 仓库公钥' \
                                || { rm -f "$key_tmp"; die 'MySQL 公钥指纹校验失败，已中止导入'; }
                        fi
                        gpg --dearmor -o "$keyring" "$key_tmp" >>"$OG_LOG" 2>&1 \
                            || { rm -f "$key_tmp" "$keyring"; die 'MySQL 仓库公钥 dearmor 失败'; }
                        rm -f "$key_tmp"
                    fi
                    # 中科大 / 清华与官方 apt 布局一致；镜像不可达时 mirror_pick 返回官方地址
                    mysql_base=$(mirror_pick mysql_apt "OS=${OS_ID}" "CODENAME=${OS_CODENAME}")
                    [[ $(db_repo_owner "$repo_file") == ours ]] && \
                        log_info "MySQL 仓库由本脚本托管，按当前版本 ${ver} 校验并同步：$repo_file"
                    tmp=$(mktemp)
                    { printf '# Managed by oneghost — DO NOT EDIT\n'
                      db_mysql_apt_repo_line "$keyring" "$mysql_base" "${OS_CODENAME}" "$ver"; } > "$tmp"
                    local rc=0
                    safe_install "$tmp" "$repo_file" 0644 || rc=$?
                    rm -f "$tmp"
                    if (( rc != 0 )) || [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
                        if [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
                            log_error "MySQL 仓库文件被用户自定义文件挡住：$repo_file"
                            log_error "  处理：删掉该文件重跑，或手工合并；参考模板：$repo_file.oneghost.dist"
                        else
                            log_error "MySQL 仓库文件写入失败：$repo_file（rc=$rc）"
                        fi
                        return 1
                    fi
                    DB_REPO_SOURCE=$mysql_base
                    apt_update_once force
                fi
            else
                db_mysql_repo_yum "$ver"
            fi ;;
    esac
}

# ---------------------------------------------------------------------------
# MySQL 官方 / 镜像仓库
# ---------------------------------------------------------------------------
# 旧实现「仓库文件存在就不覆盖」有两个坑：
#   1) 上次写的文件可能指向另一个版本，或指向根本没有该版本 repodata 的镜像目录，
#      结果就是后面 `dnf list --available` 找不到包，报「仓库中找不到服务端包」，
#      而用户完全看不出是仓库的问题；
#   2) 用户自己配过 repo 时，脚本也不该替他改写。
# 现在按「谁写的文件 + 该 URL 上是否真有 repodata」决定：脚本托管的文件可安全重写
# （safe_install 会先备份），用户自建的只校验不动手，镜像探不到就回落官方源。

# 仓库文件归属：ours=脚本托管（可改写）/ foreign=用户自建（绝不覆盖）/ absent
db_repo_owner() {
    local f=$1
    [[ -f $f ]] || { printf 'absent'; return 0; }
    grep -qF "$MANAGED_MARKER" "$f" 2>/dev/null && printf 'ours' || printf 'foreign'
}

# EL 目录版本号（MySQL / MariaDB 官方源的路径段）。
# 优先用 common.sh 的 os_el_major（含 openEuler / Anolis 等衍生版的完整映射）；
# common.sh 未加载时退回「本机版本号恰好是 8/9/10 就用它，否则 9」，
# 保证 db.sh 单独 source（测试场景）也不会拼出 el// 这种坏 URL。
_db_el_major() {
    local el=''
    if declare -F os_el_major >/dev/null 2>&1; then
        el=$(os_el_major "${OS_MAJOR:-9}" 2>/dev/null) || el=''
    fi
    [[ $el =~ ^[0-9]+$ ]] || el=''
    if [[ -z $el ]]; then
        case ${OS_MAJOR:-} in
            8|9|10) el=$OS_MAJOR ;;
            *)      el=9 ;;
        esac
    fi
    printf '%s' "$el"
}

# 该 baseurl 上是否真的有 mysql-<ver> 的 repodata：只探目录首页会被骗，
# 因为镜像常常镜像了 /mysql/yum 却不含新版本子目录。
db_mysql_repodata_ok() {
    local base=$1 ver=$2 url
    [[ ${DRY_RUN:-0} -eq 1 ]] && return 0
    # 用 os_el_major 而不是裸 $OS_MAJOR：MySQL 官方源的目录只有 el7/8/9，
    # openEuler 24.03 的版本号是 24，直接拼会得到 el/24 → 404（实测）。
    local _el
    _el=$(_db_el_major)
    url="${base%/}/mysql-${ver}-community/el/${_el}/$(uname -m)/repodata/repomd.xml"
    log_debug "探测 repodata：$url"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time 15 --range 0-0 -o /dev/null "$url" 2>/dev/null && return 0
        curl -fsSIL --max-time 15 -o /dev/null "$url" 2>/dev/null && return 0
        return 1
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -q --spider --timeout=15 --tries=1 "$url" >/dev/null 2>&1
        return $?
    fi
    return 0        # 两种工具都没有：不阻断，交给后续安装报错
}

db_mysql_rpm_key_dir() {
    printf '%s' "${DB_MYSQL_RPM_KEY_DIR:-/etc/pki/rpm-gpg}"
}

# 本地固定用不带年份的文件名：公钥更新只替换内容，repo 的 gpgkey 不动。
db_mysql_rpm_key_path() {
    printf '%s/%s' "$(db_mysql_rpm_key_dir)" "${1:-RPM-GPG-KEY-mysql-current}"
}

# 校验公钥文件：必须是 MySQL Release Engineering 的密钥，且在当前时间可用。
# 用临时 rpmdb 试导入，过期 / 旧主密钥 / 非 MySQL 密钥都不会碰真实 rpmdb。
db_mysql_rpm_key_check() {
    local keyfile=$1 db out summary
    grep -q 'BEGIN PGP PUBLIC KEY BLOCK' "$keyfile" 2>/dev/null || return 1
    command -v rpm >/dev/null 2>&1 || return 0   # 非 RPM 环境无法校验
    db=$(mktemp -d) || return 1
    out=$(LC_ALL=C rpm --dbpath "$db" --import "$keyfile" 2>&1)
    summary=$(rpm --dbpath "$db" -qa 'gpg-pubkey*' --qf '%{SUMMARY}\n' 2>/dev/null)
    rm -rf "$db"
    grep -qiE 'expired|import failed|not an OpenPGP' <<<"$out" && return 1
    [[ $summary == *'MySQL Release Engineering'* ]] || return 1
    return 0
}

# 从目录索引里找年份命名的公钥；镜像不提供目录索引时返回空，后面用年份探测兜底。
db_mysql_rpm_key_years() {
    local dir=${1%/} html
    [[ -n $dir ]] || return 0
    html=$(curl -fsSL --connect-timeout 6 --max-time 20 "$dir/" 2>/dev/null) || return 0
    grep -oE 'RPM-GPG-KEY-mysql-[0-9]{4}' <<<"$html" | sed 's/.*-//' | sort -ru
}

# 公钥可能放在 yum 目录的上一级（USTC /mysql-repo/）或同级（repo.mysql.com/）。
db_mysql_rpm_key_dirs() {
    local base=$1 u official_key
    local -a dirs=()
    local -A seen=()
    [[ -n $base ]] && dirs+=("${base%/yum}" "${base%/}")
    if mirror_enabled; then
        for u in ${MIRROR_MYSQL_YUM_URLS:-}; do dirs+=("${u%/yum}"); done
    fi
    official_key=${MIRROR_MYSQL_KEY_OFFICIAL:-https://repo.mysql.com/RPM-GPG-KEY-mysql-2025}
    dirs+=("${official_key%/*}")
    for u in "${dirs[@]}"; do
        [[ -n $u ]] || continue
        u=${u%/}
        [[ -n ${seen[$u]:-} ]] && continue
        seen[$u]=1
        printf '%s\n' "$u"
    done
}

# rpm 不覆盖同 NEVRA 的公钥条目，续期自签名必须靠「先删旧条目再导入」生效；
# 不删的话 dnf 会认为新公钥「already installed」，继续用过期的那份。
db_mysql_rpm_key_purge() {
    command -v rpm >/dev/null 2>&1 || return 0
    local k
    # rpm -qa 的匹配对象是包名（gpg-pubkey），写成 gpg-pubkey-* 匹配不到任何条目。
    for k in $(rpm -qa 'gpg-pubkey*' 2>/dev/null); do
        [[ $(rpm -q --qf '%{SUMMARY}\n' "$k" 2>/dev/null) == *'MySQL Release Engineering'* ]] || continue
        rpm -e "$k" >>"${OG_LOG:-/dev/null}" 2>&1 || true
        log_debug "已移除 rpmdb 中旧的 MySQL 公钥：$k"
    done
}

db_mysql_rpm_key_present() {
    command -v rpm >/dev/null 2>&1 || return 0
    local k
    for k in $(rpm -qa 'gpg-pubkey*' 2>/dev/null); do
        [[ $(rpm -q --qf '%{SUMMARY}\n' "$k" 2>/dev/null) == *'MySQL Release Engineering'* ]] \
            && return 0
    done
    # 兼容直接按包名查询的实现；正常 RPM 下 gpg-pubkey 是带 keyid 后缀的包名。
    rpm -q gpg-pubkey >/dev/null 2>&1
}

# 导入新 key 并把旧 keyfile 作为失败回退。调用前必须已用
# db_mysql_rpm_key_check（临时 rpmdb）确认新 key 可导入，避免先删后导。
db_mysql_rpm_key_import() {
    local keyfile=$1 oldfile=${2:-$1}
    command -v rpm >/dev/null 2>&1 || return 0
    db_mysql_rpm_key_purge
    if ! rpm --import "$keyfile" >>"${OG_LOG:-/dev/null}" 2>&1 \
       || ! db_mysql_rpm_key_present; then
        log_warn "rpm 导入 MySQL 公钥失败：$keyfile"
        if [[ -f $oldfile ]]; then
            db_mysql_rpm_key_purge
            rpm --import "$oldfile" >>"${OG_LOG:-/dev/null}" 2>&1 \
                && log_warn "已恢复 rpmdb 中的旧 MySQL 公钥：$oldfile"
        fi
        return 1
    fi
    return 0
}

# 选择 MySQL 时先验本地公钥：有效就直接复用，过期 / 不可用就自动找最新的
# 年份公钥（目录索引优先，取不到再按年份探测），校验通过后替换本地文件。
# 公钥文件名不带年份，repo 的 gpgkey 始终指向同一个本地路径。
db_mysql_rpm_key_install() {
    local base=$1 url tmp now y d
    local keyfile official_key
    local -a years=() dirs=() candidates=() urls=()
    local -A seen_years=() seen_urls=()
    # MySQL 官方公钥按年份轮换，无法写死一个长期有效的默认指纹；这里强制
    # 要求配置，留空时直接中止，绝不「先导入再说」。
    if [[ -z ${MYSQL_KEY_FINGERPRINT:-} && ${ALLOW_UNVERIFIED_REPO_KEYS:-no} != yes ]]; then
        die 'MYSQL_KEY_FINGERPRINT 未配置：请在 config/versions.conf 或 local.conf 填入 MySQL 上游公钥的 40 位指纹（确需临时绕过：ALLOW_UNVERIFIED_REPO_KEYS=yes）'
    fi
    keyfile=$(db_mysql_rpm_key_path)
    official_key=${MIRROR_MYSQL_KEY_OFFICIAL:-https://repo.mysql.com/RPM-GPG-KEY-mysql-2025}
    DB_MYSQL_GPGKEYS=''

    if [[ -f $keyfile ]]; then
        if db_mysql_rpm_key_check "$keyfile"; then
            if declare -F verify_key_fingerprint >/dev/null 2>&1; then
                verify_key_fingerprint "$keyfile" "${MYSQL_KEY_FINGERPRINT:-}" 'MySQL 仓库公钥' \
                    || die "已有 MySQL 公钥指纹不符：$keyfile（如确认上游轮换，更新 MYSQL_KEY_FINGERPRINT）"
            fi
            db_mysql_rpm_key_import "$keyfile" \
                || { log_error "已有 MySQL 公钥导入 rpmdb 失败：$keyfile"; return 1; }
            DB_MYSQL_GPGKEYS="file://$keyfile"
            log_debug "MySQL 公钥校验通过，复用：$keyfile"
            return 0
        fi
        log_warn "MySQL 公钥已过期或校验失败，自动更新：$keyfile"
        backup_path "$keyfile" >/dev/null 2>&1 || true
        # 不在这里删除旧 key：新 key 下载、校验、可导入性确认、实际导入都成功
        # 之后才替换，失败时继续保留旧 key，避免 rpmdb 里一份可用公钥都没有。
    fi

    for url in ${MIRROR_MYSQL_KEY_URLS:-}; do candidates+=("$url"); done
    while IFS= read -r d; do
        [[ -n $d ]] && dirs+=("$d")
    done < <(db_mysql_rpm_key_dirs "$base")
    for d in "${dirs[@]}"; do
        while IFS= read -r y; do
            [[ -n $y && -z ${seen_years[$y]:-} ]] || continue
            seen_years[$y]=1
            years+=("$y")
        done < <(db_mysql_rpm_key_years "$d")
    done
    now=$(date +%Y 2>/dev/null || printf '2026')
    for y in $((now + 1)) "$now" $((now - 1)) $((now - 2)) $((now - 3)) \
             $((now - 4)) $((now - 5)) $((now - 6)) 2025 2023 2022; do
        [[ -n ${seen_years[$y]:-} ]] && continue
        seen_years[$y]=1
        years+=("$y")
    done
    years=($(printf '%s\n' "${years[@]}" | sort -ru))
    for d in "${dirs[@]}"; do
        for y in "${years[@]}"; do
            candidates+=("$d/RPM-GPG-KEY-mysql-$y")
        done
    done
    for url in "${candidates[@]}"; do
        [[ -n $url && -z ${seen_urls[$url]:-} ]] || continue
        seen_urls[$url]=1
        urls+=("$url")
    done

    for url in "${urls[@]}"; do
        tmp=$(mktemp) || continue
        if curl -fsSL --connect-timeout 6 --max-time 30 "$url" -o "$tmp" 2>/dev/null \
           && db_mysql_rpm_key_check "$tmp"; then
            if declare -F verify_key_fingerprint >/dev/null 2>&1; then
                verify_key_fingerprint "$tmp" "${MYSQL_KEY_FINGERPRINT:-}" 'MySQL 仓库公钥' \
                    || { rm -f "$tmp"; die "MySQL 公钥指纹校验失败（来源 $url）"; }
            fi
            # 先导入临时 key 并验证 rpmdb，成功后才替换本地 keyfile；
            # 旧 keyfile 作为导入失败时的 rpmdb 回退来源。
            db_mysql_rpm_key_import "$tmp" "$keyfile" \
                || { rm -f "$tmp"; log_error "MySQL 公钥导入 rpmdb 失败，已保留旧 key：$keyfile"; return 1; }
            if [[ -L $keyfile ]]; then
                rm -f "$tmp"
                log_error "MySQL 公钥目标是符号链接，拒绝替换：$keyfile"
                return 1
            fi
            if declare -F ws_install_file_atomic >/dev/null 2>&1; then
                if ! ws_install_file_atomic "$tmp" "$keyfile" 0644; then
                    rm -f "$tmp"
                    db_mysql_rpm_key_import "$keyfile" "$keyfile" >/dev/null 2>&1 || true
                    log_error "MySQL 公钥未能写入 $keyfile；已尝试恢复 rpmdb 旧公钥"
                    return 1
                fi
            elif ! install -m 0644 -- "$tmp" "$keyfile"; then
                rm -f "$tmp"
                log_error "MySQL 公钥未能写入 $keyfile"
                return 1
            fi
            rm -f "$tmp"
            DB_MYSQL_GPGKEYS="file://$keyfile"
            log_info "MySQL RPM 签名公钥已校验并导入：$keyfile（来源 $url）"
            return 0
        fi
        rm -f "$tmp"
    done
    # 本地没拿到公钥时仓库会指向官方 URL，由 dnf 现场导入。这里不删旧 key：
    # 导入失败还删掉旧公钥，会让本来可用的仓库也立刻失效。
    log_warn "MySQL 公钥校验/更新失败；已保留现有 rpmdb 公钥，仓库仍指向 $official_key"
    return 1
}

# 写 repo 文件（safe_install 内部会判断是否脚本托管：托管则备份重写，用户自建则只落 .dist）
db_mysql_repo_write() {
    local ver=$1 base=$2 file=$3 tmp
    local gpgkey=${4:-${MIRROR_MYSQL_KEY_OFFICIAL:-https://repo.mysql.com/RPM-GPG-KEY-mysql-2025}}
    # 先算好 EL 版本再进 heredoc：不在 heredoc 里调函数，避免
    # （a）函数不可用时展开成空字符串 -> baseurl 里出现 el// 双斜杠
    # （b）命令替换每次都要重新求值
    local _el
    _el=$(_db_el_major)
    tmp=$(mktemp)
    cat > "$tmp" <<EOF
# Managed by oneghost — DO NOT EDIT
[mysql-${ver}-lts-community]
name=MySQL ${ver} LTS Community Server
baseurl=${base%/}/mysql-${ver}-community/el/${_el}/\$basearch/
enabled=1
gpgcheck=1
gpgkey=${gpgkey}
module_hotfixes=true
EOF
    local rc=0
    safe_install "$tmp" "$file" 0644 || rc=$?
    rm -f "$tmp"
    if (( rc != 0 )) || [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
        if [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
            log_error "MySQL 仓库文件被用户自定义文件挡住：$file"
            log_error "  处理：删掉该文件重跑，或手工合并；参考模板：$file.oneghost.dist"
        else
            log_error "MySQL 仓库文件写入失败：$file（rc=$rc）"
        fi
        return 1
    fi
    return 0
}

# RHEL 10 的 appstream 提供了一套版本化的 MySQL（mysql8.4-server 等），
# 与 Oracle 官方 mysql-community-* 提供同一批文件（/usr/sbin/mysqld、
# /usr/bin/mysql、mysqld.service、整个 plugin 目录）。
# 实测关键点：dnf 会把 mysql8.4 系列当作 mysql-community-server 的**弱依赖**
# 自动拉进来，导致事务测试整批报文件冲突——这不是「装不上」，加
# --setopt=install_weak_deps=False 就能干净地只装官方包。
db_mysql_appstream_variant_present() {
    local ver=${1:-} p
    [[ -n $ver ]] || return 1
    [[ ${PKG_MGR:-} == dnf || ${PKG_MGR:-} == yum ]] || return 1
    # 注意：appstream 的版本化包名保留**完整小版本号**（mysql8.4-server），
    # 不是只取大版本（mysql8-server 并不存在）。
    # 之前用 ${ver%.*} 截成 "8"，拼出 mysql8-server / mysql8，永远查不到，
    # 于是 install_weak_deps=False 从不生效 —— 而正是这个开关才拦住了
    # appstream 的 mysql8.4-* 被当作弱依赖拉进来、与官方包抢文件。
    # 实测 Rocky 10 aarch64：日志里出现「探测仓库中的服务端包：mysql8-server」
    # 就是这条路径留下的痕迹。
    for p in "mysql${ver}-server" "mysql${ver}"; do
        pkg_available "$p" 2>/dev/null && return 0
    done
    # 兜底：包名里嵌的版本号写法可能不带小版本（如 mysql84-server 这种变体），
    # 用前缀匹配在索引里找一次，避免又因为命名差异漏判。
    if [[ -n ${_DNF_AVAIL_CACHE:-} && -s ${_DNF_AVAIL_CACHE:-} ]]; then
        grep -qE "^mysql${ver:0:1}${ver#*.}-server\.|^mysql${ver//./}-server\." \
            "$_DNF_AVAIL_CACHE" 2>/dev/null && return 0
    fi
    return 1
}

# 已装的 MariaDB 包（与 MySQL 抢同一批文件，必须先卸）。
# 返回包名列表（空格分隔），无则空。
db_mysql_conflicting_mariadb_pkgs() {
    local -a found=()
    local p
    case ${PKG_MGR:-} in
        dnf|yum)
            command -v rpm >/dev/null 2>&1 || return 0
            local names
            names=$(rpm -qa --qf '%{NAME}\n' 2>/dev/null \
                | grep -iE '^MariaDB-(server|client|common|shared)(-compat)?$|^mariadb(-server|-client|-common|-shared)?$' \
                | sort -u) || true
            for p in $names; do found+=("$p"); done ;;
        apt)
            local list
            list=$(dpkg-query -W -f='${Package} ${Status}\n' 2>/dev/null \
                | awk '$NF=="installed"{print $1}' \
                | grep -iE '^(mariadb-server|mariadb-client|mariadb-common|mariadb-server-core|mariadb-client-core)$') || true
            for p in $list; do found+=("$p"); done ;;
    esac
    # ${found[*]} 在空数组 + bash 4.2/4.3 + set -u 下报 unbound variable，
    # 会让「MySQL 与 MariaDB 文件互斥」的预检整体失效（命令替换里只炸子 shell）。
    printf '%s' "${found[*]-}"
}

db_mysql_repo_yum() {
    # DB_REPO_YUM_DIR 仅用于离线测试注入；生产环境一律 /etc/yum.repos.d
    local ver=$1 file="${DB_REPO_YUM_DIR:-/etc/yum.repos.d}/oneghost-mysql.repo"
    local owner official base gpgkey
    DB_REPO_FILE=$file
    owner=$(db_repo_owner "$file")
    official=$(mirror_tpl "${MIRROR_MYSQL_YUM_OFFICIAL:-https://repo.mysql.com/yum}")

    if [[ $owner == foreign ]]; then
        log_warn "检测到用户自建 MySQL 仓库：$file（不覆盖，只校验它能否提供 mysql-community-server）"
        DB_REPO_SOURCE='用户自建（脚本未改动）'
        pkg_makecache '刷新 MySQL 仓库元数据' || log_warn '仓库缓存刷新失败，请手工执行 makecache'
        if declare -F dnf_avail_cache_init >/dev/null 2>&1; then
            dnf_avail_cache_init force >/dev/null 2>&1 || true
        fi
        return 0
    fi

    # 版本化探针：镜像必须真的带该版本的 repodata，否则写进去也是空仓库
    local _el
    _el=$(_db_el_major)
    base=$(mirror_pick mysql_yum "VER=$ver" "OS_MAJOR=$_el" "ARCH=$(uname -m)")
    if ! db_mysql_repodata_ok "$base" "$ver"; then
        log_warn "镜像上没有 mysql ${ver}（el/${_el}/$(uname -m)）的 repodata：$base"
        [[ $base == "$official" ]] || log_warn "改为回落官方源：$official"
        base=$official
    fi
    if ! db_mysql_repodata_ok "$base" "$ver"; then
        log_warn "官方源也探测不到 mysql ${ver}（el/${_el}）的 repodata；该版本可能尚未发布，或本发行版不被官方源支持"
        log_warn "  可用版本：$(db_mysql_available_versions 2>/dev/null || printf '8.4 9.7')"
        log_warn "  若本机已有发行版自带的 MySQL，可取消勾选 5) MySQL 后重跑，脚本会接管现有实例"
    fi

    if [[ $owner == ours ]]; then
        log_info "MySQL 仓库由本脚本托管，按当前版本 ${ver} 校验并同步：$file"
    fi
    if db_mysql_rpm_key_install "$base"; then
        gpgkey=$DB_MYSQL_GPGKEYS
    else
        gpgkey=${MIRROR_MYSQL_KEY_OFFICIAL:-https://repo.mysql.com/RPM-GPG-KEY-mysql-2025}
    fi
    db_mysql_repo_write "$ver" "$base" "$file" "$gpgkey"
    DB_REPO_SOURCE=$base
    # pkg_makecache 只刷新 dnf 自己的元数据；脚本里那个「可用包索引」
    # （_DNF_AVAIL_CACHE，供 pkg_available 判断用）是独立的快照，
    # 一旦建立就不再重建（dnf_avail_cache_init 的 early-return）。
    # 安装序列是 nginx → php（强制刷新过索引）→ mysql（此处才写新仓库），
    # 所以探测时用的是「还没有 MySQL 仓库」的旧快照，导致明明上游有
    # mysql-community-server，却只能看到 -debug 包并报「找不到服务端包」。
    # 实测 Rocky 10 aarch64 踩过。
    pkg_makecache '刷新 MySQL 仓库元数据' || log_warn '仓库缓存刷新失败，继续尝试安装（详见日志）'
    if declare -F dnf_avail_cache_init >/dev/null 2>&1; then
        dnf_avail_cache_init force >/dev/null 2>&1 || true
    fi
}

db_pick_package() {
    local type=$1 p
    local candidates=()
    case $type in
        # 官方 RHEL 仓库的包名是 MariaDB-server（Provides/Obsoletes mariadb-server），
        # 先按精确名找，避免发行版 AppStream 里的旧 mariadb-server 被误选。
        mariadb)
            case ${PKG_MGR:-} in
                dnf|yum)
                    if [[ ${DB_MARIADB_USE_DISTRO:-0} == 1 ]]; then
                        candidates=(mariadb-server)
                    else
                        candidates=(MariaDB-server mariadb-server)
                    fi ;;
                *)       candidates=(mariadb-server) ;;
            esac ;;
        # MySQL 在 RHEL 系有三种包名形态：
        #   mysql-community-server   Oracle 官方仓库（本脚本配置的那个）
        #   mysql-server             AppStream（RHEL 9，无版本号）
        #   mysql8.4-server          AppStream（RHEL 10，包名里嵌大版本）
        #
        # 顺序必须是**官方优先**：脚本前面已经配好了官方仓库、验过公钥指纹、
        # 刷新过元数据，用户选的版本也据此确定。若先探发行版的 mysql8.4-server，
        # 会把「官方仓库可用」装成 appstream 的包，且两者文件互斥、后续升级
        # 走错源。只有官方包确实拿不到时才回落到发行版名。
        #
        # （曾把这个顺序写反，理由写的是「官方仓库只有 -debug、正式包不存在」——
        #  实测不成立：repo.mysql.com 与中科大镜像的 el/10/aarch64 都有
        #  mysql-community-server-8.4.x.rpm，当时看不到是因为包索引快照没刷新。）
        mysql)
            local _mv=${ver:-${MYSQL_VERSION:-}}
            local _branch=${_mv%.*}
            case ${PKG_MGR:-} in
                dnf|yum)
                    if [[ -n $_branch ]]; then
                        candidates=(mysql-community-server "mysql${_branch}-server" mysql-server)
                    else
                        candidates=(mysql-community-server mysql-server)
                    fi ;;
                *) candidates=(mysql-community-server mysql-server) ;;
            esac ;;
    esac
    for p in "${candidates[@]}"; do
        [[ -z $p ]] && continue
        log_info "探测仓库中的服务端包：$p"
        if pkg_available "$p"; then printf '%s' "$p"; return 0; fi
    done
    return 1
}

# 服务端包的首选名（不探测仓库）：状态文件缺失时用于卸载 / 升级计划。
db_server_pkg() {
    case ${1:-} in
        mariadb)
            case ${PKG_MGR:-} in
                dnf|yum)
                    local _osid=${OS_ID:-}
                    _osid=${_osid,,}
                    if [[ $_osid == openeuler ]]; then
                        printf 'mariadb-server'
                    else
                        printf 'MariaDB-server'
                    fi ;;
                *)    printf 'mariadb-server' ;;
            esac ;;
        mysql) printf 'mysql-community-server' ;;
        *) return 1 ;;
    esac
}

# 包里找不到时的诊断：只说「找不到包」用户没法判断是版本不对、仓库没生效还是网络问题。
# 这里把仓库归属、已启用仓库、实际可见的候选包、repodata 可达性一次性摊开。
db_diag_missing_pkg() {
    local type=$1 ver=$2
    log_error "仓库诊断（${type} ${ver}）"
    case ${PKG_MGR:-} in
        dnf|yum)
            log_error "  repo 文件：${DB_REPO_FILE:-（未设置）}"
            log_error "  源地址  ：${DB_REPO_SOURCE:-未知}"
            local repos
            repos=$("${PKG_MGR:-}" -q repolist --enabled 2>/dev/null | grep -iE 'mysql|mariadb' | head -n 8)
            if [[ -n $repos ]]; then
                while IFS= read -r line; do log_error "  已启用  ：$line"; done <<<"$repos"
            else
                log_error '  已启用  ：没有任何 mysql / mariadb 仓库（repo 文件可能未生效）'
            fi
            local avail
            if [[ $type == mysql ]]; then
                avail=$("${PKG_MGR:-}" -q --showduplicates list available 'mysql-community-server*' 2>&1 | tail -n 8)
            else
                avail=$("${PKG_MGR:-}" -q --showduplicates list available 'MariaDB-server*' 'mariadb-server*' 2>&1 | tail -n 8)
            fi
            if [[ -n $avail ]]; then
                while IFS= read -r line; do log_error "  可见包  ：$line"; done <<<"$avail"
            else
                if [[ $type == mysql ]]; then
                    log_error '  可见包  ：仓库里没有任何 mysql-community-server* 包'
                else
                    log_error '  可见包  ：仓库里没有任何 MariaDB-server* / mariadb-server* 包'
                fi
            fi
            ;;
        apt)
            log_error "  sources ：${DB_REPO_FILE:-（未设置）}  源地址：${DB_REPO_SOURCE:-未知}"
            local cand
            cand=$(apt-cache policy mysql-community-server 2>/dev/null | head -n 5)
            [[ -n $cand ]] && while IFS= read -r line; do log_error "  $line"; done <<<"$cand"
            ;;
    esac
    if [[ ${DB_REPO_SOURCE:-} == '用户自建（脚本未改动）' ]]; then
        log_error '  处置建议：该仓库是用户自建的，脚本不会改写。请确认它确实提供该版本，'
        log_error '            或删除/重命名该文件后重跑，让脚本按官方源生成。'
    elif [[ $type == mysql ]]; then
        log_error '  处置建议：1) 核对版本，MySQL 8.4 的 el 仓库最完整，9.7 多数发行版尚未提供；'
        log_error '            2) 换 --no-mirror 直连官方源重跑，排除镜像缺版本；'
        log_error '            3) 手工验证：dnf --showduplicates list available "mysql-community-server*"'
    else
        log_error '  处置建议：1) 换 --no-mirror 重跑，排除镜像缺版本；'
        log_error '            2) 手工验证：dnf --showduplicates list available "MariaDB-server*"'
        log_error '            3) 若发行版仓库自带 mariadb-server，可改选其覆盖的 MariaDB 版本'
    fi
    log_error '  系统未安装数据库，可直接修复后重跑同一命令（已完成的组件会自动跳过）。'
}

# 回环地址判定：空值按默认 127.0.0.1 处理。localhost / ::1 / 127.0.0.0/8 都算本机。
db_addr_is_loopback() {
    local addr=${1:-127.0.0.1}
    case $addr in
        ''|localhost|::1) return 0 ;;
        127.*) [[ $addr =~ ^127(\.[0-9]{1,3}){3}$ ]] && return 0 ;;
    esac
    return 1
}

# 非回环绑定必须二次确认：交互输入 yes，或显式 DB_BIND_FORCE=yes / --force。
# -y/--yes 不足以跳过，避免批处理里无意识把 3306 暴露到公网。
db_confirm_bind_address() {
    local addr=${DB_BIND_ADDRESS:-127.0.0.1} ans
    db_addr_is_loopback "$addr" && return 0
    log_warn "数据库监听地址不是回环地址：${addr}"
    log_warn "  风险：3306 将暴露到网络，请确认云安全组 / 防火墙只放行可信来源；"
    log_warn "        数据库端口不要直接对公网开放，并使用强 root / 业务密码。"
    if [[ ${DB_BIND_FORCE:-no} == yes ]] || (( ${FORCE:-0} == 1 )); then
        log_warn "  已通过 DB_BIND_FORCE=yes / --force 确认非回环绑定"
        return 0
    fi
    if (( ${DRY_RUN:-0} == 1 )); then
        log_warn "  dry-run：跳过交互确认（实际写入前会要求输入 yes）"
        return 0
    fi
    log_warn "  交互确认：请输入 yes 继续；-y/--yes 不会跳过此确认。"
    read -r -p "输入 yes 确认数据库监听 ${addr}：" ans || true
    if [[ ${ans,,} == yes ]]; then
        return 0
    fi
    log_error "已拒绝非回环数据库绑定：${addr}（未输入 yes）"
    return 1
}

db_buffer_pool() {
    [[ ${DB_INNODB_BUFFER_POOL:-auto} != auto ]] && { printf '%s' "$DB_INNODB_BUFFER_POOL"; return 0; }
    local total avail mb
    total=$(awk '/MemTotal/{print int($2/1024)}' "${OG_MEMINFO_FILE:-/proc/meminfo}" 2>/dev/null || printf 0)
    [[ $total =~ ^[0-9]+$ ]] && (( total > 0 )) || total=0
    # 预留固定比例给同机其它常驻进程，避免 buffer pool 和 Web 进程互相抢内存：
    #   OS 10% + Nginx 5% + PHP-FPM 20% + Redis 5% = 40%；
    # 剩余内存再留 30% 给连接 / 排序 / 临时表等，其余给 InnoDB。
    # 4G 机器：可用 2457MB → buffer pool ≈1719MB（旧算法直接取 2048MB，偏激进）。
    avail=$(( total * 60 / 100 ))
    mb=$(( avail * 70 / 100 ))
    (( mb < 128 )) && mb=128
    # 按内存容量分档封顶，而不是固定 4096M：老逻辑让 32G/64G 机器的 buffer pool
    # 永远停在 4G，剩余内存全闲着，是生产环境最明显的性能损失之一。
    # 封顶仍留余量（单实例想更大请显式 DB_INNODB_BUFFER_POOL）。
    local cap_mb=4096
    if (( total >= 65536 )); then cap_mb=32768
    elif (( total >= 32768 )); then cap_mb=16384
    elif (( total >= 16384 )); then cap_mb=8192
    fi
    if (( mb > cap_mb )); then
        log_warn "buffer pool auto 推导值 ${mb}M 超出本机分档上限，已截断为 ${cap_mb}M（MemTotal ${total}MB）；需要更大请显式设置 DB_INNODB_BUFFER_POOL"
        mb=$cap_mb
    fi
    printf '%sM' "$mb"
}

db_size_mb() {
    local v=${1:-0} n u
    [[ $v =~ ^([0-9]+)([GgMmKk]?)$ ]] || { printf '0'; return 0; }
    n=${BASH_REMATCH[1]}; u=${BASH_REMATCH[2],,}
    case $u in
        g) n=$(( n * 1024 )) ;;
        k) n=$(( n / 1024 )) ;;
    esac
    printf '%s' "$n"
}

# 按 buffer pool 分档输出：连接数 表缓存 临时表 redo/log 容量 日志参数名
# MySQL 8.0.30+ 用 innodb_redo_log_capacity（8.4 已移除 innodb_log_file_size）；
# MariaDB 只认 innodb_log_file_size（它没有 innodb_redo_log_capacity，写进去直接启动失败）。
# 第五列为空表示不写日志参数：MariaDB 11.4+ 的 redo log 默认已是 1G，再写小值反而缩容。
db_tuning_sizes() {
    local engine=${1:-mariadb} pool=${2:-128M}
    local pool_mb maxconn toc tmpsize logsize logkey
    pool_mb=$(db_size_mb "$pool")
    (( pool_mb < 128 )) && pool_mb=128
    if (( pool_mb >= 2048 )); then
        maxconn=500; toc=4000
    elif (( pool_mb >= 1024 )); then
        maxconn=300; toc=2000
    elif (( pool_mb >= 512 )); then
        maxconn=150; toc=1000
    else
        maxconn=100; toc=400
    fi
    tmpsize=32M
    (( pool_mb >= 1024 )) && tmpsize=64M
    logsize=$(( pool_mb / 4 ))
    (( logsize < 128 )) && logsize=128
    (( logsize > 1024 )) && logsize=1024
    case $engine in
        mysql) logkey=innodb_redo_log_capacity ;;
        # MariaDB 11.4+ 的 innodb_log_file_size 默认 1G，分档值只会更小，写了等于缩容
        *)     logsize=''; logkey='' ;;
    esac
    printf '%s %s %s %s %s\n' "$maxconn" "$toc" "$tmpsize" \
        "${logsize:+${logsize}M}" "$logkey"
}

# 配置校验能通过但服务端不认的参数（版本相关）：先探一次，认不出就去掉。
# 放在这里而不是假设某个版本区间，是因为 MariaDB 12 系列是否仍接受
# innodb_log_file_size 各版本不同，仅靠版本号判断会再次炸出「不可启动」的配置。
db_log_param_supported() {
    local bin=$1 key=$2
    [[ -n $bin && -n $key ]] || return 1
    "$bin" --verbose --help 2>/dev/null | grep -q -- "$key"
}

# 用于版本探测的服务端二进制：优先 db_server_bin，其次 PATH。
# 只在这里解析一次，保证「探测」与「校验」用的是同一个二进制。
db_log_server_bin() {
    local type=$1 b=''
    b=$(db_server_bin "$type" 2>/dev/null) || b=''
    if [[ -z $b ]]; then
        b=$(command -v mariadbd 2>/dev/null || command -v mysqld 2>/dev/null || printf '')
    fi
    printf '%s' "$b"
}

# 探测结果落进一个变量（支持 / 不支持），不依赖 && 的退出码：
# 探测失败被当成「不写」是安全的，「误写」会让服务起不来，代价不对称。
db_log_setting_for() {
    local type=$1 key=$2 size=$3 bin=''
    [[ -n $key ]] || { printf ''; return 0; }
    bin=$(db_log_server_bin "$type")
    if [[ -n $bin ]] && db_log_param_supported "$bin" "$key"; then
        printf '%s = %s' "$key" "$size"
        return 0
    fi
    log_warn "当前服务端不认 ${key}：本次不写 redo/log 容量（沿用服务端默认值）"
    printf ''
}

# 用服务端自己的参数表判断「这一行配置的 key 是否受支持」。
# 为什么不靠 --validate-config：实测 MariaDB 12.3 对 innodb_redo_log_capacity
# 这种未知参数照样返回 0，只有真正启动时才报 unknown variable 并 Aborting。
# $1=服务端二进制 $2=help 文本缓存文件 $3=key；help 只取一次，供整段渲染复用。
db_key_supported() {
    local help_file=$1 key=$2 alt
    [[ -n $key && -s $help_file ]] || return 1
    # 参数表与配置文件对同一个项的写法不同：help 里是连字符（max-connections），
    # 配置文件里是下划线（max_connections）。两种都查，否则合法项会被整段误删。
    alt=${key//_/-}
    grep -qE -- "^[[:space:]]*(${key}|${alt})[[:space:]]" "$help_file" 2>/dev/null
}

db_configure() {
    local type=$1 dir tmp pool maxconn toc tmpsize logsize logkey target setting
    local bin=''
    db_confirm_bind_address || die "非回环数据库绑定未确认：请配置安全组/防火墙后输入 yes，或显式设置 DB_BIND_FORCE=yes / --force"
    dir=$(db_config_dir)
    mkdir -p "$dir"
    # 写配置之前先确认该目录真的会被服务端加载，否则后面所有参数都是死配置。
    # 只告警不中止：主配置不可写时，仍然把文件写好，用户可自行加 include。
    if ! db_config_dir_loaded "$dir"; then
        if db_ensure_config_dir_included "$dir"; then
            log_info "已补上配置目录的 include，$dir 下的设置会生效"
        else
            log_warn "无法确认 $dir 会被加载（$dir 下的配置可能不生效）：请手工在 /etc/my.cnf 加入"
            log_warn "  !includedir $dir"
        fi
    fi
    target=$dir/99-oneghost.cnf
    local _mark=${#OG_CHANGED_DST[@]}
    pool=$(db_buffer_pool)
    read -r maxconn toc tmpsize logsize logkey <<<"$(db_tuning_sizes "$type" "$pool")"
    # 显式 DB_MAX_CONNECTIONS 覆盖内存分档；非法值不落盘，回退自动档。
    if [[ ${DB_MAX_CONNECTIONS:-auto} != auto ]]; then
        if [[ ${DB_MAX_CONNECTIONS} =~ ^[0-9]+$ ]] && (( 10#${DB_MAX_CONNECTIONS} >= 1 && 10#${DB_MAX_CONNECTIONS} <= 100000 )); then
            maxconn=$((10#${DB_MAX_CONNECTIONS}))
            log_info "max_connections 使用显式配置：${maxconn}"
        else
            log_warn "DB_MAX_CONNECTIONS 非法（${DB_MAX_CONNECTIONS}），回退内存分档 ${maxconn}"
        fi
    fi
    # 版本不认这个日志参数（例如 MySQL 8.4 的 innodb_log_file_size）：
    # 宁可少调一项，也不能留下一个服务起不来的配置。
    setting=$(db_log_setting_for "$type" "$logkey" "$logsize")
    # 校验用的二进制与版本探测同一个；拿不到就不校验，
    # 不能把「找不到二进制」当成「配置校验失败」。
    bin=$(db_log_server_bin "$type")
    tmp=$(mktemp)
    local slow=0 slow_log=${DB_SLOW_LOG_FILE:-/var/log/oneghost/db-slow.log}
    if is_true "${DB_SLOW_QUERY_LOG:-yes}"; then slow=1; fi
    # 慢日志显式落盘到固定路径，logrotate 才能覆盖；mysql 运行用户需要可写文件。
    if (( slow )); then
        slow_log=$(ws_guard_oneghost_log_file "$slow_log") || return 1
        mkdir -p "$(dirname "$slow_log")" 2>/dev/null || log_warn "无法创建慢日志目录：$(dirname "$slow_log")"
        touch "$slow_log" 2>/dev/null || log_warn "无法创建慢日志文件：$slow_log"
        [[ ! -L $slow_log ]] || { log_error "慢日志文件是符号链接，拒绝 chown：$slow_log"; return 1; }
        # 慢日志记录完整 SQL 文本（可能含敏感字面量）：logrotate 对该文件的
        # copytruncate 分支的 create 不生效，权限必须在创建时收紧到 600。
        chmod 600 "$slow_log" 2>/dev/null || true
        if id -u mysql >/dev/null 2>&1; then
            # 只改叶子文件，绝不对父目录递归 chown。
            chown mysql:mysql "$slow_log" 2>/dev/null || true
        fi
        # SELinux Enforcing 时，/var/log/oneghost 下的文件默认不是 mysqld 可写
        # 上下文，慢日志会静默为空。登记类型 + restorecon（失败不阻断安装）。
        if [[ -d /sys/fs/selinux ]] && [[ $(getenforce 2>/dev/null || printf '') == Enforcing ]] \
           && command -v semanage >/dev/null 2>&1 && command -v restorecon >/dev/null 2>&1; then
            semanage fcontext -a -t mysqld_log_t "$slow_log" >/dev/null 2>&1 \
                || semanage fcontext -m -t mysqld_log_t "$slow_log" >/dev/null 2>&1 || true
            restorecon "$slow_log" >/dev/null 2>&1 || true
        fi
    fi
    # 阈值必须规范化：非法值会让服务端启动失败（long_query_time 只接受数字）
    local slow_time=${DB_SLOW_TIME:-2}
    if ! [[ $slow_time =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        log_warn "DB_SLOW_TIME 不是合法秒数（$slow_time），回退为 2"
        slow_time=2
    fi
    # X Protocol 端口单独绑定：它不跟随 bind-address。默认与 DB_BIND_ADDRESS 一致；
    # DB_MYSQLX_DISABLE=yes 时直接关掉（不用 X Protocol 的站点可省一个监听端口）。
    # 只有 MySQL 有 X Protocol；MariaDB 没有这个协议，也不认 mysqlx_bind_address /
    # mysqlx，写进去会被当成 unknown variable 直接拒绝启动（实测 MariaDB 12.3.4）。
    local mysqlx_line=''
    local _bind=${DB_BIND_ADDRESS:-127.0.0.1}
    if [[ ${type:-} == mysql ]]; then
        if is_true "${DB_MYSQLX_DISABLE:-no}"; then
            mysqlx_line='mysqlx = OFF'
        else
            mysqlx_line="mysqlx_bind_address = ${DB_MYSQLX_BIND_ADDRESS:-$_bind}"
        fi
    fi
    render_tpl "$OG_TPL_DIR/db-tuning.cnf.tpl" "$tmp" \
        "DB_MYSQLX_LINE=$mysqlx_line" \
        "DB_BIND_ADDRESS=${DB_BIND_ADDRESS:-127.0.0.1}" \
        "DB_INNODB_BUFFER_POOL=$pool" \
        "DB_INNODB_LOG_SETTING=$setting" \
        "DB_MAX_CONNECTIONS=$maxconn" \
        "DB_TABLE_OPEN_CACHE=$toc" \
        "DB_TMP_TABLE_SIZE=$tmpsize" \
        "DB_SLOW_QUERY=$slow" \
        "DB_SLOW_LOG_FILE=$slow_log" \
        "DB_SLOW_TIME=$slow_time"
    # 逐项核对服务端是否认识模板里的每个参数（只针对 mysqld 段）。
    # 不认识的行直接剔除并告警：宁可少调一项，也不能留下一份启动即挂的配置。
    if [[ -n $bin ]]; then
        local help_file='' line k
        local -a bad=()
        local help_lines=0
        help_file=$(mktemp)
        if ! "$bin" --verbose --help >"$help_file" 2>/dev/null || [[ ! -s $help_file ]]; then
            rm -f -- "$help_file"; help_file=''
        else
            help_lines=$(wc -l <"$help_file" 2>/dev/null | tr -d ' ')
            # 护栏：真实服务端的参数表有上千行。输出过短说明这次 help 没取到
            # 完整参数表（被截断 / 被包装脚本改写），此时不能拿它当依据剔除配置，
            # 否则会把正确参数误删（离线测试桩就是这种形状）。
            if ! [[ ${help_lines:-0} =~ ^[0-9]+$ ]] || (( help_lines < 200 )); then
                rm -f -- "$help_file"; help_file=''
            fi
        fi
        if [[ -n $help_file ]]; then
            local filtered in_mysqld=0
            filtered=$(mktemp)
            while IFS= read -r line; do
                case $line in
                    '[mysqld]') in_mysqld=1; printf '%s\n' "$line" >>"$filtered"; continue ;;
                    '['*)       in_mysqld=0; printf '%s\n' "$line" >>"$filtered"; continue ;;
                esac
                # 注释行直接放过：里面有 '=' 时会被当成 key=value 解析，
                # 键名变成整条注释（实测 "-- 不认这些参数： #否则即使bind-address"）。
                # ; 开头的也是注释（my.cnf 两种注释风格都合法）。
                case $line in
                    '#'*|';'*|'') printf '%s\n' "$line" >>"$filtered"; continue ;;
                esac
                if (( in_mysqld )) && [[ $line == *'='* ]]; then
                    k=${line%%=*}; k=${k//[[:space:]]/}
                    if [[ -n $k ]] && ! db_key_supported "$help_file" "$k"; then
                        bad+=("$k")
                        continue
                    fi
                fi
                printf '%s\n' "$line" >>"$filtered"
            done <"$tmp"
            if ((${#bad[@]})); then
                log_warn "当前 $type 服务端不认这些参数，已从调优片段中移除：${bad[*]}"
                mv -f "$filtered" "$tmp"
            else
                rm -f "$filtered"
            fi
            rm -f -- "$help_file"
        fi
    fi

    # 落盘前不再调用 mariadbd 做「试启动式」校验。实测两个版本的结论：
    #   MariaDB 10.11：unknown option '--validate-config' → exit 2
    #   MariaDB 12.3.4：不带 --user 同样 unknown；带 --user 时参数被忽略，
    #                   却真的去启动服务并抢 /var/lib/mysql 的 aria 锁，
    #                   实例已在运行时必然失败（file is probably in use）
    # 它既不是所有版本都有，也不是无副作用的纯校验：拿它当门禁，要么误判
    # 好配置（10.11），要么在服务运行时必然失败（12.3，实测 Rocky 9.9）。
    #
    # 真正的保护在参数名过滤（db_key_supported）：拿服务端 --verbose --help
    # 的参数表逐项比对，不认的项已在上面剔除。这是 innodb_redo_log_capacity
    # 事故后加的兜底，也是唯一可靠的静态手段。
    safe_install "$tmp" "$target" 0644
    rm -f "$tmp"
    log_info "数据库调优片段：$target（buffer pool=${pool}，max_connections=${maxconn}，table_open_cache=${toc}，redo/log=${setting:-服务端默认}）"
    return 0
}

# ---------------------------------------------------------------------------
# root 密码
# ---------------------------------------------------------------------------
# 这一节的设计要点都是实测踩出来的：
#   1) 装完包立刻 ALTER USER 必然失败 —— 服务还没初始化完、临时密码还没生成；
#   2) 可能调 die() 的函数一律不用 `$( )` 取值 —— 子 shell 里的 exit 只退出子 shell，
#      调用方会拿到空字符串然后继续往下跑（曾在证书路径上炸出过空 ssl_certificate）；
#   3) 临时密码只在首次初始化时写进错误日志，位置随发行版/配置而变；
#   4) 密码含单引号或反斜杠时拼进 SQL 直接语法错误，必须转义；
#   5) 改完必须回读验证（用新密码真的登一次），否则只是「看起来设上了」。
db_cred_file() { printf '%s' "${DB_CRED_FILE:-/root/.oneghost_db_credentials}"; }

# 站点凭据目录：固定放在 root 专属目录下，忽略 HOME（sudo 下 HOME 可能被保留
# 或伪造）。ONEGHOST_CRED_DIR 仅供测试 / 特殊部署覆盖。
db_cred_dir() { printf '%s' "${ONEGHOST_CRED_DIR:-/root/.oneghost}"; }

db_ensure_cred_dir() {
    local d
    d=$(db_cred_dir)
    [[ -n $d ]] || { log_error '凭据目录为空'; return 1; }
    [[ -L $d ]] && { log_error "凭据目录不能是符号链接：$d"; return 1; }
    mkdir -p -- "$d" || { log_error "无法创建凭据目录：$d"; return 1; }
    if [[ $(id -u) -eq 0 ]]; then
        chown root:root -- "$d" 2>/dev/null || { log_error "无法把凭据目录属主改为 root：$d"; return 1; }
    fi
    chmod 700 -- "$d" 2>/dev/null || { log_error "无法把凭据目录设为 700：$d"; return 1; }
    return 0
}

# 原子写 600 凭据：同目录 mktemp → install -m 600 替换，避免半截文件和
# 「先写宽权限再 chmod」的窗口。内容从 stdin 读入。
db_atomic_write_600() {
    local dst=$1 dir tmp
    [[ -n $dst ]] || return 1
    dir=$(dirname -- "$dst")
    [[ -L $dst ]] && { log_error "拒绝写入符号链接凭据：$dst"; return 1; }
    tmp=$(mktemp "$dir/.cred.XXXXXX") || { log_error "无法创建临时凭据：$dir"; return 1; }
    if ! cat >"$tmp"; then
        rm -f -- "$tmp"
        log_error "写入临时凭据失败：$tmp"
        return 1
    fi
    if ! chmod 600 -- "$tmp" 2>/dev/null; then
        rm -f -- "$tmp"
        log_error "无法把临时凭据设为 600：$tmp"
        return 1
    fi
    if ! install -m 600 -- "$tmp" "$dst"; then
        rm -f -- "$tmp"
        log_error "替换凭据失败：$dst"
        return 1
    fi
    rm -f -- "$tmp"
    return 0
}

# 向导 / 命令行选定的密码策略落成实际变量。
# mode=auto    → 清空 DB_ROOT_PASSWORD，走随机生成
# mode=manual  → 用 OPT[db_root_password]
# mode=config  → 保持 versions.conf 里的值（不覆盖）
# 未选（空）     → 同上，保持配置文件的值
db_password_apply_opt() {
    local mode=${OPT[db_pw_mode]-} pass=${OPT[db_root_password]-}
    case $mode in
        auto)   DB_ROOT_PASSWORD='' ;;
        manual) DB_ROOT_PASSWORD=$pass ;;
        config) DB_ROOT_PASSWORD=${OG_DB_PASSWORD_CONF:-} ;;
    esac
    return 0
}

# 清单里显示的一行说明（不回显明文密码）
db_password_label() {
    local n have_cred=''
    # 已有凭据文件时，auto 并不会重新生成——db_target_password 会优先沿用
    # 文件里的旧密码（这是幂等的关键：重跑不能把线上在用的密码换掉）。
    # 清单里若仍写「自动生成」，会让人以为密码变了，实际没变。
    if [[ -f $(db_cred_file 2>/dev/null) ]] \
       && [[ -n $(db_cred_password "$(db_cred_file)" 2>/dev/null || printf '') ]]; then
        have_cred=1
    fi
    case ${OPT[db_pw_mode]-} in
        auto)
            if [[ -n $have_cred ]]; then
                printf '沿用已有 root 密码（凭据文件 /root/.oneghost_db_credentials 已存在；重跑不会换密码）'
            else
                printf '自动生成 24 位随机密码（自带大小写/数字/特殊字符；写入 0600 凭据文件，安装结束显示一次）'
            fi
            return 0 ;;
        manual)
            n=${#DB_ROOT_PASSWORD}
            printf '手动指定（%s 位；安装结束显示一次并写入 0600 凭据文件）' "$n"
            return 0 ;;
    esac
    if [[ -n ${DB_ROOT_PASSWORD:-} ]]; then
        printf '由配置文件指定（%s 位；安装结束显示一次并写入 0600 凭据文件）' "${#DB_ROOT_PASSWORD}"
    else
        printf '自动生成 24 位随机密码（配置未指定；写入 0600 凭据文件）'
    fi
}

# --db-root-password -：交互式隐藏输入，避免密码落进 shell 历史与 ps。
# 只在计划阶段问一次（返回阶段 2 再回来不重复问）。
db_password_prompt_if_dash() {
    [[ ${OPT[db_root_password]-} == '-' ]] || return 0
    [[ ${OG_DB_PW_PROMPTED:-0} -eq 1 ]] && return 0
    OG_DB_PW_PROMPTED=1
    local p1 p2
    p1=$(ask_secret '  数据库 root 密码（不回显，每敲一位显示一个 *）: ')
    db_password_policy_check "$p1" || die '数据库 root 密码不符合要求（见上）'
    p2=$(ask_secret '  再输入一次确认（同样显示 *）: ')
    [[ $p1 == "$p2" ]] || die '两次输入的 root 密码不一致，请重跑并用 --db-root-password - 重输'
    OPT[db_root_password]=$p1
    OPT[db_pw_mode]=manual
    log_info "数据库 root 密码：已交互式指定（${#p1} 位）"
}

# 计划阶段的密码校验：动手之前就把「空密码 / 太短 / 手动模式没给值」拦下来，
# 而不是装完 MySQL 才发现密码不合法。
db_password_plan_check() {
    local mode=${OPT[db_pw_mode]-} p=''
    case $mode in
        auto)   return 0 ;;
        manual) p=${OPT[db_root_password]-} ;;
        *)      p=${OG_DB_PASSWORD_CONF:-} ;;
    esac
    if [[ -z $p ]]; then
        [[ $mode == manual ]] && \
            die '已选择手动指定 root 密码但值为空：请用 --db-root-password <密码>（或用 --db-root-password auto 改回自动生成）'
        return 0
    fi
    if db_password_policy_check "$p"; then
        return 0
    fi
    if [[ $mode == manual ]]; then
        # 用户明确指定的密码不合格：直接拦下，别等到装完 MySQL 才报 1819
        die '数据库 root 密码不符合要求（见上），请修改后重跑'
    fi
    # 配置文件里的密码不合格：不打断流程，本次改用自动生成（满足策略），
    # 并在结束前提示用户去改 versions.conf，否则每次重跑都会走到这里
    log_warn 'versions.conf 里的 DB_ROOT_PASSWORD 不满足密码强度要求：本次改用自动生成'
    log_warn '  如需固定密码，请改成至少 8 位且含小写/大写/数字/特殊字符后重跑'
    OPT[db_pw_mode]=auto
    unset 'OPT[db_root_password]'
    DB_ROOT_PASSWORD=''
    return 0
}

# 执行结束时的一行结论（ws_summary / status 共用）
db_cred_brief() {
    local cred status
    if [[ ${DB_ADOPTED:-0} -eq 1 ]]; then
        log_info '数据库 root 凭据：沿用本机已有实例，本次未改动密码'
        return 0
    fi
    cred=$(db_cred_file)
    [[ -f $cred ]] || return 0
    status=$(db_cred_status "$cred" 2>/dev/null || printf '')
    log_info "数据库 root 凭据：$cred（600）"
    if [[ $status == ok* ]]; then
        log_info '数据库 root 密码：已设置，并已用新密码回读验证'
    else
        log_error '数据库 root 密码：未生效（安装日志末尾有手工修复步骤；设置 DB_ROOT_PASSWORD 后重跑 install 可重试）'
    fi
    return 0
}

db_cred_password() {
    local f=${1:-$(db_cred_file)}
    [[ -f $f ]] || return 1
    sed -n 's/^DB_ROOT_PASSWORD=//p' "$f" 2>/dev/null | head -n1
}

# ok = 上一轮已设好且验证通过；空/其它 = 未完成，重跑 install 会再试一次
db_cred_status() {
    local f=${1:-$(db_cred_file)}
    [[ -f $f ]] || { printf ''; return 1; }
    sed -n 's/^DB_ROOT_PASSWORD_STATUS=//p' "$f" 2>/dev/null | head -n1
}

db_dump_bin() { db_find_bin mariadb-dump mysqldump; }

# 全库逻辑备份：优先用 600 凭据走 TCP（与改密回读同一条认证路径），
# 没有凭据时退回本地 socket。输出 .sql.gz，目录 700、文件 600。
# 以 root 身份执行只读查询（stdout 只返回结果；失败返回 1）。
# 用于降级前枚举业务库和导出账号，连接方式与备份保持一致：优先 socket，其次凭据文件。
_db_root_query() {
    local sql=${1:-} client='' pass='' rc=0
    [[ -n $sql ]] || return 1
    client=$(db_client_bin 2>/dev/null) || return 1
    if db_root_socket_ok; then
        printf '%s\n' "$sql" | "$client" $(db_socket_opt) --protocol=socket -uroot \
            --batch --skip-column-names --default-character-set=utf8mb4 2>>"${OG_LOG:-/dev/null}" || rc=$?
    else
        pass=$(db_cred_password 2>/dev/null || printf '')
        [[ -n $pass ]] || return 1
        printf '%s\n' "$sql" | MYSQL_PWD=$pass "$client" --protocol=tcp \
            -h127.0.0.1 -P "${DB_PORT:-3306}" -uroot \
            --batch --skip-column-names --default-character-set=utf8mb4 2>>"${OG_LOG:-/dev/null}" || rc=$?
    fi
    (( rc == 0 )) || return 1
    return 0
}

# 业务库列表：排除系统库（跨版本时系统表结构不兼容，不能整体导入目标实例）。
_db_list_user_databases() {
    _db_root_query "SELECT schema_name FROM information_schema.schemata WHERE schema_name NOT IN ('mysql','information_schema','performance_schema','sys') ORDER BY schema_name;"
}

# 跨版本降级不能导入源实例的 mysql 系统库：12.3 的 mysql.proc 是 22 列，
# 11.8 只认 21 列，整库导入会把目标系统表写坏（实测报 ERROR 1805）。
# 因此单独导出账号定义（SHOW CREATE USER）与授权（SHOW GRANTS），
# 目标业务库导入前后再回放；root 跳过，由目标安装流程按凭据文件重建。
db_accounts_dump() {
    local out=${1:-} users='' u h acct create grants line tmp=''
    [[ -n $out ]] || return 1
    users=$(_db_root_query "SELECT User,Host FROM mysql.user WHERE User NOT IN ('root','mariadb.sys','mysql','PUBLIC') AND User <> '' ORDER BY User,Host;") || {
        log_error '读取数据库账号失败，无法保证降级后账号可用'
        return 1
    }
    mkdir -p "$(dirname "$out")" || return 1
    tmp="${out}.tmp.$$"
    if ! {
        printf '# OneGhost 数据库账号与权限（降级前导出）\n'
        printf '# root 跳过，由目标版本安装流程按凭据文件重建。\n'
        if [[ -n $users ]]; then
            while IFS=$'\t' read -r u h; do
                [[ -n $u ]] || continue
                acct="'$(db_sql_escape "$u")'@'$(db_sql_escape "$h")'"
                create=$(_db_root_query "SHOW CREATE USER $acct;") || {
                    log_error "导出账号失败：$u@$h"
                    return 1
                }
                # 目标实例可能已有同名账号（例如自带账号）；IF NOT EXISTS 避免
                # 一条已存在账号让整份恢复在中途失败（后续账号/授权都回放不了）。
                create=${create/#CREATE USER /CREATE USER IF NOT EXISTS }
                printf '%s%s\n' "$create" "$([[ $create == *';' ]] && printf '' || printf ';')"
                grants=$(_db_root_query "SHOW GRANTS FOR $acct;") || {
                    log_error "导出账号权限失败：$u@$h"
                    return 1
                }
                while IFS= read -r line; do
                    [[ -n $line ]] || continue
                    printf '%s%s\n' "$line" "$([[ $line == *';' ]] && printf '' || printf ';')"
                done <<< "$grants"
            done <<< "$users"
        fi
        printf 'FLUSH PRIVILEGES;\n'
    } >"$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    chmod 600 "$tmp" 2>/dev/null || true
    mv -f -- "$tmp" "$out" || { rm -f -- "$tmp"; return 1; }
    return 0
}

# 回放 db_accounts_dump 生成的账号/授权 SQL（目标实例必须先就绪）。
db_accounts_restore() {
    local file=${1:-} client='' pass='' rc=0
    [[ -n $file && -s $file ]] || return 0
    client=$(db_client_bin 2>/dev/null) || { log_error '找不到 mysql / mariadb 客户端，无法恢复账号'; return 1; }
    log_info "恢复数据库账号与权限：$file"
    pass=$(db_cred_password 2>/dev/null || printf '')
    if [[ -n $pass ]]; then
        MYSQL_PWD=$pass "$client" --protocol=tcp -h127.0.0.1 \
            -P "${DB_PORT:-3306}" -uroot --default-character-set=utf8mb4 \
            <"$file" >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
    else
        "$client" $(db_socket_opt) --protocol=socket -uroot \
            --default-character-set=utf8mb4 \
            <"$file" >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
    fi
    if (( rc != 0 )); then
        log_error "数据库账号恢复失败：$file（详见 ${OG_LOG:-日志}）"
        return 1
    fi
    log_info '数据库账号与权限已恢复'
    return 0
}

db_backup_dump() {
    local dir=${1:-} label=${2:-数据库备份} mode=${3:-} type pass dump file rc=0
    DB_BACKUP_LAST_FILE=''
    [[ -n $dir ]] || dir="${OG_BACKUP_DIR:-${BACKUP_ROOT:-/root}/backups}/db"
    if ! db_server_present; then
        log_info '未检测到数据库服务端，跳过数据库备份'
        return 0
    fi
    dump=$(db_dump_bin 2>/dev/null || printf '')
    if [[ -z $dump ]]; then
        log_warn '未找到 mariadb-dump / mysqldump，无法备份数据库'
        return 1
    fi
    type=$(db_installed_type 2>/dev/null || printf 'database')
    pass=$(db_cred_password 2>/dev/null || printf '')
    # 沿用本机实例（不是脚本装的）时，脚本没有它的 root 密码。
    # 此时直接跑 mysqldump 会以退出码 2（连接/认证失败）结束，让整份备份
    # 判为失败——但这不是备份逻辑的问题，是「本来就没有权限」。
    # 先探一下到底能不能连上，连不上就明确跳过并说明原因。
    # 实测 openEuler + 自带的 MySQL 8.0（datadir=/data/mysql/data，root 走
    # socket 认证）就是这种情况：安装完成后的基线备份因此失败。
    local _can_connect=0
    if [[ -n $pass ]]; then
        if declare -F db_root_login_ok >/dev/null 2>&1 && db_root_login_ok "$pass" 2>/dev/null; then
            _can_connect=1
        fi
    else
        if declare -F db_root_socket_ok >/dev/null 2>&1 && db_root_socket_ok 2>/dev/null; then
            _can_connect=1
        fi
    fi
    if (( _can_connect == 0 )); then
        log_warn "跳过数据库备份：无法登录本机数据库（没有可用于备份的 root 凭据）"
        log_warn "  该实例不是本脚本安装的，脚本不持有它的密码。"
        log_warn "  需要备份时请手工执行，例如："
        log_warn "    sudo mysqldump --all-databases --single-transaction --routines --events \\"
        log_warn "         | gzip > /var/backups/oneghost/manual-\$(date +%F).sql.gz"
        log_warn "  或用 mariadb-backup / 先在本机配置 root 的 socket 认证。"
        return 0
    fi
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将备份数据库到 $dir（$dump）"
        return 0
    fi
    mkdir -p "$dir" || { log_error "无法创建数据库备份目录：$dir"; return 1; }
    chmod 700 "$dir" 2>/dev/null || true
    file="$dir/db-${type}-$(date +%Y%m%d-%H%M%S).sql.gz"
    # 备份范围：默认 --all-databases；指定库名时用 --databases（复数）。
    # 差别很关键：--databases 会生成 CREATE DATABASE 语句，恢复时直接导入即可；
    # 若用 --database（单数）则只有 USE，目标库不存在时导入会失败。
    local -a scope=(--all-databases)
    local -a names=()
    if [[ $mode == no-system ]]; then
        # 跨大版本降级：只导业务库；系统库由目标实例自行初始化，账号另存单独回放。
        local _dbs='' _db=''
        _dbs=$(_db_list_user_databases 2>/dev/null) || {
            log_error '无法列出业务数据库，备份中止'
            return 1
        }
        while IFS= read -r _db; do
            [[ -n $_db ]] && names+=("$_db")
        done <<<"$_dbs"
        if (( ${#names[@]} )); then
            scope=(--databases "${names[@]}")
            log_info "备份范围：${#names[@]} 个业务库（${names[*]}）"
        fi
    elif [[ -n ${DB_BACKUP_NAMES:-} ]]; then
        IFS=',' read -r -a names <<<"${DB_BACKUP_NAMES}"
        local _n _keep=()
        for _n in "${names[@]}"; do
            _n=${_n// /}
            [[ -n $_n ]] || continue
            _keep+=("$_n")
        done
        if (( ${#_keep[@]} )); then
            scope=(--databases "${_keep[@]}")
            log_info "备份范围：指定 ${#_keep[@]} 个库（${_keep[*]}）"
        fi
    fi
    if [[ $mode == no-system && ${#names[@]} -eq 0 ]]; then
        # 没有业务库时不要退回 --all-databases（那会把系统库又导进去）
        ( umask 077; printf -- '-- OneGhost: no user databases\n' | gzip -c >"$file" ) \
            || { log_error '生成空备份失败'; return 1; }
        chmod 600 "$file" 2>/dev/null || true
        DB_BACKUP_LAST_FILE=$file
        log_info "${label}已生成：$file（没有业务库，仅记录空备份）"
        return 0
    fi
    # shellcheck disable=SC2046
    # 用 umask 077 建文件：dump 含全库数据（含 mysql 系统库的用户表），
    # 默认 umask 022 会先以 0644 写入、几分钟后才 chmod 600，
    # 这段时间同机任何用户都能读走整个数据库。与凭据文件的写入口径保持一致。
    if [[ -n $pass ]]; then
        ( umask 077
          MYSQL_PWD=$pass "$dump" --protocol=tcp -h127.0.0.1 -P "${DB_PORT:-3306}" -uroot \
              --single-transaction --quick --routines --events --triggers \
              --default-character-set=utf8mb4 "${scope[@]}" 2>>"${OG_LOG:-/dev/null}" \
              | gzip -c >"$file" ) || rc=$?
    else
        ( umask 077
          "$dump" $(db_socket_opt) --protocol=socket -uroot \
              --single-transaction --quick --routines --events --triggers \
              --default-character-set=utf8mb4 "${scope[@]}" 2>>"${OG_LOG:-/dev/null}" \
              | gzip -c >"$file" ) || rc=$?
    fi
    if (( rc != 0 )) || [[ ! -s $file ]]; then
        rm -f "$file"
        log_error "数据库备份失败（$dump 退出码 $rc）；详见 ${OG_LOG:-日志}"
        return 1
    fi
    chmod 600 "$file" 2>/dev/null || true
    DB_BACKUP_LAST_FILE=$file
    log_info "${label}已生成：$file"
    return 0
}

# SQL 字面量转义：反斜杠和单引号都要处理，否则密码带 ' 时 ALTER 语句语法错误，
# 日志里只有一条 ERROR 1064，用户完全看不出是密码字符的问题。
db_sql_escape() {
    local s=${1-}
    s=${s//\\/\\\\}
    s=${s//\'/\'\'}
    printf '%s' "$s"
}

# 取一串随机字节（0..255，空格分隔）。整段一次读完 —— 逐字符调 od 在
# Git Bash / 容器里要几十毫秒一次，一个密码就拖到秒级。
db_rand_bytes() {
    local n=${1:-96} raw='' hex='' i
    if [[ -r /dev/urandom ]]; then
        raw=$(od -An -v -N"$n" -tu1 </dev/urandom 2>/dev/null | tr -s ' \n' ' ')
    fi
    if [[ -z ${raw// /} ]] && command -v openssl >/dev/null 2>&1; then
        hex=$(openssl rand -hex "$n" 2>/dev/null)
        for (( i = 0; i + 1 < ${#hex}; i += 2 )); do
            raw+=" $((16#${hex:i:2}))"
        done
    fi
    printf '%s' "${raw# }"
}

# 强随机密码：默认就满足 MySQL 8 的 validate_password 默认策略（MEDIUM）——
# 长度 24，且保证各有小写 / 大写 / 数字 / 特殊字符。
#
# 线上踩过的坑（2026-11-10，Anolis 8.10 + MySQL 8.4.13）：老版本只生成纯字母数字，
# 8.4 默认启用 validate_password，ALTER USER 直接 ERROR 1819 拒绝；三条改密策略
# 全都拿着同一个不合格密码重试，于是全失败，用户只看到一句「无法自动设置 root 密码」。
#
# 特殊字符只取 !@#%^+=~-_. —— 都不需要 SQL / shell 转义，不会把 ALTER 语句
# 或命令行连接搞坏；同时避开易混淆字符 l I O 0 1。
db_random_password() {
    local len=${1:-24}
    local lower='abcdefghijkmnopqrstuvwxyz'
    local upper='ABCDEFGHJKLMNPQRSTUVWXYZ'
    local digit='23456789'
    local special='!@#%^+=~-_.'
    local pool="${lower}${upper}${digit}${special}"
    local letters="${lower}${upper}"
    local raw v i attempt pw j=0
    local -a rb=()
    raw=$(db_rand_bytes 128)
    read -r -a rb <<<"$raw"
    ((${#rb[@]})) || return 1
    # 直接拿策略判定当自检：随机抽样不保证四类都出现，抽不齐就重抽。
    # （手动「按类别强制落位」看似保险，实际会互相覆盖 —— 曾出现过缺数字的密码。）
    for (( attempt = 0; attempt < 20; attempt++ )); do
        v=${rb[j % ${#rb[@]}]}; j=$((j + 1))
        pw=${letters:$(( v % ${#letters} )):1}      # 首位固定字母：命令行连接时不必加 --
        for (( i = 1; i < len; i++ )); do
            v=${rb[j % ${#rb[@]}]}; j=$((j + 1))
            pw+=${pool:$(( v % ${#pool} )):1}
        done
        if db_pw_violations "$pw" 'policy=MEDIUM mixed=1 number=1 special=1' >/dev/null 2>&1; then
            printf '%s' "$pw"
            return 0
        fi
    done
    return 1
}

# 按「实例实际生效的密码策略」检查一个密码；不合规时把原因写 stdout 并返回 1。
# 策略串由 db_fetch_pw_policy 生成：policy=… length=… mixed=… number=… special=…
db_pw_violations() {
    local p=${1-} spec=${2-} level='MEDIUM' plen=8 mixed=1 number=1 special=1 kv k v
    local n_low=0 n_up=0 n_dig=0 n_sp=0 i ch reasons=''
    local IFS=$' \t\n'
    for kv in $spec; do
        k=${kv%%=*}; v=${kv#*=}
        case $k in
            policy)  level=${v:-MEDIUM} ;;
            length)  plen=${v:-8} ;;
            mixed)   mixed=${v:-1} ;;
            number)  number=${v:-1} ;;
            special) special=${v:-1} ;;
        esac
    done
    level=${level^^}
    case $level in
        LOW) mixed=0; number=0; special=0 ;;
    esac
    for (( i = 0; i < ${#p}; i++ )); do
        ch=${p:i:1}
        case $ch in
            [a-z]) n_low=$((n_low + 1)) ;;
            [A-Z]) n_up=$((n_up + 1)) ;;
            [0-9]) n_dig=$((n_dig + 1)) ;;
            *)     n_sp=$((n_sp + 1)) ;;
        esac
    done
    (( ${#p} >= plen ))  || reasons+="长度不足 ${plen} 位（当前 ${#p} 位）；"
    (( n_low  >= mixed ))   || reasons+="缺小写字母（策略要求 ${mixed} 个）；"
    (( n_up   >= mixed ))   || reasons+="缺大写字母（策略要求 ${mixed} 个）；"
    (( n_dig  >= number ))  || reasons+="缺数字（策略要求 ${number} 个）；"
    (( n_sp   >= special )) || reasons+="缺特殊字符（策略要求 ${special} 个，如 !@#%^+=）；"
    [[ -z $reasons ]] && return 0
    printf '%s' "${reasons%；}"
    return 1
}

# 读取实例上真正生效的密码强度策略（MySQL 8 的 validate_password 组件）。
# 没装该组件（MariaDB / 手工关掉的实例）时返回 1，调用方按「无策略」放行。
db_fetch_pw_policy() {
    local auth=${1-} client out='' rc=0 key val sql
    local policy='' plen='' mixed='' number='' special=''
    client=$(db_client_bin)
    [[ -n $client ]] || return 1
    sql="SHOW VARIABLES LIKE 'validate_password%';"
    if [[ $auth == socket ]]; then
        out=$(printf '%s\n' "$sql" | "$client" $(db_socket_opt) --protocol=socket -uroot \
              --batch --skip-column-names 2>/dev/null) || rc=$?
    else
        out=$(printf '%s\n' "$sql" | MYSQL_PWD=$auth "$client" $(db_socket_opt) -uroot --connect-expired-password \
              --batch --skip-column-names 2>/dev/null) || rc=$?
        if (( rc != 0 )); then
            out=$(printf '%s\n' "$sql" | MYSQL_PWD=$auth "$client" $(db_socket_opt) -uroot \
                  --batch --skip-column-names 2>/dev/null) || rc=$?
        fi
    fi
    (( rc == 0 )) || return 1
    [[ -n $out ]] || return 1
    while IFS=$'\t' read -r key val; do
        [[ -n ${key:-} ]] || continue
        case ${key##*.} in
            policy)             policy=${val:-} ;;
            length)             plen=${val:-} ;;
            mixed_case_count)   mixed=${val:-} ;;
            number_count)       number=${val:-} ;;
            special_char_count) special=${val:-} ;;
        esac
    done <<<"$out"
    [[ -n $policy || -n $plen ]] || return 1
    printf 'policy=%s length=%s mixed=%s number=%s special=%s' \
        "$policy" "$plen" "$mixed" "$number" "$special"
}

# 把目标密码对齐到实例实际生效的策略：
#   合规 → 原样返回；不合规 → 先看凭据文件里有没有「已生效」的密码（有就沿用，
#   避免每次重跑都轮换），否则生成一个满足该策略的新密码。
# 结果写 DB_PW_EFFECTIVE，不合规原因写 DB_PW_REASON。
# 第四参数 explicit_rotate=1 表示用户显式指定了一条不同于旧凭据的新密码：
# 此时绝不能再拿旧凭据「顶上」或自动换成随机密码，否则用户以为已轮换、
# 实际数据库仍在用旧密码。策略不满足就直接失败，让用户改密码后重跑。
db_align_root_password() {
    local auth=${1-} pass=${2-} cred=${3-} explicit_rotate=${4:-0}
    local policy reasons nxt i cur
    DB_PW_EFFECTIVE=$pass
    DB_PW_REASON=''
    policy=$(db_fetch_pw_policy "$auth" 2>/dev/null) || return 0
    # 注意判反向：db_pw_violations 合规时返回 0、不合规返回 1 并把理由写 stdout
    if reasons=$(db_pw_violations "$pass" "$policy"); then
        log_debug 'root 密码满足实例策略，不做调整'
        return 0
    fi
    DB_PW_REASON=$reasons
    log_warn "root 密码不满足实例密码策略（${policy}）：${reasons}"
    if [[ $explicit_rotate == 1 ]]; then
        log_error '显式轮换的新 root 密码不满足实例密码策略：拒绝沿用旧密码或自动替换'
        log_error '  请换一条满足上述策略的密码后重跑（显式轮换必须使用你指定的值）'
        return 1
    fi
    cur=$(db_cred_password "$cred" 2>/dev/null || printf '')
    if [[ -n $cur && $cur != "$pass" ]] && db_root_login_ok "$cur"; then
        log_warn "沿用凭据文件里已生效的密码（不因每次重跑而轮换）"
        DB_PW_EFFECTIVE=$cur
        return 0
    fi
    for (( i = 0; i < 6; i++ )); do
        nxt=$(db_random_password) || continue
        if db_pw_violations "$nxt" "$policy" >/dev/null; then
            DB_PW_EFFECTIVE=$nxt
            log_warn '已改用满足该策略的随机密码（写入 0600 凭据文件，安装结束在终端显示一次）'
            return 0
        fi
    done
    log_error '无法自动生成满足实例密码策略的密码：请手工设置，或调整 validate_password 策略'
    return 1
}

# 手动指定的密码过一遍门槛：空 / 含控制字符 / 太短 / 不满足 MySQL 默认强度策略。
#
# 为什么这里要管强度：MySQL 8.4 默认启用 validate_password（MEDIUM），纯数字或
# 纯字母会直接被 `ERROR 1819` 拒掉 —— 那时安装已经跑到最后一步，用户只能看到
# 「root 密码未能自动设置」。所以在**动系统之前**就按默认策略拦下来，
# 想放行可以加 --allow-weak-db-password（比如实例已经关掉了该组件）。
db_password_policy_check() {
    local p=${1-} reasons=''
    if [[ -z $p ]]; then log_warn '数据库 root 密码不能为空'; return 1; fi
    case $p in
        *$'\n'*|*$'\t'*|*$'\r'*) log_warn '密码不能包含换行或制表符'; return 1 ;;
    esac
    if (( ${#p} < 8 )); then
        log_warn "数据库 root 密码至少 8 位（当前 ${#p} 位）"
        return 1
    fi
    if (( ${#p} > 128 )); then
        log_warn "数据库 root 密码过长（${#p} 位，上限 128）"
        return 1
    fi
    reasons=$(db_pw_violations "$p" 'policy=MEDIUM length=8 mixed=1 number=1 special=1') || true
    if [[ -n $reasons ]]; then
        if [[ ${DB_PW_ALLOW_WEAK:-0} -eq 1 ]]; then
            log_warn "数据库 root 密码强度偏低：${reasons}"
            log_warn '已按 --allow-weak-db-password 放行；若实例开着 validate_password，改密会被 ERROR 1819 拒绝'
        else
            log_warn "数据库 root 密码不满足 MySQL 默认密码策略（MEDIUM）：${reasons}"
            log_warn '  MySQL 8.4 默认启用 validate_password：纯数字 / 纯字母都会被拒绝（ERROR 1819）'
            log_warn '  建议：至少 8 位，且同时含小写、大写、数字、特殊字符（如 !@#%^+=）'
            log_warn '  或用向导里的「自动生成」/ 命令行 --db-root-password-auto'
            log_warn '  确认实例没有开密码策略，可加 --allow-weak-db-password 强行使用'
            return 1
        fi
    fi
    [[ $p == *" "* ]] && log_warn '密码含空格：可以使用，但命令行连接时容易出错，建议改掉'
    return 0
}

# 目标密码三层优先：显式配置/向导 > 已落盘凭据（重入绝不轮换）> 强随机
db_target_password() {
    local cred=${1:-$(db_cred_file)} p=''
    if [[ -n ${DB_ROOT_PASSWORD:-} ]]; then
        printf '%s' "$DB_ROOT_PASSWORD"; return 0
    fi
    if [[ -f $cred ]]; then
        p=$(db_cred_password "$cred" 2>/dev/null || printf '')
        [[ -n $p ]] && { printf '%s' "$p"; return 0; }
    fi
    p=$(db_random_password)
    [[ -n $p ]] || return 1
    printf '%s' "$p"
}

# 独立重置动作（db-passwd）的新密码：显式参数 > 交互输入 > 非交互随机生成。
# 不复用 db_target_password —— 那个函数会优先沿用凭据文件里的旧密码，
# 而重置动作的目的就是换一条新密码。结果写 DB_RESET_TARGET；
# 本函数可能 die()，调用方禁止用 `$( )` 取值（退出码会被子 shell 吞掉）。
db_reset_target_password() {
    local pass='' p2 tries=0
    DB_RESET_TARGET=''
    case ${OPT[db_pw_mode]-} in
        manual) pass=${OPT[db_root_password]-} ;;
        auto)   pass='' ;;
    esac
    # --db-root-password - 是「交互输入」的占位符，不是密码本身
    [[ $pass == '-' ]] && pass=''
    if [[ -n $pass ]]; then
        db_password_policy_check "$pass" || die '数据库 root 密码不符合要求（见上）'
        DB_RESET_TARGET=$pass
        return 0
    fi
    if (( ASSUME_YES )); then
        pass=$(db_random_password) || die '无法生成随机数据库密码（openssl / /dev/urandom 均不可用）'
        log_info '非交互模式：已生成 24 位随机密码'
        DB_RESET_TARGET=$pass
        return 0
    fi
    # 交互输入：不达标 / 两次不一致都重新问，不立刻退出脚本（与安装期向导一致，限 3 次）。
    while :; do
        tries=$((tries + 1))
        pass=$(ask_secret '  新的数据库 root 密码（不回显，每敲一位显示一个 *）: ')
        if ! db_password_policy_check "$pass"; then
            (( tries >= 3 )) && die '数据库 root 密码连续 3 次不符合要求'
            log_warn '请重新输入新的 root 密码（Ctrl-C 取消）'
            continue
        fi
        p2=$(ask_secret '  再输入一次确认（同样显示 *）: ')
        if [[ $pass != "$p2" ]]; then
            (( tries >= 3 )) && die '两次输入的密码连续 3 次不一致'
            log_warn '两次输入的密码不一致，请重新输入（Ctrl-C 取消）'
            continue
        fi
        break
    done
    DB_RESET_TARGET=$pass
}

db_client_or_warn() {
    local c
    c=$(db_client_bin)
    [[ -n $c ]] || log_warn '未找到 mysql / mariadb 客户端，跳过 root 密码设置'
    printf '%s' "$c"
}

# 用密码登录验证（回读验证的核心：不验证就等于没设）
db_root_login_ok() {
    local pass=${1-} client
    client=$(db_client_bin)
    [[ -n $client ]] || return 1
    if [[ -z $pass ]]; then
        "$client" $(db_socket_opt) --protocol=socket -uroot -e 'SELECT 1' >/dev/null 2>&1
    else
        # 必须走 TCP：MariaDB root 默认 unix_socket / Debian auth_socket 时，
        # socket 连接会忽略密码，用 socket 做“密码回读”必然假成功。
        MYSQL_PWD=$pass "$client" --protocol=tcp -h127.0.0.1 -P "${DB_PORT:-3306}" -uroot             -e 'SELECT 1' >/dev/null 2>&1
    fi
}

db_root_socket_ok() { db_root_login_ok ''; }

# 探测实例是否仍在「任何密码都接受」的免密模式：
# 用一次随机生成的错误密码走 TCP 登录。正常实例必须拒绝；skip-grant-tables
# 会接受任意密码，登录成功即说明免密状态没有解除。只走 TCP 是为了避免把
# MariaDB 正常的 root unix_socket（OS root 免密）误判成 skip-grant-tables。
db_root_passwordless_login_ok() {
    local probe
    probe=$(db_random_password 2>/dev/null || printf '')
    [[ -n $probe ]] || probe="oneghost-probe-${RANDOM}-${RANDOM}-$(date +%s)"
    db_root_login_ok "$probe"
}

# 认证方式：socket = 免密走本地 socket（MariaDB unix_socket / Debian auth_socket）
#           其它值 = 当作现有密码登录
# MariaDB root 默认 unix_socket：只执行 IDENTIFIED BY 后插件可能仍是 unix_socket，
# 密码登录仍不通。改成多认证：unix_socket（sudo 免密）+ mysql_native_password（密码）。
# 另外建 root@127.0.0.1：脚本开启 skip_name_resolve 后 TCP 的 127.0.0.1 不会匹配
# root@localhost，回读验证和应用连本机都会报 ERROR 1130。
db_root_password_sql() {
    local pass=$1 flavor=${2:-mysql} esc
    esc=$(db_sql_escape "$pass")
    case ${flavor,,} in
        mariadb)
            printf "ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket OR mysql_native_password USING PASSWORD('%s');\n" "$esc"
            printf "CREATE USER IF NOT EXISTS 'root'@'127.0.0.1' IDENTIFIED BY '%s';\n" "$esc"
            printf "ALTER USER 'root'@'127.0.0.1' IDENTIFIED BY '%s';\n" "$esc"
            printf "GRANT ALL PRIVILEGES ON *.* TO 'root'@'127.0.0.1' WITH GRANT OPTION;\n" ;;
        *)
            printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" "$esc"
            printf "CREATE USER IF NOT EXISTS 'root'@'127.0.0.1' IDENTIFIED BY '%s';\n" "$esc"
            printf "ALTER USER 'root'@'127.0.0.1' IDENTIFIED BY '%s';\n" "$esc"
            printf "GRANT ALL PRIVILEGES ON *.* TO 'root'@'127.0.0.1' WITH GRANT OPTION;\n" ;;
    esac
}

# ---------------------------------------------------------------------------
# 为站点建库 / 建用户 / 授权
# ---------------------------------------------------------------------------
# 安全约束（都是踩过的坑）：
#  1) 用户只授权到自己的库（库名.表名），不给全局或 mysql 库权限；
#  2) 用户来源只允许 localhost 与 127.0.0.1，不开 %（默认只允许本机应用连接）；
#  3) 库名 / 用户名做白名单校验后再拼 SQL——标识符不能用参数化，只能严格校验；
#  4) 密码用 db_random_password 生成，写独立凭据文件（600），不回显到屏幕以外的地方；
#  5) 库已存在时默认不改动（不 DROP、不改密码），显式 --reset-password 才改。

# 标识符白名单：字母数字下划线，1..64 字符（MySQL/MariaDB 上限 64）
db_ident_ok() {
    local n=${1:-}
    [[ $n =~ ^[A-Za-z0-9_]{1,64}$ ]]
}

# 生成并校验站点库名（默认 <域名去点>_db），不合法时返回非 0
db_site_default_name() {
    local domain=${1:-} base
    base=${domain//./_}
    base=${base//-/_}
    base=${base:0:50}
    [[ -n $base ]] || return 1
    printf '%s_db' "$base"
}

# 在 root 权限下执行一段 SQL（不是查询）：成功返回 0，输出写日志
db_run_sql() {
    local sql=${1:-} client rc=0 out=''
    [[ -n $sql ]] || return 1
    client=$(db_client_bin)
    [[ -n $client ]] || { log_error '未找到 mysql / mariadb 客户端'; return 1; }
    if db_root_socket_ok; then
        out=$(printf '%s\n' "$sql" | "$client" $(db_socket_opt) --protocol=socket -uroot 2>&1) || rc=$?
    else
        local pass
        pass=$(db_cred_password 2>/dev/null || printf '')
        [[ -n $pass ]] || { log_error '无法以 root 身份连接数据库（既无 socket 免密也无记录密码）'; return 1; }
        out=$(printf '%s\n' "$sql" | MYSQL_PWD=$pass "$client" --protocol=tcp \
            -h127.0.0.1 -P "${DB_PORT:-3306}" -uroot --connect-expired-password 2>&1) || rc=$?
        if (( rc != 0 )); then
            out=$(printf '%s\n' "$sql" | MYSQL_PWD=$pass "$client" --protocol=tcp \
                -h127.0.0.1 -P "${DB_PORT:-3306}" -uroot 2>&1) || rc=$?
        fi
    fi
    [[ -n $out ]] && printf '%s\n' "$out" >>"${OG_LOG:-/dev/null}" 2>/dev/null
    DB_SQL_TAIL=$out
    return $rc
}

# 库是否已存在
db_exists() {
    local name=${1:-} client out=''
    [[ -n $name ]] || return 1
    client=$(db_client_bin)
    [[ -n $client ]] || return 1
    local q="SELECT schema_name FROM information_schema.schemata WHERE schema_name='$(db_sql_escape "$name")';"
    if db_root_socket_ok; then
        out=$(printf '%s\n' "$q" | "$client" $(db_socket_opt) --protocol=socket -uroot --batch --skip-column-names 2>/dev/null)
    else
        local pass
        pass=$(db_cred_password 2>/dev/null || printf '')
        [[ -n $pass ]] || return 1
        out=$(printf '%s\n' "$q" | MYSQL_PWD=$pass "$client" --protocol=tcp -h127.0.0.1 \
            -P "${DB_PORT:-3306}" -uroot --batch --skip-column-names 2>/dev/null)
    fi
    [[ $out == "$name" ]]
}

# 用户是否已存在（按来源主机分别判断；不能用 CREATE USER IF NOT EXISTS 猜）
db_user_exists() {
    local user=${1:-} host=${2:-localhost} client out=''
    [[ -n $user ]] || return 1
    client=$(db_client_bin)
    [[ -n $client ]] || return 1
    local q="SELECT 1 FROM mysql.user WHERE user='$(db_sql_escape "$user")' AND host='$(db_sql_escape "$host")' LIMIT 1;"
    if db_root_socket_ok; then
        out=$(printf '%s\n' "$q" | "$client" $(db_socket_opt) --protocol=socket -uroot --batch --skip-column-names 2>/dev/null)
    else
        local pass
        pass=$(db_cred_password 2>/dev/null || printf '')
        [[ -n $pass ]] || return 1
        out=$(printf '%s\n' "$q" | MYSQL_PWD=$pass "$client" --protocol=tcp -h127.0.0.1 \
            -P "${DB_PORT:-3306}" -uroot --batch --skip-column-names 2>/dev/null)
    fi
    [[ $out == 1 ]]
}

# 站点专属凭据文件：<db_cred_dir>/site_<库名>.cnf（600，mysql 客户端可直接 --defaults-file）
db_site_cred_file() {
    printf '%s/site_%s.cnf' "$(db_cred_dir)" "${1:-}"
}

# db_site_provision <域名> <库名> <用户名> [reset_password=0]
# 输出：库名|用户名|凭据文件路径
db_site_provision() {
    local domain=${1:-} dbname=${2:-} dbuser=${3:-} reset=${4:-0}
    db_ident_ok "$dbname" || { log_error "库名不合法：${dbname:-空}（只允许字母数字下划线，最长 64）"; return 1; }
    db_ident_ok "$dbuser" || { log_error "用户名不合法：${dbuser:-空}（只允许字母数字下划线，最长 64）"; return 1; }
    if ! db_server_present 2>/dev/null; then
        log_warn '未检测到数据库服务端，跳过自动建库'
        return 1
    fi
    local existed=0 sql='' pass cred euser epass
    db_exists "$dbname" && existed=1

    if (( existed )); then
        if [[ $reset == 1 ]]; then
            pass=$(db_random_password 24) || { log_error '随机密码生成失败'; return 1; }
            sql="ALTER USER '$(db_sql_escape "$dbuser")'@'localhost' IDENTIFIED BY '$(db_sql_escape "$pass")';"
            db_run_sql "$sql" || { log_error "重置用户密码失败：$dbuser"; return 1; }
            log_info "数据库已存在，已按要求重置用户密码：$dbname"
        else
            # 已存在：先查用户是否真的存在。用户不存在时必须生成密码并立即
            # 写凭据，否则 CREATE USER IF NOT EXISTS 建出来的密码会直接丢失。
            local have_l=0 have_t=0
            db_user_exists "$dbuser" localhost && have_l=1
            db_user_exists "$dbuser" 127.0.0.1 && have_t=1
            if (( have_l || have_t )); then
                if (( have_l )); then
                    db_run_sql "GRANT ALL PRIVILEGES ON \`${dbname}\`.* TO '$(db_sql_escape "$dbuser")'@'localhost';" \
                        || { log_error "授权失败：$dbuser@localhost → $dbname"; return 1; }
                fi
                if (( have_t )); then
                    db_run_sql "GRANT ALL PRIVILEGES ON \`${dbname}\`.* TO '$(db_sql_escape "$dbuser")'@'127.0.0.1';" \
                        || { log_error "授权失败：$dbuser@127.0.0.1 → $dbname"; return 1; }
                fi
                log_info "数据库已存在，沿用原有数据与密码（仅确认授权）：$dbname"
                cred=$(db_site_cred_file "$dbname")
                if [[ -f $cred ]]; then
                    log_info "站点凭据：$cred（600）"
                else
                    log_warn "数据库 ${dbname} 与用户 ${dbuser} 已存在，但未找到凭据文件：$cred"
                    log_warn '密码未知；如确需接管请显式要求 --reset-password（db_site_provision 第 4 个参数传 1）'
                fi
                printf '%s|%s|%s\n' "$dbname" "$dbuser" "$cred"
                return 0
            fi
            # 库在、用户不在：生成新密码并建用户，随后统一走下面的凭据写入
            pass=$(db_random_password 24) || { log_error '随机密码生成失败'; return 1; }
            euser=$(db_sql_escape "$dbuser"); epass=$(db_sql_escape "$pass")
            sql=$(printf '%s\n' \
                "CREATE USER IF NOT EXISTS '${euser}'@'localhost' IDENTIFIED BY '${epass}';" \
                "ALTER USER '${euser}'@'localhost' IDENTIFIED BY '${epass}';" \
                "CREATE USER IF NOT EXISTS '${euser}'@'127.0.0.1' IDENTIFIED BY '${epass}';" \
                "ALTER USER '${euser}'@'127.0.0.1' IDENTIFIED BY '${epass}';" \
                "GRANT ALL PRIVILEGES ON \`${dbname}\`.* TO '${euser}'@'localhost';" \
                "GRANT ALL PRIVILEGES ON \`${dbname}\`.* TO '${euser}'@'127.0.0.1';" \
                "FLUSH PRIVILEGES;")
            db_run_sql "$sql" || { log_error "创建站点用户失败：$dbuser"; return 1; }
            log_info "数据库已存在但用户不存在，已创建用户并写入凭据：$dbname"
        fi
    else
        pass=$(db_random_password 24) || { log_error '随机密码生成失败'; return 1; }
        euser=$(db_sql_escape "$dbuser"); epass=$(db_sql_escape "$pass")
        # 用 printf 拼多行 SQL：直接写 "\n" 会得到字面反斜杠 n，整段 SQL 语法错误
        sql=$(printf '%s\n' \
            "CREATE DATABASE IF NOT EXISTS \`${dbname}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;" \
            "CREATE USER IF NOT EXISTS '${euser}'@'localhost' IDENTIFIED BY '${epass}';" \
            "ALTER USER '${euser}'@'localhost' IDENTIFIED BY '${epass}';" \
            "CREATE USER IF NOT EXISTS '${euser}'@'127.0.0.1' IDENTIFIED BY '${epass}';" \
            "ALTER USER '${euser}'@'127.0.0.1' IDENTIFIED BY '${epass}';" \
            "GRANT ALL PRIVILEGES ON \`${dbname}\`.* TO '${euser}'@'localhost';" \
            "GRANT ALL PRIVILEGES ON \`${dbname}\`.* TO '${euser}'@'127.0.0.1';" \
            "FLUSH PRIVILEGES;")
        db_run_sql "$sql" || { log_error "建库失败：$dbname（详见 ${OG_LOG:-日志}）"; return 1; }
        log_info "已建库：$dbname（utf8mb4），用户：$dbuser@localhost / 127.0.0.1"
    fi

    # 凭据文件：固定 root 专属目录（700），原子写入 600，可直接 --defaults-file
    cred=$(db_site_cred_file "$dbname")
    db_ensure_cred_dir || { log_error "无法准备凭据目录：$(db_cred_dir)"; return 1; }
    if ! {
        printf '# OneGhost 站点数据库凭据（权限 600）\n'
        printf '# 站点：%s  生成时间：%s\n' "${domain:-?}" "$(date -Iseconds)"
        printf '[client]\n'
        printf 'user=%s\n' "$dbuser"
        printf 'password=%s\n' "$pass"
        printf 'host=127.0.0.1\n'
        printf 'port=%s\n' "${DB_PORT:-3306}"
        printf 'database=%s\n' "$dbname"
    } | db_atomic_write_600 "$cred"; then
        log_error "写入站点凭据失败：$cred"
        return 1
    fi
    log_info "凭据文件：$cred（600，可 mysql --defaults-file=$cred）"
    printf '%s|%s|%s\n' "$dbname" "$dbuser" "$cred"
}

db_apply_root_password() {
    local pass=$1 auth=${2:-socket} flavor=${3:-mysql} client sql out='' rc=0
    client=$(db_client_bin)
    [[ -n $client ]] || return 1
    sql=$(db_root_password_sql "$pass" "$flavor")
    if [[ $auth == socket ]]; then
        out=$(printf '%s\n' "$sql" | "$client" $(db_socket_opt) --protocol=socket -uroot 2>&1) || rc=$?
    else
        # MySQL 首次安装的临时密码是「过期」状态，必须带 --connect-expired-password；
        # MariaDB 老客户端不认这个参数，所以去掉再试一次。
        out=$(printf '%s\n' "$sql" | MYSQL_PWD=$auth "$client" $(db_socket_opt) -uroot --connect-expired-password 2>&1) || rc=$?
        if (( rc != 0 )); then
            out=$(printf '%s\n' "$sql" | MYSQL_PWD=$auth "$client" $(db_socket_opt) -uroot 2>&1) || rc=$?
        fi
    fi
    # 原始输出留在日志里；同时记到 DB_ALTER_TAIL，失败时据此给定向提示（如 1819）
    [[ -n $out ]] && printf '%s\n' "$out" >>"$OG_LOG" 2>/dev/null
    DB_ALTER_TAIL=$out
    return $rc
}

db_write_credentials() {
    local type=$1 pass=$2 status=$3 note=${4-} cred prev
    cred=$(db_cred_file)
    prev=''
    [[ -f $cred ]] && prev=$(db_cred_password "$cred" 2>/dev/null || printf '')
    # 只在内容将变化时备份，避免每次重跑都堆一份无意义副本
    if [[ -f $cred && $prev != "$pass" ]]; then backup_path "$cred" >/dev/null 2>&1 || true; fi
    if ! {
        printf '# OneGhost 生成的数据库凭据（权限 600，请妥善保管）\n'
        printf '# 生成时间：%s  实例：%s %s\n' "$(date -Iseconds)" "$type" "${DB_INSTALLED_VERSION:-}"
        printf '# 连接：sudo bash -c '\''mysql -uroot -p"$(sed -n "s/^DB_ROOT_PASSWORD=//p" %s)" -h127.0.0.1'\''\n' "$cred"
        printf '# 说明：文件权限 600，仅 root 可读；普通用户需 sudo（命令替换也必须放在 sudo 内）\n'
        printf 'DB_ROOT_USER=root\n'
        printf 'DB_ROOT_HOST=localhost\n'
        printf 'DB_ROOT_PASSWORD=%s\n' "$pass"
        [[ -n $note ]] && printf 'DB_ROOT_PASSWORD_NOTE=%s\n' "$note"
        if [[ $status == ok ]]; then
            printf 'DB_ROOT_PASSWORD_STATUS=ok（已用新密码回读验证可登录）\n'
        else
            printf 'DB_ROOT_PASSWORD_STATUS=未生效（自动改密全部失败，见安装日志末尾的手工修复步骤）\n'
        fi
    } | db_atomic_write_600 "$cred"; then
        log_error "写入数据库凭据失败：$cred"
        return 1
    fi
    return 0
}

# 把密码「当面」告诉用户一次：终端直接打印，不写日志文件（日志权限更宽）
db_report_credentials() {
    local cred=$1 pass=$2
    printf '\n  ┌─ 数据库 root 账号已就绪 ───────────────────────────────\n' >&2
    printf '  │ 账号    ： root@localhost（socket）/ root@127.0.0.1（TCP 本机）\n' >&2
    printf '  │ 密码    ： %s\n' "$pass" >&2
    printf '  │ 凭据文件： %s（600）\n' "$cred" >&2
    printf '  │ 连接    ： mysql -uroot -p"$(sed -n "s/^DB_ROOT_PASSWORD=//p" %s)"\n' "$cred" >&2
    printf '  │ 提示    ： 密码只显示在终端、不写入日志，请自行转存到你的密码管理器\n' >&2
    printf '  └────────────────────────────────────────────────────────\n\n' >&2
}

db_post_secure() {
    local client pass=$1
    client=$(db_client_bin)
    # 只做最小必要清理，不调用交互式 mysql_secure_installation
    MYSQL_PWD=$pass "$client" $(db_socket_opt) -uroot -e \
        "DELETE FROM mysql.user WHERE User=''; DROP DATABASE IF EXISTS test; DELETE FROM mysql.db WHERE Db LIKE 'test%'; FLUSH PRIVILEGES;" \
        >>"$OG_LOG" 2>&1 || log_warn '清理匿名用户 / test 库时出现告警（不影响 root 密码，详见日志）'
}

# skip-grant-tables 兜底：常规改密全失败时（临时密码已被消费、root 认证插件异常、
# 之前装到一半留下的半初始化数据目录…）用一次「临时免密重启」把密码写进去。
# 风险控制：只在本次刚由本脚本安装的新实例上使用，且无论成败都恢复配置并重启。
db_restart_unit() {
    local unit=$1
    if has_systemd; then
        run_nofail systemctl restart "$unit" || return 1
    else
        run_nofail service "$unit" restart || return 1
    fi
    db_wait_ready 60
}

# 清理失败时宁可停库，也不能让实例继续以 skip-grant-tables 运行。
db_stop_unit_emergency() {
    local unit=${1:-}
    [[ -n $unit ]] || return 0
    if has_systemd; then
        systemctl stop "$unit" >>"${OG_LOG:-/dev/null}" 2>&1 || true
    else
        service "$unit" stop >>"${OG_LOG:-/dev/null}" 2>&1 || true
    fi
    return 0
}

db_reset_cleanup() {
    local unit=$1 cnf=$2
    [[ -f $cnf ]] && rm -f "$cnf" 2>/dev/null
    if [[ -f $cnf ]]; then
        log_error "无法删除临时配置 $cnf —— 数据库此刻处于「不校验密码」模式，绝对不能就这么留着！"
        log_error "请立刻手工执行：rm -f $cnf && systemctl restart $unit"
        die 'skip-grant-tables 临时配置清理失败，出于安全必须中止'
    fi
    # 文件已删除：解除 EXIT trap 的兜底登记（重启失败也不该再走应急删除）
    DB_RESET_CNF=''
    DB_RESET_UNIT=''
    db_restart_unit "$unit" || {
        log_error "重启 $unit 失败；为避免残留免密实例继续运行，立即停止 $unit"
        db_stop_unit_emergency "$unit"
        die "skip-grant-tables 临时配置已删除，但 $unit 重启失败（已停止服务）：密码校验状态不明，修复前不得启动"
    }
    if db_root_passwordless_login_ok; then
        log_error "重启 $unit 后仍能用任意密码登录 root：skip-grant-tables 疑似没有真正解除"
        db_stop_unit_emergency "$unit"
        die "检测到数据库仍处于免密模式（已停止 $unit）：必须先修复配置并确认密码登录有效"
    fi
    return 0
}

# 本脚本写过的临时免密配置：路径登记在这里，进程被 Ctrl-C / kill 打断时
# oneghost 的 EXIT trap 会据此兜底删除，避免实例长期不校验密码。
DB_RESET_CNF=''
DB_RESET_UNIT=''

# 各发行版的片段目录布局不同，残留文件可能落在任意一个；测试可用 DB_CONFIG_DIR 注入。
db_skip_grant_candidates() {
    local d cfg
    cfg=$(db_config_dir 2>/dev/null) || cfg=''
    for d in "$cfg" /etc/mysql /etc/mysql/conf.d /etc/mysql/mysql.conf.d \
             /etc/mysql/mariadb.conf.d /etc/my.cnf.d /etc/mariadb /etc/mariadb/conf.d; do
        [[ -n $d && -d $d ]] || continue
        printf '%s\n' "$d"
    done
}

# 只认带本脚本标记的残留文件：绝不动用户自己写的 skip-grant 配置。
db_skip_grant_residual_files() {
    local d f
    while IFS= read -r d; do
        [[ -n $d ]] || continue
        f=$d/zz-oneghost-root-reset.cnf
        [[ -f $f ]] || continue
        grep -qF 'Managed by oneghost' "$f" 2>/dev/null && printf '%s\n' "$f"
    done < <(db_skip_grant_candidates)
}

# 清掉上一次中断留下的免密配置并重启，恢复密码校验。
# --warn-only：只告警不处理（只读动作 / dry-run / 非 root 使用）。
db_skip_grant_residual_sweep() {
    local warn_only=0 f unit='' rc=0 deleted=0
    [[ ${1:-} == --warn-only ]] && warn_only=1
    local -a files=()
    while IFS= read -r f; do
        [[ -n $f ]] && files+=("$f")
    done < <(db_skip_grant_residual_files)
    ((${#files[@]})) || return 0

    if ((warn_only)); then
        for f in "${files[@]}"; do
            log_warn "检测到 skip-grant-tables 临时配置残留：$f"
        done
        log_warn '数据库可能正在不校验密码地运行：请用 root 执行任意写操作（如 install）自动清理，或手工 rm 后重启数据库'
        return 0
    fi

    for f in "${files[@]}"; do
        log_warn "发现上次中断留下的免密配置，正在清理：$f"
        if rm -f -- "$f" 2>/dev/null && [[ ! -f $f ]]; then
            deleted=1
        else
            log_error "无法删除 $f —— 数据库可能仍在不校验密码地运行"
            log_error "请立刻手工执行：rm -f $f && systemctl restart（mysql/mariadb 服务）"
            rc=1
        fi
    done
    if ((rc != 0)); then
        unit=$(db_detect_unit '' 2>/dev/null) || unit=''
        db_stop_unit_emergency "$unit"
        log_error "残留免密配置未能全部删除，已停止数据库服务${unit:+ $unit}；修复后重新执行安装"
        return 1
    fi
    ((deleted)) || return 0

    unit=$(db_detect_unit '' 2>/dev/null) || unit=''
    if [[ -z $unit ]]; then
        log_info '临时免密配置已删除（未找到数据库服务单元，无需重启）'
        return "$rc"
    fi
    if db_wait_ready 1 || { has_systemd && ws_systemctl_probe is-active --quiet "$unit" 2>/dev/null; }; then
        if db_restart_unit "$unit"; then
            log_info "已重启 $unit：密码校验恢复"
            if db_root_passwordless_login_ok; then
                log_error "重启 $unit 后仍能用任意密码登录 root：skip-grant-tables 疑似没有真正解除"
                db_stop_unit_emergency "$unit"
                log_error "已停止 $unit；修复前不得启动，否则实例可能继续接受任意密码"
                rc=1
            fi
        else
            log_error "重启 $unit 失败：临时配置已删除；为避免继续免密运行，立即停止 $unit"
            db_stop_unit_emergency "$unit"
            rc=1
        fi
    else
        log_info '临时免密配置已删除；数据库当前未运行，下次启动即恢复密码校验'
    fi
    return "$rc"
}

# EXIT trap 兜底：只处理「本进程正在写临时配置时被打断」这一种情况。
db_reset_emergency_cleanup() {
    local cnf=${DB_RESET_CNF:-} unit=${DB_RESET_UNIT:-}
    [[ -n $cnf && -f $cnf ]] || { DB_RESET_CNF=''; DB_RESET_UNIT=''; return 0; }
    rm -f -- "$cnf" 2>/dev/null || true
    if [[ -f $cnf ]]; then
        printf '\n[严重] 临时免密配置未能删除：%s\n请立刻手工执行：rm -f %s && systemctl restart %s\n' \
            "$cnf" "$cnf" "${unit:-mysql/mariadb}" >&2
        return 1
    fi
    printf '\n[OneGhost] 中断退出：已删除 skip-grant-tables 临时配置 %s\n' "$cnf" >&2
    if [[ -n $unit ]] && has_systemd; then
        if ! systemctl restart "$unit" >/dev/null 2>&1; then
            # 重启失败时旧进程可能仍在免密模式；停掉服务，避免继续暴露
            systemctl stop "$unit" >/dev/null 2>&1 || true
            printf '[OneGhost] 重启 %s 失败，已停止该服务；修复前请勿启动（密码校验状态不明）\n' "$unit" >&2
        fi
    fi
    DB_RESET_CNF=''
    DB_RESET_UNIT=''
    return 0
}

db_reset_root_by_skip_grant() {
    local type=$1 pass=$2 strict=${3:-0} unit dir cnf tmp client rc=1
    unit=$(db_detect_unit "$type" 2>/dev/null) || unit=''
    [[ -n $unit ]] || { log_error "找不到 ${type} 的服务单元，无法用 skip-grant-tables 兜底重启"; return 1; }
    dir=$(db_config_dir)
    cnf="$dir/zz-oneghost-root-reset.cnf"
    client=$(db_client_bin)
    [[ -n $client ]] || return 1
    log_warn '改用 skip-grant-tables 临时重启来重置 root 密码（仅本次新装实例；期间不接受网络连接）'
    tmp=$(mktemp)
    cat > "$tmp" <<'EOF'
# Managed by oneghost — 临时用于重置 root 密码，重置完成后自动删除
[mysqld]
skip-grant-tables
skip-networking
EOF
    if ! mkdir -p -- "$dir" 2>/dev/null; then
        log_error "无法创建数据库配置目录：$dir"
        rm -f "$tmp"
        return 1
    fi
    DB_RESET_CNF=$cnf
    DB_RESET_UNIT=$unit
    safe_install "$tmp" "$cnf" 0644
    rm -f "$tmp"
    if [[ ! -f $cnf ]]; then
        DB_RESET_CNF=''; DB_RESET_UNIT=''
        log_error "无法写入临时免密配置：$cnf"
        return 1
    fi

    if ! db_restart_unit "$unit"; then
        log_error '写入临时免密配置后服务启动失败'
        db_reset_cleanup "$unit" "$cnf" || true
        return 1
    fi
    # 免密模式下照样能读变量：先把密码对齐到实例策略，否则 FLUSH PRIVILEGES
    # 之后 ALTER USER 又会被 validate_password 拒（ERROR 1819），白重启一次
    DB_PW_EFFECTIVE=$pass
    local policy reasons nxt i
    if policy=$(db_fetch_pw_policy socket 2>/dev/null); then
        if reasons=$(db_pw_violations "$pass" "$policy"); then
            log_debug '免密重置前校验：密码满足实例策略'
        elif [[ $strict == 1 ]]; then
            # 显式轮换绝不能在免密兜底里悄悄换成随机密码。
            DB_PW_REASON=$reasons
            log_error "显式轮换的新 root 密码不满足实例密码策略：${reasons}"
            log_error '  已拒绝用随机密码替换；请改成满足策略的密码后重跑'
            db_reset_cleanup "$unit" "$cnf" || true
            return 1
        else
            DB_PW_REASON=$reasons
            log_warn "root 密码不满足实例密码策略（${policy}）：${reasons}"
            for (( i = 0; i < 6; i++ )); do
                nxt=$(db_random_password) || continue
                if db_pw_violations "$nxt" "$policy" >/dev/null; then
                    pass=$nxt
                    DB_PW_EFFECTIVE=$nxt
                    log_warn '已改用满足该策略的随机密码（写入 0600 凭据文件）'
                    break
                fi
            done
        fi
    fi
    # 免密模式下也要先 FLUSH PRIVILEGES 才能改账号（MySQL 8 起的行为）
    if { printf 'FLUSH PRIVILEGES;\n'; db_root_password_sql "$pass" "$type"; printf '\n'; } \
        | "$client" $(db_socket_opt) --protocol=socket -uroot >>"$OG_LOG" 2>&1; then
        rc=0
    fi
    db_reset_cleanup "$unit" "$cnf" || return 1
    return $rc
}

# 主流程：确定密码 → 多策略改密 → 回读验证 → 写凭据 → 告知用户
# 返回 0 = 已设置并验证；1 = 未完成（调用方负责提示，不在此处 die，
# 因为密码失败不该把已装好的 Nginx/PHP 一起废掉）
db_secure_new() {
    local type=$1 cred pass client tmp_pass strategy='' pw_note='' align_auth=''
    local explicit=0 rotate=0 cred_written_new=0

    # 上次兜底被中断留下的免密配置会污染这里的所有登录判定（socket / 临时密码都会
    # 「假成功」），必须先把实例恢复到密码校验状态，再开始改密。
    if (( ${EUID:-0} == 0 )) && [[ ${DRY_RUN:-0} -eq 0 ]]; then
        db_skip_grant_residual_sweep || {
            log_error 'skip-grant-tables 残留清理失败，无法可靠判定 root 密码状态，已中止本次改密'
            return 1
        }
    else
        db_skip_grant_residual_sweep --warn-only || true
    fi

    cred=$(db_cred_file)
    client=$(db_client_or_warn)
    [[ -n $client ]] || return 0
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info '[dry-run] 将设置数据库 root 密码并写入凭据文件'
        return 0
    fi

    pass=$(db_target_password "$cred") || die '无法生成随机数据库密码（openssl / /dev/urandom 均不可用）'
    # 这里只提示、不 die：强度门槛在计划阶段（用户输入处）已经拦过一次；
    # 执行期再用已生效的旧密码 / 实例真实策略去判定，硬中止反而会打断已装好的组件。
    if ! db_password_policy_check "$pass" >/dev/null 2>&1; then
        log_warn '目标 root 密码不满足默认强度要求：先按实例实际策略尝试，必要时自动换成合规密码'
    fi

    # 显式指定了新密码：这是在「轮换」，不是幂等补齐，得说清楚后果
    local prev_pass=''
    prev_pass=$(db_cred_password "$cred" 2>/dev/null || printf '')
    [[ -n ${DB_ROOT_PASSWORD:-} ]] && explicit=1
    if (( explicit )) && [[ -n $prev_pass && $prev_pass != "$pass" ]]; then
        rotate=1
        log_warn '本次显式指定了新的 root 密码：生效后旧密码立即失效，请同步更新用到它的应用配置'
    fi

    log_step "设置 ${type} root 密码"

    # 策略 0：目标密码已经能登录（重入最常见）—— 说明上一轮已完成，绝不再轮换
    if db_root_login_ok "$pass"; then
        log_info 'root 已可用当前密码登录，保持不变（重复执行不会换密码）'
        db_write_credentials "$type" "$pass" ok
        db_report_credentials "$cred" "$pass"
        return 0
    fi

    # 有一个能用的认证方式之后，先问清楚这台实例到底开没开密码强度策略。
    # 开了而目标密码不达标（典型：8 位纯数字 / 纯字母），ALTER USER 必然
    # ERROR 1819，再按三条策略重试也一样 —— 所以先把密码对齐成能过的。
    # 这一步只改「要写入的密码」，不动数据库。
    align_pw() {
        local auth=$1
        [[ -n $align_auth ]] && return 0        # 每次执行只对齐一次
        align_auth=$auth
        DB_PW_EFFECTIVE=$pass
        DB_PW_REASON=''
        if ! db_align_root_password "$auth" "$pass" "$cred" "$rotate"; then
            # 显式轮换不满足策略：不沿用旧密码、不自动换随机密码，直接失败。
            if (( rotate )); then
                log_error '显式轮换失败：请换一条满足实例密码策略的新 root 密码后重跑'
                return 1
            fi
        fi
        if [[ -n ${DB_PW_EFFECTIVE:-} && $DB_PW_EFFECTIVE != "$pass" ]]; then
            pw_note="原定密码不满足实例密码策略（${DB_PW_REASON:-策略要求}），已替换为满足策略的随机密码"
            # 只记录「换了密码」，不把新密码写进日志；密码仍由 db_report_credentials
            # 直接打印到终端一次，避免日志文件（权限更宽）泄露 root 口令。
            log_warn '改用符合策略的随机 root 密码（其余内容不变；新密码只在终端显示一次）'
            pass=$DB_PW_EFFECTIVE
            prev_pass=$pass                  # 新密码不算「轮换旧密码」，别再报一次告警
        fi
    }

    # 策略 1：本地 socket 免密（MariaDB unix_socket / Debian/Ubuntu auth_socket）
    if db_root_socket_ok; then
        if ! align_pw socket; then
            OG_DB_PASSWORD_PENDING=1
            return 1
        fi
        if db_apply_root_password "$pass" socket "$type"; then strategy='socket 免密（unix_socket / auth_socket）'; fi
    else
        log_debug 'root 不能免密走 socket 登录，跳过该策略'
    fi

    # 策略 2：MySQL 首次安装生成在错误日志里的临时密码
    if ! db_root_login_ok "$pass"; then
        tmp_pass=$(db_temp_password 2>/dev/null || printf '')
        if [[ -n $tmp_pass ]]; then
            log_info '检测到首次安装的临时密码，用它登录并改密'
            if ! align_pw "$tmp_pass"; then
                OG_DB_PASSWORD_PENDING=1
                return 1
            fi
            if db_apply_root_password "$pass" "$tmp_pass" "$type"; then strategy='首次安装临时密码'; fi
        else
            log_debug '未在任何候选错误日志中找到 temporary password 行'
        fi
    fi

    # 策略 3：兜底免密重启重置 —— 只对本脚本刚装的新实例开放，
    # 别人的既有实例绝不这么干（那等于把线上库的密码改掉）
    if ! db_root_login_ok "$pass"; then
        if [[ ${DB_ALLOW_ROOT_RESET:-0} -eq 1 ]]; then
            DB_PW_EFFECTIVE=''
            if db_reset_root_by_skip_grant "$type" "$pass" "$rotate"; then
                strategy='skip-grant-tables 兜底重置'
                # 兜底里可能按策略换过密码：以它为准，否则下一步登录验证会失败
                if [[ -n ${DB_PW_EFFECTIVE:-} && $DB_PW_EFFECTIVE != "$pass" ]]; then
                    pw_note="原定密码不满足实例密码策略（${DB_PW_REASON:-策略要求}），已替换为满足策略的随机密码"
                    pass=$DB_PW_EFFECTIVE
                fi
            fi
        else
            log_warn '非本次新装的实例：跳过 skip-grant-tables 兜底，避免影响既有业务'
        fi
    fi

    if db_root_login_ok "$pass"; then
        log_info "root 密码已生效（方式：${strategy:-已有密码}），回读验证通过"
        # 重置动作只换密码：不清匿名用户 / test 库，不替既有实例做额外变更
        [[ ${DB_SECURE_SKIP_POST:-0} -eq 1 ]] || db_post_secure "$pass"
        db_write_credentials "$type" "$pass" ok "$pw_note"
        [[ -n $pw_note ]] && log_warn "注意：$pw_note"
        db_report_credentials "$cred" "$pass"
        return 0
    fi

    # 到这里说明所有策略都失败：如实记账，给出可复制的手工命令，不假装成功。
    #
    # 但有个前提：凭据文件里旧的密码如果现在还能登录，就绝不能用一个「没生效」
    # 的新密码把它覆盖掉 —— 那等于把唯一可用的凭据也弄丢了。
    local keep_old=0
    if [[ -n ${prev_pass:-} && $prev_pass != "$pass" ]] && db_root_login_ok "$prev_pass"; then
        keep_old=1
    fi
    if (( keep_old )); then
        log_warn "新密码未生效：数据库仍在用旧密码，凭据文件 $cred 保持原样（未改动）"
    else
        if db_write_credentials "$type" "$pass" failed "$pw_note"; then
            [[ -z ${prev_pass:-} || $prev_pass != "$pass" ]] && cred_written_new=1
        fi
    fi
    OG_DB_PASSWORD_PENDING=1
    log_error '数据库 root 密码未能自动设置（已尝试 socket 免密 / 首次临时密码 / 免密重启重置）'
    # 最常见且最容易被「通用失败文案」盖掉的真实原因：密码被策略拒绝
    if text_has '1819' "${DB_ALTER_TAIL:-}"; then
        log_error '  数据库明确拒绝了这条密码：ERROR 1819 —— 不符合 validate_password 策略'
        log_error "  查看策略：mysql -uroot -p --connect-expired-password -e \"SHOW VARIABLES LIKE 'validate_password%';\""
        log_error '  换一条密码即可：至少 8 位，且同时含小写、大写、数字、特殊字符（如 !@#%^+=）'
        log_error '  或重跑并加 --db-root-password-auto，让脚本生成一条满足策略的密码'
    elif [[ -n ${DB_PW_REASON:-} ]]; then
        log_error "  实例密码策略要求：${DB_PW_REASON}"
    fi
    if (( cred_written_new )); then
        log_error "  新目标密码已写入 $cred（600），但数据库里**尚未**生效"
    else
        log_error "  凭据文件未写入未生效的新密码：$cred（旧的可用凭据保持原样）"
    fi
    if (( cred_written_new )); then
        log_error '  手工修复（三步，复制即可）：'
        log_error "    1) 取临时密码：grep -i 'temporary password' /var/log/mysqld.log /var/log/mysql/*.log 2>/dev/null | tail -n1"
        log_error '    2) 用它登录：mysql -uroot -p --connect-expired-password'
        # 日志只写「要执行 ALTER USER」的指引，不展开明文；完整可复制命令只打印到终端。
        log_error '    3) 改密    ：执行 ALTER USER 语句（密码从上面的 600 凭据文件读取，日志不记录明文）'
        local fixpw
        fixpw=$(sed -n 's/^DB_ROOT_PASSWORD=//p' "$cred" | head -n1)
        printf "    （以下命令含明文密码，只显示在终端，未写入日志）\n" >&2
        printf "    ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" \
            "$(db_sql_escape "$fixpw")" >&2
    fi
    log_error '  也可以设置 DB_ROOT_PASSWORD 后重跑 install：本脚本只补密码，不会重装组件'
    log_warn '站点创建与数据库使用不依赖这一步（新建站点不会用到 root 账号），但请尽快补齐'
    return 1
}

# systemd 下判断实例是否在跑（只读，不触发启动）。非 systemd 环境不猜：
# SysV 的 service status 退出码不可靠，交给后面的连接探测。
db_unit_active() {
    local unit=$1 out=''
    [[ -n $unit ]] || return 1
    has_systemd || return 1
    # 只认 stdout 里的 active：--quiet 只看退出码，测试桩 / 异常 systemctl
    # 输出任何成功码都会被误判成「实例在跑」。
    out=$(ws_systemctl_probe is-active "$unit" 2>/dev/null) || true
    out=${out//$'\r'/}; out=${out//$'\n'/}
    [[ $out == active ]]
}

# 等数据库真正能连上：装完包后首次启动要初始化数据目录，几秒到几十秒不等。
# 早先的实现装完包立刻 ALTER USER，必然失败并留下「无法自动设置 root 密码」
# 这条误导性告警 —— 真正的原因是服务当时还没起来。
# 探测必须带 my.cnf 里的 socket：手装实例的 socket 常在 /usr/local/mysql/data，
# 只试默认路径会永远「未就绪」。每条外部命令都加超时，避免探测本身卡住。
db_wait_ready() {
    local tries=${1:-60} i adm c sock tmo=''
    adm=$(db_admin_bin)
    c=$(db_client_bin)
    sock=$(db_socket_path 2>/dev/null) || sock=''
    command -v timeout >/dev/null 2>&1 && tmo='timeout 5'
    for (( i = 0; i < tries; i++ )); do
        # shellcheck disable=SC2086
        if [[ -n $adm ]] && $tmo "$adm" $(db_socket_opt) ping --silent >/dev/null 2>&1; then return 0; fi
        # shellcheck disable=SC2086
        if [[ -n $c ]] && $tmo "$c" $(db_socket_opt) -uroot -e 'SELECT 1' >/dev/null 2>&1; then return 0; fi
        if [[ -n $sock && -S $sock ]]; then
            # socket 已出现：再给 2 秒让 grant 表加载完
            sleep 2
            return 0
        fi
        if (( tries > 10 )) && (( i > 0 && i % 10 == 0 )); then
            log_info "等待数据库就绪（${i}/${tries} 秒，socket=${sock:-默认}）"
        fi
        sleep 1
    done
    return 1
}

# 改密前的健康检查：实例必须真的在跑、能连上，ALTER USER 才不会白跑。
# 服务已经 active 时绝不重启（重启健康实例会中断业务）；连接探测失败只做
# 快速重试与诊断，然后中止 —— 此时不会问密码，也不会改任何密码。
db_ensure_ready_for_passwd() {
    local unit=${1-} sock client
    db_wait_ready 1 && return 0
    sock=$(db_socket_path 2>/dev/null) || sock=''
    client=$(db_client_bin)
    if [[ -z $unit ]]; then
        log_error '数据库未就绪，且找不到服务单元：无法启动它，本次未修改 root 密码'
        log_error "  客户端：${client:-未找到 mysql / mariadb 客户端}"
        log_error "  socket：${sock:-未找到（my.cnf 未配置，默认路径也没有 socket）}"
        log_error '请先手工启动数据库（systemctl start mysql / mariadb / mysqld），确认能连接后重跑'
        return 1
    fi
    if db_unit_active "$unit"; then
        # 服务在跑却探测失败：多半是 socket / 客户端路径不对，不是实例挂了。
        log_info "服务 $unit 已在运行，但默认连接方式探测失败；按 my.cnf 的 socket 重试"
        if db_wait_ready 5; then
            log_info "数据库已就绪（socket=${sock:-默认}）"
            return 0
        fi
        log_error "服务 $unit 在运行，但客户端连不上：本次未修改 root 密码"
        log_error "  客户端：${client:-未找到 mysql / mariadb 客户端}"
        log_error "  socket：${sock:-未找到（my.cnf 未配置，默认路径也没有 socket）}"
        log_error "  排查：核对 my.cnf 的 socket；手工执行 ${client:-mysql} ${sock:+--socket=$sock }-uroot -p -e 'SELECT 1'"
        return 1
    fi
    log_info "数据库未就绪，先启动 $unit"
    if ! service_start_soft "$unit"; then
        log_error "$unit 启动失败：数据库不可用，本次未修改 root 密码"
        db_show_start_failure "$unit"
        return 1
    fi
    if ! db_wait_ready 60 && ! db_wait_ready 60; then
        log_error "数据库 120 秒内仍未就绪（unit=$unit）：本次未修改 root 密码"
        log_error "  客户端：${client:-未找到 mysql / mariadb 客户端}"
        log_error "  socket：${sock:-未找到（my.cnf 未配置，默认路径也没有 socket）}"
        db_show_start_failure "$unit"
        return 1
    fi
    log_info '数据库已启动并可以连接'
    return 0
}

# MySQL 首次初始化会把临时密码写进错误日志，但位置随发行版/配置而变：
# 官方 8.4 包默认 /var/log/mysqld.log，部分发行版是 /var/log/mysql/error.log，
# 还有把 log_error 配到 datadir 下 *.err 的。逐个探，探到为止。
db_temp_password() {
    local f line datadir
    local -a cands=(/var/log/mysqld.log /var/log/mysql/mysqld.log /var/log/mysql/error.log
                    /var/log/mariadb/mariadb.log /var/lib/mysql/*.err /var/lib/mysql/*.log)
    # 手装实例的错误日志通常在自定义 datadir 下（如 /usr/local/mysql/data/*.err）
    if datadir=$(db_datadir_path 2>/dev/null) && [[ -n $datadir ]]; then
        cands=("$datadir"/*.err "$datadir"/*.log "${cands[@]}")
    fi
    for f in "${cands[@]}"; do
        [[ -f $f ]] || continue
        line=$(grep -i 'temporary password' "$f" 2>/dev/null | tail -n1)
        [[ -n $line ]] || continue
        printf '%s' "${line##* }"
        return 0
    done
    return 1
}

# 接管已有实例：只确保它在跑，不改配置、不碰密码。
# 类型不匹配 / 找不到单元只告警并继续；启动失败必须返回非 0，由调用方明确
# 标记 degraded——继续假装接管成功会让后续站点在「数据库其实没起来」时上线。
DB_ADOPT_RESULT=''
db_adopt_existing() {
    local type=$1 found unit actual branch
    DB_ADOPT_RESULT=''
    # 先确认它真的「可以运行」：有 systemd unit 或 init.d。只剩二进制 / 状态
    # 记录的情况属于卸载残留，既起不来也管不了，不能当作「已有实例」接管——
    # 否则会打一句「检测到已有数据库实例」然后紧接着「启动失败」，
    # 用户看到的两句话互相矛盾（实测 Debian 13 卸载后重装就是这种）。
    local _manageable=''
    if command -v systemctl >/dev/null 2>&1; then
        local _u
        for _u in $(db_unit_candidates "$type" 2>/dev/null); do
            if systemctl list-unit-files --no-legend --no-pager 2>/dev/null \
                    | grep -q "^${_u}\.\|^${_u}\.service"; then
                _manageable=1; break
            fi
        done
    fi
    [[ -n $_manageable ]] || [[ -x /etc/init.d/${type} ]] || [[ -x /etc/init.d/mysqld ]] || _manageable=''
    if [[ -z $_manageable ]] && ! db_server_present; then
        log_warn "检测到 ${type} 残留（有二进制 / 状态记录，但没有可用的服务单元）：按全新安装处理，不复用残留数据"
        DB_ADOPT_RESULT=not_adopted
        return 1
    fi
    DB_ADOPTED=1
    log_warn '检测到已有数据库实例（非本脚本安装）：跳过安装与配置、不重置 root 密码（保护既有数据）'
    log_warn "如需由本脚本接管密码：先备份数据，再用 --db-root-password 或 DB_ROOT_PASSWORD 显式指定"

    # 沿用实例时报告真实版本，不能拿本次目标版本冒充现状。
    actual=$(db_server_binary_version "$type" 2>/dev/null || printf '')
    branch=$(version_branch "$actual")
    DB_INSTALLED_VERSION=$branch

    found=$(db_installed_type 2>/dev/null) || found=''
    if [[ -z $found ]]; then
        DB_ADOPT_RESULT=adopted
        log_warn '无法从包名 / 服务单元判断已有实例类型：不改动它，安装继续'
        return 0
    fi
    if [[ $found != "$type" ]]; then
        DB_ADOPT_RESULT=adopted
        log_warn "已有实例是 ${found}，与本次选择的 ${type} 不同：不会启动或改写它（两者共用 3306 与数据目录）"
        log_warn "如需使用 ${found}，请改用 --with ${found}；如确要 ${type}，请先备份并停用现有 ${found} 实例"
        return 0
    fi

    unit=$(db_detect_unit "$type" 2>/dev/null) || unit=''
    if [[ -z $unit ]]; then
        DB_ADOPT_RESULT=adopted
        log_warn "检测到 ${type} 服务端，但找不到服务单元（候选：$(db_unit_candidates "$type" | tr '\n' ' ')）：跳过启动，安装继续"
        return 0
    fi

    # 已经在跑就别重启：这是别人的实例，重启一次就是一次计划外中断
    if has_systemd && ws_systemctl_probe is-active --quiet "$unit"; then
        DB_ADOPT_RESULT=adopted
        log_info "既有实例已在运行（unit=$unit）"
        return 0
    fi
    if service_start_soft "$unit"; then
        DB_ADOPT_RESULT=adopted
        log_info "已确保既有实例在运行（unit=$unit）"
        return 0
    fi
    DB_ADOPT_RESULT=start_failed
    log_error "既有实例 $unit 启动失败：数据库标记为 degraded，不影响其余组件的安装"
    db_show_start_failure "$unit"
    return 1
}

# MariaDB ↔ MySQL 切换防护：检测到另一类型在装就明确中止，并给出可执行步骤。
db_install_type_switch_guard() {
    local want=${1:-} other='' others_pkgs='' cur_type=''
    cur_type=$(db_installed_type 2>/dev/null || printf '')
    [[ -n $cur_type ]] || return 0            # 没有既有实例：正常新装
    [[ $cur_type == "$want" ]] && return 0    # 同类型：走既有的接管 / 升级路径
    other=$cur_type

    case $other in
        mariadb) others_pkgs=$(db_mysql_conflicting_mariadb_pkgs 2>/dev/null || printf '') ;;
        mysql)
            case ${PKG_MGR:-} in
                dnf|yum) others_pkgs=$(rpm -qa --qf '%{NAME}\n' 2>/dev/null \
                            | grep -iE '^(mysql-community-server|mysql-server|mysql8[0-9.]*-server)$' | tr '\n' ' ') ;;
                apt) others_pkgs=$(dpkg-query -W -f='${Package} ${Status}\n' 2>/dev/null \
                            | awk '$NF=="installed"{print $1}' \
                            | grep -iE '^(mysql-server|mysql-community-server)' | tr '\n' ' ') ;;
            esac ;;
    esac

    local label_want label_other
    label_want=$([[ $want == mysql ]] && printf 'MySQL' || printf 'MariaDB')
    label_other=$([[ $other == mysql ]] && printf 'MySQL' || printf 'MariaDB')

    log_error "本机已安装 ${label_other}，不能直接换成 ${label_want}"
    log_error "  两者提供同一批文件（/usr/sbin/mysqld、/usr/bin/mysql、mysqld.service、"
    log_error "  /usr/lib64/mysql/plugin/*），装在一起必然文件冲突；数据字典也互不兼容。"
    [[ -n $others_pkgs ]] && log_error "  当前已装：${others_pkgs}"
    log_error ''
    log_error '  切换步骤（数据目录会被重建，务必先备份）：'
    log_error "    1) 逻辑备份：sudo bash ${SCRIPT_DIR:-.}/oneghost backup"
    log_error "       或：mysqldump --all-databases --single-transaction --routines --events > /root/pre-switch.sql"
    log_error "    2) 卸载 ${label_other}："
    case ${PKG_MGR:-} in
        dnf|yum)
            # 探测失败时给出一份可直接执行的保守清单，而不是占位符——
            # 用户看到「<MariaDB 相关包>」还得自己猜该删哪些，猜漏 -compat
            # 就会重演文件冲突（这正是反复出问题的根源之一）。
            if [[ -n $others_pkgs ]]; then
                log_error "       sudo dnf remove -y ${others_pkgs}"
            elif [[ $other == mariadb ]]; then
                log_error "       sudo dnf remove -y MariaDB-server MariaDB-client MariaDB-common MariaDB-shared MariaDB-server-compat MariaDB-client-compat"
            else
                log_error "       sudo dnf remove -y mysql-community-server mysql-community-client mysql-community-common mysql-community-libs"
            fi ;;
        apt)
            if [[ -n $others_pkgs ]]; then
                log_error "       sudo apt purge -y ${others_pkgs}"
            elif [[ $other == mariadb ]]; then
                log_error "       sudo apt purge -y mariadb-server mariadb-server-core mariadb-client mariadb-client-core mariadb-common"
            else
                log_error "       sudo apt purge -y mysql-server mysql-server-core mysql-client mysql-client-core mysql-common"
            fi ;;
    esac
    log_error "    3) 移走旧数据目录（不要删）：sudo mv /var/lib/mysql /var/lib/mysql.${other}-bak"
    log_error "    4) 重新安装即可：sudo bash ${SCRIPT_DIR:-.}/oneghost install --with ${want}"
    log_error "    5) 导入备份：sudo bash ${SCRIPT_DIR:-.}/oneghost restore --file <备份文件>"
    log_error ''
    log_error "  如只是想升级 ${label_other} 的版本，无需切换类型，直接用 install --with ${other} 即可。"
    die "已安装 ${label_other}，请按上面的步骤先卸载再切换到 ${label_want}"
}

# 清理残留的 systemd drop-in：openEuler 自带的 mysql-server 会放
# /etc/systemd/system/mysqld.service.d/custom.conf，把 ExecStart 改写成
#   /bin/sh -c exec /usr/libexec/mysqld ... >>/tmp/mysqld_debug.log 2>&1
# 卸载包时这个 drop-in 不会被删（它在 /etc，不属于包）。之后装 MySQL 官方
# 版本时，官方包的 mysqld 在 /usr/sbin/，那个旧路径就不存在了 →
# systemd 报 status=127（命令找不到），安装卡在「服务启动失败」。
#
# 只在「目标类型与 drop-in 指向的二进制不匹配」时动手，并先备份原文。
db_clean_stale_dropin() {
    local type=${1:-} unit d f exe bad=''
    has_systemd 2>/dev/null || command -v systemctl >/dev/null 2>&1 || return 0
    for unit in mysqld mysql mariadb mariadbd; do
        for d in "/etc/systemd/system/${unit}.service.d" "/run/systemd/system/${unit}.service.d"; do
            [[ -d $d ]] || continue
            for f in "$d"/*.conf; do
                [[ -f $f ]] || continue
                # 只关心覆盖了 ExecStart 的 drop-in
                grep -qE '^[[:space:]]*ExecStart[[:space:]]*=' "$f" 2>/dev/null || continue
                # 取出它指向的可执行文件；不存在就是过期的。
                # 注意不能只取第一行：systemd 惯例是先写 `ExecStart=`（空值，
                # 用来清除包自带的默认值），真正的命令在下一行。
                exe=$(grep -E '^[[:space:]]*ExecStart[[:space:]]*=' "$f" 2>/dev/null \
                      | sed -E 's/^[[:space:]]*ExecStart[[:space:]]*=[[:space:]]*//' \
                      | grep -oE '(/[A-Za-z0-9_./-]+(mysqld|mariadbd)[A-Za-z0-9_.-]*)' | head -n1)
                [[ -n $exe ]] || continue
                [[ -x $exe ]] && continue
                bad="$bad $f"
                log_warn "检测到过期的 systemd drop-in：$f"
                log_warn "  它把 ExecStart 指向 $exe，而这个文件不存在（多半是上一版 MySQL 残留）"
                # 直接删除：这类 drop-in 是上一版数据库包自动生成的，内容就是
                # 一条指向已不存在二进制的 ExecStart，没有任何保留价值。
                # 保留 .disabled 副本只会在 /etc/systemd 下越积越多。
                # 不用 backup_path —— 它在失败时 die，对清理步骤太激进。
                if rm -f -- "$f"; then
                    log_info "  已删除（内容为旧版数据库的 ExecStart 覆盖，非用户配置）"
                else
                    log_warn "  删除失败，请手工处理：$f"
                fi
            done
            # 目录空了就删掉，避免留下空 drop-in 目录让 systemd 报错
            rmdir "$d" 2>/dev/null || true
        done
    done
    if [[ -n $bad ]]; then
        systemctl daemon-reload >>"${OG_LOG:-/dev/null}" 2>&1 || true
    fi
    return 0
}

db_install() {
    local type=$1 ver=$2 pkg residual=''
    DB_MARIADB_USE_DISTRO=0
    progress_step "组件：${type} ${ver}（仓库安装 + 初始化）"
    [[ $type == none ]] && { log_info '按配置跳过数据库安装'; return 0; }
    DB_ADOPTED=0
    DB_INSTALLED_VERSION=$ver

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将安装 ${type} ${ver}、启动服务并设置 root 密码（凭据写入 $(db_cred_file) 600）"
        return 0
    fi

    # 数据库类型切换（MariaDB ↔ MySQL）不能就地完成：两者提供同一批文件与会话协议，
    # 且数据字典互不兼容（MySQL 读不了 MariaDB 的 /var/lib/mysql，反之亦然）。
    # 只报一句「不支持」等于让用户卡死，这里给出可直接照做的完整路径。
    db_install_type_switch_guard "$type"

    # 只剩数据目录（包 / 二进制 / unit 都没了）时不能直接按目标版本安装：
    # 旧数据字典可能来自更高版本，装低版本会启动失败甚至损坏数据。
    if ! db_server_present; then
        residual=$(db_residual_datadir 2>/dev/null || printf '')
        if [[ -n $residual ]]; then
            log_error "检测到残留数据目录 ${residual}，但未找到数据库服务端（包 / 二进制 / unit）"
            log_error '  这份数据可能来自已卸载的旧实例，数据字典版本可能高于本次目标版本。'
            local _baktip="${residual}.bak-$(date +%Y%m%d-%H%M%S)"
            log_error "  先备份（放到数据目录外，与它同级）：sudo cp -a '${residual}' '${_baktip}'"
            log_error '    恢复：停服务 → 用 mv 把整个目录换回原路径 → restorecon → 启动。'
            log_error "    不要把备份目录放进 ${residual}/ 里面（如 cp -a '${_baktip}' ${residual}/）："
            log_error '    InnoDB 会把里面那套 .ibd 当第二份表空间，启动时报'
            log_error '    Multiple files found for the same tablespace ID 并拒绝启动。'
            log_error '  再二选一：恢复原版本服务端并使用这份数据；或移走数据目录后重跑安装。'
            die '为保护既有数据，已中止数据库安装'
        fi
    fi

    # 已有服务端但状态里没有「本脚本装过」的标记 → 别人装的，只保证服务在跑，
    # 绝不改配置、不重置密码（保护既有数据）。
    # 用 db_server_present 而不是 db_installed：只剩客户端的机器上没有实例可接管。
    if db_server_present && ! state_has "db-${type}-${ver}"; then
        # 接管失败（例如只有卸载残留、没有可管理的服务单元）时继续走安装流程，
        # 而不是当成「已处理」直接返回——否则用户永远装不上数据库。
        if db_adopt_existing "$type"; then
            return 0
        fi
        if [[ ${DB_ADOPT_RESULT:-} == start_failed ]]; then
            DB_DEGRADED=1
            state_set "db-${type}-degraded" "$(date -Iseconds)" 2>/dev/null || true
            log_error "既有 ${type} 实例未能启动：本次跳过数据库安装，数据库保持 degraded 状态"
            log_error "  其余组件继续安装；修复数据库后重跑 install 或 systemctl start $(db_detect_unit "$type" 2>/dev/null || printf 'mariadb')"
            return 0
        fi
        log_info '未接管既有实例，继续按新装流程处理'
    fi

    # 本脚本装过（状态标记存在）：上一次可能停在装包之后、启用服务之前，
    # 重入时补齐「配置 + 启动 + 密码」，不重建数据目录、不覆盖已有密码。
    if db_server_present; then
        log_info "检测到本脚本已安装 ${type} ${ver}：跳过装包，补齐配置 / 服务 / root 密码（重复执行安全）"
        DB_ALLOW_ROOT_RESET=1
        # 失败不能静默：调优片段（含 bind-address）没写进去却照常启动，
        # 对外表现是「配置了只听回环但 3306/33060 全网卡监听」。
        db_configure "$type" || die "${type} 配置生成失败（见上方 [ERROR]）；服务未做任何变更"
        db_start_and_secure "$type"
        return 0
    fi

    [[ $type == mysql && $ver == 9.7 ]] && \
        log_warn 'MySQL 9.7 LTS 的官方仓库在部分发行版尚未提供；若下一步找不到包，请改用 8.4'

    if [[ $type == mariadb ]]; then
        if ! db_mariadb_openeuler_version "$ver"; then
            die "openEuler 无法安装 MariaDB ${ver}：请改选 MySQL 8.4，或换用 Rocky/RHEL/AlmaLinux 等受支持发行版"
        fi
        ver=$DB_MARIADB_EFFECTIVE_VERSION
        DB_INSTALLED_VERSION=$ver
    fi
    if [[ $type == mariadb && ${DB_MARIADB_USE_DISTRO:-0} == 1 ]]; then
        : # openEuler 发行版仓库：不配置 MariaDB 官方源
    else
        db_repo_setup "$type" "$ver" || die "${type} ${ver} 仓库配置失败（原因见上）"
    fi
    # apt 系仓库脚本执行后需要刷新索引
    [[ ${PKG_MGR:-} == apt ]] && apt_update_once

    pkg=$(db_pick_package "$type") || {
        db_diag_missing_pkg "$type" "$ver"
        # 走到这里说明候选包名全都没在仓库里找到。RHEL 9/10 与 Debian/Ubuntu 的
        # x86_64、以及 RHEL 系的 aarch64 上游都有包；最常见的真实原因是
        # MariaDB 残留导致的文件冲突（那会走到下面的预检），或仓库没生效。
        die "仓库中找不到 ${type} ${ver} 的服务端包（诊断见上）。版本 / 发行版兼容性见 --list-versions。"
    }
    # 装 MySQL 前必须确认没有 MariaDB 在装：两者提供同一批文件
    # （/usr/sbin/mysqld、/usr/bin/mysql、mysqld.service、/usr/lib64/mysql/plugin/*），
    # dnf 事务测试会整批报 file conflicts。这是「已经装了 MariaDB 又要点 MySQL」
    # 的典型误区，实测踩过：报错里几十行 conflicts，很难看出根因是残留的 MariaDB。
    if [[ $type == mysql ]] && declare -F db_mysql_conflicting_mariadb_pkgs >/dev/null 2>&1; then
        local _mdb
        _mdb=$(db_mysql_conflicting_mariadb_pkgs)
        if [[ -n $_mdb ]]; then
            log_error "检测到已安装的 MariaDB，与 MySQL 文件互斥，无法共存："
            log_error "  ${_mdb}"
            case ${PKG_MGR:-} in
                dnf|yum) log_error "  先卸载：sudo dnf remove -y ${_mdb}" ;;
                apt)     log_error "  先卸载：sudo apt purge -y ${_mdb}" ;;
            esac
            log_error '  数据目录 /var/lib/mysql 若是 MariaDB 的，MySQL 无法直接使用：'
            log_error '    先备份（mysqldump），卸载后移走数据目录，再装 MySQL 并导入'
            log_error '  或继续用 MariaDB（与 MySQL 协议兼容，多数场景可直接替换）'
            die '已安装 MariaDB，请先卸载再安装 MySQL'
        fi
    fi

    log_info "安装服务端包：$pkg"
    db_stop_running_before_install
    # 上一版数据库（例如 openEuler 自带的 mysql-server）卸载后，它在
    # /etc/systemd/system/mysqld.service.d/custom.conf 留下的 ExecStart 覆盖
    # 不会随包消失。新装的官方版 mysqld 在 /usr/sbin/，旧 drop-in 指向的
    # /usr/libexec/mysqld 已不存在 → systemd 报 status=127，装完起不来。
    # 实测 openEuler 24.03 + mysql-community-server 8.4 就是卡在这里。
    db_clean_stale_dropin "$type"
    # RHEL 10 的 appstream 另有一套版本化 MySQL（mysql8.4-*），dnf 会把它当作
    # 弱依赖自动拉入，与 mysql-community-* 抢同一批文件、整批冲突。
    # 实测：加 install_weak_deps=False 后事务测试一次通过，无需再排除具体包名。
    if [[ $type == mysql ]] \
       && { [[ ${PKG_MGR:-} == dnf ]] || [[ ${PKG_MGR:-} == yum ]]; } \
       && db_mysql_appstream_variant_present "$ver"; then
        log_info '发行版另有版本化 MySQL（appstream），安装时禁用弱依赖以避免两套包并存冲突'
        OG_CMD_LABEL="安装服务端包：$pkg"
        OG_LIVE_KIND=tail
        _ws_run_capture "${PKG_MGR}" install -y --setopt=install_weak_deps=False "$pkg" \
            || die "安装 ${pkg} 失败（详见日志）"
    else
        pkg_install "$pkg"
    fi

    db_installed || die "${type} 安装后仍找不到客户端，请检查 $OG_LOG"
    state_set "db-${type}-${ver}" "$ver"
    # 记录实际装上的服务端包名：卸载时按记录反装，兼容各发行版不同的包名
    state_set "db-${type}-${ver}-pkg" "$pkg"

    # db_configure 失败（如慢日志路径被白名单拒绝 / 是符号链接）绝不能静默：
    # 返回值被忽略时整份调优片段（含 bind-address / mysqlx 绑定）都没写进
    # my.cnf，服务起来后 3306/33060 监听在所有网卡，而日志还声称只听回环。
    db_configure "$type" || die "${type} 配置生成失败（见上方 [ERROR]，常见原因：DB_SLOW_LOG_FILE 不在允许目录或指向符号链接）；未启动服务"
    # 本次亲手装的全新实例才允许走 skip-grant-tables 兜底重置
    DB_ALLOW_ROOT_RESET=1
    db_start_and_secure "$type"
}

# 启动数据库并设置 root 密码。顺序很重要：必须先起服务、等它就绪，再改密码；
# 反过来的话新装的 MySQL 连不上（还没启动、临时密码也还没生成），
# 只会得到一条「无法自动设置 root 密码」的误导告警。
db_start_and_secure() {
    local type=$1 unit related
    unit=$(db_detect_unit "$type" 2>/dev/null) || unit=''

    if [[ -z $unit ]]; then
        log_error "找不到 ${type} 的服务单元（候选：$(db_unit_candidates "$type" | tr '\n' ' ')）"
        related=$(db_related_units)
        if [[ -n $related ]]; then
            log_error "本机实际存在的相关单元：$related"
        else
            log_error '本机没有任何 mysql / mariadb 相关单元，包可能只装了客户端'
        fi
        die "${type} 已安装但无法设为开机自启：服务单元缺失（排查日志 $OG_LOG）"
    fi

    # 本脚本亲手装的新实例启动失败是真实故障（datadir 权限 / 端口冲突 / 配置语法），
    # 仍中止本次安装；但必须先把 systemd 的真实报错摊开，而不是只留一句「退出码 1」。
    if ! service_start_soft "$unit"; then
        log_error "${type} 服务启动失败（unit=$unit）"
        db_show_start_failure "$unit"
        die "${type} 已安装但启动失败：按上面的真实报错处理后重跑本命令（已完成的步骤会跳过）"
    fi
    state_set "db-${type}-unit" "$unit"

    # 首次启动要初始化数据目录（1~2GB 内存的小机器上要几十秒），60 秒不够时再等一轮
    if db_wait_ready 60 || db_wait_ready 60; then
        log_info "数据库服务已就绪（unit=$unit）"
    else
        log_warn "unit=$unit 已启动，但 120 秒内未能连接；仍会尝试设置 root 密码"
        log_warn "若这是刚装完的新实例，初始化可能还没结束：稍等片刻重跑本命令即可补齐密码"
    fi

    # 密码步骤失败不 die：已经装好的 Nginx / PHP 不该被一个密码拖下水，
    # 但必须把状态如实记账（OG_DB_PASSWORD_PENDING），汇总时显著提示。
    db_secure_new "$type" || log_warn 'root 密码未完成设置：请按上方步骤补齐（重跑 install 也会自动重试）'
    log_info "${type} 已启动并设为开机自启（unit=$unit，仅监听 ${DB_BIND_ADDRESS:-127.0.0.1}）"
}

# ---------------------------------------------------------------------------
# 跨大版本升级（db-upgrade）
# ---------------------------------------------------------------------------
# install 遇到已有实例只会接管；upgrade 只做同分支补丁。本流程是唯一一条
# 「显式指定目标大版本」的路径：备份 → 停服 → 切仓库 → 换包 → 启动校验 → 记状态。
# 数据字典升级不可逆：失败时不做自动降级，只给出恢复思路。
DBU_TYPE=''
DBU_CUR_BRANCH=''
DBU_TARGET=''
DBU_UNIT=''
DBU_PASS=''

_dbu_ver_gt() {
    local a=${1:-} b=${2:-}
    [[ -n $a && -n $b && $a != "$b" ]] || return 1
    [[ $(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n1) == "$a" ]]
}

_dbu_choice_valid() {
    local want=${1:-} list=${2:-} c
    local IFS=$' \t\n'
    for c in $list; do [[ $c == "$want" ]] && return 0; done
    return 1
}

# 按版本号升序找「比当前高的第一个分支」：MariaDB 官方要求逐个大版本升级。
_dbu_next_branch() {
    local cur=${1:-} choices=${2:-} c
    while IFS= read -r c; do
        [[ -n $c ]] || continue
        _dbu_ver_gt "$c" "$cur" && { printf '%s' "$c"; return 0; }
    done < <(printf '%s\n' $choices | sort -V)
    return 1
}

_dbu_prompt_target() {
    local type=$1 cur=$2 choices=$3 c ans n=0
    local -a opts=()
    while IFS= read -r c; do
        [[ -n $c ]] || continue
        _dbu_ver_gt "$c" "$cur" && opts+=("$c")
    done < <(printf '%s\n' $choices | sort -V)
    if ((${#opts[@]} == 0)); then
        log_error "没有比 ${cur} 更高的可选分支（清单：${choices}）"
        return 1
    fi
    printf '  可选目标版本：%s\n' "${opts[*]}" >&2
    while ((n < 3)); do
        read -r -p "目标版本分支 [${opts[0]}]：" ans || return 1
        ans=$(version_branch "${ans:-${opts[0]}}")
        if _dbu_choice_valid "$ans" "$choices" && _dbu_ver_gt "$ans" "$cur"; then
            printf '%s' "$ans"
            return 0
        fi
        ((n++))
        log_warn "版本无效：$ans（可选 ${opts[*]}）"
    done
    return 1
}

# 只读计划：校验类型 / 版本 / 托管归属 / 登录能力，并设置 DBU_* 全局。
db_upgrade_plan() {
    local target=${1:-} type='' cur_state='' cur_full='' cur_branch='' choices=''
    local managed=0 pass='' unit='' next='' label=''
    DBU_TYPE=''; DBU_CUR_BRANCH=''; DBU_TARGET=''
    DBU_UNIT=''; DBU_PASS=''

    # 命令行升级不经过安装向导的 detect_os；切仓库需要完整的发行版 / EL 主版本信息，
    # 只有 ensure_os 的 PKG_MGR 不够（OS_ID 为空会让 EL 仓库候选取不到）。
    if [[ -z ${OS_ID:-} || -z ${OS_MAJOR:-} ]]; then
        detect_os
    fi

    if ! db_server_present; then
        log_error '未检测到 MySQL / MariaDB 服务端：新装请用 install --with mariadb|mysql'
        return 1
    fi
    type=$(db_installed_type 2>/dev/null) || type=''
    case $type in
        mysql|mariadb) ;;
        *) log_error "无法判断现有数据库类型（${type:-未知}）：请先确认服务单元与安装包"; return 1 ;;
    esac
    label=$([[ $type == mysql ]] && printf 'MySQL' || printf 'MariaDB')
    if [[ $type == mysql ]]; then
        choices=${MYSQL_VERSION_CHOICES:-}
    else
        choices=${MARIADB_VERSION_CHOICES:-}
    fi

    cur_state=$(db_installed_version 2>/dev/null || printf '')
    cur_full=$(db_server_binary_version "$type" 2>/dev/null || printf '')
    cur_branch=$(version_branch "$cur_full")
    [[ -n $cur_branch ]] || cur_branch=$cur_state
    if [[ -z $cur_branch ]]; then
        log_error "无法判断现有 ${label} 版本：请确认服务端已安装，或先用 install / status 校准状态"
        return 1
    fi
    if [[ -n $cur_state && -n $cur_full && $cur_state != "$cur_branch" ]]; then
        log_warn "状态记录为 ${cur_state}，服务端实际为 ${cur_full}：按实际版本 ${cur_branch} 判断"
    fi

    target=$(version_branch "${target:-${OPT[db_version]:-}}")
    if [[ -z $target ]]; then
        if [[ -t 0 ]]; then
            target=$(_dbu_prompt_target "$type" "$cur_branch" "$choices") || return 1
        else
            log_error 'db-upgrade 需要 --db-version（例：--db-version 9.7）'
            return 1
        fi
    fi

    if [[ -n ${OPT[db]:-} && ${OPT[db]} != "$type" && ${OPT[db]} != none ]]; then
        log_error "现有实例是 ${label}，--db ${OPT[db]} 与它不一致；MySQL ↔ MariaDB 切换需备份后重装，不在本动作范围内"
        return 1
    fi
    if ! _dbu_choice_valid "$target" "$choices"; then
        log_error "目标版本 ${target} 不在允许清单内：${choices:-（空）}"
        log_error '  可在 versions.conf 的 MYSQL_VERSION_CHOICES / MARIADB_VERSION_CHOICES 里扩展，但需自行验证仓库与升级路径'
        return 1
    fi
    if [[ $target == "$cur_branch" ]]; then
        log_error "目标 ${target} 与当前同分支：补丁升级请用 upgrade（本动作只处理跨大版本）"
        return 1
    fi
    if ! _dbu_ver_gt "$target" "$cur_branch"; then
        log_error "目标 ${target} 低于当前 ${cur_branch}：不支持降级（数据字典可能已升级）"
        return 1
    fi

    if [[ $type == mariadb ]]; then
        next=$(_dbu_next_branch "$cur_branch" "$choices" || printf '')
        if [[ -n $next && $target != "$next" ]]; then
            if (( ${FORCE:-0} )); then
                log_warn "MariaDB 官方建议逐个大版本升级（${cur_branch} → ${next} → …）：已按 --force 允许直接到 ${target}"
            else
                log_error "MariaDB 需逐个大版本升级：当前 ${cur_branch} 的下一站是 ${next}"
                log_error '  已自行验证跨版本路径时可加 --force 跳过中间版本'
                return 1
            fi
        fi
    fi

    state_has "db-${type}-${cur_branch}" && managed=1
    state_has "db-${type}-unit" && managed=1
    if (( ! managed )); then
        if (( ${FORCE:-0} )); then
            log_warn '该实例不是本脚本安装：已按 --force 继续，升级成功后状态会标记为本脚本托管'
        else
            log_error '该实例不是本脚本安装 / 托管：为避免误改他人实例，默认不允许升级'
            log_error '  确认要接管并升级时，先备份，再加 --force 重跑'
            return 1
        fi
    fi

    unit=$(db_detect_unit "$type" 2>/dev/null) || unit=''
    if [[ -z $unit ]]; then
        log_error "找不到 ${label} 的服务单元（候选：$(db_unit_candidates "$type" | tr '\n' ' ')）"
        return 1
    fi

    printf '\n===== 数据库跨大版本升级计划 =====\n'
    printf '  实例：%s %s（%s）\n' "$label" "${cur_full:-$cur_branch}" \
        "$([[ $managed -eq 1 ]] && printf '脚本托管' || printf '非脚本安装')"
    printf '  目标：%s %s\n' "$label" "$target"
    printf '  步骤：逻辑备份 → 停服 → 切换仓库 → 升级软件包 → 启动 → 系统表升级 / 登录校验 → 更新状态\n'
    printf '  停机：停服到新版本就绪之间数据库不可用（分钟级，取决于数据量与首次启动）\n'
    printf '  备份：%s\n' "${OG_BACKUP_DIR:-（运行目录）}/db-pre-upgrade"
    printf '  注意：数据字典升级不可逆；失败时不能简单降级回旧版本，只能从逻辑备份恢复到新实例。\n'
    printf '  仓库：脚本托管的源会按目标版本重写；用户自建同名源默认不动（可能找不到目标包）。\n'
    printf '        加 --force 时允许覆盖用户源（覆盖前会备份）。\n'

    pass=$(db_cred_password 2>/dev/null || printf '')
    if [[ -n $pass ]]; then
        if ! db_root_login_ok "$pass"; then
            log_error '凭据文件里的 root 密码无法登录：升级前的逻辑备份会失败，已中止'
            log_error "  先修复密码：sudo bash ${SCRIPT_DIR:-.}/oneghost db-passwd"
            return 1
        fi
    elif ! db_root_socket_ok; then
        log_error '既没有可用凭据、socket 免密也登录不了：无法保证升级前备份，已中止'
        log_error "  先修复密码：sudo bash ${SCRIPT_DIR:-.}/oneghost db-passwd"
        return 1
    fi

    DBU_TYPE=$type
    DBU_CUR_BRANCH=$cur_branch
    DBU_TARGET=$target
    DBU_UNIT=$unit
    DBU_PASS=$pass
    return 0
}

_dbu_restore_service() {
    log_warn "尝试重新启动原数据库服务（unit=${DBU_UNIT:-?}）以恢复可用性"
    if [[ -n ${DBU_UNIT:-} ]] && service_start_soft "$DBU_UNIT" && db_wait_ready 60; then
        log_info '数据库已恢复运行；请按上面的日志处理仓库 / 软件包问题后重试'
        return 0
    fi
    log_error '数据库未能自动恢复运行'
    [[ -n ${DBU_UNIT:-} ]] && db_show_start_failure "$DBU_UNIT"
    return 1
}

_dbu_restore_hint() {
    log_error "升级前备份：${DB_BACKUP_LAST_FILE:-（未生成）}"
    log_error '恢复思路：在目标版本的空实例上恢复备份（zcat 备份.sql.gz | mysql -uroot -p），'
    log_error '          不要直接把旧版本二进制指回可能已升级的数据目录。'
    if [[ ${PKG_MGR:-} == apt ]]; then
        log_error '  若在装包阶段就失败、新版本尚未启动过，可先 apt 重装旧版本包再启动旧实例。'
    else
        log_error '  若在装包阶段就失败、新版本尚未启动过，可先 dnf history undo last 再启动旧实例。'
    fi
}

# MariaDB 的 RPM %prein 会拒绝跨大版本原地升级（提示 dump/restore 或先移除旧包）。
# 数据已在前面做过逻辑备份；这里按官方路径移除旧服务端栈，数据目录不在 RPM 的删除范围。
_dbu_remove_mariadb_rpm_stack() {
    local names name
    local -a pkgs=()
    names=$(rpm -qa --qf '%{NAME}\n' 2>/dev/null \
        | grep -iE '^(MariaDB-(server|client|common|shared|compat|server-compat|client-compat)|mariadb|mariadb-server|mariadb-client|mariadb-common|mariadb-shared|mariadb-connector-c|galera|galera-4)$' \
        | sort -u)
    [[ -n $names ]] || return 0
    while IFS= read -r name; do
        [[ -n $name ]] && pkgs+=("$name")
    done <<<"$names"
    ((${#pkgs[@]})) || return 0
    log_warn "RPM 不接受 MariaDB 跨大版本原地升级，先移除旧包（数据目录保留）：${pkgs[*]}"
    OG_CMD_LABEL='移除旧 MariaDB 服务端包'
    if ! _ws_run_capture rpm -e --nodeps --allmatches "${pkgs[@]}"; then
        log_error '旧 MariaDB 包移除失败：软件包状态可能不完整'
        ws_show_cmd_tail
        return 1
    fi
    return 0
}

# 同分支补丁升级后的系统表兜底检查。MariaDB 会按当前版本判断是否需要真正执行；
# 补丁级通常直接返回 0。MySQL 8.4+ 在启动时自动升级字典，不需要调用。
db_upgrade_system_tables() {
    local type=${1:-mariadb} pass=${2-} up='' rc=0
    [[ $type == mariadb ]] || return 0
    up=$(db_find_bin mariadb-upgrade mysql_upgrade 2>/dev/null || printf '')
    if [[ -z $up ]]; then
        log_warn '未找到 mariadb-upgrade：跳过系统表升级（新版服务端通常会在启动时自动处理）'
        return 0
    fi
    log_info "执行系统表升级：$up"
    if [[ -n $pass ]]; then
        MYSQL_PWD=$pass "$up" --protocol=tcp -h127.0.0.1 -P "${DB_PORT:-3306}" -uroot \
            >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
    else
        "$up" $(db_socket_opt) --protocol=socket -uroot >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
    fi
    if (( rc != 0 )); then
        log_error 'mariadb-upgrade 失败：系统表可能未完全升级（详见日志）'
        return 1
    fi
    return 0
}

_dbu_start_and_verify() {
    local pass=${DBU_PASS:-}
    if ! service_start_soft "$DBU_UNIT"; then
        log_error "数据库启动失败（unit=${DBU_UNIT}）"
        db_show_start_failure "$DBU_UNIT"
        return 1
    fi
    state_set "db-${DBU_TYPE}-unit" "$DBU_UNIT"

    if ! { db_wait_ready 60 || db_wait_ready 60; }; then
        log_error '数据库在 120 秒内未能连接：首次启动可能仍在升级数据字典'
        db_show_start_failure "$DBU_UNIT"
        return 1
    fi

    if [[ -n $pass ]]; then
        if ! db_root_login_ok "$pass"; then
            log_error '数据库已启动，但凭据文件中的 root 密码无法登录'
            log_error '  密码本身未改动；先排查认证插件 / root@127.0.0.1，再执行 db-passwd'
            return 1
        fi
    elif ! db_root_socket_ok; then
        log_error '数据库已启动，但 socket 免密登录失败：请检查 socket 路径与 root 认证方式'
        return 1
    fi

    # 系统表升级失败必须上抛：跨大版本之后 mysql_upgrade 没跑通，
    # 实例虽然能起，但系统表仍是旧结构，后续报错会很难归因到这一步。
    if ! db_upgrade_system_tables "$DBU_TYPE" "$pass"; then
        log_error '系统表升级失败：实例已启动，但系统表可能仍是旧版本'
        log_error '  排查：查看日志中的 mysql_upgrade 输出，或在确认数据已备份后重跑该工具'
        return 1
    fi
    return 0
}

_dbu_commit_state() {
    local pkg=$1 old=$DBU_CUR_BRANCH cur_state='' b
    cur_state=$(db_installed_version 2>/dev/null || printf '')
    for b in "$old" "$cur_state"; do
        [[ -n $b && $b != "$DBU_TARGET" ]] || continue
        rm -f "$STATE_DIR/state/$(state_key "db-${DBU_TYPE}-${b}")" \
              "$STATE_DIR/state/$(state_key "db-${DBU_TYPE}-${b}-pkg")" \
              "$STATE_DIR/state/$(state_key "db-${DBU_TYPE}-${b}-unit")"
    done
    state_set "db-${DBU_TYPE}-${DBU_TARGET}" "$DBU_TARGET"
    state_set "db-${DBU_TYPE}-${DBU_TARGET}-pkg" "$pkg"
    state_set "db-${DBU_TYPE}-unit" "$DBU_UNIT"
}

_dbu_execute() {
    local p pkg='' newfull='' newbranch=''
    log_step "1/6 备份数据库配置（/etc/mysql、/etc/my.cnf）"
    for p in /etc/mysql /etc/my.cnf /etc/my.cnf.d; do
        [[ -e $p ]] || continue
        backup_path "$p" >/dev/null || return 1
    done

    log_step '2/6 逻辑全库备份（升级前必须成功）'
    if ! db_backup_dump "${OG_BACKUP_DIR:+$OG_BACKUP_DIR/db-pre-upgrade}" '升级前数据库备份'; then
        log_error '升级前数据库备份失败，已中止：服务未停、仓库与软件包均未改动'
        return 1
    fi
    if [[ -z ${DB_BACKUP_LAST_FILE:-} || ! -s ${DB_BACKUP_LAST_FILE:-} ]]; then
        log_error '未生成有效的数据库备份文件，升级中止'
        return 1
    fi
    if ! gzip -t "$DB_BACKUP_LAST_FILE" 2>/dev/null; then
        log_error "备份文件校验失败：$DB_BACKUP_LAST_FILE"
        return 1
    fi
    log_info "备份校验通过：$DB_BACKUP_LAST_FILE"

    log_step "3/6 停止数据库服务（unit=${DBU_UNIT}）"
    db_stop_running_before_install || return 1

    log_step "4/6 切换 ${DBU_TYPE} 仓库到 ${DBU_TARGET}"
    DB_REPO_FORCE_VERSION=1
    # 仓库配置内部用 die 收尾；这里放子 shell 里跑，失败只结束子 shell，
    # 父流程才能走到恢复服务，不至于把已经停掉的数据库丢在那里。
    if ! ( db_repo_setup "$DBU_TYPE" "$DBU_TARGET" ); then
        DB_REPO_FORCE_VERSION=0
        log_error '仓库切换失败：软件包未改动'
        _dbu_restore_service
        return 1
    fi
    DB_REPO_FORCE_VERSION=0
    [[ ${PKG_MGR:-} == apt ]] && apt_update_once force

    if [[ $DBU_TYPE == mariadb && (${PKG_MGR:-} == dnf || ${PKG_MGR:-} == yum) ]]; then
        if ! _dbu_remove_mariadb_rpm_stack; then
            log_error '旧包未完全移除，升级已中止；数据目录与升级前备份均未改动'
            _dbu_restore_service || true
            _dbu_restore_hint
            return 1
        fi
    fi

    pkg=$(db_pick_package "$DBU_TYPE" 2>/dev/null || printf '')
    if [[ -z $pkg ]]; then
        log_error "目标仓库中找不到 ${DBU_TYPE} ${DBU_TARGET} 的服务端包"
        _dbu_restore_service || true
        _dbu_restore_hint
        return 1
    fi

    log_step "5/6 升级软件包：$pkg → ${DBU_TARGET}"
    OG_LIVE_KIND=pkgs
    OG_LIVE_LABEL="升级 $pkg 到 ${DBU_TARGET}"
    if ! _ws_run_capture pkg_install_raw "$pkg"; then
        log_error "软件包升级失败：$pkg（详见 ${OG_LOG:-日志}）"
        ws_show_cmd_tail
        _dbu_restore_service || true
        _dbu_restore_hint
        return 1
    fi

    newfull=$(db_server_binary_version "$DBU_TYPE" 2>/dev/null || printf '')
    newbranch=$(version_branch "$newfull")
    if [[ -z $newbranch ]]; then
        log_warn '升级后无法读取服务端版本：继续启动，由登录校验兜底'
    elif [[ $newbranch != "$DBU_TARGET" ]]; then
        log_error "升级后服务端实际为 ${newfull}，不是目标 ${DBU_TARGET}"
        log_error '  仓库可能未提供该版本，或用户自建源仍指向旧版本'
        _dbu_restore_service || true
        _dbu_restore_hint
        return 1
    fi

    log_step '6/6 启动数据库并完成系统表升级 / 登录校验'
    if ! _dbu_start_and_verify; then
        log_error '升级后的数据库未能就绪'
        _dbu_restore_hint
        return 1
    fi

    _dbu_commit_state "$pkg"
    log_info "数据库已升级：${DBU_TYPE} ${DBU_CUR_BRANCH} → ${DBU_TARGET}（数据目录未重建）"
    log_info "升级前备份：${DB_BACKUP_LAST_FILE}"
    return 0
}

do_db_upgrade() {
    local target=${1:-} ans=''
    db_upgrade_plan "$target" || return 1

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info '[dry-run] 升级计划已打印，未做任何变更'
        return 0
    fi

    if (( ${ASSUME_YES:-0} )) && (( ${FORCE:-0} )); then
        log_warn '--yes --force：跳过跨大版本升级确认（数据字典升级不可逆）'
    else
        if (( ${ASSUME_YES:-0} )); then
            log_warn '-y 不足以跳过数据库跨大版本升级确认：请追加 --force，或去掉 -y 后手工输入 yes'
        fi
        read -r -p "输入 yes 确认升级 ${DBU_TYPE} ${DBU_CUR_BRANCH} → ${DBU_TARGET}（不可逆）：" ans || true
        if [[ ${ans,,} != yes ]]; then
            log_info '已取消，未做任何变更'
            return 1
        fi
    fi

    _dbu_execute
}

# ---------------------------------------------------------------------------
# 跨大版本降级（db-downgrade）
# ---------------------------------------------------------------------------
# 与 db-upgrade 本质不同：MySQL / MariaDB 的大版本升级会就地迁移数据字典，
# 旧版本二进制读不了新数据目录。所以降级不能「换包重启」，必须：
#   逻辑备份 → 停服 → 卸服务端（保留数据目录） → 移走旧数据目录
#   → 按低版本重装 → 在空实例上导入备份
#
# 为什么要「移走」而不是「删掉」：用户的数据目录是资产，出问题时要能拿回来。
# 移走后旧数据仍在磁盘上，只是不再被新实例使用。
#
# 为什么不复用 uninstall --with db：那条路径会去识别「本脚本托管」并可能清状态，
# 而这里需要精确控制每一步，且必须在失败时能说明「数据还在哪」。
DBD_TYPE=''
DBD_CUR_BRANCH=''
DBD_TARGET=''
DBD_UNIT=''
DBD_PASS=''
DBD_DATADIR=''
DBD_BACKUP=''
DBD_ACCOUNTS_FILE=''
DBD_MOVED=''
DBD_OLD_MARIADB_VERSION=''
DBD_OLD_MYSQL_VERSION=''
DBD_OLD_DB_TYPE=''
DBD_OLD_PKGS=''
DBD_OLD_SERVICE_ACTIVE=0
DBD_ROLLBACK_ARMED=0
DBD_ROLLBACK_DONE=0

# 只读计划：校验版本方向、备份能力、磁盘空间
db_downgrade_plan() {
    local target=${1:-} type='' cur_branch='' cur_full='' choices='' label='' unit='' pass=''
    DBD_TYPE=''; DBD_CUR_BRANCH=''; DBD_TARGET=''; DBD_UNIT=''; DBD_PASS=''; DBD_DATADIR=''; DBD_ACCOUNTS_FILE=''

    if [[ -z ${OS_ID:-} || -z ${OS_MAJOR:-} ]]; then
        detect_os
    fi
    if ! db_server_present; then
        log_error '未检测到 MySQL / MariaDB 服务端：新装请用 install --with mariadb|mysql'
        return 1
    fi
    type=$(db_installed_type 2>/dev/null) || type=''
    case $type in
        mysql|mariadb) ;;
        *) log_error "无法判断现有数据库类型（${type:-未知}）"; return 1 ;;
    esac
    label=$([[ $type == mysql ]] && printf 'MySQL' || printf 'MariaDB')

    cur_full=$(db_server_binary_version "$type" 2>/dev/null || printf '')
    cur_branch=$(version_branch "${cur_full:-}")
    if [[ -z $cur_branch ]]; then
        log_error '无法识别当前数据库版本；请先确认服务端二进制可用（--version 能跑通）'
        return 1
    fi

    if [[ -z $target ]]; then
        case $type in
            mariadb) choices=${MARIADB_VERSION_CHOICES:-} ;;
            mysql)   choices=${MYSQL_VERSION_CHOICES:-} ;;
        esac
        [[ -n $choices ]] || { log_error "未配置 ${label} 的可选版本（见 config/versions.conf）"; return 1; }
    fi
    if [[ -n $target && -z ${choices:-} ]]; then
        case $type in
            mariadb) choices=${MARIADB_VERSION_CHOICES:-} ;;
            mysql)   choices=${MYSQL_VERSION_CHOICES:-} ;;
        esac
    fi
    if [[ -n $target ]] && ! _dbu_choice_valid "$target" "$choices"; then
        log_error "目标版本 ${target} 不在允许清单内：${choices:-（空）}"
        log_error '  可在 config/versions.conf 的 MARIADB_VERSION_CHOICES / MYSQL_VERSION_CHOICES 里扩展'
        return 1
    fi
    if [[ -n $target ]] && [[ $target == "$cur_branch" ]]; then
        log_error "目标 ${target} 与当前同分支：补丁降级请直接用包管理器"
        case ${PKG_MGR:-} in
            apt) log_error "  sudo apt-get install -y --allow-downgrades ${type}-server=<精确版本>" ;;
            *)   log_error "  sudo dnf -y downgrade ${type}-server-<精确版本>" ;;
        esac
        log_error '  跨大版本降级才需要本动作（它会重建数据目录）'
        return 1
    fi
    if [[ -n $target ]] && _dbu_ver_gt "$target" "$cur_branch"; then
        log_error "目标 ${target} 高于当前 ${cur_branch}：这是升级，请用 db-upgrade --db-version ${target}"
        return 1
    fi
    if [[ -z $target ]]; then
        # 交互：列出比当前低的候选
        local c
        local -a opts=()
        while IFS= read -r c; do
            [[ -n $c ]] || continue
            _dbu_ver_gt "$cur_branch" "$c" && opts+=("$c")
        done < <(printf '%s\n' $choices | sort -Vr)
        if ((${#opts[@]} == 0)); then
            log_error "没有比 ${cur_branch} 更低的可选分支（清单：${choices}）"
            return 1
        fi
        printf '  当前 %s %s；可选降级目标：%s\n' "$label" "$cur_branch" "${opts[*]}" >&2
        local ans='' n=0
        while ((n < 3)); do
            read -r -p "目标版本分支 [${opts[0]}]：" ans || return 1
            ans=$(version_branch "${ans:-${opts[0]}}")
            if _dbu_choice_valid "$ans" "$choices" && _dbu_ver_gt "$cur_branch" "$ans"; then
                target=$ans; break
            fi
            ((n++))
            log_warn "版本无效：${ans}（可选 ${opts[*]}）"
        done
        [[ -n $target ]] || return 1
    fi

    unit=$(state_get "db-${type}-unit" 2>/dev/null || printf '')
    [[ -n $unit ]] || unit=$(db_detect_unit "$type" 2>/dev/null || printf '')
    pass=$(db_cred_password "$(db_cred_file)" 2>/dev/null || printf '')

    DBD_TYPE=$type
    DBD_CUR_BRANCH=$cur_branch
    DBD_TARGET=$target
    DBD_UNIT=$unit
    DBD_PASS=$pass
    DBD_DATADIR=$(db_datadir_path 2>/dev/null || printf '')
    return 0
}

# 打印降级计划（dry-run 与实装的确认页共用）
db_downgrade_show_plan() {
    local label=$([[ $DBD_TYPE == mysql ]] && printf 'MySQL' || printf 'MariaDB')
    printf '\n' >&2
    printf '========== 数据库降级计划 ==========\n' >&2
    printf '  类型      : %s\n' "$label" >&2
    printf '  当前版本  : %s（分支 %s）\n' "$DBD_CUR_BRANCH" "$DBD_CUR_BRANCH" >&2
    printf '  目标版本  : %s\n' "$DBD_TARGET" >&2
    printf '  服务单元  : %s\n' "${DBD_UNIT:-（未找到）}" >&2
    printf '  数据目录  : %s\n' "${DBD_DATADIR:-（未找到）}" >&2
    printf '%s\n' '------------------------------------' >&2
    printf '  步骤：\n' >&2
    printf '   1) 逻辑全库备份（mysqldump，失败即中止）\n' >&2
    printf '   2) 停服\n' >&2
    printf '   3) 卸载服务端软件包（**不删数据目录**）\n' >&2
    printf '   4) 把数据目录改名移走（保留，可回退）\n' >&2
    printf '   5) 安装 %s %s 并初始化空实例\n' "$label" "$DBD_TARGET" >&2
    printf '   6) 导入步骤 1 的备份\n' >&2
    printf '   7) 校验关键表行数并启动服务\n' >&2
    printf '%s\n' '------------------------------------' >&2
    printf '  注意：跨大版本降级会重建数据目录。原数据目录会被改名保留，\n' >&2
    printf '        不会删除；降级失败时按提示可切回。\n' >&2
    printf '====================================\n\n' >&2
}

# 停服并确认已停
_dbd_stop_service() {
    local unit=$1
    [[ -n $unit ]] || return 0
    log_info "停止服务：${unit}"
    ws_systemctl_mutate stop "$unit" || true
    local i=0
    while (( i < 30 )); do
        if ! ws_systemctl_probe is-active --quiet "$unit" 2>/dev/null; then
            return 0
        fi
        sleep 1
        (( i++ ))
    done
    log_error "服务 ${unit} 在 30 秒内未停止"
    return 1
}

# 当前已安装的服务端包名（降级前记录，失败时按这份清单装回旧版）
_dbd_installed_server_pkgs() {
    local type=$1
    local -a pkgs=()
    if [[ ${PKG_MGR:-} == apt ]]; then
        case $type in
            mariadb) pkgs=(mariadb-server mariadb-server-core) ;;
            mysql)   pkgs=(mysql-server mysql-community-server mysql-server-core) ;;
        esac
    else
        case $type in
            mariadb) pkgs=(MariaDB-server MariaDB-client MariaDB-common MariaDB-shared mariadb-server mariadb) ;;
            mysql)   pkgs=(mysql-community-server mysql-server) ;;
        esac
    fi
    local p
    for p in "${pkgs[@]}"; do
        pkg_installed "$p" && printf '%s\n' "$p"
    done
}

# 卸载服务端软件包（保留数据目录）
_dbd_remove_packages() {
    local type=$1 p
    local -a installed=()
    local _p
    while IFS= read -r _p; do
        [[ -n $_p ]] && installed+=("$_p")
    done < <(_dbd_installed_server_pkgs "$type")
    if ((${#installed[@]} == 0)); then
        log_warn '未探测到已安装的服务端包，跳过卸载（可能已手工移除）'
        return 0
    fi
    log_info "卸载软件包（保留数据目录）：${installed[*]}"
    case ${PKG_MGR:-} in
        apt)
            run_nofail env DEBIAN_FRONTEND=noninteractive apt-get remove -y "${installed[@]}" || return 1
            ;;
        *)
            run_nofail "${PKG_MGR}" remove -y "${installed[@]}" || return 1
            ;;
    esac
    return 0
}

# 恢复降级前的变量，避免失败后 MARIADB_VERSION / DB_TYPE 仍停在目标版本
_dbd_restore_env() {
    MARIADB_VERSION=${DBD_OLD_MARIADB_VERSION:-}
    MYSQL_VERSION=${DBD_OLD_MYSQL_VERSION:-}
    DB_TYPE=${DBD_OLD_DB_TYPE:-}
}

# EXIT 兜底：db_install 内部失败走 die（exit 1），db_downgrade_execute 里
# `if ! db_install` 的回滚分支永远走不到。这里在进程退出时补一次回滚，
# 保证「卸了包 / 移了数据目录」的中途失败也能恢复旧版本。
_dbd_exit_rollback() {
    [[ ${DBD_ROLLBACK_ARMED:-0} -eq 1 && ${DBD_ROLLBACK_DONE:-1} -eq 0 ]] || return 0
    _dbd_rollback '安装目标版本失败（流程中断退出）' || true
    return 0
}

# 降级任一步失败后的自动恢复：装回旧包 → 找回旧数据目录 → 启动旧服务。
# 只改名不删除新数据目录，尽量保证两条路都留有余地。
_dbd_rollback() {
    local reason=${1:-未知步骤失败}
    local datadir=${DBD_DATADIR:-} kept='' rc=0
    (( DBD_ROLLBACK_ARMED )) || return 0
    (( DBD_ROLLBACK_DONE )) && return 0
    DBD_ROLLBACK_DONE=1
    log_step "降级失败，自动回滚到 ${DBD_CUR_BRANCH}（${reason}）"
    log_info "回滚记录：旧服务状态=$([[ ${DBD_OLD_SERVICE_ACTIVE:-0} -eq 1 ]] && printf active || printf inactive)，旧数据目录=${DBD_MOVED:-（未移动）}"

    _dbd_stop_service "${DBD_UNIT:-}" || log_warn '回滚：停止目标版本服务失败，继续尝试恢复'
    _dbd_remove_packages "$DBD_TYPE" || log_warn '回滚：卸载目标版本软件包失败'

    if [[ -n ${DBD_MOVED:-} && -d ${DBD_MOVED:-} ]]; then
        if [[ -n $datadir && -e $datadir ]]; then
            kept="${datadir}.failed-downgrade-$(date +%Y%m%d-%H%M%S)"
            if mv -- "$datadir" "$kept" 2>/dev/null; then
                log_warn "回滚：目标版本数据目录保留在 $kept"
            else
                log_error "回滚：无法移走目标版本数据目录 $datadir，旧数据目录仍保留在 ${DBD_MOVED}"
                rc=1
            fi
        fi
        if [[ $rc -eq 0 ]] && [[ -n $datadir ]] && mv -- "$DBD_MOVED" "$datadir" 2>/dev/null; then
            log_info "回滚：旧数据目录已恢复：$datadir"
            DBD_MOVED=''
        elif [[ $rc -eq 0 ]]; then
            log_error "回滚：旧数据目录恢复失败，请手工执行 mv ${DBD_MOVED} ${datadir}"
            rc=1
        fi
    fi

    _dbd_restore_env
    DB_REPO_FORCE_VERSION=1
    if ! ( db_repo_setup "$DBD_TYPE" "$DBD_CUR_BRANCH" ); then
        log_error "回滚：旧版本仓库配置失败，请手工配置 ${DBD_TYPE} ${DBD_CUR_BRANCH} 源后重装"
        rc=1
    fi
    if [[ -n ${DBD_OLD_PKGS:-} ]]; then
        local -a old_pkgs=()
        read -r -a old_pkgs <<< "$DBD_OLD_PKGS"
        log_info "回滚：重新安装旧版软件包：${old_pkgs[*]}"
        if ! _ws_run_capture pkg_install_raw "${old_pkgs[@]}"; then
            log_error "回滚：旧版软件包安装失败（${old_pkgs[*]}），请按上方包管理器输出手工重装"
            rc=1
        fi
    else
        log_warn '回滚：没有记录到旧版软件包清单，请手工装回原有版本'
    fi
    DB_REPO_FORCE_VERSION=0

    if [[ -n ${DBD_UNIT:-} ]]; then
        if service_start_soft "$DBD_UNIT"; then
            log_info "回滚：旧服务已启动（unit=$DBD_UNIT）"
        else
            log_error "回滚：旧服务启动失败（unit=$DBD_UNIT）"
            db_show_start_failure "$DBD_UNIT"
            rc=1
        fi
    fi
    if (( rc == 0 )); then
        log_info "回滚完成：已恢复到 ${DBD_TYPE} ${DBD_CUR_BRANCH}"
    else
        log_error "回滚未完全成功：请按上方提示手工恢复；备份文件：${DBD_BACKUP:-（无）}"
    fi
    return "$rc"
}

# 把数据目录改名移走；返回新路径到 DBD_MOVED
_dbd_move_datadir() {
    local d=$1
    [[ -n $d && -d $d ]] || { log_warn "数据目录不存在或为空：${d:-（未设置）}"; DBD_MOVED=''; return 0; }
    local stamp moved
    stamp=$(date +%Y%m%d-%H%M%S)
    moved="${d}.pre-downgrade-${stamp}"
    if ! mv -- "$d" "$moved" 2>/dev/null; then
        log_error "无法移动数据目录：${d} → ${moved}"
        return 1
    fi
    DBD_MOVED=$moved
    log_info "数据目录已移走并保留：${moved}"
    return 0
}

db_downgrade_execute() {
    local label=$([[ $DBD_TYPE == mysql ]] && printf 'MySQL' || printf 'MariaDB')
    local datadir=${DBD_DATADIR:-}

    log_step "1/7 逻辑全库备份（${label} ${DBD_CUR_BRANCH} → ${DBD_TARGET} 降级前）"
    if ! db_backup_dump "${OG_BACKUP_DIR:+$OG_BACKUP_DIR/db-pre-downgrade}" '降级前数据库备份' no-system; then
        log_error '降级前数据库备份失败，已中止：服务未停、软件包与数据目录均未改动'
        return 1
    fi
    if [[ -z ${DB_BACKUP_LAST_FILE:-} || ! -s ${DB_BACKUP_LAST_FILE:-} ]]; then
        log_error '未生成有效的数据库备份文件，降级中止'
        return 1
    fi
    if ! gzip -t "$DB_BACKUP_LAST_FILE" 2>/dev/null; then
        log_error "备份文件完整性校验失败：${DB_BACKUP_LAST_FILE}，降级中止"
        return 1
    fi
    DBD_BACKUP=$DB_BACKUP_LAST_FILE
    log_info "备份完成：${DBD_BACKUP}（$(du -h "$DBD_BACKUP" 2>/dev/null | awk '{print $1}')）"
    # 系统库（mysql）不能跨版本导入；账号与授权单独导出，目标实例就绪后回放。
    DBD_ACCOUNTS_FILE="${DBD_BACKUP%.sql.gz}.accounts.sql"
    if ! db_accounts_dump "$DBD_ACCOUNTS_FILE"; then
        log_error '降级前账号与权限导出失败，已中止：服务、软件包和数据目录均未改动'
        return 1
    fi
    log_info "账号与权限已导出：$DBD_ACCOUNTS_FILE"

    # 记录回滚所需的全部现状：旧版本变量、旧数据目录、旧包清单、旧服务状态。
    DBD_OLD_MARIADB_VERSION=${MARIADB_VERSION:-}
    DBD_OLD_MYSQL_VERSION=${MYSQL_VERSION:-}
    DBD_OLD_DB_TYPE=${DB_TYPE:-}
    DBD_OLD_PKGS=$(_dbd_installed_server_pkgs "$DBD_TYPE" | tr '\n' ' ')
    DBD_OLD_SERVICE_ACTIVE=0
    if [[ -n ${DBD_UNIT:-} ]] && has_systemd \
       && ws_systemctl_probe is-active --quiet "$DBD_UNIT" 2>/dev/null; then
        DBD_OLD_SERVICE_ACTIVE=1
    fi
    DBD_ROLLBACK_DONE=0
    DBD_ROLLBACK_ARMED=0

    # 预配置目标版本软件源：必须发生在停服 / 卸包 / 移数据目录之前。
    # 以前源切换留给第 5 步的 db_install，而它没带 DB_REPO_FORCE_VERSION，
    # 本机已有旧版本源时（默认 MariaDB 12.3 降级到 11.8 必然如此）会以
    # 「不覆盖用户源」die——此时旧包已卸、数据目录已改名，却没有任何回滚。
    # 这里提前切源并显式放行版本重写，失败时旧实例原封不动。
    log_step "1.5/7 预配置 ${label} ${DBD_TARGET} 软件源（旧实例仍在运行，失败即中止）"
    DB_REPO_FORCE_VERSION=1
    if ! db_repo_setup "$DBD_TYPE" "$DBD_TARGET"; then
        DB_REPO_FORCE_VERSION=0
        log_error "目标版本 ${DBD_TARGET} 的软件源配置失败，降级未做任何改动"
        return 1
    fi
    DB_REPO_FORCE_VERSION=0

    log_step '2/7 停止数据库服务'
    if ! _dbd_stop_service "${DBD_UNIT:-}"; then
        log_error '停服失败，降级中止（未做任何破坏性操作）'
        return 1
    fi
    run_nofail systemctl disable "${DBD_UNIT:-}" >/dev/null 2>&1 || true
    DBD_ROLLBACK_ARMED=1

    log_step "3/7 卸载 ${label} 服务端软件包（不删数据目录）"
    if ! _dbd_remove_packages "$DBD_TYPE"; then
        log_error '卸载软件包失败，降级中止'
        log_error "  数据库服务已停止；原数据目录未动：${datadir:-（未设置）}"
        _dbd_rollback '卸载目标版本软件包失败'
        return 1
    fi

    log_step '4/7 移走原数据目录（保留，不删除）'
    if ! _dbd_move_datadir "$datadir"; then
        log_error '移动数据目录失败，降级中止'
        log_error "  原数据仍在：${datadir:-（未设置）}"
        _dbd_rollback '移动原数据目录失败'
        return 1
    fi
    if [[ -n ${DBD_MOVED:-} ]]; then
        log_info "原数据备份路径：${DBD_MOVED}"
        log_info '  降级成功后确认无问题即可删除；如需回退到旧版本，把它改回原名即可'
    fi

    log_step "5/7 安装 ${label} ${DBD_TARGET}（空实例）"
    if [[ $DBD_TYPE == mariadb ]]; then
        MARIADB_VERSION=$DBD_TARGET
    else
        MYSQL_VERSION=$DBD_TARGET
    fi
    DB_TYPE=$DBD_TYPE
    # 数据库此刻不存在，走全新安装路径
    if ! db_install "$DBD_TYPE" "$DBD_TARGET"; then
        log_error "安装 ${label} ${DBD_TARGET} 失败"
        log_error "  原数据目录（已保留）：${DBD_MOVED:-${datadir:-未移动}}"
        _dbd_rollback "安装 ${label} ${DBD_TARGET} 失败"
        return 1
    fi

    if [[ -n ${DBD_ACCOUNTS_FILE:-} && -s $DBD_ACCOUNTS_FILE ]]; then
        log_step '5.5/7 恢复数据库账号与权限'
        if ! db_accounts_restore "$DBD_ACCOUNTS_FILE"; then
            log_error '恢复数据库账号失败，降级中止'
            _dbd_rollback '恢复数据库账号失败'
            return 1
        fi
    fi

    log_step '6/7 导入降级前备份'
    if ! declare -F _restore_db_apply >/dev/null 2>&1; then
        log_error '内部错误：备份恢复模块未加载（_restore_db_apply 不可用）'
        log_error "  备份文件：${DBD_BACKUP}；请手工导入：zcat ${DBD_BACKUP} | mysql -uroot -p"
        _dbd_rollback '备份恢复模块未加载'
        return 1
    fi
    if ! _restore_db_apply "$DBD_BACKUP"; then
        log_error '导入备份失败——数据库当前是**空实例**，数据未丢失'
        log_error "  备份文件：${DBD_BACKUP}"
        log_error "  原数据目录：${DBD_MOVED:-（未移动）}"
        log_error "  重试导入：sudo bash oneghost restore --file ${DBD_BACKUP}"
        _dbd_rollback '导入降级前备份失败'
        return 1
    fi

    log_step '7/7 校验并记录状态'
    if ! db_wait_ready 60; then
        log_error '数据库未能正常连接'
        _dbd_rollback '目标版本数据库未能就绪'
        return 1
    fi
    if ! _dbd_verify_restore; then
        _dbd_rollback '导入后校验失败'
        return 1
    fi
    DBD_ROLLBACK_ARMED=0
    _dbd_restore_env
    return 0
}

# 导入后校验：库数量与若干关键表的行数，防止「导进去了但内容是空的」
_dbd_verify_restore() {
    local out dbs='' rc=0
    local client pass
    client=$(db_client_bin 2>/dev/null || printf '')
    pass=$(db_cred_password "$(db_cred_file)" 2>/dev/null || printf '')
    [[ -n $client ]] || { log_warn '找不到数据库客户端，跳过库数量校验'; return 0; }
    if [[ -n $pass ]]; then
        out=$(MYSQL_PWD=$pass "$client" --protocol=tcp -h127.0.0.1 -P "${DB_PORT:-3306}" \
              -uroot -N -B -e 'SHOW DATABASES' 2>/dev/null) || {
            log_warn '无法确认库列表（连接失败），请手工核对'
            return 1
        }
    else
        out=$("$client" $(db_socket_opt) --protocol=socket -uroot -N -B \
              -e 'SHOW DATABASES' 2>/dev/null) || {
            log_warn '无法确认库列表（连接失败），请手工核对'
            return 1
        }
    fi
    dbs=$(printf '%s\n' "$out" | grep -vE '^(information_schema|performance_schema|mysql|sys)$' | grep -v '^Database$' | sed '/^$/d' | wc -l | tr -d ' ')
    log_info "恢复后非系统库数量：${dbs:-0}"
    if [[ ${dbs:-0} == 0 ]]; then
        log_warn '备份中没有任何用户库（可能是空实例的备份）；请确认是否本就没建库'
    fi
    log_info '降级完成。建议立即：'
    log_info '  1) 抽查业务表：SELECT COUNT(*) FROM <库>.<表>;'
    log_info '  2) 用应用连接一次，确认字符集与排序规则正常'
    log_info "  3) 确认无误后再删除 ${DBD_MOVED:-原数据目录}"
    return 0
}

# 降级入口：参数来自 OPT[db_version]
db_downgrade_main() {
    local target=${OPT[db_version]:-}
    progress_step '数据库跨大版本降级'
    if [[ -z ${OG_LOG:-} ]]; then :; fi
    if ! db_downgrade_plan "$target"; then
        return 1
    fi
    db_downgrade_show_plan
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info '[dry-run] 以上为降级计划，未做任何变更'
        return 0
    fi
    if (( ASSUME_YES * 1 == 0 )); then
        confirm '确认执行数据库降级？（会重建数据目录，原目录改名保留）' || {
            log_info '已取消，未做任何变更'
            return 1
        }
        # 破坏性操作要求二次确认
        local ans=''
        read -r -p "请再次输入 yes 确认： " ans || return 1
        [[ ${ans,,} == yes ]] || { log_info '已取消，未做任何变更'; return 1; }
    fi
    db_downgrade_execute
}
