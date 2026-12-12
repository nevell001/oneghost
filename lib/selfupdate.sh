#!/usr/bin/env bash
# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 自更新模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
# 方案自更新（self-update）与托管配置重建（refresh）。
#
# 边界：
#   * self-update 只更新 OneGhost 代码 / 模板 / 文档，不改组件版本、不安装组件；
#   * 代码更新成功后由新入口启动子进程执行 refresh，重建脚本托管的系统级配置；
#   * refresh 不重写站点 vhost、不碰用户手写文件、不改软件源；
#   * 工作区有受跟踪改动时拒绝更新；配置覆盖层 config/local.conf 不随代码更新。

OG_SU_TARGET=''
OG_SU_AHEAD=0
OG_SU_BEHIND=0
OG_SU_REMOTE_VER=''
OG_SU_FETCH_NEEDED=1
OG_SU_APPLYING=0
OG_SELF_UPDATE_LOCK_FILE=''
# 默认不强制签名校验：多数部署没有导入上游维护者公钥，强制会让更新直接不可用。
# 风险：git merge 走 HTTPS/SSH，首次连接仍是 TOFU；能控制远端的人可推送任意代码。
# 上游提供签名时建议设 OG_SELF_UPDATE_VERIFY_SIGNATURES=1。
: "${OG_SELF_UPDATE_VERIFY_SIGNATURES:=0}"

ws_su_git_ok() { [[ -d $OG_ROOT/.git ]] && command -v git >/dev/null 2>&1; }

# 以仓库属主身份执行 Git：root 通常没有用户的 SSH 私钥，直接 fetch 会失败；
# merge / reset 若由 root 执行还会把工作区文件改成 root 属主。单测会定义 git
# shell 函数，此时必须原地调用，不能切到子进程里换用户。
ws_su_repo_owner() {
    stat -c '%U' "$OG_ROOT/.git" 2>/dev/null || stat -f '%Su' "$OG_ROOT/.git" 2>/dev/null
}

ws_su_git() {
    local owner='' home=''
    local -a envcmd tmo=()
    # 可选超时：调用方通过 _WS_SU_GIT_TMO 传入秒数（ws_su_fetch 用它防网络挂起）。
    # 只在外层显式要求时加，其余只读查询保持原行为，避免误杀慢但正常的操作。
    if [[ -n ${_WS_SU_GIT_TMO:-} ]] && command -v timeout >/dev/null 2>&1; then
        tmo=(timeout --signal=TERM --kill-after=5 "$_WS_SU_GIT_TMO")
    fi
    if (( EUID != 0 )) || declare -F git >/dev/null 2>&1; then
        "${tmo[@]}" git -C "$OG_ROOT" "$@"
        return
    fi
    owner=$(ws_su_repo_owner)
    if [[ -z $owner || $owner == root ]]; then
        "${tmo[@]}" git -C "$OG_ROOT" "$@"
        return
    fi
    home=$(getent passwd "$owner" 2>/dev/null | cut -d: -f6)
    if [[ -z $home || ! -d $home ]]; then
        "${tmo[@]}" git -C "$OG_ROOT" "$@"
        return
    fi
    envcmd=(env HOME="$home" USER="$owner" LOGNAME="$owner")
    [[ -n ${GIT_TERMINAL_PROMPT:-} ]] && envcmd+=(GIT_TERMINAL_PROMPT="$GIT_TERMINAL_PROMPT")
    [[ -n ${SSH_AUTH_SOCK:-} ]] && envcmd+=(SSH_AUTH_SOCK="$SSH_AUTH_SOCK")
    # 代理必须显式透传：runuser / sudo 会重置环境，把调用方 shell 里的
    # http_proxy / https_proxy 丢掉。真机现象是「手动 git clone 能成功，
    # 但 self-update 的 fetch 超时」——因为 fetch 是以仓库属主身份在
    # 被清空的环境里跑的。git 自己配置的 http.proxy 在两边的 HOME 里都能读到，
    # 但环境变量形式的代理只能在登录环境里读到。
    local _px
    for _px in http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY; do
        [[ -n ${!_px:-} ]] && envcmd+=("$_px=${!_px}")
    done
    if command -v runuser >/dev/null 2>&1; then
        "${tmo[@]}" runuser -u "$owner" -- "${envcmd[@]}" git -C "$OG_ROOT" "$@"
        return
    fi
    if command -v sudo >/dev/null 2>&1; then
        "${tmo[@]}" sudo -u "$owner" -H "${envcmd[@]}" git -C "$OG_ROOT" "$@"
        return
    fi
    "${tmo[@]}" git -C "$OG_ROOT" "$@"
}

# 只读快照写入 root 的备份目录，不能换用户（属主无法写 700 的备份目录）。
ws_su_git_root() { git -c safe.directory="$OG_ROOT" -C "$OG_ROOT" "$@"; }

# 上游分支：优先跟踪分支；没有 upstream 时回落到 origin/main、origin/master。
ws_su_upstream() {
    local up=''
    up=$(ws_su_git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) || up=''
    if [[ -z $up ]]; then
        if ws_su_git show-ref --verify --quiet refs/remotes/origin/main; then
            up=origin/main
        elif ws_su_git show-ref --verify --quiet refs/remotes/origin/master; then
            up=origin/master
        fi
    fi
    printf '%s' "$up"
}

