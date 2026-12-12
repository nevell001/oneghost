#!/usr/bin/env bash
# ===========================================================================
# app.sh —— Node / Java 应用服务：systemd unit + 环境文件 + 端口预检
# ---------------------------------------------------------------------------
# 约定：
#   1) 只生成脚本托管的 unit / 环境文件；应用目录、日志与数据一律不碰；
#   2) unit 固定 Restart=always，stdout/stderr 走 journald（journalctl -u）；
#   3) 端口冲突在写盘前拦截；本应用自己的旧服务占着同一端口时允许更新；
#   4) app remove 只删带托管标记的 unit / 环境文件与状态记录，用户自建 unit 保留；
#   5) 路径、名称、端口都在动系统之前校验；dry-run 零写入。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] lib/app.sh 只能在 bash 下加载，请用 bash 执行主入口。' >&2
    exit 1
fi

APP_UNIT_DIR=${APP_UNIT_DIR:-/etc/systemd/system}
APP_ENV_DIR=${APP_ENV_DIR:-/etc/oneghost/apps}
APP_NAME_MAX=${APP_NAME_MAX:-32}

_app_info()  { if declare -F log_info  >/dev/null 2>&1; then log_info  "$*"; else printf '[ OK ] %s\n' "$*" >&2; fi; }
_app_warn()  { if declare -F log_warn  >/dev/null 2>&1; then log_warn  "$*"; else printf '[WARN] %s\n' "$*" >&2; fi; }
_app_error() { if declare -F log_error >/dev/null 2>&1; then log_error "$*"; else printf '[FAIL] %s\n' "$*" >&2; fi; }
_app_step()  { declare -F progress_step >/dev/null 2>&1 || return 0; progress_step "$*" || true; }

_app_is_managed() {
    local f=${1:-}
    [[ -f $f ]] && grep -qF "${MANAGED_MARKER:-Managed by oneghost}" "$f" 2>/dev/null
}

# app 生成的 unit 一定带类型注释；oneghost-renew.service 等其它托管 unit 没有。
_app_file_is_app_unit() {
    local f=${1:-}
    [[ -f $f ]] && grep -q '^# oneghost-app-type=' "$f" 2>/dev/null
}

_app_state_get() {
    declare -F state_get >/dev/null 2>&1 || return 0
    [[ -n ${STATE_DIR:-} ]] || return 0
    state_get "app-$1-$2"
}

_app_state_set() {
    declare -F state_set >/dev/null 2>&1 || return 1
    [[ -n ${STATE_DIR:-} ]] || return 1
    state_set "app-$1-$2" "$3"
}

_app_state_clear() {
    local name=$1 key f
    [[ -n ${STATE_DIR:-} ]] || return 0
    for key in unit env type port dir target bin user; do
        f="$STATE_DIR/state/$(state_key "app-$name-$key")"
        [[ -e $f ]] && rm -f -- "$f"
    done
    return 0
}

_app_unit_name() { printf 'oneghost-%s.service' "${1:-}"; }
_app_unit_path() { printf '%s/%s' "${APP_UNIT_DIR%/}" "$(_app_unit_name "$1")"; }
_app_env_path()  { printf '%s/%s.env' "${APP_ENV_DIR%/}" "${1:-}"; }

