# doctor.sh —— 端到端连通性体检
#
# 与 status / health 的分工：
#   status  装了些什么、文件在哪（读状态，不验证可用性）
#   health  配置有没有漂移、服务在不在跑（读配置 + systemctl）
#   doctor  真的能用吗：发一个真实请求 / 连一次真实连接 / 执行一次真实代码
#
# 为什么要单独做 doctor：
# 「服务 active」「配置文件存在」「端口在听」三者都成立，站点照样可能 502 ——
# fastcgi_pass 指向的 socket 不存在、PHP 扩展缺了、数据库连不上，
# 这些只有实际跑一次才暴露。实测 openEuler 上就出现过 pool 文件被删、
# 服务仍然 active、status 一片正常的情况。
#
# 所有检查都是只读的：GET 请求、PING、SELECT 1、临时文件用完即删。
# 唯一的写操作是往站点根目录放一个探针文件（--deep 时才做，且会清理）。

DOCTOR_KEYS=()
DOCTOR_STATUS=()
DOCTOR_LABELS=()
DOCTOR_DETAILS=()

# $1=key $2=ok|warn|fail|skip $3=标签 $4=详情
doctor_add() {
    local key=$1 status=$2 label=$3 detail=${4:-}
    DOCTOR_KEYS+=("$key")
    DOCTOR_STATUS+=("$status")
    DOCTOR_LABELS+=("$label")
    DOCTOR_DETAILS+=("$detail")
}

_doctor_ok()   { doctor_add "$1" ok   "$2" "${3:-}"; }
_doctor_warn() { doctor_add "$1" warn "$2" "${3:-}"; }
_doctor_fail() { doctor_add "$1" fail "$2" "${3:-}"; }
_doctor_skip() { doctor_add "$1" skip "$2" "${3:-}"; }

# 统计 fail 数量（调用方据此决定退出码）
doctor_failures() {
    local n=0 s
    for s in "${DOCTOR_STATUS[@]}"; do [[ $s == fail ]] && n=$((n + 1)); done
    printf '%s' "$n"
}

