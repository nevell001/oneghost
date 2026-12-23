#!/usr/bin/env bash
# ===========================================================================
# upgrade.sh —— 已部署组件的「同分支补丁升级」（半年 / 一年后重跑用）
# ---------------------------------------------------------------------------
# 原则：
#  1) 只升级本脚本安装 / 托管、且本机确实存在的组件，不安装缺失组件；
#  2) 默认只做「同一分支内的补丁升级」（Nginx 1.30.x、PHP 8.4.x、MariaDB 12.3.x、
#     MySQL 8.4.x、Node 24.x、JDK 21.x、Maven 3.9.x、Redis 源码 8.x / 7.x）；
#     跨 minor / 大版本（如 PHP 8.4→8.5、Maven 3.9→3.10）必须显式改配置或命令行；
#     数据库跨大版本走 db-upgrade，upgrade 不会擅自做；
#  3) 默认先打印计划；`-y` 直接执行；`--dry-run` 只打印、零写入；
#  4) 数据库 / 缓存升级前提示先备份；升级只走发行版包管理或源码重编译，
#     不重置密码、不改写配置、不动数据目录。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 升级模块只能在 bash 下加载。' >&2
    exit 1
fi

UP_ACTIONS=()      # id|current|target|说明
UP_ROWS=()         # 展示行

_up_vgt() {
    local a=${1:-} b=${2:-}
    [[ -n $a && -n $b && $a != "$b" ]] || return 1
    [[ $(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n1) == "$a" ]]
}

# 去掉 apt epoch / 发行版后缀，只留上游版本号：6:7.2.11-1~deb13 => 7.2.11
_up_clean_ver() {
    printf '%s' "${1:-}" | sed -E 's/^[0-9]+://; s/[-+~].*$//'
}

_up_has_state() {
    compgen -G "${STATE_DIR:-}/state/$1" >/dev/null 2>&1
}

# 包管理器里的候选版本；拿不到输出空
_up_pkg_candidate() {
    local pkg=${1:-} out=''
    [[ -n $pkg ]] || return 1
    case ${PKG_MGR:-} in
        apt) out=$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2; exit}') ;;
        dnf|yum)
            out=$("${PKG_MGR:-}" -q list --available "$pkg" 2>/dev/null \
                | awk 'NF >= 3 {print $2; exit}') ;;
    esac
    [[ -n $out && $out != '(none)' ]] || return 1
    _up_clean_ver "$out"
}

_up_pkg_upgrade() {
    (($#)) || return 0
    [[ -n ${1:-} ]] || return 0
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将升级软件包：$*"
        return 0
    fi
    export DEBIAN_FRONTEND=noninteractive
    case ${PKG_MGR:-} in
        apt) run apt-get install -y --only-upgrade "$@" ;;
        dnf|yum) run "${PKG_MGR:-}" -y upgrade "$@" ;;
        *) log_warn "不支持的包管理器：${PKG_MGR:-未知}"; return 1 ;;
    esac
}

_up_restart_unit() {
    local unit=${1:-}
    [[ -n $unit ]] || return 0
    if declare -F service_ctl >/dev/null 2>&1; then
        service_ctl restart "$unit" 2>/dev/null || service_start_soft "$unit" || true
    fi
}

# 补丁升级装完包后：重启 → 等就绪 → 验证登录 → 回读实际版本 → MariaDB 系统表兜底。
_up_db_after_upgrade() {
    local type=$1 target=$2 unit=$3 pass='' cur='' cur_branch='' tgt_branch=''
    _up_restart_unit "$unit"

    if ! declare -F db_wait_ready >/dev/null 2>&1; then
        return 0
    fi
    if ! { db_wait_ready 60 || db_wait_ready 60; }; then
        log_error "数据库在 120 秒内未能连接：${unit:-未知服务}"
        declare -F db_show_start_failure >/dev/null 2>&1 && db_show_start_failure "$unit"
        return 1
    fi

    if declare -F db_cred_password >/dev/null 2>&1; then
        pass=$(db_cred_password 2>/dev/null || printf '')
    fi
    if [[ -n $pass ]]; then
        if ! db_root_login_ok "$pass"; then
            log_error '数据库已启动，但凭据文件中的 root 密码无法登录'
            log_error '  升级包已安装；先排查认证插件 / root@127.0.0.1，再执行 db-passwd'
            return 1
        fi
    elif ! db_root_socket_ok; then
        log_error '数据库已启动，但 socket 免密登录失败：请检查 socket 路径与 root 认证方式'
        return 1
    fi

    cur=$(db_server_binary_version "$type" 2>/dev/null || printf '')
    if [[ -n $cur && -n $target ]]; then
        cur_branch=$(version_branch "$cur" 2>/dev/null || printf '')
        tgt_branch=$(version_branch "$target" 2>/dev/null || printf '')
        if [[ -n $cur_branch && -n $tgt_branch && $cur_branch != "$tgt_branch" ]]; then
            log_error "数据库实际分支 ${cur_branch} 与目标 ${tgt_branch} 不一致"
            return 1
        fi
        if _up_vgt "$target" "$cur"; then
            log_error "数据库包升级后版本仍为 ${cur}，未达到目标 ${target}"
            return 1
        fi
    fi

    if declare -F db_upgrade_system_tables >/dev/null 2>&1; then
        db_upgrade_system_tables "$type" "$pass" || return 1
    fi
    return 0
}

