#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 卸载模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
# 卸载：停服务 → 打包备份 → 删除脚本托管的内容 → 卸载软件包
# ---------------------------------------------------------------------------
# 卸载是唯一会「删东西」的动作，原则与安装相反——宁少删，不多删：
#   1) 只删首行带 MANAGED_MARKER 的配置，或状态目录登记过、路径可推导的资源；
#      没有托管标记的文件一律当成用户资产保留，只在清单里点名；
#   2) 数据默认全部保留：站点根目录要 --purge-sites、数据库 datadir 要 --purge-data；
#   3) 日志与备份默认保留（结尾打印路径），--purge-backup 才删；
#   4) 删配置 / 编译产物前先打包进本次备份目录，并在结尾打印还原命令；
#   5) 全程可 --dry-run 预演，破坏性操作要求输入 yes。
# ---------------------------------------------------------------------------

UN_ITEMS=()      # kind|scope|path|desc
UN_KEEP=()       # 保留项（含原因）
UN_ACME=()       # 需要从 acme.sh 续期表移除的域名
UN_CERT_FDS=()   # 本次计划删除证书的站点文件标识
UN_STATES=()     # 需要清掉的状态键
UN_FAILED=()     # 执行失败的步骤
# 卸载过程中删掉的配置/证书，用于 nginx -t 失败时按备份还原。
UN_ROLLBACK_DST=()
UN_ROLLBACK_BAK=()
UN_ROLLBACK_DIR_DST=()
UN_ROLLBACK_DIR_ARC=()
UN_SEEN='|'
UN_SCOPES=()
UN_PURGE_SITES=0
UN_PURGE_DATA=0
# 置 1 时，pkg 卸载结束后额外清理不再需要的依赖（数据库卸载会置位）
_un_db_cleanup=0
UN_KEEP_PKGS=0
UN_PURGE_ACME=0
UN_PURGE_BACKUP=0
UN_PURGE_ALL=0
UN_SYSD_RELOAD=0
UN_NGINX_GOING=0
UN_SITE_DONE=0
# 二级范围菜单选 b 时置 1，让 do_uninstall 直接返回主菜单而不是继续出清单。
UN_WIZARD_BACK=0
UN_GUARD_MSG=''
# 单元目录与 cron 目录可覆盖：离线测试指向临时目录，生产保持系统默认
UN_UNIT_DIR=${UN_UNIT_DIR:-/etc/systemd/system}
UN_CRON_DIR=${UN_CRON_DIR:-/etc/cron.d}
# 系统源 / 公钥路径同理：卸载要能还原或删除这些文件
UN_APT_SOURCES=${UN_APT_SOURCES:-/etc/apt/sources.list}
UN_APT_SOURCES_D=${UN_APT_SOURCES_D:-/etc/apt/sources.list.d}
UN_YUM_REPOS_D=${UN_YUM_REPOS_D:-/etc/yum.repos.d}
UN_PHP_KEYRING=${UN_PHP_KEYRING:-/usr/share/keyrings/debsuryorg-archive-keyring.gpg}

# ---------------------------------------------------------------------------
# 安全护栏：卸载最容易出的事故是「路径变量被改坏 → 对 / 或 /usr/local 递归删除」
# ---------------------------------------------------------------------------
UN_FORBIDDEN=(
    / /bin /boot /dev /etc /home /lib /lib64 /opt /proc /root /run /sbin /srv
    /sys /tmp /usr /var /data
    /usr/bin /usr/sbin /usr/lib /usr/lib64 /usr/local /usr/local/bin
    /usr/local/sbin /usr/local/lib /usr/share /etc/nginx /etc/php /etc/mysql
    /etc/systemd /etc/logrotate.d /var/lib /var/log /var/cache /var/backups
)
# 等值黑名单挡不住「变量被改成 /etc/foo」这类事故：系统根下只允许删除
# 脚本确实托管过的子树（按路径边界匹配；数据类目录 /var、/data 不在此列，
# 由 wipedir 的显式 --purge-data / --purge-all 控制）。
UN_PROTECTED_ROOTS=(/etc /usr /boot /bin /sbin /lib /lib64 /root)
UN_MANAGED_PATHS=(
    /etc/nginx /etc/php
    # /etc/php.d：RHEL / remi 的 conf.d。漏了它，卸载会把脚本托管的
    # 99-oneghost.ini / 10-oneghost-opcache.ini 判成「非托管路径」而拒绝删除。
    /etc/php.d /etc/php-fpm.d /etc/mysql /etc/my.cnf.d /etc/redis
    # /etc/valkey：RHEL 10 / Rocky 10 用 Valkey 取代 Redis，托管配置在这条路径下。
    # 漏了它会让卸载护栏把 /etc/valkey/valkey.conf 判成「非托管路径」而拒绝删除。
    /etc/valkey
    /etc/oneghost /etc/apt /etc/yum.repos.d /etc/systemd /etc/cron.d
    /etc/logrotate.d /etc/fail2ban /etc/sysctl.d /etc/profile.d /etc/dnf
    /usr/local /usr/share /usr/lib /usr/lib64
    /root/.acme.sh
)
_un_managed_path() {
    local p=$1 m
    for m in "${UN_MANAGED_PATHS[@]}" \
             "${NGINX_BIN:-}" "${NGINX_PREFIX:-}" "${UN_PHP_KEYRING:-}" \
             "${ACME_HOME:-}" "${SSL_DIR:-}"; do
        [[ -n $m && ( $p == "$m" || $p == "$m"/* ) ]] && return 0
    done
    return 1
}
un_path_guard() {
    local p=${1:-} kind=${2:-file} f segs
    UN_GUARD_MSG=''
    [[ -n $p && $p == /* ]] || { UN_GUARD_MSG='必须是绝对路径'; return 1; }
    case $p in
        *'/../'*|*/..|*'/./'*|*/.|*//*) UN_GUARD_MSG='路径里不能出现 . / .. / 连续斜杠'; return 1 ;;
        *[[:space:]]*) UN_GUARD_MSG='路径里不能有空白字符'; return 1 ;;
    esac
    for f in "${UN_FORBIDDEN[@]}"; do
        [[ $p == "$f" ]] && { UN_GUARD_MSG="$p 是系统或公共目录，拒绝删除"; return 1; }
        [[ $f == "$p"/* ]] && { UN_GUARD_MSG="$p 包含系统目录 $f，拒绝删除"; return 1; }
    done
    for f in "${UN_PROTECTED_ROOTS[@]}"; do
        case $p in
            "$f"/*)
                _un_managed_path "$p" || {
                    UN_GUARD_MSG="$p 位于系统目录 $f 下，且不是脚本托管路径，拒绝删除"
                    return 1
                }
                break ;;
        esac
    done
    segs=$(printf '%s' "${p#/}" | awk -F/ '{print NF}')
    if [[ $kind != file ]] && (( segs < 2 )); then
        UN_GUARD_MSG="$p 目录层级过浅（${segs} 级），拒绝递归删除"; return 1
    fi
    (( segs >= 2 )) || { UN_GUARD_MSG="路径层级过浅：$p"; return 1; }
    return 0
}

un_size() { du -sh -- "$1" 2>/dev/null | awk '{print $1}' || printf '?'; }

un_phase() { printf '\n===== 卸载阶段 %s / 共 3 步：%s =====\n' "$1" "$2" >&2; }
un_note()  { printf '  %s\n' "$*" >&2; }
# 登记一项待删内容；path 不重复（同一文件可能被多个 scope 命中，例如主配置在安装前缀里）
un_add() {
    local kind=$1 scope=$2 path=$3 desc=$4
    [[ -n ${path:-} ]] || return 0
    # 服务单元和软件包可能同名（redis-server、valkey），按 kind+path 去重，
    # 否则后登记的卸包项会被当成重复项丢掉。
    [[ $UN_SEEN == *"|$kind|$path|"* ]] && return 0
    UN_SEEN="$UN_SEEN$kind|$path|"
    UN_ITEMS+=("$kind|$scope|$path|$desc")
}
un_keep() { UN_KEEP+=("$*"); }

# 托管判定必须与覆盖侧（common.sh 的 safe_install）同一把尺：只认文件首行。
# 以前这里全文 grep——用户改写过配置、删了首行但正文提到「Managed by oneghost」
# 时，覆盖侧会拒绝触碰，卸载侧却把它当成脚本产物删掉，两边口径互相矛盾。
is_managed() {
    if declare -F ws_is_managed_file >/dev/null 2>&1; then
        ws_is_managed_file "$1"
        return $?
    fi
    local first
    [[ -f ${1:-} ]] || return 1
    IFS= read -r first <"$1" 2>/dev/null || return 1
    case $first in
        "${MANAGED_MARKER:-Managed by oneghost}"*|\
        "# ${MANAGED_MARKER:-Managed by oneghost}"*|\
        "; ${MANAGED_MARKER:-Managed by oneghost}"*) return 0 ;;
    esac
    return 1
}

# ---------------------------------------------------------------------------
# 清点：探测本机由本脚本安装/托管的东西（只读）
# ---------------------------------------------------------------------------
un_php_versions() {
    local d out='' v key ver
    for d in /etc/php/*/fpm; do
        [[ -d $d ]] && out="$out $(basename "$(dirname "$d")")"
    done
    # RHEL 系（remi）只有一个 /etc/php-fpm.conf，版本只能从二进制问
    if [[ -z $out && -f /etc/php-fpm.conf ]]; then
        v=$(php -v 2>/dev/null | head -n1 | grep -oE '^PHP [0-9]+\.[0-9]+' | awk '{print $2}')
        out="${v:-unknown}"
    fi
    # 卸载失败后包可能已删、FPM 目录也没了，但状态记录仍在（我们故意保留）。
    # 从 state/php-<ver>[-pkgs] 补回版本，保证重跑 uninstall 仍能清理残留的
    # /etc/php.d/99-oneghost.ini 等托管配置。
    if [[ -d $STATE_DIR/state ]]; then
        for f in "$STATE_DIR"/state/php-*; do
            [[ -f $f ]] || continue
            key=${f##*/}
            [[ $key == php-[0-9]* ]] || continue
            ver=${key#php-}; ver=${ver%-pkgs}
            [[ $ver =~ ^[0-9]+([.][0-9]+)*$ ]] || continue
            case " $out " in *" $ver "*) ;; *) out="$out $ver" ;; esac
        done
    fi
    printf '%s' "${out# }"
}
un_site_fds() {
    local f
    for f in "$STATE_DIR"/state/vhost-*-root; do
        [[ -f $f ]] || continue
        f=${f##*/vhost-}
        printf '%s ' "${f%-root}"
    done
}

# 报告 WEB_ROOT_BASE 下「没有站点记录引用」的目录。
# 典型来源：先 --domain IP 建站（自动创建 /data/wwwroot/<域名>），后来又用
# --root 把根目录指到别处，旧目录就成了孤儿。状态记录只认新路径，卸载清单
# 也就不会提到它——用户卸载完会发现磁盘上多出一个不认识的目录。
# 只报告不删除：无法确定归属的东西一律留在原地，由用户决定。
un_report_orphan_dirs() {
    local d known=' ' fd root
    [[ -n ${WEB_ROOT_BASE:-} && -d $WEB_ROOT_BASE ]] || return 0
    for fd in $(un_site_fds); do
        root=$(state_get "vhost-${fd}-root" 2>/dev/null || printf '')
        [[ -n $root ]] && known+="$(readlink -f -- "$root" 2>/dev/null || printf '%s' "$root") "
    done
    for d in "$WEB_ROOT_BASE"/*; do
        [[ -d $d ]] || continue
        [[ -n ${ACME_WEBROOT:-} && $d == "$ACME_WEBROOT" ]] && continue
        [[ ${d##*/} == _acme ]] && continue
        [[ $known == *" $d "* ]] && continue
        un_keep "$d（$(un_size "$d")，没有站点记录引用）：可能是改过站点根目录后留下的，确认后可手工删除"
    done
    return 0
}

# 清理站点目录的 SELinux 文件上下文规则。
# 建站时 syssec_selinux_label_root 登记了 httpd_sys_content_t / httpd_sys_rw_content_t，
# 卸载不删的话，策略库里会累积指向已不存在路径的规则；下次在同一路径建站时
# 还会和已有规则冲突（semanage fcontext -a 报 File context already defined）。
# 只删本脚本登记过的那两类，不碰用户自己加的规则。
un_cleanup_selinux() {
    [[ ${DRY_RUN:-0} -eq 1 ]] && { log_info '[dry-run] 将清理站点目录的 SELinux 文件上下文规则'; return 0; }
    declare -F syssec_selinux_enforcing >/dev/null 2>&1 && syssec_selinux_enforcing || return 0
    command -v semanage >/dev/null 2>&1 || return 0
    [[ -n ${WEB_ROOT_BASE:-} ]] || return 0
    local pats=(
        "${WEB_ROOT_BASE%/}(/.*)?"
        "${WEB_ROOT_BASE%/}/[^/]+/uploads(/.*)?"
        "${WEB_ROOT_BASE%/}/[^/]+/wp-content/.*"
        "${WEB_ROOT_BASE%/}/[^/]+/storage(/.*)?"
        "${WEB_ROOT_BASE%/}/[^/]+/bootstrap/cache(/.*)?"
        "${WEB_ROOT_BASE%/}/[^/]+/runtime(/.*)?"
        "${WEB_ROOT_BASE%/}/[^/]+/cache(/.*)?"
        "${WEB_ROOT_BASE%/}/[^/]+/temp(/.*)?"
        "${WEB_ROOT_BASE%/}/[^/]+/var/.*"
    )
    local p n=0
    for p in "${pats[@]}"; do
        if semanage fcontext -l 2>/dev/null | grep -qF -- "$p "; then
            if semanage fcontext -d "$p" >/dev/null 2>&1; then
                n=$((n + 1))
            else
                log_warn "SELinux：删除文件上下文规则失败：$p"
            fi
        fi
    done
    # 更精确的做法：按前缀逐个删（上面用通配匹配不到带具体站点名的规则）。
    local line spec
    while IFS= read -r line; do
        spec=$(printf '%s' "$line" | awk '{print $NF}')
        [[ -n $spec ]] || continue
        case $spec in
            "${WEB_ROOT_BASE%/}"/*)
                if semanage fcontext -d "$spec" >/dev/null 2>&1; then n=$((n + 1)); fi ;;
        esac
    done < <(semanage fcontext -l 2>/dev/null | grep -F -- "${WEB_ROOT_BASE%/}/" || true)
    if (( n > 0 )); then
        log_info "SELinux：已清理 ${n} 条站点目录文件上下文规则（${WEB_ROOT_BASE}）"
    else
        log_info 'SELinux：没有需要清理的站点目录规则'
    fi
    return 0
}

un_cert_fds() {
    local f
    for f in "$STATE_DIR"/state/cert-*; do
        [[ -f $f ]] || continue
        printf '%s ' "${f##*/cert-}"
    done
}
un_state_keys() {
    local f
    for f in "$STATE_DIR"/state/"$1"*; do
        [[ -f $f ]] && printf '%s ' "${f##*/}"
    done
}
# 文件是否由系统包管理器拥有：发行版自带的 nginx 二进制不能当成脚本产物删掉
un_pkg_owns_file() {
    local p=$1
    ensure_os
    case ${PKG_MGR:-} in
        apt)     dpkg -S "$p" >/dev/null 2>&1 ;;
        dnf|yum) rpm -qf "$p" >/dev/null 2>&1 ;;
        *)       return 1 ;;
    esac
}