# ---------------------------------------------------------------------------
# 校验（返回 1 并给出原因；由 app_add / app_remove 决定是否中止）
# ---------------------------------------------------------------------------
app_valid_name() {
    local name=${1:-}
    [[ -n $name ]] || { _app_error '应用名称不能为空'; return 1; }
    ((${#name} <= APP_NAME_MAX)) || { _app_error "应用名称过长（最多 ${APP_NAME_MAX} 字符）：$name"; return 1; }
    [[ $name =~ ^[a-z0-9][a-z0-9_-]*$ ]] || {
        _app_error "应用名称只能使用小写字母、数字、- 和 _，且必须以字母或数字开头：$name"
        return 1
    }
    case $name in
        oneghost|nginx|php|mysql|mariadb|redis|systemd) _app_error "应用名称与系统组件冲突，请换一个：$name"; return 1 ;;
    esac
    return 0
}

app_valid_port() {
    local port=${1:-}
    [[ $port =~ ^[1-9][0-9]*$ ]] || { _app_error "端口必须是 1-65535 的数字：${port:-空}"; return 1; }
    ((${#port} <= 5)) || { _app_error "端口必须在 1-65535 之间：$port"; return 1; }
    (( 10#$port <= 65535 )) || { _app_error "端口必须在 1-65535 之间：$port"; return 1; }
    return 0
}

_app_valid_abs_path() {
    local label=$1 p=${2:-}
    [[ -n $p ]] || { _app_error "$label 不能为空"; return 1; }
    [[ $p == /* ]] || { _app_error "$label 必须是绝对路径：$p"; return 1; }
    case $p in
        *[[:space:]]*) _app_error "$label 不能包含空白字符：$p"; return 1 ;;
        *'..'*|*'/./'*|*'//'*) _app_error "$label 不能包含 . / .. / 连续斜杠：$p"; return 1 ;;
    esac
    return 0
}

app_valid_target() {
    local type=$1 p=${2:-}
    _app_valid_abs_path '应用入口' "$p" || return 1
    if [[ $type == jar ]]; then
        [[ -f $p ]] || { _app_error "JAR 文件不存在：$p"; return 1; }
        [[ -r $p ]] || { _app_error "JAR 文件不可读：$p"; return 1; }
    else
        [[ -f $p ]] || { _app_error "Node 入口文件不存在：$p"; return 1; }
        [[ -r $p ]] || { _app_error "Node 入口文件不可读：$p"; return 1; }
    fi
    return 0
}

app_valid_dir() {
    local d=${1:-}
    _app_valid_abs_path '工作目录' "$d" || return 1
    [[ -d $d ]] || { _app_error "工作目录不存在：$d"; return 1; }
    [[ -x $d ]] || { _app_error "工作目录不可进入：$d"; return 1; }
    return 0
}

app_valid_bin() {
    local label=$1 p=${2:-}
    _app_valid_abs_path "$label" "$p" || return 1
    [[ -f $p && -x $p ]] || { _app_error "$label 不是可执行文件：$p"; return 1; }
    return 0
}

# ---------------------------------------------------------------------------
# 端口 / 服务探测（可被离线测试替换）
# ---------------------------------------------------------------------------
_app_port_listening() {
    local port=${1:-} out=''
    command -v ss >/dev/null 2>&1 && {
        out=$(ss -ltn 2>/dev/null || true)
        if declare -F text_has >/dev/null 2>&1; then
            text_has "[:.]${port}[[:space:]]" "$out" && return 0
        else
            printf '%s\n' "$out" | grep -qE "[:.]${port}[[:space:]]" && return 0
        fi
        return 1
    }
    command -v netstat >/dev/null 2>&1 && {
        out=$(netstat -ltn 2>/dev/null || true)
        printf '%s\n' "$out" | grep -qE "[:.]${port}[[:space:]]"
        return $?
    }
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
        return 0
    fi
    return 1
}

_app_port_owner() {
    if declare -F ws_port_owner >/dev/null 2>&1; then
        ws_port_owner "$1" 2>/dev/null && return 0
    fi
    return 1
}

# 已配置但当前未启动的应用也会占住同一个端口：按状态记录先查重。
_app_port_configured_by() {
    local name=$1 port=$2 d f owner
    [[ -n ${STATE_DIR:-} ]] || return 1
    d="$STATE_DIR/state"
    [[ -d $d ]] || return 1
    for f in "$d"/app-*-port; do
        [[ -f $f ]] || continue
        [[ $(cat "$f" 2>/dev/null || printf '') == "$port" ]] || continue
        owner=${f##*/}
        owner=${owner#app-}
        owner=${owner%-port}
        [[ $owner == "$name" ]] && continue
        printf '%s' "$owner"
        return 0
    done
    return 1
}

_app_unit_active() {
    local unit=$(_app_unit_name "$1")
    declare -F has_systemd >/dev/null 2>&1 || return 1
    has_systemd || return 1
    ws_systemctl_probe is-active --quiet "$unit" >/dev/null 2>&1
}

# 本应用自己的旧服务占着同一端口：允许更新 unit 并重启。
_app_own_service() {
    local name=$1 port=$2
    [[ $(_app_state_get "$name" port) == "$port" ]] || return 1
    _app_unit_managed "$name" || return 1
    _app_unit_active "$name"
}

_app_unit_managed() {
    local name=$1 unit rec
    unit=$(_app_unit_path "$name")
    _app_is_managed "$unit" || return 1
    rec=$(_app_state_get "$name" unit)
    [[ -z $rec || $rec == "$unit" ]]
}

_app_systemctl_reload() { run_nofail systemctl daemon-reload; }
_app_systemctl_enable() { run_nofail ws_systemctl_mutate enable "$1"; }
_app_systemctl_disable() { run_nofail systemctl disable "$1"; }
_app_systemctl_start()  { run_nofail ws_systemctl_mutate start "$1"; }
_app_systemctl_restart(){ run_nofail ws_systemctl_mutate restart "$1"; }
_app_systemctl_disable_now() { run_nofail systemctl disable --now "$1"; }

# ---------------------------------------------------------------------------
# 渲染
# ---------------------------------------------------------------------------
_app_find_bin() {
    local type=$1 out
    case $type in
        jar)
            out=$(command -v java 2>/dev/null || printf '')
            [[ -n $out ]] || out="${RUNTIME_PREFIX:-/usr/local}/jdk/current/bin/java"
            ;;
        node)
            out=$(command -v node 2>/dev/null || printf '')
            [[ -n $out ]] || out="${RUNTIME_PREFIX:-/usr/local}/node/current/bin/node"
            ;;
        *) return 1 ;;
    esac
    printf '%s' "$out"
}

_app_render_unit() {
    local name=$1 type=$2 dir=$3 env=$4 bin=$5 args=$6 out=$7 user=$8 group=$9 home=${10}
    [[ -f "${OG_TPL_DIR:-}/oneghost-app.service.tpl" ]] || {
        _app_error "缺少模板：${OG_TPL_DIR:-}/oneghost-app.service.tpl"
        return 1
    }
    render_tpl "$OG_TPL_DIR/oneghost-app.service.tpl" "$out" \
        "APP_NAME=$name" "APP_TYPE=$type" "APP_DIR=$dir" "APP_ENV=$env" \
        "APP_BIN=$bin" "APP_ARGS=$args" \
        "APP_USER=$user" "APP_GROUP=$group" "APP_PROTECT_HOME=$home"
}

_app_render_env() {
    local name=$1 type=$2 port=$3 out=$4
    cat >"$out" <<EOF
# Managed by oneghost — DO NOT EDIT
# 应用：${name}（${type}）。本文件由脚本托管，重装 / 重跑会被覆盖；
# 自定义变量请新建 ${name}.local.env 并在 unit 里追加 EnvironmentFile（去掉首行托管标记亦可接管编辑）。
APP_NAME=${name}
APP_PORT=${port}
EOF
}

# ---------------------------------------------------------------------------
# add / remove / list
# ---------------------------------------------------------------------------
# app_add <name> <type> <target> <port> [工作目录] [解释器路径] [运行用户]
app_add() {
    local name=${1:-} type=${2:-} target=${3:-} port=${4:-}
    local dir=${5:-} bin=${6:-} user_arg=${7:-} unit env tmp_u tmp_e mark was_active=0 args=''
    local rc=0 run_user='' run_group='' protect_home=true

    _app_step "应用服务 ${name:-?}"
    app_valid_name "$name" || return 1
    case $type in
        jar|node) : ;;
        *) _app_error "应用类型只能是 jar 或 node：${type:-空}"; return 1 ;;
    esac
    app_valid_port "$port" || return 1
    app_valid_target "$type" "$target" || return 1
    [[ -n $dir ]] || dir=$(dirname -- "$target")
    app_valid_dir "$dir" || return 1
    [[ -n $bin ]] || bin=$(_app_find_bin "$type")
    app_valid_bin "$([[ $type == jar ]] && printf 'Java' || printf 'Node.js') 可执行文件" "$bin" || return 1

    # 运行身份：显式 --user 必须存在；默认用 RUN_USER（通常 www），
    # 该用户尚未创建时退回 root 并告警，而不是让应用直接起不来。
    if [[ -n $user_arg ]]; then
        id -u -- "$user_arg" >/dev/null 2>&1 || {
            _app_error "运行用户不存在：$user_arg（先 useradd，或用 --user root 显式指定）"
            return 1
        }
        run_user=$user_arg
    elif [[ -n ${RUN_USER:-} ]] && id -u -- "$RUN_USER" >/dev/null 2>&1; then
        run_user=$RUN_USER
    else
        run_user=${RUN_USER:-www}
        _app_warn "运行用户 ${run_user} 不存在：本次 unit 将以 root 运行；建议先安装 Nginx/PHP 或创建该用户后重跑 app add --user"
        run_user=''
    fi
    if [[ -n $run_user ]]; then
        run_group=$(id -gn -- "$run_user" 2>/dev/null || printf '%s' "$run_user")
    else
        run_user=root; run_group=root
    fi
    # ProtectHome 会把 /home、/root 设为不可见：应用目录在这些位置时必须关掉。
    # 入口文件与解释器同样会被 systemd 隐藏，三者都要检查。
    local _ph_path
    for _ph_path in "$dir" "$target" "$bin"; do
        [[ -n $_ph_path ]] || continue
        case $_ph_path in
            /home|/home/*|/root|/root/*) protect_home=false ;;
        esac
    done

    unit=$(_app_unit_path "$name")
    env=$(_app_env_path "$name")
    if [[ -e $unit ]] && ! _app_is_managed "$unit" && (( ${FORCE:-0} != 1 )); then
        _app_error "unit 已存在且不是本脚本托管：$unit（确认覆盖请加 --force，会先备份）"
        return 1
    fi
    if [[ -e $env ]] && ! _app_is_managed "$env" && (( ${FORCE:-0} != 1 )); then
        _app_error "环境文件已存在且不是本脚本托管：$env（确认覆盖请加 --force，会先备份）"
        return 1
    fi

    local other=''
    other=$(_app_port_configured_by "$name" "$port" 2>/dev/null || printf '')
    if [[ -n $other ]]; then
        _app_error "端口 ${port} 已配置给应用 ${other}（可在应用停止时也占用同一端口）：先 app remove ${other} 或换端口"
        return 1
    fi

    if _app_port_listening "$port"; then
        if ! _app_own_service "$name" "$port"; then
            local owner='未知进程'
            owner=$(_app_port_owner "$port" 2>/dev/null || printf '未知进程')
            _app_error "端口 ${port} 已被占用（${owner}）：换一个端口，或先停止占用进程（ss -ltnp | grep ':${port}'）"
            return 1
        fi
        was_active=1
        _app_info "端口 ${port} 由本应用现有服务占用，将更新 unit 并重启"
    fi
    _app_unit_active "$name" && was_active=1

    if ! has_systemd; then
        if (( ${DRY_RUN:-0} == 1 )); then
            _app_warn '未检测到 systemd：dry-run 仅展示计划，实际执行会中止'
        else
            _app_error '未检测到 systemd：应用服务需要 systemd 管理（systemctl）'
            return 1
        fi
    fi

    case $type in
        jar)  args="-jar $target" ;;
        node) args="$target" ;;
    esac

    if (( ${DRY_RUN:-0} == 1 )); then
        _app_info "[dry-run] 将写入环境文件：$env"
        _app_info "[dry-run] 将写入 unit：$unit"
        _app_info "[dry-run] ExecStart=$bin $args（WorkingDirectory=$dir，端口 $port，运行用户 ${run_user}:${run_group}）"
        _app_info "[dry-run] 将 daemon-reload 并 $([[ $was_active -eq 1 ]] && printf '重启' || printf '启动') $(_app_unit_name "$name")"
        return 0
    fi

    mark=${#OG_CHANGED_DST[@]}
    tmp_u=$(mktemp) || { _app_error '无法创建临时文件'; return 1; }
    tmp_e=$(mktemp) || { rm -f "$tmp_u"; _app_error '无法创建临时文件'; return 1; }
    if ! _app_render_env "$name" "$type" "$port" "$tmp_e" \
       || ! _app_render_unit "$name" "$type" "$dir" "$env" "$bin" "$args" "$tmp_u" \
            "$run_user" "$run_group" "$protect_home"; then
        rm -f "$tmp_u" "$tmp_e"
        return 1
    fi

    if ! safe_install "$tmp_e" "$env" 0640; then
        rm -f "$tmp_u" "$tmp_e"
        return 1
    fi
    # 环境文件保持 root 属主：它由 systemd（PID 1，root）读取后注入进程环境，
    # 应用进程本身不需要读文件。交给运行用户属主反而允许应用改自己的
    # EnvironmentFile（重启后生效），是一个不必要的提权入口。
    if ! safe_install "$tmp_u" "$unit" 0644; then
        rm -f "$tmp_u" "$tmp_e"
        rollback_since "$mark"
        return 1
    fi
    rm -f "$tmp_u" "$tmp_e"

    _app_systemctl_reload || true
    if ! _app_systemctl_enable "$(_app_unit_name "$name")"; then
        _app_error "启用应用服务失败：$(_app_unit_name "$name")（unit 已生成，可检查 systemctl status）"
        (( was_active )) || _app_systemctl_disable "$(_app_unit_name "$name")" || true
        rollback_since "$mark"
        return 1
    fi
    if (( was_active )); then
        _app_systemctl_restart "$(_app_unit_name "$name")" || rc=$?
    else
        _app_systemctl_start "$(_app_unit_name "$name")" || rc=$?
    fi
    if (( rc != 0 )); then
        _app_error "应用启动失败：$(_app_unit_name "$name")（unit 已回滚，可查看 journalctl -u $(_app_unit_name "$name")）"
        # 新建服务在 enable 时留下了 multi-user.target.wants 软链；回滚前先摘掉
        (( was_active )) || _app_systemctl_disable "$(_app_unit_name "$name")" || true
        rollback_since "$mark"
        _app_systemctl_reload || true
        (( was_active )) && _app_systemctl_start "$(_app_unit_name "$name")" || true
        return 1
    fi

    _app_state_set "$name" unit "$unit" || true
    _app_state_set "$name" env "$env" || true
    _app_state_set "$name" type "$type" || true
    _app_state_set "$name" port "$port" || true
    _app_state_set "$name" dir "$dir" || true
    _app_state_set "$name" target "$target" || true
    _app_state_set "$name" bin "$bin" || true
    _app_state_set "$name" user "$run_user" || true
    _app_info "应用服务已就绪：$(_app_unit_name "$name")（端口 ${port}，工作目录 ${dir}，运行用户 ${run_user}）"
    _app_info "查看状态：systemctl status $(_app_unit_name "$name")；日志：journalctl -u $(_app_unit_name "$name") -f"
    return 0
}

# app_remove <name>
app_remove() {
    local name=${1:-} unit env unit_name
    app_valid_name "$name" || return 1
    unit=$(_app_state_get "$name" unit)
    [[ -n $unit ]] || unit=$(_app_unit_path "$name")
    env=$(_app_state_get "$name" env)
    [[ -n $env ]] || env=$(_app_env_path "$name")
    unit_name=$(_app_unit_name "$name")

    if [[ -e $unit ]] && ! _app_is_managed "$unit"; then
        _app_error "unit 不是本脚本托管，拒绝删除：$unit（请手工处理）"
        return 1
    fi
    if [[ -e $unit && -z $(_app_state_get "$name" type) ]] && ! _app_file_is_app_unit "$unit"; then
        _app_error "unit 不是 app 服务（缺少 app 类型标记），拒绝删除：$unit"
        return 1
    fi

    if (( ${DRY_RUN:-0} == 1 )); then
        _app_info "[dry-run] 将停止并禁用：$unit_name"
        [[ -e $unit ]] && _app_info "[dry-run] 将删除 unit：$unit"
        if [[ -e $env ]]; then
            if _app_is_managed "$env"; then
                _app_info "[dry-run] 将删除环境文件：$env"
            else
                _app_info "[dry-run] 环境文件非本脚本托管，将保留：$env"
            fi
        fi
        _app_info "[dry-run] 将清理状态记录：app-${name}-*"
        return 0
    fi

    if [[ -e $unit ]]; then
        if has_systemd; then
            if ! _app_systemctl_disable_now "$unit_name"; then
                _app_warn "停止/禁用 $unit_name 失败，仍继续删除托管 unit（可检查残留进程）"
            fi
        else
            _app_warn '未检测到 systemd：跳过停止/禁用，仅删除托管文件'
        fi
        rm -f -- "$unit" || { _app_error "删除 unit 失败：$unit"; return 1; }
        _app_systemctl_reload || true
        _app_info "已删除 unit：$unit"
    else
        _app_info "unit 不存在，跳过：$unit"
    fi

    if [[ -e $env ]]; then
        if _app_is_managed "$env"; then
            rm -f -- "$env" || { _app_error "删除环境文件失败：$env"; return 1; }
            _app_info "已删除环境文件：$env"
        else
            _app_warn "环境文件非本脚本托管，保留：$env"
        fi
    fi

    _app_state_clear "$name"
    _app_info "应用服务已移除：$name（应用目录与数据未改动）"
    return 0
}

app_list() {
    local dir f name type port work active unit envp
    dir=${APP_UNIT_DIR%/}
    printf '\n-- 应用服务（Node / Java） --\n'
    if [[ ! -d $dir ]]; then
        printf '  （无脚本托管的应用服务）\n'
        return 0
    fi
    local found=0
    for f in "$dir"/oneghost-*.service; do
        [[ -f $f ]] || continue
        _app_is_managed "$f" || continue
        name=${f##*/}
        name=${name#oneghost-}
        name=${name%.service}
        type=$(_app_state_get "$name" type)
        [[ -n $type ]] || type=$(sed -n 's/^# oneghost-app-type=//p' "$f" 2>/dev/null | head -n1)
        # 证书续期等其它 oneghost-*.service 也带托管标记，但没有 app 类型注释
        [[ -n $type ]] || continue
        port=$(_app_state_get "$name" port)
        if [[ -z $port ]]; then
            envp=$(_app_state_get "$name" env)
            [[ -n $envp ]] || envp=$(_app_env_path "$name")
            port=$(sed -n 's/^APP_PORT=//p' "$envp" 2>/dev/null | head -n1)
        fi
        work=$(_app_state_get "$name" dir)
        [[ -n $work ]] || work=$(sed -n 's/^WorkingDirectory=//p' "$f" 2>/dev/null | head -n1)
        active='未知'
        if declare -F has_systemd >/dev/null 2>&1 && has_systemd; then
            if _app_unit_active "$name"; then active='active'; else active='inactive'; fi
        fi
        unit=$(_app_unit_name "$name")
        printf '  %-16s %-5s %-6s %-9s %s\n' \
            "$name" "${type:-?}" "${port:-?}" "$active" "${work:-?}（${unit}）"
        found=1
    done
    (( found )) || printf '  （无脚本托管的应用服务）\n'
    return 0
}

# ---------------------------------------------------------------------------
# CLI：app add|list|remove
# ---------------------------------------------------------------------------
app_usage() {
    cat <<'EOF'
用法:
  sudo bash oneghost app add --type jar|node --name NAME --port PORT <入口> [选项]
  bash oneghost app list
  sudo bash oneghost app remove --name NAME [--dry-run]

add 选项:
  --type jar|node       应用类型；省略时按 --jar / --node 推断
  --name NAME           服务名（小写字母/数字/-/_，生成 oneghost-NAME.service）
  --port PORT           应用监听端口（1-65535；写盘前检查占用）
  --jar PATH            JAR 文件（type=jar），ExecStart=java -jar PATH
  --node PATH           Node 入口文件（type=node），ExecStart=node PATH
  --dir PATH            工作目录（默认入口文件所在目录）
  --java PATH           Java 可执行文件（默认 PATH 中的 java / 运行时 current）
  --node-bin PATH       Node 可执行文件（默认 PATH 中的 node / 运行时 current）
  --user NAME           运行用户（默认 www；显式指定时必须已存在）
  --dry-run             只打印将写入的 unit / 环境文件与启动动作
  --force               覆盖同路径的非托管 unit / 环境文件（先备份）

说明:
  * unit 以 www（或 --user 指定用户）运行，并启用 NoNewPrivileges /
    ProtectSystem=full / ProtectHome 等最小权限选项；
  * unit 固定 Restart=always，stdout/stderr 写 journald：
      systemctl status oneghost-NAME
      journalctl -u oneghost-NAME -f
  * app remove 只删除带托管标记的 unit / 环境文件与状态记录；
    应用目录、日志与数据不会删除。环境文件被手工改过（去掉托管标记）时保留。
EOF
}

app_cmd_main() {
    local sub=${1:-list}
    [[ $# -gt 0 ]] && shift
    case $sub in
        add)
            local type='' name='' port='' dir='' jar='' node='' java='' nodebin='' user=''
            while (($#)); do
                case $1 in
                    --type|--name|--port|--dir|--jar|--node|--java|--node-bin|--user)
                        (($# >= 2)) && [[ -n ${2:-} ]] || { _app_error "app add 参数 $1 缺少值"; return 2; } ;;
                esac
                case $1 in
                    --type) type=${2:-}; shift 2 ;;
                    --name) name=${2:-}; shift 2 ;;
                    --port) port=${2:-}; shift 2 ;;
                    --dir)  dir=${2:-}; shift 2 ;;
                    --jar)  jar=${2:-}; shift 2 ;;
                    --node) node=${2:-}; shift 2 ;;
                    --java) java=${2:-}; shift 2 ;;
                    --node-bin) nodebin=${2:-}; shift 2 ;;
                    --user) user=${2:-}; shift 2 ;;
                    --dry-run) DRY_RUN=1; shift ;;
                    --force) FORCE=1; shift ;;
                    -h|--help) app_usage; return 0 ;;
                    *) _app_error "app add 未知参数：$1"; app_usage >&2; return 2 ;;
                esac
            done
            [[ -n $type ]] || {
                if [[ -n $jar && -z $node ]]; then type=jar
                elif [[ -n $node && -z $jar ]]; then type=node
                fi
            }
            [[ -n $type ]] || { _app_error 'app add 需要 --type jar|node（或提供 --jar / --node）'; return 2; }
            local target bin=''
            case $type in
                jar)
                    [[ -n $jar ]] || { _app_error 'type=jar 需要 --jar PATH'; return 2; }
                    target=$jar; bin=$java ;;
                node)
                    [[ -n $node ]] || { _app_error 'type=node 需要 --node PATH'; return 2; }
                    target=$node; bin=$nodebin ;;
                *) _app_error "不支持的应用类型：$type（仅 jar / node）"; return 2 ;;
            esac
            [[ -n $name ]] || { _app_error 'app add 需要 --name NAME'; return 2; }
            [[ -n $port ]] || { _app_error 'app add 需要 --port PORT'; return 2; }
            app_add "$name" "$type" "$target" "$port" "$dir" "$bin" "$user" || return $?
            if (( DRY_RUN == 1 )); then
                log_warn '本次为 dry-run，未做任何实际变更'
            else
                ws_summary
            fi
            return 0 ;;
        remove)
            local name=''
            while (($#)); do
                case $1 in
                    --name)
                        (($# >= 2)) && [[ -n ${2:-} ]] || { _app_error 'app remove 参数 --name 缺少值'; return 2; } ;;
                esac
                case $1 in
                    --name) name=${2:-}; shift 2 ;;
                    --dry-run) DRY_RUN=1; shift ;;
                    -h|--help) app_usage; return 0 ;;
                    *) _app_error "app remove 未知参数：$1"; app_usage >&2; return 2 ;;
                esac
            done
            [[ -n $name ]] || { _app_error 'app remove 需要 --name NAME'; return 2; }
            app_remove "$name" || return $?
            if (( DRY_RUN == 1 )); then
                log_warn '本次为 dry-run，未做任何实际变更'
            else
                ws_summary
            fi
            return 0 ;;
        list)
            case ${1:-} in
                -h|--help|help) app_usage ;;
                *) app_list ;;
            esac ;;
        -h|--help|help)
            app_usage ;;
        *)
            _app_error "未知 app 子命令：$sub（可用 add / list / remove）"
            app_usage >&2
            return 2 ;;
    esac
}
