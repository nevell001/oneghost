#!/usr/bin/env bash
# ===========================================================================
# tasks.sh —— 用户自定义定时任务（cron）
# ---------------------------------------------------------------------------
# 为什么需要：系统自己维护备份 / 健康检查 / 证书续期三个 timer，但用户自己的
# 定时任务（WP-Cron、缓存清理、数据同步）只能手工 crontab -e。换机器重装时
# 这些任务既不进备份、也不会被重建，属于最容易丢的东西。
#
# 设计：
#  1) 只用 root 的 crontab，且每一条都由本脚本托管。任务行带标记注释
#     `# oneghost-task:<名称>`，list/remove/run 只认自己的条目，绝不碰用户
#     手工写的 cron；
#  2) 名称做白名单（字母数字下划线连字符，≤32），避免注入换行或注释；
#  3) 命令允许任意内容但拒绝换行（换行会破坏 crontab 结构）；写入前把 % 转成 \%，
#     避免 cron 把命令参数当成「命令结束 + stdin」而截断；
#  4) 改 crontab 前先备份原文件，写入后回读校验，失败自动还原；
#  5) 执行记录写 state，`tasks list` 能看到上次执行时间与退出码。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 定时任务模块只能在 bash 下加载。' >&2
    exit 1
fi

# 任务日志必须落在 LOG_DIR 下：logrotate 规则（oneghost-core）只覆盖
# {{LOG_DIR}}/tasks/*.log。以前写死 /var/log/oneghost/tasks，用户把 LOG_DIR
# 改到 /data/logs 后任务日志留在旧目录，匹配不到任何轮转规则、无限增长。
TASKS_LOG_DIR=${TASKS_LOG_DIR:-${LOG_DIR:-/var/log/oneghost}/tasks}
TASKS_MARK='# oneghost-task'

_tasks_usage_text() {
    cat <<'EOF'
用法:
  bash oneghost tasks list
  sudo bash oneghost tasks add --name NAME --schedule "分 时 日 月 周" --command "命令"
  sudo bash oneghost tasks remove --name NAME
  sudo bash oneghost tasks run --name NAME

示例:
  sudo bash oneghost tasks add --name wp-cron --schedule "*/10 * * * *" \
       --command "cd /data/wwwroot/blog && php wp-cron.php"

说明:
  * 只管理 root 的 crontab 中带 oneghost 标记的条目，用户手工写的 cron 不受影响；
  * --schedule 是标准 5 段 cron 表达式（分 时 日 月 周）；
  * 任务输出追加到 /var/log/oneghost/tasks/<名称>.log；
  * tasks run 立即执行一次（用于验证命令是否正确），不等待 cron 周期。
EOF
}

# 名称白名单：避免换行 / 空格 / 注释符混进 crontab
_tasks_valid_name() {
    local n=${1:-}
    [[ $n =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]]
}

