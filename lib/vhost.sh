#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 站点模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
# 站点 / 虚拟主机配置：目录、Nginx server 块、独立 PHP-FPM pool
# 所有写入都登记，nginx -t 或 php-fpm -t 失败时按范围回滚。

vhost_conf_path() { printf '%s/%s.conf' "$NGINX_VHOST_DIR" "$1"; }
# 新站点统一用小写文件名；已有站点可能来自旧版本（保留原始大小写），
# 找到同名文件就沿用，避免 site set / uninstall 按小写找不到旧配置。
vhost_file_domain() {
    local d=${1:-} fd legacy base
    d=${d,,}
    fd=${d//\*/wildcard}
    if [[ -n ${NGINX_VHOST_DIR:-} && ! -f "$(vhost_conf_path "$fd")" ]]; then
        for legacy in "$NGINX_VHOST_DIR"/*.conf; do
            [[ -f $legacy ]] || continue
            base=${legacy##*/}
            base=${base%.conf}
            if [[ ${base,,} == "$fd" ]]; then
                printf '%s' "$base"
                return 0
            fi
        done
    fi
    printf '%s' "$fd"
}

vhost_validate_domain() {
    local d=$1
    [[ $d =~ ^[a-zA-Z0-9*]([a-zA-Z0-9.*-]*[a-zA-Z0-9])?$ ]] \
        || die "非法域名/文件名：$d（只允许字母数字、点、连字符，通配符域名请用 *.example.com）"
    [[ $d != *..* && $d != */* && ${#d} -le 253 ]] \
        || die "域名含非法字符序列或过长：$d"
}

# ---------------------------------------------------------------------------
# 伪静态预设
# ---------------------------------------------------------------------------
# PHP 站点把 location / 的转发规则做成独立片段：换框架只换片段，vhost 与
# HTTPS 重建都引用同一个 include，不会出现「开 HTTPS 后规则丢了」。
vhost_rewrite_choices() { printf '%s' "${REWRITE_CHOICES:-wordpress thinkphp laravel other none}"; }
vhost_rewrite_default() { printf '%s' "${REWRITE_DEFAULT:-wordpress}"; }

vhost_rewrite_normalize() {
    local v=${1:-}
    v=${v,,}
    case $v in
        '')                         v=$(vhost_rewrite_default) ;;
        wp|wordpress)               v=wordpress ;;
        tp|think|thinkphp)          v=thinkphp ;;
        laravel|lara)               v=laravel ;;
        # other = 用户自填：生成一份带示例的空规则文件并停下，等用户编辑。
        # 与 none 的区别：none 只认真实文件（404），other 生成「待填写」的片段，
        # 且不写默认 try_files 回退——用户想怎么写完全由自己决定。
        other|custom|self|自定义|其他) v=other ;;
        none|off|no|static|关闭|无) v=none ;;
        *) return 1 ;;
    esac
    printf '%s' "$v"
}

# 伪静态片段的路径：<站点>-rewrite-<预设>.conf
# 文件名里带预设名，一眼能看出用的是哪套规则：
#   localhost-rewrite-wordpress.conf
#   localhost-rewrite-thinkphp.conf
# 旧命名是 rewrite-<站点>.conf —— 看不出预设，而且 `rewrite` 在前容易和
# `php-<站点>.conf` 混读成「php 静态配置」。
#
# 参数：$1=fd  $2=预设（可选）。不给预设时从状态里读；都没有则返回「无」。
# 返回 1 表示该站点没有伪静态片段（none / 未启用 PHP / 老版本未记录）。
vhost_rewrite_snippet_path() {
    local fd=${1:-} preset=${2:-} f
    [[ -n $fd ]] || return 1
    if [[ -z $preset ]]; then
        preset=$(state_get "vhost-${fd}-rewrite" 2>/dev/null || printf '')
        preset=$(vhost_rewrite_normalize "$preset" 2>/dev/null || printf '')
    fi
    [[ -n $preset && $preset != none ]] || return 1
    printf '%s/%s-rewrite-%s.conf' "$NGINX_SNIPPET_DIR" "$fd" "$preset"
}

# 旧命名（rewrite-<fd>.conf）：只为迁移与清理保留
vhost_rewrite_snippet_path_legacy() {
    printf '%s/rewrite-%s.conf' "$NGINX_SNIPPET_DIR" "$1"
}

vhost_rewrite_custom_path() {
    printf '%s/rewrite-%s-custom.conf' "$NGINX_SNIPPET_DIR" "$1"
}

# 用户自定义伪静态：只在不存在时生成说明文件，之后永不覆盖。
# 由 vhost 在 server 级 include，规则先于 location / 里的预设执行。
vhost_rewrite_custom_setup() {
    local fd=$1 target
    target=$(vhost_rewrite_custom_path "$fd")
    if [[ -e $target || -L $target ]]; then
        log_debug "保留已有自定义伪静态：$target"
        return 0
    fi
    safe_install "$OG_TPL_DIR/rewrite-custom.conf.tpl" "$target" 0644
    log_info "自定义伪静态：$target（按需填写，重跑不会覆盖）"
}

# 写出预设片段，输出可直接放进 location / 的指令。
# none 不写文件，返回「只认真实文件」的 try_files。
vhost_rewrite_setup() {
    local fd=$1 preset tpl target tmp
    # 用户敲错伪静态名（--rewrite wordpres）时不能静默换成默认的 wordpress：
    # 站点会按一套不匹配的规则落盘，表现为各种 404，而用户以为自己指定的生效了。
    local _rw_in=${2:-}
    if ! preset=$(vhost_rewrite_normalize "$_rw_in"); then
        preset=$(vhost_rewrite_default)
        if [[ -n $_rw_in ]]; then
            log_warn "未知的伪静态预设：$_rw_in（可选：$(vhost_rewrite_choices 2>/dev/null || printf 'wordpress thinkphp laravel other none')）；已回退为 $preset"
        fi
    fi
    if [[ $preset == none ]]; then
        printf 'try_files $uri $uri/ =404;'
        return 0
    fi
    # other：生成带示例的空规则文件，让用户自己填。已存在则原样保留。
    # 注意**不返回默认 try_files 回退**——用户既然选了「自己写」，就不该给他
    # 塞一条可能不符合预期的兜底规则；只 include 这个文件。
    if [[ $preset == other ]]; then
        target=$(vhost_rewrite_snippet_path "$fd" "$preset")
        if [[ -e $target ]]; then
            log_info "保留已有自定义伪静态：$target"
        else
            tmp=$(mktemp)
            render_tpl "$OG_TPL_DIR/rewrite-other.conf.tpl" "$tmp"
            safe_install "$tmp" "$target" 0644
            rm -f "$tmp"
            log_info "已生成自定义伪静态模板：$target"
        fi
        printf 'include %s;' "$target"
        return 0
    fi
    tpl="$OG_TPL_DIR/rewrite-${preset}.conf.tpl"
    if [[ ! -f $tpl ]]; then
        log_warn "找不到伪静态模板：$tpl，改用通用 PHP 回退"
        printf 'try_files $uri $uri/ /index.php?$query_string;'
        return 0
    fi
    target=$(vhost_rewrite_snippet_path "$fd" "$preset")
    # 换预设时要清掉旧预设的片段：否则 localhost-rewrite-wordpress.conf 会
    # 和 localhost-rewrite-laravel.conf 同时存在，两套规则谁也说不清哪个生效。
    # 用通配符而不是遍历预设名：预设列表来自 REWRITE_CHOICES，可被配置扩展，
    # 写死白名单会漏掉用户自定义的预设。
    local _old
    for _old in "$NGINX_SNIPPET_DIR/$fd"-rewrite-*.conf; do
        [[ -f $_old ]] || continue
        [[ $_old == "$target" ]] && continue
        rm -f -- "$_old" && log_info "已移除旧预设的伪静态片段：$_old"
    done
    # 旧命名 rewrite-<fd>.conf 也一并清掉（迁移）
    _old=$(vhost_rewrite_snippet_path_legacy "$fd")
    if [[ -f $_old ]]; then
        rm -f -- "$_old" && log_info "已移除旧命名的伪静态片段：$_old"
    fi
    tmp=$(mktemp)
    render_tpl "$tpl" "$tmp"
    safe_install "$tmp" "$target" 0644
    rm -f "$tmp"
    printf 'include %s;' "$target"
}

# ---------------------------------------------------------------------------
# 裸域 → www 的 301 跳转（可选）
# ---------------------------------------------------------------------------
# 用户在建站时选「把 example.com 301 到 www.example.com」后：
#   - 业务 server 块改用 www.example.com 作为 server_name
#   - 另生成一个只做跳转的 server 块（含 ACME 放行）
# 分开写是必要的：同一个 server 里既做跳转又做业务，跳转规则会把业务 location
# 一起牵连进去。两个 server 各自职责单一，改一个不影响另一个。
#
# 不跳转时保持原行为（server_name 就是用户给的域名），完全向后兼容。
VHOST_WWW_REDIRECT_STATE=''

# vhost_php_setup 的结果走全局变量，不再用 $( ) 回传：
# 命令替换在子 shell 里执行，safe_install / mark_changed 的副作用全部丢失，
# 失败时 rollback 找不到本次写入的 pool / 片段。函数只负责设置这个变量。
VHOST_PHP_FRAG=''

# 跳转块必须落在 vhost 目录（conf.d）而不是 snippets：
# 主配置只 include conf.d/*.conf，snippets 下的文件没有任何 include 引用，
# 写在那里等于没有生效（裸域会被 80/443 default_server 直接断开）。
vhost_www_redirect_path() {
    printf '%s/www-redirect-%s.conf' "$NGINX_VHOST_DIR" "$1"
}

# 是否启用：显式参数 > 状态记录 > 默认否
vhost_www_redirect_enabled() {
    local fd=$1 want=${2:-}
    case $want in
        yes|true|1) return 0 ;;
        no|false|0) return 1 ;;
        '') ;;
        *) return 1 ;;
    esac
    [[ $(state_get "vhost-${fd}-www-redirect" 2>/dev/null || printf '') == yes ]]
}

# 生成 / 删除跳转块。conf 为站点主配置，用来判断当前是 HTTP 还是 HTTPS。
vhost_www_redirect_setup() {
    local domain=$1 fd=$2 enable=${3:-} conf=${4:-}
    local target scheme www_name tmp
    target=$(vhost_www_redirect_path "$fd")
    if ! vhost_www_redirect_enabled "$fd" "$enable"; then
        if [[ -e $target ]]; then
            rm -f -- "$target"
            log_info "已移除裸域跳转：$target"
        fi
        return 0
    fi
    # 只处理裸域（单层）。www.example.com、*.example.com、IP 都不适用。
    case $domain in
        www.*|\*.*) return 0 ;;
        *.*.*)       return 0 ;;   # 已经是子域（a.b.c），不做
    esac
    [[ $domain == *.* ]] || return 0
    www_name="www.${domain}"
    # 跳转目标协议跟随站点本身：已开 HTTPS 就跳到 https，否则 http。
    scheme=http
    if [[ -n $conf && -f $conf ]] && grep -qE 'listen[[:space:]]+443' "$conf"; then
        scheme=https
    fi
    tmp=$(mktemp)
    render_tpl "$OG_TPL_DIR/vhost-www-redirect.tpl" "$tmp" \
        "SERVER_NAME=$domain" \
        "WWW_NAME=$www_name" \
        "WWW_SCHEME=$scheme" \
        "NGINX_SNIPPET_DIR=$NGINX_SNIPPET_DIR"
    # 站点已有证书时追加裸域的 443 跳转块：证书同时覆盖裸域与 www，
    # 没有 443 块时 https://裸域 会落到 443 default_server 被
    # ssl_reject_handshake 拒绝（连握手都建立不了，比 404 更难排查）。
    if [[ $scheme == https ]] && declare -F https_site_cert_paths >/dev/null 2>&1 \
       && https_site_cert_paths "$fd" && [[ -n $HTTPS_SITE_CERT && -n $HTTPS_SITE_KEY ]]; then
        local tmp2
        tmp2=$(mktemp)
        render_tpl "$OG_TPL_DIR/vhost-www-redirect-https.tpl" "$tmp2" \
            "SERVER_NAME=$domain" \
            "WWW_NAME=$www_name" \
            "SSL_FULLCHAIN=$HTTPS_SITE_CERT" \
            "SSL_KEY=$HTTPS_SITE_KEY" \
            "NGINX_SNIPPET_DIR=$NGINX_SNIPPET_DIR"
        cat "$tmp2" >>"$tmp"
        rm -f "$tmp2"
    fi
    safe_install "$tmp" "$target" 0644
    rm -f "$tmp"
    log_info "已生成裸域跳转：${domain} → ${scheme}://${www_name}（${target}）"
    # 解析状态在建站时就给出来：跳转块本身合法，但 www 打不开时
    # 访问裸域会被送到一个不存在的主机上，用户只看到「打不开」而没有线索。
    if declare -F ws_domain_resolves >/dev/null 2>&1 && ! ws_domain_resolves "$www_name"; then
        log_warn "${www_name} 当前无法解析：裸域跳转已生成，但目标主机打不开"
        log_warn "  补好 ${www_name} 的 A/AAAA 记录后即生效；若开了 HTTPS，签发时也会要求它可解析"
    fi
    return 0
}

vhost_ensure_root() {
    local domain=$1 root=$2 fresh=0
    if [[ ! -d $root ]]; then
        mkdir -p "$root" || die "无法创建站点目录：$root"
        fresh=1
    fi
    if (( fresh )); then
        local index="$root/index.html"
        if [[ ! -e $index ]]; then
            cat > "$index" <<'EOF'
<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8"><title>OneGhost</title></head>
<body><h1>It works.</h1><p>该站点由 OneGhost 创建。请替换 index.html / 部署你的应用。</p></body></html>
EOF
            log_info "已生成默认首页（未覆盖任何已有文件）：$index"
        fi
        chown -R "$RUN_USER:$RUN_GROUP" "$root"
        chmod 755 "$root"
    fi
    # 用户已有目录只接管 Nginx 配置，不递归也不改顶层属主/权限；
    # 否则 --root 指向共享目录时会悄悄改变别人的文件归属。
    # ACME 同理：只改 acme-challenge 子目录，且必须落在允许的站点目录根下。
    # 与 nginx 阶段同一把尺子：值不合法就中止，避免带着坏配置继续往下走。
    ws_guard_acme_webroot "$ACME_WEBROOT" \
        || die "ACME_WEBROOT 不合法：$ACME_WEBROOT（见上面的 [ERROR]）。请改成 /data/wwwroot、/var/www、/www/wwwroot、/srv/www、/usr/share/nginx/html 及其子目录"
    mkdir -p "$ACME_WEBROOT/.well-known/acme-challenge"
    chown -R "$RUN_USER:$RUN_GROUP" "$ACME_WEBROOT/.well-known/acme-challenge" 2>/dev/null || true
    if (( fresh )); then
        log_info "站点目录：$root（属主 $RUN_USER:$RUN_GROUP）"
    else
        log_info "站点目录已存在，保留原有属主与权限：$root"
    fi
    # 托管 nginx.service 的 ProtectHome 渲染时只看 WEB_ROOT_BASE；用 --root
    # 把站点指到 /home、/root 下时 unit 若仍是 true，该目录对 nginx 完全不可见。
    case ${root%/} in
        /home|/home/*|/root|/root/*)
            log_warn "站点目录在 ProtectHome 保护范围内：$root"
            log_warn '  若 systemctl cat nginx 的 ProtectHome=true，该站点会 403/404；'
            log_warn '  处理：sudo systemctl edit nginx 加入 [Service] ProtectHome=false 后 systemctl restart nginx'
            ;;
    esac
}

# PHP 内存上限换算成 MB（256M / 1G / 512K）；非法值回落 256M
vhost_php_limit_mb() {
    local v=${1:-256M} n u
    [[ $v =~ ^([0-9]+)([GgMmKk]?)$ ]] || { printf '256'; return 0; }
    n=${BASH_REMATCH[1]}; u=${BASH_REMATCH[2],,}
    case $u in
        g) n=$(( n * 1024 )) ;;
        k) n=$(( (n + 1023) / 1024 )) ;;
    esac
    (( n < 16 )) && n=16
    printf '%s' "$n"
}

# FPM dynamic 进程池参数：默认 2/1/4，可用 PHP_FPM_* 覆盖。
# 必须满足 min_spare ≤ start_servers ≤ max_spare 且 max_spare ≤ max_children，
# 否则 php-fpm -t 会直接拒绝配置；这里统一收口，避免站点多时写出坏配置。
vhost_php_pm_sizes() {
    local max_children=${1:-4}
    local start=${PHP_FPM_START_SERVERS:-2}
    local min=${PHP_FPM_MIN_SPARE_SERVERS:-1}
    local maxs=${PHP_FPM_MAX_SPARE_SERVERS:-4}
    [[ $max_children =~ ^[0-9]+$ ]] && (( max_children > 0 )) || max_children=4
    [[ $start =~ ^[0-9]+$ ]] || start=2
    [[ $min =~ ^[0-9]+$ ]] || min=1
    [[ $maxs =~ ^[0-9]+$ ]] || maxs=4
    (( maxs < min )) && maxs=$min
    (( start < min )) && start=$min
    (( start > maxs )) && start=$maxs
    (( maxs > max_children )) && maxs=$max_children
    (( min > maxs )) && min=$maxs
    (( start > maxs )) && start=$maxs
    printf '%s %s %s\n' "$start" "$min" "$maxs"
}

# 已存在的脚本托管 pool 数（用于把 FPM 总预算均摊到各站点）
vhost_php_pool_count() {
    local phpver=$1 dir f n=0
    dir=$(php_pool_dir "$phpver")
    for f in "$dir"/*.conf; do
        [[ -f $f ]] || continue
        grep -qF "$MANAGED_MARKER" "$f" 2>/dev/null && n=$((n + 1))
    done
    printf '%s' "$n"
}

# 单个 pool 的 pm.max_children：可用内存 60% 均摊到各 pool，
# 每个进程按 memory_limit + 常驻开销估算，避免站点变多后集体 OOM。
vhost_php_max_children() {
    local pools=${1:-1}
    local mem_mb limit_mb overhead=${PHP_FPM_CHILD_OVERHEAD_MB:-24}
    local usable per_pool children
    # 显式覆盖：高并发站点按实测 RSS 设 20/30 往往比按 memory_limit 保守推导
    # 更合理（后者会把 256M 上限当成每个进程的常驻内存，实际常见 20-40MB）。
    # 每个 pool 使用同一上限；总内存仍由 vhost_php_budget_check 告警。
    local override=${PHP_FPM_MAX_CHILDREN:-auto}
    if [[ $override != auto && $override =~ ^[0-9]+$ ]] && (( 10#$override >= 1 )); then
        (( 10#$override > 200 )) && override=200
        printf '%s' "$((10#$override))"; return 0
    fi
    (( pools > 0 )) || pools=1
    mem_mb=$(awk '/MemTotal/{print int($2/1024)}' "${OG_MEMINFO_FILE:-/proc/meminfo}" 2>/dev/null || printf 1024)
    [[ $mem_mb =~ ^[0-9]+$ ]] || mem_mb=1024
    (( mem_mb > 0 )) || mem_mb=1024
    limit_mb=$(vhost_php_limit_mb "${PHP_MEMORY_LIMIT:-256M}")
    usable=$(( mem_mb * 60 / 100 ))
    per_pool=$(( usable / pools ))
    # 按「常驻」而不是 memory_limit 估算：独立 PHP-FPM 进程很少把 memory_limit
    # 用满（实测常见 20-40MB），按上限推导会把 4G 机器压到 4 个进程，并发直接
    # 卡死。memory_limit 是单请求上限，不是常驻内存；真正的硬约束仍由
    # vhost_php_budget_check 按 memory_limit 报预算告警。
    local resident=${PHP_FPM_CHILD_RSS_MB:-48}
    [[ $resident =~ ^[0-9]+$ ]] && (( 10#$resident >= 8 )) || resident=48
    children=$(( per_pool / (resident + overhead) ))
    (( children < 4 )) && children=4
    (( children > 50 )) && children=50
    printf '%s' "$children"
}

# 累计 FPM 预算：把各托管 pool 的 pm.max_children 换算成内存占用。
# 超过 MemTotal 60% 只告警、不中止（站点多时仍允许先跑起来，再按提示调整）。
# 结果记录在 VHOST_PHP_BUDGET_TOTAL_MB / VHOST_PHP_BUDGET_LIMIT_MB，供调用方展示。
#
# 口径必须与 vhost_php_max_children 一致：都按「常驻 RSS + 开销」估算。
# 曾经这里用 memory_limit + 开销（3.5G 机器 29 个 worker × 280MB = 8120MB），
# 而分配按 48MB 算出 29，两处口径打架，导致任何站点都会报「必然 OOM」的假警告。
vhost_php_budget_check() {
    local phpver=${1:-} dir f n mem_mb limit_mb resident overhead per peak_per
    local total=0 budget=0 pools=0 peak=0
    dir=$(php_pool_dir "$phpver")
    [[ -d $dir ]] || return 0
    mem_mb=$(awk '/MemTotal/{print int($2/1024)}' "${OG_MEMINFO_FILE:-/proc/meminfo}" 2>/dev/null || printf 0)
    [[ $mem_mb =~ ^[0-9]+$ ]] && (( mem_mb > 0 )) || mem_mb=1024
    limit_mb=$(vhost_php_limit_mb "${PHP_MEMORY_LIMIT:-256M}")
    resident=${PHP_FPM_CHILD_RSS_MB:-48}
    [[ $resident =~ ^[0-9]+$ ]] && (( 10#$resident >= 8 )) || resident=48
    overhead=${PHP_FPM_CHILD_OVERHEAD_MB:-24}
    # 常驻口径：判定是否超预算；理论上限口径：只做信息提示，不据此告警。
    per=$(( resident + overhead ))
    peak_per=$(( limit_mb + overhead ))
    for f in "$dir"/*.conf; do
        [[ -f $f ]] || continue
        grep -qF "$MANAGED_MARKER" "$f" 2>/dev/null || continue
        n=$(awk -F'=' '$1 ~ /^pm\.max_children[[:space:]]*$/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$f")
        [[ $n =~ ^[0-9]+$ ]] || continue
        total=$(( total + n * per ))
        peak=$(( peak + n * peak_per ))
        pools=$(( pools + 1 ))
    done
    budget=$(( mem_mb * 60 / 100 ))
    VHOST_PHP_BUDGET_TOTAL_MB=$total
    VHOST_PHP_BUDGET_LIMIT_MB=$budget
    VHOST_PHP_BUDGET_PEAK_MB=$peak
    (( pools > 0 )) && log_info "PHP-FPM 累计分配：${pools} 个托管 pool × 每进程约 ${per}MB（常驻 ${resident}MB + 开销 ${overhead}MB）≈ ${total}MB（MemTotal 60% 上限 ${budget}MB）"
    # 理论上限只做一句信息：所有进程同时打满 memory_limit 才会到这个量级，
    # 不是判据，也不该在每次建站时报警。
    (( pools > 0 && peak > total )) && log_debug "PHP-FPM 理论峰值（全部进程打满 memory_limit）：${peak}MB"
    if (( total > budget )); then
        log_warn "PHP-FPM 常驻预算超限：约 ${total}MB > MemTotal 60%（${budget}MB）"
        log_warn "  按每进程 ${per}MB（常驻 ${resident}MB）估算；请减少站点、降 PHP_FPM_CHILD_RSS_MB / PHP_MEMORY_LIMIT 或增加内存"
        (( peak > total )) && log_warn "  若全部进程同时打满 memory_limit（256M）理论上限约 ${peak}MB，极端情况下会 OOM"
    fi
    return 0
}

# 站点增减后重算所有托管 pool，保持总预算不随站点数线性膨胀
vhost_php_rebalance_pools() {
    local phpver=$1 dir f total children cur tmp
    dir=$(php_pool_dir "$phpver")
    total=$(vhost_php_pool_count "$phpver")
    (( total > 0 )) || return 0
    children=$(vhost_php_max_children "$total")
    for f in "$dir"/*.conf; do
        [[ -f $f ]] || continue
        grep -qF "$MANAGED_MARKER" "$f" 2>/dev/null || continue
        cur=$(awk -F'=' '$1 ~ /^pm\.max_children[[:space:]]*$/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$f")
        [[ $cur == "$children" ]] && continue
        tmp=$(mktemp)
        # max_children 缩小时必须同步钳制 max_spare_servers（≤ max_children），
        # 否则用户调大过 PHP_FPM_MAX_SPARE_SERVERS 后 php-fpm -t 直接拒绝配置。
        awk -v v="$children" '
            /^[[:space:]]*pm\.max_children[[:space:]]*=/ { print "pm.max_children = " v; next }
            /^[[:space:]]*pm\.max_spare_servers[[:space:]]*=/ {
                if (($3 + 0) > v) { print "pm.max_spare_servers = " v; next }
            }
            { print }' "$f" >"$tmp"
        safe_install "$tmp" "$f" 0644
        rm -f "$tmp"
        log_info "FPM 预算重算：$f pm.max_children ${cur:-?} → $children（共 $total 个托管 pool）"
    done
    vhost_php_budget_check "$phpver"
}

# 按站点当前状态重渲染独立 FPM pool（HTTPS 开关变化后必须重跑，否则
# session.cookie_secure 与真实的监听方式不一致）。复用发行版默认 pool 的站点不动。
vhost_refresh_site_pool() {
    local domain=$1 root phpver use_pool='' pool
    local fd
    [[ -n $domain ]] || return 0
    fd=$(vhost_file_domain "$domain")
    # 站点根目录与 PHP 版本以状态里的记录为准（HTTPS 流程里没有这两个变量）
    root=$(state_get "vhost-${fd}-root" 2>/dev/null || printf '')
    phpver=$(state_get "vhost-${fd}-phpver" 2>/dev/null || printf '')
    use_pool=$(state_get "vhost-${fd}-php-pool" 2>/dev/null || printf '')
    [[ -n $root && -n $phpver && $use_pool == yes ]] || return 0
    php_fpm_present "$phpver" || {
        log_warn "PHP ${phpver} FPM 不可用：跳过 pool 刷新（$domain）"
        return 0
    }
    vhost_php_setup "$domain" "$root" "$phpver" yes >/dev/null || {
        log_warn "刷新 $domain 的 PHP-FPM pool 失败，请检查 PHP 配置后重跑 vhost"
        return 1
    }
    log_info "已按当前 HTTPS 状态刷新 $domain 的 PHP-FPM pool（session.cookie_secure）"
    return 0
}

# 站点当前是否已启用 HTTPS：看托管的 vhost 里有没有 443 监听。
# 用于给「HTTPS 站点」的 FPM pool 注入 session.cookie_secure：
# 会话 cookie 不带 Secure 时，会把明文 HTTP 通道上的 cookie 一起发出去。
vhost_site_https_enabled() {
    local fd=${1:-} conf line rest
    [[ -n $fd ]] || return 1
    conf=$(vhost_conf_path "$fd" 2>/dev/null) || return 1
    [[ -f $conf ]] || return 1
    # 纯 bash 解析：BSD grep 对「.*:443 在行尾」匹配不稳定（GNU 能过、FreeBSD/macOS 过不了），
    # 中文 locale 下 [[:space:]] 也不可靠，所以不依赖 grep -E。
    while IFS= read -r line; do
        line=${line#"${line%%[![:space:]]*}"}
        rest=${line#listen}
        [[ $rest != "$line" ]] || continue          # 不是 listen 行
        rest=${rest#"${rest%%[![:space:]]*}"}       # 去掉 listen 后的空白
        # 端口部分正好是 443：`listen 443 ssl;`、`listen [::]:443 ssl;`、
        # `listen 127.0.0.1:443 ssl;` 都要认，但不能命中 8443 / 4430。
        case $rest in
            443|443" "*|443";"*) return 0 ;;
            *:443|*:443" "*|*:443";"*) return 0 ;;
        esac
    done <"$conf"
    return 1
}

# 生成站点级 PHP-FPM 配置；返回使用的 socket 路径
vhost_php_setup() {
    local domain=$1 root=$2 phpver=$3 use_pool=$4 fd etc socket
    VHOST_PHP_FRAG=''
    fd=$(vhost_file_domain "$domain")
    etc=$(dirname "$NGINX_CONF")

    if ! php_fpm_present "$phpver"; then
        log_warn "未找到 PHP ${phpver} FPM，站点将按纯静态生成（稍后可执行 install --with php 后重跑 vhost）"
        return 1
    fi

    if [[ $use_pool == yes ]]; then
        socket=$(php_socket_path "$fd" "$phpver")
        local tmp pool_file max_children pools secure_line=''
        local start_servers min_spare max_spare
        # 慢请求阈值：必须正整数秒（request_slowlog_timeout 只接受整数 + 单位）
        local pool_slow_timeout=${PHP_FPM_SLOW_TIMEOUT:-5}
        [[ $pool_slow_timeout =~ ^[0-9]+$ ]] && (( pool_slow_timeout > 0 )) || {
            log_warn "PHP_FPM_SLOW_TIMEOUT 不是合法秒数（${PHP_FPM_SLOW_TIMEOUT:-}），回退为 5"
            pool_slow_timeout=5
        }
        pool_file="$(php_pool_dir "$phpver")/${fd}.conf"
        # 站点已托管过 pool 时，这个文件本身已经算在 pool_count 里，不能再 +1，
        # 否则「重跑 vhost / site set」会按多一个站点算出偏小的值，写完立刻被
        # rebalance 改回去 —— 一次操作两次写入、两次备份（真机日志可见 14 → 29）。
        pools=$(vhost_php_pool_count "$phpver")
        [[ -f $pool_file ]] || pools=$(( pools + 1 ))
        max_children=$(vhost_php_max_children "$pools")
        read -r start_servers min_spare max_spare <<<"$(vhost_php_pm_sizes "$max_children")"
        # 站点已有 HTTPS 时强制 cookie 只走加密通道；纯 HTTP 站点不能设，否则登录态失灵
        if vhost_site_https_enabled "$fd"; then
            secure_line='php_admin_flag[session.cookie_secure] = on'
        fi
        tmp=$(mktemp)
        render_tpl "$OG_TPL_DIR/php-fpm-pool.conf.tpl" "$tmp" \
            "POOL_NAME=$fd" \
            "RUN_USER=$RUN_USER" \
            "RUN_GROUP=$RUN_GROUP" \
            "PHP_SOCKET=$socket" \
            "WEB_ROOT=${root%/}" \
            "PM_MAX_CHILDREN=$max_children" \
            "PM_START_SERVERS=$start_servers" \
            "PM_MIN_SPARE_SERVERS=$min_spare" \
            "PM_MAX_SPARE_SERVERS=$max_spare" \
            "SESSION_SECURE_LINE=$secure_line" \
            "POOL_NAME_SHORT=$fd" \
            "PHP_SLOW_TIMEOUT=$pool_slow_timeout"
        local rc=0
        safe_install "$tmp" "$pool_file" 0644 || rc=$?
        rm -f "$tmp"
        if (( rc != 0 )) || [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
            if [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
                log_error "站点 PHP-FPM pool 被用户自定义文件挡住：$pool_file"
                log_error "  处理：删掉该文件重跑，或手工合并 pool 配置；参考模板：$pool_file.oneghost.dist"
            else
                log_error "站点 PHP-FPM pool 写入失败：$pool_file（rc=$rc）"
            fi
            return 1
        fi
        log_info "独立 PHP-FPM pool：$pool_file（socket=$socket，pm.max_children=$max_children，共 $pools 个托管 pool）"
        vhost_php_rebalance_pools "$phpver"
    else
        case ${OS_FAMILY:-debian} in
            debian) socket="/run/php/php${phpver}-fpm.sock" ;;
            *)      socket=/run/php-fpm/www.sock ;;
        esac
        log_warn "复用发行版默认 pool：$socket —— 无独立 FPM 池，丢失 open_basedir 与进程级隔离（同机任一 PHP 站点可读取其它站点文件）；生产建议 --php-pool yes"
    fi

    # fastcgi location 片段（单行 include 引入，避免多行模板替换）
    local frag="$NGINX_SNIPPET_DIR/php-${fd}.conf" t
    t=$(mktemp)
    render_tpl "$OG_TPL_DIR/php-location.conf.tpl" "$t" \
        "PHP_SOCKET=$socket" \
        "NGINX_ETC=$etc"
    local rc=0
    safe_install "$t" "$frag" 0644 || rc=$?
    rm -f "$t"
    if (( rc != 0 )) || [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
        if [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
            log_error "PHP 站点片段被用户自定义文件挡住：$frag"
            log_error "  该文件非脚本托管，脚本不覆盖；但 PHP 转发片段写不进去，站点无法执行 PHP。"
            log_error "  处理：删掉该文件重跑，或手工合并 fastcgi 配置；参考模板：$frag.oneghost.dist"
        else
            log_error "PHP 站点片段写入失败：$frag（rc=$rc）"
        fi
        return 1
    fi

    # 校验 FPM 配置后再 reload，避免把 PHP 全部站点打挂
    local fpmbin unit
    # 用 lib/php.sh 的统一入口而不是裸 command -v：
    # （a）版本布局差异集中在一处（RHEL 系是 php-fpm，Debian 系是 php8.4-fpm）
    # （b）离线测试能通过覆盖 php_fpm_bin 隔离掉宿主真实二进制
    #     —— 否则测试会真的执行 `php-fpm -t`，拿测试造的配置去校验必然失败，
    #     表现为「站点重建后未启用 PHP（疑似降级为静态）」（实测 Rocky）
    if declare -F php_fpm_bin >/dev/null 2>&1; then
        fpmbin=$(php_fpm_bin "$phpver" 2>/dev/null) || fpmbin=''
    else
        fpmbin=$(command -v "php-fpm${phpver}" 2>/dev/null || command -v php-fpm 2>/dev/null || printf '')
    fi
    if [[ -n $fpmbin ]]; then
        if ! "$fpmbin" -t >>"$OG_LOG" 2>&1; then
            log_error 'php-fpm -t 校验失败'
            return 1
        fi
        unit=$(php_fpm_unit "$phpver")
        service_ctl enable-reload "$unit"
    else
        log_warn '未找到 php-fpm 二进制，跳过 FPM 配置校验（请手工确认）'
    fi
    VHOST_PHP_FRAG=$frag
    return 0
}

# 该站点当前是否为 PHP 站点：状态记录优先，其次看现有 vhost 是否引用 PHP 片段。
# 用于阻止「目标 PHP 不可用 → 静默降级为静态」，那会让线上应用直接 404 / 泄露源码。
vhost_php_site_in_use() {
    local fd=$1 conf rec
    rec=$(state_get "vhost-${fd}-php" 2>/dev/null || printf '')
    [[ -n $rec ]] && return 0
    [[ $(state_get "vhost-${fd}-static" 2>/dev/null || printf '') == 0 ]] && return 0
    conf=$(vhost_conf_path "$fd")
    [[ -f $conf ]] && grep -qF "php-${fd}.conf" "$conf" && return 0
    return 1
}

# ---------------------------------------------------------------------------
# 修正站点目录属主（--fix-owner）
# ---------------------------------------------------------------------------
# 建站时把目录 chown 成 www:www 是对的（Nginx / PHP-FPM 都以该身份运行），
# 但日常两种操作会把它弄坏，而且坏了之后表现为「站点 500 / 上传失败」，
# 用户很难联想到是属主问题：
#   1) 用 sudo / root 上传文件 —— 新文件属主是 root:root，PHP 写不进去
#   2) 用普通账号解压 tar    —— 保持包内属主，同样不对
# vhost_add 对「已存在的目录」故意不递归改属主（避免悄悄改别人的文件归属），
# 所以需要一个显式动作来修。
vhost_fix_owner() {
    local domain=${1:-} root=${2:-} fd dry=0
    if [[ -z $domain ]]; then
        log_error '需要 --domain 指定要修正属主的站点'
        return 1
    fi
    fd=${domain//\*/wildcard}
    vhost_validate_domain "$domain" >/dev/null 2>&1 || {
        log_error "域名格式不正确：$domain"; return 1; }
    [[ -n $root ]] || root=$(state_get "vhost-${fd}-root" 2>/dev/null || printf '')
    [[ -n $root ]] || root="${WEB_ROOT_BASE}/${fd}"
    if [[ ! -d $root ]]; then
        log_error "站点目录不存在：$root（先用 vhost --domain $domain 建站）"
        return 1
    fi
    # 与 vhost_add 相同的红线：绝不接受 / 或系统目录
    case ${root%/} in
        ''|/|/etc|/usr|/var|/root|/home|/boot|/bin|/sbin|/lib|/lib64|/opt|/proc|/sys|/dev)
            log_error "拒绝修正该路径：$root（可能是系统目录）"; return 1 ;;
    esac
    [[ $DRY_RUN -eq 1 ]] && dry=1

    log_step "修正站点目录属主：$root → ${RUN_USER}:${RUN_GROUP}"
    if (( dry )); then
        # 先列出会被改动的条目数量，让人对影响范围有概念
        local n
        n=$(find "$root" \( -user "$RUN_USER" -a -group "$RUN_GROUP" \) -prune -o -print 2>/dev/null | wc -l | tr -d ' ')
        log_info "[dry-run] 需要修正的条目约 ${n:-?} 个；实际执行会 chown -R ${RUN_USER}:${RUN_GROUP} $root"
        return 0
    fi

    local before
    before=$(find "$root" \( -user "$RUN_USER" -a -group "$RUN_GROUP" \) -prune -o -print 2>/dev/null | wc -l | tr -d ' ')
    if ! chown -R "$RUN_USER:$RUN_GROUP" "$root" 2>/dev/null; then
        log_error "chown 失败：$root（可能跨了只读文件系统，或含不可改的文件）"
        log_error "  可手工执行：sudo chown -R ${RUN_USER}:${RUN_GROUP} ${root}"
        return 1
    fi
    log_info "属主已修正：${before} 个条目改为 ${RUN_USER}:${RUN_GROUP}"

    # 顶层目录补 755：上传时若被改成 700，Nginx worker（同为 www）虽然能进，
    # 但从上层挂载/备份进程可能进不去。只调顶层，不递归改模式——
    # 递归改模式会破坏用户设置的 644/600（比如配置文件应保持 600）。
    chmod 755 "$root" 2>/dev/null || true
    log_info '顶层目录权限已设为 755（文件权限未动）'
    log_info "如需让某个上传目录可写：把该目录本身 chown 给 ${RUN_USER}（只影响那一个目录）"
    log_info "想让站点目录归你自己（便于直接编辑 / git pull）：见 README「站点目录属主与上传方式」"
    return 0
}

