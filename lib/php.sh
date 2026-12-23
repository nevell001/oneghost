#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost PHP 模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
: "${SURY_KEY_FINGERPRINT:=15058500A0235D97F5D10063B188E2B695BD4743}"
: "${ALLOW_UNVERIFIED_REPO_KEYS:=no}"

# PHP-FPM 安装（Debian: sury / Ubuntu: ondrej PPA / RHEL 系: remi）
# 扩展、缓存组件按包名映射；仓库里不存在的包只告警跳过，不中断整批安装。

php_fpm_unit() {
    case ${OS_FAMILY:-debian} in
        debian) printf 'php%s-fpm' "$1" ;;
        *)      printf 'php-fpm' ;;
    esac
}
php_pool_dir() {
    case ${OS_FAMILY:-debian} in
        debian) printf '/etc/php/%s/fpm/pool.d' "$1" ;;
        *)      printf '/etc/php-fpm.d' ;;
    esac
}
php_conf_dir() {
    case ${OS_FAMILY:-debian} in
        debian) printf '/etc/php/%s/fpm/conf.d' "$1" ;;
        *)      printf '/etc/php.d' ;;
    esac
}
php_socket_path() {
    case ${OS_FAMILY:-debian} in
        debian) printf '/run/php/php%s-fpm-%s.sock' "$2" "$1" ;;
        *)      printf '/run/php-fpm/%s.sock' "$1" ;;
    esac
}
php_fpm_present() {
    case ${OS_FAMILY:-debian} in
        debian) [[ -d "/etc/php/$1/fpm" ]] ;;
        *)      [[ -f /etc/php-fpm.conf ]] ;;
    esac
}

# 包已经装上、但主配置被误删 / 上次操作半途失败时，`dnf install php-fpm`
# 会直接以「已安装」返回，不会恢复丢失的 %config 文件；随后脚本报
# 「安装核心包后仍未找到 FPM 配置」。这里只重装一次 FPM 包把配置补回来，
# 不手写主配置（包升级时由 rpm 维护）。返回 0 表示配置文件已恢复。
php_fpm_repair() {
    local ver=${1:-} pkg='' rc=0
    case ${OS_FAMILY:-debian} in
        debian) pkg="php${ver}-fpm" ;;
        *)      pkg='php-fpm' ;;
    esac
    pkg_installed "$pkg" 2>/dev/null || return 1
    log_warn "PHP ${ver} 的软件包已安装但缺少 FPM 主配置，尝试重装 ${pkg} 恢复"
    case ${PKG_MGR:-} in
        apt)
            run_nofail apt-get install --reinstall -y \
                -o Dpkg::Options::=--force-confdef \
                -o Dpkg::Options::=--force-confold "$pkg" || rc=$? ;;
        dnf|yum)
            run_nofail "$PKG_MGR" reinstall -y "$pkg" || rc=$? ;;
        *) return 1 ;;
    esac
    (( rc == 0 )) || log_warn "重装 ${pkg} 返回 ${rc}，继续检查配置是否恢复"
    php_fpm_present "$ver"
}

# 读取已安装的发行版 PHP 版本（如 8.0.30）。取不到返回空。
php_distro_version() {
    local v=''
    if command -v php >/dev/null 2>&1; then
        v=$(php -r 'echo PHP_VERSION;' 2>/dev/null || printf '')
    fi
    [[ -n $v ]] || v=$(php -v 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || printf '')
    printf '%s' "$v"
}

# 发行版仓库里有没有 php-fpm 可装（不依赖 Remi）。
# 用于 RHEL 衍生版（openEuler / Anolis / Kylin / UOS）——它们的官方仓库
# 通常自带 php-fpm，只是版本不一定是脚本默认的那个。
php_distro_pkg_available() {
    declare -F pkg_available >/dev/null 2>&1 || return 1
    pkg_available php-fpm && return 0
    pkg_available php8.4-fpm && return 0
    pkg_available php8.3-fpm && return 0
    pkg_available php8.2-fpm && return 0
    pkg_available php8.1-fpm && return 0
    pkg_available php8.0-fpm && return 0
    return 1
}

# 本机是否已有可用的 PHP-FPM（不限版本）。
# 用于「第三方源不可用、但用户已装了发行版 PHP」的场景——接管它比中止更好。
php_fpm_present_any() {
    local v
    # Debian 系：/etc/php/<ver>/fpm 存在即有
    for v in /etc/php/*/fpm; do
        [[ -d $v ]] && return 0
    done
    # RHEL 系：php-fpm.conf + 可执行文件
    [[ -f /etc/php-fpm.conf ]] && command -v php-fpm >/dev/null 2>&1 && return 0
    return 1
}

php_fpm_bin() {
    local ver=${1:-}
    command -v "php-fpm${ver}" 2>/dev/null \
        || command -v php-fpm 2>/dev/null \
        || printf ''
}

# 写配置后、动服务前必须先跑对应版本的 php-fpm -t。找不到二进制同样视为失败：
# 不能把「无法校验」当成「校验通过」去 reload 一个可能起不来的 FPM。
php_fpm_validate() {
    local ver=${1:-} bin
    bin=$(php_fpm_bin "$ver")
    if [[ -z $bin ]]; then
        log_error "找不到 php-fpm${ver}/php-fpm 二进制，无法执行配置校验"
        return 1
    fi
    if ! "$bin" -t >>"${OG_LOG:-/dev/null}" 2>&1; then
        log_error "php-fpm -t 校验失败：$bin"
        return 1
    fi
    return 0
}
php_fpm_list() {
    local d found=0 label=''
    for d in /etc/php/*/fpm; do
        [[ -d $d ]] || continue
        printf '  %s\n' "$(basename "$(dirname "$d")")"
        found=1
    done
    (( found )) && return 0
    [[ -f /etc/php-fpm.conf ]] || return 1
    # 来源标注要按实情写：/etc/php-fpm.conf 这个布局在 RHEL 系是 remi 的写法，
    # 但 openEuler / Anolis 等发行版自带的 php-fpm 也用同一个路径。
    # 原来一律标 (remi)，实测 openEuler 上显示成「php-fpm (remi)」，误导排查方向。
    label='发行版'
    if [[ -f /etc/yum.repos.d/remi.repo || -f /etc/yum.repos.d/remi-modular.repo ]]; then
        label='remi'
    elif [[ -d /opt/remi ]]; then
        label='remi'
    fi
    printf '  php-fpm (%s)\n' "$label"
}