# 当前已安装的 PHP 分支（从 state/php-<branch> 读取，排除 -pkgs 等）
_up_php_branches() {
    local f b
    for f in "${STATE_DIR:-}/state"/php-*; do
        [[ -f $f ]] || continue
        b=${f##*/php-}
        [[ $b =~ ^[0-9]+\.[0-9]+$ ]] && printf '%s\n' "$b"
    done | sort -u
}


# 已安装 PHP 分支中，PHP_VERSION_CHOICES 里比 $1 更高的分支（跨分支升级候选）。
_up_php_higher_branches() {
    local cur=${1:-} b
    local -a ch=()
    read -r -a ch <<< "${PHP_VERSION_CHOICES:-}"
    for b in "${ch[@]}"; do
        [[ -n $b && $b != "$cur" ]] || continue
        _up_vgt "$b" "$cur" || continue
        printf '%s\n' "$b"
    done
    return 0
}

# 当前有哪些托管站点跑在指定 PHP 分支上（打印 fd）。
_up_php_site_fds() {
    local want=${1:-} f fd
    for f in "${STATE_DIR:-}/state"/vhost-*-phpver; do
        [[ -f $f ]] || continue
        fd=${f##*/vhost-}; fd=${fd%-phpver}
        [[ $(state_get "vhost-${fd}-phpver" 2>/dev/null || printf '') == "$want" ]] && printf '%s\n' "$fd"
    done
    return 0
}


# 旧分支切换后是否还「真的」装着（决定 state 要不要清）。
# 不能再用 php_fpm_present：RHEL/remi 是单版本布局，它只检查 /etc/php-fpm.conf；
# 模块流切到 8.6 后再问 8.5 仍返回真 → state/php-8.5 清不掉 → 下次 upgrade 会
# 冒出 8.5 的幽灵行（甚至拿 8.6 的仓库候选去套 8.5）。
_up_php_branch_live() {
    local v=${1:-} d b
    [[ -d "/etc/php/$v/fpm" ]] && return 0
    for d in /opt/remi/php*/root/etc/php-fpm.d; do
        [[ -d $d ]] || continue
        b=${d#/opt/remi/php}; b=${b%%/*}
        [[ $b =~ ^([0-9])([0-9])$ ]] && b="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
        [[ $b == "$v" ]] && return 0
    done
    if [[ -f /etc/php-fpm.conf ]] && command -v php >/dev/null 2>&1; then
        b=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || printf '')
        [[ $b == "$v" ]] && return 0
    fi
    return 1
}
_up_installed_db() {
    local f base
    for f in "${STATE_DIR:-}/state"/db-*-*; do
        [[ -f $f ]] || continue
        base=${f##*/db-}
        [[ $base == *-pkg || $base == *-unit ]] && continue
        printf '%s\n' "$base"
        return 0
    done
    return 1
}

_up_collect_plan() {
    local want=${1:-} cur='' tgt='' desc=''
    local -a want_ids=()
    UP_ACTIONS=(); UP_ROWS=()
    if [[ -n $want ]]; then
        IFS=',' read -r -a want_ids <<< "$want"
    fi
    _up_wanted() {
        ((${#want_ids[@]} == 0)) && return 0
        local w
        for w in "${want_ids[@]}"; do
            [[ $w == all || $w == "$1" ]] && return 0
        done
        return 1
    }

    # ---- Nginx：默认同 minor 最新补丁；--nginx-version 可跨 minor（如 1.30 → 1.31） ----
    if _up_wanted nginx && _up_has_state 'nginx-*'; then
        cur=$(nginx_version_installed 2>/dev/null || printf '')
        if [[ -n $cur ]]; then
            local nmethod npin ng_target=''
            nmethod=$(state_get nginx-method 2>/dev/null || printf 'source')
            npin=$(state_get version-nginx-policy 2>/dev/null || printf '')
            [[ -n ${OPT[nginx_version]:-} ]] && ng_target=${OPT[nginx_version]}
            if [[ $nmethod == repo && $npin == pin ]]; then
                UP_ROWS+=("Nginx      $cur（已锁定精确版本，跳过；改配置后重跑 install）")
            elif [[ -n $ng_target && ${ng_target%.*} != "${cur%.*}" ]]; then
                if ! list_contains "${NGINX_VERSION_CHOICES:-}" "$ng_target"; then
                    UP_ROWS+=("Nginx      $cur（目标 ${ng_target} 不在 NGINX_VERSION_CHOICES 内，跳过）")
                elif ! _up_vgt "$ng_target" "$cur"; then
                    UP_ROWS+=("Nginx      $cur（目标 ${ng_target} 低于当前：不支持降级）")
                elif [[ $nmethod == repo ]]; then
                    UP_ACTIONS+=("nginx-branch|$cur|$ng_target|跨分支 Nginx ${cur} → ${ng_target}（仓库包）")
                    UP_ROWS+=("Nginx      $cur → $ng_target（跨分支，仓库包）")
                else
                    UP_ACTIONS+=("nginx-branch|$cur|$ng_target|跨分支 Nginx ${cur} → ${ng_target}（源码重编译）")
                    UP_ROWS+=("Nginx      $cur → $ng_target（跨分支，源码重编译）")
                fi
            else
                tgt=$(version_check_latest nginx "${cur%.*}" 2>/dev/null || printf '')
                if [[ -n $tgt ]] && _up_vgt "$tgt" "$cur"; then
                    if [[ $nmethod == repo ]]; then
                        UP_ACTIONS+=("nginx|$cur|$tgt|仓库包同分支补丁 ${cur} → ${tgt}")
                        UP_ROWS+=("Nginx      $cur → $tgt（仓库包）")
                    else
                        UP_ACTIONS+=("nginx|$cur|$tgt|源码编译同分支补丁 ${cur} → ${tgt}")
                        UP_ROWS+=("Nginx      $cur → $tgt（源码重编译）")
                    fi
                elif [[ -n $tgt ]]; then
                    UP_ROWS+=("Nginx      $cur 已是 ${cur%.*}.x 最新（$tgt）")
                else
                    UP_ROWS+=("Nginx      $cur（上游查询失败，跳过）")
                fi
            fi
        fi
    fi

    # ---- PHP：按已安装分支升级仓库包 ----
    if _up_wanted php; then
        local b pkgs unit probe_pkg php_target='' _phitop=''
        [[ -n ${OPT[php_version]:-} ]] && php_target=${OPT[php_version]}
        # 已装分支里最高的那个＝当前在用的主分支。没有站点时（或站点全删了）
        # 仍要允许它跨分支；其它分支没站点就不再反复提示（否则 Debian 上
        # 切完 8.4→8.6 后 8.4 的 state 还在，会一直重复列 8.4→8.6）。
        _phitop=$(_up_php_branches 2>/dev/null | sort -V | tail -n1)
        while IFS= read -r b; do
            [[ -n $b ]] || continue
            # 探测包名必须按发行版家族：RHEL/remi 的 CLI 包是无版本号的
            # php-cli（php8.4-cli 不存在），以前按 Debian 包名探测，在
            # Rocky / Alma / openEuler 上永远查不到，PHP 补丁升级被静默
            # 跳过还谎报「已是仓库最新」。
            case ${OS_FAMILY:-debian} in
                debian) probe_pkg="php${b}-cli" ;;
                *)      probe_pkg="php-cli" ;;
            esac
            cur=$(command -v "php${b}" >/dev/null 2>&1 && "php${b}" -v 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)
            if [[ -z $cur ]] && command -v php >/dev/null 2>&1; then
                local v; v=$(php -v 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1) || v=''
                [[ ${v%.*} == "$b" ]] && cur=$v
            fi
            if [[ -n $php_target && $php_target != "$b" ]]; then
                # 显式跨分支目标（upgrade --php-version 8.6 / 菜单里选的目标）。
                # 默认仍是同分支补丁——只有用户显式给了目标才跨分支。
                if [[ $(state_get version-php-policy 2>/dev/null || printf '') == pin ]]; then
                    UP_ROWS+=("PHP ${b}    ${cur:-?}（pin 策略锁定；跨分支请改配置后重新 install）")
                    continue
                fi
                if ! list_contains "${PHP_VERSION_CHOICES:-} ${PHP_VERSION_DEFAULT:-}" "$php_target"; then
                    UP_ROWS+=("PHP ${b}    ${cur:-?}（目标 ${php_target} 不在 PHP_VERSION_CHOICES 内，跳过）")
                    continue
                fi
                if ! _up_vgt "$php_target" "$b"; then
                    UP_ROWS+=("PHP ${b}    ${cur:-?}（目标 ${php_target} 低于 ${b}：不支持降级，请用 install 重装）")
                    continue
                fi
                if declare -F php_cross_branch_supported >/dev/null 2>&1 \
                   && ! php_cross_branch_supported; then
                    UP_ROWS+=("PHP ${b}    ${cur:-?}（Remi 源不可用，本机发行版无法安装 PHP ${php_target}；跳过）")
                    continue
                fi
                local _nsites=0 _sfd
                while IFS= read -r _sfd; do [[ -n $_sfd ]] && _nsites=$((_nsites+1)); done < <(_up_php_site_fds "$b")
                if (( _nsites == 0 )) && [[ $b != "$_phitop" ]]; then
                    # 刚跨过分支还剩的旧分支状态：没有站点在用它了，别再计划一遍。
                    UP_ROWS+=("PHP ${b}    ${cur:-?}（无托管站点使用，跳过跨分支到 ${php_target}）")
                    continue
                fi
                UP_ACTIONS+=("php-branch|$b|$php_target|跨分支 PHP ${b} → ${php_target}：安装 PHP ${php_target} 并切换 ${_nsites} 个站点")
                UP_ROWS+=("PHP ${b}    ${cur:-?} → ${php_target}（跨分支：安装新分支，切换 ${_nsites} 个站点）")
                continue
            fi
            if [[ $(state_get version-php-policy 2>/dev/null || printf '') == pin ]]; then
                UP_ROWS+=("PHP ${b}    ${cur:-?}（已锁定，跳过）")
                continue
            fi
            pkgs=$(state_get "php-${b}-pkgs" 2>/dev/null || printf '')
            tgt=$(_up_pkg_candidate "$probe_pkg" 2>/dev/null || printf '')
            if [[ -n $tgt ]] && { [[ -z $cur ]] || _up_vgt "$tgt" "$cur"; }; then
                UP_ACTIONS+=("php|$b|$tgt|升级 PHP ${b} 软件包到 ${tgt}（仓库最新补丁）")
                UP_ROWS+=("PHP ${b}    ${cur:-?} → $tgt（apt/dnf 包升级）")
            else
                UP_ROWS+=("PHP ${b}    ${cur:-?} 已是仓库最新")
            fi
        done < <(_up_php_branches)
    fi

    # ---- 数据库：按已安装类型 / 分支升级服务端包 ----
    if _up_wanted db; then
        local dbinfo type ver pkg cur_branch tgt_branch
        dbinfo=$(_up_installed_db 2>/dev/null || printf '')
        if [[ -n $dbinfo ]]; then
            type=${dbinfo%%-*}; ver=${dbinfo#*-}
            # 状态文件只存分支；优先用服务端二进制的实际补丁，避免仓库已是
            # 12.3.4 时仍拿状态里的 12.3 去比较，反复备份 / 重启。
            cur=$(db_server_binary_version "$type" 2>/dev/null || printf '')
            [[ -n $cur ]] || cur=$(db_installed_version 2>/dev/null || printf '')
            pkg=$(state_get "db-${type}-${ver}-pkg" 2>/dev/null || printf '')
            [[ -n $pkg ]] || pkg=$(db_server_pkg "${type:-mysql}" 2>/dev/null || printf '')
            tgt=$( [[ -n $pkg ]] && _up_pkg_candidate "$pkg" 2>/dev/null || printf '')
            cur_branch=$(version_branch "$cur" 2>/dev/null || printf '')
            [[ -n $cur_branch ]] || cur_branch=$ver
            tgt_branch=$(version_branch "$tgt" 2>/dev/null || printf '')
            if [[ -n $tgt && -n $cur_branch && -n $tgt_branch && $tgt_branch != "$cur_branch" ]]; then
                UP_ROWS+=("$type    ${cur:-?}（仓库候选 ${tgt} 跨分支，跳过；跨版本用 db-upgrade）")
            elif [[ -n $tgt ]] && { [[ -z $cur ]] || _up_vgt "$tgt" "$cur"; }; then
                UP_ACTIONS+=("db|$type|$cur|$tgt|$pkg")
                UP_ROWS+=("$type    ${cur:-?} → $tgt（服务端包升级；数据目录不动，建议先备份）")
            else
                UP_ROWS+=("$type    ${cur:-?} 已是仓库最新")
            fi
        fi
    fi

    # ---- Node.js / JDK / Maven：默认同分支补丁；--<id>-version 可跨主版本 ----
    local id major tgt2 cur2 unit
    for id in node jdk maven; do
        _up_wanted "$id" || continue
        _up_has_state "runtime-${id}-*" || continue
        cur2=$(runtime_detect "$id" 2>/dev/null || printf '')
        [[ -n $cur2 ]] || continue
        if [[ $(state_get "runtime-${id}-policy" 2>/dev/null || printf '') == pin ]]; then
            UP_ROWS+=("$id      ${cur2}（已锁定，跳过）")
            continue
        fi
        # 显式跨主版本目标（--node-version 26 / --jdk-version 25 / --maven-version 3.10.3）
        local _k="${id}_version" _tv='' _tb='' _cb='' _choices_var="${id^^}_VERSION_CHOICES"
        _tv=${OPT[$_k]:-}
        if [[ -n $_tv ]]; then
            case $id in
                node|jdk) _tb=${_tv%%.*}; _cb=${cur2%%+*}; _cb=${_cb%%.*} ;;
                maven)    _tb=${_tv%.*}; _cb=${cur2%.*} ;;
            esac
            if [[ $_tb != "$_cb" ]]; then
                if ! list_contains "${!_choices_var:-}" "$_tv" && ! list_contains "${!_choices_var:-}" "$_tb"; then
                    UP_ROWS+=("$id      ${cur2}（目标 ${_tv} 不在 ${_choices_var} 内，跳过）")
                elif ! _up_vgt "$_tb" "$_cb"; then
                    UP_ROWS+=("$id      ${cur2}（目标 ${_tv} 低于当前分支 ${_cb}：不支持降级）")
                else
                    UP_ACTIONS+=("${id}-branch|$cur2|$_tv|跨分支 $id ${cur2} → ${_tv}")
                    UP_ROWS+=("$id      $cur2 → ${_tv}（跨分支）")
                fi
                continue
            fi
        fi
        # RUNTIME_PATCH_POLICY=keep 的语义是「已装同主版本即跳过、补丁完全手工
        # 控制」（config/runtimes.conf）。本计划解析出的目标与当前必然同主版本，
        # apply 阶段会被 runtime_install 跳过——计划里直接如实标注，不再列成
        # 升级动作，避免谎报「升级步骤完成」。
        if [[ ${RUNTIME_PATCH_POLICY:-latest} == keep && $id != maven ]]; then
            UP_ROWS+=("$id      ${cur2}（RUNTIME_PATCH_POLICY=keep，不自动升补丁；要升级改 latest 或指定完整版本）")
            continue
        fi
        case $id in
            node)
                major=${cur2%%.*}
                tgt2=$(_rt_resolve_version node "$major" 2>/dev/null || printf '') ;;
            jdk)
                major=${cur2%%+*}; major=${major%%.*}
                tgt2=$(_rt_jdk_latest_version "$major" 2>/dev/null || printf '') ;;
            maven)
                tgt2=$(version_check_latest maven "${cur2%.*}" 2>/dev/null || printf '') ;;
        esac
        if [[ -n $tgt2 ]] && _up_vgt "$tgt2" "${cur2%%+*}"; then
            UP_ACTIONS+=("$id|$cur2|$tgt2|同分支补丁 ${cur2} → ${tgt2}")
            UP_ROWS+=("$id      $cur2 → $tgt2（同分支补丁）")
        else
            UP_ROWS+=("$id      ${cur2} 已是同分支最新")
        fi
    done

    # ---- Composer：固定版本；只做「配置里的显式目标版本」----
    if _up_wanted composer && _up_has_state 'composer-*'; then
        if declare -F composer_present >/dev/null 2>&1 && composer_present 2>/dev/null; then
            cur=$(composer_installed_version 2>/dev/null || printf '')
            if declare -F composer_managed >/dev/null 2>&1 && composer_managed 2>/dev/null; then
                tgt=$(opt composer_version "${COMPOSER_VERSION:-}")
                if [[ -n $tgt && -n $cur && $cur != "$tgt" ]]; then
                    UP_ACTIONS+=("composer|$cur|$tgt|Composer ${cur} → ${tgt}（SHA256 校验后替换）")
                    UP_ROWS+=("Composer   $cur → $tgt（固定版本）")
                else
                    UP_ROWS+=("Composer   ${cur:-?} 已是配置的固定版本")
                fi
            else
                UP_ROWS+=("Composer   ${cur:-?}（非本脚本托管，跳过）")
            fi
        fi
    fi

    # ---- Redis：auto 走包管理器；源码按大版本基线 ----
    if _up_wanted redis; then
        if declare -F redis_present >/dev/null 2>&1 && redis_present 2>/dev/null; then
            cur=$(redis_version_installed 2>/dev/null || printf '')
            if redis_source_mode 2>/dev/null; then
                local rv rv_target=''
                rv=$(redis_source_version 2>/dev/null || printf '')
                [[ -n ${OPT[redis_version]:-} ]] && rv_target=${OPT[redis_version]}
                if [[ -n $rv_target && $rv_target != auto && $rv_target != "${rv%%.*}" ]]; then
                    if ! list_contains "${REDIS_VERSION_CHOICES:-}" "$rv_target"; then
                        UP_ROWS+=("Redis(源码) $cur（目标 ${rv_target} 不在 REDIS_VERSION_CHOICES 内，跳过）")
                    elif ! _up_vgt "$rv_target" "${rv%%.*}"; then
                        UP_ROWS+=("Redis(源码) $cur（目标 ${rv_target} 低于当前大版本 ${rv%%.*}：不支持降级）")
                    else
                        tgt=$(redis_resolve_version "$rv_target" 2>/dev/null || printf '')
                        if [[ -n $tgt ]]; then
                            UP_ACTIONS+=("redis-source|$cur|$tgt|跨分支 Redis 源码 ${rv%%.*} → ${rv_target}（重新编译，旧目录保留）")
                            UP_ROWS+=("Redis(源码) $cur → $tgt（跨分支 ${rv%%.*} → ${rv_target}）")
                        else
                            UP_ROWS+=("Redis(源码) $cur（目标 ${rv_target} 没有可用的源码版本）")
                        fi
                    fi
                else
                    tgt=$(redis_resolve_version "${rv%%.*}" 2>/dev/null || printf '')
                    if [[ -n $tgt ]] && _up_vgt "$tgt" "$cur"; then
                        UP_ACTIONS+=("redis-source|$cur|$tgt|源码版同大版本补丁 ${cur} → ${tgt}")
                        UP_ROWS+=("Redis(源码) $cur → $tgt（重新编译，旧目录保留）")
                    else
                        UP_ROWS+=("Redis(源码) ${cur} 已是当前大版本基线")
                    fi
                fi
            else
                local rpkg tgt3
                rpkg=$(state_get redis-pkg 2>/dev/null || printf 'redis-server')
                tgt3=$(_up_pkg_candidate "$rpkg" 2>/dev/null || printf '')
                if [[ -n $tgt3 ]] && _up_vgt "$tgt3" "$cur"; then
                    UP_ACTIONS+=("redis-pkg|$cur|$tgt3|$rpkg")
                    UP_ROWS+=("Redis       $cur → $tgt3（发行版包升级）")
                else
                    UP_ROWS+=("Redis       ${cur:-?} 已是仓库最新")
                fi
            fi
        fi
    fi

    # ---- Memcached：只升级本脚本装过的发行版包 ----
    if _up_wanted memcached && _up_has_state 'memcached-pkg'; then
        if declare -F memcached_present >/dev/null 2>&1 && memcached_present 2>/dev/null; then
            local mcpkg mctgt
            cur=$(memcached_installed_version 2>/dev/null || printf '')
            mcpkg=$(state_get memcached-pkg 2>/dev/null || printf '%s' "${MEMCACHED_PKG:-memcached}")
            mctgt=$(_up_pkg_candidate "$mcpkg" 2>/dev/null || printf '')
            if [[ -n $mctgt ]] && { [[ -z $cur ]] || _up_vgt "$mctgt" "$cur"; }; then
                UP_ACTIONS+=("memcached-pkg|$cur|$mctgt|$mcpkg")
                UP_ROWS+=("Memcached   ${cur:-?} → $mctgt（发行版包升级）")
            else
                UP_ROWS+=("Memcached   ${cur:-?} 已是仓库最新")
            fi
        fi
    fi

    # ---- PostgreSQL：只升级本脚本装过的发行版包；跨大版本仍走 db-upgrade / dump ----
    if _up_wanted postgresql && _up_has_state 'postgresql-pkg'; then
        if declare -F postgresql_present >/dev/null 2>&1 && postgresql_present 2>/dev/null; then
            local pgpkg pgtgt
            cur=$(postgresql_installed_version 2>/dev/null || printf '')
            pgpkg=$(state_get postgresql-pkg 2>/dev/null || printf '%s' "${POSTGRESQL_PKG_DEBIAN:-postgresql}")
            pgtgt=$(_up_pkg_candidate "$pgpkg" 2>/dev/null || printf '')
            if [[ -n $pgtgt ]] && { [[ -z $cur ]] || _up_vgt "$pgtgt" "$cur"; }; then
                UP_ACTIONS+=("postgresql-pkg|$cur|$pgtgt|$pgpkg")
                UP_ROWS+=("PostgreSQL  ${cur:-?} → $pgtgt（同大版本包升级；跨大版本需 dump/restore）")
            else
                UP_ROWS+=("PostgreSQL  ${cur:-?} 已是仓库最新")
            fi
        fi
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 升级回滚
# ---------------------------------------------------------------------------
# 为什么需要：upgrade_apply 逐项升级、失败只计数继续，升级完可能处于
# 「一半新一半旧」的状态；补丁升级也可能引入回归，需要能退回上一版。
# 做法：升级前把每个待升级组件的当前版本写成快照（含包版本号与来源方式），
# 升级失败或用户显式要求时按快照降级。
# 能回滚到什么程度取决于来源：
#   repo / pkg —— 用包管理器装回旧版本（需要旧版本仍在仓库缓存里，含 apt 缓存
#                 与 remi / sury 的历史包；缺失时明确报错，不假装成功）
#   source     —— 源码组件需重新编译旧版本，本模块只回退软链与状态记录
# 数据库数据目录不随回滚还原（版本回退不等于数据回退），调用方需自行备份。
_up_snapshot_path() { printf '%s' "${STATE_DIR%/}/state/upgrade-snapshot" ; }

# 记录升级前版本：_up_snapshot_write <时间戳>
_up_snapshot_write() {
    local stamp=${1:-$(date +%Y%m%d-%H%M%S)}
    local path a id f2 f3 f4 f5 cur pkg
    path=$(_up_snapshot_path)
    [[ -n ${STATE_DIR:-} ]] || return 0
    mkdir -p "${STATE_DIR%/}/state" 2>/dev/null || return 1
    {
        printf '# OneGhost 升级前快照（回滚依据）\n'
        printf 'SNAPSHOT_AT=%s\n' "$stamp"
        for a in "${UP_ACTIONS[@]}"; do
            IFS='|' read -r id f2 f3 f4 f5 <<< "$a"
            case $id in
                db) cur=${f4}; pkg=${f5} ;;   # db 行的 f2=类型 f4=目标；当前版本另取
                *)  cur=${f2} ;;               # 其余行 f2 均为当前版本
            esac
            printf 'STEP=%s|%s|%s|%s|%s\n' "$id" "$f2" "$f3" "$f4" "$f5"
        done
        # 包级精确版本：降级时要按「包=版本」装回，不能只写上游版本号
        local -a pkgs=()
        for a in "${UP_ACTIONS[@]}"; do
            IFS='|' read -r id f2 f3 f4 f5 <<< "$a"
            case $id in
                php)
                    local list
                    list=$(state_get "php-${f2}-pkgs" 2>/dev/null || printf '')
                    # shellcheck disable=SC2086
                    [[ -n $list ]] && pkgs+=($list) || pkgs+=("php${f2}-cli" "php${f2}-fpm" "php${f2}-common") ;;
                # db 行是 id|类型|cur|目标|包（5 段，包名在 f5）；
                # redis-pkg / memcached-pkg / postgresql-pkg 是 id|cur|目标|包（4 段，包名在 f4）
                db) [[ -n ${f5:-} ]] && pkgs+=("$f5") ;;
                redis-pkg|memcached-pkg|postgresql-pkg) [[ -n ${f4:-} ]] && pkgs+=("$f4") ;;
            esac
        done
        if ((${#pkgs[@]})); then
            local p v
            for p in "${pkgs[@]}"; do
                v=$(_up_installed_pkg_ver "$p")
                if [[ -z $v ]]; then
                    # 查不到版本 = 回滚时无法降级这个包。当场提示，别等到真要回滚才发现。
                    log_warn "无法读取 ${p} 的已装版本，回滚时将跳过它"
                fi
                printf 'PKG=%s|%s\n' "$p" "$v"
            done
        fi
    } >"$path.tmp" && mv -f "$path.tmp" "$path"
    chmod 600 "$path" 2>/dev/null || true
    printf '%s' "$path"
}

# 已装软件包的完整版本（含 epoch 与发行版后缀），用于精确降级
_up_installed_pkg_ver() {
    local pkg=${1:-} ver=''
    [[ -n $pkg ]] || return 1
    case ${PKG_MGR:-} in
        apt) ver=$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || printf '') ;;
        dnf|yum) ver=$(rpm -q --qf '%{VERSION}-%{RELEASE}' "$pkg" 2>/dev/null || printf '') ;;
    esac
    [[ -n $ver && $ver != *'not installed'* ]] || return 1
    printf '%s' "$ver"
}

