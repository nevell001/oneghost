#!/usr/bin/env bash
# ===========================================================================
# topsites.sh —— 站点级资源统计（只读）
# ---------------------------------------------------------------------------
# 为什么需要：health 只看整机（磁盘 / 内存 / 服务），看不出「哪个站点在吃资源」。
# 多站点共用一台机器时，某个站点跑飞会拖垮全体，而现有命令都定位不到。
#
# 数据来源：每个站点有独立 PHP-FPM pool，worker 进程名形如
#   php-fpm: pool <域名>
# 用一次 ps 采集所有 worker 的 CPU / 内存，再按 pool 聚合即可。一次采集而非
# 逐站点跑 ps：站点一多，N 次 ps 的启动开销比数据本身还大。
#
# 注意：统计的是「快照」而非累计。%CPU 是进程生命周期内的平均值（ps 的语义），
# 不是瞬时值——长时间空闲偶发高峰的进程会显得偏高。需要趋势应配合 slow 或外部监控。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 站点统计模块只能在 bash 下加载。' >&2
    exit 1
fi

# JSON 转义：自身携带实现，不依赖 slow 模块是否已加载
_topsites_json_esc() {
    local s=${1:-} out='' i c
    for ((i = 0; i < ${#s}; i++)); do
        c=${s:i:1}
        case $c in
            '\') out+='\\' ;;
            '"') out+='\"' ;;
            $'\n') out+='\n' ;;
            $'\r') out+='\r' ;;
            $'\t') out+='\t' ;;
            *) out+=$c ;;
        esac
    done
    printf '%s' "$out"
}

_topsites_usage_text() {
    cat <<'EOF'
用法:
  bash oneghost top-sites [--limit N] [--sort cpu|mem|workers] [--json]

说明:
  * 只读命令，不需要 root（读其它用户进程的 CPU/内存一般需要 root 才能看全）；
  * 按站点聚合其 PHP-FPM worker 的进程数、CPU%（进程生命周期均值）与内存（RSS）；
  * --sort 默认 cpu，可选 mem / workers；
  * --limit 只显示前 N 个站点（默认 20）；
  * 只统计带独立 FPM pool 的站点；使用发行版默认 pool 的站点无法按站点拆分，
    会单独提示——这类站点共享一个 pool，从进程名区分不出归属；
  * 数据是快照。要定位慢请求用 `slow`，要整体健康用 `health`。
EOF
}

# 采集所有 php-fpm worker：输出 "pool名\tCPU\tRSS_KB"
# 用一次 ps 拿全量，避免逐站点调用
_topsites_collect() {
    command -v ps >/dev/null 2>&1 || { log_error '缺少 ps 命令，无法统计'; return 1; }
    # args 里是 "php-fpm: pool <域名>"；用 awk 一次解析，避免每行 fork grep
    ps -eo args=,pcpu=,rss= 2>/dev/null | awk '
        {
            # 找到 "php-fpm: pool " 之后的部分作为 pool 名
            i = index($0, "php-fpm: pool ")
            if (i == 0) next
            rest = substr($0, i + 14)
            n = split(rest, a, " ")
            if (n < 3) next
            # 末尾两列是 pcpu 与 rss；其余（含空格）都算 pool 名
            rss = a[n]; cpu = a[n-1]
            pool = a[1]
            for (k = 2; k < n - 1; k++) pool = pool " " a[k]
            printf "%s\t%s\t%s\n", pool, cpu, rss
        }'
}

# 把采集结果聚合：输出 "pool\tworkers\tcpu\tmem_kb"
_topsites_aggregate() {
    local raw=${1:-}
    printf '%s\n' "$raw" | awk -F'\t' '
        $1 == "" { next }
        {
            workers[$1]++
            cpu[$1] += $2
            mem[$1] += $3
        }
        END {
            for (p in workers)
                printf "%s\t%d\t%.1f\t%d\n", p, workers[p], cpu[p], mem[p]
        }'
}

_topsites_human_kb() {
    local kb=${1:-0}
    awk -v k="$kb" 'BEGIN{
        if (k >= 1048576) printf "%.1fG", k/1048576;
        else if (k >= 1024) printf "%.0fM", k/1024;
        else printf "%dK", k
    }'
}

