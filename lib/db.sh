#!/usr/bin/env bash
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
    [[ -f "/etc/init.d/$u" ]] && return 0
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

# 传 type 时按类型优先（mysql → mysqld 优先）；不传则按 mysqld/mariadb/mysql 顺序
db_detect_unit() {
    local want=${1:-} u
    for u in $(db_unit_candidates "$want"); do
        if db_unit_exists "$u"; then printf '%s' "$u"; return 0; fi
    done
    db_unit_candidates "$want" | head -n1
}

db_client_bin() { command -v mariadb || command -v mysql || printf ''; }

db_installed() {
    command -v mariadb >/dev/null 2>&1 || command -v mysql >/dev/null 2>&1 || \
        pkg_installed mariadb-server || pkg_installed mysql-community-server || pkg_installed mysql-server
}

db_config_dir() {
    local d
    for d in /etc/mysql/mariadb.conf.d /etc/mysql/mysql.conf.d /etc/my.cnf.d /etc/mysql/conf.d; do
        [[ -d $d ]] && { printf '%s' "$d"; return 0; }
    done
    printf '/etc/my.cnf.d'
}

db_repo_setup() {
    local type=$1 ver=$2 tmp repo_file setup_script key_tmp keyring
    local mysql_base mysql_yum mirror_apt mirror_yum mark f
    log_step "配置 ${type} ${ver} 官方仓库"
    case $type in
        mariadb)
            # 官方仓库配置脚本：下载到本地再执行（不管道直跑远端脚本），便于审计与重试
            if [[ -f /etc/apt/sources.list.d/mariadb.list || -f /etc/yum.repos.d/mariadb.repo ]]; then
                log_info '检测到已有 MariaDB 仓库配置，跳过（不覆盖用户源）'
                return 0
            fi
            setup_script="$SRC_CACHE_DIR/mariadb_repo_setup"
            if [[ ! -f $setup_script ]]; then
                mirror_download mariadb_setup "$setup_script" 'mariadb_repo_setup' \
                    || die 'mariadb_repo_setup 下载失败（可手工配置官方源后重试，或加 --mirror cn）'
            fi
            run bash "$setup_script" --mariadb-server-version="mariadb-${ver}" \
                --skip-maxscale --skip-tools
            # 脚本生成的源文件仍指向官方域名；启用镜像时只替换前缀，刷新失败自动还原
            if mirror_enabled; then
                mirror_apt=$(mirror_pick mariadb_apt)
                mirror_yum=$(mirror_pick mariadb_yum)
                mark=${#WS_MIRROR_ORIG_FILES[@]}
                for f in /etc/apt/sources.list.d/*mariadb* /etc/apt/sources.list.d/*MariaDB*; do
                    [[ -f $f ]] || continue
                    mirror_rewrite_repo_file "$f" \
                        "${MIRROR_MARIADB_APT_OFFICIAL:-https://apt.mariadb.org/mariadb/repo}" "$mirror_apt"
                    # 新版官方仓库用 deb.mariadb.org/<ver>/<dist>，镜像对应 <mirror>/<ver>/<dist>
                    mirror_rewrite_repo_file "$f" 'https://deb.mariadb.org' "$mirror_apt"
                    mirror_rewrite_repo_file "$f" 'http://apt.mariadb.org/mariadb/repo' "$mirror_apt"
                done
                for f in /etc/yum.repos.d/*mariadb* /etc/yum.repos.d/*MariaDB*; do
                    [[ -f $f ]] || continue
                    mirror_rewrite_repo_file "$f" \
                        "${MIRROR_MARIADB_YUM_OFFICIAL:-http://yum.mariadb.org}" "$mirror_yum"
                    mirror_rewrite_repo_file "$f" 'https://yum.mariadb.org' "$mirror_yum"
                done
                mirror_verify_repos "$mark" || \
                    log_warn 'MariaDB 镜像源刷新失败，已还原官方仓库前缀（不影响后续安装）'
            fi
            ;;
        mysql)
            if [[ ${PKG_MGR:-} == apt ]]; then
                repo_file=/etc/apt/sources.list.d/webstack-mysql.list
                DB_REPO_FILE=$repo_file
                if [[ $(db_repo_owner "$repo_file") == foreign ]]; then
                    log_warn "检测到用户自建 MySQL 仓库：$repo_file（不覆盖，只校验它能否提供 mysql-community-server）"
                    DB_REPO_SOURCE='用户自建（脚本未改动）'
                    apt_update_once
                else
                    keyring=/usr/share/keyrings/mysql-webstack.gpg
                    if [[ ! -f $keyring ]]; then
                        key_tmp=$(mktemp)
                        if ! mirror_download mysql_key "$key_tmp" 'MySQL 仓库公钥'; then
                            rm -f "$key_tmp"
                            die 'MySQL 仓库公钥下载失败（检查网络，或加 --mirror cn）'
                        fi
                        gpg --dearmor -o "$keyring" "$key_tmp" >>"$WS_LOG" 2>&1 \
                            || { rm -f "$key_tmp" "$keyring"; die 'MySQL 仓库公钥 dearmor 失败'; }
                        rm -f "$key_tmp"
                    fi
                    # 中科大 mysql-repo 与官方 apt 布局一致；镜像不可达时 mirror_pick 返回官方地址
                    mysql_base=$(mirror_pick mysql_apt "OS=${OS_ID}" "CODENAME=${OS_CODENAME}")
                    [[ $(db_repo_owner "$repo_file") == ours ]] && \
                        log_info "MySQL 仓库由本脚本托管，按当前版本 ${ver} 校验并同步：$repo_file"
                    tmp=$(mktemp)
                    printf '# Managed by webstack.sh — DO NOT EDIT\ndeb [signed-by=%s] %s %s mysql-%s-lts-community\n' \
                        "$keyring" "$mysql_base" "${OS_CODENAME}" "$ver" > "$tmp"
                    safe_install "$tmp" "$repo_file" 0644
                    rm -f "$tmp"
                    DB_REPO_SOURCE=$mysql_base
                    apt_update_once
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

# 该 baseurl 上是否真的有 mysql-<ver> 的 repodata：只探目录首页会被骗，
# 因为镜像常常镜像了 /mysql/yum 却不含新版本子目录。
db_mysql_repodata_ok() {
    local base=$1 ver=$2 url
    [[ ${DRY_RUN:-0} -eq 1 ]] && return 0
    url="${base%/}/mysql-${ver}-community/el/${OS_MAJOR}/$(uname -m)/repodata/repomd.xml"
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

# 写 repo 文件（safe_install 内部会判断是否脚本托管：托管则备份重写，用户自建则只落 .dist）
db_mysql_repo_write() {
    local ver=$1 base=$2 file=$3 tmp
    tmp=$(mktemp)
    cat > "$tmp" <<EOF
# Managed by webstack.sh — DO NOT EDIT
[mysql-${ver}-lts-community]
name=MySQL ${ver} LTS Community Server
baseurl=${base%/}/mysql-${ver}-community/el/${OS_MAJOR}/\$basearch/
enabled=1
gpgcheck=1
gpgkey=${MIRROR_MYSQL_KEY_OFFICIAL:-https://repo.mysql.com/RPM-GPG-KEY-mysql-2023}
module_hotfixes=true
EOF
    safe_install "$tmp" "$file" 0644
    rm -f "$tmp"
}

db_mysql_repo_yum() {
    # DB_REPO_YUM_DIR 仅用于离线测试注入；生产环境一律 /etc/yum.repos.d
    local ver=$1 file="${DB_REPO_YUM_DIR:-/etc/yum.repos.d}/webstack-mysql.repo"
    local owner official base
    DB_REPO_FILE=$file
    owner=$(db_repo_owner "$file")
    official=$(mirror_tpl "${MIRROR_MYSQL_YUM_OFFICIAL:-https://repo.mysql.com/yum}")

    if [[ $owner == foreign ]]; then
        log_warn "检测到用户自建 MySQL 仓库：$file（不覆盖，只校验它能否提供 mysql-community-server）"
        DB_REPO_SOURCE='用户自建（脚本未改动）'
        run_nofail "$PKG_MGR" -q makecache >/dev/null 2>&1 || log_warn '仓库缓存刷新失败，请手工执行 makecache'
        return 0
    fi

    # 版本化探针：镜像必须真的带该版本的 repodata，否则写进去也是空仓库
    base=$(mirror_pick mysql_yum "VER=$ver" "OS_MAJOR=$OS_MAJOR" "ARCH=$(uname -m)")
    if ! db_mysql_repodata_ok "$base" "$ver"; then
        log_warn "镜像上没有 mysql ${ver}（el/${OS_MAJOR}/$(uname -m)）的 repodata：$base"
        [[ $base == "$official" ]] || log_warn "改为回落官方源：$official"
        base=$official
    fi
    if ! db_mysql_repodata_ok "$base" "$ver"; then
        log_warn "官方源也探测不到 mysql ${ver}（el/${OS_MAJOR}）的 repodata；该版本可能尚未提供，建议改用 8.4"
    fi

    if [[ $owner == ours ]]; then
        log_info "MySQL 仓库由本脚本托管，按当前版本 ${ver} 校验并同步：$file"
    fi
    db_mysql_repo_write "$ver" "$base" "$file"
    DB_REPO_SOURCE=$base
    run_nofail "$PKG_MGR" -q makecache || log_warn '仓库缓存刷新失败，继续尝试安装（详见日志）'
}

db_pick_package() {
    local type=$1 p
    local candidates=()
    case $type in
        mariadb) candidates=(mariadb-server) ;;
        mysql)   candidates=(mysql-community-server mysql-server) ;;
    esac
    for p in "${candidates[@]}"; do
        [[ -z $p ]] && continue
        if pkg_available "$p"; then printf '%s' "$p"; return 0; fi
    done
    return 1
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
            repos=$("$PKG_MGR" -q repolist --enabled 2>/dev/null | grep -iE 'mysql|mariadb' | head -n 8)
            if [[ -n $repos ]]; then
                while IFS= read -r line; do log_error "  已启用  ：$line"; done <<<"$repos"
            else
                log_error '  已启用  ：没有任何 mysql / mariadb 仓库（repo 文件可能未生效）'
            fi
            local avail
            avail=$("$PKG_MGR" -q --showduplicates list available 'mysql-community-server*' 2>&1 | tail -n 8)
            if [[ -n $avail ]]; then
                while IFS= read -r line; do log_error "  可见包  ：$line"; done <<<"$avail"
            else
                log_error '  可见包  ：仓库里没有任何 mysql-community-server* 包'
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
        log_error '  处置建议：换 --no-mirror 重跑，或核对 mariadb_repo_setup 是否支持该版本。'
    fi
    log_error '  系统未安装数据库，可直接修复后重跑同一命令（已完成的组件会自动跳过）。'
}

db_buffer_pool() {
    [[ ${DB_INNODB_BUFFER_POOL:-auto} != auto ]] && { printf '%s' "$DB_INNODB_BUFFER_POOL"; return 0; }
    local total mb
    total=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || printf 0)
    mb=$(( total / 2 ))
    (( mb < 128 )) && mb=128
    (( mb > 4096 )) && mb=4096
    printf '%sM' "$mb"
}

db_configure() {
    local type=$1 dir tmp pool
    dir=$(db_config_dir)
    mkdir -p "$dir"
    pool=$(db_buffer_pool)
    tmp=$(mktemp)
    local slow=0
    is_true "${DB_SLOW_QUERY_LOG:-yes}" && slow=1
    render_tpl "$WS_TPL_DIR/db-tuning.cnf.tpl" "$tmp" \
        "DB_BIND_ADDRESS=${DB_BIND_ADDRESS:-127.0.0.1}" \
        "DB_INNODB_BUFFER_POOL=$pool" \
        "DB_SLOW_QUERY=$slow"
    safe_install "$tmp" "$dir/99-webstack.cnf" 0644
    rm -f "$tmp"
    local bin
    bin=$(command -v mariadbd || command -v mysqld || printf '')
    if [[ -n $bin ]] && "$bin" --validate-config >/dev/null 2>&1; then
        if ! "$bin" --validate-config >>"$WS_LOG" 2>&1; then
            log_error "数据库配置校验失败，回滚 99-webstack.cnf"
            rollback
            return 1
        fi
        log_debug '数据库配置校验通过'
    fi
    log_info "数据库调优片段：$dir/99-webstack.cnf（buffer pool=${pool}）"
}

db_cred_password() {
    local f=${1:-/root/.webstack_db_credentials}
    [[ -f $f ]] || return 1
    sed -n 's/^DB_ROOT_PASSWORD=//p' "$f" 2>/dev/null | head -n1
}

# 等数据库真正能连上：装完包后首次启动要初始化数据目录，几秒到几十秒不等。
# 早先的实现装完包立刻 ALTER USER，必然失败并留下「无法自动设置 root 密码」
# 这条误导性告警 —— 真正的原因是服务当时还没起来。
db_wait_ready() {
    local tries=${1:-60} i adm c
    adm=$(command -v mysqladmin || command -v mariadb-admin || printf '')
    c=$(db_client_bin)
    for (( i = 0; i < tries; i++ )); do
        if [[ -n $adm ]] && "$adm" ping --silent >/dev/null 2>&1; then return 0; fi
        if [[ -n $c ]] && "$c" -uroot -e 'SELECT 1' >/dev/null 2>&1; then return 0; fi
        if [[ -S /run/mysqld/mysqld.sock || -S /var/lib/mysql/mysql.sock || -S /tmp/mysql.sock ]]; then
            # socket 已出现：再给 2 秒让 grant 表加载完
            sleep 2
            return 0
        fi
        sleep 1
    done
    return 1
}

# MySQL 首次初始化会把临时密码写进错误日志，但位置随发行版/配置而变：
# 官方 8.4 包默认 /var/log/mysqld.log，部分发行版是 /var/log/mysql/error.log，
# 还有把 log_error 配到 datadir 下 *.err 的。逐个探，探到为止。
db_temp_password() {
    local f line
    local -a cands=(/var/log/mysqld.log /var/log/mysql/error.log /var/log/mysql/mysqld.log
                    /var/lib/mysql/*.err /var/lib/mysql/*.log)
    for f in "${cands[@]}"; do
        [[ -f $f ]] || continue
        line=$(grep -i 'temporary password' "$f" 2>/dev/null | tail -n1)
        [[ -n $line ]] || continue
        printf '%s' "${line##* }"
        return 0
    done
    return 1
}

db_secure_new() {
    local type=$1 pass cred tmp_pass sql_rc=1
    cred=/root/.webstack_db_credentials
    local client
    client=$(db_client_bin)
    [[ -n $client ]] || { log_warn '未找到 mysql 客户端，跳过密码初始化'; return 0; }

    # 重入保护：已有凭据且能登录 → 说明上一轮已经设好了，绝不重新生成
    # （否则每次重跑都会把密码轮换掉，写进 my.cnf 的旧密码与运维记录全部失效）
    if [[ -f $cred ]]; then
        local old
        old=$(db_cred_password "$cred" 2>/dev/null || printf '')
        if [[ -n $old ]] && "$client" -uroot -p"$old" -e 'SELECT 1' >/dev/null 2>&1; then
            log_info "root 密码已生效，保持不变（凭据文件 $cred）"
            return 0
        fi
    fi

    # 配置里显式给了 DB_ROOT_PASSWORD 就用它，否则生成随机密码
    pass=${DB_ROOT_PASSWORD:-}
    if [[ -z $pass ]]; then
        pass=$(openssl rand -base64 30 2>/dev/null | tr -dc 'A-Za-z0-9!@#%^+=' | head -c 22)
    fi
    [[ -n $pass ]] || die '无法生成随机数据库密码（openssl rand 失败）'
    if [[ -f $cred ]]; then
        backup_path "$cred" >/dev/null
    fi
    umask 077
    {
        printf '# webstack 生成的数据库凭据（权限 600，请妥善保管）\n'
        printf '# 生成时间：%s  实例：%s\n' "$(date -Iseconds)" "$type"
        printf 'DB_ROOT_PASSWORD=%s\n' "$pass"
    } > "$cred"
    chmod 600 "$cred"
    umask 022

    # 1) MariaDB / 部分 MySQL 允许 root 走 unix_socket 免密
    if "$client" --protocol=socket -uroot -e 'SELECT 1' >/dev/null 2>&1; then
        printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" "$pass" \
            | "$client" --protocol=socket -uroot >>"$WS_LOG" 2>&1 && sql_rc=0
    fi
    # 2) MySQL 首次安装会生成临时密码（位置因发行版而异，见 db_temp_password）
    if (( sql_rc != 0 )); then
        tmp_pass=$(db_temp_password 2>/dev/null || printf '')
        if [[ -n ${tmp_pass:-} ]]; then
            log_info '检测到首次安装的临时密码，用它登录并改密'
            printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" "$pass" \
                | "$client" -uroot -p"$tmp_pass" --connect-expired-password >>"$WS_LOG" 2>&1 && sql_rc=0
        else
            log_debug '未在任何候选错误日志中找到 temporary password 行'
        fi
    fi
    if (( sql_rc == 0 )); then
        # 只做最小必要清理，不调用交互式 mysql_secure_installation
        "$client" --protocol=socket -uroot -p"$pass" \
            -e "DELETE FROM mysql.user WHERE User=''; DROP DATABASE IF EXISTS test; DELETE FROM mysql.db WHERE Db LIKE 'test%'; FLUSH PRIVILEGES;" \
            >>"$WS_LOG" 2>&1 || log_warn '清理匿名/test 库时出现告警，详见日志'
        log_info "数据库 root 密码已设置，凭据文件：$cred（600）"
    else
        printf 'DB_ROOT_PASSWORD_STATUS=未自动生效（请手工执行 ALTER USER，或检查 unix_socket 认证）\n' >> "$cred"
        log_warn "无法自动设置 root 密码（服务未就绪 / unix_socket 认证 / 临时密码已被前一次尝试消费）"
        log_warn "密码已记录在 $cred，请手工核对后删除该文件的 STATUS 行"
        log_warn "手工修复：grep -i 'temporary password' /var/log/mysqld.log 取临时密码登录，"
        log_warn "        再执行 ALTER USER 'root'@'localhost' IDENTIFIED BY '<$cred 里的密码>';"
        log_warn "        （密码本身是对的，只是没写进数据库；站点建库/建用户不依赖这一步）"
    fi
}

db_install() {
    local type=$1 ver=$2 pkg unit
    progress_step "组件：${type} ${ver}（仓库安装 + 初始化）"
    [[ $type == none ]] && { log_info '按配置跳过数据库安装'; return 0; }

    # 已有实例但状态里没有「本脚本装过」的标记 → 别人装的，只保证服务在跑，
    # 绝不改配置、不重置密码（保护既有数据）。
    if db_installed && ! state_has "db-${type}-${ver}"; then
        log_warn '检测到已有数据库实例（非本脚本安装）：跳过安装与配置、不重置 root 密码（保护既有数据）'
        unit=$(db_detect_unit "$type")
        service_ctl enable-now "$unit"
        return 0
    fi

    # 本脚本装过（状态标记存在）：上一次可能停在装包之后、启用服务之前，
    # 重入时补齐「配置 + 启动 + 密码」，不重建数据目录、不覆盖已有密码。
    if db_installed; then
        log_info "检测到本脚本已安装 ${type} ${ver}：跳过装包，补齐配置 / 服务 / root 密码（重复执行安全）"
        db_configure "$type"
        db_start_and_secure "$type"
        return 0
    fi

    [[ $type == mysql && $ver == 9.7 ]] && \
        log_warn 'MySQL 9.7 LTS 的官方仓库在部分发行版尚未提供；若下一步找不到包，请改用 8.4'

    db_repo_setup "$type" "$ver"
    # apt 系仓库脚本执行后需要刷新索引
    [[ ${PKG_MGR:-} == apt ]] && apt_update_once

    pkg=$(db_pick_package "$type") || {
        db_diag_missing_pkg "$type" "$ver"
        die "仓库中找不到 ${type} ${ver} 的服务端包（诊断见上）。版本 / 发行版兼容性见 --list-versions。"
    }
    log_info "安装服务端包：$pkg"
    pkg_install "$pkg"

    db_installed || die "${type} 安装后仍找不到客户端，请检查 $WS_LOG"
    state_set "db-${type}-${ver}" "$ver"
    # 记录实际装上的服务端包名：卸载时按记录反装，兼容各发行版不同的包名
    state_set "db-${type}-${ver}-pkg" "$pkg"

    db_configure "$type"
    db_start_and_secure "$type"
}

# 启动数据库并设置 root 密码。顺序很重要：必须先起服务、等它就绪，再改密码；
# 反过来的话新装的 MySQL 连不上（还没启动、临时密码也还没生成），
# 只会得到一条「无法自动设置 root 密码」的误导告警。
db_start_and_secure() {
    local type=$1 unit related
    unit=$(db_detect_unit "$type")

    if ! db_unit_exists "$unit"; then
        log_error "找不到 ${type} 的服务单元（候选：$(db_unit_candidates "$type" | tr '\n' ' ')）"
        related=$(db_related_units)
        if [[ -n $related ]]; then
            log_error "本机实际存在的相关单元：$related"
        else
            log_error '本机没有任何 mysql / mariadb 相关单元，包可能只装了客户端'
        fi
        die "${type} 已安装但无法设为开机自启：服务单元缺失（排查日志 $WS_LOG）"
    fi

    service_ctl enable-now "$unit"
    state_set "db-${type}-unit" "$unit"

    # 首次启动要初始化数据目录（1~2GB 内存的小机器上要几十秒），60 秒不够时再等一轮
    if db_wait_ready 60 || db_wait_ready 60; then
        log_info "数据库服务已就绪（unit=$unit）"
    else
        log_warn "unit=$unit 已启动，但 120 秒内未能连接；仍会尝试设置 root 密码"
        log_warn "若这是刚装完的新实例，初始化可能还没结束：稍等片刻重跑本命令即可补齐密码"
    fi

    db_secure_new "$type"
    log_info "${type} 已启动并设为开机自启（unit=$unit，仅监听 ${DB_BIND_ADDRESS:-127.0.0.1}）"
}