# 按包管理器装回精确版本；装不回来时返回非 0（调用方要如实报告）
_up_pkg_install_pinned() {
    local pkg=${1:-} ver=${2:-}
    [[ -n $pkg && -n $ver ]] || return 1
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将回退软件包：${pkg}=${ver}"
        return 0
    fi
    export DEBIAN_FRONTEND=noninteractive
    case ${PKG_MGR:-} in
        apt)
            # --allow-downgrades 必须给：否则 apt 认为「已是最新」拒绝降级
            run apt-get install -y --allow-downgrades --allow-change-held-packages "${pkg}=${ver}" ;;
        dnf|yum)
            # dnf 的 distro-sync 只能回到仓库当前版本；历史构建要显式版本号
            run "${PKG_MGR:-}" -y distro-sync --allowerasing "${pkg}-${ver}" ;;
        *) log_warn "不支持的包管理器：${PKG_MGR:-未知}"; return 1 ;;
    esac
}

# 回滚到上一次升级前快照
upgrade_rollback() {
    local path a id f2 f3 f4 f5 pkg ver rc=0 failed=0 done_n=0
    path=$(_up_snapshot_path)
    [[ -f $path ]] || { log_error "没有升级快照可回滚：$path（只记录最近一次 upgrade 的起点版本）"; return 1; }
    local stamp=''
    stamp=$(grep -m1 '^SNAPSHOT_AT=' "$path" 2>/dev/null | cut -d= -f2-)
    log_info "回滚目标：${stamp:-未知时间} 的快照"
    # dry-run 不确认、不装包，只列出将执行的降级
    if [[ ${DRY_RUN:-0} -ne 1 ]]; then
        confirm '确认回滚到该快照的版本？（数据库数据目录不会还原）' \
            || { log_info '已取消，未做任何变更'; return 1; }
    fi
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        local _p _v _n=0 _line=''
        while IFS= read -r _line; do
            case $_line in PKG=*) ;; *) continue ;; esac
            _line=${_line#PKG=}
            _p=${_line%%|*}; _v=${_line#*|}
            [[ -n $_p && -n $_v && $_v != "$_line" ]] || continue
            log_info "[dry-run] 将回退软件包：${_p} → ${_v}"
            ((_n += 1))
        done <"$path"
        log_info "[dry-run] 共 ${_n} 个软件包将降级；服务重启与数据目录处理在实装时进行"
        return 0
    fi

    # 1) 软件包：按记录的精确版本逐个装回
    local _line=''
    while IFS= read -r _line; do
        case $_line in PKG=*) ;; *) continue ;; esac
        _line=${_line#PKG=}
        pkg=${_line%%|*}; ver=${_line#*|}
        [[ -n $pkg && -n $ver && $ver != "$_line" ]] || { log_warn "快照里 ${pkg:-?} 没有记录到版本，跳过"; continue; }
        log_step "回退：${pkg} → ${ver}"
        if _up_pkg_install_pinned "$pkg" "$ver"; then
            ((done_n += 1))
        else
            log_warn "回退失败：${pkg}=${ver}（该版本可能已不在仓库缓存中）"
            ((failed += 1))
        fi
    done <"$path"

    # 2) 服务重启：装回旧包后让运行中的进程也回到旧版本
    local unit
    for a in $(grep '^STEP=' "$path" 2>/dev/null | cut -d= -f2- | tr '\n' ' '); do
        IFS='|' read -r id f2 f3 f4 f5 <<< "$a"
        case $id in
            php)
                unit=$(php_fpm_unit "$f2" 2>/dev/null || printf '')
                [[ -n $unit ]] && _up_restart_unit "$unit" || true ;;
            redis-pkg) _up_restart_unit "$(redis_unit 2>/dev/null || printf '')" || true ;;
            memcached-pkg) _up_restart_unit "$(memcached_unit 2>/dev/null || printf '')" || true ;;
            postgresql-pkg)
                if declare -F postgresql_restart >/dev/null 2>&1; then
                    postgresql_restart 30 || ((failed += 1))
                else
                    _up_restart_unit "$(postgresql_unit 2>/dev/null || printf 'postgresql')" || true
                fi ;;
            db)
                local _dbunit
                _dbunit=$(state_get "db-${f2}-unit" 2>/dev/null || printf '')
                [[ -n $_dbunit ]] && _up_restart_unit "$_dbunit" || true ;;
            nginx) nginx_test_and_reload || ((failed += 1)) ;;
        esac
    done
    # runtime 类（node/jdk/maven）与源码组件不在此回退：它们的版本由软链决定
    if grep -qE '^STEP=(php-branch|nginx-branch|node-branch|jdk-branch|maven-branch|node|jdk|maven|redis-source|composer)\|' "$path" 2>/dev/null; then
        log_warn '快照含跨分支升级或 node / jdk / maven / 源码编译组件：这些步骤不通过包管理器降级，请按日志手动指定旧版本重装'
    fi

    if (( failed )); then
        log_error "回滚有 ${failed} 个步骤失败（成功 ${done_n} 个）：请检查上面日志；包版本可能已不在仓库缓存里"
        log_warn "可尝试：apt-get install --allow-downgrades <包>=<版本>，或从备份恢复后重装"
        return 1
    fi
    log_info "回滚完成：已装包按快照版本恢复（成功 ${done_n} 个），相关服务已重启"
    log_warn '数据库 / Redis 的数据目录未做还原：若数据已被新版本迁移，请从备份恢复数据文件'
    return 0
}