# 判断某个 PHP 分支是否确实已安装：导入站点时 SITE-META 的 PHP_VERSION
# 必须落在本机已安装分支里，不能拿任意外部版本字符串去生成 pool。
php_branch_installed() {
    local ver=${1:-} d b
    [[ $ver =~ ^[0-9]+\.[0-9]+$ ]] || return 1
    [[ -d "/etc/php/$ver/fpm" ]] && return 0
    # remi 多版本布局：/opt/remi/php84/root/etc/php-fpm.d
    for d in /opt/remi/php*/root/etc/php-fpm.d; do
        [[ -d $d ]] || continue
        b=${d#/opt/remi/php}
        b=${b%%/*}
        if [[ $b =~ ^([0-9])([0-9])$ ]]; then b="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"; fi
        [[ $b == "$ver" ]] && return 0
    done
    [[ -f ${STATE_DIR:-}/state/php-$ver ]] && return 0
    # 单版本发行版：以 php 命令的 major.minor 为准，避免 /etc/php-fpm.conf
    # 存在就无条件接受任意版本（php_fpm_present 在 RHEL 系正是这种语义）。
    if [[ -f /etc/php-fpm.conf ]]; then
        b=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || printf '')
        [[ $b == "$ver" ]] && return 0
        return 1
    fi
    # 非常规布局 / 测试桩：交给发行版探测函数做最后判断。
    declare -F php_fpm_present >/dev/null 2>&1 && php_fpm_present "$ver"
}

# <扩展名> -> <发行版包名>；返回空表示"内置/由基础包提供"
php_ext_pkg() {
    local ver=$1 ext=$2
    case ${OS_FAMILY:-debian} in
        debian)
            case $ext in
                mysql|mysqlnd) printf 'php%s-mysql' "$ver" ;;
                fileinfo|core|common|pcntl) printf '' ;;
                *) printf 'php%s-%s' "$ver" "$ext" ;;
            esac ;;
        *)
            case $ext in
                mysql|mysqlnd)  printf 'php-mysqlnd' ;;
                # RHEL / remi 的 php-common、php-cli 已内置这些扩展，没有独立包；
                # 之前检查 php-curl 等必然「仓库无」，属误报。
                fileinfo|core|common|json|openssl|zlib|ctype|tokenizer|session|dom|simplexml|xmlreader|xmlwriter|curl|sockets|exif|pcntl) printf '' ;;
                zip)
                    local c
                    for c in php-pecl-zip php-zip; do
                        pkg_available "$c" && { printf '%s' "$c"; return 0; }
                    done ;;
                redis|apcu|memcached|imagick)
                    local c
                    for c in "php-pecl-${ext}6" "php-pecl-${ext}5" "php-pecl-${ext}"; do
                        pkg_installed "$c" 2>/dev/null && { printf '%s' "$c"; return 0; }
                        pkg_available "$c" && { printf '%s' "$c"; return 0; }
                    done ;;
                *) printf 'php-%s' "$ext" ;;
            esac ;;
    esac
}
php_cache_pkg() {
    local ver=$1 c=$2
    case $c in
        opcache) case ${OS_FAMILY:-debian} in debian) printf 'php%s-opcache' "$ver" ;; *) printf 'php-opcache' ;; esac ;;
        apcu|redis|memcached) case ${OS_FAMILY:-debian} in
            debian) printf 'php%s-%s' "$ver" "$c" ;;
            *)
                local cand
                for cand in "php-pecl-${c}6" "php-pecl-${c}5" "php-pecl-${c}"; do
                    # 已装的版本不需要再查仓库：dnf list --available 不列已装包，
                    # 只查 available 会把「已装 apcu/redis」误报成「仓库暂无」。
                    pkg_installed "$cand" 2>/dev/null && { printf '%s' "$cand"; return 0; }
                    pkg_available "$cand" && { printf '%s' "$cand"; return 0; }
                done ;;
            esac ;;
        *) printf '' ;;
    esac
}

php_repo_setup() {
    local ver=$1 keyring src tmp use_sury_mirror=0 sury_base official_base
    local repo_rpm remi_base mark f
    log_step "配置 PHP ${ver} 软件源（${OS_FAMILY}）"
    official_base="${MIRROR_SURY_BASE_OFFICIAL:-https://packages.sury.org/php/}"

    # launchpad 没有可靠的国内 PPA 镜像：镜像可用时 Ubuntu 也改走 sury（同样提供 Ubuntu 包）
    # 只有 Debian/Ubuntu 用 sury；RHEL 上也去 probe（CODENAME 为空 → 404）只会
    # 多出一条「未找到可达的国内镜像候选（sury_base）」的误导性告警。
    if mirror_enabled && [[ ${OS_FAMILY:-debian} == debian ]]; then
        sury_base=$(mirror_pick sury_base "CODENAME=${OS_CODENAME:-}")
        [[ $sury_base != "$official_base" ]] && use_sury_mirror=1
    fi
    sury_base=${sury_base:-$official_base}

    case ${OS_FAMILY:-debian} in
        debian)
            if [[ ${OS_ID:-} == ubuntu && $use_sury_mirror -eq 0 ]]; then
                if compgen -G '/etc/apt/sources.list.d/*ondrej*' >/dev/null; then
                    log_info 'ondrej/php PPA 已存在，跳过（强制刷新索引）'
                    apt_update_once force
                else
                    log_warn 'sury 镜像不可用：Ubuntu 改用官方 ondrej PPA（launchpad 无可靠国内镜像）'
                    pkg_install software-properties-common ca-certificates
                    run add-apt-repository -y ppa:ondrej/php
                    apt_update_once force
                fi
            else
                keyring=/usr/share/keyrings/debsuryorg-archive-keyring.gpg
                if [[ -f $keyring ]]; then
                    # 已存在的 keyring 也要校验：否则攻击者替换该文件后，
                    # 后续 apt 仍会信任被替换的公钥。
                    if declare -F verify_key_fingerprint >/dev/null 2>&1; then
                        verify_key_fingerprint "$keyring" "${SURY_KEY_FINGERPRINT:-}" 'sury 仓库公钥' \
                            || die "已有 sury 公钥指纹不符，拒绝使用：$keyring（如确认上游轮换，更新 SURY_KEY_FINGERPRINT）"
                    fi
                else
                    log_info '导入 sury 签名公钥'
                    tmp=$(mktemp)
                    if ! mirror_download sury_key "$tmp" 'sury 签名公钥'; then
                        rm -f "$tmp"
                        die 'sury 公钥下载失败（检查网络，或加 --mirror cn 走国内镜像）'
                    fi
                    if declare -F verify_key_fingerprint >/dev/null 2>&1; then
                        verify_key_fingerprint "$tmp" "${SURY_KEY_FINGERPRINT:-}" 'sury 仓库公钥' \
                            || { rm -f "$tmp"; die 'sury 公钥指纹校验失败，已中止导入'; }
                    fi
                    gpg --dearmor -o "$keyring" "$tmp" >>"$OG_LOG" 2>&1 \
                        || { rm -f "$tmp" "$keyring"; die 'sury 公钥 dearmor 失败（检查 gnupg）'; }
                    # 登记来源：卸载只删本脚本导入的公钥，不碰用户自己装的
                    state_set php-sury-keyring "$keyring"
                    rm -f "$tmp"
                fi
                src=/etc/apt/sources.list.d/oneghost-php.list
                if [[ -f $src ]]; then
                    log_info "PHP 源文件已存在：$src（用户配置不会被覆盖）"
                else
                    [[ -n $OS_CODENAME ]] || die '无法识别 Debian/Ubuntu 版本代号（/etc/os-release 缺少 VERSION_CODENAME）'
                    tmp=$(mktemp)
                    printf '# Managed by oneghost — DO NOT EDIT\ndeb [signed-by=%s] %s %s main\n' \
                        "$keyring" "$sury_base" "$OS_CODENAME" > "$tmp"
                    safe_install "$tmp" "$src" 0644
                    rm -f "$tmp"
                fi
                # 新建或沿用 PHP 源都强制刷新一次索引：否则 apt 缓存里可能没有 php8.5-*
                apt_update_once force
            fi ;;
        rhel)
            if [[ ${OS_ID:-} == fedora ]]; then
                repo_rpm="fedora/remi-release-${OS_MAJOR}.rpm"
            else
                repo_rpm="enterprise/remi-release-$(os_el_major "${OS_MAJOR:-9}").rpm"
            fi
            # 装 remi-release 之前先确认这台机器满足它的依赖。
            # Remi 的 RPM 写死了 `redhat-release >= 9.8 or centos-stream-release >= 9`
            # 与 `epel-release = 9`、`system-release(releasever) = 9`；
            # RHEL 衍生版（openEuler / Anolis / Kylin / UOS）提供的是自己的
            # xxx-release 包，给不出这些虚拟能力，dnf 会以一句中文「冲突的请求」
            # 中止整个安装。提前判定并给出可执行的替代方案，比让用户对着一行
            # dnf 报错猜要友好得多。
            if ! rpm -q remi-release >/dev/null 2>&1; then
                local _miss=''
                _miss=$(php_remi_missing_requires 2>/dev/null || printf '')
                if [[ -n $_miss ]]; then
                    log_warn "本机不满足 Remi 仓库的依赖（$OS_ID $OS_VERSION_ID）："
                    log_warn "  缺少：$_miss"
                    log_warn "  原因：Remi 只面向 RHEL / CentOS Stream / Rocky / AlmaLinux / Fedora，"
                    log_warn "        它们通过 redhat-release / centos-stream-release / epel-release 提供版本能力；"
                    log_warn "        $OS_ID 提供的是自己的 ${OS_ID}-release，给不出这些虚拟包。"
                    log_warn "  可选方案（按推荐顺序）："
                    log_warn "    1) 用发行版自带的 PHP（推荐，见下）："
                    log_warn "         sudo dnf install php php-fpm php-cli php-mysqlnd php-opcache"
                    log_warn "       装好后重跑本脚本，它会自动接管这个 PHP（写 pool / php.ini 托管片段）"
                    log_warn "    2) 换用受支持的发行版（Rocky / AlmaLinux / Debian / Ubuntu）以获得 PHP 8.4"
                    log_warn "    3) 手工装 EPEL 兼容层后再重试（community 方案，脚本不代为处理）"
                    # 不再直接 die。分三种处理，优先用现成的：
                    #   1) 本机已有 php-fpm  → 接管
                    #   2) 发行版仓库有 php-fpm → 装它（脚本本来就能装包，不该让用户手动做）
                    #   3) 都没有 → 才中止
                    if php_fpm_present_any; then
                        log_info "检测到本机已有 PHP-FPM，改用「接管现有实例」路径（不安装 remi 源）"
                        PHP_REMI_ABORT=1
                        # 后续统一走发行版兜底逻辑：按本机实际版本记录状态/配置，
                        # 不能继续拿请求版本（如 openEuler 请求 8.6 实际 8.3）往下走。
                        PHP_DISTRO_FALLBACK=1
                    elif { declare -F dnf_avail_cache_init >/dev/null 2>&1 \
                           && dnf_avail_cache_init force >/dev/null 2>&1; } ; php_distro_pkg_available; then
                        # 先强制刷新可用包索引再判定：此刻还在 php_repo_setup 内部，
                        # 而统一刷新在它之后，缓存可能建于 EPOL 启用之前（查不到 php-fpm）。
                        PHP_REMI_ABORT=1
                        PHP_DISTRO_FALLBACK=1
                        log_info "改用发行版仓库安装 PHP-FPM（$OS_ID 自带，不依赖 Remi）"
                    else
                        log_error "本机没有 php-fpm，发行版仓库也没有 php-fpm，Remi 源又不可用"
                        log_error "  请先手工安装 PHP，或换用受支持的发行版"
                        die "PHP 源不可用：$OS_ID 无可用 PHP"
                    fi
                fi
            fi
            if [[ ${PHP_REMI_ABORT:-0} != 1 ]]; then
                if ! rpm -q remi-release >/dev/null 2>&1; then
                    repo_rpm=$(mirror_pick remi_rpm "PATH=$repo_rpm")
                    run "${PKG_MGR:-}" install -y "$repo_rpm"
                else
                    log_info 'remi-release 已安装，跳过'
                fi
            fi
            # 安装 remi-release 后生成的 .repo 仍指向官方域名，逐文件做前缀替换
            if mirror_enabled; then
                # speed probe 模板带 %MAJOR% / %ARCH% 占位：mirror_tpl 只替换
                # 显式传入的 KEY=VALUE。不传的话所有候选的探测 URL 都含字面量
                # %MAJOR%/%ARCH%，HEAD 必然失败 → 候选用空 → 默默回落官方
                # （真机：remi_base 选了 rpms.remirepo.net，PHP 下载 120s 超时）。
                remi_base=$(mirror_pick remi_base \
                    "MAJOR=$(os_el_major "${OS_MAJOR:-9}")" "ARCH=$(uname -m)")
                mark=${#OG_MIRROR_ORIG_FILES[@]}
                for f in /etc/yum.repos.d/remi*.repo; do
                    [[ -f $f ]] || continue
                    # remi 的 .repo 里有三种域名写法，必须都覆盖：
                    #   mirrorlist=http://cdn.remirepo.net/enterprise/...   ← el10 实测是这个
                    #   baseurl=https://rpms.remirepo.net/enterprise/...
                    # 只替换 rpms. 前缀时，cdn. 那批完全不匹配，函数在第一个
                    # grep 就 return 0（debug 级日志，用户看不到），结果整轮
                    # 「镜像加速已启用」但实际仍走国外 CDN——实测 8.7 KB/s。
                    # cdn.remirepo.net 那批是 mirrorlist 形式，结构为
                    #   mirrorlist=http://cdn.remirepo.net/enterprise/10/modular/$basearch/mirror
                    # 其中 /mirror 是「返回镜像列表」的端点，国内镜像上没有这个端点
                    # （实测 .../modular/aarch64/mirror → 404，而 .../modular/aarch64 → 200）。
                    # 所以不能只换域名：必须把 mirrorlist 改为 baseurl，并去掉末尾 /mirror，
                    # 否则换完仍是 404，看起来像「镜像不可用」。
                    _remi_mirrorlist_rewrite "$f" "$remi_base"
                    for _remi_off in \
                        "${MIRROR_REMI_BASE_OFFICIAL:-https://rpms.remirepo.net/}" \
                        'http://rpms.remirepo.net/'; do
                        mirror_rewrite_repo_file "$f" "$_remi_off" "$remi_base"
                    done
                    unset _remi_off
                done
                mirror_verify_repos "$mark" || \
                    log_warn 'remi 镜像刷新失败，已还原官方 remi 源（不影响后续安装）'
                # 镜像改写成功不等于包能在这个镜像上下载：PHP 扩展与 remi-libzip 这类
                # 依赖一旦落到龟速/半开连接的源上，安装会卡十几分钟而没有任何提示。
                php_remi_speed_check "$remi_base" "$ver"
            fi
            # 跳过 remi 时整段模块流逻辑都不该跑：openEuler 上没有 remi-modular，
            # dnf module enable php:remi-8.4 只会报「missing groups or modules」，
            # 日志里多出一堆与当前路径无关的噪声（实测就是这样）。
            if [[ ${PHP_REMI_ABORT:-0} != 1 ]] && command -v dnf >/dev/null 2>&1; then
                # remi 把 php 模块流定义放在 remi-modular 仓库里，而该仓库默认
                # enabled=0。不先启用它，dnf module enable php:remi-X 会因「找不到
                # 模块流」失败，随后报「仓库中找不到核心包 php-cli」——报错位置
                # 离真正原因隔了一层（实测 Rocky 9.9 上就是这样失败的）。
                # 注意：dnf config-manager 由 dnf-plugins-core 提供，最小化安装的
                # Rocky 上可能没有；此时直接改 .repo 文件里的 enabled=1 兜底。
                if [[ -f /etc/yum.repos.d/remi-modular.repo ]] \
                   && ! dnf repolist --enabled 2>/dev/null | grep -q '^remi-modular'; then
                    log_info '启用 remi-modular 仓库（php 模块流定义所在）'
                    if command -v dnf >/dev/null 2>&1 \
                       && dnf config-manager --set-enabled remi-modular >>"${OG_LOG:-/dev/null}" 2>&1; then
                        log_info '  remi-modular 已通过 config-manager 启用'
                    else
                        # config-manager 不可用或失败：直接改文件，等价于 --enabled 的效果
                        log_warn '  config-manager 不可用，改为直接修改 remi-modular.repo'
                        if sed -i.bak -E 's/^enabled[[:space:]]*=[[:space:]]*0/enabled=1/' \
                                /etc/yum.repos.d/remi-modular.repo 2>>"${OG_LOG:-/dev/null}"; then
                            log_info '  remi-modular 已通过改 .repo 启用'
                        else
                            log_warn '  启用 remi-modular 失败：模块流可能不可用'
                        fi
                    fi
                    if ! dnf repolist --enabled 2>/dev/null | grep -q '^remi-modular'; then
                        log_warn '  remi-modular 仍未出现在 repolist，模块流可能仍不可用'
                    else
                        # 新启用的仓库在缓存里没有模块元数据：不刷新的话
                        # dnf module list 只会列出旧的流（实测只有 8.1/8.2/8.3），
                        # 导致 enable php:remi-8.4 必然失败。
                        dnf --refresh makecache -y >>"${OG_LOG:-/dev/null}" 2>&1 || \
                            log_warn '  刷新 dnf 元数据失败，模块流可能不完整'
                    fi
                fi
                # 不要无条件 reset：reset 会把 php 模块恢复成 Rocky AppStream 的默认流，
                # 而 remi 的流只有在 remi-modular 元数据完整时才重新出现。实测在
                # Rocky 9.9 上，reset 之后 enable 会「成功」但 php-cli 仍不可见。
                # 只在当前已启用流不是目标流时才 reset。
                local _cur_stream
                _cur_stream=$(dnf -q module list --enabled php 2>/dev/null \
                    | awk '$1=="php" {print $2}' | head -n1)
                if [[ -n $_cur_stream && $_cur_stream != "remi-${ver}" ]]; then
                    run_nofail dnf module reset php -y \
                        || log_warn 'dnf module reset php 失败（可忽略，继续尝试 enable）'
                fi
                local _mod_out='' _mod_rc=0
                _mod_out=$(dnf module enable "php:remi-${ver}" -y 2>&1) || _mod_rc=$?
                printf '%s\n' "$_mod_out" >>"${OG_LOG:-/dev/null}"
                if (( _mod_rc != 0 )); then
                    # 以前这里把输出全丢进日志、只给一句泛化警告，用户和排查都拿不到
                    # 真实原因（实测 Rocky 9 上 enable 失败后，下一步报的是
                    # 「仓库中找不到核心包 php-cli」，完全看不到根因）。
                    log_warn "remi 暂无 php:remi-${ver} 模块流，将尝试使用仓库默认 PHP 版本"
                    local _first
                    _first=$(printf '%s\n' "$_mod_out" | grep -vE '^\s*$' | tail -n 3 | tr '\n' ' ')
                    [[ -n $_first ]] && log_warn "  dnf 返回：${_first}"
                fi
            fi ;;
    esac
}

# 改写 remi 源后做一次真实下载测速：分别看模块旁的 php 包和 safe 侧的第三方依赖
# （php-pecl-zip 依赖 remi-libzip，只在 remi-safe 里），都慢就说明这个镜像不适合用。
# 只读、只打日志：不换源、不改配置，避免在用户机器上做多余的自动决策。
# 把 remi 的 mirrorlist=http://cdn.remirepo.net/...$basearch/mirror
# 改写成 baseurl=<镜像>/enterprise/10/modular/$basearch
# 只改 mirrorlist 行，baseurl 行交给 mirror_rewrite_repo_file 处理。
_remi_mirrorlist_rewrite() {
    local f=$1 mir=${2:-} tmp line out rc=0
    [[ -f $f && -n $mir ]] || return 0
    grep -qE '^[[:space:]]*mirrorlist=.*remirepo\.net' "$f" 2>/dev/null || return 0
    tmp=$(mktemp) || return 1
    while IFS= read -r line; do
        case $line in
            mirrorlist=*remirepo.net*)
                # 取出 mirrorlist URL，换域名、去末尾 /mirror、改成 baseurl
                local url=${line#mirrorlist=}
                url=${url%/mirror}
                url=${url//http:\/\/cdn.remirepo.net/${mir%/}}
                url=${url//https:\/\/cdn.remirepo.net/${mir%/}}
                url=${url//http:\/\/rpms.remirepo.net/${mir%/}}
                url=${url//https:\/\/rpms.remirepo.net/${mir%/}}
                printf 'baseurl=%s\n' "$url" ;;
            *) printf '%s\n' "$line" ;;
        esac
    done <"$f" >"$tmp" || rc=1
    if (( rc == 0 )) && [[ -s $tmp ]]; then
        cat "$tmp" >"$f" 2>/dev/null || rc=1
    fi
    rm -f "$tmp"
    return $rc
}

# 检查本机是否满足 Remi 仓库 RPM 的硬依赖。
# 返回：0 = 满足（或无法判断，交给 dnf 去试）；1 = 明确不满足（写明缺什么）
#
# Remi 的 remi-release RPM 要求：
#   (redhat-release >= 9.8 or centos-stream-release >= 9)
#   epel-release = 9
#   system-release(releasever) = 9
# RHEL 衍生版提供的是自己的 xxx-release（openEuler-release 等），
# 这三项虚拟能力一个都给不出。
# 当前发行版是否具备跨分支安装 PHP 的能力（Remi / 发行版多分支）。
# openEuler 24.03 只有发行版 PHP 8.3，Remi 依赖无法满足：升级菜单不应再
# 提供 8.3 → 8.6 这种注定装不上的选项。
php_cross_branch_supported() {
    if [[ ${OS_FAMILY:-debian} != rhel ]]; then
        return 0
    fi
    if command -v rpm >/dev/null 2>&1 && rpm -q remi-release >/dev/null 2>&1; then
        return 0
    fi
    local miss=''
    if declare -F php_remi_missing_requires >/dev/null 2>&1; then
        miss=$(php_remi_missing_requires 2>/dev/null || printf '')
    fi
    [[ -n $miss ]] && return 1
    return 0
}

php_remi_missing_requires() {
    # 只对「非 RHEL 亲儿子」做判定：RHEL/Rocky/Alma/CentOS/Fedora 由 dnf 自己判断，
    # 它们的仓库体系本来就能满足或给出准确的冲突说明。
    local id=${OS_ID:-}
    id=${id,,}
    case $id in
        rhel|centos|rocky|almalinux|ol|oraclelinux|redhat|fedora) return 0 ;;
    esac
    command -v rpm >/dev/null 2>&1 || return 0

    # Remi 要求「发行版标识」这一项必须由 RHEL 系提供。
    # 关键判据：本机的 release 包叫什么。
    #   RHEL/Rocky/Alma → redhat-release 或 *-release 里含 rhel 系标识
    #   openEuler       → openEuler-release（给不出 redhat-release）
    local rel_pkgs='' miss=''
    rel_pkgs=$(rpm -qa --qf '%{NAME}\n' 2>/dev/null | grep -iE 'release$' || true)
    [[ -n $rel_pkgs ]] || return 0          # 判断不了就交给 dnf

    local has_rh=0 has_cs=0 has_epel=0
    printf '%s\n' "$rel_pkgs" | grep -qiE '^(redhat-release|rocky-release|almalinux-release|oraclelinux-release|centos-linux-release)' && has_rh=1
    printf '%s\n' "$rel_pkgs" | grep -qiE '^centos-stream-release' && has_cs=1
    printf '%s\n' "$rel_pkgs" | grep -qiE '^epel-release' && has_epel=1

    (( has_rh || has_cs )) && return 0
    # 走到这里说明是 RHEL 衍生版但没有任何 remi 认得的发行版标识
    miss='redhat-release 或 centos-stream-release'
    (( has_epel )) || miss="$miss, epel-release"
    printf '%s' "$miss"
    return 1
}

php_remi_speed_check() {
    local base=$1 ver=$2 arch el f t bps slow=0 checked=0
    base=${base%/}
    [[ -n $base ]] || return 0
    command -v curl >/dev/null 2>&1 || return 0
    # 复用 mirror_pick 已测过的结果会直接命中缓存，这里要的是「改源之后」的真实速度
    MIRROR_PROBE_CACHE=()
    arch=$(uname -m 2>/dev/null || printf 'x86_64')
    el=$(os_el_major 9)
    for f in "${base}/enterprise/${el}/php${ver/./}/${arch}/repodata/repomd.xml" \
             "${base}/enterprise/${el}/safe/${arch}/repodata/repomd.xml"; do
        if ! t=$(mirror_time_limited "$f" 2>/dev/null); then
            continue
        fi
        checked=$((checked + 1))
        bps=$(mirror_speed_bps "$t")
        if [[ $bps =~ ^[0-9]+$ ]] && (( bps > 0 && bps < MIRROR_WARN_SPEED )); then
            slow=$((slow + 1))
            log_warn "remi 源下载偏慢（约 $(awk -v s="$bps" 'BEGIN{printf "%.0f", s/1024}')KB/s）：$f"
        fi
    done
    (( checked == 0 )) && return 0
    if (( slow == checked )); then
        php_remi_slow_hint
    fi
    return 0
}

# 慢源的可操作建议：安装卡在 PHP 扩展下载时，用户需要的是「改哪里」，而不是「更慢」。
php_remi_slow_hint() {
    log_warn 'PHP 扩展与 remi-libzip 等依赖都要从 remi 源下载，当前所有候选都很慢。'
    log_warn '  建议：在 config/mirrors.conf 把 MIRROR_REMI_BASE_URLS 里更快的镜像排到最前，'
    log_warn '        或在 /etc/dnf/dnf.conf 设置 timeout=60 / minrate=100k / retries=5 让 dnf 更快换源。'
}

# Debian 上 /usr/sbin/phpenmod 需要 /usr/lib/php/php-helper（由 php-common 提供）。
# 之前卸载/中断可能留下“php-common 已登记安装但 helper 文件缺失”的半损坏状态，
# 后续 php8.4-igbinary 等 postinst 调 phpenmod 时就会报
#   .: cannot open /usr/lib/php/php-helper: No such file
# 这里在装 PHP 前做一次最小修复（只修 php-common，不动用户其他包）。
php_fix_php_common() {
    [[ ${OS_FAMILY:-debian} == debian ]] || return 0
    pkg_installed php-common 2>/dev/null && [[ -f /usr/lib/php/php-helper ]] && return 0
    log_warn '检测到 php-common 不完整（缺少 /usr/lib/php/php-helper）：先修复再装 PHP'
    [[ ${PKG_MGR:-} == apt ]] && apt_update_once
    if pkg_installed php-common 2>/dev/null; then
        _ws_run_capture env DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall php-common \
            || log_warn 'php-common 重装失败，继续尝试 dpkg 配置'
    else
        _ws_run_capture pkg_install_raw php-common || log_warn 'php-common 安装失败'
    fi
    if [[ ! -f /usr/lib/php/php-helper ]]; then
        _ws_run_capture env DEBIAN_FRONTEND=noninteractive dpkg --configure -a \
            || log_warn 'dpkg --configure -a 未完全成功（可稍后手工处理）'
    fi
    [[ -f /usr/lib/php/php-helper ]] && log_info 'php-common 修复完成' \
        || log_warn 'php-common 仍缺失 php-helper；PHP 扩展 postinst 可能继续失败'
    return 0
}

# 缓存 / 扩展属于“增强项”：核心 PHP（cli/fpm/common/mysql）装好后，即使某个
# 扩展 postinst 失败，也不该把整个 LNMP 安装中止；这里改为告警并让重跑补齐。
php_install_soft() {
    local -a pkgs=("$@")
    ((${#pkgs[@]})) || return 0
    [[ ${DRY_RUN:-0} -eq 1 ]] && { log_info "[dry-run] 将安装 PHP 缓存/扩展：${pkgs[*]}"; return 0; }
    [[ ${PKG_MGR:-} == apt ]] && apt_update_once
    local rc=0 n
    OG_LIVE_KIND=pkgs
    _ws_apt_prepare "${pkgs[@]}"
    n=${OG_LIVE_TOTAL:-0}
    (( n > 0 )) || n=${#pkgs[@]}
    OG_LIVE_LABEL="安装 $n 个 PHP 扩展包"
    _ws_run_capture pkg_install_raw "${pkgs[@]}" || rc=$?
    if (( rc != 0 )); then
        log_warn "PHP 缓存/扩展安装失败（退出码 $rc）：${pkgs[*]}"
        ws_show_cmd_tail
        log_warn '核心 PHP 已可用；修好上面的报错后重跑 install 会自动补齐扩展'
        return 1
    fi
    return 0
}

php_install() {
    local requested=${1:-} cache_list=${2:-} ext_list=${3:-}
    local ver pin=0 exact=0 policy=${PHP_VERSION_POLICY:-branch}
    ver=$(version_branch "$requested")
    if [[ $policy == pin ]]; then
        pin_is_full_version "$requested" \
            || die "PHP pin 策略需要完整补丁版本号（如 8.4.14），当前：${requested:-空}"
        pin=1
        exact=1
    elif pin_is_full_version "$requested"; then
        exact=1
        log_info "PHP ${requested} 按精确版本安装（未设置 PHP_VERSION_POLICY=pin，不写持久锁定）"
    fi
    progress_step "组件：PHP ${ver}（FPM + 缓存 + 扩展）"
    # dry-run 不碰仓库与公钥：跳过 php_repo_setup（它会下载 gpg 公钥，
    # 预演时文件根本不存在，必然报「dearmor 失败」）。
    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[dry-run] 将配置 PHP $ver 软件源并安装 FPM"
        log_info "[dry-run] 缓存=${cache_list:-无} 扩展=${ext_list:-无}；跳过 php-fpm -t 与服务重启"
        return 0
    fi
    local key="php-${ver}" core_ok=0
    # 接管场景：第三方源不可用（如 openEuler 上的 Remi）。
    # 本机已有 PHP-FPM → 直接接管，不装包；
    # 本机没有但发行版仓库有 → 先从发行版仓库装（PHP_DISTRO_FALLBACK）。
    if [[ ${PHP_REMI_ABORT:-0} == 1 ]] && php_fpm_present_any; then
        core_ok=1
        # 接管的是「本机已有的 FPM」，它的版本不一定等于本次请求的版本。
        # 必须说清楚，否则用户以为装了 8.4，实际跑的是 8.3。
        local _have_ver
        _have_ver=$(php_distro_version 2>/dev/null || printf '')
        if [[ -n $_have_ver ]]; then
            PHP_INSTALLED_BRANCH=${_have_ver%.*}
            export PHP_INSTALLED_BRANCH
            state_set php-installed-branch "${_have_ver%.*}"
            if [[ ${_have_ver%.*} != "$ver" ]]; then
                log_warn "接管本机已有的 PHP-FPM：PHP ${_have_ver}（本次请求 ${ver}，不安装新版本）"
                log_warn "  站点会按 ${_have_ver%.*} 配置；需要 ${ver} 请换用受支持的发行版"
            else
                log_info "接管本机已有的 PHP-FPM（PHP ${_have_ver}，版本匹配）"
            fi
        else
            log_info "接管本机已有的 PHP-FPM（不安装任何 PHP 包）"
        fi
    fi
    if (( core_ok == 0 )) && php_fpm_present "$ver" && state_has "$key"; then
        core_ok=1
        if (( pin || exact )); then
            local _curpkg _curup
            _curpkg=$(pin_installed_pkg_version "php${ver}-fpm" 2>/dev/null || printf '')
            _curup=$(pin_pkg_upstream "$_curpkg" 2>/dev/null || printf '')
            if [[ -z $_curup || $_curup != "$requested" ]]; then
                core_ok=0
                log_warn "PHP ${ver} 当前核心包 ${_curpkg:-未知} 与锁定版本 $requested 不一致，将重装核心包"
            fi
        fi
    fi
    if (( pin == 0 )) && state_has version-php-policy; then
        pin_release_pkg php || log_warn 'PHP 旧版本锁定释放失败，请检查 apt preferences / dnf versionlock'
    fi
    if (( core_ok )); then
        log_info "PHP ${ver} FPM 已安装且状态标记存在 → 跳过核心安装"
        # 已装环境重跑：仍要补齐本次请求的缓存 / 扩展（尤其是后来加了 redis / zip），
        # 否则「已装 → 整段跳过」会让扩展永远装不上。
        local c e pkg oldpkgs merged=() x
        local -a addpkgs=() cache_items=() ext_items=()
        php_fix_php_common
        IFS=',' read -r -a cache_items <<< "$cache_list"
        IFS=',' read -r -a ext_items <<< "$ext_list"
        for c in ${cache_items[@]+"${cache_items[@]}"}; do
            c=$(printf '%s' "$c" | tr -d '[:space:]'); [[ -n $c ]] || continue
            pkg=$(php_cache_pkg "$ver" "$c") || pkg=''
            [[ -n $pkg ]] || continue
            pkg_installed "$pkg" && continue
            pkg_available "$pkg" && addpkgs+=("$pkg") || log_warn "仓库无 $pkg，跳过缓存组件 $c"
        done
        for e in ${ext_items[@]+"${ext_items[@]}"}; do
            e=$(printf '%s' "$e" | tr -d '[:space:]'); [[ -n $e ]] || continue
            pkg=$(php_ext_pkg "$ver" "$e") || pkg=''
            [[ -n $pkg ]] || continue
            pkg_installed "$pkg" && continue
            pkg_available "$pkg" && addpkgs+=("$pkg") || log_warn "仓库无 $pkg，跳过扩展 $e"
        done
        if ((${#addpkgs[@]})); then
            log_info "补齐 PHP ${ver} 缓存 / 扩展：${addpkgs[*]}"
            php_install_soft "${addpkgs[@]}" || true
            oldpkgs=$(state_get "php-${ver}-pkgs" 2>/dev/null || printf '')
            for x in $oldpkgs "${addpkgs[@]}"; do
                list_contains "${merged[*]-}" "$x" || merged+=("$x")
            done
            state_set "php-${ver}-pkgs" "${merged[*]}"
        else
            log_info "PHP ${ver} 的本次缓存 / 扩展均已安装"
        fi
    else
        php_repo_setup "$ver"
        # 跨分支升级要求精确目标：Remi 不可用且本机已有版本与请求不符时，
        # 绝不能继续安装/写状态，否则会把站点切成一个根本没装上的分支。
        if [[ ${PHP_REMI_ABORT:-0} == 1 && ${PHP_STRICT_TARGET:-0} == 1 ]]; then
            local _strict_ver
            _strict_ver=$(php_distro_version 2>/dev/null || printf '')
            if [[ -n $_strict_ver && ${_strict_ver%.*} != "$ver" ]]; then
                log_error "无法安装 PHP ${ver}：本机发行版只有 PHP ${_strict_ver}，且 Remi 源不可用"
                log_error "  跨分支升级已中止；PHP 站点保持原版本，状态未改动"
                return 1
            fi
        fi
        # php_repo_setup 会新增/改写 remi 或 sury 源，并可能 enable 模块流：
        # 必须让可用包索引重建，否则「刚配好的源里的包」在旧索引里查不到。
        # 这与 apt 侧 apt_update_once force 的理由完全相同（线上踩过）。
        if [[ ${OS_FAMILY:-debian} != debian ]] && declare -F dnf_avail_cache_init >/dev/null 2>&1; then
            dnf_avail_cache_init force || log_warn '  可用包索引刷新失败，可能影响包可见性判断'
        fi
        php_fix_php_common
        local mandatory=() p
        local -a core_pkgs=() extra_pkgs=()
        case ${OS_FAMILY:-debian} in
            debian) mandatory=("php${ver}-cli" "php${ver}-fpm" "php${ver}-common" "php${ver}-mysql") ;;
            *)      mandatory=(php-cli php-fpm php-common php-mysqlnd) ;;
        esac
        # RHEL 系：核心包缺失时先自己补救一次，再决定是否中止。
        # 补救 = 显式启用 remi 的 modular（模块流定义）与 php 专属仓库并刷新缓存。
        # 这两处默认可能是 enabled=0，仓库没开时整组核心包都「找不到」，
        # 而报错只会说「找不到 php-cli」，看不出是仓库没启用。
        _php_core_any_missing=0
        if [[ ${OS_FAMILY:-debian} != debian ]]; then
            for _p in "${mandatory[@]}"; do
                # 已安装的包不算「缺失」，不该为此去启用 / 改写系统仓库
                pkg_installed "$_p" 2>/dev/null && continue
                pkg_available "$_p" || { _php_core_any_missing=1; break; }
            done
        fi
        if (( _php_core_any_missing )); then
            log_warn "PHP ${ver} 核心包暂不可见：尝试启用 remi 仓库后重试"
            local _repo _enabled_any=0
            # RHEL 9 上 remi 没有 remi-php84.repo（那是 RHEL 8 的形态）：
            # php84 的包由 remi-modular 里的 php:remi-8.4 模块流提供。
            # 列出不存在的仓库只会让「没有可启用的 remi 仓库」变成噪音。
            for _repo in remi-modular remi-safe remi; do
                [[ -f "/etc/yum.repos.d/${_repo}.repo" ]] || continue
                dnf repolist --enabled 2>/dev/null | grep -q "^${_repo}" && continue
                if command -v dnf >/dev/null 2>&1 \
                   && dnf config-manager --set-enabled "$_repo" >>"${OG_LOG:-/dev/null}" 2>&1; then
                    _enabled_any=1
                else
                    # config-manager 不可用（缺 dnf-plugins-core）时直接改文件
                    sed -i.bak -E 's/^enabled[[:space:]]*=[[:space:]]*0/enabled=1/' \
                        "/etc/yum.repos.d/${_repo}.repo" 2>>"${OG_LOG:-/dev/null}" && _enabled_any=1
                fi
                log_info "  尝试启用仓库：${_repo}"
            done
            # 关键一步：**先强制刷新元数据**。刚启用的仓库在 dnf 缓存里还没有
            # 模块元数据，此时 dnf module list 只能看到缓存里旧的流列表
            # （实测：上游有 remi-8.0..8.12，但缓存里只有 8.1/8.2/8.3，
            # 于是 enable php:remi-8.4 永远失败）。--refresh 会重新拉取。
            dnf --refresh makecache -y >>"${OG_LOG:-/dev/null}" 2>&1 || \
                dnf makecache -y >>"${OG_LOG:-/dev/null}" 2>&1 || true
            # pkg_available 走的是独立快照（dnf_avail_cache_init 建后不重建）：
            # 刚启用的 remi 仓库里的包在旧快照里不可见，自救会白做，必须强制重建。
            if declare -F dnf_avail_cache_init >/dev/null 2>&1; then
                dnf_avail_cache_init force >/dev/null 2>&1 || true
            fi
            # 模块化包（版本带 .module_php.X.Y）必须 enable 模块流才可见
            if ! dnf module list --enabled php 2>/dev/null | grep -q "remi-${ver}"; then
                dnf module reset php -y >>"${OG_LOG:-/dev/null}" 2>&1 || true
                if ! dnf module enable "php:remi-${ver}" -y >>"${OG_LOG:-/dev/null}" 2>&1; then
                    log_warn "  再次启用 php:remi-${ver} 模块流失败"
                fi
                dnf --refresh makecache -y >>"${OG_LOG:-/dev/null}" 2>&1 || true
            fi
            (( _enabled_any )) || log_warn '  没有可启用的 remi 仓库'
        fi
        for p in "${mandatory[@]}"; do
            # 先看「是否已安装」再问「仓库里有没有」——两者是不同的判断。
            # 实测：PHP 8.4 已经装好并可用，但 remi 元数据一时查不到 php-cli，
            # 于是脚本在「重装 / 复跑」场景下把已装好的 PHP 判成不可用并中止。
            # 已安装的包不需要再走仓库查询。
            if pkg_installed "$p" 2>/dev/null; then
                core_pkgs+=("$p")
                continue
            fi
            if ! pkg_available "$p"; then
                # 给出可执行的排查动作，而不只是一句「找不到包」：
                # RHEL 系的 php-cli 依赖 remi 模块流，模块没启用时整组核心包都不可见。
                log_error "仓库中找不到核心包 ${p}：请确认 PHP ${ver} 在当前发行版可用（--list-versions 查看推荐版本）"
                log_error "  排查：dnf module list php（确认 remi-${ver} 是否已启用；rocky 9 上模块流由 remi 提供）"
                log_error "  再查：dnf repolist --enabled | grep remi（remi-modular 与 remi-php${ver/./} 需为启用状态）"
                log_error "  也可用 --list-versions 查看当前发行版推荐版本，或改用发行版自带 PHP 分支"
                # 把当时的真实状态打出来，省得再猜一轮：
                log_error "  --- 当前状态 ---"
                local _st
                _st=$(dnf repolist --enabled 2>&1 | grep -i remi | head -n5) || true
                log_error "  已启用 remi 仓库：${_st:-（无）}"
                # 把可用的流名字单独列出来：若目标版本不在其中，用户一眼就知道
                # 是「缓存/元数据没有该流」而不是「包名拼错了」。
                local _streams
                _streams=$(dnf -q module list php 2>/dev/null \
                    | awk '$1=="php" && $2 ~ /^[0-9]/ {print $2}' | sort -uV | tr '\n' ' ')
                log_error "  可用 php 流：${_streams:-（读不到）}"
                if [[ -n $_streams && " $_streams " != *" ${ver} "* && " $_streams " != *"remi-${ver} "* ]]; then
                    log_error "  → 其中没有 ${ver}。多为 dnf 元数据过期：执行"
                    log_error "     dnf clean all && dnf makecache"
                    log_error "     若仍没有，说明该 remi 仓库未同步 ${ver}，可用 --php-version 选一个已列出的版本"
                fi
                die "PHP ${ver} 安装中止"
            fi
            core_pkgs+=("$p")
        done

        local c e pkg
        local IFS=','
        for c in $cache_list; do
            c=$(printf '%s' "$c" | tr -d '[:space:]'); [[ -z $c ]] && continue
            pkg=$(php_cache_pkg "$ver" "$c")
            if [[ -z $pkg ]]; then
                # php_cache_pkg 返回空有两种原因：真的不认识这个名字，或认识的
                # 但候选包全部不在仓库里。后者在 Rocky 10 + remi 上很常见
                # （php-pecl-apcu6/5/ 都还没有 el10 构建），报「未知」会误导人
                # 去查名字是否拼错。
                case $c in
                    apcu|redis|memcached)
                        log_warn "仓库暂无 ${c} 的 PECL 包（php-pecl-${c}6/5/ 均不可用），跳过缓存组件 ${c}"
                        log_warn "  稍后可用：sudo dnf install php-pecl-${c}（等 remi 为 el$(os_el_major "${OS_MAJOR:-9}") 提供构建）" ;;
                    *)
                        log_warn "未知缓存组件：$c（跳过）" ;;
                esac
                continue
            fi
            if pkg_installed "$pkg" 2>/dev/null; then
                log_debug "缓存组件 $c 已安装：$pkg"
            elif pkg_available "$pkg"; then
                extra_pkgs+=("$pkg")
            else
                log_warn "仓库无 $pkg，跳过缓存组件 $c（可稍后用 pecl 安装）"
            fi
        done
        for e in $ext_list; do
            e=$(printf '%s' "$e" | tr -d '[:space:]'); [[ -z $e ]] && continue
            pkg=$(php_ext_pkg "$ver" "$e")
            [[ -z $pkg ]] && continue
            if pkg_installed "$pkg" 2>/dev/null; then
                log_debug "扩展 $e 已安装：$pkg"
            elif pkg_available "$pkg"; then
                extra_pkgs+=("$pkg")
            else
                log_warn "仓库无 $pkg，跳过扩展 $e"
            fi
        done
        # 必须恢复 IFS：local IFS=',' 会一路传给被调用函数，
        # 1) log_info "执行: $*" 会把 systemctl 参数用逗号拼起来；
        # 2) state_set "php-<ver>-pkgs" "${uniq[*]}" 会被写成逗号分隔，
        #    卸载时整串当成一个包名 → 「软件包未安装，跳过」。线上真实踩过。
        IFS=$' \t\n'
        # 发行版兜底：Remi 不可用、本机也没有 PHP 时，用发行版仓库装。
        # 包名不带版本号（php-fpm 而非 php8.4-fpm），版本由仓库决定。
        if [[ ${PHP_DISTRO_FALLBACK:-0} == 1 ]]; then
            log_info "发行版兜底：从 $OS_ID 仓库安装 php-fpm（版本由仓库决定）"
            local -a _distro_pkgs=(php-fpm php-cli)
            pkg_available php-common && _distro_pkgs+=(php-common)
            pkg_available php-mysqlnd && _distro_pkgs+=(php-mysqlnd)
            pkg_available php-opcache && _distro_pkgs+=(php-opcache)
            # 扩展按需装，装不上只告警。
            # 必须先把逗号分隔的列表拆成数组：ext_list 形如 "curl,mbstring,gd,..."，
            # 直接 `for _e in $ext_list` 在 IFS 为逗号时只会循环一次，整串被当成
            # 一个包名 php-curl,mbstring,gd,... 去查，必然全部"不可用"。
            #（实测 openEuler 上就是这样跳过了所有扩展，日志把那串原样打印出来。）
            local _e _ep
            local -a _ext_items=()
            IFS=',' read -r -a _ext_items <<<"$ext_list"
            for _e in "${_ext_items[@]}"; do
                _e=$(printf '%s' "$_e" | tr -d '[:space:]'); [[ -n $_e ]] || continue
                # 走统一的映射，不要直接拼 php-<ext>：
                #   - 内置扩展（json/fileinfo/openssl/ctype/session/... ）没有独立包，
                #     拼出来必然「仓库无」，是纯误报
                #   - mysql → php-mysqlnd、zip → php-pecl-zip、redis → php-pecl-redis 等别名
                #     （openEuler 的 php-zip 叫 php-pecl-zip，拼 php-zip 会漏装）
                _ep=$(php_ext_pkg "$ver" "$_e" 2>/dev/null) || _ep=''
                if [[ -z $_ep ]]; then
                    log_debug "扩展 $_e 已内置或无需独立包，跳过"
                    continue
                fi
                if pkg_installed "$_ep" 2>/dev/null; then
                    log_debug "扩展 $_e 已安装：$_ep"
                elif pkg_available "$_ep"; then
                    _distro_pkgs+=("$_ep")
                else
                    log_warn "发行版仓库无 $_ep，跳过扩展 $_e"
                fi
            done
            pkg_install "${_distro_pkgs[@]}" || die "发行版 php-fpm 安装失败（$OS_ID）"
            php_fpm_present_any || die "安装后仍未找到 PHP-FPM 配置（php-fpm.conf）"
            local _dv _dvshort
            _dv=$(php_distro_version 2>/dev/null || printf '')
            # 取主.次（8.3.37 → 8.3）：后续所有配置路径、pool 名、服务名
            # 都按这个走，不能继续用请求的 $ver。
            _dvshort=${_dv%.*}
            if [[ -n $_dv ]]; then
                log_info "已安装发行版 PHP ${_dv}（开头的「PHP ${ver}」是请求版本，实际以这里为准）"
            fi
            if [[ -n $_dvshort && $_dvshort != "$ver" ]]; then
                log_warn "本次请求 PHP ${ver}，$OS_ID 仓库提供的是 PHP ${_dvshort}；已按实际版本配置"
                # 让后续配置段、状态键、pool 路径全部改用实际版本
                ver=$_dvshort
                key="php-${ver}"
            fi
            state_set "$key" "${_dv:-$ver}"
            # 把实际版本写到全局：php_install 的 ver 是 local，函数返回后调用方
            # 看不到，会继续用清单里的请求版本（8.4）去生成站点配置 ——
            # fastcgi_pass 指向不存在的 php8.4-fpm socket，访问直接 502。
            PHP_INSTALLED_BRANCH=$ver
            export PHP_INSTALLED_BRANCH
            # 同时落盘：重跑时清单/报告要用它显示实际版本，
            # 否则会按请求版本（如 8.5）显示，和真实跑的 8.3 对不上。
            state_set php-installed-branch "$ver"
            PHP_DISTRO_MODE=1
            _skip_core_install=1
        fi
        if [[ ${_skip_core_install:-0} != 1 ]]; then
        # 核心包先装：cli/fpm/common/mysql 是 PHP 能启动的最低要求。
        log_info "将安装 ${#core_pkgs[@]} 个 PHP 核心包：${core_pkgs[*]}"
        if (( pin || exact )); then
            local -a pin_specs=()
            local fp
            for p in "${core_pkgs[@]}"; do
                fp=$(pin_resolve_pkg "$p" "$requested" 2>/dev/null || true)
                [[ -n $fp ]] || die "仓库没有 $p $requested 的精确版本；可用版本：$(pin_available_text "$p")"
                pin_install_pkg "$p" "$fp" || die "PHP 核心包精确安装失败：$p=$fp"
                pin_specs+=("$p=$fp")
            done
            if (( pin )); then
                pin_apply_pkgs php "${pin_specs[@]}" || die 'PHP 核心包版本锁定失败'
            fi
        else
            pkg_install "${core_pkgs[@]}"
        fi
        if ! php_fpm_present "$ver"; then
            # 包可能已经装上，但 /etc/php-fpm.conf 被误删：dnf install 不会修复，
            # 重装一次 php-fpm 把 %config 文件补回来。
            php_fpm_repair "$ver" || true
        fi
        php_fpm_present "$ver" || die "安装核心包后仍未找到 PHP ${ver} FPM 配置目录（已尝试重装 php-fpm，请检查 $OG_LOG）"
        state_set "$key" "$ver"
        fi   # _skip_core_install

        # 缓存/扩展单独一批：失败只告警，不让核心 PHP 和已装 Nginx 一起中止。
        local -a uniq=() x
        for x in ${extra_pkgs[@]+"${extra_pkgs[@]}"}; do list_contains "${uniq[*]-}" "$x" || uniq+=("$x"); done
        if ((${#uniq[@]})); then
            log_info "将安装 ${#uniq[@]} 个 PHP 缓存/扩展包：${uniq[*]}"
            php_install_soft "${uniq[@]}" || true
        fi
        # 记下实际装上的包：核心 + 成功配置的扩展；卸载时按这份清单精确反装
        local -a installed=()
        for x in ${core_pkgs[@]+"${core_pkgs[@]}"} ${uniq[@]+"${uniq[@]}"}; do
            if pkg_installed "$x"; then
                list_contains "${installed[*]-}" "$x" || installed+=("$x")
            fi
        done
        state_set "php-${ver}-pkgs" "${installed[*]}"
    fi

    local mark=${#OG_CHANGED_DST[@]}
    php_configure "$ver" "$cache_list"
    local unit
    if ! php_fpm_validate "$ver"; then
        rollback_since "$mark"
        log_error 'PHP 配置校验失败：已回滚本次写入，旧 FPM 进程保持运行'
        return 1
    fi
    unit=$(php_fpm_unit "$ver")
    # 校验通过后优先 reload：安装/重跑不应打断同版本所有 PHP 站点。
    if ! service_ctl enable-reload "$unit"; then
        log_error "PHP-FPM reload/启动失败：$unit"
        rollback_since "$mark"
        log_warn '已回滚本次写入的 PHP 配置，尝试用旧配置重新启动服务'
        service_start_soft "$unit" \
            || log_error "用旧配置启动 $unit 仍失败；请立即检查 php-fpm 与端口/日志"
        return 1
    fi
    # RHEL 系用 alternatives 管理 php 命令指向哪个版本：装上 php85-* 不会让
    # `php` 自动切到 8.5，仍是之前那个（实测装 8.5 后 `php -v` 还是 8.6）。
    # 用户选了哪个版本，命令行就该是哪个版本，否则 composer / 脚本会拿到别的 PHP。
    php_cli_select "$ver"
    if command -v php >/dev/null 2>&1; then
        log_info "PHP CLI：$(php -v 2>/dev/null | head -n1)"
    fi
    log_info "PHP-FPM 服务 $unit 已启动并设为开机自启"
}

# 让 `php` / `phpize` 等命令指向指定版本（RHEL 系 alternatives）。
# Debian 系用 update-alternatives，路径规律不同，独立处理。
php_cli_select() {
    local ver=${1:-} branch='' cur='' target=''
    [[ -n $ver ]] || return 0
    branch=$(version_branch "$ver")
    # 只有存在该版本的服务端二进制时才切换，避免把 php 指到不存在的路径
    case ${OS_FAMILY:-debian} in
        debian)
            command -v update-alternatives >/dev/null 2>&1 || return 0
            target="/usr/bin/php${branch}"
            [[ -x $target ]] || return 0
            update-alternatives --set php "$target" >>"${OG_LOG:-/dev/null}" 2>&1 \
                || log_debug "update-alternatives --set php 失败（可能尚未注册该版本）"
            return 0 ;;
    esac
    command -v alternatives >/dev/null 2>&1 || return 0
    # remi 把 cli 装成 /usr/bin/php{branch}，alternatives 名字是 php
    target="/usr/bin/php${branch}"
    [[ -x $target ]] || target=$(command -v "php${branch}" 2>/dev/null || printf '')
    [[ -n $target && -x $target ]] || {
        log_debug "未找到 /usr/bin/php${branch}，跳过 alternatives 切换"
        return 0
    }
    cur=$(readlink -f "$(command -v php 2>/dev/null || printf '')" 2>/dev/null || printf '')
    if [[ -n $cur && $cur == "$target" ]]; then
        return 0
    fi
    # --set 要求该路径已在 alternatives 候选里；不在时才注册（--install 需要优先级）
    if alternatives --set php "$target" >>"${OG_LOG:-/dev/null}" 2>&1; then
        log_info "php 命令已切换到 ${ver}（${target}）"
    else
        alternatives --install /usr/bin/php php "$target" 80 \
            >>"${OG_LOG:-/dev/null}" 2>&1 \
            && alternatives --set php "$target" >>"${OG_LOG:-/dev/null}" 2>&1 \
            && log_info "php 命令已注册并切换到 ${ver}（${target}）" \
            || log_warn "php 命令未能切换到 ${ver}：可手工执行 alternatives --config php"
    fi
    return 0
}

php_configure() {
    local ver=$1 cache_list=${2:-} tmp cdir pdir
    cdir=$(php_conf_dir "$ver")
    pdir=$(php_pool_dir "$ver")
    mkdir -p "$cdir" "$pdir" /var/log/php-fpm 2>/dev/null || true
    # php-fpm 以 RUN_USER 身份写慢日志：目录是 root 755 时会 permission denied，
    # 表现为「站点能跑但慢日志永远为空」。只调属主，不动内容。
    [[ -d /var/log/php-fpm ]] && chown -R "$RUN_USER:$RUN_GROUP" /var/log/php-fpm 2>/dev/null || true

    tmp=$(mktemp)
    local tz=${PHP_DATE_TIMEZONE:-} tz_line
    # 默认不写时区，沿用系统 php.ini / 系统时区；显式配置时才固定。
    if [[ -n $tz ]]; then
        tz_line="date.timezone = $tz"
    else
        tz_line='; date.timezone 未固定：沿用系统 php.ini / 系统时区'
    fi
    render_tpl "$OG_TPL_DIR/php-overrides.ini.tpl" "$tmp" \
        "PHP_MEMORY_LIMIT=${PHP_MEMORY_LIMIT:-256M}" \
        "PHP_UPLOAD_MAX_FILESIZE=${PHP_UPLOAD_MAX_FILESIZE:-64M}" \
        "PHP_POST_MAX_SIZE=${PHP_POST_MAX_SIZE:-${PHP_UPLOAD_MAX_FILESIZE:-64M}}" \
        "PHP_DATE_TIMEZONE_LINE=$tz_line"
    # 注意：post_max_size 必须大于 upload_max_filesize、且 ≤ CLIENT_MAX_BODY_SIZE，
    # 三层阈值的关系在 config/versions.conf 里维护（默认 64M / 72M / 72m），
    # 调大上传限制时三处要一起改，否则大文件会在某一层被 413 或静默截断。
    local rc=0
    safe_install "$tmp" "$cdir/99-oneghost.ini" 0644 || rc=$?
    rm -f "$tmp"
    # skipped = 目标是用户自定义文件、按约定不覆盖（safe_install 返回 3）。
    # 这是**正常的保护行为**，不是失败：直接把用户文件当错误上报，
    # 会让用户看到 [FAIL] 却什么都做错不了（实测 Rocky 10 上整轮安装末尾挂一条）。
    # 只有 rc 为其它非 0 才是真失败。
    if [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
        log_warn "保留用户自定义的 ${cdir}/99-oneghost.ini（未覆盖；参考模板见同目录 .oneghost.dist）"
    elif (( rc != 0 )); then
        log_error "PHP 托管配置写入失败：$cdir/99-oneghost.ini（rc=$rc）"
        return 1
    fi

    if list_contains "${cache_list//,/ }" opcache; then
        tmp=$(mktemp)
        render_tpl "$OG_TPL_DIR/php-opcache.ini.tpl" "$tmp" \
            "PHP_OPCACHE_MEMORY=${PHP_OPCACHE_MEMORY:-128}"
        rc=0
        # 文件名必须按 99- 前缀排序：RHEL/remi 自带的 10-opcache.ini 定义了
        # memory_consumption=128 / interned_strings_buffer=8 / max_accelerated_files=4000，
        # 以前叫 10-oneghost-opcache.ini 时按字母序先加载，调优参数全部被发行版
        # 默认覆盖（99-oneghost.ini 不含 opcache 项，救不回来）。
        safe_install "$tmp" "$cdir/99-oneghost-opcache.ini" 0644 || rc=$?
        rm -f "$tmp"
        if [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
            log_warn "保留用户自定义的 ${cdir}/99-oneghost-opcache.ini（未覆盖）"
        elif (( rc != 0 )); then
            log_error "PHP opcache 配置写入失败：$cdir/10-oneghost-opcache.ini（rc=$rc）"
            return 1
        fi
    else
        log_debug '未启用 opcache，跳过 opcache 调优片段'
    fi

    # 用户自定义 ini：只在不存在时生成说明文件，之后完全交给用户。
    # zz- 前缀保证排在 99-oneghost.ini 之后加载，用户写的值能覆盖脚本默认值。
    local custom="$cdir/zz-oneghost-custom.ini"
    if [[ ! -e $custom && ! -L $custom ]]; then
        safe_install "$OG_TPL_DIR/php-custom.ini.tpl" "$custom" 0644
        log_info "PHP 自定义配置：$custom（按需填写，重跑不会覆盖）"
    else
        log_debug "保留已有 PHP 自定义配置：$custom"
    fi
    # 不动发行版自带的 www.conf；站点使用独立 pool（见 vhost.sh）
}