# ---------------------------------------------------------------------------
# 1) Nginx：进程 + 配置 + 真实 HTTP 响应
# ---------------------------------------------------------------------------
doctor_check_nginx() {
    local bin=${NGINX_BIN:-/usr/sbin/nginx} rc out ver
    if ! command -v "$bin" >/dev/null 2>&1 && [[ ! -x $bin ]]; then
        _doctor_skip nginx 'Nginx' '未安装，跳过'
        return 0
    fi
    ver=$("$bin" -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
    if ! out=$("$bin" -t 2>&1); then
        _doctor_fail nginx 'Nginx 配置校验' "$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"
        return 0
    fi
    if ! systemctl is-active --quiet nginx 2>/dev/null; then
        _doctor_fail nginx "Nginx ${ver} 运行状态" '进程未运行（配置校验通过但服务没起）'
        return 0
    fi
    _doctor_ok nginx "Nginx ${ver}" "配置校验通过，服务运行中"
}

# ---------------------------------------------------------------------------
# 2) PHP-FPM：单元 + socket + 真实执行一段 PHP 代码
# ---------------------------------------------------------------------------
doctor_check_php() {
    local branch unit bin out
    branch=$(state_get php-installed-branch 2>/dev/null || printf '')
    if [[ -z $branch && -d /etc/php-fpm.d ]]; then
        out=$(php -r 'echo PHP_VERSION;' 2>/dev/null || printf '')
        [[ -n $out ]] && branch=${out%.*}
    fi
    if [[ -z $branch ]]; then
        _doctor_skip php 'PHP-FPM' '未检测到已安装的 PHP'
        return 0
    fi
    unit=$(php_fpm_unit "$branch" 2>/dev/null || printf 'php-fpm')
    if ! systemctl is-active --quiet "$unit" 2>/dev/null; then
        _doctor_fail php "PHP-FPM ${branch}" "单元 $unit 未运行"
        return 0
    fi
    bin=$(php_fpm_bin "$branch" 2>/dev/null || printf '')
    if [[ -n $bin ]] && ! "$bin" -t >/dev/null 2>&1; then
        _doctor_fail php "PHP-FPM ${branch} 配置" "$bin -t 校验失败"
        return 0
    fi
    # 真实执行：不是看配置，是让 PHP 真的算一个表达式
    out=$(php -r 'echo "R", 6*7;' 2>/dev/null || printf '')
    if [[ $out != R42 ]]; then
        _doctor_fail php "PHP ${branch} 可执行" "php -r 未返回预期结果（实际：${out:-空}）"
        return 0
    fi
    _doctor_ok php "PHP-FPM ${branch}" "单元运行中，php -r 执行正常"
}

# ---------------------------------------------------------------------------
# 3) PHP 扩展：必需项是否真的加载
#    （配置里写了 extension= 不等于加载成功——依赖库缺失时会被静默跳过）
# ---------------------------------------------------------------------------
doctor_check_php_ext() {
    command -v php >/dev/null 2>&1 || { _doctor_skip php-ext 'PHP 扩展' '未安装 PHP'; return 0; }
    local want='json mbstring openssl curl pdo' loaded miss='' e
    loaded=$(php -m 2>/dev/null || printf '')
    [[ -n $loaded ]] || { _doctor_skip php-ext 'PHP 扩展' '无法读取 php -m 输出'; return 0; }
    for e in $want; do
        printf '%s\n' "$loaded" | grep -qix "$e" || miss="$miss $e"
    done
    if [[ -n $miss ]]; then
        _doctor_warn php-ext 'PHP 必需扩展' "未加载：$miss（可能影响 PHP 应用运行）"
    else
        _doctor_ok php-ext 'PHP 必需扩展' 'json/mbstring/openssl/curl/pdo 均已加载'
    fi
}

# ---------------------------------------------------------------------------
# 4) 数据库：真实连接 + 真实查询
# ---------------------------------------------------------------------------
doctor_check_db() {
    local type unit out
    type=$(db_installed_type 2>/dev/null || printf '')
    if [[ -z $type ]]; then
        _doctor_skip db '数据库' '未安装，跳过'
        return 0
    fi
    unit=$(db_detect_unit "$type" 2>/dev/null || printf '')
    if [[ -n $unit ]] && ! systemctl is-active --quiet "$unit" 2>/dev/null; then
        _doctor_fail db "$type 服务" "单元 $unit 未运行"
        return 0
    fi
    if ! command -v mysql >/dev/null 2>&1 && ! command -v mariadb >/dev/null 2>&1; then
        _doctor_skip db "$type" '找不到客户端，无法验证连接'
        return 0
    fi
    # 真实连接：SELECT 1
    # 判定以**退出码**为准，不看输出内容：客户端可能把提示 / 警告混进
    # stdout，或者带 \r，用 `[[ $out == 1 ]]` 会误判成失败
    # （实测 openEuler + MySQL 8.4：连接完全正常，SELECT 1 返回 1，
    #   却被报成「SELECT 1 失败：1」—— 值是对的，判据写错了）。
    local cli pass rc
    cli=$(command -v mariadb 2>/dev/null || command -v mysql 2>/dev/null)
    pass=$(db_cred_password 2>/dev/null || printf '')
    if [[ -n $pass ]]; then
        # 密码走 MYSQL_PWD 环境变量而不是 -p"..."：命令行参数对同机所有用户
        # 的 ps / /proc 可见（全项目约定，卫生测试会扫 -p"$ 形式）。
        # 显式 --protocol=tcp -h127.0.0.1：与「TCP + 密码认证」的结论文案一致，
        # 否则可能实际走 socket 却被描述成 TCP。
        if command -v timeout >/dev/null 2>&1; then
            out=$(timeout 10 env MYSQL_PWD="$pass" "$cli" --protocol=tcp -h127.0.0.1 \
                -P "${DB_PORT:-3306}" --connect-timeout=5 -N -B -e 'SELECT 1' 2>&1)
        else
            out=$(env MYSQL_PWD="$pass" "$cli" --protocol=tcp -h127.0.0.1 \
                -P "${DB_PORT:-3306}" --connect-timeout=5 -N -B -e 'SELECT 1' 2>&1)
        fi
        rc=$?
        if (( rc == 0 )) && [[ $out == *1* ]]; then
            _doctor_ok db "$type 连接" 'TCP + 密码认证，SELECT 1 成功'
        elif (( rc == 0 )); then
            _doctor_warn db "$type 连接" "能连上但 SELECT 1 输出异常：$(printf '%s' "$out" | head -c 120)"
        else
            _doctor_fail db "$type 连接" "连接失败（rc=$rc）：$(printf '%s' "$out" | tail -n1 | cut -c1-160)"
        fi
    else
        # 没有脚本托管的凭据：试 socket 认证
        if command -v timeout >/dev/null 2>&1; then
            out=$(timeout 10 "$cli" -uroot --connect-timeout=5 -N -B -e 'SELECT 1' 2>&1)
        else
            out=$("$cli" -uroot --connect-timeout=5 -N -B -e 'SELECT 1' 2>&1)
        fi
        rc=$?
        if (( rc == 0 )) && [[ $out == *1* ]]; then
            _doctor_ok db "$type 连接" 'socket 认证，SELECT 1 成功'
        else
            _doctor_warn db "$type 连接" '无脚本托管凭据，socket 认证也失败：数据库可能在跑但本脚本无法验证（非脚本安装的实例属正常）'
        fi
    fi
}

# ---------------------------------------------------------------------------
# 5) Redis：PING
# ---------------------------------------------------------------------------
doctor_check_redis() {
    # RHEL 10 / Rocky 10 的 AppStream 用 Valkey 取代了 Redis，只有 valkey-cli，
    # 没有 redis-cli。这里只认 redis-cli 会让整项体检被跳过并谎报「未安装 redis-cli」。
    # 与 lib/redis.sh 的 redis_ping_check 保持同一套探测顺序。
    local cli label='Redis'
    cli=$(command -v redis-cli 2>/dev/null || printf '')
    if [[ -z $cli ]]; then
        cli=$(command -v valkey-cli 2>/dev/null || printf '')
        # 只有走 Valkey 时才改标签：报告里要能看出实际装的是哪个实现
        [[ -n $cli ]] && label='Redis（Valkey，协议兼容）'
    fi
    [[ -n $cli ]] || { _doctor_skip redis 'Redis' '未安装 redis-cli / valkey-cli'; return 0; }
    local port=${REDIS_PORT:-6379} out u up=0
    # 单元名覆盖四种形态：Debian redis-server、RHEL redis、源码版 redis-oneghost、
    # 以及 RHEL 10 的 valkey。只查 redis/valkey 会把源码版 / Debian 误判为「未运行」。
    for u in redis-server redis redis-oneghost valkey; do
        systemctl is-active --quiet "$u" 2>/dev/null && { up=1; break; }
    done
    (( up )) || { _doctor_skip redis "$label" '服务未运行'; return 0; }
    if command -v timeout >/dev/null 2>&1; then
        out=$(timeout 5 "$cli" -h 127.0.0.1 -p "$port" --no-raw PING 2>&1 || true)
    else
        out=$("$cli" -h 127.0.0.1 -p "$port" --no-raw PING 2>&1 || true)
    fi
    if [[ $out == *PONG* ]]; then
        _doctor_ok redis "$label" "PING → PONG（127.0.0.1:${port}，$(basename "$cli")）"
    else
        _doctor_fail redis "$label" "PING 失败：$(printf '%s' "$out" | head -n1 | cut -c1-120)"
    fi
}

# ---------------------------------------------------------------------------
# 6) Memcached：stats（不需要额外客户端，用 bash /dev/tcp）
# ---------------------------------------------------------------------------
doctor_check_memcached() {
    systemctl is-active --quiet memcached 2>/dev/null || { _doctor_skip memcached 'Memcached' '服务未运行'; return 0; }
    local port=${MEMCACHED_PORT:-11211} out=''
    # stats 是只读命令，返回 STAT ... END
    if command -v timeout >/dev/null 2>&1; then
        out=$(timeout 5 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port && printf 'stats\r\n' >&3 && head -c 200 <&3" 2>/dev/null || true)
    else
        out=$(bash -c "exec 3<>/dev/tcp/127.0.0.1/$port && printf 'stats\r\n' >&3 && head -c 200 <&3" 2>/dev/null || true)
    fi
    if [[ $out == *STAT* ]]; then
        _doctor_ok memcached 'Memcached' "stats 返回正常（127.0.0.1:${port}）"
    else
        _doctor_fail memcached 'Memcached' "127.0.0.1:${port} 无响应"
    fi
}

# ---------------------------------------------------------------------------
# 7) PostgreSQL：SELECT 1
# ---------------------------------------------------------------------------
doctor_check_postgresql() {
    local unit out want='' pgport=${POSTGRESQL_PORT:-5432} psql_bin=''
    if declare -F postgresql_present >/dev/null 2>&1; then
        postgresql_present 2>/dev/null || { _doctor_skip postgresql 'PostgreSQL' '未安装'; return 0; }
    else
        command -v psql >/dev/null 2>&1 || { _doctor_skip postgresql 'PostgreSQL' '未安装 psql'; return 0; }
    fi
    # 不要只信 PATH 里的 psql：PGDG 的客户端在 /usr/pgsql-<ver>/bin，不在 PATH。
    if declare -F postgresql_bin >/dev/null 2>&1; then
        psql_bin=$(postgresql_bin 2>/dev/null || printf '')
    fi
    [[ -n $psql_bin && -x $psql_bin ]] || psql_bin=$(command -v psql 2>/dev/null || printf '')
    [[ -n $psql_bin ]] || { _doctor_skip postgresql 'PostgreSQL' '未找到 psql 客户端'; return 0; }
    # 优先用状态推导的 unit（显式大版本时装的是 postgresql-<ver>），
    # 再逐个探测常见命名：版本化单元清单必须包含 17/18/19 这些新大版本。
    if declare -F postgresql_unit >/dev/null 2>&1; then
        want=$(postgresql_unit 2>/dev/null || printf '')
    fi
    for unit in ${want:-} postgresql postgresql-19 postgresql-18 postgresql-17 \
                postgresql-16 postgresql-15 postgresql-14; do
        [[ -n $unit ]] || continue
        systemctl is-active --quiet "$unit" 2>/dev/null && break
        unit=''
    done
    [[ -n $unit ]] || { _doctor_skip postgresql 'PostgreSQL' '服务未运行'; return 0; }
    # 端口必须带上：ALTER SYSTEM 改过端口后，默认 5432 会连不上而被误报失败。
    # 必须加超时：su 在某些 PAM 配置下会等待输入，没有超时会让整个
    # doctor（进而 selfcheck）无限挂住。psql 本身也可能卡在 DNS / socket。
    if command -v timeout >/dev/null 2>&1; then
        out=$(timeout 8 su - postgres -c "$psql_bin -p ${pgport} -tAc 'SELECT 1'" 2>&1 || true)
    else
        out=$(su - postgres -c "$psql_bin -p ${pgport} -tAc 'SELECT 1'" 2>&1 || true)
    fi
    if [[ $out == *1* ]]; then
        _doctor_ok postgresql 'PostgreSQL' "SELECT 1 成功（unit=$unit）"
    else
        _doctor_fail postgresql 'PostgreSQL' "查询失败：$(printf '%s' "$out" | tail -n1 | cut -c1-160)"
    fi
}

# ---------------------------------------------------------------------------
# 8) 站点：真实 HTTP 请求
#    --deep 时额外放一个 php 探针，验证 PHP 端到端
# ---------------------------------------------------------------------------
doctor_check_sites() {
    local deep=${1:-0} f domain fd root code=0 url out tmpprobe=''
    local found=0
    # 没有 curl 就无法做端到端验证。不能让它变成「站点连接失败」——
    # 那是工具的缺失，不是站点的故障（容器里实测没有 curl，会误导成站点全挂）。
    if ! command -v curl >/dev/null 2>&1; then
        _doctor_skip sites '站点' '缺少 curl，无法做 HTTP 端到端验证'
        return 0
    fi
    for f in "${STATE_DIR:-/var/lib/oneghost}"/state/vhost-*-root; do
        [[ -f $f ]] || continue
        fd=${f##*/vhost-}; fd=${fd%-root}
        root=$(cat "$f" 2>/dev/null || printf '')
        [[ -d $root ]] || { _doctor_fail "site-${fd}" "站点 $fd" "根目录不存在：$root"; found=1; continue; }

        url="http://127.0.0.1"
        # 多个站点共用 80 端口时，用 Host 头区分。
        # 注意不要写成 `curl ... || printf '000'`：curl 连不上时**自己**已经按
        # -w '%{http_code}' 输出了 000，`||` 再追加一个就成了 000000，
        # 下面的 `case 000)` 永远匹配不到，站点挂了反而只降级成 WARN（漏诊）。
        # 这里把 curl 的退出码与输出分开看。
        out=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 \
              -H "Host: ${fd}" "$url/" 2>/dev/null) || out='000'
        case $out in
            200|301|302|403)
                _doctor_ok "site-${fd}" "站点 $fd" "HTTP $out（Host: ${fd}）" ;;
            000)
                _doctor_fail "site-${fd}" "站点 $fd" '无法连接（连接被拒绝 / 超时）' ;;
            404)
                _doctor_warn "site-${fd}" "站点 $fd" 'HTTP 404：文档根下没有默认首页' ;;
            5*)
                _doctor_fail "site-${fd}" "站点 $fd" "HTTP $out：服务器端错误" ;;
            *)
                _doctor_warn "site-${fd}" "站点 $fd" "HTTP $out" ;;
        esac
        found=1

        # 该站点是否启用 PHP
        # 探针文件不能带前导点：vhost 模板的 location ~ /\.(?!well-known)
        # 会把点开头的请求全部 deny，带点的探针必然 403，PHP 端到端必失败。
        local conf_fd="${NGINX_VHOST_DIR:-/etc/nginx/conf.d}/${fd}.conf"
        if [[ $deep == 1 ]] && grep -qE 'listen[[:space:]]+[^;]*443' "$conf_fd" 2>/dev/null; then
            _doctor_skip "php-${fd}" "站点 $fd 的 PHP" \
                'HTTPS 站点：HTTP 探针会被 301 打断，跳过端到端验证（手工验证：浏览器打开 https://域名/探针.php）'
        elif [[ $deep == 1 ]] && grep -qE 'fastcgi_pass' \
             "${NGINX_SNIPPET_DIR:-/etc/nginx/snippets}"/*"${fd}"*.conf 2>/dev/null; then
            tmpprobe="${root%/}/oneghost-doctor-$$.php"
            if printf '<?php echo "DOCTOR", 6*7;' >"$tmpprobe" 2>/dev/null; then
                # 属主与站点一致，否则 php-fpm 读不到
                chown --reference="$root" "$tmpprobe" 2>/dev/null || chmod 644 "$tmpprobe"
                out=$(curl -sS --max-time 8 -H "Host: ${fd}" "$url/oneghost-doctor-$$.php" 2>/dev/null || printf '')
                rm -f "$tmpprobe" 2>/dev/null
                if [[ $out == *DOCTOR42* ]]; then
                    _doctor_ok "php-${fd}" "站点 $fd 的 PHP" '端到端执行成功（Nginx → FPM → PHP）'
                elif [[ -z $out ]]; then
                    _doctor_fail "php-${fd}" "站点 $fd 的 PHP" 'PHP 探针无输出（502？检查 fastcgi_pass 指向的 socket 是否存在）'
                else
                    _doctor_fail "php-${fd}" "站点 $fd 的 PHP" "PHP 未执行，返回了原始内容：$(printf '%s' "$out" | head -c 80)"
                fi
            else
                rm -f "$tmpprobe" 2>/dev/null
                _doctor_warn "php-${fd}" "站点 $fd 的 PHP" "无法在 $root 写探针（权限），跳过端到端验证"
            fi
        fi
    done
    (( found )) || _doctor_skip sites '站点' '没有托管站点'
}

# ---------------------------------------------------------------------------
# 9) 磁盘 / 备份
# ---------------------------------------------------------------------------
doctor_check_disk() {
    local avail
    avail=$(df -Pm "${BACKUP_ROOT:-/var/backups}" 2>/dev/null | awk 'NR==2{print $4}')
    if [[ -z $avail ]]; then
        _doctor_skip disk '磁盘' '无法读取'
        return 0
    fi
    if (( avail < 512 )); then
        _doctor_fail disk '备份磁盘空间' "仅剩 ${avail}MB（不足 512MB）"
    elif (( avail < 2048 )); then
        _doctor_warn disk '备份磁盘空间' "剩 ${avail}MB，备份可能失败"
    else
        _doctor_ok disk '备份磁盘空间' "剩 ${avail}MB"
    fi
}

# ---------------------------------------------------------------------------
# 输出
# ---------------------------------------------------------------------------
doctor_print() {
    local i key st label detail pad
    local ok=0 warn=0 fail=0 skip=0
    printf '\n===== 端到端连通性体检 =====\n'
    for i in "${!DOCTOR_KEYS[@]}"; do
        st=${DOCTOR_STATUS[$i]}
        label=${DOCTOR_LABELS[$i]}
        detail=${DOCTOR_DETAILS[$i]}
        case $st in
            ok)   ok=$((ok + 1));   pad='OK  ' ;;
            warn) warn=$((warn + 1)); pad='WARN' ;;
            fail) fail=$((fail + 1)); pad='FAIL' ;;
            *)    skip=$((skip + 1)); pad='SKIP' ;;
        esac
        printf '  [%s] %-28s %s\n' "$pad" "$label" "$detail"
    done
    printf '\n  结果：正常 %d / 告警 %d / 失败 %d / 跳过 %d\n' "$ok" "$warn" "$fail" "$skip"
    if (( fail > 0 )); then
        printf '\n  有 %d 项失败：这些是「服务在跑但实际不可用」的问题，需按上面的详情处理。\n' "$fail"
    elif (( warn > 0 )); then
        printf '\n  全部核心链路可用；%d 项告警不影响使用。\n' "$warn"
    else
        printf '\n  全部正常。\n'
    fi
    return 0
}

# 主入口：$1 = deep(0|1)
doctor_run() {
    local deep=${1:-0}
    # --deep 会在站点根目录写探针文件，必须 root（站点属主通常是 www）。
    # doctor 整体是只读的（普通用户可跑基础检查），只有这一项要提权。
    if (( deep == 1 )) && [[ ${EUID:-0} -ne 0 ]]; then
        log_warn '--deep 需要 root（要在站点目录写探针），本次按普通模式执行'
        deep=0
    fi
    DOCTOR_KEYS=(); DOCTOR_STATUS=(); DOCTOR_LABELS=(); DOCTOR_DETAILS=()
    doctor_check_nginx
    doctor_check_php
    doctor_check_php_ext
    doctor_check_db
    doctor_check_redis
    doctor_check_memcached
    doctor_check_postgresql
    doctor_check_sites "$deep"
    doctor_check_disk
    doctor_print
    (( $(doctor_failures) == 0 ))
}