upgrade_plan() {
    local want=${1:-}
    printf '\n===== 升级计划（只升级已安装、由本脚本托管的组件） =====\n'
    printf '  策略：默认同分支补丁；可用 --php-version / --node-version / --jdk-version / --maven-version / --nginx-version / --redis-version 跨分支（PHP 会切换站点）；数据库跨大版本用 db-upgrade。\n'
    printf '  范围：%s\n\n' "${want:-全部已装组件}"
    _up_collect_plan "$want"
    if ((${#UP_ROWS[@]} == 0)); then
        printf '  没有发现本脚本托管且可升级的组件。\n'
        return 0
    fi
    local r
    for r in "${UP_ROWS[@]}"; do printf '  - %s\n' "$r"; done
    if ((${#UP_ACTIONS[@]} == 0)); then
        printf '\n  结论：全部已是当前分支最新，无需升级。\n'
        return 0
    fi
    printf '\n  将执行 %d 项升级：\n' "${#UP_ACTIONS[@]}"
    local a
    for a in "${UP_ACTIONS[@]}"; do printf '    * %s\n' "${a##*|}" ; done
    return 0
}


# 跨分支 PHP 升级：装目标分支 → 把该分支上的托管站点逐个切过去。
# 旧分支软件包不自动卸载（可能还有手工站点在用）；结尾提示手工清理。
_up_php_branch_apply() {
    local old=$1 new=$2 cache ext fd domain n=0
    local PHP_STRICT_TARGET=1
    cache=$(opt php_cache "${PHP_CACHE_DEFAULT:-}")
    ext=$(opt php_ext "${PHP_EXT_DEFAULT:-}")
    php_install "$new" "$cache" "$ext" || { log_error "安装 PHP ${new} 失败"; return 1; }
    php_fpm_present "$new" || { log_error "PHP ${new} 的 FPM 未就绪，站点未切换"; return 1; }
    # RHEL 系 php_fpm_present 只看 /etc/php-fpm.conf，不能区分版本：
    # 必须再确认实际 PHP 分支确实是目标，否则会把站点切到幽灵版本。
    if ! _up_php_branch_live "$new" 2>/dev/null; then
        local _actual=''
        _actual=$(php_distro_version 2>/dev/null || printf '')
        log_error "PHP ${new} 安装后实际版本不是 ${new}（当前 ${_actual:-未知}）；站点未切换"
        return 1
    fi
    while IFS= read -r fd; do
        [[ -n $fd ]] || continue
        domain=$(vhost_site_domain_from_fd "$fd" 2>/dev/null || printf '%s' "$fd")
        if vhost_site_set "$domain" "$new" '' '' '' '' ''; then
            n=$((n + 1))
        else
            log_error "站点 ${domain} 未能切到 PHP ${new}"
            return 1
        fi
    done < <(_up_php_site_fds "$old")
    log_info "已将 ${n} 个站点从 PHP ${old} 切到 PHP ${new}"
    if ! _up_php_branch_live "$old" 2>/dev/null; then
        # RHEL/remi 用 php 模块流：切到 remi-8.6 后 8.4 的包已被替换（同名包），
        # 但状态里还留着 php-8.4 / php-8.4-pkgs，下一步 upgrade 会把它当已装分支
        # 去计划补丁，算出不存在的 8.4 目标。这里把已不存在的分支状态清掉。
        rm -f "$STATE_DIR/state/php-${old}" "$STATE_DIR/state/php-${old}-pkgs" 2>/dev/null || true
        log_info "PHP ${old} 已不在本机（模块流切换），已清理其状态记录"
    else
        log_warn "旧分支 PHP ${old} 的软件包仍保留：确认无站点使用后可手工卸载"
    fi
    return 0
}


# 运行时跨分支（Node / JDK / Maven）：runtime_install 会装新版本并切 current 软链。
_up_runtime_branch_apply() {
    local id=${1:-} target=${2:-} got='' want='' _match=0
    runtime_install "$id" "$target" || { log_error "跨分支升级 ${id} → ${target} 失败"; return 1; }
    got=$(runtime_detect "$id" 2>/dev/null || printf '')
    case $id in
        maven) want=${target%.*} ;;
        *)     want=${target%%.*} ;;
    esac
    if [[ -z $got ]]; then
        log_error "${id} 安装后无法探测版本（期望 ${target}）"
        return 1
    fi
    case $id in
        maven) [[ ${got%.*} == "$want" ]] && _match=1 ;;
        *)     [[ ${got%%.*} == "$want" ]] && _match=1 ;;
    esac
    if (( _match == 0 )); then
        log_error "跨分支升级后 ${id} 实际版本是 ${got}，未达到目标 ${target}"
        return 1
    fi
    log_info "${id} 已切到 ${got}"
    return 0
}

upgrade_apply() {
    local a id f2 f3 f4 f5 branch target unit pkg type major step_target rc=0 failed=0
    for a in "${UP_ACTIONS[@]}"; do
        IFS='|' read -r id f2 f3 f4 f5 <<< "$a"
        step_target=$f3
        [[ $id == db ]] && step_target=$f4
        log_step "升级：$id ${f2} → ${step_target}"
        rc=0
        case $id in
            php-branch)
                _up_php_branch_apply "$f2" "$f3" || rc=$? ;;
            nginx-branch)
                local _ngmethod_b
                _ngmethod_b=$(state_get nginx-method 2>/dev/null || printf '')
                [[ -n $_ngmethod_b ]] && NGINX_METHOD=$_ngmethod_b
                nginx_install "$f3" || rc=$? ;;
            node-branch|jdk-branch|maven-branch)
                _up_runtime_branch_apply "${id%-branch}" "$f3" || rc=$? ;;
            nginx)
                local _ngmethod
                _ngmethod=$(state_get nginx-method 2>/dev/null || printf '')
                [[ -n $_ngmethod ]] && NGINX_METHOD=$_ngmethod
                nginx_install "$f3" || rc=$? ;;
            php)
                branch=$f2; target=$f3
                local list='' p
                list=$(state_get "php-${branch}-pkgs" 2>/dev/null || printf '')
                if [[ -n $list ]]; then
                    # shellcheck disable=SC2086
                    _up_pkg_upgrade $list || rc=$?
                else
                    _up_pkg_upgrade "php${branch}-cli" "php${branch}-fpm" "php${branch}-common" || rc=$?
                fi
                unit=$(php_fpm_unit "$branch" 2>/dev/null || printf '')
                _up_restart_unit "$unit" ;;
            db)
                type=$f2; target=$f4; pkg=$f5
                if _up_pkg_upgrade "${pkg:-}"; then
                    local _dbver _dbunit
                    _dbver=${target%.*}
                    _dbunit=$(state_get "db-${type}-${_dbver}-unit" 2>/dev/null || state_get "db-${type}-unit" 2>/dev/null || printf '')
                    _up_db_after_upgrade "$type" "$target" "$_dbunit" || rc=$?
                else
                    rc=$?
                fi ;;
            redis-source)
                redis_install redis "$f3" || rc=$? ;;
            composer)
                composer_install composer "$f3" || rc=$? ;;
            redis-pkg)
                _up_pkg_upgrade "${f4:-redis-server}" || rc=$?
                _up_restart_unit "$(redis_unit 2>/dev/null || printf '')" ;;
            memcached-pkg)
                _up_pkg_upgrade "${f4:-memcached}" || rc=$?
                _up_restart_unit "$(memcached_unit 2>/dev/null || printf '')" ;;
            postgresql-pkg)
                _up_pkg_upgrade "${f4:-postgresql}" || rc=$?
                if declare -F postgresql_restart >/dev/null 2>&1; then
                    postgresql_restart 30 || rc=$?
                else
                    _up_restart_unit "$(postgresql_unit 2>/dev/null || printf 'postgresql')"
                fi ;;
            node|jdk)
                major=${f2%%+*}; major=${major%%.*}
                runtime_install "$id" "$major" || rc=$?
                # keep 策略下 runtime_install 对同主版本会「已安装 → 跳过」：
                # 核对实际版本，没换上就如实告警，不再谎报升级完成。
                local _got=''; _got=$(runtime_detect "$id" 2>/dev/null || printf '')
                if [[ -n $_got && ${_got%%+*} != "${step_target%%+*}" ]]; then
                    log_warn "$id 实际仍是 ${_got}（目标 ${step_target} 未应用；RUNTIME_PATCH_POLICY=keep 时补丁由手工控制）"
                fi ;;
            maven)
                runtime_install maven "$f3" || rc=$? ;;
        esac
        if (( rc != 0 )); then
            log_warn "升级步骤失败：$id ${f2} → ${step_target}（继续处理其余组件）"
            ((failed += 1))
        else
            log_info "升级步骤完成：$id → ${step_target}"
        fi
    done
    return "$failed"
}