# 列出使用发行版默认 pool 的站点（无法按站点拆分，需单独提示）
_topsites_shared_pool_sites() {
    local f fd
    for f in "$STATE_DIR"/state/vhost-*-php-pool; do
        [[ -f $f ]] || continue
        [[ $(cat "$f" 2>/dev/null) == yes ]] && continue
        fd=${f##*/vhost-}; fd=${fd%-php-pool}
        printf '%s\n' "$fd"
    done
}

do_top_sites() {
    local limit=20 sort_by=cpu json=0
    while (($#)); do
        case $1 in
            --limit|--sort)
                (($# >= 2)) && [[ -n ${2:-} ]] \
                    || { printf '[FAIL] top-sites 参数 %s 缺少值\n' "$1" >&2; return 2; } ;;
        esac
        case $1 in
            --limit)
                [[ ${2:-} =~ ^[0-9]+$ ]] || { printf '[FAIL] --limit 需要数字\n' >&2; return 2; }
                limit=${2:-20}; shift 2 ;;
            --sort)
                case ${2:-} in
                    cpu|mem|workers) sort_by=${2:-cpu} ;;
                    *) printf '[FAIL] --sort 只接受 cpu / mem / workers\n' >&2; return 2 ;;
                esac
                shift 2 ;;
            --json) json=1; shift ;;
            -h|--help|help) _topsites_usage_text; return 0 ;;
            *) printf '[FAIL] top-sites 未知参数：%s\n' "$1" >&2; return 2 ;;
        esac
    done
    (( limit > 0 )) || limit=20

    local raw agg
    raw=$(_topsites_collect)
    if [[ -z $raw ]]; then
        if [[ $json -eq 1 ]]; then
            printf '{"sites":[],"shared_pool":[]}\n'
            return 0
        fi
        log_warn '未检测到 PHP-FPM worker 进程（PHP 未运行，或没有使用独立 pool 的站点）'
        local shared
        shared=$(_topsites_shared_pool_sites)
        [[ -n $shared ]] && log_info "以下站点使用发行版默认 pool，无法按站点拆分：$(printf '%s' "$shared" | tr '\n' ' ')"
        return 1
    fi
    agg=$(_topsites_aggregate "$raw")

    # 排序键：cpu（第 3 列）/ mem（第 4 列）/ workers（第 2 列）
    local sortcol=3
    case $sort_by in
        mem) sortcol=4 ;;
        workers) sortcol=2 ;;
    esac
    agg=$(printf '%s\n' "$agg" | sort -t $'\t' -k"$sortcol",${sortcol}gr | head -n "$limit")

    local shared; shared=$(_topsites_shared_pool_sites)

    if [[ $json -eq 1 ]]; then
        local first=1 pool w c m
        printf '{"sites":['
        while IFS=$'\t' read -r pool w c m; do
            [[ -n $pool ]] || continue
            (( first )) || printf ','
            first=0
            c=${c//[[:space:]]/}; m=${m//[[:space:]]/}
            printf '{"site":"%s","workers":%s,"cpu":%s,"mem_kb":%s}' \
                "$(_topsites_json_esc "$pool")" "${w:-0}" "${c:-0}" "${m:-0}"
        done <<<"$agg"
        printf '],"shared_pool":['
        first=1
        local s
        while IFS= read -r s; do
            [[ -n $s ]] || continue
            (( first )) || printf ','
            first=0
            printf '"%s"' "$(_topsites_json_esc "$s")"
        done <<<"$shared"
        printf ']}\n'
        return 0
    fi

    printf '  %-32s %8s %8s %10s\n' '站点' 'workers' 'CPU%' '内存'
    local total_workers=0 total_cpu=0 total_mem=0 pool w c m
    while IFS=$'\t' read -r pool w c m; do
        [[ -n $pool ]] || continue
        c=${c//[[:space:]]/}; m=${m//[[:space:]]/}
        printf '  %-32s %8s %8s %10s\n' "$pool" "${w:-0}" "${c:-0}" "$(_topsites_human_kb "${m:-0}")"
        total_workers=$((total_workers + ${w:-0}))
        total_cpu=$(awk -v a="$total_cpu" -v b="${c:-0}" 'BEGIN{print a+b}')
        total_mem=$((total_mem + ${m:-0}))
    done <<<"$agg"
    printf '  %-32s %8s %8s %10s\n' '— 合计 —' "$total_workers" \
        "$(awk -v a="$total_cpu" 'BEGIN{printf "%.1f", a}')" "$(_topsites_human_kb "$total_mem")"

    if [[ -n $shared ]]; then
        printf '\n  使用发行版默认 pool（无法按站点拆分）：%s\n' "$(printf '%s' "$shared" | tr '\n' ' ')"
        printf '  需要按站点统计时改用独立 pool：site set --domain <域名> --php-pool yes\n'
    fi
    printf '\n  说明：CPU%% 是进程生命周期均值，不是瞬时值；内存为 RSS 快照。\n'
    return 0
}