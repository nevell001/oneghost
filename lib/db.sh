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
    # DB_CONFIG_DIR 仅用于离线测试注入；生产环境按下面的顺序探测
    [[ -n ${DB_CONFIG_DIR:-} ]] && { printf '%s' "$DB_CONFIG_DIR"; return 0; }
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
        run_nofail "${PKG_MGR:-}" -q makecache >/dev/null 2>&1 || log_warn '仓库缓存刷新失败，请手工执行 makecache'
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
    run_nofail "${PKG_MGR:-}" -q makecache || log_warn '仓库缓存刷新失败，继续尝试安装（详见日志）'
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
            repos=$("${PKG_MGR:-}" -q repolist --enabled 2>/dev/null | grep -iE 'mysql|mariadb' | head -n 8)
            if [[ -n $repos ]]; then
                while IFS= read -r line; do log_error "  已启用  ：$line"; done <<<"$repos"
            else
                log_error '  已启用  ：没有任何 mysql / mariadb 仓库（repo 文件可能未生效）'
            fi
            local avail
            avail=$("${PKG_MGR:-}" -q --showduplicates list available 'mysql-community-server*' 2>&1 | tail -n 8)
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
db_cred_file() { printf '%s' "${DB_CRED_FILE:-/root/.webstack_db_credentials}"; }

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
        config) DB_ROOT_PASSWORD=${WS_DB_PASSWORD_CONF:-} ;;
    esac
    return 0
}

# 清单里显示的一行说明（不回显明文密码）
db_password_label() {
    local n
    case ${OPT[db_pw_mode]-} in
        auto)   printf '自动生成 22 位随机密码（写入 0600 凭据文件，安装结束显示一次）' ; return 0 ;;
        manual)
            n=${#DB_ROOT_PASSWORD}
            printf '手动指定（%s 位；安装结束显示一次并写入 0600 凭据文件）' "$n"
            return 0 ;;
    esac
    if [[ -n ${DB_ROOT_PASSWORD:-} ]]; then
        printf '由配置文件指定（%s 位；安装结束显示一次并写入 0600 凭据文件）' "${#DB_ROOT_PASSWORD}"
    else
        printf '自动生成 22 位随机密码（配置未指定；写入 0600 凭据文件）'
    fi
}

# --db-root-password -：交互式隐藏输入，避免密码落进 shell 历史与 ps。
# 只在计划阶段问一次（返回阶段 2 再回来不重复问）。
db_password_prompt_if_dash() {
    [[ ${OPT[db_root_password]-} == '-' ]] || return 0
    [[ ${WS_DB_PW_PROMPTED:-0} -eq 1 ]] && return 0
    WS_DB_PW_PROMPTED=1
    local p1 p2
    p1=$(ask_secret '  数据库 root 密码（不回显）: ')
    db_password_policy_check "$p1" || die '数据库 root 密码不符合要求（见上）'
    p2=$(ask_secret '  再输入一次确认: ')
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
        *)      p=${WS_DB_PASSWORD_CONF:-} ;;
    esac
    if [[ -z $p ]]; then
        [[ $mode == manual ]] && \
            die '已选择手动指定 root 密码但值为空：请用 --db-root-password <密码>（或用 --db-root-password auto 改回自动生成）'
        return 0
    fi
    db_password_policy_check "$p" || die '数据库 root 密码不符合要求（见上），请修改后重跑'
    return 0
}