vhost_add() {
    # db_names：该站点用到的数据库（逗号分隔），仅作记录，供 site export --with-db 取默认值。
    # 留空时沿用该站点已记录的库名，重跑 vhost 不会把它清掉。
    local domain=$1 root=$2 phpver=$3 no_php=${4:-0} use_pool=${5:-yes} rewrite=${6:-} db_names=${7:-}
    progress_step "创建站点：$domain"
    vhost_validate_domain "$domain"
    # --root 会被 mkdir -p + chown -R：指到 /etc 或 / 后果不可逆，动系统之前先拦
    if declare -F ws_guard_site_root >/dev/null 2>&1; then
        ws_guard_site_root "$root" "${WEB_ROOT_BASE:-}" || die "站点根目录不安全：$root"
    fi
    local fd; fd=$(vhost_file_domain "$domain")
    local prev_phpver=''
    prev_phpver=$(state_get "vhost-${fd}-phpver" 2>/dev/null || printf '')
    # 未显式指定时沿用该站点已记录的预设：重跑 vhost 不应把 ThinkPHP 改回默认。
    [[ -n $rewrite ]] || rewrite=$(state_get "vhost-${fd}-rewrite")
    rewrite=$(vhost_rewrite_normalize "$rewrite") || rewrite=$(vhost_rewrite_default)
    [[ $no_php -eq 1 ]] && rewrite=none
    # 预演要能在「还没装 Nginx」的机器上跑完：二进制检查放到 dry-run 之后，
    # 并且不创建站点目录、不写 pool / vhost。
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        local rw_note=''
        (( no_php == 0 )) && rw_note="，伪静态=$rewrite"
        # 用字符串比较而不是 -eq：no_php 若为空或非数字，[[ -eq ]] 会把
        # "integer expression expected" 打到 stderr，还把日志行搅乱。
        local _static_note='否'
        [[ $no_php == 1 ]] && _static_note='是'
        log_info "[dry-run] 将创建站点 $domain（根目录 $root，PHP=${phpver}，纯静态=${_static_note}${rw_note}）"
        return 0
    fi
    [[ -x $NGINX_BIN ]] || die 'Nginx 尚未安装，请先执行 install --with nginx'
    declare -F syssec_firewall_open_web >/dev/null 2>&1 && syssec_firewall_open_web || true
    local etc conf frag php_include="# 静态站点：未启用 PHP"
    local index_line try_line
    etc=$(dirname "$NGINX_CONF")
    conf=$(vhost_conf_path "$fd")
    local mark=${#OG_CHANGED_DST[@]}

    if [[ $no_php -eq 1 ]]; then
        log_info '按参数生成纯静态站点'
    fi

    # 主域名解析检查：建站本身不依赖 DNS，但用户装完第一件事就是访问它。
    # 解析没配好时表现为「站点建好了但打不开」，很容易被误判成 Nginx / PHP 故障。
    # 这里只提示不拦截——内网 / hosts 测试、先建站后改 NS 都是正常用法。
    if declare -F ws_domain_resolves >/dev/null 2>&1; then
        # 此处 server_name 还没算出来（跳转开关在后面才判），先探业务主域名。
        # 启用裸域跳转时，www 的解析会在生成跳转块时单独再查一次。
        local _probe=$domain
        if ! ws_domain_resolves "$_probe"; then
            log_warn "${_probe} 当前无法解析到任何地址"
            log_warn "  站点仍会正常生成；若浏览器打不开，先确认该域名的 A/AAAA 记录已指向本机"
            log_warn "  内网 / 本地测试可改 hosts：把 ${_probe} 指向本机 IP"
        else
            log_debug "${_probe} 解析正常"
        fi
    fi

    vhost_ensure_root "$domain" "$root"
    declare -F syssec_selinux_label_root >/dev/null 2>&1 && syssec_selinux_label_root "$root" || true
    # 所有站点（含纯静态）都生成自定义伪静态说明文件；已存在则原样保留。
    vhost_rewrite_custom_setup "$fd"

    if [[ $no_php -ne 1 ]]; then
        # 已存在的 PHP 站点：目标版本的 FPM 不可用时拒绝降级，避免线上应用被打成静态
        if vhost_php_site_in_use "$fd" && ! php_fpm_present "$phpver"; then
            die "站点 $domain 当前是 PHP 站点，但目标 PHP ${phpver} 的 FPM 不可用：已拒绝降级为静态。请先安装 PHP ${phpver}（install --with php --php-version ${phpver}），或确需静态站点时显式传 --static（会先备份现有配置）"
        fi
        frag=''
        if vhost_php_setup "$domain" "$root" "$phpver" "$use_pool"; then
            frag=$VHOST_PHP_FRAG
        else
            if vhost_php_site_in_use "$fd"; then
                rollback_since "$mark"
                die "站点 $domain 的 PHP ${phpver} 配置生成失败：已拒绝降级为静态并回滚本次写入；请修复 PHP FPM 后重试"
            fi
            log_warn 'PHP 配置不可用，自动降级为静态站点'
            frag=""
            no_php=1
            rewrite=none
        fi
        # 路径必须仍是「单行、绝对路径、以 .conf 结尾」。结果改走全局变量后，
        # 函数自身的 stdout 已不会污染它；这里保留格式校验，防止状态/外部赋值
        # 把坏路径拼进 include（坏配置会被 nginx -t 拦下，表现为建站失败）。
        if [[ $no_php -ne 1 && -n $frag ]] \
           && ! [[ $frag =~ ^/[^[:space:]]*[.]conf$ ]]; then
            log_error "PHP 片段路径异常（可能被其它输出污染）：${frag//$'\n'/ | }"
            # 已有 PHP 站点绝不能因为这种内部错误被打成静态：静默失去 PHP 比建站
            # 失败更糟（应用 502 / 白屏，用户不知道发生了什么）。按失败回滚处理。
            if vhost_php_site_in_use "$fd"; then
                rollback_since "$mark"
                # die 只 return，不会终止脚本：必须显式 return 才能跳出本函数，
                # 否则会继续往下走到「降级为静态」把已有 PHP 站点打坏
                # （实测：日志已打印拒绝降级，站点却仍被降级）。
                die "站点 $domain 是 PHP 站点，但 PHP 片段路径异常：已回滚本次写入，原配置保持不变"
                return 1
            fi
            log_warn '新站点：PHP 片段路径异常，按静态站点生成（稍后可用 vhost 重试）'
            frag=""
            no_php=1
            rewrite=none
        fi
    else
        frag=""
    fi

    if [[ $no_php -ne 1 && -n $frag ]]; then
        php_include="include $frag;"
        index_line="index index.php index.html index.htm;"
        try_line=$(vhost_rewrite_setup "$fd" "$rewrite")
        log_info "伪静态规则：$rewrite"
    else
        index_line="index index.html index.htm;"
        try_line='try_files $uri $uri/ =404;'
    fi

    # 裸域跳 www：业务块改用 www.域名，另起一个块做 301。
    # server_name 决定业务落在哪个主机名，跳转块负责把裸域送过来。
    # 注意：set -u 下 ${OPT[key]:-} 对关联数组「不存在的键」仍会报 unbound，
    # 必须先判断键存在。实测这一处让所有 vhost 建站直接失败。
    local www_redirect=''
    [[ -v OPT[www_redirect] ]] && www_redirect=${OPT[www_redirect]}
    local server_name=$domain
    [[ $domain == \*.* ]] && server_name=$domain
    if vhost_www_redirect_enabled "$fd" "$www_redirect"; then
        case $domain in
            www.*|\*.*) ;;          # 已经是 www / 泛域名，跳过
            *.*.*)      ;;          # 三级以上域名，跳过
            *.*)        server_name="www.${domain}" ;;
        esac
    fi
    if declare -F https_site_cert_paths >/dev/null 2>&1 \
       && https_site_cert_paths "$fd" \
       && { [[ ! -f $conf ]] || grep -qF "$MANAGED_MARKER" "$conf"; }; then
        # 站点已开 HTTPS：重跑 vhost 只更新 PHP/静态/伪静态，证书不重签，
        # 同时把 80→443 跳转和 443 server 一起按新参数重建。
        log_info '站点已启用 HTTPS：按新参数重建 80→443 配置（证书不重签）'
        https_render_ssl_params
        # 第一个参数是 server_name：启用裸域跳转时它已是 www.域名，
        # 证书仍然覆盖两个主机名（https 签发时会同时申请 www）。
        if ! https_render_conf_files "$server_name" "$fd" "$conf" "$HTTPS_SITE_CERT" "$HTTPS_SITE_KEY" \
                "$root" "$php_include" "$index_line" "$try_line"; then
            rollback_since "$mark"
            die "站点 $domain 的 HTTPS 配置未能写入（目标可能是用户自定义文件）：本次动作已回滚"
        fi
    else
        # 已是 HTTPS 但证书文件缺失：绝不回退成 HTTP 覆盖，否则 443 会被整段删掉。
        if [[ -f $conf ]] && grep -qE 'listen[[:space:]]+443' "$conf"; then
            die "站点 $domain 已是 HTTPS，但证书元数据/证书文件不可用：请先执行 https --domain $domain 修复证书；脚本不会用 HTTP 配置覆盖 443"
        fi
        local tmp; tmp=$(mktemp)
        render_tpl "$OG_TPL_DIR/vhost-http.tpl" "$tmp" \
            "SERVER_NAME=$server_name" \
            "FILE_DOMAIN=$fd" \
            "WEB_ROOT=$root" \
            "NGINX_ETC=$etc" \
            "NGINX_SNIPPET_DIR=$NGINX_SNIPPET_DIR" \
            "NGINX_LOG_DIR=$NGINX_LOG_DIR" \
            "PHP_INCLUDE=$php_include" \
            "INDEX_LINE=$index_line" \
            "TRY_FILES_LINE=$try_line"
        local _rc=0
        safe_install "$tmp" "$conf" 0644 || _rc=$?
        rm -f "$tmp"
        if (( _rc != 0 )) || [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
            rollback_since "$mark"
            die "站点 $domain 的 vhost 未能写入 $conf（目标可能是用户自定义文件，已保留 .oneghost.dist）：本次动作已回滚"
        fi
    fi

    # 裸域跳转块要在主配置落盘之后再生成：它需要读取主配置判断是否已开 HTTPS
    # （决定跳转到 http 还是 https）。
    if ! vhost_www_redirect_setup "$domain" "$fd" "$www_redirect" "$conf"; then
        rollback_since "$mark"
        die "站点 $domain 的裸域跳转配置生成失败，本次写入已回滚"
    fi

    if ! nginx_test_and_reload; then
        rollback_since "$mark"
        die "站点 $domain 配置校验失败，本次写入已回滚（原配置保持原样）"
    fi

    # 记录站点参数，供后续 https 动作复用同一套 PHP / 静态配置
    state_set "vhost-${fd}-root" "$root"
    state_set "vhost-${fd}-php" "${frag:-}"
    state_set "vhost-${fd}-static" "$no_php"
    state_set "vhost-${fd}-rewrite" "$rewrite"
    # 只记「是否启用」，不记具体值：重跑时仍以本次参数为准，参数缺省时才回落到记录
    if vhost_www_redirect_enabled "$fd" "$www_redirect"; then
        state_set "vhost-${fd}-www-redirect" yes
    else
        rm -f "$STATE_DIR/state/$(state_key "vhost-${fd}-www-redirect")" 2>/dev/null || true
    fi
    state_set "vhost-${fd}-phpver" "$phpver"
    state_set "vhost-${fd}-php-pool" "$use_pool"
    # 库名：显式给出则覆盖；未给出时保留已有记录（重跑 vhost / 改 PHP 版本不该丢）
    if [[ -n $db_names ]]; then
        db_names=${db_names// /}
        # --db auto：按域名生成库名并自动建库 / 建用户 / 授权
        if [[ $db_names == auto ]]; then
            db_names=$(db_site_default_name "$domain" 2>/dev/null || printf '')
            if [[ -n $db_names ]] && declare -F db_site_provision >/dev/null 2>&1; then
                db_site_provision "$domain" "$db_names" "$(db_site_default_name "$domain" 2>/dev/null | sed 's/_db$/_user/')" \
                    || log_warn "自动建库失败：站点仍已创建，可稍后手工建库或用 site set --db 登记"
            fi
        fi
        state_set "vhost-${fd}-db" "$db_names"
    else
        db_names=$(state_get "vhost-${fd}-db" 2>/dev/null || printf '')
    fi
    # 切换 PHP 版本或改为静态后，清掉旧版本里由本脚本托管的同名 pool：
    # 留着会让旧 FPM 继续监听已无站点使用的 socket，并占用进程 / 内存。
    if [[ -n $prev_phpver && $use_pool == yes ]] \
       && { [[ $no_php -eq 1 ]] || [[ $prev_phpver != "$phpver" ]]; }; then
        local oldpool oldunit newpool
        oldpool="$(php_pool_dir "$prev_phpver")/${fd}.conf"
        newpool="$(php_pool_dir "$phpver")/${fd}.conf"
        # RHEL 系（含 openEuler）的 pool 目录不按版本分，/etc/php-fpm.d 一个目录
        # 放所有版本。此时「旧 pool 路径」和「刚写的新 pool 路径」完全相同，
        # 继续删就会把刚生成的文件删掉 —— 实测日志里出现
        #   [ OK ] 已生成：/etc/php-fpm.d/localhost.conf
        #   [ OK ] 已移除旧 PHP 8.4 的站点 pool：/etc/php-fpm.d/localhost.conf
        # 同一路径先生成后删除，站点必然 502。
        # 路径相同时不能碰（见上面的说明）。
        if [[ $oldpool != "$newpool" ]] && [[ -f $oldpool ]] \
           && grep -qF 'Managed by oneghost' "$oldpool" 2>/dev/null; then
            if rm -f -- "$oldpool"; then
                log_info "已移除旧 PHP ${prev_phpver} 的站点 pool：$oldpool"
                oldunit=$(php_fpm_unit "$prev_phpver" 2>/dev/null || printf '')
                if [[ -n $oldunit ]] && php_fpm_present "$prev_phpver"; then
                    service_ctl reload "$oldunit"
                fi
            else
                log_warn "旧 pool 删除失败，请手工处理：$oldpool"
            fi
        fi
    fi
    log_info "站点已生效：http://${domain}  →  $root"
    log_info "配置文件：$conf（带托管标记；手工改动后请去掉首行以免被覆盖）"
}

vhost_list() {
    local f found=0 name fd extra www
    for f in "$NGINX_VHOST_DIR"/*.conf; do
        [[ -f $f ]] || continue
        name=$(grep -m1 -E '^\s*server_name\s+' "$f" 2>/dev/null | sed -E 's/.*server_name\s+([^;]+);.*/\1/')
        # 发行版 / remi 会在 conf.d 放 php-fpm.conf 之类无 server_name 的片段，不是站点
        [[ -n $name ]] || continue
        fd=$(basename "$f" .conf)
        extra=''
        # 裸域跳转：状态记录里是 yes 才展示，避免把没开跳转的站点也标出来
        www=$(state_get "vhost-${fd}-www-redirect" 2>/dev/null || printf '')
        if [[ $www == yes ]]; then
            # 顺带标出跳转目标当前是否可解析：生成跳转块不等于能跳通，
            # 用户排查「裸域打不开」时这一列能直接给出方向。
            if declare -F ws_domain_resolves >/dev/null 2>&1 \
               && ! ws_domain_resolves "$name"; then
                extra='  [裸域301→www·未解析]'
            else
                extra='  [裸域301→www]'
            fi
        fi
        printf '  %-28s %s%s\n' "$(basename "$f")" "$name" "$extra"
        found=1
    done
    (( found == 1 )) || return 1
}

# ---------------------------------------------------------------------------
# 站点管理：site list|show|set|remove
# 只接管首行带托管标记的 vhost；站点目录默认保留，--purge-dir 才删除。
# ---------------------------------------------------------------------------
VSITE_REMOVED=()
VSITE_BACKUPS=()

vhost_site_domain_from_fd() {
    local fd=${1:-}
    printf '%s' "${fd/#wildcard./*.}"
}

vhost_site_root_of() {
    local fd=$1 root
    root=$(state_get "vhost-${fd}-root" 2>/dev/null || printf '')
    [[ -n $root ]] || root="${WEB_ROOT_BASE%/}/$fd"
    printf '%s' "$root"
}

# 证书剩余天数；证书缺失或到期时间不可读时输出空并返回非 0
vhost_site_tls_days() {
    local fd=$1 cert end epoch
    cert=$(state_get "cert-${fd}-cert" 2>/dev/null || printf '')
    [[ -n $cert && -n ${SSL_DIR:-} ]] || cert="${SSL_DIR:-}/$fd/fullchain.pem"
    [[ -s $cert ]] || return 1
    end=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2-)
    [[ -n $end ]] || return 1
    epoch=$(date -d "$end" +%s 2>/dev/null || printf '')
    [[ -n $epoch ]] || return 1
    printf '%s' "$(( (epoch - $(date +%s)) / 86400 ))"
}

