#!/usr/bin/env bash
# ===========================================================================
# slow.sh —— 慢请求 / 慢查询按站点聚合（只读）
# ---------------------------------------------------------------------------
# 为什么需要聚合：数据库的 slow_query_log 是全局一份，默认不记录「哪个站点」
# 发起的；同一台机器跑十几个站点时，看到一条慢 SQL 无法定位到具体站点。
#
# 聚合靠两层标记：
#   1) 数据库慢日志：PHP-FPM pool 注入 env[WEBSTACK_SITE]，应用在连接串上加
#      ?site=... 或执行 SET @webstack_site=...，慢日志的 # User@Host / SQL 注释
#      里会带上站点名。规范化写法是让连接执行：
#        SET SESSION varbinary_...    （不使用，见下）
#      实际推荐：在 SQL 里带注释 /* site:example.com */，解析时按注释归组。
#      这样不改数据库配置、不依赖特定驱动，也不影响 SQL 语义。
#   2) PHP-FPM 慢请求：每个 pool 已有独立 slowlog
#      （/var/log/php-fpm/<站点>.slow.log），天然按站点分文件。
#
# 本模块只读文件、不写系统、不需要 root（读日志需要相应权限，权限不足时
# 明确提示而不是静默返回空）。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 慢日志模块只能在 bash 下加载。' >&2
    exit 1
fi

_slow_usage_text() {
    cat <<'EOF'
用法:
  bash webstack.sh slow [--by-site] [--site DOMAIN] [--limit N] [--json]
  bash webstack.sh slow --fpm [--limit N]

说明:
  * 只读命令，不改任何系统配置；
  * 默认列出最近慢查询（按库）与慢请求（按站点文件）；
  * --by-site 按站点聚合：从慢日志的 /* site:<域名> */ 注释里取站点名，
    没有站点标记的归到「未标记」；
  * --site DOMAIN 只看某个站点（配合 --by-site 定位单个站点）；
  * 输出首行显示当前阈值；「没有记录」时先看阈值是否过大，再怀疑没配置；
  * --fpm 只看 PHP-FPM 慢请求（每站点一个 slowlog 文件）；
  * 需要读取 DB_SLOW_LOG_FILE 与 /var/log/php-fpm/*.slow.log，权限不足会明确提示；
  * 站点标记由 PHP-FPM pool 的 env[WEBSTACK_SITE] 提供（建站时自动写入），
    应用侧需要在 SQL 里带上注释，例如：
      /* site:example.com */ SELECT ...    或连接后 SET 一次全局变量。
EOF
}

# 站点标记的正则：/* site:xxx */ 或 /*site:xxx*/，大小写不敏感
_slow_site_tag_re='site:[[:space:]]*([A-Za-z0-9._*-]+)'

# 统计文件是否存在且可读；不可读时给出可操作提示
_slow_check_readable() {
    local f=${1:-} label=${2:-日志}
    [[ -n $f ]] || return 1
    if [[ ! -e $f ]]; then
        log_warn "${label}不存在：$f"
        return 1
    fi
    if [[ ! -r $f ]]; then
        log_error "${label}不可读：$f（需要 root 或把当前用户加入对应组）"
        return 1
    fi
    return 0
}

# 从慢查询日志里提取「站点 -> 条数」，输出 "站点 条数" 并按条数降序
# 慢日志格式（MySQL/MariaDB 一致）：
#   # Time: ...
#   # User@Host: u[u] @ h [ip]  Id: N
#   # Query_time: ... Lock_time: ... Rows_sent: ... Rows_examined: ...
#   SET timestamp=...;
#   /* site:example.com */ SELECT ...;
_slow_agg_by_site() {
    local file=${1:-} limit=${2:-20} site_filter=${3:-}
    _slow_check_readable "$file" '数据库慢查询日志' || return 1
    # 逐行扫：遇到站点注释就记下当前站点，随后出现的 Query_time 归属该站点；
    # 没标记的记为「未标记」。用 awk 做单遍统计，避免大文件多次读写。
    # 关键：站点注释写在 SQL 行里，位于 "# Query_time:" 之后。不能在看到
    # Query_time 时就计数——那时还没读到注释。做法是「读到 Query_time 时挂起，
    # 到下一个条目边界（# Time: 或文件结束）再结算」。
    awk -v limit="$limit" '
        function settle() {
            if (pending) {
                key = (cur == "" ? "（未标记）" : cur)
                cnt[key]++
                pending = 0
            }
            cur = ""
        }
        /^# Time:/ { settle(); next }
        /^# Query_time:/ { settle(); pending = 1; next }
        {
            if (match($0, /site:[[:space:]]*[A-Za-z0-9._*-]+/)) {
                s = substr($0, RSTART, RLENGTH)
                sub(/^site:[[:space:]]*/, "", s)
                cur = s
            }
        }
        END {
            settle()
            for (k in cnt) {
                if (filter != "" && k != filter) continue
                printf "%s\t%d\n", k, cnt[k]
            }
        }' filter="$site_filter" "$file" 2>/dev/null | sort -t $'\t' -k2,2nr | head -n "$limit"
}