ws_su_target() {
    local to
    to=$(opt self_update_to)
    if [[ -n $to ]]; then printf '%s' "$to"; else ws_su_upstream; fi
}

# fetch 超时时给出针对性建议，而不是笼统一句「网络问题」。
# 真机上最常见的两种情况：remote 是 HTTPS 但 root 切换身份后没有凭证；
# 或者外网走代理、而 runuser 把代理环境变量清掉了。
_ws_su_fetch_diagnose() {
    local url='' owner=''
    url=$(ws_su_git config --get remote.origin.url 2>/dev/null || printf '')
    owner=$(ws_su_repo_owner)
    case $url in
        https://*)
            log_warn "  remote 是 HTTPS（$url）：以 $owner 身份拉取时若远端要凭证，会一直等到超时"
            # 不写死具体地址：把 https://host/path 换成 host:path 即可得到 SSH 形式
            _ssh_url=$(printf '%s' "$url" | sed -E 's#^https://([^/]+)/#git@\1:#' | sed -E 's#\.git$##')
            log_warn "    改用 SSH 更稳：git -C $OG_ROOT remote set-url origin ${_ssh_url}.git" ;;
        git@*|ssh://*)
            log_warn "  remote 是 SSH（$url）：确认 $owner 的 ~/.ssh 下有被远端接受的私钥"
            log_warn "    自测：sudo -u $owner ssh -T ${url%%:*} 2>/dev/null || sudo -u $owner ssh -T git@github.com" ;;
    esac
    if [[ -n ${http_proxy:-}${https_proxy:-}${HTTP_PROXY:-}${HTTPS_PROXY:-} ]]; then
        log_warn "  检测到代理环境变量，已随 git 透传；若代理仅对当前 shell 生效，请确认它允许 root/仓库属主访问"
    fi
    log_warn "  直接自测：sudo -u $owner git -C $OG_ROOT fetch origin"
}