vhost_site_pool_used() {
    local fd=$1 rec phpver
    rec=$(state_get "vhost-${fd}-php-pool" 2>/dev/null || printf '')
    [[ -n $rec ]] && { printf '%s' "$rec"; return 0; }
    # 旧版本没有 php-pool 记录：按 pool 文件是否存在推断
    phpver=$(state_get "vhost-${fd}-phpver" 2>/dev/null || printf '')
    if [[ -n $phpver && -f "$(php_pool_dir "$phpver")/${fd}.conf" ]]; then
        printf 'yes'; return 0
    fi
    if [[ -f "/etc/php-fpm.d/${fd}.conf" ]]; then
        printf 'yes'; return 0
    fi
    printf 'no'
}

vhost_site_pool_files() {
    local fd=$1 ver
    ver=$(state_get "vhost-${fd}-phpver" 2>/dev/null || printf '')
    [[ -n $ver ]] && printf '%s\n' "$(php_pool_dir "$ver")/${fd}.conf"
    printf '%s\n' "/etc/php-fpm.d/${fd}.conf"
}

# ---------------------------------------------------------------------------
# site export --with-db：把站点用到的数据库一并打进归档
# ---------------------------------------------------------------------------
# 系统里没有任何「站点 ↔ 数据库」的映射（vhost 只记录根目录 / PHP / 伪静态），
# 所以库名必须由用户显式给出，不做猜测——猜错会导出错误的库或漏导。
# 库名允许逗号分隔多个；导出前逐个核验存在，任何一个不存在就整体中止，
# 避免生成「看着成功、实际缺库」的迁移包。

