#!/usr/bin/env bash
# ===========================================================================
# logs.sh —— 统一日志查看入口（只读）
# ---------------------------------------------------------------------------
# 为什么需要：轮转规则早就生成了，但排障时得自己记住每条日志的路径——
# Nginx 主日志在 /var/log/nginx，站点错误在 /var/log/nginx/<域>.error.log，
# PHP-FPM 每站点一个 pool 日志在 /var/log/php-fpm/<域>.error.log 与 .slow.log，
# 应用日志散在站点目录。同一件事每次都要翻文档找路径。
#
# 设计：
#  1) 只读命令：不写日志目录、不改文件、不需要 root（读需要相应权限，权限
#     不足时明确提示，而不是静默返回空）；
#  2) 只列「本脚本托管的站点」相关日志，不扫描任意路径，避免变成通用文件读取器；
#  3) --follow 直接 exec tail -F，Ctrl-C 退出，不额外包一层；
#  4) --since 走 tail -n 与时间过滤的组合，兼容 busybox / GNU tail 差异。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 日志模块只能在 bash 下加载。' >&2
    exit 1
fi

_LOGS_USAGE_TEXT() {
    cat <<'EOF'
用法:
  bash oneghost logs                       列出可用日志与大小
  bash oneghost logs --site NAME           只看某站点的全部日志
  bash oneghost logs --site NAME --type nginx|php|slow|app|access [--follow] [--lines N]
  bash oneghost logs --type nginx          所有站点的 Nginx 错误日志

说明:
  * 只读命令，不需要 root；读 /var/log 下他人文件时若权限不足会明确提示；
  * --type 可选 nginx（站点错误日志）/ php（FPM 错误日志）/ slow（FPM 慢请求）/
    app（应用日志，取站点根目录下的常见日志文件）/ access（访问日志）；
    不指定 --type 时会全部列出；access 单独归类，避免排障看错误日志时被访问日志刷屏；
  * --follow 等同于 tail -F，Ctrl-C 退出；
  * --lines N 显示末尾 N 行（默认 50，--follow 时默认 50）；
  * 只看本脚本托管的站点，不扫描任意路径。
EOF
}

# 站点根目录（从 state 读，找不到就按约定拼）
_logs_site_root() {
    local fd=$1 root
    root=$(state_get "vhost-${fd}-root" 2>/dev/null || printf '')
    [[ -n $root ]] || root="${WEB_ROOT_BASE%/}/$fd"
    printf '%s' "$root"
}

# 列出一个站点的候选日志：每行 "类型|路径"
_logs_site_files() {
    local fd=$1 root
    root=$(_logs_site_root "$fd")
    local ngdir="${NGINX_LOG_DIR:-/var/log/nginx}"
    printf '%s|%s\n' 'nginx' "${ngdir%/}/${fd}.error.log"
    printf '%s|%s\n' 'access' "${ngdir%/}/${fd}.access.log"
    # PHP-FPM：Debian 与 RHEL 路径不同，两处都试
    local d
    for d in /var/log/php-fpm "/var/log/php"/*/fpm; do
        [[ -d $d ]] || continue
        printf '%s|%s\n' 'php' "${d%/}/${fd}.error.log"
        printf '%s|%s\n' 'slow' "${d%/}/${fd}.slow.log"
    done
    # 应用日志：站点根目录下常见命名
    local f
    for f in "$root"/storage/logs/*.log "$root"/var/log/*.log "$root"/*.log; do
        [[ -f $f ]] && printf '%s|%s\n' 'app' "$f"
    done
}

# 所有托管站点的 fd 列表
_logs_all_fds() {
    local f fd
    for f in "$STATE_DIR"/state/vhost-*-root; do
        [[ -f $f ]] || continue
        fd=${f##*/vhost-}; fd=${fd%-root}
        printf '%s\n' "$fd"
    done
}

_logs_human_size() {
    local bytes=${1:-0}
    if (( bytes >= 1048576 )); then
        awk -v b="$bytes" 'BEGIN{printf "%.1fM", b/1048576}'
    elif (( bytes >= 1024 )); then
        awk -v b="$bytes" 'BEGIN{printf "%.1fK", b/1024}'
    else
        printf '%sB' "$bytes"
    fi
}