# 交互式（菜单 / 无 -y）时列出可跨分支升级的组件，让用户挑。
# 候选来自配置里的 *_VERSION_CHOICES 中高于当前分支的值；留空 = 只做同分支补丁。
_up_cross_candidates() {
    local want=${1:-} b c n cc cur2 choicesv id _tb _cb _last _f
    if { [[ -z $want ]] || list_contains "$want" php; } \
       && { ! declare -F php_cross_branch_supported >/dev/null 2>&1 || php_cross_branch_supported; }; then
        local _phitop=''
        _phitop=$(_up_php_branches 2>/dev/null | sort -V | tail -n1)
        for b in $(_up_php_branches 2>/dev/null); do
            n=0
            while IFS= read -r _f; do [[ -n $_f ]] && n=$((n + 1)); done < <(_up_php_site_fds "$b")
            # 有站点在用，或它是已装的最高分支（没有站点时也给跨分支的机会）。
            if (( n == 0 )) && [[ $b != "$_phitop" ]]; then continue; fi
            while IFS= read -r c; do
                [[ -n $c ]] || continue
                if (( n > 0 )); then
                    printf 'php_version|%s|%s|PHP %s → %s（%s 个站点）\n' "$b" "$c" "$b" "$c" "$n"
                else
                    printf 'php_version|%s|%s|PHP %s → %s\n' "$b" "$c" "$b" "$c"
                fi
            done < <(_up_php_higher_branches "$b")
        done
    fi
    for id in node jdk; do
        [[ -z $want ]] || list_contains "$want" "$id" || continue
        _up_has_state "runtime-${id}-*" || continue
        cur2=$(runtime_detect "$id" 2>/dev/null || printf '')
        [[ -n $cur2 ]] || continue
        choicesv="${id^^}_VERSION_CHOICES"
        for cc in ${!choicesv:-}; do
            [[ $cc =~ ^[0-9]+$ ]] || continue
            _up_vgt "$cc" "${cur2%%.*}" 2>/dev/null || continue
            printf '%s_version|%s|%s|%s %s → %s\n' "$id" "$cur2" "$cc" "$id" "$cur2" "$cc"
        done
    done
    if [[ -z $want ]] || list_contains "$want" maven; then
        if _up_has_state 'runtime-maven-*'; then
            cur2=$(runtime_detect maven 2>/dev/null || printf '')
            if [[ -n $cur2 ]]; then
                _last=$(printf '%s\n' ${MAVEN_VERSION_CHOICES:-} | sort -V | tail -n1)
                if [[ -n $_last ]] && _up_vgt "${_last%.*}" "${cur2%.*}"; then
                    printf 'maven_version|%s|%s|maven %s → %s\n' "$cur2" "$_last" "$cur2" "$_last"
                fi
            fi
        fi
    fi
    if [[ -z $want ]] || list_contains "$want" nginx; then
        if _up_has_state 'nginx-*'; then
            cur2=$(nginx_version_installed 2>/dev/null || printf '')
            if [[ -n $cur2 ]]; then
                for cc in ${NGINX_VERSION_CHOICES:-}; do
                    _up_vgt "$cc" "$cur2" 2>/dev/null || continue
                    [[ ${cc%.*} == "${cur2%.*}" ]] && continue
                    printf 'nginx_version|%s|%s|Nginx %s → %s\n' "$cur2" "$cc" "$cur2" "$cc"
                done
            fi
        fi
    fi
    if [[ -z $want ]] || list_contains "$want" redis; then
        if declare -F redis_source_mode >/dev/null 2>&1 && redis_source_mode 2>/dev/null; then
            cur2=$(redis_source_version 2>/dev/null || printf '')
            if [[ -n $cur2 ]]; then
                for cc in ${REDIS_VERSION_CHOICES:-}; do
                    [[ $cc =~ ^[0-9]+$ ]] || continue
                    _up_vgt "$cc" "${cur2%%.*}" 2>/dev/null || continue
                    printf 'redis_version|%s|%s|Redis(源码) %s → %s\n' "$cur2" "$cc" "$cur2" "$cc"
                done
            fi
        fi
    fi
    return 0
}