# 列出服务端上用户创建的库（排除系统库），用于导出前核验与报错提示
# 必须用 SQL 客户端（mysql/mariadb）而不是 mysqldump：dump 工具不认
# --batch/--skip-column-names 这类查询开关，调用必然失败、导出被整体中止。
_dbs_site_user_db_list() {
    local cli pass out rc=0
    cli=$(db_client_bin 2>/dev/null || printf '')
    [[ -n $cli ]] || return 1
    pass=$(db_cred_password 2>/dev/null || printf '')
    local -a args=(--batch --skip-column-names -e
        "SELECT schema_name FROM information_schema.schemata WHERE schema_name NOT IN ('information_schema','performance_schema','mysql','sys') ORDER BY schema_name")
    local sock
    sock=$(db_socket_opt 2>/dev/null || printf '')
    # shellcheck disable=SC2086
    if [[ -n $pass ]]; then
        out=$(MYSQL_PWD=$pass "$cli" --protocol=tcp -h127.0.0.1 -P "${DB_PORT:-3306}" \
            -uroot "${args[@]}" 2>/dev/null) || rc=$?
    else
        out=$("$cli" $sock --protocol=socket -uroot "${args[@]}" 2>/dev/null) || rc=$?
    fi
    (( rc == 0 )) || return 1
    printf '%s' "$out"
}

