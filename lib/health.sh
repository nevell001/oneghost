#!/usr/bin/env bash
# ===========================================================================
# health.sh —— 只读健康检查、文本 / JSON 输出、异常告警与定时器
# ---------------------------------------------------------------------------
# 约定：
#   * 只读：不创建日志 / 备份 / 状态目录，不改任何配置；日志由主入口写临时文件。
#   * 退出码：0 正常或仅有告警 / 2 严重；跳过项（未安装 / 非 systemd）不计入。
#   * 告警级结果写入 <STATE_DIR>/state/health-last，timer 不会因告警标红。
#   * 异常复用 notify_send，按检查项 key 节流（health-<key>），默认 12 小时。
#   * 服务 / 证书 / 备份 / 端口都有可替换的小函数，离线测试直接覆盖这些接缝。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] health 模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi

HEALTH_KEYS=()
HEALTH_LABELS=()
HEALTH_STATUS=()
HEALTH_DETAILS=()
# 0 = Nginx 未确认在运行；1 = 在运行（端口检查据此决定是否执行）
HEALTH_NGINX_RUNNING=0

health_reset() {
    HEALTH_KEYS=()
    HEALTH_LABELS=()
    HEALTH_STATUS=()
    HEALTH_DETAILS=()
    HEALTH_NGINX_RUNNING=0
}

health_add() {
    local key=$1 status=$2 label=$3 detail=${4:-}
    HEALTH_KEYS+=("$key")
    HEALTH_STATUS+=("$status")
    HEALTH_LABELS+=("$label")
    HEALTH_DETAILS+=("$detail")
}