# 5 段 cron 表达式：允许 * , - / 与数字，禁止换行与引号
_tasks_valid_schedule() {
    local s=${1:-} fields
    [[ -n $s && $s != *$'\n'* && $s != *'"'* && $s != *"'"* ]] || return 1
    # shellcheck disable=SC2086
    read -r -a fields <<<"$s"
    (( ${#fields[@]} == 5 )) || return 1
    [[ $s =~ ^[0-9*/,.[:space:]-]+$ ]]
}

# 命令：允许任意字符，但拒绝换行（换行会让后续内容变成新的 cron 行）
_tasks_valid_command() {
    local c=${1:-}
    [[ -n $c && $c != *$'\n'* && $c != *$'\r'* ]]
}

# cron 会把未转义的 % 当成「命令结束 + stdin」分隔符；写入前统一转成 \%。
# 已经写成 \% 的保持原样，避免重复转义。
_tasks_escape_command() {
    local c=${1:-} out='' i ch prev=''
    for ((i = 0; i < ${#c}; i++)); do
        ch=${c:i:1}
        if [[ $ch == '%' && $prev != '\' ]]; then
            out+='\%'
        else
            out+="$ch"
        fi
        prev=$ch
    done
    printf '%s' "$out"
}

_tasks_unescape_command() {
    printf '%s' "${1:-}" | sed 's/\\%/%/g'
}

# 当前 crontab（没有则空）
_tasks_crontab_get() {
    crontab -l 2>/dev/null || true
}

# 把新内容写回 crontab：先备份，写入后回读校验，失败还原
_tasks_crontab_set() {
    local newfile=${1:-} backup='' prev='' now=''
    [[ -f $newfile ]] || return 1
    prev=$(_tasks_crontab_get)
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将写入 crontab（$(grep -c "^[^#]" "$newfile" 2>/dev/null || printf 0) 个条目）"
        return 0
    fi
    if [[ -n $prev ]]; then
        backup=$(mktemp)
        printf '%s\n' "$prev" >"$backup"
    fi
    if ! crontab "$newfile" 2>>"${OG_LOG:-/dev/null}"; then
        [[ -n $backup ]] && rm -f "$backup"
        log_error '写入 crontab 失败（可能是 cron 服务未安装或当前用户无权限）'
        return 1
    fi
    now=$(_tasks_crontab_get)
    if [[ $now != "$(cat "$newfile")" ]] && [[ $(printf '%s' "$now" | wc -l) -lt $(printf '%s' "$(cat "$newfile")" | wc -l) ]]; then
        log_error 'crontab 回读校验不一致，正在还原'
        if [[ -n $backup ]]; then crontab "$backup" 2>/dev/null || true; fi
        [[ -n $backup ]] && rm -f "$backup"
        return 1
    fi
    [[ -n $backup ]] && rm -f "$backup"
    return 0
}

# 取某任务在 state 里的键后缀
_tasks_state_prefix() { printf 'task-%s' "$1"; }

_tasks_add() {
    local name='' schedule='' command=''
    while (($#)); do
        case $1 in
            --name|--schedule|--command)
                (($# >= 2)) && [[ -n ${2:-} ]] \
                    || { printf '[FAIL] tasks add 参数 %s 缺少值\n' "$1" >&2; return 2; } ;;
        esac
        case $1 in
            --name)     name=${2:-}; shift 2 ;;
            --schedule) schedule=${2:-}; shift 2 ;;
            --command)  command=${2:-}; shift 2 ;;
            -h|--help)  _tasks_usage_text; return 0 ;;
            *) printf '[FAIL] tasks add 未知参数：%s\n' "$1" >&2; return 2 ;;
        esac
    done
    [[ -n $name ]] || { printf '[FAIL] tasks add 需要 --name\n' >&2; return 2; }
    _tasks_valid_name "$name" \
        || { printf '[FAIL] 任务名不合法：%s（字母数字开头，可含 _ -，最长 32）\n' "$name" >&2; return 2; }
    [[ -n $schedule ]] || { printf '[FAIL] tasks add 需要 --schedule\n' >&2; return 2; }
    _tasks_valid_schedule "$schedule" \
        || { printf '[FAIL] --schedule 必须是 5 段 cron 表达式：%s\n' "$schedule" >&2; return 2; }
    [[ -n $command ]] || { printf '[FAIL] tasks add 需要 --command\n' >&2; return 2; }
    _tasks_valid_command "$command" \
        || { printf '[FAIL] --command 不能包含换行\n' >&2; return 2; }

    local cur; cur=$(_tasks_crontab_get)
    if printf '%s\n' "$cur" | grep -qxF "${TASKS_MARK}: ${name}"; then
        log_error "任务已存在：$name（先 tasks remove 再添加，或用 tasks run 验证）"
        return 1
    fi

    local cron_command; cron_command=$(_tasks_escape_command "$command")
    # dry-run 不创建日志目录（「零写入」承诺）：真实执行时才建。
    [[ ${DRY_RUN:-0} -eq 1 ]] || mkdir -p "$TASKS_LOG_DIR" 2>/dev/null || true
    local logf="$TASKS_LOG_DIR/${name}.log"
    local tmp; tmp=$(mktemp) || return 1
    {
        [[ -n $cur ]] && printf '%s\n' "$cur"
        # 标记行放在任务行之前，便于 list / remove 精确定位，也方便人工阅读。
        # 任务行不能再拼「  # Managed by oneghost」尾注释：命令里若含未引用的
        # #，cron 的 /bin/sh 会从那里开始当注释，把 >> 日志重定向一起吞掉。
        # 归属识别只靠上面的标记行（list / remove 也只认它）。
        printf '%s: %s\n' "$TASKS_MARK" "$name"
        printf '%s %s >> %s 2>&1\n' "$schedule" "$cron_command" "$logf"
    } >"$tmp"

    if ! _tasks_crontab_set "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    rm -f "$tmp"
    if [[ ${DRY_RUN:-0} -ne 1 ]]; then
        state_set "$(_tasks_state_prefix "$name")-schedule" "$schedule" 2>/dev/null || true
        state_set "$(_tasks_state_prefix "$name")-command" "$command" 2>/dev/null || true
        state_set "$(_tasks_state_prefix "$name")-created" "$(date -Iseconds)" 2>/dev/null || true
    fi
    log_info "已添加定时任务：$name（$schedule）"
    log_info "  输出日志：$logf"
    log_info "  立即验证：sudo bash oneghost tasks run --name $name"
}

_tasks_remove() {
    local name=''
    while (($#)); do
        case $1 in
            --name)
                (($# >= 2)) && [[ -n ${2:-} ]] \
                    || { printf '[FAIL] tasks remove 参数 --name 缺少值\n' >&2; return 2; } ;;
        esac
        case $1 in
            --name) name=${2:-}; shift 2 ;;
            -h|--help) _tasks_usage_text; return 0 ;;
            *) printf '[FAIL] tasks remove 未知参数：%s\n' "$1" >&2; return 2 ;;
        esac
    done
    [[ -n $name ]] || { printf '[FAIL] tasks remove 需要 --name\n' >&2; return 2; }
    _tasks_valid_name "$name" || { printf '[FAIL] 任务名不合法：%s\n' "$name" >&2; return 2; }

    local cur; cur=$(_tasks_crontab_get)
    if ! printf '%s\n' "$cur" | grep -qxF "${TASKS_MARK}: ${name}"; then
        log_error "没有这个托管任务：$name（tasks list 查看现有任务）"
        return 1
    fi
    # 删除「标记行 + 紧随其后的那一行」；其余行原样保留
    local tmp; tmp=$(mktemp) || return 1
    printf '%s\n' "$cur" | awk -v mark="${TASKS_MARK}: ${name}" '
        skip_next { skip_next = 0; next }
        $0 == mark { skip_next = 1; next }
        { print }
    ' >"$tmp"
    if ! _tasks_crontab_set "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    rm -f "$tmp"
    if [[ ${DRY_RUN:-0} -ne 1 ]]; then
        local k
        for k in schedule command created last_run last_rc; do
            rm -f -- "$STATE_DIR/state/$(state_key "$(_tasks_state_prefix "$name")-$k")"
        done
    fi
    log_info "已移除定时任务：$name（日志文件保留：$TASKS_LOG_DIR/${name}.log）"
}

_tasks_list() {
    local cur; cur=$(_tasks_crontab_get)
    if ! printf '%s\n' "$cur" | grep -qF "${TASKS_MARK}:"; then
        printf '  没有由 oneghost 托管的定时任务。\n'
        printf '  添加：sudo bash oneghost tasks add --name X --schedule "*/5 * * * *" --command "..."\n'
        return 0
    fi
    printf '  %-20s %-18s %-20s %s\n' '名称' '计划' '上次执行' '命令'
    local line name sched last
    while IFS= read -r line; do
        case $line in
            "${TASKS_MARK}: "*) name=${line#"${TASKS_MARK}: "}; continue ;;
        esac
        [[ -n ${name:-} ]] || continue
        sched=$(printf '%s' "$line" | awk '{print $1" "$2" "$3" "$4" "$5}')
        local cmd=${line#*"$sched" }
        cmd=${cmd%% >> *}
        cmd=$(_tasks_unescape_command "$cmd")
        last=$(state_get "$(_tasks_state_prefix "$name")-last_run" 2>/dev/null || printf '从未')
        printf '  %-20s %-18s %-20s %s\n' "$name" "$sched" "${last:-从未}" "${cmd:0:60}"
        name=''
    done <<<"$cur"
    printf '\n  日志目录：%s\n' "$TASKS_LOG_DIR"
}

_tasks_run() {
    local name=''
    while (($#)); do
        case $1 in
            --name)
                (($# >= 2)) && [[ -n ${2:-} ]] \
                    || { printf '[FAIL] tasks run 参数 --name 缺少值\n' >&2; return 2; } ;;
        esac
        case $1 in
            --name) name=${2:-}; shift 2 ;;
            -h|--help) _tasks_usage_text; return 0 ;;
            *) printf '[FAIL] tasks run 未知参数：%s\n' "$1" >&2; return 2 ;;
        esac
    done
    [[ -n $name ]] || { printf '[FAIL] tasks run 需要 --name\n' >&2; return 2; }
    _tasks_valid_name "$name" || { printf '[FAIL] 任务名不合法：%s\n' "$name" >&2; return 2; }

    local cmd; cmd=$(state_get "$(_tasks_state_prefix "$name")-command" 2>/dev/null || printf '')
    if [[ -z $cmd ]]; then
        # state 丢了也能从 crontab 反查，避免「有任务但 run 说没有」
        local line
        line=$(_tasks_crontab_get | awk -v mark="${TASKS_MARK}: ${name}" \
            '$0 == mark { getline; print; exit }')
        [[ -n $line ]] || { log_error "没有这个托管任务：$name"; return 1; }
        local sched
        sched=$(printf '%s' "$line" | awk '{print $1" "$2" "$3" "$4" "$5}')
        cmd=${line#*"$sched" }; cmd=${cmd%% >> *}
    fi

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将执行任务：$name"
        log_info "[dry-run]   命令：$cmd"
        log_info "[dry-run]   输出将追加到：$TASKS_LOG_DIR/${name}.log（本次不执行、不写日志）"
        return 0
    fi

    mkdir -p "$TASKS_LOG_DIR" 2>/dev/null || true
    local logf="$TASKS_LOG_DIR/${name}.log"
    log_info "执行任务：$name"
    log_info "  命令：$cmd"
    # 与 cron 环境一致：cron 的 PATH 很短，这里也收窄，避免「手动能跑、cron 跑不了」
    local rc=0
    ( PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin;
      printf '\n===== %s 手动执行（oneghost tasks run）=====\n' "$(date -Iseconds)" >>"$logf"
      eval "$cmd" >>"$logf" 2>&1 ) || rc=$?
    if [[ ${DRY_RUN:-0} -ne 1 ]]; then
        state_set "$(_tasks_state_prefix "$name")-last_run" "$(date '+%Y-%m-%d %H:%M')" 2>/dev/null || true
        state_set "$(_tasks_state_prefix "$name")-last_rc" "$rc" 2>/dev/null || true
    fi
    if (( rc == 0 )); then
        log_info "任务执行完成（退出码 0）"
    else
        log_error "任务执行失败（退出码 $rc），详见 $logf"
    fi
    log_info "  输出：$logf"
    return "$rc"
}

do_tasks() {
    local sub=${1:-list}
    (($#)) && shift
    case $sub in
        list)   _tasks_list ;;
        add)    _tasks_add "$@" ;;
        remove|rm) _tasks_remove "$@" ;;
        run)    _tasks_run "$@" ;;
        -h|--help|help) _tasks_usage_text ;;
        *) printf '[FAIL] tasks 未知子命令：%s（可用 list / add / remove / run）\n' "$sub" >&2; return 2 ;;
    esac
}
