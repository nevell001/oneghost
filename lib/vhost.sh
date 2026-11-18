#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] webstack 站点模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
# 站点 / 虚拟主机配置：目录、Nginx server 块、独立 PHP-FPM pool
# 所有写入都登记，nginx -t 或 php-fpm -t 失败时按范围回滚。

vhost_conf_path() { printf '%s/%s.conf' "$NGINX_VHOST_DIR" "$1"; }
vhost_file_domain() { printf '%s' "${1//\*/wildcard}"; }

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
vhost_rewrite_choices() { printf '%s' "${REWRITE_CHOICES:-wordpress thinkphp laravel none}"; }
vhost_rewrite_default() { printf '%s' "${REWRITE_DEFAULT:-wordpress}"; }

vhost_rewrite_normalize() {
    local v=${1:-}
    v=${v,,}
    case $v in
        '')                         v=$(vhost_rewrite_default) ;;
        wp|wordpress)               v=wordpress ;;
        tp|think|thinkphp)          v=thinkphp ;;
        laravel|lara)               v=laravel ;;
        none|off|no|static|关闭|无) v=none ;;
        *) return 1 ;;
    esac
    printf '%s' "$v"
}

vhost_rewrite_snippet_path() {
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
    safe_install "$WS_TPL_DIR/rewrite-custom.conf.tpl" "$target" 0644
    log_info "自定义伪静态：$target（按需填写，重跑不会覆盖）"
}

# 写出预设片段，输出可直接放进 location / 的指令。
# none 不写文件，返回「只认真实文件」的 try_files。
vhost_rewrite_setup() {
    local fd=$1 preset tpl target tmp
    preset=$(vhost_rewrite_normalize "${2:-}") || preset=$(vhost_rewrite_default)
    if [[ $preset == none ]]; then
        printf 'try_files $uri $uri/ =404;'
        return 0
    fi
    tpl="$WS_TPL_DIR/rewrite-${preset}.conf.tpl"
    if [[ ! -f $tpl ]]; then
        log_warn "找不到伪静态模板：$tpl，改用通用 PHP 回退"
        printf 'try_files $uri $uri/ /index.php?$query_string;'
        return 0
    fi
    target=$(vhost_rewrite_snippet_path "$fd")
    tmp=$(mktemp)
    render_tpl "$tpl" "$tmp"
    safe_install "$tmp" "$target" 0644
    rm -f "$tmp"
    printf 'include %s;' "$target"
}

vhost_ensure_root() {
    local domain=$1 root=$2 fresh=0
    if [[ ! -d $root ]]; then
        mkdir -p "$root" || die "无法创建站点目录：$root"
        fresh=1
    fi
    local index="$root/index.html"
    if [[ ! -e $index ]]; then
        cat > "$index" <<'EOF'
<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8"><title>webstack</title></head>
<body><h1>It works.</h1><p>该站点由 webstack 创建。请替换 index.html / 部署你的应用。</p></body></html>
EOF
        log_info "已生成默认首页（未覆盖任何已有文件）：$index"
    fi
    # 已有目录只调整顶层属主，不递归改动用户文件内容
    if (( fresh )); then
        chown -R "$RUN_USER:$RUN_GROUP" "$root"
    else
        chown "$RUN_USER:$RUN_GROUP" "$root" 2>/dev/null || true
    fi
    chmod 755 "$root"
    mkdir -p "$ACME_WEBROOT/.well-known/acme-challenge"
    chown -R "$RUN_USER:$RUN_GROUP" "$ACME_WEBROOT" 2>/dev/null || true
    log_info "站点目录：$root（属主 $RUN_USER:$RUN_GROUP）"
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
    (( pools > 0 )) || pools=1
    mem_mb=$(awk '/MemTotal/{print int($2/1024)}' "${WS_MEMINFO_FILE:-/proc/meminfo}" 2>/dev/null || printf 1024)
    [[ $mem_mb =~ ^[0-9]+$ ]] || mem_mb=1024
    (( mem_mb > 0 )) || mem_mb=1024
    limit_mb=$(vhost_php_limit_mb "${PHP_MEMORY_LIMIT:-256M}")
    usable=$(( mem_mb * 60 / 100 ))
    per_pool=$(( usable / pools ))
    children=$(( per_pool / (limit_mb + overhead) ))
    (( children < 4 )) && children=4
    (( children > 50 )) && children=50
    printf '%s' "$children"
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
        awk -v v="$children" '$1 == "pm.max_children" { print "pm.max_children = " v; next } { print }' "$f" >"$tmp"
        safe_install "$tmp" "$f" 0644
        rm -f "$tmp"
        log_info "FPM 预算重算：$f pm.max_children ${cur:-?} → $children（共 $total 个托管 pool）"
    done
}