# 返回 0/1/2；跳过项不提升级别
health_level() {
    local s lvl=0
    if ((${#HEALTH_STATUS[@]})); then
        for s in "${HEALTH_STATUS[@]}"; do
            case $s in
                crit) lvl=2 ;;
                warn) (( lvl < 2 )) && lvl=1 ;;
            esac
        done
    fi
    return "$lvl"
}

# 对外进程退出码：只有严重项才非 0；告警只记录状态，避免 systemd timer 天天失败。
_health_process_exit() {
    local lvl=${1:-0}
    (( lvl == 2 )) && printf '2' || printf '0'
}

# 把最近一次级别与异常项写入既有状态目录。health 仍不主动创建 STATE_DIR 本身，
# 因此只读环境 / 临时测试不会因为一次检查产生完整状态树。
_health_write_status() {
    local lvl=${1:-0} level=ok f dir i
    case $lvl in
        1) level=warn ;;
        2) level=crit ;;
    esac
    [[ ${DRY_RUN:-0} -eq 1 ]] && return 0
    [[ -n ${STATE_DIR:-} && -d $STATE_DIR ]] || return 0
    dir="$STATE_DIR/state"
    mkdir -p "$dir" 2>/dev/null || return 0
    f="$dir/health-last"
    {
        printf 'HEALTH_LEVEL=%s\n' "$level"
        printf 'HEALTH_EXIT=%s\n' "$(_health_process_exit "$lvl")"
        printf 'HEALTH_CHECKED_AT="%s"\n' "$(date -Iseconds)"
        if ((${#HEALTH_KEYS[@]})); then
            for i in "${!HEALTH_KEYS[@]}"; do
                case ${HEALTH_STATUS[$i]} in
                    warn|crit)
                        printf 'CHECK=%s|%s|%s|%s\n' "${HEALTH_STATUS[$i]}" \
                            "${HEALTH_KEYS[$i]}" "${HEALTH_LABELS[$i]//|/ }" \
                            "${HEALTH_DETAILS[$i]//$'\n'/ }"
                        ;;
                esac
            done
        fi
    } >"$f" 2>/dev/null || return 0
    chmod 600 -- "$f" 2>/dev/null || true
    return 0
}

_health_int() {
    local v=${1:-} def=${2:-0}
    [[ $v =~ ^[0-9]+$ ]] && printf '%s' "$v" || printf '%s' "$def"
}

# ---------------------------------------------------------------------------
# 服务探测
# ---------------------------------------------------------------------------
_health_unit_dir() { printf '%s' "${HEALTH_UNIT_DIR:-/etc/systemd/system}"; }

# 服务单元是否存在：/etc /usr/lib /lib 三处都看，兼容源码安装的托管 unit。
_health_unit_exists() {
    local u=$1
    [[ -f "$(_health_unit_dir)/$u.service" \
       || -f "/usr/lib/systemd/system/$u.service" \
       || -f "/lib/systemd/system/$u.service" ]]
}

# 0=active；1=非 active；2=非 systemd，无法判断
_health_unit_active() {
    local u=$1 state
    if ! has_systemd; then return 2; fi
    state=$(ws_systemctl_probe is-active "$u" 2>/dev/null || true)
    [[ $state == active ]]
}

_health_nginx_present() {
    [[ -n ${NGINX_BIN:-} && -x ${NGINX_BIN:-} ]] && return 0
    command -v nginx >/dev/null 2>&1 && return 0
    # 非 root 的 PATH 通常不含 /usr/sbin：直接看两个标准安装位置，
    # 否则普通用户跑 health 会把「源码 nginx 已装」误报成「未安装」。
    [[ -x /usr/sbin/nginx || -x ${NGINX_PREFIX:-/usr/local/nginx}/sbin/nginx ]]
}

# 输出需要检查的 PHP-FPM unit；Debian 按 /etc/php/<ver>/fpm 逐版本，RHEL 只有 php-fpm。
_health_php_units() {
    local d v
    case ${OS_FAMILY:-debian} in
        debian)
            for d in /etc/php/*/fpm; do
                [[ -d $d ]] || continue
                v=$(basename "$(dirname "$d")")
                [[ $v =~ ^[0-9]+\.[0-9]+$ ]] && printf 'php%s-fpm\n' "$v"
            done
            ;;
        *)
            [[ -f /etc/php-fpm.conf ]] && printf 'php-fpm\n'
            ;;
    esac
}

health_check_services() {
    local sysd=0 st unit pgport='' pgresid=''

    has_systemd && sysd=1

    # Nginx
    if ! _health_nginx_present && ! _health_unit_exists nginx; then
        health_add service-nginx skip 'Nginx 服务' '未安装'
    elif (( sysd == 0 )); then
        health_add service-nginx skip 'Nginx 服务' '非 systemd 环境，跳过服务状态检查'
        HEALTH_NGINX_RUNNING=1
    elif ! _health_unit_exists nginx; then
        health_add service-nginx warn 'Nginx 服务' '已安装但未找到 nginx.service'
    elif _health_unit_active nginx; then
        health_add service-nginx ok 'Nginx 服务' 'active（unit=nginx）'
        HEALTH_NGINX_RUNNING=1
    else
        health_add service-nginx crit 'Nginx 服务' '未运行（unit=nginx）：systemctl start nginx'
    fi

    # PHP-FPM：每个已安装分支单独报一项，版本化 unit 不混在一起
    local -a units=()
    mapfile -t units < <(_health_php_units)
    if ((${#units[@]} == 0)); then
        health_add service-php skip 'PHP-FPM 服务' '未安装'
    else
        for unit in "${units[@]}"; do
            if ! _health_unit_exists "$unit"; then
                health_add "service-$unit" warn "PHP-FPM 服务 $unit" '已安装但未找到 systemd 单元'
            elif (( sysd == 0 )); then
                health_add "service-$unit" skip "PHP-FPM 服务 $unit" '非 systemd 环境，跳过服务状态检查'
            elif _health_unit_active "$unit"; then
                health_add "service-$unit" ok "PHP-FPM 服务 $unit" "active（unit=$unit）"
            else
                health_add "service-$unit" crit "PHP-FPM 服务 $unit" "未运行（unit=$unit）：systemctl start $unit"
            fi
        done
    fi

    # 数据库：只有服务端存在时才检查；手装机没有 unit 时报提醒而不是严重
    if declare -F db_server_present >/dev/null 2>&1 && db_server_present; then
        unit=''
        if declare -F db_detect_unit >/dev/null 2>&1; then
            unit=$(db_detect_unit 2>/dev/null || true)
        fi
        [[ -n $unit ]] || unit=${OG_ENV_DB_UNIT:-}
        if [[ -z $unit ]]; then
            health_add service-db warn '数据库服务' '已安装但未找到服务单元'
        elif (( sysd == 0 )); then
            health_add service-db skip '数据库服务' "非 systemd 环境，跳过服务状态检查（unit=$unit）"
        elif ! _health_unit_exists "$unit"; then
            health_add service-db warn '数据库服务' "未找到服务单元 $unit"
        elif _health_unit_active "$unit"; then
            health_add service-db ok '数据库服务' "active（unit=$unit）"
        else
            health_add service-db crit '数据库服务' "未运行（unit=$unit）：systemctl start $unit"
        fi
    else
        health_add service-db skip '数据库服务' '未安装'
    fi

    # Redis：客户端单独存在不算服务端，只有 unit 缺失且组件已安装才告警
    if declare -F redis_present >/dev/null 2>&1 && redis_present; then
        unit=$(redis_unit 2>/dev/null || printf '')
        if [[ -z $unit ]] || ! _health_unit_exists "$unit"; then
            health_add service-redis warn 'Redis 服务' '已安装但未找到服务单元'
        elif (( sysd == 0 )); then
            health_add service-redis skip 'Redis 服务' "非 systemd 环境，跳过服务状态检查（unit=$unit）"
        elif _health_unit_active "$unit"; then
            health_add service-redis ok 'Redis 服务' "active（unit=$unit）"
        else
            health_add service-redis crit 'Redis 服务' "未运行（unit=$unit）：systemctl start $unit"
        fi
    else
        health_add service-redis skip 'Redis 服务' '未安装'
    fi

    # Memcached：与 Redis 相同，只检查已安装服务，不主动启停
    if declare -F memcached_present >/dev/null 2>&1 && memcached_present; then
        unit=$(memcached_unit 2>/dev/null || printf '')
        if [[ -z $unit ]] || ! _health_unit_exists "$unit"; then
            health_add service-memcached warn 'Memcached 服务' '已安装但未找到服务单元'
        elif (( sysd == 0 )); then
            health_add service-memcached skip 'Memcached 服务' "非 systemd 环境，跳过服务状态检查（unit=$unit）"
        elif _health_unit_active "$unit"; then
            health_add service-memcached ok 'Memcached 服务' "active（unit=$unit）"
        else
            health_add service-memcached crit 'Memcached 服务' "未运行（unit=$unit）：systemctl start $unit"
        fi
    else
        health_add service-memcached skip 'Memcached 服务' '未安装'
    fi

    # PostgreSQL：Debian 的 postgresql.service 只是 meta unit，直接看 pg_isready；
    # 端口以实际可连接为准（ALTER SYSTEM 改端口后 pg_lsclusters 仍显示旧值）。
    if declare -F postgresql_present >/dev/null 2>&1 && postgresql_present; then
        unit=$(postgresql_unit 2>/dev/null || printf 'postgresql')
        if declare -F postgresql_running_port >/dev/null 2>&1; then
            pgport=$(postgresql_running_port 2>/dev/null || true)
        fi
        [[ -n $pgport ]] || pgport=${POSTGRESQL_PORT:-5432}
        if declare -F postgresql_ready >/dev/null 2>&1 && postgresql_ready "$pgport"; then
            health_add service-postgresql ok 'PostgreSQL 服务' "可连接（${POSTGRESQL_BIND_ADDRESS:-127.0.0.1}:${pgport}, unit=$unit）"
        elif (( sysd == 0 )); then
            health_add service-postgresql warn 'PostgreSQL 服务' "pg_isready 失败（非 systemd 环境，unit=$unit）"
        elif command -v pg_lsclusters >/dev/null 2>&1 \
            && pg_lsclusters --no-header 2>/dev/null | awk '$4 == "online" { found=1 } END { exit !found }'; then
            health_add service-postgresql warn 'PostgreSQL 服务' "集群显示 online 但 pg_isready 失败（unit=$unit）"
        elif _health_unit_exists "$unit"; then
            health_add service-postgresql crit 'PostgreSQL 服务' "未就绪（unit=$unit）：systemctl start $unit"
        else
            health_add service-postgresql warn 'PostgreSQL 服务' '已安装但未找到服务单元'
        fi
    else
        if declare -F postgresql_residual_datadir >/dev/null 2>&1; then
            pgresid=$(postgresql_residual_datadir 2>/dev/null || true)
        fi
        if [[ -n $pgresid ]]; then
            health_add service-postgresql warn 'PostgreSQL 服务' "未安装服务端，但检测到残留数据目录 $pgresid"
        else
            health_add service-postgresql skip 'PostgreSQL 服务' '未安装'
        fi
    fi
}

# ---------------------------------------------------------------------------
# Nginx 临时目录
# ---------------------------------------------------------------------------
# 生产事故：托管 unit 带 ProtectSystem=full（/usr 只读），而配置若没显式写
# *_temp_path，nginx 会用编译默认的 $NGINX_PREFIX/{client_body,proxy,fastcgi,
# uwsgi,scgi}_temp。安装期 root 跑 nginx -t 已把目录建好、chown 给 www，于是
# 「安装成功、小页面正常」，直到大上传 / 大 PHP 响应（> fastcgi_buffers）才以
# EROFS 500 失败，error.log 里才有 Read-only file system。
# 这里读实际主配置里的 *_temp_path（不做猜测），检查目录存在、不在只读系统目录、
# 属主与写权限正确——这是唯一能在流量到来前发现该问题的入口。
_health_nginx_tmp_paths() {
    awk '
        /^[[:space:]]*(client_body|proxy|fastcgi|uwsgi|scgi)_temp_path[[:space:]]/ {
            line = $0
            sub(/^[[:space:]]*[a-z_]*_temp_path[[:space:]]+/, "", line)
            sub(/;.*/, "", line)
            sub(/^"/, "", line)
            sub(/".*/, "", line)
            sub(/[[:space:]].*/, "", line)
            if (line != "") print line
        }
    ' "$1" 2>/dev/null
}