# 收集目标文件：_logs_collect <site|''> <type|''> → 每行 "类型|路径"
_logs_collect() {
    local site=${1:-} type=${2:-} fd path t
    local -a fds=()
    if [[ -n $site ]]; then
        vhost_validate_domain "$site" 2>/dev/null || { log_error "域名不合法：$site"; return 1; }
        fds+=("$(vhost_file_domain "$site")")
    else
        while IFS= read -r fd; do [[ -n $fd ]] && fds+=("$fd"); done < <(_logs_all_fds)
    fi
    ((${#fds[@]})) || { log_warn '没有找到托管站点（site list 查看）'; return 1; }
    local seen=''
    for fd in "${fds[@]}"; do
        while IFS='|' read -r t path; do
            [[ -n $t && -n $path ]] || continue
            [[ -n $type && $t != "$type" ]] && continue
            # 去重：多个 PHP 版本目录可能指向同一文件
            case " $seen " in *" $path "*) continue ;; esac
            seen+=" $path"
            [[ -e $path ]] && printf '%s|%s\n' "$t" "$path"
        done < <(_logs_site_files "$fd")
    done
}

_logs_list() {
    local site=${1:-} type=${2:-} data
    data=$(_logs_collect "$site" "$type") || return 1
    if [[ -z $data ]]; then
        log_warn "没有匹配的日志文件（site=${site:-全部} type=${type:-全部}）"
        log_info '可能原因：站点尚未产生日志、站点使用发行版默认 pool（无独立 slowlog）、或应用日志不在常见位置'
        return 1
    fi
    printf '  %-8s %-10s %s\n' '类型' '大小' '路径'
    local t path size
    while IFS='|' read -r t path; do
        size=$(_logs_human_size "$(stat -c %s "$path" 2>/dev/null || printf 0)")
        printf '  %-8s %-10s %s\n' "$t" "$size" "$path"
    done <<<"$data"
    printf '\n  查看：bash oneghost logs --site <域名> --type <类型> [--follow]\n'
}

_logs_show() {
    local site=${1:-} type=${2:-} follow=${3:-0} lines=${4:-50}
    local data
    data=$(_logs_collect "$site" "$type") || return 1
    if [[ -z $data ]]; then
        log_warn "没有匹配的日志文件（site=${site:-全部} type=${type:-全部}）"
        return 1
    fi
    # 多文件时按类型分组打印分隔头，便于区分
    local -a files=()
    local t path
    while IFS='|' read -r t path; do
        files+=("$t|$path")
    done <<<"$data"

    if (( ${#files[@]} > 1 )) && [[ $follow -eq 0 ]]; then
        for t in "${files[@]}"; do
            IFS='|' read -r path t <<<"$t"   # 复用变量：path=类型, t=路径
            local kind=$path p=$t
            [[ -r $p ]] || { log_warn "不可读（权限不足）：$p"; continue; }
            printf '\n===== [%s] %s =====\n' "$kind" "$p"
            tail -n "$lines" "$p" 2>/dev/null || true
        done
        return 0
    fi

    # 单文件或 follow：直接把多个 tail 交给 shell，Ctrl-C 统一退出
    local -a readers=()
    for t in "${files[@]}"; do
        path=${t#*|}
        [[ -r $path ]] || { log_warn "不可读（权限不足）：$path"; continue; }
        readers+=("$path")
    done
    ((${#readers[@]})) || { log_error '没有可读的日志文件（试 sudo）'; return 1; }

    if [[ $follow -eq 1 ]]; then
        log_info "跟踪 ${#readers[@]} 个文件的尾部（Ctrl-C 退出）"
        if (( ${#readers[@]} == 1 )); then
            exec tail -F -n "$lines" "${readers[0]}"
        fi
        exec tail -F -n "$lines" "${readers[@]}"
    fi
    tail -n "$lines" "${readers[@]}" 2>/dev/null || return 1
}

do_logs() {
    local site='' type='' follow=0 lines=50
    while (($#)); do
        case $1 in
            --site|--type)
                (($# >= 2)) && [[ -n ${2:-} ]] \
                    || { printf '[FAIL] logs 参数 %s 缺少值\n' "$1" >&2; return 2; } ;;
        esac
        case $1 in
            --site)  site=${2:-}; shift 2 ;;
            --type)  type=${2:-}; shift 2 ;;
            --follow|-f) follow=1; shift ;;
            --lines|-n)
                [[ ${2:-} =~ ^[0-9]+$ ]] || { printf '[FAIL] --lines 需要数字\n' >&2; return 2; }
                lines=${2:-50}; shift 2 ;;
            -h|--help|help) _LOGS_USAGE_TEXT; return 0 ;;
            *) printf '[FAIL] logs 未知参数：%s\n' "$1" >&2; return 2 ;;
        esac
    done
    case $type in
        ''|nginx|php|slow|app|access) ;;
        *) printf '[FAIL] --type 只接受 nginx / php / slow / app / access\n' >&2; return 2 ;;
    esac
    if [[ -z $site && -z $type && $follow -eq 0 ]]; then
        _logs_list '' ''
        return 0
    fi
    if [[ -n $site && -z $type && $follow -eq 0 ]]; then
        # 指定站点但没指定类型：先列清单，比直接 tail 一堆文件有用
        _logs_list "$site" ''
        return 0
    fi
    _logs_show "$site" "$type" "$follow" "$lines"
}