# 从慢日志里取每条慢查询的耗时摘要（按站点），用于 --by-site 展示最慢的几条
_slow_top_queries() {
    local file=${1:-} limit=${2:-10}
    _slow_check_readable "$file" '数据库慢查询日志' || return 1
    awk -v limit="$limit" '
        function flush() {
            if (qt != "") {
                key = (cur == "" ? "（未标记）" : cur)
                printf "%10.2f\t%s\t%s\n", qt, key, qtext
            }
            qt = ""; qtext = ""
        }
        /^# Query_time:/ {
            # 取 Query_time: 0.123456
            match($0, /Query_time:[[:space:]]*[0-9.]+/)
            v = substr($0, RSTART, RLENGTH); sub(/.*[[:space:]]/, "", v)
            qt = v + 0
            next
        }
        /^# Time:/ { if (qt != "") flush(); cur = ""; next }
        {
            if (match($0, /site:[[:space:]]*[A-Za-z0-9._*-]+/)) {
                s = substr($0, RSTART, RLENGTH); sub(/^site:[[:space:]]*/, "", s); cur = s
            }
        }
        /^SET timestamp=/ { next }
        /^use / { next }
        /^#/ { next }
        /^[[:space:]]*$/ { next }
        { if (qt != "" && qtext == "") { t = $0; sub(/^[[:space:]]+/, "", t); qtext = substr(t, 1, 100) } }
        END { flush() }' "$file" 2>/dev/null | sort -rn | head -n "$limit"
}