health_check_nginx_tmp() {
    local conf=${NGINX_CONF:-} d owner mode problems='' n=0 okdirs=0
    local -a dirs=()
    if ! _health_nginx_present; then
        health_add nginx-tmp skip 'Nginx 临时目录' '未安装'
        return 0
    fi
    if (( HEALTH_NGINX_RUNNING == 0 )); then
        health_add nginx-tmp skip 'Nginx 临时目录' 'Nginx 未运行，跳过'
        return 0
    fi
    if [[ -z $conf || ! -f $conf ]]; then
        health_add nginx-tmp skip 'Nginx 临时目录' "未找到 Nginx 主配置（${conf:-NGINX_CONF 未设置}）"
        return 0
    fi
    mapfile -t dirs < <(_health_nginx_tmp_paths "$conf")
    if ((${#dirs[@]} == 0)); then
        health_add nginx-tmp warn 'Nginx 临时目录' \
            '主配置未显式设置 *_temp_path：默认落在安装前缀下，unit 启用 ProtectSystem=full 时会被只读挂载拦截（大上传/大响应 500）；重跑 oneghost 生成托管配置'
        return 0
    fi
    for d in "${dirs[@]}"; do
        if [[ ! -d $d ]]; then
            problems+=" ${d}（不存在）"
            ((n++))
            continue
        fi
        case $d in
            /usr/*|/boot/*)
                problems+=" ${d}（位于只读系统目录）"
                ((n++))
                continue
                ;;
        esac
        owner=$(stat -c %U -- "$d" 2>/dev/null || printf '')
        mode=$(stat -c %a -- "$d" 2>/dev/null || printf '')
        if [[ -n ${RUN_USER:-} && -n $owner && $owner != "$RUN_USER" ]]; then
            problems+=" ${d}（属主 ${owner}，应为 ${RUN_USER}）"
            ((n++))
            continue
        fi
        if [[ $mode =~ ^[0-7]+$ ]] && (( (8#$mode & 0200) == 0 )); then
            problems+=" ${d}（缺属主写权限，mode ${mode}）"
            ((n++))
            continue
        fi
        ((okdirs++))
    done
    if (( n > 0 )); then
        health_add nginx-tmp crit 'Nginx 临时目录' \
            "不可用：${problems}；nginx 会 500（EROFS/权限），逐项修复后 systemctl restart nginx"
    else
        health_add nginx-tmp ok 'Nginx 临时目录' "${okdirs} 个目录可写（${dirs[0]%/*}）"
    fi
}

# ---------------------------------------------------------------------------
# 日志轮转
# ---------------------------------------------------------------------------
# 规则写进 /etc/logrotate.d 不等于会执行：精简镜像 / 容器里常常没有 logrotate
# 包，规则永远不跑，日志无限增长直到打满磁盘。这里同时看三件事：托管规则是否
# 存在、logrotate 是否装了、上次运行是否在 48 小时内（状态文件 mtime）。
_health_logrotate_bin() { command -v logrotate >/dev/null 2>&1; }

_health_logrotate_rules() {
    local d=${HEALTH_LOGROTATE_DIR:-/etc/logrotate.d} f
    for f in "$d"/oneghost-*; do
        [[ -f $f ]] && printf '%s\n' "$f"
    done
}

_health_logrotate_state_file() {
    local f
    for f in /var/lib/logrotate/status /var/lib/logrotate/logrotate.status; do
        [[ -f $f ]] && { printf '%s' "$f"; return 0; }
    done
    return 1
}

_health_logrotate_state_age() {
    local f m
    f=$(_health_logrotate_state_file) || return 1
    m=$(stat -c %Y -- "$f" 2>/dev/null) || return 1
    printf '%s' "$(( $(date +%s) - m ))"
}

health_check_logrotate() {
    local age=''
    local -a rules=()
    mapfile -t rules < <(_health_logrotate_rules)
    if ((${#rules[@]} == 0)); then
        health_add logrotate skip '日志轮转' '未找到托管轮转规则（尚未安装 Nginx / 未执行 install）'
        return 0
    fi
    if ! _health_logrotate_bin; then
        health_add logrotate warn '日志轮转' \
            "已写入 ${#rules[@]} 份托管规则，但未安装 logrotate：规则不会执行，日志会无限增长；安装：apt-get install logrotate / dnf install logrotate"
        return 0
    fi
    age=$(_health_logrotate_state_age 2>/dev/null || printf '')
    if [[ -z $age ]]; then
        health_add logrotate ok '日志轮转' "logrotate 已安装，${#rules[@]} 份托管规则待首次执行（每日）"
        return 0
    fi
    if [[ $age =~ ^[0-9]+$ ]] && (( age > 172800 )); then
        health_add logrotate warn '日志轮转' \
            "logrotate 已安装，但最近一次运行在 $((age / 3600)) 小时前（>48h）：检查 logrotate.timer / cron 是否启用"
    else
        health_add logrotate ok '日志轮转' "logrotate 已安装，${#rules[@]} 份托管规则，最近运行 $((age / 3600)) 小时前"
    fi
}

# ---------------------------------------------------------------------------
# 端口 / 磁盘 / 内存
# ---------------------------------------------------------------------------
_health_https_present() {
    local f
    for f in "${STATE_DIR:-}"/certs/*; do
        [[ -f $f ]] && return 0
    done
    return 1
}

_health_port_listening() {
    local port=$1 out=''
    if command -v ss >/dev/null 2>&1; then
        out=$(ss -ltn 2>/dev/null || true)
        text_has "[:.]${port}[[:space:]]" "$out" && return 0
        return 1
    fi
    if command -v netstat >/dev/null 2>&1; then
        out=$(netstat -ltn 2>/dev/null || true)
        text_has "[:.]${port}[[:space:]]" "$out" && return 0
        return 1
    fi
    # 没有 ss/netstat 时用 bash 自身连一下本机端口；已监听即可建立连接
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
        { exec 3>&-; } 2>/dev/null || true
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# PHP-FPM 池饱和
# ---------------------------------------------------------------------------
# 只查「unit 是否 active」发现不了池打满：进程都在运行，但 pm.max_children 已用尽，
# 新请求全部排在 listen 队列里，用户看到的是 502/504 而不是服务宕机。
# 这里按 pool 文件里的 pm.max_children 与「该 pool 的存活 worker 数」比较。
# 统计口径：worker 进程的 cmdline 里带 `pool <名字>`（php-fpm master 会这样启动子进程）；
# 读不到时只报 skip，不做任何推断。
_health_fpm_pool_dirs() {
    local d
    for d in /etc/php/*/fpm/pool.d /etc/php-fpm.d; do
        [[ -d $d ]] && printf '%s\n' "$d"
    done
}

# 输出 name<TAB>max_children
_health_fpm_pools() {
    local d f name max name_cur
    while IFS= read -r d; do
        for f in "$d"/*.conf; do
            [[ -f $f ]] || continue
            # 托管 pool 才有 pm.max_children；用户 pool 也一并检查（同样会打满）
            max=$(awk -F'[= ]+' 'tolower($1) == "pm.max_children" { print $2; exit }' "$f" 2>/dev/null)
            [[ $max =~ ^[0-9]+$ ]] || continue
            name=$(awk '/^\[[^]]+\]/ { gsub(/[][]/, ""); print; exit }' "$f" 2>/dev/null)
            [[ -n $name ]] || name=$(basename "$f" .conf)
            printf '%s\t%s\n' "$name" "$max"
        done
    done < <(_health_fpm_pool_dirs)
}

# 某个 pool 当前存活的 worker 数；ps 不可用或无匹配时返回非 0
_health_fpm_workers() {
    local pool=$1 n
    command -v ps >/dev/null 2>&1 || return 1
    n=$(ps -eo args= 2>/dev/null | grep -c -- "^php-fpm: pool ${pool}\$" || true)
    [[ $n =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$n"
}

health_check_fpm_pools() {
    local name max used pct warn_pct
    warn_pct=$(_health_int "${HEALTH_FPM_POOL_WARN_PCT:-}" 90)
    local rows
    rows=$(_health_fpm_pools)
    if [[ -z $rows ]]; then
        health_add fpm-pools skip 'PHP-FPM 池容量' '未找到带 pm.max_children 的 pool 配置'
        return 0
    fi
    while IFS=$'\t' read -r name max; do
        [[ -n $name && -n $max ]] || continue
        (( max > 0 )) || continue
        if ! used=$(_health_fpm_workers "$name"); then
            health_add "fpm-pool-$name" skip "PHP-FPM 池 $name" '无法读取 worker 进程数（缺少 ps）'
            continue
        fi
        pct=$(( used * 100 / max ))
        if (( pct >= warn_pct )); then
            if (( used >= max )); then
                health_add "fpm-pool-$name" crit "PHP-FPM 池 $name" \
                    "已用满 ${used}/${max}（${pct}%）：新请求会排队，表现为 502/504；调大 pm.max_children 或排查慢请求"
            else
                health_add "fpm-pool-$name" warn "PHP-FPM 池 $name" \
                    "接近上限 ${used}/${max}（${pct}%，阈值 ${warn_pct}%）"
            fi
        else
            health_add "fpm-pool-$name" ok "PHP-FPM 池 $name" "worker ${used}/${max}（${pct}%）"
        fi
    done <<<"$rows"
    return 0
}

health_check_ports() {
    if ! is_true "${HEALTH_CHECK_PORTS:-yes}"; then
        health_add port-80 skip 'HTTP 端口 80' '已关闭端口检查（HEALTH_CHECK_PORTS=no）'
        health_add port-443 skip 'HTTPS 端口 443' '已关闭端口检查（HEALTH_CHECK_PORTS=no）'
        return 0
    fi
    if (( HEALTH_NGINX_RUNNING == 0 )); then
        health_add port-80 skip 'HTTP 端口 80' 'Nginx 未运行，跳过端口检查'
        health_add port-443 skip 'HTTPS 端口 443' 'Nginx 未运行，跳过端口检查'
        return 0
    fi

    if _health_port_listening 80; then
        health_add port-80 ok 'HTTP 端口 80' '正在监听'
    else
        health_add port-80 crit 'HTTP 端口 80' '未监听：检查 nginx 配置与防火墙'
    fi

    if ! _health_https_present; then
        health_add port-443 skip 'HTTPS 端口 443' '没有脚本管理的证书'
    elif _health_port_listening 443; then
        health_add port-443 ok 'HTTPS 端口 443' '正在监听'
    else
        health_add port-443 crit 'HTTPS 端口 443' '未监听：检查证书与 443 server 配置'
    fi
}

_health_disk_used_pct() {
    local pct
    pct=$(df -Pk / 2>/dev/null | awk 'NR==2 {gsub(/%/, "", $5); print $5}')
    [[ $pct =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$pct"
}

health_check_disk() {
    local warn crit pct
    warn=$(_health_int "${HEALTH_DISK_WARN:-}" 85)
    crit=$(_health_int "${HEALTH_DISK_CRIT:-}" 95)
    if ! pct=$(_health_disk_used_pct); then
        health_add disk warn '磁盘使用' '无法读取根分区使用率（df 不可用）'
        return 0
    fi
    if (( pct >= crit )); then
        health_add disk crit '磁盘使用' "根分区已用 ${pct}%（严重阈值 ${crit}%）"
    elif (( pct >= warn )); then
        health_add disk warn '磁盘使用' "根分区已用 ${pct}%（告警阈值 ${warn}%）"
    else
        health_add disk ok '磁盘使用' "根分区已用 ${pct}%"
    fi
}

_health_mem_used_pct() {
    local total avail pct
    total=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
    avail=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null)
    if [[ -z $avail ]]; then
        avail=$(awk '/^MemFree:|^Buffers:|^Cached:/ {s += $2} END {print s}' /proc/meminfo 2>/dev/null)
    fi
    [[ $total =~ ^[0-9]+$ && $avail =~ ^[0-9]+$ ]] || return 1
    (( total > 0 )) || return 1
    pct=$(( (total - avail) * 100 / total ))
    (( pct < 0 )) && pct=0
    (( pct > 100 )) && pct=100
    printf '%s' "$pct"
}

health_check_memory() {
    local warn crit pct
    warn=$(_health_int "${HEALTH_MEM_WARN:-}" 90)
    crit=$(_health_int "${HEALTH_MEM_CRIT:-}" 98)
    if ! pct=$(_health_mem_used_pct); then
        health_add memory warn '内存使用' '无法读取 /proc/meminfo'
        return 0
    fi
    if (( pct >= crit )); then
        health_add memory crit '内存使用' "已用 ${pct}%（严重阈值 ${crit}%）"
    elif (( pct >= warn )); then
        health_add memory warn '内存使用' "已用 ${pct}%（告警阈值 ${warn}%）"
    else
        health_add memory ok '内存使用' "已用 ${pct}%"
    fi
}

# ---------------------------------------------------------------------------
# 证书 / 备份 / 待重启
# ---------------------------------------------------------------------------
_health_cert_days() {
    local cert=$1 end epoch
    [[ -n $cert && -r $cert ]] || return 1
    command -v openssl >/dev/null 2>&1 || return 1
    end=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2-) || return 1
    [[ -n $end ]] || return 1
    epoch=$(date -d "$end" +%s 2>/dev/null) || return 1
    printf '%s' $(( (epoch - $(date +%s)) / 86400 ))
}

health_check_certs() {
    local warn crit f domain cert days found=0
    warn=$(_health_int "${HEALTH_CERT_WARN_DAYS:-}" 14)
    crit=$(_health_int "${HEALTH_CERT_CRIT_DAYS:-}" 7)
    for f in "${STATE_DIR:-}"/certs/*; do
        [[ -f $f ]] || continue
        found=1
        domain=$(awk -F= '$1 == "domain" {print $2; exit}' "$f" 2>/dev/null)
        cert=$(awk -F= '$1 == "fullchain" {print $2; exit}' "$f" 2>/dev/null)
        [[ -n $domain ]] || domain=$(basename "$f")
        if ! days=$(_health_cert_days "$cert"); then
            health_add "cert-$domain" warn "证书 $domain" "无法读取证书到期时间（${cert:-未登记 fullchain}）"
            continue
        fi
        if (( days <= crit )); then
            health_add "cert-$domain" crit "证书 $domain" "剩余 ${days} 天（严重阈值 ${crit} 天）"
        elif (( days <= warn )); then
            health_add "cert-$domain" warn "证书 $domain" "剩余 ${days} 天（告警阈值 ${warn} 天）"
        else
            health_add "cert-$domain" ok "证书 $domain" "剩余 ${days} 天"
        fi
    done
    (( found == 0 )) && health_add certs skip '证书' '没有脚本管理的证书'
}

_health_meta_get() {
    local file=$1 key=$2
    [[ -f $file ]] || return 1
    awk -v k="$key" '
        index($0, k "=") == 1 {
            v = substr($0, length(k) + 2)
            gsub(/^"|"$/, "", v)
            print v
            exit
        }
    ' "$file"
}

_health_backup_latest_epoch() {
    local d at epoch latest=''
    for d in "${BACKUP_ROOT:-}"/run-*; do
        [[ -d $d && -f $d/.backup-meta ]] || continue
        at=$(_health_meta_get "$d/.backup-meta" BACKUP_CREATED_AT 2>/dev/null || true)
        [[ -n $at ]] || continue
        epoch=$(date -d "$at" +%s 2>/dev/null) || continue
        [[ -z $latest || $epoch -gt $latest ]] && latest=$epoch
    done
    [[ -n $latest ]] || return 1
    printf '%s' "$latest"
}

health_check_backup() {
    local warn crit epoch age
    if ! is_true "${BACKUP_SCHEDULE:-no}"; then
        health_add backup skip '最近备份' '未启用定时备份（BACKUP_SCHEDULE=no）'
        return 0
    fi
    # 连续失败优先判断：这个信号比「最后成功多久前」更早、更准。
    # 场景：备份每天失败，但最后一次成功是 30 小时前（未达 36h 告警线）
    # → 只看时间会一直显示正常，实际已经在丢备份。
    local _fails=0 _reason=''
    if declare -F backup_consecutive_failures >/dev/null 2>&1; then
        _fails=$(backup_consecutive_failures 2>/dev/null || printf '0')
        [[ $_fails =~ ^[0-9]+$ ]] || _fails=0
        _reason=$(backup_last_failure_reason 2>/dev/null || printf '')
    fi
    # 容差可配：容差 = 连续失败几次才告警。
    #   默认 2 —— 偶发的网络抖动 / 磁盘临时满不该立刻告警；
    #   设 1   —— 严格模式，第一次失败就报（适合对备份要求高的场景）。
    # 严重级别 = 容差 + 1，保证两级之间有区分度。
    local _tol _crit_at
    _tol=$(_health_int "${HEALTH_BACKUP_FAIL_TOLERANCE:-}" 2)
    (( _tol < 1 )) && _tol=1
    _crit_at=$(( _tol + 1 ))
    if (( _fails >= _crit_at )); then
        health_add backup-fail crit '备份连续失败' \
            "已连续失败 ${_fails} 次（最近原因：${_reason:-未知}）；请检查日志与磁盘"
        return 0
    elif (( _fails >= _tol )); then
        health_add backup-fail warn '备份连续失败' \
            "已连续失败 ${_fails} 次（最近原因：${_reason:-未知}）"
    fi

    warn=$(_health_int "${HEALTH_BACKUP_WARN_HOURS:-}" 36)
    crit=$(_health_int "${HEALTH_BACKUP_CRIT_HOURS:-}" 72)
    if ! epoch=$(_health_backup_latest_epoch) || [[ -z $epoch ]]; then
        health_add backup warn '最近备份' '尚未生成任何完整备份'
        return 0
    fi
    age=$(( ($(date +%s) - epoch) / 3600 ))
    (( age < 0 )) && age=0
    if (( age >= crit )); then
        health_add backup crit '最近备份' "最近一次完整备份在 ${age} 小时前（严重阈值 ${crit}h）"
    elif (( age >= warn )); then
        health_add backup warn '最近备份' "最近一次完整备份在 ${age} 小时前（告警阈值 ${warn}h）"
    else
        health_add backup ok '最近备份' "最近一次完整备份在 ${age} 小时前"
    fi
}

# 自动安全更新已启用时，用本地索引判断是否有待安装的安全更新。
# 只读：apt-get -s 不落盘；dnf -C 只用缓存，不联网刷新。
_health_security_updates_count() {
    local kind=$1 out rc n
    case $kind in
        unattended-upgrades)
            command -v apt-get >/dev/null 2>&1 || return 1
            out=$(apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null) || return 1
            n=$(printf '%s\n' "$out" | grep -cE 'Debian-Security|Ubuntu.*-security|-[Ss]ecurity' || true)
            printf '%s' "${n:-0}"
            ;;
        dnf-automatic)
            command -v dnf >/dev/null 2>&1 || return 1
            out=$(dnf -C -q check-update --security 2>/dev/null)
            rc=$?
            case $rc in
                0) printf '0' ;;
                100)
                    n=$(printf '%s\n' "$out" | grep -c '^[^[:space:]]' || true)
                    (( n > 0 )) || n=1
                    printf '%s' "$n"
                    ;;
                *) return 1 ;;
            esac
            ;;
        *) return 1 ;;
    esac
}

health_check_updates() {
    local kind n
    if ! is_true "${AUTO_SECURITY_UPDATES:-no}"; then
        health_add updates skip '安全更新' '未启用自动安全更新（AUTO_SECURITY_UPDATES=no）'
        return 0
    fi
    kind=$(state_get sysbase-security 2>/dev/null || true)
    case $kind in
        unattended-upgrades|dnf-automatic) ;;
        *)
            health_add updates skip '安全更新' '自动更新尚未应用（install / refresh 后可用）'
            return 0
            ;;
    esac
    if ! n=$(_health_security_updates_count "$kind") || [[ ! $n =~ ^[0-9]+$ ]]; then
        health_add updates skip '安全更新' '无法读取本地更新索引（先运行 apt-get update / dnf makecache）'
        return 0
    fi
    if (( n > 0 )); then
        health_add updates warn '安全更新' "有 $n 个待安装的安全更新（自动更新已启用）"
    else
        health_add updates ok '安全更新' '无待安装的安全更新'
    fi
}

_health_reboot_required() {
    [[ -e /var/run/reboot-required || -e /run/reboot-required ]] && return 0
    if command -v needs-restarting >/dev/null 2>&1; then
        local out
        if command -v timeout >/dev/null 2>&1; then
            out=$(timeout 15 needs-restarting -r 2>/dev/null || true)
        else
            out=$(needs-restarting -r 2>/dev/null || true)
        fi
        [[ $out == *'Reboot is required'* ]] && return 0
    fi
    return 1
}

health_check_reboot() {
    if _health_reboot_required; then
        health_add reboot warn '待重启' '系统提示需要重启（内核 / 核心库已更新）'
    else
        health_add reboot ok '待重启' '无需重启'
    fi
}

# ---------------------------------------------------------------------------
# 输出
# ---------------------------------------------------------------------------
_health_json_escape() {
    local s=${1:-}
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}

health_print_text() {
    local i prefix lvl level_text
    printf '\n===== OneGhost 健康检查 =====\n'
    if ((${#HEALTH_KEYS[@]})); then
        for i in "${!HEALTH_KEYS[@]}"; do
            case ${HEALTH_STATUS[$i]} in
                ok)   prefix='[ OK ]' ;;
                warn) prefix='[WARN]' ;;
                crit) prefix='[FAIL]' ;;
                *)    prefix='[SKIP]' ;;
            esac
            printf '%s %s：%s\n' "$prefix" "${HEALTH_LABELS[$i]}" "${HEALTH_DETAILS[$i]}"
        done
    fi
    health_level; lvl=$?
    local pexit; pexit=$(_health_process_exit "$lvl")
    case $lvl in
        0) level_text='正常' ;;
        1) level_text='告警' ;;
        *) level_text='严重' ;;
    esac
    printf '结论：%s（退出码 %s）\n' "$level_text" "$pexit"
}

health_print_json() {
    local i first=1 lvl status pexit
    health_level; lvl=$?
    pexit=$(_health_process_exit "$lvl")
    case $lvl in
        0) status=ok ;;
        1) status=warning ;;
        *) status=critical ;;
    esac
    printf '{\n'
    printf '  "status": "%s",\n' "$status"
    printf '  "exit_code": %s,\n' "$pexit"
    printf '  "severity": %d,\n' "$lvl"
    printf '  "generated_at": "%s",\n' "$(_health_json_escape "$(date -Iseconds)")"
    printf '  "hostname": "%s",\n' "$(_health_json_escape "$(hostname 2>/dev/null || printf unknown)")"
    printf '  "checks": ['
    if ((${#HEALTH_KEYS[@]})); then
        printf '\n'
        for i in "${!HEALTH_KEYS[@]}"; do
            (( first )) || printf ',\n'
            first=0
            printf '    {"key": "%s", "label": "%s", "status": "%s", "detail": "%s"}' \
                "$(_health_json_escape "${HEALTH_KEYS[$i]}")" \
                "$(_health_json_escape "${HEALTH_LABELS[$i]}")" \
                "$(_health_json_escape "${HEALTH_STATUS[$i]}")" \
                "$(_health_json_escape "${HEALTH_DETAILS[$i]}")"
        done
        printf '\n  '
    fi
    printf ']\n}\n'
}

# ---------------------------------------------------------------------------
# 告警：只按异常项推送，key = health-<检查项>，由 notify_send 做 12h 节流
# ---------------------------------------------------------------------------
_health_notify_enabled() {
    local ch IFS=','
    for ch in ${NOTIFY_CHANNELS:-none}; do
        ch=${ch//[[:space:]]/}
        case $ch in
            webhook|mail) return 0 ;;
        esac
    done
    return 1
}

health_notify() {
    local level=$1 i lvl
    (( level > 0 )) || return 0
    _health_notify_enabled || return 0
    if ! declare -F notify_send >/dev/null 2>&1; then
        log_warn '检测到异常，但通知模块未加载，跳过告警'
        return 0
    fi
    if ((${#HEALTH_KEYS[@]})); then
        for i in "${!HEALTH_KEYS[@]}"; do
            case ${HEALTH_STATUS[$i]} in
                crit) lvl=CRITICAL ;;
                warn) lvl=WARNING ;;
                *) continue ;;
            esac
            notify_send "$lvl" "健康检查：${HEALTH_LABELS[$i]}" \
                "${HEALTH_DETAILS[$i]}
主机：$(hostname 2>/dev/null || printf unknown)
时间：$(date -Iseconds)" \
                "health-${HEALTH_KEYS[$i]}" || true
        done
    fi
    return 0
}


# ---------------------------------------------------------------------------
# SELinux：数据库 socket 与站点可写目录
# ---------------------------------------------------------------------------
# Rocky 10 / RHEL 10 上 MariaDB 的 systemd unit 没有加载 mysqld_t，进程停在
# unconfined_service_t；而 PHP-FPM 是 httpd_t，两者之间没有 connectto 规则。
# 表现很有误导性：PHP 用 DB_HOST=localhost（unix socket）报「数据库连接错误」，
# 改成 127.0.0.1（TCP，已被 httpd_can_network_connect_db 放行）就好了——
# 用户会以为是 WordPress 或账号问题，实际是 SELinux。这里只读检查并给建议。
# AVC 拒绝摘要：只统计**最近 N 分钟**（默认 10），并按下文合并同一类拒绝。
# 按「今天」统计会把几小时前、已经修好的问题一直报出来——真机实测：WordPress
# 连不上的那段时间留下 238 条，修好之后检查还在报警，用户没法判断现状。
_health_selinux_avc_summary() {
    command -v ausearch >/dev/null 2>&1 || { printf '0\n'; return 0; }
    local raw
    raw=$(ausearch -m avc -ts recent 2>/dev/null || true)
    [[ -n $raw ]] || { printf '0\n'; return 0; }
    # 统计「总数 + 前 3 类（comm + tclass）」，让用户一眼看出是不是同一个原因。
    printf '%s' "$raw" | awk '
        /denied/ {
            n++
            comm="?"; tc="?"; perm="?"; tctx="?"; dest=""
            if (match($0, /comm="[^"]*"/))   { comm=substr($0, RSTART+6, RLENGTH-7) }
            if (match($0, /tclass=[^ ]+/))     { tc=substr($0, RSTART+7, RLENGTH-7) }
            if (match($0, /denied  *\{ [a-z_]+ \}/)) {
                perm=$0; sub(/.*\{ /, "", perm); sub(/ \}.*/, "", perm)
            }
            if (match($0, /tcontext=[^ ]+/))   { tctx=substr($0, RSTART+10, RLENGTH-10) }
            if (match($0, /dest=[0-9]+/))      { dest=substr($0, RSTART+5, RLENGTH-5) }
            # 类型名（user:role:type:level 的第 3 段）
            tt=tctx; sub(/^[^:]*:[^:]*:/, "", tt); sub(/:.*/, "", tt)
            key=comm "/" tc
            c[key]++
            # 供修复建议使用：权限/目标类型/端口三元组去重计数
            sk=perm "|" tt "|" dest
            s[sk]++
        }
        END {
            printf "%d", n+0
            for (k in c) printf "\ncls\t%s:%d", k, c[k]
            for (k in s) printf "\nsig\t%s:%d", k, s[k]
            printf "\n"
        }' 2>/dev/null || printf '0\n'
}