# 镜像加速改写过的系统源原始副本；--purge-all 先还原再删除它们
un_mirror_orig_files() {
    local orig
    for orig in "$UN_APT_SOURCES.oneghost-orig" "$UN_APT_SOURCES_D"/*.oneghost-orig \
                "$UN_YUM_REPOS_D"/*.oneghost-orig; do
        [[ -f $orig ]] && printf '%s\n' "$orig"
    done
}

# 恢复失败的原件绝不能跟着 --purge-all 删除，否则系统源永久指向镜像。
un_keep_restore_failed_orig() {
    local it kind scope path desc kept=()
    for it in "${UN_ITEMS[@]-}"; do
        IFS='|' read -r kind scope path desc <<< "$it"
        if [[ $kind == file ]] && list_contains "${MIRROR_RESTORE_FAILED[*]-}" "$path"; then
            UN_FAILED+=("保留 $path（源恢复失败，删除会永久丢失原件）")
            continue
        fi
        kept+=("$it")
    done
    UN_ITEMS=("${kept[@]-}")
}

# ---------------------------------------------------------------------------
# 计划：每个 scope 把「要删 / 要留」登记进数组
# ---------------------------------------------------------------------------
un_plan_nginx() {
    local scope=nginx unit="$UN_UNIT_DIR/nginx.service" f method='' pkg=''
    UN_NGINX_GOING=1
    method=$(state_get nginx-method 2>/dev/null || printf '')
    pkg=$(state_get nginx-pkg 2>/dev/null || printf '')

    if [[ -f $unit ]]; then
        if is_managed "$unit"; then
            un_add unit "$scope" nginx '停止并禁用 nginx，删除脚本托管的 systemd 单元'
        else
            un_keep "$unit（无托管标记：你自己写的 unit，保留；如仍指向 $NGINX_BIN，卸载后它起不来）"
        fi
    fi
    if [[ -f /etc/logrotate.d/oneghost-nginx ]]; then
        un_add file "$scope" /etc/logrotate.d/oneghost-nginx '日志轮转规则（脚本托管）'
    fi
    if [[ -f /etc/logrotate.d/oneghost-php-fpm ]]; then
        un_add file "$scope" /etc/logrotate.d/oneghost-php-fpm 'PHP-FPM 日志轮转规则（脚本托管）'
    fi
    # 非 systemd 环境的 @reboot 兜底：nginx 二进制删掉后，这条 cron 每次开机
    # 都会以「找不到命令」报错，必须随 nginx 一起删。
    if [[ -f $UN_CRON_DIR/oneghost-nginx ]]; then
        un_add file "$scope" "$UN_CRON_DIR/oneghost-nginx" '开机自启 cron 兜底（脚本托管）'
    fi
    if [[ -f $NGINX_CONF ]]; then
        if is_managed "$NGINX_CONF"; then
            un_add file "$scope" "$NGINX_CONF" 'Nginx 主配置（脚本托管）'
        else
            un_keep "$NGINX_CONF（无托管标记：你改过的配置，保留）"
        fi
    fi
    f="$NGINX_SNIPPET_DIR/acme-challenge.conf"
    is_managed "$f" && un_add file "$scope" "$f" 'HTTP-01 验证片段（脚本托管）'

    # 源码编译产物：认「prefix 下有 sbin/nginx 或 conf/」这种本脚本的安装布局，
    # 避免把发行版装在 /usr/sbin/nginx 的实例误判成我们的。
    if [[ -d $NGINX_PREFIX ]] && [[ -e $NGINX_PREFIX/sbin/nginx || -d $NGINX_PREFIX/conf ]]; then
        # 二进制不在 prefix 下（被换成了发行版包，或手工删过 sbin）时，这里只剩
        # 残留的 conf/ 等目录。仍要清理，但描述不能再说「源码编译安装目录」——
        # 真机实测：nginx -V 报 prefix=/usr/local/nginx，实际跑的是 /usr/sbin/nginx。
        if [[ -x $NGINX_PREFIX/sbin/nginx ]]; then
            un_add dir "$scope" "$NGINX_PREFIX" "源码编译安装目录（$(un_size "$NGINX_PREFIX")，删除前打包）"
        else
            un_add dir "$scope" "$NGINX_PREFIX" "残留目录（$(un_size "$NGINX_PREFIX")，不含 nginx 二进制：脚本曾按源码方式安装于此，现已不在用；删除前打包）"
        fi
    fi
    for f in $(un_state_keys 'nginx-'); do
        case $f in
            nginx-[0-9]*) ;;
            nginx-method|nginx-pkg|nginx-pkg-version|nginx-pkg-conf-orig|nginx-repo-*) ;;
            *) continue ;;
        esac
        UN_STATES+=("$f")
    done
    if [[ $method == repo ]]; then
        if [[ -n $pkg ]]; then
            if [[ ${UN_KEEP_PKGS:-0} -eq 0 ]]; then
                un_add purge "$scope" "$pkg" 'Nginx 软件包（本脚本安装，含配置）'
            else
                un_keep "Nginx 软件包 $pkg（--keep-packages：只停服务、删托管配置）"
            fi
        fi
        f=$(state_get nginx-repo-keyring 2>/dev/null || printf '')
        [[ -n $f && -f $f ]] && un_add file "$scope" "$f" 'Nginx 仓库公钥（本脚本导入）'
        f=$(state_get nginx-repo-rpm-key 2>/dev/null || printf '')
        [[ -n $f && -f $f ]] && un_add file "$scope" "$f" 'Nginx RPM 公钥（本脚本导入）'
        f=$(state_get nginx-repo-list 2>/dev/null || printf '')
        [[ -n $f && -f $f ]] && is_managed "$f" && un_add file "$scope" "$f" 'Nginx apt 源（脚本托管）'
        f=$(state_get nginx-repo-yum 2>/dev/null || printf '')
        [[ -n $f && -f $f ]] && is_managed "$f" && un_add file "$scope" "$f" 'Nginx yum 源（脚本托管）'
        f=$(state_get version-nginx-pin-file 2>/dev/null || printf '')
        [[ -n $f && -f $f ]] && is_managed "$f" && un_add file "$scope" "$f" 'Nginx 版本锁定（脚本托管）'
        f=$(state_get nginx-pkg-conf-orig 2>/dev/null || printf '')
        if [[ -n $f && -f $f ]]; then
            un_keep "$f（仓库安装前的主配置备份，保留）"
        fi
    else
        # --sbin-path 把二进制装在 $NGINX_BIN（默认 /usr/sbin/nginx），并不在 prefix 下；
        # 只删 prefix 会留下二进制和状态记录，status 永远显示「Nginx 已安装」。
        # 老版本安装没有 prefix/状态记录时，用「文件不被任何软件包拥有」兜底识别。
        if [[ -e $NGINX_BIN || -L $NGINX_BIN ]]; then
            if pkg_installed nginx || un_pkg_owns_file "$NGINX_BIN"; then
                un_keep "$NGINX_BIN（由 nginx 软件包提供，保留）"
            else
                un_add file "$scope" "$NGINX_BIN" 'Nginx 二进制（源码编译产物）'
            fi
        fi
        if pkg_installed nginx; then
            un_keep '本机装有 nginx 软件包（不是本脚本装的），未自动卸载；需要时 dnf remove nginx / apt remove nginx'
        fi
    fi
    if [[ -d $NGINX_LOG_DIR ]]; then
        un_keep "$NGINX_LOG_DIR（Nginx 访问/错误日志，保留；不需要可手工 rm -rf）"
    fi
}

un_plan_php() {
    local scope=php ver pkgs p f php_managed_any=0
    # PHP 的 apt 源属于 php scope（以前错放在 db scope，只卸 PHP 时源文件会残留）
    f="$UN_APT_SOURCES_D/oneghost-php.list"
    [[ -f $f ]] && is_managed "$f" && un_add file "$scope" "$f" 'PHP 软件仓库定义（脚本托管）'
    # 公钥只在确认由本脚本导入时删：php_repo_setup 会登记状态，老版本没记录的保留
    f=$UN_PHP_KEYRING
    if [[ -f $f ]] && state_has php-sury-keyring; then
        un_add file "$scope" "$f" 'sury 软件源公钥（本脚本导入）'
    elif [[ -f $f ]]; then
        un_keep "$f（sury 公钥，没有本脚本导入记录）：保留，避免破坏你自建的 sury 源"
    fi
    UN_STATES+=('php-sury-keyring')
    f=$(state_get version-php-pin-file 2>/dev/null || printf '')
    [[ -n $f && -f $f ]] && is_managed "$f" && un_add file "$scope" "$f" 'PHP 版本锁定（脚本托管）'
    local vers; vers=$(un_php_versions)
    if [[ -z $vers ]]; then
        un_keep 'PHP-FPM：未检测到安装，跳过'
        return 0
    fi
    for ver in $vers; do
        [[ $ver == '?' || -z $ver ]] && continue
        # 归属判定：只有本脚本装过（状态记录存在）才停服务 / 卸软件包；
        # 用户自己 apt 装的 PHP 在 uninstall --all 里也不能被顺手清掉（README 承诺）。
        local php_managed=0
        state_has "php-${ver}" && php_managed=1
        state_has "php-${ver}-pkgs" && php_managed=1
        (( php_managed )) && php_managed_any=1
        php_managed_all=1
        [[ $ver == unknown ]] && php_managed=0
        if (( php_managed )); then
            un_add unit "$scope" "$(php_fpm_unit "$ver")" "停止并禁用 PHP ${ver} FPM"
        else
            un_keep "PHP ${ver}：没有本脚本安装记录（本机自带 / 手工安装）→ 不停止服务、不卸载软件包；仅删除脚本托管配置（确认不再需要可手工 apt purge / dnf remove 对应包）"
        fi
        # 托管 ini 与站点 pool（这些是脚本写的，无论 PHP 来源都该删）
        local cdir pdir f
        cdir=$(php_conf_dir "$ver")
        pdir=$(php_pool_dir "$ver")
        for f in "$cdir/99-oneghost.ini" "$cdir/10-oneghost-opcache.ini"; do
            is_managed "$f" && un_add file "$scope" "$f" "PHP ${ver} 托管 ini"
        done
        for f in "$pdir"/*.conf; do
            [[ -f $f ]] || continue
            is_managed "$f" && un_add file "$scope" "$f" "站点 PHP-FPM pool（$(basename "$f")）"
        done
        if [[ $UN_KEEP_PKGS -eq 0 ]] && (( php_managed )); then
            pkgs=$(state_get "php-${ver}-pkgs")
            pkgs=${pkgs//,/ }          # 兼容旧状态文件里逗号分隔的包清单
            if [[ -z $pkgs && $ver == unknown ]]; then
                un_keep 'PHP 版本无法识别（找不到 php 二进制且无安装记录）：只停服务、删托管配置，软件包请手工核对'
            else
                if [[ -z $pkgs ]]; then
                    # 没有安装记录时只动核心包，不猜扩展
                    case ${OS_FAMILY:-debian} in
                        debian) pkgs="php${ver}-cli php${ver}-fpm php${ver}-common php${ver}-mysql" ;;
                        *)      pkgs='php-cli php-fpm php-common php-mysqlnd' ;;
                    esac
                    un_keep "PHP ${ver}：没有安装记录，只卸载核心包；扩展包（php*-gd 等）请手工核对"
                fi
                # 只 stop/remove 会留下 /etc/php/<ver>，status 于是永远显示「PHP-FPM 已安装」
                un_add purge "$scope" "$pkgs" "PHP ${ver} 软件包（含配置）"
            fi
        elif [[ $UN_KEEP_PKGS -eq 0 ]]; then
            : # 非托管 PHP：上面已说明「不卸载软件包」
        else
            un_keep 'PHP 软件包（--keep-packages：只停服务、删托管配置，不动包）'
        fi
        if (( php_managed )); then
            UN_STATES+=("php-${ver}" "php-${ver}-pkgs")
        fi
    done
    # remi 的 php-* 包会通过依赖带入 nginx-filesystem（提供 /etc/nginx、
    # /usr/share/nginx/html 等目录骨架）。它不是脚本直接装的，卸载也不该替用户删，
    # 但 dnf 不会自动清理这类「不再被依赖」的孤儿包——不点名，用户永远不知道它的来历。
    if [[ $UN_KEEP_PKGS -eq 0 ]] && [[ ${OS_FAMILY:-debian} != debian ]] && (( php_managed_any )); then
        un_keep 'nginx-filesystem（由 remi 的 php-* 依赖带入，非脚本直接安装）：不会自动删除；确认不再需要可执行 sudo dnf remove nginx-filesystem（rpm 会保留目录里你的自定义文件）'
    fi
}

un_db_datadir() {
    local d cand
    for cand in /etc/my.cnf /etc/mysql/my.cnf; do
        [[ -f $cand ]] || continue
        d=$(awk -F= '/^[[:space:]]*datadir[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' "$cand")
        [[ -n ${d:-} ]] && { printf '%s' "$d"; return 0; }
    done
    for cand in /var/lib/mysql /var/lib/mariadb; do
        [[ -d $cand ]] && { printf '%s' "$cand"; return 0; }
    done
    return 1
}
# Debian 上的 MySQL 既可叫 mysql-server 也可叫 mysql-community-server（Oracle 源），
# 只猜一个名字会在「包未安装，跳过」和实际残留之间反复横跳。
un_db_pkg_candidates() {
    case ${OS_FAMILY:-debian} in
        # Debian 上 mariadb-server 只是个元包，真正的服务端在 mariadb-server-core；
        # 客户端与公共文件在 mariadb-client(-core) / mariadb-common。
        # 只删元包会留下 -core（含 /usr/sbin/mariadbd）与客户端，
        # 下次安装时被误判成「已有实例」（实测 Debian 13 踩过）。
        debian) printf '%s' 'mariadb-server mariadb-server-core mariadb-client mariadb-client-core mariadb-common mysql-server mysql-server-core mysql-client mysql-client-core mysql-common mysql-community-server mysql-community-client mysql-community-common mysql-community-libs mysql-community-client-plugins default-mysql-server default-mysql-client' ;;
        # RHEL 侧没有 -core 拆分，但**大小写是两种不同的包**：
        #   MariaDB-server / MariaDB-client / MariaDB-common  ← MariaDB 官方仓库
        #   mariadb-server / mariadb                          ← 发行版 AppStream
        # 只列小写会在「用官方仓库装的机器」上什么都匹配不到
        # （db.sh 里早就是这么区分的：candidates=(MariaDB-server mariadb-server)）。
        # 必须包含 -compat 包：MariaDB 官方仓库在 el10 上把它们作为「兼容层」安装，
        # 提供 /usr/bin/mysql、/usr/sbin/mysqld 等文件。漏掉它们，卸载后这些文件
        # 仍在，之后装 MySQL 会报几十行 file conflicts，且看不出根因是残留
        # （实测 Rocky 10 踩过：手工补卸载才装成功）。
        *)      printf '%s' 'MariaDB-server MariaDB-server-compat MariaDB-client MariaDB-client-compat MariaDB-common MariaDB-shared MariaDB-backup MariaDB-connector-c mariadb-server mariadb mariadb-common mariadb-connector-c mysql-server mysql mysql-community-server mysql-community-client mysql-community-common mysql-community-libs mysql8.4-server mysql8.4 mysql8.4-common' ;;
    esac
}
un_plan_db() {
    local scope=db type='' ver='' f pkg datadir unit c
    # 包 / 二进制都已不在、只剩状态记录时，先把残留记录登记为待清理。
    # 否则 db_installed_type 会一直把它当“已装 MySQL”，下次装 MariaDB 被误拦。
    if ! db_server_present; then
        for f in "$STATE_DIR"/state/db-mysql-* "$STATE_DIR"/state/db-mariadb-*; do
            [[ -f $f ]] || continue
            UN_STATES+=("${f##*/}")
        done
        un_keep '数据库：未检测到服务端，跳过；残留状态记录已登记清理'
        [[ -f $(db_cred_file) ]] && un_keep "$(db_cred_file)（root 密码备份）：保留，卸载数据库后建议手工删除"
        return 0
    fi
    if ! db_installed; then
        un_keep '数据库：未检测到服务端，跳过'
        return 0
    fi
    # 状态文件形如 db-mysql-8.4 / db-mysql-8.4-pkg，只认前者，别把包名记录当版本
    for f in "$STATE_DIR"/state/db-mysql-* "$STATE_DIR"/state/db-mariadb-*; do
        [[ -f $f ]] || continue
        f=${f##*/db-}
        [[ $f =~ ^(mysql|mariadb)-([0-9]+\.[0-9]+)$ ]] || continue
        type=${BASH_REMATCH[1]}; ver=${BASH_REMATCH[2]}
        break
    done
    # 与 db.sh 的 db_server_pkg_installed 同一口径：大小写与版本化包名都要认。
    # 只认小写 mariadb-server 会让「官方仓库装的大写 MariaDB-server」
    # 被判成 mysql，进而按 MySQL 包名去卸 —— 一个包都删不掉。
    [[ -z $type ]] && type=$(db_installed_type 2>/dev/null || printf '')
    [[ -z $type ]] && type=$(pkg_installed MariaDB-server || pkg_installed mariadb-server \
        && printf mariadb || printf mysql)
    # 归属判定：状态记录（db-<type>-<ver> 或 db-<type>-unit）才是「本脚本装过」。
    # 手装实例（例如 /usr/local/mysql + 自定义 unit）在上面 db_installed 里会被探测到，
    # 但 uninstall --all 绝不能因此停它的服务、卸它的包 —— 用户的数据/PHP 应用可能还连着它。
    local db_managed=0
    [[ -n ${type:-} && -n ${ver:-} ]] && state_has "db-${type}-${ver}" && db_managed=1
    [[ $db_managed -eq 0 && -n ${type:-} ]] && state_has "db-${type}-unit" && db_managed=1
    if (( db_managed == 0 )); then
        un_keep "数据库 ${type:-未知}：检测到本机既有实例，但不是本脚本安装 → 不停止服务、不卸载软件包、不删除数据目录（确认不再需要请先备份数据再手工处理）"
        [[ -f $(db_cred_file) ]] && un_keep "$(db_cred_file)（root 密码备份）：保留，卸载数据库后建议手工删除"
        return 0
    fi
    unit=$(state_get "db-${type}-unit")
    [[ -n $unit ]] || unit=$(db_detect_unit 2>/dev/null || printf '')
    if [[ -n $unit ]]; then
        un_add unit "$scope" "$unit" '停止并禁用数据库服务'
    else
        log_warn '数据库：找不到服务单元（可能已停用或只能手工停止）'
    fi

    # 仓库文件：oneghost-php.list 属于 PHP scope，这里只处理数据库自己的源
    for f in "$UN_APT_SOURCES_D/mariadb.list" "$UN_YUM_REPOS_D/oneghost-mysql.repo" \
             "$UN_YUM_REPOS_D/oneghost-mariadb.repo"; do
        [[ -f $f ]] && is_managed "$f" && un_add file "$scope" "$f" '脚本托管的软件仓库定义'
    done

    if [[ $UN_KEEP_PKGS -eq 0 ]]; then
        # 记录值 + 实测已装的候选包，两者取并集。
        # 只按记录卸载是不够的：状态里记的是「服务端包名」（如 MariaDB-server），
        # 而 MariaDB 官方仓库在 el10 会把 MariaDB-server-compat / -client-compat
        # 作为依赖装进来，它们同样提供 /usr/bin/mysql、/usr/sbin/mysqld。
        # 只卸记录值 → 这些 compat 包留下 → 之后装 MySQL 报几十行 file conflicts，
        # 而用户以为自己「已经卸载干净了」（实测反复踩过）。
        local _rec _det
        _rec=$(state_get "db-${type}-${ver}-pkg" 2>/dev/null || printf '')
        _det=''
        for c in $(un_db_pkg_candidates); do
            pkg_installed "$c" && _det="$_det${_det:+ }$c"
        done
        pkg=$(printf '%s\n%s\n' "$_rec" "$_det" | tr ' ' '\n' | sed '/^$/d' | sort -u | tr '\n' ' ')
        pkg=${pkg% }
        if [[ -z $pkg ]]; then
            case $type in
                mariadb) pkg='mariadb-server' ;;
                *)       pkg='mysql-community-server' ;;
            esac
            log_info "数据库：没有安装记录，也未探测到已安装的服务端包（仍尝试 $pkg）"
        elif [[ -n $_rec && -n $_det ]]; then
            log_info "数据库：按记录与实际安装情况卸载：$pkg"
        elif [[ -n $_rec ]]; then
            log_info "数据库：按安装记录卸载：$pkg"
        else
            log_info "数据库：没有安装记录，按已安装包探测到：$pkg"
        fi
        # 数据库包会带进 mysql-selinux / perl-DBI 等依赖，卸载时要一并清掉
        _un_db_cleanup=1
        un_add pkg "$scope" "$pkg" "${type} 服务端软件包"
    else
        un_keep '数据库软件包（--keep-packages：只停服务、删托管配置，不动包）'
    fi
    # 状态记录必须清干净：残留的 db-mariadb-<ver>-pkg 会让下次安装误判
    # 「本脚本装过这个库」，进而在包已被卸载的情况下仍按「已装」处理
    # （实测 Debian 13：卸载后体检显示有 MariaDB 12.3，实际连 unit 都没有）。
    if [[ -n ${ver:-} ]]; then
        UN_STATES+=("db-${type}-${ver}" "db-${type}-${ver}-pkg" \
                    "db-${type}-${ver}-version" "db-${type}-${ver}-initialized")
    fi
    UN_STATES+=("db-${type}-unit" 'db-root-password' \
                'db-mariadb-keyring' 'db-mysql-keyring')

    datadir=$(un_db_datadir || printf '')
    if [[ -n ${datadir:-} && -d $datadir ]]; then
        if (( UN_PURGE_DATA )); then
            un_add wipedir "$scope" "$datadir" "数据库数据目录（$(un_size "$datadir")，不可恢复）"
        else
            un_keep "$datadir（数据库数据，$(un_size "$datadir")）：默认保留。确认不再需要时加 --purge-data"
        fi
    fi
    if [[ -f $(db_cred_file) ]] && (( UN_PURGE_ALL == 0 )); then
        un_keep "$(db_cred_file)（root 密码备份）：默认保留，卸载数据库后建议手工删除"
    fi
}