# 执行结束时的一行结论（ws_summary / status 共用）
db_cred_brief() {
    local cred status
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

# SQL 字面量转义：反斜杠和单引号都要处理，否则密码带 ' 时 ALTER 语句语法错误，
# 日志里只有一条 ERROR 1064，用户完全看不出是密码字符的问题。
db_sql_escape() {
    local s=${1-}
    s=${s//\\/\\\\}
    s=${s//\'/\'\'}
    printf '%s' "$s"
}

db_random_password() {
    local p=''
    if command -v openssl >/dev/null 2>&1; then
        p=$(openssl rand -base64 48 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 22)
    fi
    if [[ -z $p && -r /dev/urandom ]]; then
        p=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 22)
    fi
    printf '%s' "$p"
}

# 手动指定的密码过一遍门槛。只做必要拦截：空 / 含控制字符 / 太短。
# 不限制大小写数字符号 —— 口令策略是用户的事，脚本只校验「能不能写进 SQL」。
db_password_policy_check() {
    local p=${1-}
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
        "$client" --protocol=socket -uroot -e 'SELECT 1' >/dev/null 2>&1
    else
        "$client" -uroot -p"$pass" -e 'SELECT 1' >/dev/null 2>&1
    fi
}

db_root_socket_ok() { db_root_login_ok ''; }

# 认证方式：socket = 免密走本地 socket（MariaDB unix_socket / Debian auth_socket）
#           其它值 = 当作现有密码登录
db_apply_root_password() {
    local pass=$1 auth=${2:-socket} client sql
    client=$(db_client_bin)
    [[ -n $client ]] || return 1
    sql="ALTER USER 'root'@'localhost' IDENTIFIED BY '$(db_sql_escape "$pass")';"
    if [[ $auth == socket ]]; then
        printf '%s\n' "$sql" | "$client" --protocol=socket -uroot >>"$WS_LOG" 2>&1
        return $?
    fi
    # MySQL 首次安装的临时密码是「过期」状态，必须带 --connect-expired-password；
    # MariaDB 老客户端不认这个参数，所以去掉再试一次。
    printf '%s\n' "$sql" | "$client" -uroot -p"$auth" --connect-expired-password >>"$WS_LOG" 2>&1 && return 0
    printf '%s\n' "$sql" | "$client" -uroot -p"$auth" >>"$WS_LOG" 2>&1
}

db_write_credentials() {
    local type=$1 pass=$2 status=$3 cred prev
    cred=$(db_cred_file)
    prev=''
    [[ -f $cred ]] && prev=$(db_cred_password "$cred" 2>/dev/null || printf '')
    # 只在内容将变化时备份，避免每次重跑都堆一份无意义副本
    if [[ -f $cred && $prev != "$pass" ]]; then backup_path "$cred" >/dev/null 2>&1 || true; fi
    umask 077
    {
        printf '# webstack 生成的数据库凭据（权限 600，请妥善保管）\n'
        printf '# 生成时间：%s  实例：%s %s\n' "$(date -Iseconds)" "$type" "${DB_INSTALLED_VERSION:-}"
        printf '# 连接：mysql -uroot -p"$(sed -n "s/^DB_ROOT_PASSWORD=//p" %s)" -h127.0.0.1\n' "$cred"
        printf 'DB_ROOT_USER=root\n'
        printf 'DB_ROOT_HOST=localhost\n'
        printf 'DB_ROOT_PASSWORD=%s\n' "$pass"
        if [[ $status == ok ]]; then
            printf 'DB_ROOT_PASSWORD_STATUS=ok（已用新密码回读验证可登录）\n'
        else
            printf 'DB_ROOT_PASSWORD_STATUS=未生效（自动改密全部失败，见安装日志末尾的手工修复步骤）\n'
        fi
    } > "$cred"
    chmod 600 "$cred" 2>/dev/null || log_warn "无法把 $cred 设为 600，请手工 chmod 600"
    umask 022
}

# 把密码「当面」告诉用户一次：终端直接打印，不写日志文件（日志权限更宽）
db_report_credentials() {
    local cred=$1 pass=$2
    printf '\n  ┌─ 数据库 root 账号已就绪 ───────────────────────────────\n' >&2
    printf '  │ 账号    ： root@localhost（仅本地 socket / 127.0.0.1）\n' >&2
    printf '  │ 密码    ： %s\n' "$pass" >&2
    printf '  │ 凭据文件： %s（600）\n' "$cred" >&2
    printf '  │ 连接    ： mysql -uroot -p"$(sed -n "s/^DB_ROOT_PASSWORD=//p" %s)"\n' "$cred" >&2
    printf '  │ 提示    ： 密码只在这里显示一次，请自行转存到你的密码管理器\n' >&2
    printf '  └────────────────────────────────────────────────────────\n\n' >&2
}

db_post_secure() {
    local client pass=$1
    client=$(db_client_bin)
    # 只做最小必要清理，不调用交互式 mysql_secure_installation
    "$client" -uroot -p"$pass" -e \
        "DELETE FROM mysql.user WHERE User=''; DROP DATABASE IF EXISTS test; DELETE FROM mysql.db WHERE Db LIKE 'test%'; FLUSH PRIVILEGES;" \
        >>"$WS_LOG" 2>&1 || log_warn '清理匿名用户 / test 库时出现告警（不影响 root 密码，详见日志）'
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

db_reset_cleanup() {
    local unit=$1 cnf=$2
    [[ -f $cnf ]] && rm -f "$cnf" 2>/dev/null
    if [[ -f $cnf ]]; then
        log_error "无法删除临时配置 $cnf —— 数据库此刻处于「不校验密码」模式，绝对不能就这么留着！"
        log_error "请立刻手工执行：rm -f $cnf && systemctl restart $unit"
        die 'skip-grant-tables 临时配置清理失败，出于安全必须中止'
    fi
    db_restart_unit "$unit" || {
        log_error "重启 $unit 失败，请手工 systemctl restart $unit 恢复"
        return 1
    }
    return 0
}

db_reset_root_by_skip_grant() {
    local type=$1 pass=$2 unit dir cnf tmp client rc=1
    unit=$(db_detect_unit "$type")
    dir=$(db_config_dir)
    cnf="$dir/zz-webstack-root-reset.cnf"
    client=$(db_client_bin)
    [[ -n $client ]] || return 1
    log_warn '改用 skip-grant-tables 临时重启来重置 root 密码（仅本次新装实例；期间不接受网络连接）'
    tmp=$(mktemp)
    cat > "$tmp" <<'EOF'
# Managed by webstack.sh — 临时用于重置 root 密码，重置完成后自动删除
[mysqld]
skip-grant-tables
skip-networking
EOF
    safe_install "$tmp" "$cnf" 0644
    rm -f "$tmp"

    if ! db_restart_unit "$unit"; then
        log_error '写入临时免密配置后服务启动失败'
        db_reset_cleanup "$unit" "$cnf" || true
        return 1
    fi
    # 免密模式下也要先 FLUSH PRIVILEGES 才能改账号（MySQL 8 起的行为）
    if printf "FLUSH PRIVILEGES;\nALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" \
        "$(db_sql_escape "$pass")" | "$client" --protocol=socket -uroot >>"$WS_LOG" 2>&1; then
        rc=0
    fi
    db_reset_cleanup "$unit" "$cnf" || return 1
    return $rc
}

# 主流程：确定密码 → 多策略改密 → 回读验证 → 写凭据 → 告知用户
# 返回 0 = 已设置并验证；1 = 未完成（调用方负责提示，不在此处 die，
# 因为密码失败不该把已装好的 Nginx/PHP 一起废掉）
db_secure_new() {
    local type=$1 cred pass client tmp_pass strategy=''

    cred=$(db_cred_file)
    client=$(db_client_or_warn)
    [[ -n $client ]] || return 0
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info '[dry-run] 将设置数据库 root 密码并写入凭据文件'
        return 0
    fi

    pass=$(db_target_password "$cred") || die '无法生成随机数据库密码（openssl / /dev/urandom 均不可用）'
    db_password_policy_check "$pass" || die "数据库 root 密码不符合要求：请修改 DB_ROOT_PASSWORD 后重跑"

    # 显式指定了新密码：这是在「轮换」，不是幂等补齐，得说清楚后果
    local prev_pass=''
    prev_pass=$(db_cred_password "$cred" 2>/dev/null || printf '')
    if [[ -n $prev_pass && $prev_pass != "$pass" ]]; then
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

    # 策略 1：本地 socket 免密（MariaDB unix_socket / Debian/Ubuntu auth_socket）
    if db_root_socket_ok; then
        if db_apply_root_password "$pass" socket; then strategy='socket 免密（unix_socket / auth_socket）'; fi
    else
        log_debug 'root 不能免密走 socket 登录，跳过该策略'
    fi

    # 策略 2：MySQL 首次安装生成在错误日志里的临时密码
    if ! db_root_login_ok "$pass"; then
        tmp_pass=$(db_temp_password 2>/dev/null || printf '')
        if [[ -n $tmp_pass ]]; then
            log_info '检测到首次安装的临时密码，用它登录并改密'
            if db_apply_root_password "$pass" "$tmp_pass"; then strategy='首次安装临时密码'; fi
        else
            log_debug '未在任何候选错误日志中找到 temporary password 行'
        fi
    fi

    # 策略 3：兜底免密重启重置 —— 只对本脚本刚装的新实例开放，
    # 别人的既有实例绝不这么干（那等于把线上库的密码改掉）
    if ! db_root_login_ok "$pass"; then
        if [[ ${DB_ALLOW_ROOT_RESET:-0} -eq 1 ]]; then
            if db_reset_root_by_skip_grant "$type" "$pass"; then strategy='skip-grant-tables 兜底重置'; fi
        else
            log_warn '非本次新装的实例：跳过 skip-grant-tables 兜底，避免影响既有业务'
        fi
    fi

    if db_root_login_ok "$pass"; then
        log_info "root 密码已生效（方式：${strategy:-已有密码}），回读验证通过"
        db_post_secure "$pass"
        db_write_credentials "$type" "$pass" ok
        db_report_credentials "$cred" "$pass"
        return 0
    fi

    # 到这里说明所有策略都失败：如实记账，给出可复制的手工命令，不假装成功
    db_write_credentials "$type" "$pass" failed
    WS_DB_PASSWORD_PENDING=1
    log_error '数据库 root 密码未能自动设置（已尝试 socket 免密 / 首次临时密码 / 免密重启重置）'
    log_error "  目标密码已记录在 $cred（600），但数据库里**尚未**生效"
    log_error '  手工修复（三步，复制即可）：'
    log_error "    1) 取临时密码：grep -i 'temporary password' /var/log/mysqld.log /var/log/mysql/*.log 2>/dev/null | tail -n1"
    log_error '    2) 用它登录：mysql -uroot -p --connect-expired-password'
    log_error "    3) 改密    ：ALTER USER 'root'@'localhost' IDENTIFIED BY '$(db_sql_escape "$(sed -n 's/^DB_ROOT_PASSWORD=//p' "$cred" | head -n1)")';"
    log_error '  也可以设置 DB_ROOT_PASSWORD 后重跑 install：本脚本只补密码，不会重装组件'
    log_warn '站点创建与数据库使用不依赖这一步（新建站点不会用到 root 账号），但请尽快补齐'
    return 1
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
    local -a cands=(/var/log/mysqld.log /var/log/mysql/mysqld.log /var/log/mysql/error.log
                    /var/log/mariadb/mariadb.log /var/lib/mysql/*.err /var/lib/mysql/*.log)
    for f in "${cands[@]}"; do
        [[ -f $f ]] || continue
        line=$(grep -i 'temporary password' "$f" 2>/dev/null | tail -n1)
        [[ -n $line ]] || continue
        printf '%s' "${line##* }"
        return 0
    done
    return 1
}

db_install() {
    local type=$1 ver=$2 pkg unit
    progress_step "组件：${type} ${ver}（仓库安装 + 初始化）"
    [[ $type == none ]] && { log_info '按配置跳过数据库安装'; return 0; }
    DB_INSTALLED_VERSION=$ver

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将安装 ${type} ${ver}、启动服务并设置 root 密码（凭据写入 $(db_cred_file) 600）"
        return 0
    fi

    # 已有实例但状态里没有「本脚本装过」的标记 → 别人装的，只保证服务在跑，
    # 绝不改配置、不重置密码（保护既有数据）。
    if db_installed && ! state_has "db-${type}-${ver}"; then
        log_warn '检测到已有数据库实例（非本脚本安装）：跳过安装与配置、不重置 root 密码（保护既有数据）'
        log_warn "如需由本脚本接管密码：先备份数据，再用 --db-root-password 或 DB_ROOT_PASSWORD 显式指定"
        unit=$(db_detect_unit "$type")
        service_ctl enable-now "$unit"
        return 0
    fi

    # 本脚本装过（状态标记存在）：上一次可能停在装包之后、启用服务之前，
    # 重入时补齐「配置 + 启动 + 密码」，不重建数据目录、不覆盖已有密码。
    if db_installed; then
        log_info "检测到本脚本已安装 ${type} ${ver}：跳过装包，补齐配置 / 服务 / root 密码（重复执行安全）"
        DB_ALLOW_ROOT_RESET=1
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
    # 本次亲手装的全新实例才允许走 skip-grant-tables 兜底重置
    DB_ALLOW_ROOT_RESET=1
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

    # 密码步骤失败不 die：已经装好的 Nginx / PHP 不该被一个密码拖下水，
    # 但必须把状态如实记账（WS_DB_PASSWORD_PENDING），汇总时显著提示。
    db_secure_new "$type" || log_warn 'root 密码未完成设置：请按上方步骤补齐（重跑 install 也会自动重试）'
    log_info "${type} 已启动并设为开机自启（unit=$unit，仅监听 ${DB_BIND_ADDRESS:-127.0.0.1}）"
}