# 取路径的 SELinux 类型（标签的第三段）。
# ls -Z 与 ls -Zd 的列数不同（前者末尾是路径、后者开头是标签），所以从
# 标签本身下手：在这行里找形如 a:b:c 的段，取第一个的 c 部分。
_health_selinux_domain() {
    local p=$1 dflag=${2:-0} out lbl
    if [[ $dflag == 1 ]]; then
        out=$(ls -Zd -- "$p" 2>/dev/null || true)
    else
        out=$(ls -Z -- "$p" 2>/dev/null || true)
    fi
    [[ -n $out ]] || { printf ''; return 0; }
    lbl=$(printf '%s' "$out" | tr ' ' '\n' | grep -E '^[a-z_]+:[a-z_]+:[a-z_]+:' | head -n1)
    # 标签形如 user:role:type:level；类型是第 3 段。
    # 不能取最后一段——那是 MLS 级别（s0），不是类型（真机踩过）。
    printf '%s' "$lbl" | cut -d: -f3
}

# socket 判定走接缝：函数定义在**顶层**而不是 health_check_selinux 内部。
# 定义在内部会覆盖测试桩（每次调用重新定义一遍），断言就空转了（实测踩过）。
# getsebool 结果缓存：一次 health 里同一布尔值只查一次，且便于测试注入。
# 放在顶层而不是检查函数内部——定义在内部会覆盖测试桩（踩过）。
_health_selinux_bool_on() {
    local b=${1:-} out
    [[ -n $b ]] || return 1
    out=$(getsebool "$b" 2>/dev/null || true)
    [[ $out == *'--> on'* ]]
}