# 导出一个库到 <out>（gzip）；库不存在 / 导出失败返回非 0
_dbs_site_dump_one() {
    local dbname=${1:-} out=${2:-} dump pass sock rc=0
    [[ -n $dbname && -n $out ]] || return 1
    dump=$(db_dump_bin 2>/dev/null || printf '')
    [[ -n $dump ]] || { log_error '未找到 mariadb-dump / mysqldump，无法导出数据库'; return 1; }
    pass=$(db_cred_password 2>/dev/null || printf '')
    sock=$(db_socket_opt 2>/dev/null || printf '')
    if [[ -n $pass ]]; then
        MYSQL_PWD=$pass "$dump" --protocol=tcp -h127.0.0.1 -P "${DB_PORT:-3306}" -uroot \
            --single-transaction --quick --routines --events --triggers \
            --default-character-set=utf8mb4 --databases "$dbname" 2>>"${OG_LOG:-/dev/null}" \
            | gzip -c >"$out" || rc=$?
    else
        # shellcheck disable=SC2086
        "$dump" $sock --protocol=socket -uroot \
            --single-transaction --quick --routines --events --triggers \
            --default-character-set=utf8mb4 --databases "$dbname" 2>>"${OG_LOG:-/dev/null}" \
            | gzip -c >"$out" || rc=$?
    fi
    (( rc == 0 )) && [[ -s $out ]]
}