# --domain / 状态记录里的站点标识：只允许域名合法字符，禁止 ../ 逃逸出 vhost 目录
un_valid_domain() {
    local d=$1
    [[ $d =~ ^[a-zA-Z0-9*]([a-zA-Z0-9.*-]*[a-zA-Z0-9])?$ ]] || return 1
    [[ $d != *..* && $d != */* && ${#d} -le 253 ]] || return 1
    return 0
}

un_plan_site() {
    local fd=$1 conf root frag rw f pdir scope=site
    conf=$(vhost_conf_path "$fd")
    [[ -f $conf ]] || return 1
    UN_SITE_DONE=1

    if is_managed "$conf"; then
        un_add file "$scope" "$conf" '站点 vhost 配置（脚本托管）'
    else
        un_keep "$conf（无托管标记：你改过的站点配置，保留）"
    fi
    frag=$(state_get "vhost-${fd}-php")
    if [[ -n $frag && -f $frag ]] && is_managed "$frag"; then
        un_add file "$scope" "$frag" 'PHP location 片段（脚本托管）'
    fi
    # 伪静态片段现在带预设名（<fd>-rewrite-<preset>.conf），可能不止一个；
    # 旧命名 rewrite-<fd>.conf 也要一并纳入。
    local _rwf
    for _rwf in "$NGINX_SNIPPET_DIR/$fd"-rewrite-*.conf "$NGINX_SNIPPET_DIR/rewrite-$fd.conf"; do
        [[ -f $_rwf ]] || continue
        [[ $(basename "$_rwf") == "$fd-rewrite-custom.conf" ]] && continue
        is_managed "$_rwf" && un_add file "$scope" "$_rwf" '伪静态规则片段（脚本托管）'
    done
    # 自定义伪静态是用户内容：填过规则就保留，仍为纯说明时才随站点清理。
    custom=$(vhost_rewrite_custom_path "$fd")
    if [[ -f $custom ]]; then
        if grep -qvE '^[[:space:]]*(#|$)' "$custom" 2>/dev/null; then
            un_keep "$custom（含自定义伪静态规则，保留；不需要可手工删除）"
        else
            un_add file "$scope" "$custom" '自定义伪静态说明文件（未填写规则）'
        fi
    fi
    for pdir in /etc/php/*/fpm/pool.d /etc/php-fpm.d; do
        f="$pdir/${fd}.conf"
        [[ -f $f ]] && is_managed "$f" && un_add file "$scope" "$f" '站点独立 PHP-FPM pool'
    done

    root=$(state_get "vhost-${fd}-root")
    [[ -z $root ]] && root="$WEB_ROOT_BASE/$fd"
    # 站点根目录必须是「基址下面的具体站点」，不能等于基址本身或 ACME 验证目录：
    # 状态文件被改坏 / 域名解析异常时，这两个值会让 --purge-sites 一次删掉全部站点。
    if [[ $root == "$WEB_ROOT_BASE" || $root == "${WEB_ROOT_BASE%/}/" || $root == "$ACME_WEBROOT" ]]; then
        un_keep "站点 ${fd} 的根目录记录异常（$root）：拒绝删除，请手工核对"
    elif [[ -d $root ]]; then
        if (( UN_PURGE_SITES )); then
            un_add wipedir "$scope" "$root" "站点根目录（$(un_size "$root")，含站点程序与上传文件，不可恢复）"
        else
            un_keep "$root（站点目录，$(un_size "$root")）：默认保留。确认不再需要时加 --purge-sites"
        fi
    fi
    # 有站点即有其证书，必须一起清，否则 vhost 里引用的证书文件消失会导致 nginx -t 失败
    un_plan_https "$fd"
    # 站点状态按前缀整组清理：root / phpver / static / php / php-pool / db / www-redirect
    # 等键都要走，和 vhost_site_remove 的清理口径一致；只清 -rewrite 会让同域名重建
    # 时继承旧 PHP 池 / 旧数据库 / 旧跳转状态。
    local sf
    for sf in "$STATE_DIR"/state/"vhost-${fd}-"*; do
        [[ -e $sf || -L $sf ]] || continue
        UN_STATES+=("${sf##*/}")
    done
    return 0
}

un_plan_https() {
    local fd=$1 dir domain
    dir="$SSL_DIR/$fd"
    domain=$(state_get "cert-${fd}")
    [[ -n $domain || -d $dir ]] || return 0
    if [[ -d $dir ]]; then
        un_add dir https "$dir" '已部署证书与私钥（删除前打包）'
    fi
    if [[ -n $domain ]]; then
        UN_ACME+=("$domain")
        UN_CERT_FDS+=("$fd")
    fi
    UN_STATES+=("cert-${fd}-primary" "cert-${fd}-expiry" "cert-${fd}-mode" "cert-${fd}" \
                "cert-${fd}-cert" "cert-${fd}-key" "cert-${fd}-domain")
    return 0
}

# 没有任何证书剩下之后，续期定时器就成了空转，一并清掉。
# 判据：状态目录里登记的证书，减去本次计划要删的那些，如果还有剩余就保留。
un_plan_renew_schedule() {
    local f fd left=0
    for f in "$STATE_DIR"/state/cert-*; do
        [[ -f $f ]] || continue
        fd=${f##*/cert-}; fd=${fd%-primary}; fd=${fd%-expiry}; fd=${fd%-mode}
        fd=${fd%-cert}; fd=${fd%-key}; fd=${fd%-domain}
        list_contains "${UN_CERT_FDS[*]-}" "$fd" && continue
        left=1
        break
    done
    if (( left == 1 )); then
        un_keep '证书自动续期定时器：仍有其他证书需要续期，保留'
        return 0
    fi
    if [[ -f $UN_UNIT_DIR/oneghost-renew.timer || -f $UN_UNIT_DIR/oneghost-renew.service \
       || -f $UN_CRON_DIR/oneghost-renew ]]; then
        un_add unit https oneghost-renew '停止并删除证书自动续期定时器（已无证书需要续期）'
        UN_STATES+=('renew-last-run')
    fi
    return 0
}

# 系统基线：只清理脚本托管的那一份 sysctl / swap / 自动安全更新配置。
# 用户自己的 sysctl 文件、fstab 条目与 dnf/apt 配置不在清单里。
un_plan_baseline() {
    local scope=oneghost f
    if ! declare -F sysbase_apply_all >/dev/null 2>&1; then
        un_keep '系统基线模块未加载，本次跳过 sysctl / swap / 自动安全更新（不会误删）'
        return 0
    fi
    f=$(_sysbase_sysctl_file)
    if [[ -f $f ]] && is_managed "$f"; then
        un_add file "$scope" "$f" '系统基线 sysctl（脚本托管）'
    fi
    if sysbase_swap_managed; then
        un_add baseline "$scope" "$(_sysbase_swapfile)" \
            '关闭并移除脚本托管的 swap（fstab 条目 + swapfile）'
        UN_STATES+=(sysbase-swapfile sysbase-swap-size)
    fi
    if sysbase_security_managed; then
        un_add baseline-security "$scope" auto-security-updates \
            '移除自动安全更新托管配置，并停用脚本启用的定时器'
        UN_STATES+=(sysbase-security sysbase-security-timer)
    fi
    if declare -F journald_managed >/dev/null 2>&1 && journald_managed; then
        un_add file "$scope" "$(_sysbase_journald_dropin)" '系统基线 journald 日志上限（脚本托管）'
    fi
    return 0
}

un_plan_storage() {
    local scope=oneghost
    if [[ -f /etc/logrotate.d/oneghost-core ]]; then
        un_add file "$scope" /etc/logrotate.d/oneghost-core '日志轮转规则（脚本托管）'
    fi
    if [[ -f $UN_UNIT_DIR/oneghost-health.timer || -f $UN_UNIT_DIR/oneghost-health.service ]]; then
        un_add unit "$scope" oneghost-health '停止并删除健康检查定时器'
    fi
    if [[ -f $UN_UNIT_DIR/oneghost-backup.timer || -f $UN_UNIT_DIR/oneghost-backup.service ]]; then
        un_add unit "$scope" oneghost-backup '停止并删除备份定时器'
    fi
    [[ -f $UN_CRON_DIR/oneghost-backup ]] && \
        un_add file "$scope" "$UN_CRON_DIR/oneghost-backup" '备份定时任务（cron）'
    if (( UN_PURGE_BACKUP )); then
        [[ -d $LOG_DIR ]] && un_add wipedir "$scope" "$LOG_DIR" '脚本日志目录'
        [[ -d $BACKUP_ROOT ]] && un_add wipedir "$scope" "$BACKUP_ROOT" '配置备份目录（含本次卸载前的备份）'
    else
        [[ -d $LOG_DIR ]] && un_keep "$LOG_DIR（脚本日志）：保留，排查问题用"
        [[ -d $BACKUP_ROOT ]] && un_keep "$BACKUP_ROOT（配置备份，含本次卸载前的备份）：保留"
    fi
    if (( UN_PURGE_ACME )) && [[ -d $ACME_HOME ]]; then
        un_add dir "$scope" "$ACME_HOME" 'acme.sh 与全部账目/renewal 配置（删除前打包）'
    elif [[ -d $ACME_HOME ]]; then
        un_keep "$ACME_HOME（acme.sh）：保留，其他站点可能还在用"
    fi
    if (( UN_PURGE_ALL )); then
        [[ -d $SRC_CACHE_DIR ]] && un_add wipedir "$scope" "$SRC_CACHE_DIR" '源码下载缓存'
        [[ -d $STATE_DIR ]] && un_add wipedir "$scope" "$STATE_DIR" '脚本状态目录'
        [[ -f $(db_cred_file) ]] && un_add file "$scope" "$(db_cred_file)" '数据库 root 密码备份（凭据）'
        local orig
        while IFS= read -r orig; do
            [[ -n $orig ]] && un_add file "$scope" "$orig" '系统软件源原始副本（先恢复再删除）'
        done < <(un_mirror_orig_files)
    elif [[ -d $SRC_CACHE_DIR ]]; then
        un_keep "$SRC_CACHE_DIR（源码缓存）：保留，重装时可复用"
    fi
}

# 应用服务（lib/app.sh 安装的 oneghost-<name>.service 与 /etc/oneghost/apps/*.env）。
# 以前不在任何 scope 里：uninstall --all / --purge-all 会留下仍在运行的 unit
# 与含敏感变量的环境文件，既没删也不在「将保留」清单里出现。
un_plan_app() {
    local scope=app f name env found=0
    for f in "$UN_UNIT_DIR"/oneghost-*.service; do
        [[ -f $f ]] || continue
        # 只接管 app 生成的 unit：必须带 oneghost-app-type= 类型注释（证书续期等
        # 其它托管 unit 没有这个标记，交给对应 scope 处理）。
        grep -q '^# oneghost-app-type=' "$f" 2>/dev/null || continue
        is_managed "$f" || continue
        name=${f##*/oneghost-}; name=${name%.service}
        un_add unit "$scope" "oneghost-$name" "应用服务 $name（停止并删除托管 unit）"
        env=$(state_get "app-$name-env" 2>/dev/null || printf '')
        [[ -n $env ]] || env="${APP_ENV_DIR:-/etc/oneghost/apps}/$name.env"
        [[ -f $env ]] && is_managed "$env" \
            && un_add file "$scope" "$env" "应用环境文件 $name（含环境变量，删除前备份）"
        found=1
    done
    (( found )) || true
    return 0
}

# ---------------------------------------------------------------------------
# 计划入口：把 scope 列表展开成具体条目
# ---------------------------------------------------------------------------
un_plan_build() {
    local fd domains
    UN_ITEMS=(); UN_KEEP=(); UN_ACME=(); UN_STATES=(); UN_CERT_FDS=(); UN_SEEN='|'

    if list_contains "${UN_SCOPES[*]-}" all; then
        UN_SCOPES=(nginx php db site https app runtime composer redis memcached postgresql fail2ban oneghost)
    fi
    # 只给了 --domain 没给 --with：按「卸这个站点」处理
    if ((${#UN_SCOPES[@]} == 0)) && [[ -n $(opt domain) ]]; then
        UN_SCOPES=(site)
    fi

    list_contains "${UN_SCOPES[*]-}" nginx && un_plan_nginx
    list_contains "${UN_SCOPES[*]-}" php   && un_plan_php
    list_contains "${UN_SCOPES[*]-}" db    && un_plan_db
    # 运行时（Node.js / JDK / Maven）：runtime 表示全部，也可只写 node / jdk / maven
    list_contains "${UN_SCOPES[*]-}" redis && un_plan_redis
    if list_contains "${UN_SCOPES[*]-}" runtime \
       || list_contains "${UN_SCOPES[*]-}" node \
       || list_contains "${UN_SCOPES[*]-}" jdk \
       || list_contains "${UN_SCOPES[*]-}" maven; then
        un_plan_runtime
    fi
    list_contains "${UN_SCOPES[*]-}" composer && un_plan_composer
    list_contains "${UN_SCOPES[*]-}" app && un_plan_app
    list_contains "${UN_SCOPES[*]-}" memcached && un_plan_memcached
    list_contains "${UN_SCOPES[*]-}" postgresql && un_plan_postgresql
    list_contains "${UN_SCOPES[*]-}" fail2ban && un_plan_fail2ban

    domains=$(opt domain)
    if [[ -n $domains ]]; then
        local IFS=','
        for fd in $domains; do
            fd=$(printf '%s' "$fd" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
            [[ -z $fd ]] && continue
            if ! un_valid_domain "$fd"; then
                log_warn "非法域名，已跳过（防止 ../ 路径逃逸）：$fd"
                continue
            fi
            un_plan_site "$(vhost_file_domain "$fd")" \
                || log_warn "站点配置不存在，跳过：$fd（$NGINX_VHOST_DIR）"
        done
        IFS=$' \t\n'
    elif list_contains "${UN_SCOPES[*]-}" site; then
        for fd in $(un_site_fds); do un_plan_site "$fd" || true; done
        # 兜底：状态目录里没有记录、但 vhost 目录里确实有托管配置的站点
        # （老版本脚本或手工删过 state 的情况），也要能被卸掉。
        local known; known=" $(un_site_fds) "
        for fd in "$NGINX_VHOST_DIR"/*.conf; do
            [[ -f $fd ]] || continue
            fd=${fd##*/}; fd=${fd%.conf}
            [[ $known == *" $fd "* ]] && continue
            is_managed "$(vhost_conf_path "$fd")" || continue
            un_plan_site "$fd" || true
        done
    elif list_contains "${UN_SCOPES[*]-}" https; then
        for fd in $(un_cert_fds); do un_plan_https "$fd"; done
    fi

    # 删除证书的范围都要复核续期定时器：不只 --with https，
    # `--with site --domain x` 也可能删掉最后一张证书，留下空转的 timer。
    if list_contains "${UN_SCOPES[*]-}" https || ((${#UN_CERT_FDS[@]})); then
        un_plan_renew_schedule
    fi
    if list_contains "${UN_SCOPES[*]-}" oneghost; then
        un_plan_storage
        un_plan_baseline
    fi
    # 站点范围：报告没有记录引用的孤儿目录（只报告不删，见函数注释）。
    if list_contains "${UN_SCOPES[*]-}" site; then
        un_report_orphan_dirs
    fi
    return 0
}

# Redis 范围：只有本脚本安装过（state/redis-*）才停服务、卸包；配置与数据保留。
un_plan_redis() {
    local scope=redis unit pkg ver cfg datadir k managed=0
    if ! declare -F redis_present >/dev/null 2>&1; then
        un_keep 'Redis 模块未加载，本次跳过 Redis 范围（不会误删）'
        return 0
    fi
    if ! redis_present 2>/dev/null; then
        un_keep 'Redis：未检测到安装，跳过'
        return 0
    fi
    while IFS= read -r k; do
        [[ -n $k ]] && managed=1
    done < <(redis_state_keys 2>/dev/null)
    if (( managed == 0 )); then
        un_keep "Redis：检测到本机既有安装（${ver:-$(redis_version_installed 2>/dev/null || printf '未知版本')}），但不是本脚本安装 → 不停止服务、不卸载软件包、不改发行版配置"
        return 0
    fi
    if redis_source_mode 2>/dev/null; then
        # 源码版：停独立服务，删托管 unit / 配置 / 安装前缀；数据保留
        unit=$(redis_source_service 2>/dev/null || printf '%s' "${REDIS_SOURCE_SERVICE:-redis-oneghost}")
        [[ -n $unit ]] && un_add unit "$scope" "$unit" '停止并禁用源码版 Redis 服务'
        [[ -f /etc/systemd/system/${unit}.service ]] && \
            un_add file "$scope" "/etc/systemd/system/${unit}.service" 'Redis 源码版 systemd 单元（脚本托管）'
        [[ -n ${REDIS_SOURCE_CONF:-} && -f ${REDIS_SOURCE_CONF:-} ]] && \
            un_add file "$scope" "$REDIS_SOURCE_CONF" 'Redis 源码版配置（脚本托管）'
        [[ -n ${REDIS_SOURCE_PREFIX:-} && -d ${REDIS_SOURCE_PREFIX:-} ]] && \
            un_add dir "$scope" "${REDIS_SOURCE_PREFIX%/}" 'Redis 源码版安装目录（删除前打包）'
        datadir=$(redis_datadir 2>/dev/null) || datadir=''
        [[ -n $datadir && -d $datadir ]] && un_keep "$datadir（Redis 数据）：默认保留"
        while IFS= read -r k; do
            [[ -n $k ]] && UN_STATES+=("$k")
        done < <(redis_state_keys 2>/dev/null)
        return 0
    fi
    unit=$(redis_unit)
    [[ -n $unit ]] && un_add unit "$scope" "$unit" '停止并禁用 Redis 服务'
    if [[ $UN_KEEP_PKGS -eq 0 ]]; then
        pkg=$(redis_managed_pkg 2>/dev/null || printf '')
        [[ -n $pkg ]] && un_add pkg "$scope" "$pkg" 'Redis 服务端软件包（本脚本安装）'
    else
        un_keep 'Redis 软件包（--keep-packages：只停服务，不动包）'
    fi
    cfg=$(redis_config_file 2>/dev/null) || cfg=''
    [[ -n $cfg ]] && un_keep "$cfg（发行版 Redis 配置）：保留，如需清理请手工处理"
    datadir=$(redis_datadir 2>/dev/null) || datadir=''
    [[ -n $datadir && -d $datadir ]] && un_keep "$datadir（Redis 数据）：默认保留"
    while IFS= read -r k; do
        [[ -n $k ]] && UN_STATES+=("$k")
    done < <(redis_state_keys 2>/dev/null)
    return 0
}

# 运行时范围：删安装目录 / profile.d 环境脚本 / 指向该目录的 bin 软链 / 状态记录。
# 具体路径由 lib/runtime.sh 的 runtime_uninstall_items 统一给出，卸载层不重复推导路径。
un_plan_runtime() {
    if ! declare -F runtime_ids >/dev/null 2>&1; then
        un_keep '运行时模块未加载：本次跳过 Node.js / JDK / Maven（不会误删 /usr/local 下的目录）'
        return 0
    fi
    local rid kind path desc scope
    for rid in $(runtime_scope_ids); do
        scope=$rid
        # 归属判定：有 runtime-<id>-* 状态记录才是本脚本装的。
        # 否则 /usr/local/node 这类目录可能是用户自己解的，绝不能因为
        # uninstall --all/--purge-all 包含 runtime 就被删掉。
        local rt_managed=0 rt_key='' rt_marker=''
        while IFS= read -r rt_key; do
            [[ -n $rt_key ]] && rt_managed=1
        done < <(runtime_state_keys "$rid" 2>/dev/null)
        # 双重判定：状态记录可能陈旧（装过之后用户又手工替换成自己的安装）。
        # 只有 current 下存在本脚本写入的版本标记，才认为是托管安装。
        rt_marker="${RUNTIME_PREFIX:-/usr/local}/${rid}/current/.oneghost-version"
        if (( rt_managed )) && [[ ! -f $rt_marker ]]; then
            log_warn "运行时 ${rid}：有状态记录但缺少 ${rt_marker}（可能已手工替换安装）→ 按非托管处理，保留"
            rt_managed=0
        fi
        if (( rt_managed == 0 )); then
            # 只有真的存在路径时才提示「保留」；干净机器上不要为三个没装的运行时刷屏
            local rt_any=0
            [[ -e "${RUNTIME_PREFIX:-/usr/local}/${rid}" || -L "${RUNTIME_PREFIX:-/usr/local}/${rid}" ]] && rt_any=1
            [[ -e "${RUNTIME_PROFILE_DIR:-/etc/profile.d}/oneghost-${rid}.sh" ]] && rt_any=1
            (( rt_any )) && un_keep "运行时 $(component_label "$rid" 2>/dev/null || printf '%s' "$rid")：检测到 ${RUNTIME_PREFIX:-/usr/local}/${rid} 等路径，但不是本脚本安装 → 保留（不删目录 / 环境脚本 / 命令软链）"
            continue
        fi
        while IFS='|' read -r kind path desc; do
            [[ -n ${kind:-} && -n ${path:-} ]] || continue
            # 不存在的路径不进清单：dry-run 打印「将删除一个不存在的文件」会误导用户，
            # 执行阶段本来也会跳过；状态记录仍然单独清理。
            [[ -e $path || -L $path ]] || continue
            un_add "$kind" "$scope" "$path" "${desc:-运行时文件}"
        done < <(runtime_uninstall_items "$rid" 2>/dev/null)
        while IFS= read -r path; do
            [[ -n $path ]] && UN_STATES+=("$path")
        done < <(runtime_state_keys "$rid" 2>/dev/null)
    done
    return 0
}

# 本次要卸的运行时 id：写了 runtime 就全部，否则只处理名列的 node / jdk / maven。
runtime_scope_ids() {
    local rid out=''
    if list_contains "${UN_SCOPES[*]-}" runtime; then
        out=$(runtime_ids 2>/dev/null | tr '\n' ' ')
    else
        for rid in node jdk maven; do
            list_contains "${UN_SCOPES[*]-}" "$rid" && out="$out $rid"
        done
    fi
    printf '%s' "${out# }"
}

# Composer 范围：只删脚本托管、且哈希 / 版本仍与安装记录吻合的单文件。
# 用户自己装的同版本、或 self-update 到别的版本后，保留并明确提示。
un_plan_composer() {
    local scope=composer bin k
    if ! declare -F composer_present >/dev/null 2>&1; then
        un_keep 'Composer 模块未加载，本次跳过 Composer（不会误删 /usr/local/bin/composer）'
        return 0
    fi
    if ! composer_present 2>/dev/null; then
        un_keep 'Composer：未安装，跳过'
        while IFS= read -r k; do [[ -n $k ]] && UN_STATES+=("$k"); done < <(composer_state_keys 2>/dev/null)
        return 0
    fi
    bin=$(_composer_bin)
    if composer_managed 2>/dev/null; then
        un_add file "$scope" "$bin" 'Composer（脚本托管，单文件；缓存保留）'
    else
        un_keep "$bin（Composer 非本脚本托管 / 已被 self-update 修改）：保留，不删除"
    fi
    while IFS= read -r k; do
        [[ -n $k ]] && UN_STATES+=("$k")
    done < <(composer_state_keys 2>/dev/null)
    return 0
}

# Memcached 范围：只停本脚本托管的服务、卸本脚本安装的包、删托管 drop-in。
# 用户自己的发行版配置与其它 drop-in 一律保留。
un_plan_memcached() {
    local scope=memcached dropin unit pkg k have_state=0 owned=0 managed=0
    if ! declare -F memcached_present >/dev/null 2>&1; then
        un_keep 'Memcached 模块未加载，本次跳过 Memcached（不会误删）'
        return 0
    fi
    while IFS= read -r k; do
        [[ -n $k ]] && have_state=1
    done < <(memcached_state_keys 2>/dev/null)
    [[ -n $(state_get memcached-pkg 2>/dev/null) ]] && owned=1
    memcached_managed 2>/dev/null && managed=1

    if (( have_state == 0 )) && (( managed == 0 )); then
        if memcached_present 2>/dev/null; then
            un_keep "Memcached：检测到本机既有安装（$(memcached_installed_version 2>/dev/null || printf '版本未知')），但不是本脚本托管 → 不停服务、不卸包、不删配置"
        else
            un_keep 'Memcached：未检测到安装，跳过'
        fi
        return 0
    fi

    unit=$(memcached_unit)
    if (( owned || managed )); then
        [[ -n $unit ]] && un_add unit "$scope" "$unit" '停止并禁用 Memcached 服务（本脚本托管）'
    fi
    if (( owned )); then
        if [[ $UN_KEEP_PKGS -eq 0 ]]; then
            pkg=$(state_get memcached-pkg 2>/dev/null || printf '%s' "${MEMCACHED_PKG:-memcached}")
            [[ -n $pkg ]] && un_add pkg "$scope" "$pkg" 'Memcached 软件包（本脚本安装）'
        else
            un_keep 'Memcached 软件包（--keep-packages：只停服务，不动包）'
        fi
    else
        un_keep 'Memcached 软件包：不是本脚本安装，保留'
    fi
    dropin=$(memcached_dropin)
    if (( managed )); then
        un_add file "$scope" "$dropin" 'Memcached 托管 drop-in（脚本生成）'
    else
        un_keep "$dropin（Memcached drop-in 非本脚本托管 / 标记已被修改）：保留"
    fi
    un_keep '/etc/memcached.conf、/etc/sysconfig/memcached 与用户其它 drop-in：保留'
    while IFS= read -r k; do
        [[ -n $k ]] && UN_STATES+=("$k")
    done < <(memcached_state_keys 2>/dev/null)
    return 0
}

# PostgreSQL 范围：只停本脚本安装的服务、卸本脚本安装的包与 pdo 扩展；
# 数据目录默认保留，--purge-data 且确认是本脚本安装时才删。
un_plan_postgresql() {
    local scope=postgresql unit pkg data k owned=0 managed=0 have_state=0
    local ver cluster line
    if ! declare -F postgresql_present >/dev/null 2>&1; then
        un_keep 'PostgreSQL 模块未加载，本次跳过 PostgreSQL（不会误删）'
        return 0
    fi
    while IFS= read -r k; do
        [[ -n $k ]] && have_state=1
    done < <(postgresql_state_keys 2>/dev/null)
    [[ -n $(state_get postgresql-pkg 2>/dev/null) ]] && owned=1
    postgresql_managed 2>/dev/null && managed=1

    if (( have_state == 0 )) && (( managed == 0 )); then
        if postgresql_present 2>/dev/null; then
            un_keep "PostgreSQL：检测到本机既有安装（$(postgresql_installed_version 2>/dev/null || printf '版本未知')），但不是本脚本托管 → 不停服务、不卸包、不改配置"
        else
            un_keep 'PostgreSQL：未检测到安装，跳过'
        fi
        return 0
    fi

    if (( owned || managed )); then
        # Debian 的 postgresql.service 只是 meta unit，必须逐集群停真正干活的
        # postgresql@<ver>-<cluster>；RHEL 只有一个 postgresql 服务。
        local cluster_units=''
        while IFS= read -r line; do
            [[ -n $line ]] || continue
            ver=${line%%|*}; line=${line#*|}
            cluster=${line%%|*}
            [[ -n $ver && -n $cluster ]] || continue
            un_add unit "$scope" "postgresql@${ver}-${cluster}" "停止并禁用 PostgreSQL 集群 ${ver}/${cluster}"
            cluster_units=1
        done < <(postgresql_clusters 2>/dev/null || true)
        if [[ -z $cluster_units ]]; then
            unit=$(postgresql_unit)
            [[ -n $unit ]] && un_add unit "$scope" "$unit" '停止并禁用 PostgreSQL 服务（本脚本托管）'
        fi
    fi

    if (( owned )); then
        if [[ $UN_KEEP_PKGS -eq 0 ]]; then
            pkg=$(state_get postgresql-pkg 2>/dev/null || printf '%s' "${POSTGRESQL_PKG_DEBIAN:-postgresql}")
            [[ -n $pkg ]] && un_add pkg "$scope" "$pkg" 'PostgreSQL 软件包（本脚本安装）'
            # PHP pdo_pgsql 扩展：只卸本脚本记录并装上的包
            for k in $(state_get postgresql-php-pkgs 2>/dev/null || true); do
                [[ -n $k ]] && un_add pkg "$scope" "$k" 'PHP pdo_pgsql 扩展（本脚本安装）'
            done
        else
            un_keep 'PostgreSQL 软件包与 PHP pdo_pgsql（--keep-packages：只停服务，不动包）'
        fi
    else
        un_keep 'PostgreSQL 软件包：不是本脚本安装，保留'
    fi

    data=$(state_get postgresql-datadir 2>/dev/null || printf '')
    [[ -n $data ]] || data=$(postgresql_data_dir 2>/dev/null || printf '')
    if [[ -n $data && -d $data ]]; then
        if (( UN_PURGE_DATA )) && (( owned )) && [[ -f $data/PG_VERSION ]]; then
            un_add wipedir "$scope" "$data" 'PostgreSQL 数据目录（--purge-data，不可恢复）'
        elif (( UN_PURGE_DATA )); then
            un_keep "$data（PostgreSQL 数据目录）：不是本脚本安装或缺少 PG_VERSION，拒绝删除"
        else
            un_keep "$data（PostgreSQL 数据）：默认保留（需要删除时加 --purge-data）"
        fi
    fi
    # 显式版本安装时可能由本脚本写入 PGDG 源与公钥：只删有托管标记 / 状态记录的
    local pgdg_file
    pgdg_file=$(state_get postgresql-pgdg-list 2>/dev/null || printf '')
    [[ -n $pgdg_file && -f $pgdg_file ]] && is_managed "$pgdg_file" \
        && un_add file "$scope" "$pgdg_file" 'PGDG apt 软件仓库定义（脚本托管）'
    pgdg_file=$(state_get postgresql-pgdg-yum-repo 2>/dev/null || printf '')
    [[ -n $pgdg_file && -f $pgdg_file ]] && is_managed "$pgdg_file" \
        && un_add file "$scope" "$pgdg_file" 'PGDG yum 软件仓库定义（脚本托管）'
    pgdg_file=$(state_get postgresql-pgdg-keyring 2>/dev/null || printf '')
    if [[ -n $pgdg_file && -f $pgdg_file ]]; then
        un_add file "$scope" "$pgdg_file" 'PGDG apt 软件源公钥（本脚本导入）'
    fi
    pgdg_file=$(state_get postgresql-pgdg-rpm-key 2>/dev/null || printf '')
    if [[ -n $pgdg_file && -f $pgdg_file ]]; then
        un_add file "$scope" "$pgdg_file" 'PGDG RPM 软件源公钥（本脚本导入）'
    fi
    un_keep '发行版 postgresql.conf / pg_hba.conf 与 postgresql.auto.conf：保留（脚本只通过 ALTER SYSTEM 追加监听设置）'
    while IFS= read -r k; do
        [[ -n $k ]] && UN_STATES+=("$k")
    done < <(postgresql_state_keys 2>/dev/null)
    return 0
}

# fail2ban 范围：只停本脚本安装的服务、卸本脚本安装的包、删托管 jail。
# 用户自己的 fail2ban 包 / jail.local / 其它 jail.d 配置一律保留。
un_plan_fail2ban() {
    local scope=fail2ban jail unit pkg k owned=0 managed_jail=0 have_state=0
    if ! declare -F fail2ban_present >/dev/null 2>&1; then
        un_keep 'fail2ban 模块未加载，本次跳过 fail2ban（不会误删）'
        return 0
    fi
    while IFS= read -r k; do
        [[ -n $k ]] && have_state=1
    done < <(fail2ban_state_keys 2>/dev/null)
    [[ -n $(state_get fail2ban-pkg 2>/dev/null) ]] && owned=1
    fail2ban_managed 2>/dev/null && managed_jail=1

    if (( have_state == 0 )) && (( managed_jail == 0 )); then
        if fail2ban_present 2>/dev/null; then
            un_keep "fail2ban：检测到本机既有安装（$(fail2ban_installed_version 2>/dev/null || printf '版本未知')），但不是本脚本安装 → 不停服务、不卸包、不删配置"
        else
            un_keep 'fail2ban：未检测到安装，跳过'
        fi
        return 0
    fi

    unit=$(fail2ban_unit)
    if (( owned )); then
        [[ -n $unit ]] && un_add unit "$scope" "$unit" '停止并禁用 fail2ban 服务（本脚本安装）'
        if [[ $UN_KEEP_PKGS -eq 0 ]]; then
            pkg=$(fail2ban_pkg)
            [[ -n $pkg ]] && un_add pkg "$scope" "$pkg" 'fail2ban 软件包（本脚本安装）'
        else
            un_keep 'fail2ban 软件包（--keep-packages：只停服务，不动包）'
        fi
    fi
    jail=$(fail2ban_jail_file)
    if (( managed_jail )); then
        un_add file "$scope" "$jail" 'fail2ban 托管 jail（脚本生成）'
    else
        un_keep "$jail（fail2ban jail 非本脚本托管 / 标记已被修改）：保留"
    fi
    un_keep '/etc/fail2ban/jail.local 与用户其它 jail / 配置：保留'
    while IFS= read -r k; do
        [[ -n $k ]] && UN_STATES+=("$k")
    done < <(fail2ban_state_keys 2>/dev/null)
    return 0
}

un_count_kind() {
    local want=$1 it n=0
    for it in "${UN_ITEMS[@]-}"; do [[ ${it%%|*} == "$want" ]] && n=$((n + 1)); done
    printf '%s' "$n"
}

un_extra_summary() {
    local out=''
    (( UN_PURGE_SITES )) && out="$out 删站点目录"
    (( UN_PURGE_DATA ))  && out="$out 删数据库数据"
    (( UN_KEEP_PKGS ))   && out="$out 保留软件包"
    (( UN_PURGE_ACME ))  && out="$out 删 acme.sh"
    (( UN_PURGE_BACKUP ))&& out="$out 删日志与备份"
    printf '%s' "${out:-（无附加动作）}"
}

# ---------------------------------------------------------------------------
# 清单展示
# ---------------------------------------------------------------------------
un_render_plan() {
    local it kind scope path desc
    printf '\n========== 卸载清单 ==========\n' >&2
    printf '  范围      : %s\n' "${UN_SCOPES[*]-（未选择）}" >&2
    printf '  附加      : %s\n' "$(un_extra_summary)" >&2
    [[ $DRY_RUN -eq 1 ]] && printf '  模式      : dry-run（只打印，不执行任何删除）\n' >&2

    if (( $(un_count_kind unit) > 0 )); then
        printf '\n  将停止并禁用的服务：\n' >&2
        for it in "${UN_ITEMS[@]-}"; do
            IFS='|' read -r kind scope path desc <<< "$it"
            [[ $kind == unit ]] && printf '    - %-20s %s\n' "$path" "$desc" >&2
        done
    fi
    if (( $(un_count_kind file) + $(un_count_kind dir) + $(un_count_kind wipedir) \
         + $(un_count_kind baseline) + $(un_count_kind baseline-security) > 0 )); then
        printf '\n  将删除的文件与目录：\n' >&2
        for it in "${UN_ITEMS[@]-}"; do
            IFS='|' read -r kind scope path desc <<< "$it"
            case $kind in
                file)    printf '    - [配置] %s\n             %s\n' "$path" "$desc" >&2 ;;
                dir)     printf '    - [目录] %s\n             %s\n' "$path" "$desc" >&2 ;;
                wipedir) printf '    - [数据] %s\n             %s\n' "$path" "$desc" >&2 ;;
                baseline) printf '    - [基线] %s\n             %s\n' "$path" "$desc" >&2 ;;
                baseline-security) printf '    - [基线] %s\n             %s\n' "$path" "$desc" >&2 ;;
            esac
        done
    fi
    if (( $(un_count_kind pkg) + $(un_count_kind purge) > 0 )); then
        printf '\n  将卸载的软件包：\n' >&2
        for it in "${UN_ITEMS[@]-}"; do
            IFS='|' read -r kind scope path desc <<< "$it"
            [[ $kind == pkg || $kind == purge ]] && printf '    - %s\n             %s\n' "$path" "$desc" >&2
        done
    fi
    if ((${#UN_ACME[@]})); then
        printf '\n  将从 acme.sh 续期表中移除：\n' >&2
        printf '    - %s\n' "${UN_ACME[*]}" >&2
    fi
    if ((${#UN_KEEP[@]})); then
        printf '\n  将保留（不会删除）：\n' >&2
        local k
        for k in "${UN_KEEP[@]}"; do printf '    * %s\n' "$k" >&2; done
    fi
    if ((${#UN_ITEMS[@]} == 0)); then
        printf '\n  没有可删除的内容（未检测到脚本托管的东西，或用 --with 指定的范围不存在）。\n' >&2
    fi
    printf '==============================\n\n' >&2
    return 0
}

# ---------------------------------------------------------------------------
# 执行
# ---------------------------------------------------------------------------
un_archive() {
    local p=$1 out base
    base=$(printf '%s' "${p#/}" | tr '/' '_')
    out="$OG_BACKUP_DIR/uninstall-${base}.tar.gz"
    mkdir -p "$OG_BACKUP_DIR" 2>/dev/null || return 1
    # 归档里可能含 TLS 私钥、acme.sh 账户密钥、数据库凭据：umask 077 建包并 chmod 600，
    # 避免默认 0644 让同机其他用户直接读走私钥。
    ( umask 077; tar czf "$out" -C "$(dirname "$p")" "$(basename "$p")" ) >>"${OG_LOG:-/dev/null}" 2>&1 || return 1
    chmod 600 "$out" 2>/dev/null || true
    printf '%s' "$out"
    return 0
}

un_rm_file() {
    local p=$1 desc=$2 bak
    if ! un_path_guard "$p" file; then
        log_error "拒绝删除 $p：$UN_GUARD_MSG"
        UN_FAILED+=("$p")
        return 0
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[dry-run] 将删除文件：$p（$desc）"
        return 0
    fi
    [[ -e $p || -L $p ]] || return 0
    if bak=$(backup_path "$p" 2>/dev/null) && [[ -n $bak ]]; then
        log_debug "已备份：$p → $bak"
        UN_ROLLBACK_DST+=("$p")
        UN_ROLLBACK_BAK+=("$bak")
    else
        # 删前备份失败（磁盘满 / 备份目录不可写）时不能照删：证书私钥、
        # acme 账户密钥这类文件没有第二份，删了就真没了。--force 显式担责才放行。
        if (( ${FORCE:-0} == 1 )); then
            log_warn "备份失败；--force 已指定，继续删除（此文件将无备份）：$p"
        else
            log_error "备份失败，已跳过删除：$p"
            log_error '  处理：清理备份目录后重跑，或确认放弃该文件备份时加 --force'
            UN_FAILED+=("$p")
            return 0
        fi
    fi
    if rm -f -- "$p"; then
        log_info "已删除：$p（$desc）"
    else
        log_error "删除失败：$p"
        UN_FAILED+=("$p")
    fi
    return 0
}

un_rm_dir() {
    local p=$1 desc=$2 archive=1 tar_out
    [[ -e $p ]] || return 0
    if ! un_path_guard "$p" dir; then
        log_error "拒绝删除 $p：$UN_GUARD_MSG"
        UN_FAILED+=("$p")
        return 0
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[dry-run] 将删除目录：$p（$desc）"
        return 0
    fi
    if (( archive )); then
        if [[ -z ${OG_BACKUP_DIR:-} ]]; then
            log_error "没有可用的备份目录，拒绝删除：$p"
            UN_FAILED+=("$p")
            return 0
        fi
        if tar_out=$(un_archive "$p"); then
            log_info "已打包备份：$tar_out"
            UN_ROLLBACK_DIR_DST+=("$p")
            UN_ROLLBACK_DIR_ARC+=("$tar_out")
        elif (( ${FORCE:-0} == 1 )); then
            log_warn "打包备份失败；--force 已指定，继续删除（此目录将无备份）：$p"
        else
            log_error "打包备份失败，已跳过删除：$p"
            log_error '  处理：清理备份目录后重跑，或确认放弃备份时加 --force'
            UN_FAILED+=("$p")
            return 0
        fi
    fi
    if rm -rf -- "$p"; then
        log_info "已删除：$p（$desc）"
    else
        log_error "删除失败：$p"
        UN_FAILED+=("$p")
    fi
    return 0
}

un_stop_unit() {
    local base=$1 f
    log_step "停止并禁用服务：$base"
    if [[ $DRY_RUN -eq 1 ]]; then log_info "[dry-run] 跳过 systemctl"; return 0; fi
    if has_systemd; then
        run_nofail systemctl stop "$base" || log_debug "stop $base 失败（可能本就未运行）"
        run_nofail systemctl stop "$base.timer" || true
        run_nofail systemctl disable "$base" || true
        run_nofail systemctl disable "$base.timer" || true
        UN_SYSD_RELOAD=1
    else
        run_nofail service "$base" stop || true
    fi
    for f in "$UN_UNIT_DIR/$base.service" "$UN_UNIT_DIR/$base.timer"; do
        [[ -f $f ]] || continue
        if is_managed "$f"; then
            un_rm_file "$f" 'systemd 单元（脚本托管）'
        else
            un_keep "$f（无托管标记，保留）"
        fi
    done
    # 非 systemd 环境的 cron 兜底（如 /etc/cron.d/oneghost-renew）：
    # 以前只删 unit，cron 留下来每天继续跑 acme.sh --renew-all——证书都删光了
    # 还在续期，且每次都以失败告终。
    if [[ -f $UN_CRON_DIR/$base ]]; then
        if is_managed "$UN_CRON_DIR/$base"; then
            un_rm_file "$UN_CRON_DIR/$base" 'cron 兜底任务（脚本托管）'
        else
            un_keep "$UN_CRON_DIR/$base（无托管标记，保留）"
        fi
    fi
    return 0
}

un_pkg_remove() {
    local list=$1 desc=$2 verb=${3:-remove} pkgs=() avail=() p rc=0
    local IFS=$' \t\n'
    list=${list//,/ }
    for p in $list; do
        [[ -z $p ]] && continue
        pkgs+=("$p")
        pkg_installed "$p" && avail+=("$p")
    done
    if ((${#avail[@]} == 0)); then
        log_info "软件包未安装，跳过：$desc"
        return 0
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[dry-run] 将卸载：${avail[*]}（$desc）"
        return 0
    fi
    log_info "卸载软件包：${avail[*]}（$desc）"
    # apt/dnf 卸载过程可能几十秒：把日志末行显示在心跳里，用户能看出在下包/解包/跑 postrm
    OG_CMD_LABEL="卸载软件包：${avail[*]}"
    OG_LIVE_KIND=tail
    case ${PKG_MGR:-} in
        dnf|yum) _ws_run_capture "${PKG_MGR:-}" remove -y "${avail[@]}" || rc=$? ;;
        apt)
            [[ $verb == purge ]] || verb=remove
            _ws_run_capture env DEBIAN_FRONTEND=noninteractive apt-get "$verb" -y "${avail[@]}" || rc=$?
            ;;
        *)       log_warn "未知包管理器（${PKG_MGR:-空}），请手工卸载：${avail[*]}"; return 1 ;;
    esac
    if (( rc != 0 )); then
        log_error "卸载软件包失败（退出码 $rc）：${avail[*]}"
        ws_show_cmd_tail
        log_error "常见原因：有别的包依赖它（先处理依赖）、或包名已变（dnf list installed | grep -i ${avail[0]}）"
        UN_FAILED+=("pkg:${avail[*]}")
        return 1
    fi
    # 卸载主包后，自动装上的依赖会留在系统里。不清掉它们，下次安装检测
    # 仍可能看到与数据库相关的库与残留可执行文件（实测 Debian 13 就是这样收尾的）。
    # 两个发行版的命令不同，都不能省：
    #   apt  → apt-get autoremove
    #   dnf  → 没有 autoremove 子命令；dnf4 用 remove --unneeded，
    #          dnf5（RHEL 10+ / Fedora 41+）改成 `dnf repoquery --unneeded`
    #          取列表再 remove。两条都试，失败只告警。
    # 数据库相关卸载也要清依赖：mysql-selinux / perl-DBI 这类是数据库包带进来的，
    # `remove` 不会自动处理，留着会让下次装另一个数据库时产生额外候选与告警。
    # 只在 pkg / purge 两种「真卸包」场景跑，file / unit 等不动包管理器。
    if [[ $verb == purge ]] || [[ $_un_db_cleanup == 1 ]]; then
        case ${PKG_MGR:-} in
            apt)
                log_info '清理不再需要的依赖（apt-get autoremove）'
                OG_CMD_LABEL='清理不再需要的依赖'
                OG_LIVE_KIND=tail
                _ws_run_capture env DEBIAN_FRONTEND=noninteractive apt-get autoremove -y \
                    || log_warn 'apt-get autoremove 未完全成功（不影响卸载结果，可稍后手工执行）'
                ;;
            dnf)
                log_info '清理不再需要的依赖（dnf remove --unneeded）'
                OG_CMD_LABEL='清理不再需要的依赖'
                OG_LIVE_KIND=tail
                if ! _ws_run_capture "${PKG_MGR}" remove -y --unneeded 2>/dev/null; then
                    # dnf5 没有 --unneeded：先查再删
                    local _unneed=''
                    _unneed=$("${PKG_MGR}" -q repoquery --unneeded 2>/dev/null | head -100 || true)
                    if [[ -n $_unneed ]]; then
                        # shellcheck disable=SC2086
                        _ws_run_capture "${PKG_MGR}" remove -y $_unneed \
                            || log_warn 'dnf 清理未使用依赖未完全成功（可稍后手工执行 dnf remove --unneeded）'
                    fi
                fi
                ;;
        esac
    fi
    return 0
}

_un_kind_label() {
    case $1 in
        unit)    printf '停止并删除服务单元' ;;
        baseline) printf '关闭并移除系统基线 swap' ;;
        baseline-security) printf '移除自动安全更新配置' ;;
        file)    printf '删除配置文件' ;;
        dir)     printf '打包后删除目录' ;;
        wipedir) printf '直接删除数据目录' ;;
        pkg)     printf '卸载软件包' ;;
        purge)   printf '卸载软件包并清除配置' ;;
        *)       printf '%s' "$1" ;;
    esac
}

# nginx -t 失败时，把本次删除的配置/证书按备份还原，避免留下半删状态。
# 只还原「原文件有备份」的 file 与「已成功打包」的 dir；wipedir 是显式破坏，不还原。
_un_rollback_deleted_items() {
    local i dst bak arc
    for ((i = ${#UN_ROLLBACK_DST[@]} - 1; i >= 0; i--)); do
        dst=${UN_ROLLBACK_DST[$i]}; bak=${UN_ROLLBACK_BAK[$i]}
        [[ -n $dst && -e $bak ]] || continue
        [[ -e $dst ]] && continue
        mkdir -p "$(dirname "$dst")" 2>/dev/null || true
        if cp -a -- "$bak" "$dst"; then
            log_info "已还原：$dst"
        else
            log_error "还原失败：$dst（备份：$bak）"
        fi
    done
    for ((i = ${#UN_ROLLBACK_DIR_DST[@]} - 1; i >= 0; i--)); do
        dst=${UN_ROLLBACK_DIR_DST[$i]}; arc=${UN_ROLLBACK_DIR_ARC[$i]}
        [[ -n $dst && -e $arc ]] || continue
        [[ -e $dst ]] && continue
        if tar xzf "$arc" -C "$(dirname "$dst")" >>"${OG_LOG:-/dev/null}" 2>&1; then
            log_info "已从备份还原目录：$dst"
        else
            log_error "目录还原失败：$dst（备份：$arc）"
        fi
    done
}

# 清理本次计划删除项对应的状态记录；有失败项时全部保留，便于重试。
_un_clear_states() {
    local f path
    if ((${#UN_FAILED[@]})); then
        log_warn '本次有失败项：保留状态记录，便于重试或手工核对'
        return 0
    fi
    ((${#UN_STATES[@]})) || return 0
    for path in "${UN_STATES[@]}"; do
        f="$STATE_DIR/state/$(state_key "$path")"
        [[ -f $f ]] || continue
        if [[ $DRY_RUN -eq 1 ]]; then log_info "[dry-run] 将清理状态：$f"; continue; fi
        rm -f -- "$f" && log_debug "已清理状态：$path"
    done
}

un_execute() {
    local it kind scope path desc i
    UN_ROLLBACK_DST=(); UN_ROLLBACK_BAK=(); UN_ROLLBACK_DIR_DST=(); UN_ROLLBACK_DIR_ARC=()
    # wipedir 放最后：日志/备份/状态目录要留到卸载结束，删早了后续输出没地方落
    local -a order=(unit baseline baseline-security file dir pkg purge wipedir)
    local step

    # 卸载也可能是几十个文件 / 目录，逐个删完没反馈同样会被当成卡死
    local total=$(( ${#UN_ITEMS[@]} + 2 ))     # 每个条目 1 格 + 状态清理 + 收尾
    ((${#UN_ACME[@]})) && total=$((total + 1))
    (( UN_PURGE_ALL )) && total=$((total + 1))
    progress_init "$total"

    if [[ $(state_get nginx-method 2>/dev/null || printf '') == repo ]] \
       && declare -F pin_release_pkg >/dev/null 2>&1; then
        pin_release_pkg nginx || log_warn 'Nginx 版本锁定释放失败，请手工检查 apt preferences / dnf versionlock'
    fi
    if [[ $(state_get version-php-policy 2>/dev/null || printf '') == pin ]] \
       && declare -F pin_release_pkg >/dev/null 2>&1; then
        pin_release_pkg php || log_warn 'PHP 版本锁定释放失败，请手工检查 apt preferences / dnf versionlock'
    fi

    # 先把镜像加速改写的系统源还原：--purge-all 随后会把 *.oneghost-orig 一起删掉，
    # 顺序反了就没有可还原的原件了
    if (( UN_PURGE_ALL )); then
        progress_step '恢复被镜像加速改写的系统软件源'
        if [[ $DRY_RUN -eq 1 ]]; then
            log_info '[dry-run] 将还原 *.oneghost-orig 并刷新包索引'
        elif ! mirror_restore_all; then
            log_warn '部分系统软件源恢复失败：对应的 *.oneghost-orig 本次保留，不删除'
            un_keep_restore_failed_orig
        fi
    fi

    # 证书续期表先摘掉，否则删除证书后 acme.sh 仍会每天尝试续期并报错
    if ((${#UN_ACME[@]})); then
        progress_step '从 acme.sh 续期表中移除域名'
        for path in "${UN_ACME[@]}"; do
            [[ -x $ACME_HOME/acme.sh ]] || { log_warn "未找到 $ACME_HOME/acme.sh，跳过续期表清理"; break; }
            if [[ $DRY_RUN -eq 1 ]]; then
                log_info "[dry-run] acme.sh --remove -d $path"
                continue
            fi
            run_nofail "$ACME_HOME/acme.sh" --remove -d "$path" || \
                log_warn "acme.sh --remove -d $path 失败（可忽略：证书目录删掉后它也不会再续）"
            log_info "已从续期表移除：$path"
        done
    fi

    for step in "${order[@]}"; do
        ((${#UN_ITEMS[@]})) || break
        for it in "${UN_ITEMS[@]-}"; do
            IFS='|' read -r kind scope path desc <<< "$it"
            [[ $kind == "$step" ]] || continue
            progress_step "$(_un_kind_label "$step")：$path"
            case $step in
                unit)    un_stop_unit "$path" ;;
                baseline) sysbase_remove_swap ;;
                baseline-security) sysbase_remove_security_updates ;;
                file)    un_rm_file "$path" "$desc" ;;
                dir)     un_rm_dir "$path" "$desc" 1 ;;
                wipedir) un_rm_dir "$path" "$desc" 0 ;;
                pkg)     un_pkg_remove "$path" "$desc" remove ;;
                purge)   un_pkg_remove "$path" "$desc" purge ;;
            esac
        done
    done

    # 清掉状态记录：不清的话下次 install 会以为组件还在，跳过安装。
    # 但只要本次有任何失败项，就保留全部状态：包可能还在、文件可能没删掉，
    # 清掉后下次会把托管实例误判成“用户自装”而不再卸载。
    progress_step '清理状态记录（否则重装会误判已安装）'
    _un_clear_states

    progress_step '收尾：刷新 systemd / 按需 reload Nginx'
    if (( UN_SYSD_RELOAD )) && [[ $DRY_RUN -eq 0 ]] && has_systemd; then
        run_nofail ws_systemctl_mutate daemon-reload || true
        log_info '已重新加载 systemd 单元'
    fi

    # 站点被删但 nginx 还在：必须 reload，否则内存里仍按旧配置把请求打到已删除的目录
    if (( UN_SITE_DONE )) && (( UN_NGINX_GOING == 0 )) && [[ $DRY_RUN -eq 0 ]] \
       && [[ -x $NGINX_BIN ]] && has_systemd && systemctl is-active --quiet nginx 2>/dev/null; then
        if nginx_test; then
            nginx_reload && log_info 'Nginx 已按新配置 reload'
        else
            log_error 'nginx -t 未通过（很可能还有别的站点引用了已删除的资源）'
            nginx_test_report
            UN_FAILED+=('nginx: 配置校验失败（卸载未完成）')
            log_warn '尝试按本次备份还原已删除的配置/证书...'
            _un_rollback_deleted_items
            if nginx_test; then
                nginx_reload && log_info '已还原删除的配置并 reload；但本次卸载仍判定为失败'
            else
                log_error '还原后 nginx -t 仍失败，请根据上面的报告手工处理'
            fi
            progress_finish
            return 0
        fi
    fi
    # 最后清理站点目录的 SELinux 上下文规则：删文件之后再做，避免中途失败
    # 留下「规则在、目录没了」的中间态（那种状态下 restorecon 会报错）。
    if list_contains "${UN_SCOPES[*]-}" site oneghost; then
        un_cleanup_selinux || log_warn 'SELinux 规则清理未完成，可后续手工 semanage fcontext -d'
    fi
    progress_finish
    return 0
}

un_summary() {
    local n i
    n=0
    printf '\n===== 卸载结果 =====\n' >&2
    printf '  已处理条目：%d\n' "$((${#UN_ITEMS[@]}))" >&2
    printf '  日志      ：%s\n' "${OG_LOG:-未初始化}" >&2
    if (( UN_PURGE_BACKUP == 0 )) && (( DRY_RUN == 0 )); then
        printf '  备份      ：%s（本次删除前的配置备份已在此）\n' "${OG_BACKUP_DIR:-}" >&2
    fi
    if ((${#UN_FAILED[@]})); then
        printf '\n  [WARN] 以下步骤未成功，请手工处理：\n' >&2
        for i in "${UN_FAILED[@]}"; do printf '    - %s\n' "$i" >&2; done
        n=1
    fi
    if ((${#UN_ACME[@]})) && (( UN_PURGE_ACME == 0 )) && [[ -d ${ACME_HOME:-} ]]; then
        printf '\n  acme.sh 仍在 %s；如不再需要任何证书：sudo %s/acme.sh --uninstall\n' \
            "$ACME_HOME" "$ACME_HOME" >&2
    fi
    # 卸载 Nginx 后仍监听 80/443：systemd 单元已停，但「手工启动的 nginx」不会退出。
    # 旧版日志里出现过「binary 已删、端口仍被 pid 占用」，用户以为卸载失败；这里点名 PID。
    if (( UN_NGINX_GOING )) && (( DRY_RUN == 0 )); then
        local p owner pid comm exe
        for p in 80 443; do
            owner=$(ws_port_owner "$p" 2>/dev/null) || continue
            pid=${owner%%|*}; owner=${owner#*|}; exe=${owner%%|*}; comm=${owner#*|}
            exe=${exe% (deleted)}
            case $comm:$exe in
                nginx:*|*:"$NGINX_BIN"|*:*'/nginx')
                    printf '\n  [WARN] 端口 %s 仍被 nginx 进程占用（pid=%s）：systemd 单元已停止，但手工启动的进程不会自动退出；确认没有业务依赖后 kill %s\n' \
                        "$p" "$pid" "$pid" >&2 ;;
            esac
        done
    fi
    printf '====================\n' >&2
    return $n
}

# ---------------------------------------------------------------------------
# 交互式卸载向导（阶段 U1 清点 → U2 选范围 → U3 复核）
# ---------------------------------------------------------------------------
un_detect_line() {
    local label=$1 value=$2
    printf '  %-10s %s\n' "$label" "$value" >&2
}

# systemctl is-active 在「未运行」时先打印 inactive 再以非 0 退出，
# `$(... || printf '?')` 会拼成 "inactive\n?"——必须取输出，不能拿退出码兜底。
un_unit_state() {
    local s
    s=$(systemctl is-active "$1" 2>/dev/null)
    printf '%s' "${s:-unknown}"
}

un_inventory() {
    local ver out='' unit
    un_phase 1 '清点本机由脚本安装 / 托管的内容（只读）'
    un_note '本阶段只读：不停止服务、不删除文件、不修改任何配置。'

    if [[ -x $NGINX_BIN ]]; then
        ver=$(nginx_version_installed || printf '?')
        out="Nginx ${ver}  → $NGINX_BIN"
        [[ -d $NGINX_PREFIX && -x $NGINX_PREFIX/sbin/nginx ]] && out="$out（源码目录 $NGINX_PREFIX）"
        has_systemd && out="$out  [$(un_unit_state nginx)]"
    else
        out='未安装'
    fi
    un_detect_line 'Nginx' "$out"

    out=$(un_php_versions)
    un_detect_line 'PHP' "${out:-未安装}"
    if db_server_present; then
        unit=$(db_detect_unit 2>/dev/null) || unit=''
        if [[ -n $unit ]]; then
            un_detect_line '数据库' "$unit 运行中=$(un_unit_state "$unit")"
        else
            un_detect_line '数据库' '已安装服务端（未找到服务单元）'
        fi
    else
        un_detect_line '数据库' '未安装'
    fi
    local sites='' fd
    for fd in $(un_site_fds); do sites="$sites ${fd}"; done
    un_detect_line '站点' "${sites:-（无）}"
    local certs=''
    for fd in $(un_cert_fds); do certs="$certs ${fd}"; done
    un_detect_line '证书' "${certs:-（无）}"
    if declare -F runtime_ids >/dev/null 2>&1; then
        local rid rver rlist=''
        for rid in $(runtime_ids); do
            if runtime_present "$rid" 2>/dev/null; then
                rver=$(runtime_detect "$rid" 2>/dev/null || printf '已安装')
                rlist="$rlist $(component_label "$rid" 2>/dev/null || printf '%s' "$rid") $rver"
            fi
        done
        un_detect_line '运行时' "${rlist:-（无 Node.js / JDK / Maven）}"
    fi
    if declare -F composer_status_line >/dev/null 2>&1; then
        un_detect_line 'Composer' "$(composer_status_line 2>/dev/null || printf '未安装')"
    fi
    if declare -F memcached_status_line >/dev/null 2>&1; then
        un_detect_line 'Memcached' "$(memcached_status_line 2>/dev/null || printf '未安装')"
    fi
    if declare -F postgresql_status_line >/dev/null 2>&1; then
        un_detect_line 'PostgreSQL' "$(postgresql_status_line 2>/dev/null || printf '未安装')"
    fi
    if declare -F fail2ban_status_line >/dev/null 2>&1; then
        un_detect_line 'fail2ban' "$(fail2ban_status_line 2>/dev/null || printf '未安装')"
    fi
    un_detect_line '存储' "日志 ${LOG_DIR:-?}  备份 ${BACKUP_ROOT:-?}"
    return 0
}

un_toggle_scope() {
    local s=$1 out=() x found=0
    for x in "${UN_SCOPES[@]-}"; do
        [[ -z $x ]] && continue
        if [[ $x == "$s" ]]; then found=1; else out+=("$x"); fi
    done
    if (( found )); then
        UN_SCOPES=("${out[@]-}")
        log_info "已取消：$s"
    else
        UN_SCOPES+=("$s")
        log_info "已选中：$s"
    fi
    # 空数组在 set -u 下会塌成 ['']
    if ((${#UN_SCOPES[@]} == 1)) && [[ -z ${UN_SCOPES[0]:-} ]]; then UN_SCOPES=(); fi
}

un_scope_state() {
    local s=$1
    list_contains "${UN_SCOPES[*]-}" "$s" && printf active || printf normal
}

# 运行时在菜单里允许单独选 Node / JDK / Maven；runtime 是「整组」的快捷写法。
# 两种写法混在一起会让清单出现重复语义，切换时统一归一化：
#   * 从整组切到单项：先展开成三项，再切换目标项；
#   * 三项都选齐：自动折叠回 runtime，清单更短。
un_runtime_scope_on() {
    list_contains "${UN_SCOPES[*]-}" runtime && return 0
    list_contains "${UN_SCOPES[*]-}" "${1:-}"
}

un_drop_scope() {
    local s=$1 x out=()
    for x in "${UN_SCOPES[@]-}"; do
        [[ -n $x && $x != "$s" ]] && out+=("$x")
    done
    if ((${#out[@]})); then UN_SCOPES=("${out[@]}"); else UN_SCOPES=(); fi
}

un_toggle_runtime_id() {
    local rid=$1
    if list_contains "${UN_SCOPES[*]-}" runtime; then
        un_drop_scope runtime
        UN_SCOPES+=(node jdk maven)
    fi
    un_toggle_scope "$rid"
    if un_runtime_scope_on node && un_runtime_scope_on jdk && un_runtime_scope_on maven; then
        un_drop_scope node
        un_drop_scope jdk
        un_drop_scope maven
        UN_SCOPES+=(runtime)
    fi
}

un_toggle_runtime_all() {
    if list_contains "${UN_SCOPES[*]-}" runtime; then
        un_drop_scope runtime
    else
        un_drop_scope node
        un_drop_scope jdk
        un_drop_scope maven
        UN_SCOPES+=(runtime)
    fi
}

un_runtime_menu_state() {
    local rid
    list_contains "${UN_SCOPES[*]-}" runtime && { printf active; return 0; }
    for rid in node jdk maven; do
        list_contains "${UN_SCOPES[*]-}" "$rid" && { printf active; return 0; }
    done
    printf normal
}

# 运行时子菜单：把「整组 runtime」拆成可单独勾选的 Node / JDK / Maven。
un_wizard_runtime() {
    local ans
    while :; do
        menu_sub '卸载运行时（可单选，也可整组）'
        menu_item 1 'Node.js（单独卸载）' "$(un_runtime_scope_on node && printf active || printf normal)"
        menu_item 2 'JDK（单独卸载）' "$(un_runtime_scope_on jdk && printf active || printf normal)"
        menu_item 3 'Maven（单独卸载）' "$(un_runtime_scope_on maven && printf active || printf normal)"
        menu_item 4 '整组运行时（Node + JDK + Maven）' "$(un_scope_state runtime)"
        menu_note '卸载 JDK 不会自动连带 Maven；需要一起卸请同时选择'
        menu_note 'b) 返回上一层'
        ans=$(menu_pick '选择要切换的项 / b 返回' b '1 2 3 4 b')
        case $ans in
            1) un_toggle_runtime_id node ;;
            2) un_toggle_runtime_id jdk ;;
            3) un_toggle_runtime_id maven ;;
            4) un_toggle_runtime_all ;;
            b) return 0 ;;
        esac
    done
}

un_wizard_scopes() {
    local ans key
    un_phase 2 '选择要卸载的内容'
    un_note '只卸一个组件：只按对应序号即可（再按一次取消）；数据默认不动，见 p。'
    un_note '未安装的项也可选中，用于清理残留；不会安装任何东西。'
    while :; do
        printf '\n' >&2
        menu_item a '全部组件（清空本脚本托管内容；数据默认保留）' "$(un_scope_state all)"
        menu_item 1 'Nginx（服务 + 托管配置 + 编译产物）' "$(un_scope_state nginx)"
        menu_item 2 'PHP-FPM（服务 + 托管 ini / pool + 软件包）' "$(un_scope_state php)"
        menu_item 3 '数据库（服务 + 仓库文件 + 软件包；数据默认保留）' "$(un_scope_state db)"
        menu_item 4 '全部站点（vhost + pool + 对应证书）' "$(un_scope_state site)"
        menu_item 5 '仅证书与自动续期' "$(un_scope_state https)"
        menu_item 6 '运行时（Node.js / JDK / Maven；进入可选单个）' "$(un_runtime_menu_state)"
        menu_item 7 'Redis（缓存 / 消息队列）' "$(un_scope_state redis)"
        menu_item 8 'Composer（PHP 依赖管理器）' "$(un_scope_state composer)"
        menu_item 9 'fail2ban（SSH / Nginx 防护）' "$(un_scope_state fail2ban)"
        menu_item 10 'Memcached（本地缓存）' "$(un_scope_state memcached)"
        menu_item 11 'PostgreSQL（本地数据库；数据默认保留）' "$(un_scope_state postgresql)"
        menu_item p "附加选项：$(un_extra_summary)"
        menu_note 'a) 全选（等价全部组件；数据默认保留）'
        menu_note 'b) 返回主菜单（零变更）'
        menu_note 'd) 完成选择，生成卸载清单'
        menu_note 'q) 取消并退出（零变更）'
        ans=$(menu_pick '输入序号 / a 全选 / p 附加选项 / b 返回 / d 完成' d 'a 1 2 3 4 5 6 7 8 9 10 11 p b d q')
        case $ans in
            a) UN_SCOPES=(all); log_info '已选择全部组件：数据默认保留，下一步会打印卸载清单'; return 0 ;;
            b) UN_SCOPES=(); UN_WIZARD_BACK=1; return 0 ;;
            1) un_toggle_scope nginx ;;
            2) un_toggle_scope php ;;
            3) un_toggle_scope db ;;
            4) un_toggle_scope site ;;
            5) un_toggle_scope https ;;
            6) un_wizard_runtime ;;
            7) un_toggle_scope redis ;;
            8) un_toggle_scope composer ;;
            9) un_toggle_scope fail2ban ;;
            10) un_toggle_scope memcached ;;
            11) un_toggle_scope postgresql ;;
            p) un_wizard_extras ;;
            d)
                if ((${#UN_SCOPES[@]} == 0)); then
                    log_warn '还没有选中任何内容：请先输入 1-11 选择，或输入 a 全选，或输入 q 取消'
                    continue
                fi
                return 0 ;;
            q) ws_cancel ;;
        esac
    done
}

un_wizard_extras() {
    local ans
    menu_sub '附加选项（默认全部为「不删数据、不动包」）'
    menu_item 1 "删除站点根目录？当前：$([[ $UN_PURGE_SITES == 1 ]] && printf '是' || printf '否')"
    menu_item 2 "删除数据库数据目录？当前：$([[ $UN_PURGE_DATA == 1 ]] && printf '是' || printf '否')"
    menu_item 3 "保留软件包（只停服务删配置）？当前：$([[ $UN_KEEP_PKGS == 1 ]] && printf '是' || printf '否')"
    menu_item 4 "删除日志与备份目录？当前：$([[ $UN_PURGE_BACKUP == 1 ]] && printf '是' || printf '否')"
    menu_item 5 "删除 acme.sh 本体？当前：$([[ $UN_PURGE_ACME == 1 ]] && printf '是' || printf '否')"
    menu_note 'b) 返回上一层'
    ans=$(menu_pick '选择要切换的项 / b 返回' b '1 2 3 4 5 b')
    case $ans in
        1) UN_PURGE_SITES=$((1 - UN_PURGE_SITES)) ;;
        2) UN_PURGE_DATA=$((1 - UN_PURGE_DATA)) ;;
        3) UN_KEEP_PKGS=$((1 - UN_KEEP_PKGS)) ;;
        4) UN_PURGE_BACKUP=$((1 - UN_PURGE_BACKUP)) ;;
        5) UN_PURGE_ACME=$((1 - UN_PURGE_ACME)) ;;
        b) return 0 ;;
    esac
    [[ $UN_PURGE_DATA == 1 && $UN_KEEP_PKGS == 1 ]] && \
        log_warn '已选「删数据库数据」但又「保留软件包」：数据删除后包还在，重装即可重新初始化'
    return 0
}

un_confirm_text() {
    local danger=''
    (( UN_PURGE_ALL ))   && printf '本次将彻底清除本脚本安装的全部内容（组件、站点、证书、数据库数据、脚本日志/备份/状态、源码缓存）。'
    (( UN_PURGE_SITES )) && danger="$danger 站点目录"
    (( UN_PURGE_DATA ))  && danger="$danger 数据库数据"
    (( UN_PURGE_BACKUP ))&& danger="$danger 日志与备份"
    if [[ -n $danger ]]; then
        printf '本次包含不可恢复的删除（%s）。' "${danger# }"
    fi
    printf '确认执行卸载？输入 yes 继续，其他任意键取消'
}

# ---------------------------------------------------------------------------
# 命令行入口
# ---------------------------------------------------------------------------
un_init_from_cli() {
    local raw token
    raw=$(opt components)
    # 历史用法 `uninstall --all`（不是 --with all）也必须成立：只认 --with 的话
    # OPT[all] 被静默忽略，卸载会退回交互向导，表现为「有时能卸有时不能」。
    flag all && raw="${raw:+$raw,}all"
    if flag purge_all; then
        [[ -n $raw && $raw != all ]] && die '--purge-all 已包含全部范围，不要再指定 --with'
        [[ -n $(opt domain) ]] && die '--purge-all 会清除所有站点，不能与 --domain 同用'
        flag keep_packages && die '--purge-all 会卸载软件包，不能与 --keep-packages 同用'
    fi
    if [[ -n $raw ]]; then
        local IFS=', '
        for token in $raw; do
            token=$(printf '%s' "$token" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
            case $token in
                ''|none) ;;
                nginx|php|mysql|mariadb) UN_SCOPES+=("$token") ;;
                node|jdk|maven|redis|memcached|postgresql|composer|fail2ban) UN_SCOPES+=("$token") ;;
                runtime|runtimes) UN_SCOPES+=(runtime) ;;
                db)     UN_SCOPES+=(db) ;;
                site|vhost|sites) UN_SCOPES+=(site) ;;
                https|cert|certs) UN_SCOPES+=(https) ;;
                all)    UN_SCOPES+=(all) ;;
                stack|oneghost) UN_SCOPES+=(oneghost) ;;
                *) die "未知卸载范围：$token（可用：nginx php mysql mariadb node jdk maven composer redis memcached postgresql fail2ban runtime site https all oneghost）" ;;
            esac
        done
        IFS=$' \t\n'
    fi
    # mysql / mariadb 都归到数据库这一个 scope
    if list_contains "${UN_SCOPES[*]-}" mysql || list_contains "${UN_SCOPES[*]-}" mariadb; then
        UN_SCOPES+=(db)
    fi
    # 去掉重复与「mysql/mariadb 已并入 db」的冗余项，清单里只显示 db
    local clean=() x
    for x in "${UN_SCOPES[@]-}"; do
        [[ -z $x ]] && continue
        [[ $x == mysql || $x == mariadb ]] && continue
        list_contains "${clean[*]-}" "$x" && continue
        clean+=("$x")
    done
    UN_SCOPES=("${clean[@]-}")
    if ((${#UN_SCOPES[@]} == 1)) && [[ -z ${UN_SCOPES[0]:-} ]]; then UN_SCOPES=(); fi
    flag purge_sites   && UN_PURGE_SITES=1
    flag purge_data    && UN_PURGE_DATA=1
    flag keep_packages && UN_KEEP_PKGS=1
    flag purge_acme    && UN_PURGE_ACME=1
    flag purge_backup  && UN_PURGE_BACKUP=1
    # 一键清空：全部范围 + 全部 purge 开关（源码缓存与状态目录在 un_plan_storage 里处理）
    if flag purge_all; then
        UN_PURGE_ALL=1
        UN_SCOPES=(all)
        UN_PURGE_SITES=1
        UN_PURGE_DATA=1
        UN_PURGE_ACME=1
        UN_PURGE_BACKUP=1
        log_warn '--purge-all：将清除本脚本安装的全部组件、站点、证书、数据与脚本状态（不可恢复）'
    fi
    return 0
}

un_validate() {
    local s
    for s in "${UN_SCOPES[@]-}"; do
        [[ $s == db ]] || continue
        (( UN_PURGE_DATA )) && ! db_installed && \
            log_warn '指定了 --purge-data，但本机没检测到数据库实例'
    done
    if (( UN_PURGE_DATA )) && ! list_contains "${UN_SCOPES[*]-}" db \
       && ! list_contains "${UN_SCOPES[*]-}" postgresql \
       && ! list_contains "${UN_SCOPES[*]-}" all; then
        die '--purge-data 必须配合数据库范围：--with db 或 --with postgresql（或 --with all）'
    fi
    if (( UN_PURGE_SITES )) && ! list_contains "${UN_SCOPES[*]-}" site \
       && ! list_contains "${UN_SCOPES[*]-}" all; then
        die '--purge-sites 必须配合站点范围：--with site（或 --with all）'
    fi
    return 0
}

un_ask_confirm() {
    local ans
    # dry-run 只读，不需要确认
    [[ $DRY_RUN -eq 1 ]] && return 0
    if (( ASSUME_YES )) && (( UN_PURGE_SITES == 0 && UN_PURGE_DATA == 0 && UN_PURGE_BACKUP == 0 )); then
        return 0
    fi
    if (( FORCE )) && (( ASSUME_YES )); then
        log_warn '--force --yes：跳过卸载确认（不可恢复的删除将直接执行）'
        return 0
    fi
    if (( ASSUME_YES )); then
        log_warn '-y 不足以跳过包含数据删除的卸载确认：请追加 --force，或去掉 -y 手工确认'
    fi
    read -r -p "$(un_confirm_text) " ans || true
    # 只接受完整的 yes：卸载可能删站点 / 数据库数据 / 备份，
    # 单键 y 太容易误触（回车、粘错内容都可能撞上），按提示要求必须输入 yes。
    case ${ans,,} in
        yes) return 0 ;;
        *) log_info '已取消卸载，未做任何删除'; ws_cancel ;;
    esac
}

do_uninstall() {
    un_init_from_cli
    if ((${#UN_SCOPES[@]} == 0)); then
        un_inventory
        if (( ASSUME_YES )); then
            die 'uninstall 需要指定范围：--with nginx,php,mysql,site,https,node,jdk,maven,composer,redis,memcached,fail2ban,runtime,all（或加 --domain 只卸某个站点）'
        fi
        UN_WIZARD_BACK=0
        un_wizard_scopes
        if (( UN_WIZARD_BACK )); then
            if (( ${OG_MENU_LOOP:-0} == 1 )); then
                log_info '已返回主菜单，未做任何变更'
            else
                log_info '已取消卸载，未做任何变更'
            fi
            return 0
        fi
    fi
    un_validate
    un_plan_build

    if ((${#UN_ITEMS[@]} == 0)); then
        un_render_plan
        if ((${#UN_STATES[@]})); then
            if [[ $DRY_RUN -eq 1 ]]; then
                log_info '[dry-run] 将清理残留状态记录；未删除任何文件'
            else
                ws_acquire_lock install OG_UNINSTALL_LOCK_FD \
                    || die '另一个写操作正在执行，本次未做任何变更（稍后重跑即可）'
                _un_clear_states
                ws_release_lock "${OG_UNINSTALL_LOCK_FD:-}"
                log_info '已清理残留状态记录，未删除任何文件'
            fi
        else
            log_info '没有需要删除的内容，未做任何变更'
        fi
        return 0
    fi

    un_phase 3 '卸载清单复核'
    un_note '标注「[数据]」的项删了不可恢复；[配置] 与 [目录] 会先备份到备份目录。'
    un_render_plan
    un_ask_confirm

    # 确认之后、真正删除/卸包之前拿安装锁：避免与 install / upgrade / restore 并发。
    if [[ ${DRY_RUN:-0} -ne 1 ]]; then
        ws_acquire_lock install OG_UNINSTALL_LOCK_FD \
            || die '另一个写操作正在执行，本次未做任何变更（稍后重跑即可）'
    fi

    if [[ $DRY_RUN -eq 1 ]]; then
        # 预览就是预览：连 un_execute 都不进入，彻底避免任何停止服务/删除/卸载包。
        un_summary
        log_info '[dry-run] 仅打印计划：未停止服务、未删除文件、未卸载软件包；去掉 --dry-run 后需输入 yes 才执行'
        return 0
    fi

    log_step '开始卸载'
    un_execute
    un_summary
    ws_release_lock "${OG_UNINSTALL_LOCK_FD:-}"
    # 有失败步骤就别静默返回 0：CI / 自动化要靠退出码判断卸载是否干净
    ((${#UN_FAILED[@]})) && return 1
    return 0
}