# PHP-FPM 慢请求：每个站点一个 slowlog，统计行数 / 文件大小 / 最近一条
_slow_fpm_by_site() {
    local limit=${1:-20} f site size lines mtime now age
    local dirs=('/var/log/php-fpm')
    # Debian 系也可能是 /var/log/php/<ver>/fpm
    local d
    for d in /var/log/php/*/fpm; do
        [[ -d $d ]] && dirs+=("$d")
    done
    local found=0
    printf '%-28s %10s %8s %10s  %s\n' '站点' '大小' '慢请求数' '最近更新' '文件'
    for d in "${dirs[@]}"; do
        [[ -d $d ]] || continue
        for f in "$d"/*.slow.log; do
            [[ -f $f && -r $f ]] || continue
            found=1
            site=$(basename "$f" .slow.log)
            size=$(du -h "$f" 2>/dev/null | cut -f1)
            # 慢请求条数：以脚本头部的两个连续 ---------- 分隔符计数，退化用关键字计数
            lines=$(grep -c 'script_filename =' "$f" 2>/dev/null || printf 0)
            if [[ $lines -eq 0 ]]; then
                lines=$(grep -c '^\[[0-9][0-9]-' "$f" 2>/dev/null || printf 0)
            fi
            mtime=$(date -r "$f" '+%m-%d %H:%M' 2>/dev/null || printf '?')
            printf '%-28s %10s %8s %10s  %s\n' "$site" "${size:-?}" "$lines" "$mtime" "$f"
        done
    done
    if (( ! found )); then
        log_warn '未找到任何 PHP-FPM 慢请求日志（/var/log/php-fpm/*.slow.log）'
        log_warn '常见原因：站点用发行版默认 pool（--php-pool no）、或从未触发 request_slowlog_timeout'
        return 1
    fi
    return 0
}

# 主入口
do_slow() {
    local by_site=0 only_fpm=0 limit=20 json=0 site_filter=''
    while (($#)); do
        case $1 in
            --by-site) by_site=1; shift ;;
            --fpm) only_fpm=1; shift ;;
            --site)
                (($# >= 2)) && [[ -n ${2:-} ]] || { printf '[FAIL] slow --site 需要域名\n' >&2; return 2; }
                site_filter=${2:-}; shift 2 ;;
            --json) json=1; shift ;;
            --limit)
                (($# >= 2)) && [[ ${2:-} =~ ^[0-9]+$ ]] || { printf '[FAIL] slow --limit 需要数字\n' >&2; return 2; }
                limit=${2:-20}; shift 2 ;;
            -h|--help|help) _slow_usage_text; return 0 ;;
            *) printf '[FAIL] slow 未知参数：%s\n' "$1" >&2; return 2 ;;
        esac
    done
    (( limit > 0 )) || limit=20

    local dbfile=${DB_SLOW_LOG_FILE:-/var/log/webstack/db-slow.log}
    local rc=0

    # 展示当前阈值：判断"没记录"到底是没问题还是阈值太大，否则容易误判
    local _slow_q=${DB_SLOW_TIME:-2} _slow_f=${PHP_FPM_SLOW_TIMEOUT:-5}
    printf '阈值：数据库 long_query_time=%ss，PHP-FPM request_slowlog_timeout=%ss' "$_slow_q" "$_slow_f"
    [[ -n $site_filter ]] && printf '（只看站点 %s）' "$site_filter"
    printf '\n'

    if (( ! only_fpm )); then
        printf '\n===== 数据库慢查询（%s）=====\n' "$dbfile"
        if _slow_check_readable "$dbfile" '数据库慢查询日志'; then
            if [[ $by_site -eq 1 ]]; then
                printf '  %-32s %s\n' '站点' '慢查询数'
                local agg
                agg=$(_slow_agg_by_site "$dbfile" "$limit" "$site_filter")
                if [[ -z $agg ]]; then
                    printf '  （日志里没有 Query_time 记录）\n'
                else
                    printf '%s\n' "$agg" | awk -F'\t' '{ printf "  %-32s %s\n", $1, $2 }'
                fi
                printf '\n  最慢的 %d 条：\n' "$limit"
                local top
                top=$(_slow_top_queries "$dbfile" "$limit")
                if [[ -z $top ]]; then
                    printf '  （无）\n'
                else
                    printf '%s\n' "$top" | awk -F'\t' '{ printf "  %8ss  %-24s %s\n", $1, $2, $3 }'
                fi
            else
                local total
                total=$(grep -c '^# Query_time:' "$dbfile" 2>/dev/null || printf 0)
                printf '  慢查询总数：%s\n' "$total"
                printf '  按站点聚合：bash webstack.sh slow --by-site\n'
            fi
        else
            rc=1
        fi
    fi

    printf '\n===== PHP-FPM 慢请求（按站点）=====\n'
    local fpm_rc=0
    if [[ $json -eq 1 ]]; then
        _slow_fpm_json
    else
        _slow_fpm_by_site "$limit" || fpm_rc=1
    fi

    if (( ! only_fpm )) && [[ $by_site -eq 1 ]]; then
        printf '\n提示：站点标记来自 PHP-FPM pool 的 env[WEBSTACK_SITE]（建站时自动写入）。\n'
        printf '      应用侧需在 SQL 里带注释才会出现在数据库慢日志里，例如：\n'
        printf '        /* site:example.com */ SELECT ...    （站点名取自 WEBSTACK_SITE）\n'
    fi

    printf '\n'
    (( rc == 0 && fpm_rc == 0 )) && return 0
    return 1
}

# JSON 输出：给监控 / 脚本用
_slow_fpm_json() {
    local first=1 f d dirs=('/var/log/php-fpm')
    for d in /var/log/php/*/fpm; do [[ -d $d ]] && dirs+=("$d"); done
    printf '[' 
    for d in "${dirs[@]}"; do
        [[ -d $d ]] || continue
        for f in "$d"/*.slow.log; do
            [[ -f $f && -r $f ]] || continue
            local site lines size
            site=$(basename "$f" .slow.log)
            lines=$(grep -c 'script_filename =' "$f" 2>/dev/null || printf 0)
            size=$(stat -c %s "$f" 2>/dev/null || printf 0)
            (( first )) || printf ','
            first=0
            printf '{"site":"%s","slow_requests":%s,"bytes":%s,"file":"%s"}' \
                "$site" "${lines:-0}" "${size:-0}" "$f"
        done
    done
    printf ']\n'
}