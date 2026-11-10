#!/usr/bin/env bash
# MySQL / MariaDB 安装（官方仓库）+ 安全初始化 + 调优片段 + 开机自启
# 重要：检测到已有数据库实例时，只确保服务在跑，绝不重置密码、绝不改写已有 my.cnf。

db_detect_unit() {
    local u
    for u in mariadb mysql mysqld; do
        if has_systemd && systemctl list-unit-files 2>/dev/null | grep -q "^${u}\.service"; then
            printf '%s' "$u"; return 0
        fi
        if [[ -f /etc/init.d/$u ]]; then printf '%s' "$u"; return 0; fi
    done
    printf 'mariadb'
}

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
                if [[ -f $repo_file ]]; then
                    log_info "MySQL 仓库文件已存在：$repo_file（不覆盖）"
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
                    tmp=$(mktemp)
                    printf '# Managed by webstack.sh — DO NOT EDIT\ndeb [signed-by=%s] %s %s mysql-%s-lts-community\n' \
                        "$keyring" "$mysql_base" "${OS_CODENAME}" "$ver" > "$tmp"
                    safe_install "$tmp" "$repo_file" 0644
                    rm -f "$tmp"
                    apt_update_once
                fi
            else
                repo_file=/etc/yum.repos.d/webstack-mysql.repo
                if [[ -f $repo_file ]]; then
                    log_info "MySQL 仓库文件已存在：$repo_file（不覆盖）"
                else
                    mysql_yum=$(mirror_pick mysql_yum)
                    tmp=$(mktemp)
                    cat > "$tmp" <<EOF
# Managed by webstack.sh — DO NOT EDIT
[mysql-${ver}-lts-community]
name=MySQL ${ver} LTS Community Server
baseurl=${mysql_yum}/mysql-${ver}-community/el/${OS_MAJOR}/\$basearch/
enabled=1
gpgcheck=1
gpgkey=https://repo.mysql.com/RPM-GPG-KEY-mysql-2023
module_hotfixes=true
EOF
                    safe_install "$tmp" "$repo_file" 0644
                    rm -f "$tmp"
                    run_nofail "$PKG_MGR" makecache -y || log_warn '仓库缓存刷新失败，请手工检查'
                fi
            fi ;;
    esac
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

db_secure_new() {
    local type=$1 pass cred tmp_pass sql_rc=1
    # 配置里显式给了 DB_ROOT_PASSWORD 就用它，否则生成随机密码
    pass=${DB_ROOT_PASSWORD:-}
    if [[ -z $pass ]]; then
        pass=$(openssl rand -base64 30 2>/dev/null | tr -dc 'A-Za-z0-9!@#%^+=' | head -c 22)
    fi
    [[ -n $pass ]] || die '无法生成随机数据库密码（openssl rand 失败）'
    cred=/root/.webstack_db_credentials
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

    local client
    client=$(command -v mariadb || command -v mysql || printf '')
    [[ -n $client ]] || { log_warn '未找到 mysql 客户端，跳过密码初始化'; return 0; }

    # 1) MariaDB / 部分 MySQL 允许 root 走 unix_socket 免密
    if "$client" --protocol=socket -uroot -e 'SELECT 1' >/dev/null 2>&1; then
        printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" "$pass" \
            | "$client" --protocol=socket -uroot >>"$WS_LOG" 2>&1 && sql_rc=0
    fi
    # 2) MySQL 首次安装会生成临时密码
    if (( sql_rc != 0 )) && [[ -f /var/log/mysqld.log ]]; then
        tmp_pass=$(grep -i 'temporary password' /var/log/mysqld.log | tail -n1 | awk '{print $NF}')
        if [[ -n ${tmp_pass:-} ]]; then
            printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" "$pass" \
                | "$client" -uroot -p"$tmp_pass" --connect-expired-password >>"$WS_LOG" 2>&1 && sql_rc=0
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
        log_warn "无法自动设置 root 密码（常见于 unix_socket 认证或临时密码已过期）"
        log_warn "密码已记录在 $cred，请手工核对后删除该文件的 STATUS 行"
    fi
}

db_install() {
    local type=$1 ver=$2 pkg unit
    log_step "组件：${type} ${ver}"
    [[ $type == none ]] && { log_info '按配置跳过数据库安装'; return 0; }

    if db_installed; then
        log_warn '检测到已有数据库实例：跳过安装、跳过配置、不重置 root 密码（保护既有数据）'
        unit=$(db_detect_unit)
        service_ctl enable-now "$unit"
        return 0
    fi

    [[ $type == mysql && $ver == 9.7 ]] && \
        log_warn 'MySQL 9.7 LTS 的官方仓库在部分发行版尚未提供；若下一步找不到包，请改用 8.4'

    db_repo_setup "$type" "$ver"
    # apt 系仓库脚本执行后需要刷新索引
    [[ ${PKG_MGR:-} == apt ]] && apt_update_once

    pkg=$(db_pick_package "$type") || die \
        "仓库中找不到 ${type} ${ver} 的服务端包。请核对版本与发行版兼容性（--list-versions），或手工配置官方仓库后重试。"
    log_info "安装服务端包：$pkg"
    pkg_install "$pkg"

    db_installed || die "${type} 安装后仍找不到客户端，请检查 $WS_LOG"
    state_set "db-${type}-${ver}" "$ver"

    db_configure "$type"
    db_secure_new "$type"

    unit=$(db_detect_unit)
    service_ctl enable-now "$unit"
    log_info "${type} 已启动并设为开机自启（unit=$unit，仅监听 ${DB_BIND_ADDRESS:-127.0.0.1}）"
}