# 生成站点级 PHP-FPM 配置；返回使用的 socket 路径
vhost_php_setup() {
    local domain=$1 root=$2 phpver=$3 use_pool=$4 fd etc socket
    fd=$(vhost_file_domain "$domain")
    etc=$(dirname "$NGINX_CONF")

    if ! php_fpm_present "$phpver"; then
        log_warn "未找到 PHP ${phpver} FPM，站点将按纯静态生成（稍后可执行 install --with php 后重跑 vhost）"
        printf ''; return 1
    fi

    if [[ $use_pool == yes ]]; then
        socket=$(php_socket_path "$fd" "$phpver")
        local tmp pool_file max_children pools
        pool_file="$(php_pool_dir "$phpver")/${fd}.conf"
        pools=$(( $(vhost_php_pool_count "$phpver") + 1 ))
        max_children=$(vhost_php_max_children "$pools")
        tmp=$(mktemp)
        render_tpl "$WS_TPL_DIR/php-fpm-pool.conf.tpl" "$tmp" \
            "POOL_NAME=$fd" \
            "RUN_USER=$RUN_USER" \
            "RUN_GROUP=$RUN_GROUP" \
            "PHP_SOCKET=$socket" \
            "WEB_ROOT=$root" \
            "PM_MAX_CHILDREN=$max_children"
        safe_install "$tmp" "$pool_file" 0644
        rm -f "$tmp"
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
    render_tpl "$WS_TPL_DIR/php-location.conf.tpl" "$t" \
        "PHP_SOCKET=$socket" \
        "NGINX_ETC=$etc"
    safe_install "$t" "$frag" 0644
    rm -f "$t"

    # 校验 FPM 配置后再 reload，避免把 PHP 全部站点打挂
    local fpmbin unit
    fpmbin=$(command -v "php-fpm${phpver}" 2>/dev/null || command -v php-fpm 2>/dev/null || printf '')
    if [[ -n $fpmbin ]]; then
        if ! "$fpmbin" -t >>"$WS_LOG" 2>&1; then
            log_error 'php-fpm -t 校验失败'
            return 1
        fi
        unit=$(php_fpm_unit "$phpver")
        service_ctl enable-reload "$unit"
    else
        log_warn '未找到 php-fpm 二进制，跳过 FPM 配置校验（请手工确认）'
    fi
    printf '%s' "$frag"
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

vhost_add() {
    local domain=$1 root=$2 phpver=$3 no_php=${4:-0} use_pool=${5:-yes} rewrite=${6:-}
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
        log_info "[dry-run] 将创建站点 $domain（根目录 $root，PHP=${phpver}，纯静态=$([[ $no_php -eq 1 ]] && printf 是 || printf 否)${rw_note}）"
        return 0
    fi
    [[ -x $NGINX_BIN ]] || die 'Nginx 尚未安装，请先执行 install --with nginx'
    declare -F syssec_firewall_open_web >/dev/null 2>&1 && syssec_firewall_open_web || true
    local etc conf frag php_include="# 静态站点：未启用 PHP"
    local index_line try_line
    etc=$(dirname "$NGINX_CONF")
    conf=$(vhost_conf_path "$fd")
    local mark=${#WS_CHANGED_DST[@]}

    if [[ $no_php -eq 1 ]]; then
        log_info '按参数生成纯静态站点'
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
        frag=$(vhost_php_setup "$domain" "$root" "$phpver" "$use_pool") || {
            if vhost_php_site_in_use "$fd"; then
                rollback_since "$mark"
                die "站点 $domain 的 PHP ${phpver} 配置生成失败：已拒绝降级为静态并回滚本次写入；请修复 PHP FPM 后重试"
            fi
            log_warn 'PHP 配置不可用，自动降级为静态站点'
            frag=""
            no_php=1
            rewrite=none
        }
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

    local server_name=$domain
    [[ $domain == \*.* ]] && server_name=$domain
    if declare -F https_site_cert_paths >/dev/null 2>&1 \
       && https_site_cert_paths "$fd" \
       && { [[ ! -f $conf ]] || grep -qF "$MANAGED_MARKER" "$conf"; }; then
        # 站点已开 HTTPS：重跑 vhost 只更新 PHP/静态/伪静态，证书不重签，
        # 同时把 80→443 跳转和 443 server 一起按新参数重建。
        log_info '站点已启用 HTTPS：按新参数重建 80→443 配置（证书不重签）'
        https_render_ssl_params
        https_render_conf_files "$domain" "$fd" "$conf" "$HTTPS_SITE_CERT" "$HTTPS_SITE_KEY" \
            "$root" "$php_include" "$index_line" "$try_line"
    else
        # 已是 HTTPS 但证书文件缺失：绝不回退成 HTTP 覆盖，否则 443 会被整段删掉。
        if [[ -f $conf ]] && grep -qE 'listen[[:space:]]+443' "$conf"; then
            die "站点 $domain 已是 HTTPS，但证书元数据/证书文件不可用：请先执行 https --domain $domain 修复证书；脚本不会用 HTTP 配置覆盖 443"
        fi
        local tmp; tmp=$(mktemp)
        render_tpl "$WS_TPL_DIR/vhost-http.tpl" "$tmp" \
            "SERVER_NAME=$server_name" \
            "FILE_DOMAIN=$fd" \
            "WEB_ROOT=$root" \
            "NGINX_ETC=$etc" \
            "NGINX_SNIPPET_DIR=$NGINX_SNIPPET_DIR" \
            "NGINX_LOG_DIR=$NGINX_LOG_DIR" \
            "PHP_INCLUDE=$php_include" \
            "INDEX_LINE=$index_line" \
            "TRY_FILES_LINE=$try_line"
        safe_install "$tmp" "$conf" 0644
        rm -f "$tmp"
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
    state_set "vhost-${fd}-phpver" "$phpver"
    # 切换 PHP 版本或改为静态后，清掉旧版本里由本脚本托管的同名 pool：
    # 留着会让旧 FPM 继续监听已无站点使用的 socket，并占用进程 / 内存。
    if [[ -n $prev_phpver && $use_pool == yes ]] \
       && { [[ $no_php -eq 1 ]] || [[ $prev_phpver != "$phpver" ]]; }; then
        local oldpool oldunit
        oldpool="$(php_pool_dir "$prev_phpver")/${fd}.conf"
        if [[ -f $oldpool ]] && grep -qF 'Managed by webstack.sh' "$oldpool" 2>/dev/null; then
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
    local f found=0 name
    for f in "$NGINX_VHOST_DIR"/*.conf; do
        [[ -f $f ]] || continue
        name=$(grep -m1 -E '^\s*server_name\s+' "$f" 2>/dev/null | sed -E 's/.*server_name\s+([^;]+);.*/\1/')
        # 发行版 / remi 会在 conf.d 放 php-fpm.conf 之类无 server_name 的片段，不是站点
        [[ -n $name ]] || continue
        printf '  %-28s %s\n' "$(basename "$f")" "$name"
        found=1
    done
    (( found == 1 )) || return 1
}