_health_is_socket() { [[ -S ${1:-} ]]; }

health_check_selinux() {
    local state db_sock dom avc_n avc_raw avc_tail f sub site bad=''
    state=$(syssec_selinux_state 2>/dev/null || printf 'Disabled')
    if [[ $state != Enforcing ]]; then
        health_add selinux skip 'SELinux' "未启用（${state}），不检查"
        return 0
    fi
    # 1) 数据库 socket 的域：httpd_t 需要有到它的 connectto 权限
    db_sock=''
    if _health_is_socket "${DB_SOCKET:-}"; then
        db_sock=$DB_SOCKET
    elif [[ -S /var/lib/mysql/mysql.sock ]]; then
        db_sock=/var/lib/mysql/mysql.sock
    fi
    if [[ -n $db_sock ]]; then
        dom=$(_health_selinux_domain "$db_sock" 0)
        if [[ $dom == unconfined_service_t ]]; then
            health_add selinux warn 'SELinux / 数据库 socket' \
                "${db_sock} 域为 unconfined_service_t，PHP-FPM（httpd_t）连不上：站点请用 DB_HOST=127.0.0.1 走 TCP，或修正 MariaDB unit 的 SELinux 类型"
        else
            health_add selinux ok 'SELinux / 数据库 socket' "域 ${dom:-未知}"
        fi
    else
        health_add selinux skip 'SELinux / 数据库 socket' '未找到数据库 socket'
    fi
    # 2) 站点可写子目录：标签不对时应用写文件会被静默拒绝
    if [[ -n ${WEB_ROOT_BASE:-} && -d $WEB_ROOT_BASE ]]; then
        for f in "$WEB_ROOT_BASE"/*; do
            [[ -d $f ]] || continue
            site=${f##*/}
            [[ $site == _acme || $site == .* ]] && continue
            for sub in $SELINUX_RW_SUBDIRS; do
                [[ -d "$f/$sub" ]] || continue
                dom=$(_health_selinux_domain "$f/$sub" 1)
                [[ $dom == httpd_sys_rw_content_t ]] && continue
                bad+=" ${site}/${sub}(${dom:-未知})"
            done
        done
        if [[ -n $bad ]]; then
            health_add selinux warn 'SELinux / 站点可写目录' \
                "以下目录不是 httpd_sys_rw_content_t，应用写文件会被拒：${bad# }；重跑 oneghost site set 或 restorecon -R"
        else
            health_add selinux ok 'SELinux / 站点可写目录' '可写子目录标签正确'
        fi
    fi
    # 3) 最近 10 分钟的 AVC 拒绝：给数量、分类，并按拒绝特征给修复建议
    local avc_raw avc_cls avc_sig avc_hint=''
    avc_raw=$(_health_selinux_avc_summary)
    avc_n=$(printf '%s\n' "$avc_raw" | head -n1)
    avc_cls=$(printf '%s\n' "$avc_raw" | grep '^cls' | cut -f2- | grep -v '^$' | sort -t: -k2,2nr | head -n3 | paste -sd' ' - 2>/dev/null || printf '')
    avc_sig=$(printf '%s\n' "$avc_raw" | grep '^sig' | cut -f2- || printf '')
    if [[ $avc_n =~ ^[0-9]+$ ]] && (( 10#$avc_n > 0 )); then
        # 建议映射：只覆盖「有明确、低风险修法」的几种常见情形。
        # 认不出来就只报事实，不乱给命令。
        # 每条建议前先看当前状态：用户可能已经照做了，而旧拒绝还在窗口里——
        # 那时再推荐同一个命令，等于让人重复执行已经生效的操作（真机踩到：
        # setsebool 之后 wp-cron 不再被拒，告警仍在教人 setsebool）。
        if printf '%s\n' "$avc_sig" | grep -qE '^name_connect\|(http_port_t|https_port_t)'; then
            if _health_selinux_bool_on httpd_can_network_connect; then
                avc_hint='httpd_can_network_connect 已开启，这是修复前的旧记录，窗口过期后自动消失；若仍持续产生新拒绝，用 audit2allow 生成精确策略'
            else
                avc_hint='PHP 在访问本机 HTTP(S) 端口被拒（典型是 WordPress loopback / wp-cron）；测试环境可执行：sudo setsebool -P httpd_can_network_connect on；生产建议 sudo ausearch -m avc -ts recent | grep name_connect | audit2allow -M oneghost-php-http 后 semodule -i'
            fi
        elif printf '%s\n' "$avc_sig" | grep -qE '^name_connect\|mysqld_port_t'; then
            if _health_selinux_bool_on httpd_can_network_connect_db; then
                avc_hint='httpd_can_network_connect_db 已开启，这是修复前的旧记录；若仍持续产生，检查数据库是否在非标准端口'
            else
                avc_hint='PHP 连数据库端口被拒；执行：sudo setsebool -P httpd_can_network_connect_db on'
            fi
        elif printf '%s\n' "$avc_sig" | grep -q 'connectto|unconfined_service_t'; then
            avc_hint='PHP 连数据库 unix socket 被拒（MariaDB 跑在 unconfined_service_t）；站点请用 DB_HOST=127.0.0.1 走 TCP'
        elif printf '%s\n' "$avc_sig" | grep -qE 'write\|httpd_sys_content_t'; then
            avc_hint='PHP 写站点目录被拒；重跑 oneghost site set 让可写子目录打上 httpd_sys_rw_content_t'
        fi
        health_add selinux warn 'SELinux / 拒绝记录' \
            "最近 10 分钟有 ${avc_n} 条 AVC 拒绝${avc_cls:+（${avc_cls}）}${avc_hint:+；${avc_hint}}"
    else
        health_add selinux ok 'SELinux / 拒绝记录' '最近 10 分钟无 AVC 拒绝'
    fi
    return 0
}



# 提示「大版本升级要走 oneghost」。
# 不查仓库（health 保持本地只读、不依赖包管理器元数据），只把用户该知道的规则
# 说出来：包管理器不会迁移数据字典，跨大版本直接 update 会让服务起不来。
# 需要按仓库实际版本判断时用 tools/check-versions.sh（会读本地元数据）。
# 取已装组件的版本：只用各模块已有的探测函数，且它们缺席时静默跳过——
# health 可能在模块未加载的场景被调用（只读检查、测试），不能假设函数都在。
_health_major_policy_version() {
    local fn=$1
    declare -F "$fn" >/dev/null 2>&1 || { printf ''; return 0; }
    "$fn" 2>/dev/null | head -n1 | tr -d '[:space:]'
}

health_check_major_upgrade_policy() {
    local items='' v
    v=$(_health_major_policy_version db_installed_version)
    [[ -n $v ]] && items+=" MariaDB/MySQL ${v}（db-upgrade）"
    v=$(_health_major_policy_version postgresql_installed_version)
    [[ -n $v ]] && items+=" PostgreSQL ${v}（db-upgrade）"
    # PHP 版本从二进制问：remi 只有一个 /etc/php-fpm.conf，没有按版本分的目录
    if command -v php >/dev/null 2>&1; then
        v=$(php -v 2>/dev/null | head -n1 | grep -oE '^PHP [0-9]+\.[0-9]+' | awk '{print $2}')
        [[ -n $v ]] && items+=" PHP ${v}（install --with php）"
    fi
    if [[ -n $items ]]; then
        health_add major-policy ok '大版本升级方式' \
            "${items# }：跨大版本请走 oneghost 对应动作，不要直接 dnf update / apt upgrade（包管理器不迁移数据字典与配置布局，可能导致服务无法启动）；按仓库实际版本判断用 bash tools/check-versions.sh"
    else
        health_add major-policy skip '大版本升级方式' '未检测到数据库 / PHP'
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 入口：do_health text|json；返回 0/1/2（调用方据此设置进程退出码）
# ---------------------------------------------------------------------------
do_health() {
    local mode=${1:-text} lvl
    health_reset
    health_check_services
    health_check_nginx_tmp
    health_check_logrotate
    if declare -F health_check_jdk_security >/dev/null 2>&1; then
        health_check_jdk_security
    fi
    if declare -F health_check_php_security >/dev/null 2>&1; then
        health_check_php_security
    fi
    health_check_fpm_pools
    health_check_ports
    health_check_disk
    health_check_memory
    health_check_certs
    if declare -F health_check_selinux >/dev/null 2>&1; then
        health_check_selinux
    fi
    health_check_backup
    health_check_updates
    if declare -F health_check_major_upgrade_policy >/dev/null 2>&1; then
        health_check_major_upgrade_policy
    fi
    health_check_reboot
    health_check_state_drift
    case $mode in
        json) health_print_json ;;
        *)    health_print_text ;;
    esac
    health_level; lvl=$?
    health_notify "$lvl" || true
    _health_write_status "$lvl" || true
    (( lvl == 2 )) && return 2
    return 0
}