ws_su_fetch() {
    local out='' owner='' rc=0
    # _WS_SU_GIT_TMO 由 ws_su_git 读取：给底层 git 调用套一层 timeout。
    # 只设 GIT_TERMINAL_PROMPT=0 只挡住了「等账号密码」，挡不住网络半开——
    # 真机上实测 SSL_ERROR_SYSCALL 会一直等到 git 自身超时，卡了 90 秒才报错，
    # 用户看到的是「检查更新」长时间无输出。
    local _WS_SU_GIT_TMO=${OG_SELF_UPDATE_FETCH_TIMEOUT:-60}
    [[ $_WS_SU_GIT_TMO =~ ^[0-9]+$ ]] && (( _WS_SU_GIT_TMO > 0 )) || _WS_SU_GIT_TMO=60
    # 不拉标签：本地标签与远端同名不同指向时，git 会拒绝更新并让 fetch 返回 1
    # （"! [rejected] v1.3.0 -> v1.3.0 (would clobber existing tag)"），
    # 脚本则会把它误报成网络/凭证失败。维护者移动过版本标签后必然触发。
    # 自更新走的是分支（origin/main），并不需要标签；
    # 只有显式 --to <tag> 时才按需单独取那一个标签。
    out=$(GIT_TERMINAL_PROMPT=0 ws_su_git fetch --prune origin 2>&1) || rc=$?
    if (( rc != 0 )); then
        if (( rc == 124 )); then
            log_warn "git fetch 超时（${_WS_SU_GIT_TMO}s）：网络不可达或远端无响应"
            _ws_su_fetch_diagnose
        else
            log_warn "git fetch 失败（退出码 $rc）：请检查网络 / 远端地址 / Git 凭据（手工排查：git -C $OG_ROOT fetch origin）"
        fi
        owner=$(ws_su_repo_owner)
        if (( EUID == 0 )) && [[ -n $owner && $owner != root ]]; then
            log_warn "  已尝试以仓库属主 $owner 身份 fetch；请确认该用户能访问远端"
        fi
        # 不能只打第一行：git 失败时首行往往是「来自 <url>」这类进度信息，
        # 真正的原因（could not read Username / SSL_ERROR_SYSCALL /
        # Could not resolve host）在后面几行，只取首行等于把诊断信息丢弃。
        # 这里打印全部非空行，但限制行数，避免刷屏。
        if [[ -n $out ]]; then
            local _ln _n=0
            while IFS= read -r _ln; do
                [[ -n ${_ln//[[:space:]]/} ]] || continue
                log_warn "  Git：${_ln#"${_ln%%[![:space:]]*}"}"
                _n=$((_n + 1))
                (( _n >= 5 )) && break
            done <<< "$out"
        fi
        [[ -n $out ]] && log_debug "git fetch 完整输出：${out:0:800}"
        return 1
    fi
    return 0
}

ws_su_remote_version() {
    local target=$1 v=''
    v=$(ws_su_git show "$target:VERSION" 2>/dev/null \
        | sed -n '1{s/[[:space:]]//g;p;q;}') || v=''
    printf '%s' "$v"
}

# 远端代码里的 schema 目标版本；拿不到时按 0 处理。
ws_su_remote_schema() {
    local target=$1 v=''
    v=$(ws_su_git show "$target:lib/migrations.sh" 2>/dev/null \
        | sed -n 's/^OG_SCHEMA_TARGET=\([0-9][0-9]*\).*/\1/p' | sed -n '1p') || v=''
    [[ $v =~ ^[0-9]+$ ]] || v=0
    printf '%s' "$v"
}

# 计算 ahead/behind；失败（无共同祖先、目标不存在等）返回 1。
ws_su_counts() {
    local target=$1 out ahead behind
    out=$(ws_su_git rev-list --left-right --count "HEAD...$target" 2>/dev/null) || return 1
    ahead=${out%%[[:space:]]*}
    behind=${out##*[[:space:]]}
    [[ $ahead =~ ^[0-9]+$ && $behind =~ ^[0-9]+$ ]] || return 1
    OG_SU_AHEAD=$ahead
    OG_SU_BEHIND=$behind
    return 0
}

ws_su_dirty() { ws_su_git status --porcelain --untracked-files=no 2>/dev/null; }

# 可选：验证目标提交 / 标签签名。开启后校验失败即中止更新（不降级为告警）。
ws_su_verify_target() {
    local target=$1 type=''
    [[ ${OG_SELF_UPDATE_VERIFY_SIGNATURES:-0} == 1 ]] || return 0
    type=$(ws_su_git cat-file -t "$target" 2>/dev/null) || type=''
    if [[ $type == tag ]]; then
        ws_su_git verify-tag "$target" >>"${OG_LOG:-/dev/null}" 2>&1 && return 0
    else
        ws_su_git verify-commit "$target" >>"${OG_LOG:-/dev/null}" 2>&1 && return 0
        # 轻量标签指向提交时 verify-tag 也能覆盖；两条都失败才算失败。
        ws_su_git verify-tag "$target" >>"${OG_LOG:-/dev/null}" 2>&1 && return 0
    fi
    log_error "目标 ${target} 的 Git 签名校验失败（OG_SELF_UPDATE_VERIFY_SIGNATURES=1）"
    log_error '  请先把上游维护者公钥导入本机 git 信任库，或确认 --to 指向的是已签名的提交/标签'
    return 1
}

# 解析目标 ref；OG_SU_FETCH_NEEDED=1 时先 fetch（整个进程只 fetch 一次）。
ws_su_inspect() {
    OG_SU_TARGET=$(ws_su_target)
    if [[ -z $OG_SU_TARGET ]]; then
        log_warn '未找到上游分支（没有 origin/main 或 origin/master），也没有用 --to 指定目标'
        return 1
    fi
    if (( OG_SU_FETCH_NEEDED )); then
        if ! ws_su_fetch; then
            # --to 指定的 ref 若本地已存在，允许离线检查 / 更新；
            # 默认上游分支不做这种回落，避免把上次 fetch 的旧状态当成远端最新。
            if [[ -n $(opt self_update_to) ]] \
               && ws_su_git rev-parse --verify --quiet "$OG_SU_TARGET^{commit}" >/dev/null; then
                log_warn "远端不可达：改用本机已有的 $OG_SU_TARGET（可能不是最新）"
            else
                return 1
            fi
        fi
        OG_SU_FETCH_NEEDED=0
    fi
    # 上一步只取了分支，没取标签。--to 指定的是标签时单独取一次：
    # 只针对这一个 ref 用 --force，不会波及分支，也不会因同名标签指向不同
    # 提交而让整次 fetch 失败。
    local _to_ref
    _to_ref=$(opt self_update_to)
    if [[ -n $_to_ref ]] && ! ws_su_git rev-parse --verify --quiet "$OG_SU_TARGET^{commit}" >/dev/null; then
        ws_su_git fetch --force --no-tags origin "refs/tags/${_to_ref}:refs/tags/${_to_ref}" >>"${OG_LOG:-/dev/null}" 2>&1 || true
    fi
    if ! ws_su_git rev-parse --verify --quiet "$OG_SU_TARGET^{commit}" >/dev/null; then
        log_warn "目标 ref 不存在：$OG_SU_TARGET（可先 git fetch，或改用 --to <分支/标签/提交>）"
        return 1
    fi
    if ! ws_su_counts "$OG_SU_TARGET"; then
        log_warn "无法比较 HEAD 与 $OG_SU_TARGET（可能没有共同祖先）"
        return 1
    fi
    OG_SU_REMOTE_VER=$(ws_su_remote_version "$OG_SU_TARGET")
    return 0
}

ws_su_print_dirty() {
    local dirty=$1
    printf '\n  工作区有未提交的受跟踪改动（自动更新会拒绝执行）：\n'
    printf '%s\n' "$dirty" | sed -n -e '1,20{s/^/    /;p}'
    printf '  处理方式：提交 / 还原这些文件后重试；未跟踪文件（如 config/local.conf）不影响更新。\n'
}

ws_self_update_check() {
    local dirty cur_schema remote_schema local_conf
    printf '\n===== OneGhost 方案升级检查（只读，不改系统）=====\n'
    printf '  当前版本   %s\n' "$(ws_code_version)"
    printf '  代码目录   %s\n' "$OG_ROOT"
    if (( EUID == 0 )); then
        printf '  运行用户   %s（root）\n' "${OG_ENV_USER:-root}"
    else
        printf '  运行用户   %s（普通用户：只做检查，不写系统）\n' "${OG_ENV_USER:-?}"
    fi

    if ! command -v git >/dev/null 2>&1; then
        printf '  更新方式   当前环境未安装 git，无法自动检查更新\n'
        printf '\n  请先安装 git（apt install git / dnf install git），或下载新版本解压覆盖后执行：\n'
        printf '    sudo bash %s/oneghost refresh\n' "$OG_ROOT"
        return 0
    fi
    if ! ws_su_git_ok; then
        printf '  更新方式   非 git 目录（离线包）\n'
        printf '\n  离线包无法自动比较版本：请下载新版本解压覆盖，再执行：\n'
        printf '    sudo bash %s/oneghost refresh\n' "$OG_ROOT"
        return 0
    fi
    if ! ws_su_git rev-parse HEAD >/dev/null 2>&1; then
        printf '  检查失败   当前用户无法读取 git 仓库（常见原因：仓库属主为 root）\n'
        printf '  处理建议   sudo bash %s/oneghost self-update\n' "$OG_ROOT"
        return 1
    fi

    OG_SU_FETCH_NEEDED=1
    if ! ws_su_inspect; then
        printf '\n  检查结果   无法完成（见上方提示）\n'
        return 1
    fi

    printf '  远端来源   %s\n' "$OG_SU_TARGET"
    printf '  远端版本   %s\n' "${OG_SU_REMOTE_VER:-未标注版本}"

    if (( OG_SU_AHEAD == 0 && OG_SU_BEHIND == 0 )); then
        printf '  检查结果   已是最新\n'
        return 0
    fi
    if (( OG_SU_AHEAD > 0 && OG_SU_BEHIND > 0 )); then
        printf '  检查结果   本地与远端分叉（本地 %d / 远端 %d 个提交）\n' "$OG_SU_AHEAD" "$OG_SU_BEHIND"
        printf '  处理建议   先手工 git pull --rebase 或合并；本命令拒绝自动处理分叉\n'
        return 0
    fi
    if (( OG_SU_AHEAD > 0 )); then
        printf '  检查结果   本地领先远端 %d 个提交（未推送），无需更新\n' "$OG_SU_AHEAD"
        return 0
    fi

    printf '  检查结果   可更新：%d 个新提交\n' "$OG_SU_BEHIND"
    printf '\n  更新内容（HEAD..%s，最多显示 25 条）：\n' "$OG_SU_TARGET"
    ws_su_git log --oneline --no-decorate -n 25 "HEAD..$OG_SU_TARGET" 2>/dev/null | sed 's/^/    /'
    if (( OG_SU_BEHIND > 25 )); then
        printf '    ...（其余 %d 个提交略）\n' "$((OG_SU_BEHIND - 25))"
    fi

    cur_schema=$(ws_schema_current)
    remote_schema=$(ws_su_remote_schema "$OG_SU_TARGET")
    if (( remote_schema > cur_schema )); then
        printf '\n  配置迁移   refresh 时执行 schema %s → %s\n' "$cur_schema" "$remote_schema"
    fi

    dirty=$(ws_su_dirty)
    if [[ -n $dirty ]]; then
        ws_su_print_dirty "$dirty"
    fi

    local_conf="$(dirname "$CONFIG_FILE")/local.conf"
    if [[ -f $local_conf ]]; then
        printf '\n  配置覆盖   保留 %s（不随代码更新）\n' "$local_conf"
    fi

    printf '\n  更新方式   git merge --ff-only + refresh（重建 Nginx/PHP 托管配置）\n'
    printf '  不会做     安装/升级组件、重写站点 vhost、修改软件源\n'
    if [[ ${OG_SELF_UPDATE_VERIFY_SIGNATURES:-0} == 1 ]]; then
        printf '  签名校验   已启用（apply 前验证目标提交/标签）\n'
    else
        printf '  签名校验   未启用（默认；上游有签名时可设 OG_SELF_UPDATE_VERIFY_SIGNATURES=1）\n'
    fi
    if (( ! OG_SU_APPLYING )); then
        printf '\n  执行更新：sudo bash %s/oneghost self-update -y\n' "$OG_ROOT"
    fi
    return 0
}

ws_su_lock() {
    local dir=/run/lock
    command -v flock >/dev/null 2>&1 || { log_warn '未找到 flock，跳过并发锁'; return 0; }
    mkdir -p "$dir" 2>/dev/null || dir=${TMPDIR:-/tmp}
    OG_SELF_UPDATE_LOCK_FILE="$dir/oneghost-self-update.lock"
    exec 9>"$OG_SELF_UPDATE_LOCK_FILE" || {
        log_warn "无法创建锁文件 $OG_SELF_UPDATE_LOCK_FILE，跳过并发锁"
        return 0
    }
    flock -n 9 || die '另一个 self-update / refresh 正在执行（锁：'"$OG_SELF_UPDATE_LOCK_FILE"')'
    return 0
}

ws_su_backup_config() {
    local cfgdir=$1 dest f
    mkdir -p "$BACKUP_ROOT" 2>/dev/null || { log_error "无法创建备份根目录：$BACKUP_ROOT"; return 1; }
    dest=$(mktemp -d "${BACKUP_ROOT}/self-update-config-$(date +%Y%m%d-%H%M%S)-XXXXXX" 2>/dev/null) \
        || { log_error "无法创建配置备份目录：${BACKUP_ROOT}"; return 1; }
    chmod 700 "$dest" 2>/dev/null || true
    for f in versions.conf versions.local.conf local.conf \
             runtimes.conf runtimes.local.conf mirrors.conf mirrors.local.conf \
             notify.conf notify.local.conf; do
        [[ -f "$cfgdir/$f" ]] || continue
        install -m 600 -- "$cfgdir/$f" "$dest/$f" 2>/dev/null || {
            log_error "配置备份失败：$cfgdir/$f → $dest/$f"
            return 1
        }
    done
    log_info "配置已备份：$dest"
    printf '%s' "$dest"
}

# 回滚配置：先把当前配置另存一份，再用 self-update 前保存的备份覆盖。
# 只覆盖备份里存在的文件，不删除更新后新增的本地文件。
ws_su_restore_config() {
    local src=$1 cfgdir=$2 dest f
    local -a files=(versions.conf versions.local.conf local.conf
                    runtimes.conf runtimes.local.conf mirrors.conf mirrors.local.conf
                    notify.conf notify.local.conf)
    [[ -d $src ]] || { log_error "配置备份目录不存在：$src"; return 1; }
    mkdir -p "$cfgdir" 2>/dev/null || { log_error "无法创建配置目录：$cfgdir"; return 1; }
    mkdir -p "$BACKUP_ROOT" 2>/dev/null || { log_error "无法创建备份根目录：$BACKUP_ROOT"; return 1; }
    dest=$(mktemp -d "${BACKUP_ROOT}/self-update-rollback-config-$(date +%Y%m%d-%H%M%S)-XXXXXX" 2>/dev/null) \
        || { log_error "无法创建回滚配置备份目录：${BACKUP_ROOT}"; return 1; }
    chmod 700 "$dest" 2>/dev/null || true
    for f in "${files[@]}"; do
        [[ -f "$cfgdir/$f" ]] || continue
        install -m 600 -- "$cfgdir/$f" "$dest/$f" 2>/dev/null || {
            log_error "回滚前配置备份失败：$cfgdir/$f"
            return 1
        }
    done
    log_info "回滚前配置已备份：$dest"
    for f in "${files[@]}"; do
        [[ -f "$src/$f" ]] || continue
        install -m 600 -- "$src/$f" "$cfgdir/$f" 2>/dev/null || {
            log_error "恢复配置失败：$src/$f → $cfgdir/$f"
            return 1
        }
    done
    log_info "已恢复更新前配置：$src"
    return 0
}

ws_su_snapshot() {
    local old=$1 dir snap
    dir="${BACKUP_ROOT}/self-update"
    mkdir -p "$dir" 2>/dev/null || { log_error "无法创建代码快照目录：$dir"; return 1; }
    snap="$dir/oneghost-code-$old-$(date +%Y%m%d-%H%M%S).tar.gz"
    if ! ws_su_git_root archive --format=tar.gz -o "$snap" "$old" >>"${OG_LOG:-/dev/null}" 2>&1; then
        rm -f "$snap"
        log_error "代码快照失败：$snap"
        return 1
    fi
    chmod 600 "$snap" 2>/dev/null || true
    log_info "当前代码快照：$snap"
    printf '%s' "$snap"
}

# 用当前目录下的入口执行 refresh。self-update 合并代码后，当前进程仍持有旧函数，
# 因此必须启动子进程读取新代码；回滚同理。
ws_su_run_refresh() {
    local -a args=(refresh --no-progress)
    if [[ $CONFIG_FILE != "$OG_CONFIG_DIR/versions.conf" ]]; then
        args=(--config "$CONFIG_FILE" "${args[@]}")
    fi
    if ((${#OG_SET_KVS[@]})); then
        local kv
        for kv in "${OG_SET_KVS[@]}"; do
            args=(--set "$kv" "${args[@]}")
        done
    fi
    # 父进程（self-update）已持有 install 锁，子进程 refresh 跳过重复加锁。
    OG_REFRESH_LOCK_HELD=1 bash "$OG_ROOT/oneghost" "${args[@]}"
}

ws_self_update_apply() {
    local old oldshort snap cfg_backup out
    ws_su_git_ok || die '当前目录不是 git 仓库：离线包请解压新版后执行 refresh'
    # check 已完成 fetch / 目标解析，并把计划打印出来；这里只做执行前复核。
    OG_SU_APPLYING=1
    ws_self_update_check || die '升级检查未通过，未对系统做任何变更'

    out=$(ws_su_dirty)
    if [[ -n $out ]]; then
        ws_su_print_dirty "$out"
        die '工作区不干净，拒绝自动更新'
    fi
    if (( OG_SU_BEHIND == 0 )); then
        log_info '已是最新版本，无需更新'
        return 0
    fi
    if (( OG_SU_AHEAD > 0 )); then
        die "本地与远端分叉（本地领先 $OG_SU_AHEAD 个提交），拒绝自动更新"
    fi
    ws_su_verify_target "$OG_SU_TARGET" || die '目标提交/标签签名校验失败，已中止更新'
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将更新 $OG_SU_TARGET（$OG_SU_REMOTE_VER）并执行 refresh；本次不做任何变更"
        return 0
    fi
    if ! confirm "确认更新到 $OG_SU_TARGET（${OG_SU_REMOTE_VER:-未标注版本}）？"; then
        log_info '已取消，未对系统做任何变更'
        return 0
    fi

    ws_su_lock
    # self-update 会 merge + refresh，必须与 install/vhost/upgrade 共用互斥锁；
    # refresh 子进程靠 OG_REFRESH_LOCK_HELD=1 跳过二次加锁。
    ws_acquire_lock install OG_SU_INSTALL_LOCK_FD \
        || die '另一个安装/写操作正在执行，本次未做任何变更'
    old=$(ws_su_git rev-parse HEAD) || die '无法读取当前提交'
    oldshort=${old:0:7}

    if flag backup_db && declare -F db_backup_dump >/dev/null 2>&1; then
        log_step '更新前备份数据库（--backup-db）'
        db_backup_dump "$OG_BACKUP_DIR/db" '方案更新前数据库备份' \
            || die '数据库备份失败，已中止更新（代码未变更）'
    fi

    cfg_backup=$(ws_su_backup_config "$(dirname "$CONFIG_FILE")") \
        || die '配置备份失败，已中止更新（代码未变更）'
    snap=$(ws_su_snapshot "$old") || die '代码快照失败，已中止更新（代码未变更）'

    if ! out=$(ws_su_git merge --ff-only "$OG_SU_TARGET" 2>&1); then
        log_error 'git merge --ff-only 失败，代码未变更'
        [[ -n $out ]] && printf '%s\n' "$out" >> "${OG_LOG:-/dev/null}"
        ws_release_lock "${OG_SU_INSTALL_LOCK_FD:-}"
        return 1
    fi

    state_set self-update-prev "$old"
    state_set self-update-snapshot "$snap"
    state_set self-update-config-backup "$cfg_backup"
    state_set self-update-from "$oldshort"
    state_set self-update-to "$(ws_su_git rev-parse --short HEAD)"
    state_set self-update-at "$(date -Iseconds)"

    log_info "代码已更新：$oldshort → $(ws_su_git rev-parse --short HEAD)（VERSION $(ws_version_value)）"
    log_step '用新代码重建脚本托管的系统配置（refresh）'
    if ! ws_su_run_refresh; then
        log_error '代码已更新，但 refresh 失败；系统可能处于「新代码 + 旧托管配置」状态'
        log_error "排查后重跑：sudo bash $OG_ROOT/oneghost refresh"
        log_error "或回退代码：sudo bash $OG_ROOT/oneghost self-update --rollback"
        ws_release_lock "${OG_SU_INSTALL_LOCK_FD:-}"
        return 1
    fi
    log_info '方案更新完成（组件版本、站点 vhost、用户自定义配置均未改动）'
    ws_release_lock "${OG_SU_INSTALL_LOCK_FD:-}"
    return 0
}

ws_self_update_rollback() {
    local prev prevver dirty cfgdir cfg_backup
    ws_su_git_ok || die '当前目录不是 git 仓库，无法回滚'
    prev=$(state_get self-update-prev)
    if [[ -z $prev ]]; then
        die '没有可回滚的方案更新记录（只记录本命令执行过的自动更新）'
    fi
    ws_su_git cat-file -e "$prev^{commit}" 2>/dev/null \
        || die "回滚目标提交不存在：$prev（可能已被清理）"

    dirty=$(ws_su_dirty)
    if [[ -n $dirty ]]; then
        ws_su_print_dirty "$dirty"
        die '工作区不干净，拒绝回滚'
    fi

    prevver=$(ws_su_remote_version "$prev")
    printf '\n===== 回滚方案更新 =====\n'
    printf '  当前版本   %s\n' "$(ws_code_version)"
    printf '  回滚到     %s（%s）\n' "${prevver:-未标注版本}" "${prev:0:7}"
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info '[dry-run] 将执行 git reset --hard 并 refresh；本次不做任何变更'
        return 0
    fi
    if ! confirm '确认回滚代码并重建托管配置？'; then
        log_info '已取消，代码未变更'
        return 0
    fi

    ws_su_lock
    ws_acquire_lock install OG_SU_INSTALL_LOCK_FD \
        || die '另一个安装/写操作正在执行，本次未做任何变更'
    # 配置先恢复：代码 reset 之后如果 refresh 立刻读配置，必须读到更新前那一份。
    cfgdir=$(dirname "$CONFIG_FILE")
    cfg_backup=$(state_get self-update-config-backup)
    if [[ -n $cfg_backup ]]; then
        if ! ws_su_restore_config "$cfg_backup" "$cfgdir"; then
            die '配置恢复失败，代码未回退（当前配置仍在，可手工处理后重试）'
        fi
    else
        log_warn '未找到更新前的配置备份记录（可能是旧版本执行的更新）：本次只回滚代码'
    fi
    if ! ws_su_git reset --hard "$prev" >>"${OG_LOG:-/dev/null}" 2>&1; then
        die '回滚失败（git reset --hard）'
    fi
    rm -f "$STATE_DIR/state/$(state_key self-update-prev)"
    log_info "代码已回退：$(ws_code_version)"
    log_step '用回退后的代码重建托管配置（refresh）'
    if ! ws_su_run_refresh; then
        log_error '代码已回退，但 refresh 失败；请手工执行 refresh 并检查日志'
        ws_release_lock "${OG_SU_INSTALL_LOCK_FD:-}"
        return 1
    fi
    log_info '回滚完成'
    ws_release_lock "${OG_SU_INSTALL_LOCK_FD:-}"
    return 0
}

# ---------------------------------------------------------------------------
# refresh：只重建脚本托管的系统级配置
# ---------------------------------------------------------------------------
ws_refresh_php_versions() {
    local d b seen=' ' v
    for d in /etc/php/*/fpm; do
        [[ -d $d ]] || continue
        b=${d#/etc/php/}; b=${b%%/*}
        [[ -n $b ]] || continue
        case $seen in *" $b "*) continue ;; esac
        seen+="$b "
        printf '%s\n' "$b"
    done
    # RHEL 系 remi 只有一个 PHP 分支，且包名无版本后缀。
    if [[ -f /etc/php-fpm.conf || -d /etc/php-fpm.d ]]; then
        v=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null) || v=''
        if [[ -n $v ]]; then
            case $seen in *" $v "*) ;; *) printf '%s\n' "$v" ;; esac
        fi
    fi
    return 0
}

ws_refresh_php_branch() {
    local b=$1 fpm unit
    log_step "刷新 PHP ${b} 托管配置"
    php_configure "$b" ''
    case ${OS_FAMILY:-debian} in
        debian) fpm="php-fpm${b}" ;;
        *)      fpm=php-fpm ;;
    esac
    if command -v "$fpm" >/dev/null 2>&1; then
        if ! "$fpm" -t >>"${OG_LOG:-/dev/null}" 2>&1; then
            die "PHP ${b} 配置校验失败（$fpm -t），详见 ${OG_LOG:-日志}"
        fi
    fi
    unit=$(php_fpm_unit "$b")
    if has_systemd; then
        if systemctl is-active --quiet "$unit" 2>/dev/null; then
            systemctl reload "$unit" 2>/dev/null \
                || systemctl restart "$unit" 2>/dev/null \
                || log_warn "PHP-FPM 重载失败：$unit（请手工 systemctl status $unit）"
        else
            systemctl start "$unit" 2>/dev/null \
                || log_warn "PHP-FPM 启动失败：$unit（请手工 systemctl status $unit）"
        fi
    fi
    return 0
}

# 按状态记录重建所有「首行带托管标记」的站点 vhost。
# 只用于 refresh --vhosts：用户自建 / 已去掉标记的 vhost 不动。
ws_refresh_managed_vhosts() {
    local conf fd domain root phpver static pool rewrite rc=0
    if ! declare -F vhost_add >/dev/null 2>&1 || ! declare -F is_managed >/dev/null 2>&1; then
        log_warn '站点模块未加载，跳过托管 vhost 重建'
        return 1
    fi
    for conf in "$NGINX_VHOST_DIR"/*.conf; do
        [[ -f $conf ]] || continue
        is_managed "$conf" || continue
        fd=${conf##*/}; fd=${fd%.conf}
        domain=$(vhost_file_domain "$fd" 2>/dev/null || printf '%s' "$fd")
        root=$(state_get "vhost-${fd}-root" 2>/dev/null || printf '')
        if [[ -z $root ]]; then
            log_warn "跳过托管站点 ${domain}：没有根目录状态记录"
            continue
        fi
        phpver=$(state_get "vhost-${fd}-phpver" 2>/dev/null || printf '')
        [[ -n $phpver ]] || phpver=${PHP_VERSION_DEFAULT:-}
        static=$(state_get "vhost-${fd}-static" 2>/dev/null || printf '0')
        [[ $static == 0 || $static == 1 ]] || static=0
        pool=$(state_get "vhost-${fd}-php-pool" 2>/dev/null || printf 'yes')
        [[ $pool == yes || $pool == no ]] || pool=yes
        rewrite=$(state_get "vhost-${fd}-rewrite" 2>/dev/null || printf '')
        log_step "重建托管站点：$domain（PHP=${phpver}，静态=${static}，pool=${pool}，伪静态=${rewrite:-默认}）"
        if ! vhost_add "$domain" "$root" "$phpver" "$static" "$pool" "$rewrite"; then
            rc=1
            break
        fi
    done
    return "$rc"
}

ws_refresh() {
    local b nginx_present=0 php_found=0 cert_found=0 mark=0 vhost_note=''
    local refresh_desc='不安装组件、不改站点 vhost'
    if flag refresh_vhosts; then
        vhost_note='（含托管站点 vhost）'
        refresh_desc='不安装组件、重建托管站点 vhost'
    fi

    log_step "refresh：重建脚本托管的系统级配置（${refresh_desc}）"
    detect_os
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将执行 schema 迁移并重建 Nginx / PHP / systemd / 证书续期配置${vhost_note}；本次不做任何变更"
        return 0
    fi
    # 手动 refresh 与 install / vhost / upgrade 共用同一把锁；self-update 的
    # 子进程由父进程持锁，靠 OG_REFRESH_LOCK_HELD=1 跳过，避免自己锁死自己。
    if [[ ${OG_REFRESH_LOCK_HELD:-0} -ne 1 ]]; then
        ws_acquire_lock install OG_REFRESH_LOCK_FD \
            || die '另一个写操作正在执行，本次未做任何变更（稍后重跑即可）'
    fi
    # 新代码可能带来新的 schema 迁移；必须在重渲染配置之前执行。
    ws_schema_migrate || die '配置 schema 迁移失败'

    if [[ -x ${NGINX_BIN:-} ]] || command -v nginx >/dev/null 2>&1; then
        nginx_present=1
        log_step '刷新 Nginx 主配置 / snippets / systemd / 日志轮转'
        mark=${#OG_CHANGED_DST[@]}
        nginx_configure
        if ! nginx_test_and_reload; then
            # 先把本次写的主配置 / 单元 / 轮转文件还原，再按旧配置 reload。
            # 否则“新主配置 + 旧 vhost”会留在磁盘上，下次重启 Nginx 直接失败。
            rollback_since "$mark"
            nginx_test_and_reload || log_error '回滚后旧 Nginx 配置仍未通过校验，请手工检查'
            die 'Nginx 配置校验失败，已还原本次托管配置（详见日志）'
        fi
        if flag refresh_vhosts; then
            if ! ws_refresh_managed_vhosts; then
                rollback_since "$mark"
                nginx_test_and_reload || log_error '回滚后旧 Nginx 配置仍未通过校验，请手工检查'
                die '托管站点 vhost 重建失败，已还原本次写入（详见日志）'
            fi
        fi
    else
        log_info '未检测到 Nginx，跳过 Nginx 配置刷新'
    fi

    while IFS= read -r b; do
        [[ -n $b ]] || continue
        php_found=1
        ws_refresh_php_branch "$b"
    done < <(ws_refresh_php_versions)

    # refresh 严格限定在 Nginx / PHP / systemd / 证书配置：防火墙、SELinux、
    # sysctl、swap 属于系统基线，更新代码时顺带重放会改变正在运行的机器。
    # 需要时由用户显式设 OG_REFRESH_SYSTEM_BASELINE=1 或重跑 install。
    if [[ ${OG_REFRESH_SYSTEM_BASELINE:-0} -eq 1 ]]; then
        log_step 'refresh：按显式开关重建系统基线（防火墙 / SELinux / sysctl / swap）'
        if declare -F syssec_firewall_open_web >/dev/null 2>&1; then
            syssec_firewall_open_web || log_warn '防火墙放行检查未通过，请按提示手工处理'
        fi
        if declare -F syssec_selinux_apply >/dev/null 2>&1; then
            syssec_selinux_apply || log_warn 'SELinux 适配检查未通过，请按提示手工处理'
        fi
        if declare -F sysbase_apply_all >/dev/null 2>&1; then
            sysbase_apply_all || log_warn '系统基线配置失败；请检查 SYSCTL_TUNE / SWAP_SIZE / AUTO_SECURITY_UPDATES'
        fi
    else
        log_info 'refresh 不修改防火墙 / SELinux / sysctl / swap（需要时设 OG_REFRESH_SYSTEM_BASELINE=1）'
    fi

    if [[ -d $STATE_DIR/certs ]] && compgen -G "$STATE_DIR/certs/*" >/dev/null; then
        cert_found=1
        if declare -F https_install_renew_schedule >/dev/null 2>&1; then
            https_install_renew_schedule
        fi
    fi

    if declare -F ws_logrotate_install >/dev/null 2>&1; then
        log_step '刷新日志轮转规则'
        ws_logrotate_install || log_warn '日志轮转规则写入失败；请检查 /etc/logrotate.d/oneghost-core'
    fi
    if declare -F backup_install_schedule >/dev/null 2>&1; then
        log_step '刷新备份定时任务（systemd / cron）'
        backup_install_schedule || log_warn '备份定时任务配置失败；请检查 BACKUP_SCHEDULE / systemd / cron'
    fi
    if declare -F health_install_schedule >/dev/null 2>&1; then
        log_step '刷新健康检查定时任务（systemd）'
        health_install_schedule || log_warn '健康检查定时任务配置失败；请检查 HEALTH_SCHEDULE / systemd'
    fi

    if (( nginx_present == 0 )) && (( php_found == 0 )) && (( cert_found == 0 )); then
        log_warn '未检测到本脚本安装的组件，refresh 未重建任何配置'
    fi
    log_info "refresh 完成：托管系统配置${vhost_note}已重建；用户自定义文件、软件源未改动"
    ws_release_lock "${OG_REFRESH_LOCK_FD:-}"
    return 0
}