_up_ask_cross_branch() {
    local want=${1:-} _k _any='' i _f _from _to _label
    [[ -t 0 ]] || return 0
    (( ASSUME_YES )) && return 0
    [[ ${OG_NONINTERACTIVE:-0} == 1 ]] && return 0
    for _k in php_version node_version jdk_version maven_version nginx_version redis_version; do
        [[ -n ${OPT[$_k]:-} ]] && _any=1 && break
    done
    [[ -n $_any ]] && return 0
    local -a _lines=()
    while IFS= read -r _l; do [[ -n $_l ]] && _lines+=("$_l"); done < <(_up_cross_candidates "$want")
    ((${#_lines[@]})) || return 0
    printf '\n可跨分支升级（可选）：\n' >&2
    for i in "${!_lines[@]}"; do
        IFS='|' read -r _f _from _to _label <<<"${_lines[$i]}"
        printf '  %d) %s\n' "$((i + 1))" "$_label" >&2
    done
    local ans=''
    ans=$(ask '要跨分支的编号（逗号分隔；回车 = 只做同分支补丁）' '')
    [[ -n $ans ]] || return 0
    local -a _picks=()
    IFS=',' read -r -a _picks <<<"$ans"
    local k
    for k in "${_picks[@]}"; do
        k=$(printf '%s' "$k" | tr -d '[:space:]')
        [[ $k =~ ^[0-9]+$ ]] || { log_warn "忽略无效编号：$k"; continue; }
        (( k >= 1 && k <= ${#_lines[@]} )) || { log_warn "序号超出范围：$k"; continue; }
        IFS='|' read -r _f _from _to _label <<<"${_lines[$((k - 1))]}"
        OPT[$_f]=$_to
    done
    return 0
}

do_upgrade() {
    local want=${OPT[components]:-} rc=0 step need_db_backup=0 need_pg_backup=0
    # 先刷新索引、再算升级计划：apt-cache policy / dnf list 读的都是本地缓存，
    # 索引过期时所有包都「已是最新」，会以「无需升级」收场且从不刷新。
    # dry-run 保持零写入，用现有索引预演。
    if [[ ${DRY_RUN:-0} -ne 1 && ${PKG_MGR:-} == apt ]]; then
        apt_update_once force || log_warn 'apt 索引刷新失败，按现有索引计算升级计划'
    fi
    _up_ask_cross_branch "$want"
    upgrade_plan "$want"
    ((${#UP_ACTIONS[@]} == 0)) && { log_info '无需升级'; return 0; }
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info '[dry-run] 以上升级未执行，系统保持不变'
        return 0
    fi
    if (( ! ASSUME_YES )); then
        confirm '确认执行以上补丁升级？（数据库 / Redis 包升级可能短暂重启服务）' || {
            log_info '已取消，未做任何变更'; ws_cancel; }
    fi
    for step in "${UP_ACTIONS[@]}"; do
        case ${step%%|*} in
            db) need_db_backup=1 ;;
            postgresql-pkg) need_pg_backup=1 ;;
        esac
    done
    if (( need_db_backup )); then
        if is_true "${DB_BACKUP_BEFORE_UPGRADE:-yes}"; then
            db_backup_dump "${OG_BACKUP_DIR:+$OG_BACKUP_DIR/db-pre-upgrade}" '升级前数据库备份' \
                || { log_error "升级前数据库备份失败，已中止升级；数据库未被改动。手工备份：mariadb-dump -uroot -p --all-databases | gzip > /root/db.sql.gz"; return 1; }
        else
            log_warn 'DB_BACKUP_BEFORE_UPGRADE=no：跳过升级前数据库备份'
        fi
    fi
    if (( need_pg_backup )); then
        if is_true "${DB_BACKUP_BEFORE_UPGRADE:-yes}"; then
            postgresql_backup_dump "${OG_BACKUP_DIR:+$OG_BACKUP_DIR/postgresql-pre-upgrade}" '升级前 PostgreSQL 备份' \
                || { log_error '升级前 PostgreSQL 备份失败，已中止升级；数据库未被改动。'; return 1; }
        else
            log_warn 'DB_BACKUP_BEFORE_UPGRADE=no：跳过升级前 PostgreSQL 备份'
        fi
    fi
    # 升级前写快照：任何一步失败或事后发现回归，都有据可回退
    local snap=''
    snap=$(_up_snapshot_write 2>/dev/null || printf '')
    [[ -n $snap ]] && log_info "已记录升级前版本快照：$snap（回滚：upgrade --rollback）"

    upgrade_apply || rc=$?
    if (( rc == 0 )); then
        log_info '升级完成：补丁已更新，数据目录与服务配置未改动'
        log_info '如需退回本次升级前的版本：oneghost upgrade --rollback'
        return 0
    fi
    log_error "升级过程中有 ${rc} 个步骤失败"
    if is_true "${UPGRADE_AUTO_ROLLBACK:-no}" && [[ -n $snap ]]; then
        log_warn "UPGRADE_AUTO_ROLLBACK=yes：自动回滚到升级前版本"
        if ASSUME_YES=1 upgrade_rollback; then
            log_info '已自动回滚到升级前版本'
            return 1
        fi
        log_error '自动回滚失败，需人工介入'
        return 1
    fi
    log_warn '未自动回滚。当前可能处于部分升级状态；退回升级前版本请执行：oneghost upgrade --rollback'
    return 1
}