# 把 --with-db 指定的库导出到 $1 目录，并在 SITE-META 追加 DATABASES 行
vhost_site_export_db() {
    local staging=${1:-} dbs_spec=${2:-}
    [[ -n $staging && -n $dbs_spec ]] || return 1
    local -a names=() given=()
    local n x found avail
    IFS=',' read -r -a names <<<"$dbs_spec"
    ((${#names[@]})) || return 1
    for n in "${names[@]}"; do
        n=${n//[[:space:]]/}
        [[ -n $n ]] || continue
        if ! db_ident_ok "$n"; then
            log_error "数据库名不合法：${n}（只允许字母数字下划线，最长 64）"
            return 1
        fi
        list_contains "${given[*]-}" "$n" || given+=("$n")
    done
    ((${#given[@]})) || { log_error '--with-db 里没有有效库名'; return 1; }
    names=("${given[@]}")
    if ! db_server_present 2>/dev/null; then
        die '指定了 --with-db，但本机没有检测到数据库服务端'
        return 1
    fi
    # 先核验：所有库都必须存在，缺一个就整体中止
    local missing=()
    if ! avail=$(_dbs_site_user_db_list 2>/dev/null); then
        log_error '无法读取服务端数据库列表：拒绝在未核验的情况下导出（避免漏库）'
        return 1
    fi
    for n in "${names[@]}"; do
        grep -qxF -- "$n" <<<"$avail" || missing+=("$n")
    done
    if ((${#missing[@]})); then
        log_error "这些数据库不存在：${missing[*]}"
        if [[ -n $avail ]]; then
            log_info "服务端现有库：$(printf '%s' "$avail" | tr '\n' ' ')"
        else
            log_warn '无法读取库列表（权限或服务端不可用），请手工确认库名'
        fi
        return 1
    fi
    mkdir -p "$staging/db" || return 1
    local ok=0
    for n in "${names[@]}"; do
        if _dbs_site_dump_one "$n" "$staging/db/${n}.sql.gz"; then
            chmod 600 "$staging/db/${n}.sql.gz" 2>/dev/null || true
            log_info "已导出数据库：${n}（$(du -h "$staging/db/${n}.sql.gz" 2>/dev/null | cut -f1)）"
            ((ok += 1))
        else
            log_error "数据库导出失败：${n}"
            return 1
        fi
    done
    printf 'DATABASES=%s\n' "$(IFS=','; printf '%s' "${names[*]}")" >>"$staging/SITE-META"
    (( ok > 0 ))
}

# ---------------------------------------------------------------------------
# site import：从 site export 的归档复原站点
# ---------------------------------------------------------------------------
# 设计原则：
#   * 默认不覆盖目标机已有站点：站点根非空 / vhost 已存在时先拒绝，--force 才继续；
#   * 站点文件先解压到临时目录，校验通过再落到根目录，避免半解压留下坏站点；
#   * 证书默认不恢复（域名变了就不再匹配），--with-cert 显式要求时按文件覆盖；
#   * 复原走 vhost_add，保证 pool / 伪静态 / 角色与目标机现有实现一致。
vhost_site_import() {
    local archive=$1 new_domain=${2:-} want_cert=${3:-0} root_override=${4:-}
    local staging meta domain fd root phpver static rewrite pool rc
    [[ -f $archive ]] || die "导入包不存在：$archive"
    ws_tar_validate "$archive"; rc=$?
    if (( rc == 1 )); then
        die "导入包包含绝对路径、.. 或危险成员类型（链接/设备/FIFO），拒绝解包：$archive"
    fi
    (( rc == 2 )) && die "不是有效的 tar.gz：$archive"

    staging=$(mktemp -d "${TMPDIR:-/tmp}/ws-site-import.XXXXXX") || die '无法创建临时目录'
    if ! tar xzf "$archive" -C "$staging" --no-same-owner --no-same-permissions 2>>"${OG_LOG:-/dev/null}"; then
        rm -rf -- "$staging"; die "解压失败：$archive"
    fi
    meta="$staging/SITE-META"
    if [[ ! -f $meta ]]; then
        rm -rf -- "$staging"
        die "导入包缺少 SITE-META：$archive（不是 site export 生成的包？）"
    fi
    domain=$(vhost_site_meta_get "$meta" DOMAIN)
    phpver=$(vhost_site_meta_get "$meta" PHP_VERSION)
    static=$(vhost_site_meta_get "$meta" STATIC)
    rewrite=$(vhost_site_meta_get "$meta" REWRITE)
    pool=$(vhost_site_meta_get "$meta" PHP_POOL)
    root=$(vhost_site_meta_get "$meta" ROOT)
    [[ -n $domain ]] || { rm -rf -- "$staging"; die "SITE-META 缺少 DOMAIN：$archive"; }
    # 改名导入：域名可以不同，但文件域与站点根都要跟着换。
    # 旧的 ROOT 是源机的绝对路径，改名后继续沿用它会把 sitedata 灌到旧域名目录下。
    local renamed=0
    [[ -n $new_domain ]] && { vhost_validate_domain "$new_domain"; domain=$new_domain; renamed=1; }
    vhost_validate_domain "$domain"
    fd=$(vhost_file_domain "$domain")
    if [[ -n $root_override ]]; then
        # 先规范化再校验：/data/wwwroot/x/../etc 之类必须按最终路径判断
        root=$(realpath -m -- "$root_override" 2>/dev/null) || root=$root_override
    fi
    if [[ -z $root_override ]] && (( renamed )); then
        root="${WEB_ROOT_BASE%/}/$fd"
    fi
    [[ -n $root ]] || root="${WEB_ROOT_BASE%/}/$fd"
    # 存档里的绝对路径可能来自另一台机器：默认一律落到本机 WEB_ROOT_BASE 下，
    # 除非显式 --root。这样迁移不会往 /srv 之类不存在的路径里灌文件。
    case $root in
        "${WEB_ROOT_BASE%/}"/*) ;;
        *) root="${WEB_ROOT_BASE%/}/$fd" ;;
    esac
    ws_guard_site_root "$root" "${WEB_ROOT_BASE:-}" || { rm -rf -- "$staging"; die "站点根目录不安全：$root"; }

    # SITE-META 里是外部输入：PHP 分支必须是本机已安装的版本，不能直接拼进
    # pool / vhost 路径。纯静态站点不需要 PHP，跳过该白名单。
    if [[ $static != 1 ]]; then
        [[ $phpver =~ ^[0-9]+\.[0-9]+$ ]] \
            || { rm -rf -- "$staging"; die "SITE-META 的 PHP_VERSION 非法：${phpver:-<空>}（必须形如 8.4）"; }
        if declare -F php_branch_installed >/dev/null 2>&1 && ! php_branch_installed "$phpver"; then
            rm -rf -- "$staging"
            die "SITE-META 的 PHP_VERSION=$phpver 不属于本机已安装分支：请先安装该版本，或改用纯静态导入"
        fi
    fi

    local conf; conf=$(vhost_conf_path "$fd")
    local force_ok=${FORCE:-0}
    if [[ -e $conf && $force_ok -ne 1 ]]; then
        rm -rf -- "$staging"
        die "目标机已存在站点 $domain（$conf）：加 --force 覆盖，或先 site remove"
    fi
    if [[ -d $root ]] && [[ -n $(find "$root" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]] && (( ! force_ok )); then
        rm -rf -- "$staging"
        die "站点根目录已存在且非空：$root（加 --force 覆盖，或先备份后清空）"
    fi

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将导入 $domain → $root（PHP=${phpver:-静态}，伪静态=${rewrite:-none}，pool=${pool:-?}）"
        log_info "[dry-run] 将复原 vhost / PHP 片段 / pool；证书$([[ $want_cert -eq 1 ]] && printf '会恢复' || printf '默认不恢复（域名可能已变）')"
        rm -rf -- "$staging"
        return 0
    fi

    # 站点文件：先解到临时目录，校验结构后再同步到目标根目录
    local no_php=0
    [[ $static == 1 ]] && no_php=1
    if [[ -f $staging/files/site.tar.gz ]]; then
        local tf="$staging/files-extract"
        ws_tar_validate "$staging/files/site.tar.gz"; rc=$?
        if (( rc == 1 )); then
            rm -rf -- "$staging"; die "站点文件归档包含绝对路径、.. 或危险成员类型，拒绝解压：$archive"
        elif (( rc == 2 )); then
            rm -rf -- "$staging"; die "站点文件归档损坏：$archive"
        fi
        mkdir -p "$tf" || { rm -rf -- "$staging"; die '无法创建解压目录'; }
        if ! tar xzf "$staging/files/site.tar.gz" -C "$tf" --no-same-owner --no-same-permissions 2>>"${OG_LOG:-/dev/null}"; then
            rm -rf -- "$staging"; die "站点文件解压失败：$archive"
        fi
        mkdir -p -- "$root" || { rm -rf -- "$staging"; die "无法创建站点根目录：$root"; }
        if ! cp -a -- "$tf/." "$root/" 2>>"${OG_LOG:-/dev/null}"; then
            rm -rf -- "$staging"; die "站点文件写入失败：$root"
        fi
        log_info "站点文件已复原：$root（$(find "$root" -type f 2>/dev/null | wc -l | tr -d ' ') 个文件）"
    else
        log_warn "导入包不含站点文件，只复原配置：$archive"
    fi

    # 用目标机现有实现重建站点：pool / 伪静态 / PHP-FPM 均按本机约定生成。
    # vhost_add 在 PHP 不可用时会「静默降级为静态」——迁移场景下这会让 index.php
    # 变成可下载的源码。导入前先确认 PHP 可用，不可用就中止而不是降级。
    if (( no_php == 0 )) && declare -F php_fpm_present >/dev/null 2>&1 \
       && ! php_fpm_present "${phpver:-8.4}"; then
        rm -rf -- "$staging"
        die "目标机没有 PHP ${phpver:-8.4} 的 FPM：导入会降级为静态站点（源码可被直接下载），已中止。先安装：oneghost install --with php --php-version ${phpver:-8.4}"
    fi
    if ! vhost_add "$domain" "$root" "${phpver:-8.4}" "$no_php" "${pool:-yes}" "$rewrite"; then
        rm -rf -- "$staging"
        die "站点重建失败：$domain（详见 ${OG_LOG:-日志}）"
    fi
    # 重建后复核：预期 PHP 站点却拿到静态配置，说明中途发生了降级，必须提示。
    # fastcgi_pass 在被 include 的 PHP 片段里，不在 vhost 本身：vhost 出现
    # include …php-<域>.conf 才算真的启用了 PHP（实测直接 grep vhost 会误判）。
    if (( no_php == 0 )); then
        local cfrag="php-${fd}.conf"
        if ! grep -qE "include[[:space:]]+[^;]*${cfrag}" "$(vhost_conf_path "$fd")" 2>/dev/null; then
            rm -rf -- "$staging"
            die "站点 $domain 重建后未启用 PHP（疑似降级为静态）：请检查 PHP-FPM 与 ${OG_LOG:-日志}"
        fi
    fi

    # 证书可选：默认不恢复，域名变化后旧证书不匹配
    if [[ $want_cert -eq 1 && -d $staging/cert ]]; then
        local dst="${SSL_DIR:-/etc/oneghost/ssl}/$fd"
        mkdir -p -- "$dst" || log_warn "无法创建证书目录：$dst"
        if cp -a -- "$staging/cert/." "$dst/" 2>/dev/null; then
            chmod 600 -- "$dst/privkey.pem" 2>/dev/null || true
            log_info "证书已恢复：$dst（确认与域名匹配，或重新签发：oneghost https --domain $domain）"
        else
            log_warn "证书恢复失败：$dst"
        fi
    fi

    # 归档里带了数据库时，明确告诉用户去哪里取、怎么恢复——迁移最常漏的就是这步
    local meta_dbs=''
    meta_dbs=$(vhost_site_meta_get "$meta" DATABASES 2>/dev/null || printf '')
    if [[ -n $meta_dbs ]]; then
        local dbfile
        mkdir -p "${OG_BACKUP_DIR:-${BACKUP_ROOT:-/var/backups/oneghost}}/site-import-${fd}" 2>/dev/null || true
        for dbfile in "$staging/db"/*.sql.gz; do
            [[ -f $dbfile ]] || continue
            cp -a -- "$dbfile" "${OG_BACKUP_DIR:-${BACKUP_ROOT:-/var/backups/oneghost}}/site-import-${fd}/" 2>/dev/null || true
        done
        # 把库名登记回本站点记录：否则导入后再导出就丢了库关联，
        # 只能靠人工重新 --with-db 指定
        state_set "vhost-${fd}-db" "$meta_dbs"
        log_info "归档内含数据库：${meta_dbs}（已登记到站点记录）"
        log_info "  已解出到：${OG_BACKUP_DIR:-${BACKUP_ROOT:-/var/backups/oneghost}}/site-import-${fd}/"
        log_info "  恢复方式（先确认目标库不需要保留现有数据）："
        log_info "    zcat site-import-${fd}/<库名>.sql.gz | mariadb -uroot -p   # 脚本里带 CREATE DATABASE"
    fi
    rm -rf -- "$staging"
    log_info "站点已导入：$domain → $root"
    log_info "  后续：按需启用 HTTPS（oneghost https --domain $domain）；检查应用配置里的数据库连接"
    return 0
}

# 读取 SITE-META 的 KEY=value（容忍两侧引号）
vhost_site_meta_get() {
    local file=${1:-} key=${2:-} line
    [[ -f $file && -n $key ]] || return 1
    line=$(grep -m1 "^${key}=" "$file" 2>/dev/null) || return 1
    line=${line#*=}
    line=${line#\"}
    line=${line%\"}
    printf '%s' "$line"
}

# ---------------------------------------------------------------------------
# site export：把一个站点打包成可迁移的归档
# ---------------------------------------------------------------------------
# 内容分三部分，缺一不可：
#   1) 站点文件（站点根目录，排除缓存 / 日志 / 依赖目录，与备份口径一致）
#   2) 托管配置（vhost、PHP 片段、FPM pool、伪静态片段、证书）
#   3) SITE-META：域名 / 根目录 / PHP 版本 / 伪静态 / pool 开关，供导入端复原
# 只导出托管站点；用户自建 vhost 不属于本脚本管辖范围。
vhost_site_export() {
    local domain=$1 out_dir=${2:-} with_db=${3:-}
    local fd conf root phpver static rewrite frag pool safe_fd
    local custom certdir stamp out staging
    vhost_validate_domain "$domain"
    fd=$(vhost_file_domain "$domain")
    conf=$(vhost_conf_path "$fd")
    [[ -f $conf ]] || die "站点不存在：$domain（配置：$conf）"
    grep -qF "$MANAGED_MARKER" "$conf" || die "站点 $domain 的配置没有托管标记，site export 不接管：$conf"

    root=$(vhost_site_root_of "$fd")
    phpver=$(state_get "vhost-${fd}-phpver" 2>/dev/null || printf '')
    static=$(state_get "vhost-${fd}-static" 2>/dev/null || printf '')
    rewrite=$(state_get "vhost-${fd}-rewrite" 2>/dev/null || printf '')
    frag=$(state_get "vhost-${fd}-php" 2>/dev/null || printf '')
    pool=$(vhost_site_pool_used "$fd")
    custom=$(vhost_rewrite_custom_path "$fd")
    # 证书路径必须显式配置且落在 SSL_DIR 下；SSL_DIR 为空时绝不再拼出 "/<域名>"
    # 这种根目录路径去 tar/cp。
    if [[ -z ${SSL_DIR:-} ]]; then
        die 'SSL_DIR 未配置：拒绝导出证书（请先在 versions.conf 设置 SSL_DIR）'
    fi
    certdir=$(ws_guard_ssl_cert_dir "$SSL_DIR" "$SSL_DIR/$fd") \
        || die "证书目录不安全：${SSL_DIR:-}/$fd"
    safe_fd=$(printf '%s' "$fd" | tr -c 'A-Za-z0-9._-' '_')

    stamp=$(date +%Y%m%d-%H%M%S)
    [[ -n $out_dir ]] || out_dir=${BACKUP_ROOT:-/var/backups/oneghost}
    mkdir -p -- "$out_dir" || die "无法创建导出目录：$out_dir"
    out="$out_dir/site-${safe_fd:-site}-${stamp}.tar.gz"

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将导出站点 $domain 到 $out"
        if [[ -d $root ]]; then
            log_info "[dry-run] 内容：站点目录 ${root}（存在）、vhost、PHP / 伪静态 / pool 片段、证书、SITE-META"
        else
            log_info "[dry-run] 内容：站点目录 ${root}（不存在，仅导出配置与元数据）"
        fi
        return 0
    fi

    staging=$(mktemp -d "${TMPDIR:-/tmp}/ws-site-export.XXXXXX") || die '无法创建临时目录'
    local meta="$staging/SITE-META"
    {
        printf '# OneGhost 站点导出元数据\n'
        printf 'EXPORT_FORMAT=1\n'
        printf 'EXPORTED_AT="%s"\n' "$(date -Iseconds)"
        printf 'DOMAIN=%s\n' "$domain"
        printf 'FILE_DOMAIN=%s\n' "$fd"
        printf 'ROOT=%s\n' "$root"
        printf 'PHP_VERSION=%s\n' "$phpver"
        printf 'STATIC=%s\n' "$static"
        printf 'REWRITE=%s\n' "$rewrite"
        printf 'PHP_POOL=%s\n' "$pool"
        printf 'HAS_PHP_FRAG=%s\n' "$([[ -n $frag && -f $frag ]] && printf yes || printf no)"
        printf 'HAS_CUSTOM_REWRITE=%s\n' "$([[ -f $custom ]] && printf yes || printf no)"
        printf 'HAS_CERT=%s\n' "$([[ -d $certdir ]] && printf yes || printf no)"
        printf 'SOURCE_HOST=%s\n' "$(hostname 2>/dev/null || printf unknown)"
    } >"$meta" || { rm -rf -- "$staging"; die "无法写入 $meta"; }

    # 站点文件：排除运行期目录，与 BACKUP_SITE_EXCLUDES 保持一致口径
    if [[ -d $root ]]; then
        local -a ex=() pats=()
        local x
        # 兜底默认值与 versions.conf 的 BACKUP_SITE_EXCLUDES 保持一致：
        # 配置未加载时（如只读调用 / 单元测试）也不能把缓存和依赖打进迁移包。
        read -r -a pats <<<"${BACKUP_SITE_EXCLUDES:-_acme */cache/* */logs/* */node_modules/* */vendor/bundle/*}"
        for x in "${pats[@]}"; do
            [[ -n $x ]] || continue
            # 模式形如 */cache/*：匹配 ./cache/... 里的内容，目录条目本身仍会保留，
            # 因此额外排除该目录本身。不能再拼 ./ 前缀（会变成 .//cache/* 而失效）。
            ex+=("--exclude=$x")
            # */cache/* 只排除目录内容，目录条目本身要单独排除（且不能带尾随 /）。
            # 注意 vendor/bundle 这类两段式模式只排除该子目录，不是整个 vendor。
            case $x in
                */\*) ex+=("--exclude=${x%/*}") ;;
            esac
        done
        mkdir -p "$staging/files"
        ( umask 027; tar -czf "$staging/files/site.tar.gz" -C "$root" "${ex[@]}" . ) \
            >>"${OG_LOG:-/dev/null}" 2>&1 \
            || { rm -rf -- "$staging"; die "站点目录打包失败：$root"; }
    fi

    # 托管配置：只收带托管标记或属于本站点状态的文件
    # 按类别分子目录存放：vhost / PHP 片段 / pool 的 basename 都可能是
    # <域名>.conf，平铺在同一个目录里会互相覆盖（实测 pool 被 vhost 盖掉）。
    mkdir -p "$staging/config/vhost" "$staging/config/snippet" "$staging/config/pool"
    cp -a -- "$conf" "$staging/config/vhost/" 2>/dev/null || true
    [[ -n $frag && -f $frag ]] && cp -a -- "$frag" "$staging/config/snippet/" 2>/dev/null || true
    [[ -f $custom ]] && cp -a -- "$custom" "$staging/config/snippet/" 2>/dev/null || true
    # php_pool_dir 由 php.sh 提供；未加载时退回发行版默认路径，不能因缺函数漏收 pool
    local pf
    if ! declare -F vhost_site_pool_files >/dev/null 2>&1; then
        :
    elif ! declare -F php_pool_dir >/dev/null 2>&1; then
        for pf in "/etc/php/${phpver:-8.4}/fpm/pool.d/${fd}.conf" "/etc/php-fpm.d/${fd}.conf"; do
            [[ -f $pf ]] && cp -a -- "$pf" "$staging/config/pool/" 2>/dev/null || true
        done
    else
        while IFS= read -r pf; do
            [[ -n $pf && -f $pf ]] || continue
            cp -a -- "$pf" "$staging/config/pool/" 2>/dev/null || true
        done < <(vhost_site_pool_files "$fd")
    fi
    if [[ -d $certdir ]]; then
        mkdir -p "$staging/cert"
        cp -a -- "$certdir/." "$staging/cert/" 2>/dev/null || true
    fi

    # --with-db 未给库名时取建站时记录的库；没记录就明确报错，不静默跳过
    if [[ $with_db == AUTO ]]; then
        with_db=$(state_get "vhost-${fd}-db" 2>/dev/null || printf '')
        if [[ -z $with_db ]]; then
            rm -rf -- "$staging"
            die "站点 $domain 没有记录数据库：请用 --with-db 库名[,库名...] 显式指定，或建站时用 vhost --db 登记"
            return 1
        fi
        log_info "按站点记录导出数据库：$with_db"
    fi

    # 数据库（显式 --with-db 才导出）：导出失败就不出包，避免生成缺库的迁移包
    if [[ -n $with_db ]]; then
        if ! vhost_site_export_db "$staging" "$with_db"; then
            rm -rf -- "$staging"
            die "数据库导出失败，未生成归档：$with_db"
            return 1
        fi
    fi

    if ! ( umask 027; tar -czf "$out" -C "$staging" . ) >>"${OG_LOG:-/dev/null}" 2>&1; then
        rm -rf -- "$staging" "$out"
        die "导出打包失败：$out（详见 ${OG_LOG:-日志}）"
        return 1
    fi
    rm -rf -- "$staging"
    chmod 600 -- "$out" 2>/dev/null || true
    # 产物必须可读且非空，否则导入端拿到的是坏包
    if [[ ! -s $out ]] || ! tar tzf "$out" >/dev/null 2>&1; then
        rm -f -- "$out"
        die "导出产物校验失败（空包或非 tar）：$out"
        return 1
    fi

    log_info "站点已导出：$out"
    log_info "  域名 ${domain}  PHP=${phpver:-静态}  伪静态=${rewrite:-none}  FPM pool=${pool:-?}"
    log_info "  内容：$(tar tzf "$out" 2>/dev/null | wc -l | tr -d ' ') 个条目（站点文件 / 配置 / 证书 / SITE-META）"
    log_info "  迁移：把该文件拷到目标机后执行 sudo bash oneghost site import --from <文件>"
    printf '%s\n' "$out"
    return 0
}

vhost_site_list() {
    local f fd domain kind rewrite tls root days found=0
    printf '  %-28s %-10s %-9s %-14s %s\n' '域名' '类型' '伪静态' 'HTTPS' '根目录'
    for f in "$STATE_DIR"/state/vhost-*-root; do
        [[ -f $f ]] || continue
        fd=${f##*/vhost-}; fd=${fd%-root}
        domain=$(vhost_site_domain_from_fd "$fd")
        root=$(vhost_site_root_of "$fd")
        if [[ $(state_get "vhost-${fd}-static") == 1 ]]; then
            kind='静态'
        else
            kind="PHP $(state_get "vhost-${fd}-phpver")"
            [[ $kind == 'PHP ' ]] && kind='PHP ?'
        fi
        rewrite=$(state_get "vhost-${fd}-rewrite"); [[ -n $rewrite ]] || rewrite='-'
        if [[ -n $(state_get "cert-${fd}") || -d "${SSL_DIR:-}/$fd" ]]; then
            if days=$(vhost_site_tls_days "$fd" 2>/dev/null); then
                tls="是（${days}天）"
            else
                tls='是'
            fi
        else
            tls='否'
        fi
        printf '  %-28s %-10s %-9s %-14s %s\n' "$domain" "$kind" "$rewrite" "$tls" "$root"
        found=1
    done
    (( found )) || printf '  （无脚本托管的站点）\n'
    return 0
}

vhost_site_show() {
    local domain=$1 fd conf root phpver static rewrite frag pool custom cert days
    vhost_validate_domain "$domain"
    fd=$(vhost_file_domain "$domain")
    conf=$(vhost_conf_path "$fd")
    [[ -f $conf ]] || die "站点不存在：$domain（配置：$conf）"
    grep -qF "$MANAGED_MARKER" "$conf" || die "站点 $domain 的配置没有托管标记，site 命令不接管：$conf"
    root=$(vhost_site_root_of "$fd")
    phpver=$(state_get "vhost-${fd}-phpver" 2>/dev/null || printf '')
    static=$(state_get "vhost-${fd}-static" 2>/dev/null || printf '')
    rewrite=$(state_get "vhost-${fd}-rewrite" 2>/dev/null || printf '')
    frag=$(state_get "vhost-${fd}-php" 2>/dev/null || printf '')
    pool=$(vhost_site_pool_used "$fd")
    custom=$(vhost_rewrite_custom_path "$fd")
    printf '%-14s %s\n' '域名' "$domain"
    printf '%-14s %s（托管）\n' '配置文件' "$conf"
    printf '%-14s %s\n' '根目录' "$root"
    if [[ $static == 1 ]]; then
        printf '%-14s %s\n' '类型' '纯静态（不启用 PHP）'
    else
        printf '%-14s %s\n' '类型' "PHP ${phpver:-?}"
    fi
    printf '%-14s %s\n' '伪静态' "${rewrite:-$([[ $static == 1 ]] && printf none || printf 未记录)}"
    [[ -n $frag ]] && printf '%-14s %s\n' 'PHP 片段' "$frag"
    printf '%-14s %s\n' 'PHP-FPM pool' "$([[ $pool == yes ]] && printf '独立 pool（%s）' "$(php_pool_dir "${phpver:-}")/${fd}.conf" || printf '复用发行版默认 pool')"
    local dbnames
    dbnames=$(state_get "vhost-${fd}-db" 2>/dev/null || printf '')
    printf '%-14s %s\n' '数据库' "${dbnames:-未登记（site set --db 库名 可补）}"
    printf '%-14s %s%s\n' '自定义伪静态' "$custom" "$([[ -f $custom ]] && printf '' || printf '（未生成）')"
    if [[ -n $(state_get "cert-${fd}") || -d "${SSL_DIR:-}/$fd" ]]; then
        cert=$(state_get "cert-${fd}-cert" 2>/dev/null || printf '')
        [[ -n $cert ]] || cert="${SSL_DIR:-}/$fd/fullchain.pem"
        if days=$(vhost_site_tls_days "$fd" 2>/dev/null); then
            printf '%-14s %s\n' 'HTTPS' "已启用，剩余 ${days} 天"
        else
            printf '%-14s %s\n' 'HTTPS' '已启用（到期时间不可读）'
        fi
        printf '%-14s %s\n' '证书' "$cert"
    else
        printf '%-14s %s\n' 'HTTPS' '未启用'
    fi
    return 0
}

# site set：未指定的项沿用当前记录，最终仍走 vhost_add（保留 PHP 降级 / HTTPS 重建等校验）
vhost_site_set() {
    local domain=$1 new_php=$2 new_static=$3 new_rewrite=$4 new_root=$5 new_pool=$6 new_db=${7:-}
    local fd conf root phpver static rewrite pool
    vhost_validate_domain "$domain"
    fd=$(vhost_file_domain "$domain")
    conf=$(vhost_conf_path "$fd")
    [[ -f $conf ]] || die "站点不存在：$domain（配置：$conf）"
    grep -qF "$MANAGED_MARKER" "$conf" || die "站点 $domain 的配置没有托管标记，site set 不接管：$conf"
    root=$(vhost_site_root_of "$fd")
    phpver=$(state_get "vhost-${fd}-phpver" 2>/dev/null || printf '')
    [[ -n $phpver ]] || phpver=${PHP_VERSION_DEFAULT:-}
    static=$(state_get "vhost-${fd}-static" 2>/dev/null || printf '')
    [[ -n $static ]] || static=0
    rewrite=$(state_get "vhost-${fd}-rewrite" 2>/dev/null || printf '')
    pool=$(vhost_site_pool_used "$fd")
    [[ -n $new_root ]] && root=$new_root
    [[ -n $new_rewrite ]] && rewrite=$new_rewrite
    [[ -n $new_pool ]] && pool=$new_pool
    if [[ -n $new_php ]]; then
        phpver=$new_php
        static=0
    fi
    [[ -n $new_static ]] && static=$new_static
    [[ -n $new_db ]] && log_info "登记数据库：$new_db"
    log_info "站点 ${domain} 目标状态：根目录=$root PHP=${phpver} 静态=${static} 伪静态=${rewrite:-默认} pool=${pool}"
    vhost_add "$domain" "$root" "$phpver" "$static" "$pool" "$rewrite" "$new_db"
}

vhost_site_rm_file() {
    local p=$1 b
    [[ -e $p || -L $p ]] || return 0
    b=$(backup_path "$p" 2>/dev/null || printf '')
    rm -f -- "$p" || die "删除失败：$p"
    VSITE_REMOVED+=("$p")
    VSITE_BACKUPS+=("$b")
    log_info "已删除：$p"
}

vhost_site_remove() {
    local domain=$1 purge_dir=${2:-0}
    local fd conf root frag rw custom certdir cert f k ans
    local -a keys=()
    progress_step "删除站点：$domain"
    vhost_validate_domain "$domain"
    fd=$(vhost_file_domain "$domain")
    conf=$(vhost_conf_path "$fd")
    [[ -f $conf ]] || die "站点不存在：$domain（配置：$conf）"
    grep -qF "$MANAGED_MARKER" "$conf" || die "站点 $domain 的配置没有托管标记，拒绝删除：$conf（用户自建配置请手工处理）"
    root=$(vhost_site_root_of "$fd")
    frag=$(state_get "vhost-${fd}-php" 2>/dev/null || printf '')
    # 伪静态片段现在带预设名（<fd>-rewrite-<preset>.conf），可能有多个
    # （换过预设时理论上只会剩一个，但手工操作可能留下多个），全删。
    # 这里只「列出」，真正删除在下面的确认 / dry-run 判断之后：
    # 以前在这个位置就直接删了，--dry-run 与确认取消都会留下已被删除的文件。
    custom=$(vhost_rewrite_custom_path "$fd")
    local _rwf wrf
    wrf=$(vhost_www_redirect_path "$fd")
    for _rwf in "$NGINX_SNIPPET_DIR/$fd"-rewrite-*.conf "$NGINX_SNIPPET_DIR/rewrite-$fd.conf"; do
        [[ -f $_rwf ]] || continue
        [[ $_rwf == "$custom" ]] && continue    # 自定义伪静态单独处理
        log_info "将删除伪静态片段：$_rwf"
    done
    [[ -f $wrf ]] && log_info "将删除裸域跳转配置：$wrf"
    certdir=''
    if [[ -n ${SSL_DIR:-} ]]; then
        certdir=$(ws_guard_ssl_cert_dir "$SSL_DIR" "$SSL_DIR/$fd") \
            || die "证书目录不安全，拒绝删除：${SSL_DIR}/$fd"
    fi
    cert=$(state_get "cert-${fd}" 2>/dev/null || printf '')

    log_info "将删除 vhost：$conf"
    [[ -n $frag && -f $frag ]] && log_info "将删除 PHP 片段：$frag"
    if [[ -f $custom ]]; then
        if grep -qvE '^[[:space:]]*(#|$)' "$custom" 2>/dev/null; then
            log_warn "自定义伪静态含规则，保留：$custom"
            custom=''
        else
            log_info "将删除自定义伪静态说明：$custom（未填写规则）"
        fi
    else
        custom=''
    fi
    while IFS= read -r f; do
        [[ -n $f && -f $f ]] && log_info "将删除 PHP-FPM pool：$f"
    done < <(vhost_site_pool_files "$fd")
    [[ -n $certdir && -d $certdir ]] && log_info "将删除证书目录：$certdir"
    if (( purge_dir )); then
        log_warn "将删除站点根目录：$root（含站点程序与上传文件，先打包备份）"
    elif [[ -d $root ]]; then
        log_info "站点根目录保留：$root（需要一起删除时加 --purge-dir）"
    fi

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info '[dry-run] 未做任何实际变更'
        return 0
    fi
    confirm "确认删除站点 $domain 的上述配置与证书？" || die '已取消'
    if (( purge_dir )); then
        local base=${WEB_ROOT_BASE%/}
        [[ -n $base && $base != / && $root == "$base"/* && $root != "${ACME_WEBROOT:-}" ]] \
            || die "站点根目录不在 ${WEB_ROOT_BASE} 下或指向 ACME 验证目录，拒绝 --purge-dir：$root"
        # -y 不足以删除数据目录：必须现场输入 yes（--force 可跳过，供自动化）
        if (( FORCE == 0 )); then
            ans=''
            read -r -p "将永久删除 $root，输入 yes 继续：" ans || true
            [[ ${ans,,} == yes ]] || die '已取消'
        fi
    fi

    VSITE_REMOVED=(); VSITE_BACKUPS=()
    [[ -n $frag ]] && vhost_site_rm_file "$frag"
    [[ -n $custom && -f $custom ]] && vhost_site_rm_file "$custom"
    for _rwf in "$NGINX_SNIPPET_DIR/$fd"-rewrite-*.conf "$NGINX_SNIPPET_DIR/rewrite-$fd.conf"; do
        [[ -f $_rwf ]] || continue
        [[ $_rwf == "$custom" ]] && continue
        vhost_site_rm_file "$_rwf"
    done
    [[ -f $wrf ]] && vhost_site_rm_file "$wrf"
    while IFS= read -r f; do
        [[ -n $f && -f $f ]] && vhost_site_rm_file "$f"
    done < <(vhost_site_pool_files "$fd")
    vhost_site_rm_file "$conf"

    # vhost 没了要立刻校验并 reload；失败则按备份还原，避免留下半删状态
    if [[ -x ${NGINX_BIN:-} ]]; then
        if ! nginx_test_and_reload; then
            local i
            for ((i = 0; i < ${#VSITE_REMOVED[@]}; i++)); do
                [[ -n ${VSITE_BACKUPS[$i]:-} && -e ${VSITE_BACKUPS[$i]} ]] \
                    && cp -a -- "${VSITE_BACKUPS[$i]}" "${VSITE_REMOVED[$i]}"
            done
            die "nginx 配置校验失败：已还原本次删除的 $domain 配置"
        fi
    else
        log_warn '未找到 nginx 二进制，跳过配置校验与 reload（请手工确认）'
    fi

    if [[ -n $certdir && -d $certdir ]]; then
        mkdir -p "$OG_BACKUP_DIR"
        local archive="$OG_BACKUP_DIR/site-cert-${fd}.tar.gz"
        if ( umask 077; tar czf "$archive" -C "$(dirname "$certdir")" "$(basename "$certdir")" ) >>"${OG_LOG:-/dev/null}" 2>&1; then
            chmod 600 "$archive" 2>/dev/null || true
            rm -rf -- "$certdir" && log_info "已删除证书目录：$certdir（备份：$archive）"
        else
            die "证书目录打包失败，未删除：$certdir"
        fi
    fi

    # 站点状态按 vhost-<文件域>-* 前缀整体清理：除已知的 root/php/static/...
    # 之外，还要覆盖后来新增的 vhost-<域>-db、vhost-<域>-www-redirect 等键，
    # 避免删站后残留记录让新站点误用旧库 / 旧跳转设置。
    local sf
    for sf in "$STATE_DIR"/state/"vhost-${fd}-"*; do
        [[ -e $sf || -L $sf ]] || continue
        rm -f -- "$sf" || log_warn "清理站点状态失败：$sf"
    done
    keys=()
    if [[ -n $cert ]]; then
        keys+=( "cert-${fd}" "cert-${fd}-primary" "cert-${fd}-expiry" "cert-${fd}-mode"
                "cert-${fd}-cert" "cert-${fd}-key" "cert-${fd}-domain" )
        log_info "acme.sh 里的续期记录保留；需要一起清理时执行 uninstall --with https --domain $domain"
    fi
    for k in ${keys[@]+"${keys[@]}"}; do
        rm -f -- "$STATE_DIR/state/$(state_key "$k")"
    done

    if (( purge_dir )) && [[ -d $root ]]; then
        mkdir -p "$OG_BACKUP_DIR"
        local archive="$OG_BACKUP_DIR/site-${fd}.tar.gz"
        if ( umask 077; tar czf "$archive" -C "$(dirname "$root")" "$(basename "$root")" ) >>"${OG_LOG:-/dev/null}" 2>&1; then
            chmod 600 "$archive" 2>/dev/null || true
            rm -rf -- "$root" && log_info "已删除站点根目录：$root（备份：$archive）"
        else
            die "站点目录打包失败，未删除：$root（已删除的配置可在 $OG_BACKUP_DIR 找到备份）"
        fi
    fi
    log_info "站点已删除：$domain"
}

site_usage() {
    cat <<'EOF'
用法:
  bash oneghost site list
  bash oneghost site show --domain NAME
  sudo bash oneghost site export --domain NAME [--out DIR] [--with-db [NAMES]] [--dry-run]
  sudo bash oneghost site import --from FILE [--domain NEW] [--root PATH]
       [--with-cert] [--force] [--dry-run]
  sudo bash oneghost site set --domain NAME [--php VER] [--static]
       [--rewrite wordpress|thinkphp|laravel|none] [--root PATH] [--php-pool yes|no]
       [--db NAMES] [--allow-outside-webroot]
  sudo bash oneghost site remove --domain NAME [--purge-dir] [--dry-run] [-y]

说明:
  * 只操作首行带 "Managed by oneghost" 的托管站点；用户自建 vhost 不会被改动；
  * site set 未指定的项沿用站点当前记录；--static 与 --php-version 不能同时给；
  * site remove 删除 vhost / PHP 片段 / FPM pool / 伪静态片段 / 证书与状态记录，
    站点根目录默认保留；--purge-dir 会先打包备份再删除目录（要求输入 yes，-y 不够，
    自动化可再加 --force）；
  * 自定义伪静态里已经填写规则时，site remove 会保留该文件；
  * --db 登记该站点用到的数据库（逗号分隔），供 site export --with-db 取默认值；
    --db auto 按域名自动建库（<域名去点>_db）并建用户 / 授权，凭据写到
    /root/.oneghost/site_<库名>.cnf（目录 700、文件 600，可用 mysql --defaults-file= 直接连）；
  * site export 导出站点文件（排除缓存 / 日志 / 依赖）、托管配置、证书与
    SITE-META 元数据为一个 tar.gz，默认写到 BACKUP_ROOT，可用 --out 指定目录；
    只导出托管站点；--with-db 把指定数据库（逗号分隔）一并打包（系统不记录
    站点与库的对应关系时只需给 --with-db，自动取已登记的库名）；
  * site import 从导出包复原站点：默认落到 WEB_ROOT_BASE 下、不覆盖已有站点
    （--force 才覆盖），证书默认不恢复（域名可能已变，--with-cert 显式要）。
EOF
}

site_cmd_main() {
    local sub=${1:-list}
    [[ $# -gt 0 ]] && shift
    case $sub in
        set|remove) progress_init 1 ;;
    esac
    case $sub in
        list)
            case ${1:-} in
                -h|--help) site_usage; return 0 ;;
                '') ;;
                *) printf '[FAIL] site list 不接受额外参数：%s\n' "$*" >&2; return 2 ;;
            esac
            vhost_site_list ;;
        show)
            local domain=''
            while (($#)); do
                case $1 in
                    --domain)
                        (($# >= 2)) && [[ -n ${2:-} ]] || { printf '[FAIL] site show 参数 --domain 缺少值\n' >&2; return 2; }
                        domain=${2:-}; shift 2 ;;
                    -h|--help) site_usage; return 0 ;;
                    *) printf '[FAIL] site show 未知参数：%s\n' "$1" >&2; return 2 ;;
                esac
            done
            [[ -n $domain ]] || { printf '[FAIL] site show 需要 --domain\n' >&2; return 2; }
            vhost_site_show "$domain" ;;
        set)
            local domain='' new_php='' new_static='' new_rewrite='' new_root='' new_pool='' new_db=''
            local db_given=0''
            while (($#)); do
                case $1 in
                    --domain|--php-version|--php|--rewrite|--root|--php-pool|--db)
                        (($# >= 2)) && [[ -n ${2:-} ]] || { printf '[FAIL] site set 参数 %s 缺少值\n' "$1" >&2; return 2; } ;;
                esac
                case $1 in
                    --domain) domain=${2:-}; shift 2 ;;
                    # --php 是 --php-version 的简写，与全局参数一致（同一套 CLI 习惯）。
                    --php-version|--php) new_php=$(version_branch "${2:-}"); shift 2 ;;
                    --rewrite) new_rewrite=${2:-}; shift 2 ;;
                    --root) new_root=${2:-}; shift 2 ;;
                    --php-pool) new_pool=${2:-}; shift 2 ;;
                    --db) new_db=${2:-}; db_given=1; shift 2 ;;
                    --static|--no-php) new_static=1; shift ;;
                    --allow-outside-webroot) OG_ALLOW_OUTSIDE_WEBROOT=1; shift ;;
                    --dry-run) DRY_RUN=1; shift ;;
                    -h|--help) site_usage; return 0 ;;
                    *) printf '[FAIL] site set 未知参数：%s\n' "$1" >&2; return 2 ;;
                esac
            done
            [[ -n $domain ]] || { printf '[FAIL] site set 需要 --domain\n' >&2; return 2; }
            [[ -n $new_php && -n $new_static ]] \
                && { printf '[FAIL] --static 与 --php-version 不能同时给\n' >&2; return 2; }
            case $new_pool in ''|yes|no) ;; *)
                printf '[FAIL] --php-pool 只接受 yes / no\n' >&2; return 2 ;;
            esac
            vhost_site_set "$domain" "$new_php" "$new_static" "$new_rewrite" "$new_root" "$new_pool" "$new_db" ;;
        export)
            local domain='' out_dir='' with_db=''
            while (($#)); do
                case $1 in
                    --domain)
                        (($# >= 2)) && [[ -n ${2:-} ]] || { printf '[FAIL] site export 参数 --domain 缺少值\n' >&2; return 2; }
                        domain=${2:-}; shift 2 ;;
                    --out)
                        (($# >= 2)) && [[ -n ${2:-} ]] || { printf '[FAIL] site export 参数 --out 缺少值\n' >&2; return 2; }
                        out_dir=${2:-}; shift 2 ;;
                    --with-db)
                        # 带值时用指定库名；不带值（下个参数是另一个选项或结束）时
                        # 自动取该站点建站时记录的库名
                        if (($# >= 2)) && [[ -n ${2:-} && ${2:-} != -* ]]; then
                            with_db=${2:-}; shift 2
                        else
                            with_db=AUTO; shift
                        fi ;;
                    --dry-run) DRY_RUN=1; shift ;;
                    -h|--help) site_usage; return 0 ;;
                    *) printf '[FAIL] site export 未知参数：%s\n' "$1" >&2; return 2 ;;
                esac
            done
            [[ -n $domain ]] || { printf '[FAIL] site export 需要 --domain\n' >&2; return 2; }
            vhost_site_export "$domain" "$out_dir" "$with_db" ;;
        import)
            local archive='' new_domain='' want_cert=0 root_override=''
            while (($#)); do
                case $1 in
                    --from)
                        (($# >= 2)) && [[ -n ${2:-} ]] || { printf '[FAIL] site import 参数 --from 缺少值\n' >&2; return 2; }
                        archive=${2:-}; shift 2 ;;
                    --domain)
                        (($# >= 2)) && [[ -n ${2:-} ]] || { printf '[FAIL] site import 参数 --domain 缺少值\n' >&2; return 2; }
                        new_domain=${2:-}; shift 2 ;;
                    --root)
                        (($# >= 2)) && [[ -n ${2:-} ]] || { printf '[FAIL] site import 参数 --root 缺少值\n' >&2; return 2; }
                        root_override=${2:-}; shift 2 ;;
                    --with-cert) want_cert=1; shift ;;
                    --force) FORCE=1; shift ;;
                    --dry-run) DRY_RUN=1; shift ;;
                    -h|--help) site_usage; return 0 ;;
                    *) printf '[FAIL] site import 未知参数：%s\n' "$1" >&2; return 2 ;;
                esac
            done
            [[ -n $archive ]] || { printf '[FAIL] site import 需要 --from <归档>\n' >&2; return 2; }
            vhost_site_import "$archive" "$new_domain" "$want_cert" "$root_override" ;;
        remove)
            local domain='' purge=0
            while (($#)); do
                case $1 in
                    --domain)
                        (($# >= 2)) && [[ -n ${2:-} ]] || { printf '[FAIL] site remove 参数 --domain 缺少值\n' >&2; return 2; }
                        domain=${2:-}; shift 2 ;;
                    --purge-dir) purge=1; shift ;;
                    --dry-run) DRY_RUN=1; shift ;;
                    -y|--yes) ASSUME_YES=1; shift ;;
                    -h|--help) site_usage; return 0 ;;
                    *) printf '[FAIL] site remove 未知参数：%s\n' "$1" >&2; return 2 ;;
                esac
            done
            [[ -n $domain ]] || { printf '[FAIL] site remove 需要 --domain\n' >&2; return 2; }
            vhost_site_remove "$domain" "$purge" ;;
        ''|-h|--help|help) site_usage; return 0 ;;
        *) printf '[FAIL] 未知 site 子命令：%s\n' "$sub" >&2; site_usage >&2; return 2 ;;
    esac
}