# ---------------------------------------------------------------------------
# 定时器：systemd timer（与备份 timer 同一套写法）
# ---------------------------------------------------------------------------
_health_oncalendar() {
    local v=''
    if [[ ${HEALTH_TIME:-} =~ ^[0-9]{1,2}:[0-9]{2}$ ]]; then
        [[ ${HEALTH_TIME} =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]] \
            && v="*-*-* ${BASH_REMATCH[1]}:${BASH_REMATCH[2]}:00"
    elif [[ -z ${HEALTH_TIME:-} ]]; then
        v='*-*-* 07:00:00'
    else
        v=${HEALTH_TIME}
    fi
    [[ -n $v ]] || v='*-*-* 07:00:00'
    if ws_valid_oncalendar "$v"; then
        printf '%s' "$v"
    else
        log_warn "HEALTH_TIME 不是合法的 OnCalendar / HH:MM：${HEALTH_TIME:-}，回退为 07:00"
        printf '%s' '*-*-* 07:00:00'
    fi
}

health_remove_schedule() {
    local unitd changed=0
    unitd=$(_health_unit_dir)
    if [[ -f $unitd/oneghost-health.timer || -f $unitd/oneghost-health.service ]]; then
        if has_systemd; then
            run_nofail systemctl disable --now oneghost-health.timer || true
            run_nofail systemctl stop oneghost-health.service || true
        fi
        rm -f -- "$unitd/oneghost-health.timer" "$unitd/oneghost-health.service"
        changed=1
    fi
    if (( changed )); then
        has_systemd && run_nofail ws_systemctl_mutate daemon-reload || true
        log_info '已移除脚本托管的健康检查定时任务'
    fi
    return 0
}

health_install_schedule() {
    local cfg=${CONFIG_FILE:-$OG_CONFIG_DIR/versions.conf} unitd tmp trust_uid=0
    trust_uid=$(ws_code_trust_uid 2>/dev/null || printf '0')
    [[ $trust_uid =~ ^[0-9]+$ ]] || trust_uid=0
    if [[ -f $cfg ]]; then
        cfg=$(readlink -f -- "$cfg" 2>/dev/null || printf '%s' "$cfg")
    fi
    if ! is_true "${HEALTH_SCHEDULE:-yes}"; then
        health_remove_schedule
        log_info '健康检查定时任务：已关闭（HEALTH_SCHEDULE=no）'
        return 0
    fi
    if ! has_systemd; then
        log_warn '未检测到 systemd：健康检查未安装定时任务（仍可手动 bash oneghost health）'
        return 0
    fi

    unitd=$(_health_unit_dir)
    local rdelay=${HEALTH_RANDOM_DELAY:-15m}
    if ! ws_valid_timespan "$rdelay"; then
        log_warn "HEALTH_RANDOM_DELAY 不是合法时间跨度：${HEALTH_RANDOM_DELAY:-}，回退为 15m"
        rdelay=15m
    fi
    tmp=$(mktemp) || return 1
    cat >"$tmp" <<EOF
# Managed by oneghost — DO NOT EDIT
[Unit]
Description=OneGhost health check
After=network-online.target

[Service]
Type=oneshot
TimeoutStartSec=300
Nice=10
IOSchedulingClass=best-effort
Environment=ONEGHOST_TRUST_UID=${trust_uid}
ExecStart=/bin/bash $(ws_systemd_quote "$OG_ROOT/oneghost") health --config $(ws_systemd_quote "$cfg") --no-progress
EOF
    safe_install "$tmp" "$unitd/oneghost-health.service" 0644 || [[ $? -eq 3 ]] || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"

    tmp=$(mktemp) || return 1
    cat >"$tmp" <<EOF
# Managed by oneghost — DO NOT EDIT
[Unit]
Description=Schedule OneGhost health check

[Timer]
OnCalendar=$(_health_oncalendar)
RandomizedDelaySec=$rdelay
Persistent=true
Unit=oneghost-health.service

[Install]
WantedBy=timers.target
EOF
    safe_install "$tmp" "$unitd/oneghost-health.timer" 0644 || [[ $? -eq 3 ]] || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"

    run_nofail ws_systemctl_mutate daemon-reload || true
    if run_nofail systemctl enable --now oneghost-health.timer; then
        log_info "健康检查定时任务已启用（systemd timer，按 ${HEALTH_TIME} 执行）"
    else
        log_warn '健康检查 timer 启用失败：请手工 systemctl status oneghost-health.timer'
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 状态一致性自检
# ---------------------------------------------------------------------------
# 状态目录记录「本脚本装过什么」，是重跑时跳过已完成步骤的依据。它一旦与
# 实际系统脱节，就会出现两种反向故障，而且都很隐蔽：
#   记录说装了、实际没有 → 重跑以为已完成而跳过，用户永远装不上
#   记录说没装、实际装了 → 重装/接管逻辑误判，可能改写别人的配置
# 典型来源：手工 apt purge / dnf remove、从其他机器拷贝状态目录、
# 脚本在中途被 kill。这些在真机上确实发生过（Debian 13 的 MariaDB 残留）。
#
# 这里做只读核对，不自动修复——修复涉及「以哪个为准」，必须人来判断。
HEALTH_STATE_DRIFT=0

health_check_state_drift_scan() {
    local sd='' k v out='' n=0
    sd="${STATE_DIR:-}"
    [[ -n $sd && -d "$sd/state" ]] || return 0

    # 1) 数据库：记录说装了，但服务端包 / 二进制 / unit 都没有
    local f base type ver
    for f in "$sd"/state/db-*; do
        [[ -f $f ]] || continue
        base=${f##*/}
        case $base in
            db-*-unit|db-*-pkg|db-root-password|db-*-keyring) continue ;;
        esac
        [[ $base =~ ^db-(mariadb|mysql)-([0-9]+\.[0-9]+)$ ]] || continue
        type=${BASH_REMATCH[1]}; ver=${BASH_REMATCH[2]}
        if ! declare -F db_server_present >/dev/null 2>&1 || ! db_server_present; then
            out+="  ${type} ${ver}：状态记录存在，但本机找不到数据库服务端（包 / 二进制 / unit 都没了）"$'\n'
            ((n++))
        fi
    done

    # 2) Nginx：记录说源码装过，但二进制不存在
    local nver binf
    for f in "$sd"/state/nginx-*; do
        [[ -f $f ]] || continue
        base=${f##*/}
        [[ $base =~ ^nginx-([0-9.]+)$ ]] || continue
        nver=${BASH_REMATCH[1]}
        binf="${NGINX_PREFIX:-/usr/local/nginx}/sbin/nginx"
        # 复用同一套探测逻辑：源码前缀、PATH、/usr/sbin 三处都看，
        # 避免这里和 _health_nginx_present 各写一份、以后改漏。
        if ! _health_nginx_present; then
            out+="  Nginx ${nver}：状态记录存在，但找不到 nginx 二进制（$binf）"$'\n'
            ((n++))
        fi
    done

    # 3) PHP：记录说装了某版本的包，但该版本的 php-fpm 单元不存在
    local pv unit
    for f in "$sd"/state/php-*-pkgs; do
        [[ -f $f ]] || continue
        base=${f##*/}
        [[ $base =~ ^php-([0-9]+\.[0-9]+)-pkgs$ ]] || continue
        pv=${BASH_REMATCH[1]}
        if declare -F php_fpm_unit >/dev/null 2>&1; then
            unit=$(php_fpm_unit "$pv" 2>/dev/null || printf '')
            [[ -n $unit ]] || continue
            # RHEL 系下所有版本映射到同一个单元名 php-fpm：
            # 只要它存在就都算正常，不必逐版本重复判定（否则会连报三条一样的错）。
            if [[ ${OS_FAMILY:-} != debian ]] && ws_unit_exists "$unit"; then
                continue
            fi
            # 不要写成 `cmd | grep -q .`：grep 命中即退出会让 cmd 收到 SIGPIPE(141)，
            # set -o pipefail 下整条管道判失败，于是「单元存在」被误报成「未注册」。
            # 这是同一个坑的第四次复发，统一用 ws_unit_exists（先取输出再判断）。
            if ! ws_unit_exists "$unit"; then
                out+="  PHP ${pv}：状态记录存在，但服务单元 ${unit} 未注册"$'\n'
                ((n++))
            fi
        fi
    done

    # 4) 站点：状态里记录 root 目录，但目录已被删除
    local root fd
    for f in "$sd"/state/vhost-*-root; do
        [[ -f $f ]] || continue
        root=$(cat "$f" 2>/dev/null || printf '')
        [[ -n $root ]] || continue
        base=${f##*/}
        fd=${base#vhost-}; fd=${fd%-root}
        if [[ ! -d $root ]]; then
            out+="  站点 ${fd}：状态记录指向 $root，但该目录已不存在"$'\n'
            ((n++))
        fi
    done

    HEALTH_STATE_DRIFT=$n
    HEALTH_STATE_DRIFT_TEXT=$out
    return 0
}

# status 用：把核对结果直接打印成人能读的一段
health_print_state_drift() {
    local n=${HEALTH_STATE_DRIFT:-0}
    (( n > 0 )) || return 0
    printf '\n-- 状态一致性（%d 项不一致）--\n' "$n"
    printf '%s' "${HEALTH_STATE_DRIFT_TEXT:-}"
    printf '  说明：状态记录与实际系统脱节，重跑时会据此跳过或误判。\n'
    printf '  处理：确认实际情况后，删除对应状态文件再重跑；或直接用 install 重新接管。\n'
    printf '  状态目录：%s/state\n' "${STATE_DIR:-}"
}

# health 用：作为一条告警并入统一报告
health_check_state_drift() {
    health_check_state_drift_scan
    local n=${HEALTH_STATE_DRIFT:-0}
    (( n > 0 )) || { health_add state-drift ok '状态一致性' '状态记录与实际系统一致'; return 0; }
    health_add state-drift warn '状态一致性' \
        "${n} 项记录与实际系统不符（sudo bash oneghost status 查看明细）"
    return 0
}
