#!/usr/bin/env bash
# ===========================================================================
# backup.sh —— 配置 / 数据库 / 站点备份、保留策略、定时任务与恢复
# ---------------------------------------------------------------------------
# 约定：
#   * 每次备份写入 BACKUP_ROOT/run-<时间戳>/，必须生成 .backup-meta 与
#     SHA256SUMS；缺少元数据的目录不会被 restore 接受；
#   * restore 只接受 BACKUP_ROOT 下由本脚本生成的 run-* 目录；
#   * restore 是破坏性动作：交互输入 yes，-y 必须配合 --force；
#     --dry-run 只打印计划，不创建目录、不导入数据。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] backup 模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi

_backup_meta_get() {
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

# 需要纳入配置备份的路径；只读、去重，不创建任何东西。
_backup_config_targets() {
    local -a t=()
    local f p
    for p in "$NGINX_CONF" "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR" \
             /etc/mysql /etc/my.cnf /etc/php /etc/postgresql \
             /var/lib/pgsql/data/pg_hba.conf /var/lib/pgsql/data/postgresql.conf \
             "${REDIS_SOURCE_CONF:-}" \
             /etc/oneghost "${STATE_DIR:-}" "${ACME_HOME:-}"; do
        [[ -n $p ]] && t+=("$p")
    done
    # 自定义 SSL_DIR / APP_ENV_DIR 可能不在 /etc/oneghost 下；默认位置已由上面覆盖。
    for p in "${SSL_DIR:-}" "${APP_ENV_DIR:-}"; do
        [[ -n $p ]] || continue
        case $p in /etc/oneghost|/etc/oneghost/*) continue ;; esac
        t+=("$p")
    done
    for f in /etc/systemd/system/nginx.service /etc/systemd/system/oneghost-*.service \
             /etc/cron.d/oneghost-* /etc/logrotate.d/oneghost-*; do
        [[ -e $f ]] && t+=("$f")
    done
    printf '%s\n' "${t[@]}" | awk '!seen[$0]++'
}

_backup_init_manifest() {
    mkdir -p -- "$OG_BACKUP_DIR" || return 1
    # 同一 run 目录可能已经有配置备份写过的清单：保留已有条目，不要用 > 覆盖。
    [[ -f $OG_BACKUP_DIR/MANIFEST.txt ]] && return 0
    {
        printf '# OneGhost 备份清单  %s\n' "$(date -Iseconds)"
        printf '# 原始路径\t->\t备份路径\n'
    } >"$OG_BACKUP_DIR/MANIFEST.txt" || return 1
}

_backup_sites_archive() {
    local out=$OG_BACKUP_DIR/sites.tar.gz
    local -a ex=() pats=()
    local x
    [[ -d $WEB_ROOT_BASE ]] || return 0
    # read -a 只按空白拆分，不做路径展开；全局 shopt nullglob 下
    # `for x in */cache/*` 会被展开成零个词，导致排除规则静默丢失。
    read -r -a pats <<<"${BACKUP_SITE_EXCLUDES:-}"
    for x in "${pats[@]}"; do
        [[ -n $x ]] || continue
        ex+=("--exclude=$x")
        case $x in
            ./*) ;;
            *) ex+=("--exclude=./$x") ;;
        esac
    done
    local rc=0
    if ((${#ex[@]})); then
        tar -czf "$out" -C "$WEB_ROOT_BASE" "${ex[@]}" . >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
    else
        tar -czf "$out" -C "$WEB_ROOT_BASE" . >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
    fi
    if (( rc != 0 )); then
        log_error "站点目录打包失败（tar 退出码 $rc）：$WEB_ROOT_BASE"
        rm -f -- "$out"
        return 1
    fi
    [[ -s $out ]] || { rm -f -- "$out"; return 1; }
    printf '%s' "$out"
}

_backup_write_meta() {
    local kind=$1 db_file=${2:-} pg_file=${3:-} sites_file=${4:-} count
    count=$(awk -F'\t' '!/^#/ && NF >= 3 { n++ } END { print n + 0 }' \
        "$OG_BACKUP_DIR/MANIFEST.txt" 2>/dev/null || printf '0')
    cat >"$OG_BACKUP_DIR/.backup-meta" <<EOF
BACKUP_FORMAT=1
BACKUP_CREATED_AT="$(date -Iseconds)"
BACKUP_KIND="$kind"
BACKUP_HOST="$(hostname 2>/dev/null || printf 'unknown')"
BACKUP_CONFIG_COUNT="$count"
BACKUP_DB_FILE="$db_file"
BACKUP_PG_FILE="$pg_file"
BACKUP_SITES_FILE="$sites_file"
BACKUP_INCLUDE_SITES="${BACKUP_INCLUDE_SITES:-no}"
BACKUP_INCLUDE_CREDS="${BACKUP_INCLUDE_CREDS:-no}"
EOF
}

# 可选备份钩子：BACKUP_DIR / BACKUP_ROOT 作为环境变量导出，命令串由 root 配置文件提供。
# 返回值直接作为备份成败依据，避免离站 / 加密失败被静默忽略。
_backup_run_hook() {
    local label=$1 cmd=${2:-} rc=0
    [[ -n $cmd ]] || return 0
    log_info "执行备份${label}钩子"
    (
        export BACKUP_DIR="$OG_BACKUP_DIR"
        export BACKUP_ROOT="${BACKUP_ROOT:-}"
        bash -c "$cmd"
    ) >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
    if (( rc != 0 )); then
        log_error "备份${label}钩子失败（退出码 $rc）：请检查配置与 ${OG_LOG:-日志}"
        return 1
    fi
    log_info "备份${label}钩子完成"
    return 0
}

_backup_write_checksums() {
    local dir=$OG_BACKUP_DIR
    (
        cd "$dir" || exit 1
        find . -type f ! -name SHA256SUMS -print0 2>/dev/null \
            | sort -z \
            | while IFS= read -r -d '' f; do
                  sha256sum -- "$f" || exit 1
              done >SHA256SUMS
    ) || return 1
    [[ -s $dir/SHA256SUMS ]]
}

# 备份里可能含 my.cnf、debian.cnf 等凭据：目录 700，清单 / 元数据 / 哈希 / 数据库 / 站点 600。
# 配置副本本身不递归改权限，保证 restore 回写时保留原文件模式。
_backup_harden_perms() {
    local db_file=${1:-} pg_file=${2:-} sites_file=${3:-}
    [[ -d ${OG_BACKUP_DIR:-} ]] || return 0
    chmod 700 -- "$OG_BACKUP_DIR" 2>/dev/null || true
    chmod 600 -- "$OG_BACKUP_DIR/MANIFEST.txt" "$OG_BACKUP_DIR/.backup-meta" \
        "$OG_BACKUP_DIR/SHA256SUMS" 2>/dev/null || true
    [[ -n $db_file && -f $OG_BACKUP_DIR/$db_file ]] && \
        chmod 600 -- "$OG_BACKUP_DIR/$db_file" 2>/dev/null || true
    [[ -n $pg_file && -f $OG_BACKUP_DIR/$pg_file ]] && \
        chmod 600 -- "$OG_BACKUP_DIR/$pg_file" 2>/dev/null || true
    [[ -n $sites_file && -f $OG_BACKUP_DIR/$sites_file ]] && \
        chmod 600 -- "$OG_BACKUP_DIR/$sites_file" 2>/dev/null || true
    [[ -f $OG_BACKUP_DIR/db/root-credentials ]] && \
        chmod 600 -- "$OG_BACKUP_DIR/db/root-credentials" 2>/dev/null || true
}

# 生成一次备份；BACKUP_KIND / BACKUP_INCLUDE_SITES / BACKUP_SKIP_DB /
# BACKUP_SKIP_CONFIG 由调用方按需覆盖。
backup_create() {
    local kind=${BACKUP_KIND:-manual} db_file='' pg_file='' sites_file='' p
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        local sites_desc=''
        is_true "${BACKUP_INCLUDE_SITES:-no}" && sites_desc=' / 站点'
        log_info "[dry-run] 将备份配置 / 数据库 / PostgreSQL${sites_desc}到 ${BACKUP_ROOT:-备份目录}/run-<时间戳>"
        return 0
    fi
    _backup_init_manifest || { log_error "无法初始化备份目录：$OG_BACKUP_DIR"; return 1; }

    if ! is_true "${BACKUP_SKIP_CONFIG:-no}"; then
        while IFS= read -r p; do
            [[ -n $p && -e $p ]] || continue
            backup_path "$p" >/dev/null || return 1
        done < <(_backup_config_targets)
    fi

    if ! is_true "${BACKUP_SKIP_DB:-no}"; then
        if ! db_backup_dump "$OG_BACKUP_DIR/db" '数据库备份'; then
            log_error '数据库备份失败；配置备份保留在当前目录，但本次备份不完整'
            return 1
        fi
        db_file=${DB_BACKUP_LAST_FILE:-}
        [[ -n $db_file ]] && db_file=${db_file#"$OG_BACKUP_DIR"/}
        # root 凭据与数据库备份绑定：恢复配置时不会拿别的主机密码覆盖本机凭据。
        # 默认不把凭据复制进备份（BACKUP_INCLUDE_CREDS=no）；需要时显式开启。
        if [[ -n $db_file ]] && is_true "${BACKUP_INCLUDE_CREDS:-no}" \
           && declare -F db_cred_file >/dev/null 2>&1; then
            local cred=''
            cred=$(db_cred_file 2>/dev/null || printf '')
            if [[ -n $cred && -f $cred ]]; then
                mkdir -p -- "$OG_BACKUP_DIR/db" || return 1
                cp -a -- "$cred" "$OG_BACKUP_DIR/db/root-credentials" || {
                    log_error "备份数据库 root 凭据失败：$cred"
                    return 1
                }
                chmod 600 -- "$OG_BACKUP_DIR/db/root-credentials" 2>/dev/null || true
            fi
        elif [[ -n $db_file ]]; then
            log_info '备份未包含数据库 root 凭据（BACKUP_INCLUDE_CREDS=no）'
        fi
        if declare -F postgresql_backup_dump >/dev/null 2>&1; then
            if ! postgresql_backup_dump "$OG_BACKUP_DIR/pg" 'PostgreSQL 备份'; then
                if declare -F postgresql_managed >/dev/null 2>&1 && postgresql_managed; then
                    log_error 'PostgreSQL 备份失败；本次备份不完整（配置备份已保留）'
                    return 1
                fi
                log_warn 'PostgreSQL 备份失败（非本脚本托管，继续备份其余内容）'
            fi
            pg_file=${PG_BACKUP_LAST_FILE:-}
            [[ -n $pg_file ]] && pg_file=${pg_file#"$OG_BACKUP_DIR"/}
        fi
    fi

    if is_true "${BACKUP_INCLUDE_SITES:-no}"; then
        sites_file=$(_backup_sites_archive) || {
            log_error "站点目录备份失败：$WEB_ROOT_BASE"
            return 1
        }
        sites_file=${sites_file#"$OG_BACKUP_DIR"/}
    fi

    _backup_write_meta "$kind" "$db_file" "$pg_file" "$sites_file" || return 1
    _backup_write_checksums || {
        log_error '生成备份校验文件失败'
        return 1
    }
    _backup_harden_perms "$db_file" "$pg_file" "$sites_file"
    if ! _backup_run_hook '加密' "${BACKUP_ENCRYPT_CMD:-}"; then
        log_error '本次备份未完成加密钩子；目录保留但不应视为完整离站备份'
        return 1
    fi
    if [[ -n ${BACKUP_ENCRYPT_CMD:-} ]]; then
        _backup_write_checksums || {
            log_error '加密钩子后重新生成校验文件失败'
            return 1
        }
    fi
    if ! _backup_run_hook '离站' "${BACKUP_OFFSITE_CMD:-}"; then
        log_error '本次备份未完成离站钩子；本地备份保留，请修复后重跑'
        return 1
    fi
    return 0
}

# 保留策略：先按天数，再按份数；只处理 BACKUP_ROOT/run-*，且不删本次目录。
backup_prune() {
    local days=${BACKUP_KEEP_DAYS:-7} count=${BACKUP_KEEP_COUNT:-14} d i n
    [[ $days =~ ^[0-9]+$ ]] || days=0
    [[ $count =~ ^[0-9]+$ ]] || count=0
    local -a dirs=()

    if ((days > 0)); then
        while IFS= read -r -d '' d; do
            [[ -n $d && $d != "${OG_BACKUP_DIR:-}" ]] || continue
            case $d in "$BACKUP_ROOT"/run-*) ;;
                *) continue ;;
            esac
            log_info "清理过期备份（超过 ${days} 天）：$d"
            rm -rf -- "$d"
        done < <(find "$BACKUP_ROOT" -maxdepth 1 -type d -name 'run-*' -mtime "+$days" -print0 2>/dev/null)
    fi

    ((count > 0)) || return 0
    # 只统计完整备份：每次写操作都会创建一个 run-* 回滚目录（没有 .backup-meta），
    # 把它们算进份数会把真正的备份挤掉。没有元数据的目录交给按天清理。
    while IFS= read -r d; do
        [[ -n $d && -f $d/.backup-meta ]] || continue
        dirs+=("$d")
    done < <(find "$BACKUP_ROOT" -maxdepth 1 -type d -name 'run-*' -print 2>/dev/null | sort -r)
    n=${#dirs[@]}
    for ((i = count; i < n; i++)); do
        d=${dirs[$i]}
        [[ -n $d && $d != "${OG_BACKUP_DIR:-}" ]] || continue
        case $d in "$BACKUP_ROOT"/run-*) ;;
            *) continue ;;
        esac
        log_info "清理超出保留份数的备份：$d"
        rm -rf -- "$d"
    done
    return 0
}

# ---------------------------------------------------------------------------
# 定时备份：systemd timer 优先，cron 兜底
# ---------------------------------------------------------------------------
_backup_oncalendar() {
    local v=''
    if [[ ${BACKUP_TIME:-} =~ ^[0-9]{1,2}:[0-9]{2}$ ]]; then
        [[ ${BACKUP_TIME} =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]] \
            && v="*-*-* ${BASH_REMATCH[1]}:${BASH_REMATCH[2]}:00"
    elif [[ -z ${BACKUP_TIME:-} ]]; then
        v='*-*-* 02:40:00'
    else
        v=${BACKUP_TIME}
    fi
    [[ -n $v ]] || v='*-*-* 02:40:00'
    if ws_valid_oncalendar "$v"; then
        printf '%s' "$v"
    else
        log_warn "BACKUP_TIME 不是合法的 OnCalendar / HH:MM：${BACKUP_TIME:-}，回退为 02:40"
        printf '%s' '*-*-* 02:40:00'
    fi
}

backup_remove_schedule() {
    local unitd=${BACKUP_UNIT_DIR:-/etc/systemd/system} cronf=${BACKUP_CRON_FILE:-/etc/cron.d/oneghost-backup} changed=0
    if [[ -f $unitd/oneghost-backup.timer || -f $unitd/oneghost-backup.service ]]; then
        if has_systemd; then
            run_nofail systemctl disable --now oneghost-backup.timer || true
            run_nofail systemctl stop oneghost-backup.service || true
        fi
        rm -f -- "$unitd/oneghost-backup.timer" "$unitd/oneghost-backup.service"
        changed=1
    fi
    [[ -f $cronf ]] && { rm -f -- "$cronf"; changed=1; }
    if ((changed == 1)); then
        has_systemd && run_nofail systemctl daemon-reload || true
        log_info '已移除脚本托管的备份定时任务'
    fi
    return 0
}

backup_install_schedule() {
    local cfg=${CONFIG_FILE:-$OG_CONFIG_DIR/versions.conf} svc tmp rh=2 rmin=40
    local unitd=${BACKUP_UNIT_DIR:-/etc/systemd/system} cronf=${BACKUP_CRON_FILE:-/etc/cron.d/oneghost-backup}
    if [[ -f $cfg ]]; then
        cfg=$(readlink -f -- "$cfg" 2>/dev/null || printf '%s' "$cfg")
    fi
    if ! is_true "${BACKUP_SCHEDULE:-no}"; then
        backup_remove_schedule
        log_info '备份定时任务：已关闭（BACKUP_SCHEDULE=no）'
        return 0
    fi

    if has_systemd; then
        local rdelay=${BACKUP_RANDOM_DELAY:-30m}
        if ! ws_valid_timespan "$rdelay"; then
            log_warn "BACKUP_RANDOM_DELAY 不是合法时间跨度：${BACKUP_RANDOM_DELAY:-}，回退为 30m"
            rdelay=30m
        fi
        # 同一台机器只能有一种调度：旧的 cron 不删会和 timer 双跑
        if [[ -f $cronf ]]; then
            rm -f -- "$cronf" && log_info "已移除旧的备份 cron 任务：$cronf"
        fi
        tmp=$(mktemp) || return 1
        cat >"$tmp" <<EOF
# Managed by oneghost — DO NOT EDIT
[Unit]
Description=OneGhost scheduled backup
After=network-online.target

[Service]
Type=oneshot
Environment=BACKUP_KIND=scheduled
ExecStart=/bin/bash $(ws_systemd_quote "$OG_ROOT/oneghost") backup --config $(ws_systemd_quote "$cfg") --no-progress
EOF
        safe_install "$tmp" "$unitd/oneghost-backup.service" 0644 || [[ $? -eq 3 ]] || { rm -f "$tmp"; return 1; }
        rm -f "$tmp"

        tmp=$(mktemp) || return 1
        cat >"$tmp" <<EOF
# Managed by oneghost — DO NOT EDIT
[Unit]
Description=Schedule OneGhost backup

[Timer]
OnCalendar=$(_backup_oncalendar)
RandomizedDelaySec=$rdelay
Persistent=true
Unit=oneghost-backup.service

[Install]
WantedBy=timers.target
EOF
        safe_install "$tmp" "$unitd/oneghost-backup.timer" 0644 || [[ $? -eq 3 ]] || { rm -f "$tmp"; return 1; }
        rm -f "$tmp"
        run_nofail systemctl daemon-reload || true
        if run_nofail ws_systemctl_mutate enable --now oneghost-backup.timer; then
            log_info "备份定时任务已启用（systemd timer，每日按 ${BACKUP_TIME} 执行）"
        else
            log_warn '备份 timer 启用失败：请手工 systemctl status oneghost-backup.timer'
        fi
        return 0
    fi

    # cron 兜底：先摘掉旧的 systemd timer，避免 timer + cron 双跑
    if [[ -f $unitd/oneghost-backup.timer || -f $unitd/oneghost-backup.service ]]; then
        has_systemd && run_nofail systemctl disable --now oneghost-backup.timer || true
        rm -f -- "$unitd/oneghost-backup.timer" "$unitd/oneghost-backup.service"
        has_systemd && run_nofail systemctl daemon-reload || true
        log_info '已移除旧的备份 systemd timer，改用 cron 调度'
    fi
    # 从 OnCalendar / HH:MM 里取时间
    if [[ ${BACKUP_TIME:-} =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]]; then
        rh=$((10#${BASH_REMATCH[1]})); rmin=$((10#${BASH_REMATCH[2]}))
    elif [[ -n ${BACKUP_TIME:-} ]]; then
        log_warn "BACKUP_TIME 不是合法的 HH:MM：${BACKUP_TIME}，cron 回退为 02:40"
    fi
    tmp=$(mktemp) || return 1
    printf '# Managed by oneghost — DO NOT EDIT\n%d %d * * * root env BACKUP_KIND=scheduled /bin/bash %s/oneghost backup --config %s --no-progress\n' \
        "$rmin" "$rh" "$(ws_cron_quote "$OG_ROOT")/oneghost" "$(ws_cron_quote "$cfg")" >"$tmp"
    safe_install "$tmp" "$cronf" 0644 || [[ $? -eq 3 ]] || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    if command -v crond >/dev/null 2>&1 || command -v cron >/dev/null 2>&1; then
        log_info "备份定时任务已启用（cron，每日 ${rh}:$(printf '%02d' "$rmin")）"
    else
        log_warn "已写入 /etc/cron.d/oneghost-backup，但未检测到 cron 守护进程：请安装 cron 后重启服务"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 手动 / 定时备份入口
# ---------------------------------------------------------------------------
# 备份 / 恢复共用一个锁：timer 与手动备份、恢复与备份不能同时写同一份数据。
_backup_lock_file() {
    printf '%s' "${BACKUP_LOCK_FILE:-${STATE_DIR:-${TMPDIR:-/tmp}}/oneghost-backup.lock}"
}

do_backup() {
    local lock rc=0 lock_fd
    # dry-run 零写入：锁文件也不创建
    if [[ ${DRY_RUN:-0} -eq 1 ]] || ! command -v flock >/dev/null 2>&1; then
        _do_backup_locked
        return $?
    fi
    lock=$(_backup_lock_file)
    mkdir -p -- "$(dirname -- "$lock")" 2>/dev/null || true
    exec {lock_fd}>"$lock" || return 1
    if ! flock -n "$lock_fd"; then
        log_warn "已有备份 / 恢复任务在运行（锁：$lock），跳过本次备份"
        exec {lock_fd}>&-
        # 定时任务下一天还会再跑；手动执行的跳过必须让用户看到失败退出码
        [[ ${BACKUP_KIND:-manual} == scheduled ]] && return 0
        return 1
    fi
    _do_backup_locked
    rc=$?
    exec {lock_fd}>&-
    return $rc
}

_do_backup_locked() {
    local kind=${BACKUP_KIND:-manual} sites_desc=''
    if is_true "${BACKUP_INCLUDE_SITES:-no}"; then sites_desc=' / 站点'; fi
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将备份配置 / 数据库${sites_desc}；按 ${BACKUP_KEEP_DAYS:-7} 天 / ${BACKUP_KEEP_COUNT:-14} 份保留"
        return 0
    fi
    progress_init 2
    progress_step '备份配置 / 数据库 / 站点'
    log_step "开始${kind}备份（配置、数据库、站点按配置）"
    if ! backup_create; then
        if declare -F notify_send >/dev/null 2>&1 && [[ $kind == scheduled ]]; then
            notify_send FAILURE 'OneGhost 自动备份失败' \
                "备份目录：${OG_BACKUP_DIR:-未生成}
请查看日志：${OG_LOG:-未初始化}" 'backup-fail' || true
        fi
        die '备份失败；请查看日志后重试'
    fi
    progress_step '清理过期备份'
    backup_prune || log_warn '备份清理失败；旧备份保留，请手工检查'
    progress_finish
    log_info "备份清单：$OG_BACKUP_DIR/MANIFEST.txt"
    log_info "备份校验：$OG_BACKUP_DIR/SHA256SUMS"
}

# ---------------------------------------------------------------------------
# 恢复
# ---------------------------------------------------------------------------
_restore_latest_dir() {
    local d latest=''
    for d in "$BACKUP_ROOT"/run-*; do
        [[ -d $d && -f $d/.backup-meta ]] || continue
        [[ -z $latest || $d > $latest ]] && latest=$d
    done
    [[ -n $latest ]] || return 1
    printf '%s' "$latest"
}

# 配置恢复的目标路径白名单：只允许本脚本会备份 / 管理的系统配置位置，
# 以及当前配置里显式指定的站点 / 状态 / 证书目录。MANIFEST 是外部输入，
# 不能凭里面的 /etc/shadow 或 ../ 就把文件写到任意位置。
#
# 维护须知：这里必须覆盖 _backup_config_targets 的每一项，以及脚本自身会
# safe_install / backup_path 的系统路径（软件源、GPG 公钥、systemd 单元、
# Redis / memcached 配置……）。漏一条的后果不是「更安全」，而是恢复时那条
# 记录被拒、备份白做——所以新增写入点时必须同步加白名单。
_restore_path_allowed() {
    local p=${1:-} real d rd
    [[ -n $p ]] || return 1
    case $p in
        /*) : ;;
        *) return 1 ;;
    esac
    real=$(realpath -m -- "$p" 2>/dev/null) || real=$p
    # 明确禁止：即使落在下面的目录里，也绝不能由 MANIFEST 覆盖。
    case $real in
        /etc/shadow|/etc/shadow-|/etc/gshadow|/etc/gshadow-|/etc/passwd|/etc/group|\
        /etc/sudoers|/etc/sudoers.d|/etc/sudoers.d/*|/etc/ssh/*)
            return 1 ;;
    esac
    case $real in
        /etc/nginx|/etc/nginx/*|/etc/php|/etc/php/*|/etc/php-fpm.d|/etc/php-fpm.d/*|\
        /etc/php.ini|/etc/php.ini.*|/etc/mysql|/etc/mysql/*|\
        /etc/my.cnf|/etc/my.cnf.d|/etc/my.cnf.d/*|/etc/php.d|/etc/php.d/*|\
        /etc/postgresql|/etc/postgresql/*|\
        /var/lib/pgsql/data/pg_hba.conf|/var/lib/pgsql/data/postgresql.conf|\
        /etc/oneghost|/etc/oneghost/*|\
        /etc/systemd/system/nginx.service|/etc/systemd/system/oneghost-*.service|\
        /etc/systemd/system/oneghost-*.timer|/etc/systemd/system/oneghost-*.service.d/*|\
        /etc/systemd/system/memcached.service.d/*|/etc/systemd/system/dnf-automatic.service.d/*|\
        /etc/cron.d/oneghost-*|/etc/logrotate.d/oneghost-*|\
        /etc/sysctl.d/99-oneghost.conf|/etc/apt/apt.conf.d/99-oneghost-security|\
        /etc/security/limits.d/oneghost-*|\
        /etc/yum.repos.d/oneghost-*|/etc/yum.repos.d/remi.repo|/etc/yum.repos.d/remi-modular.repo|\
        /etc/apt/sources.list.d/oneghost-*.list|/etc/apt/sources.list.d/mariadb.list|\
        /etc/apt/keyrings/*mariadb*|/etc/apt/keyrings/*mysql*|/etc/apt/keyrings/*oneghost*|\
        /etc/pki/rpm-gpg/RPM-GPG-KEY-*|/etc/pki/rpm-gpg/MariaDB-Server-GPG-KEY|\
        /etc/redis/oneghost.conf|/etc/redis/redis.conf|/etc/redis.conf|\
        /etc/valkey/valkey.conf|/etc/memcached.conf|/etc/sysconfig/memcached|\
        /etc/fail2ban/jail.d/99-oneghost.local|/etc/fail2ban/jail.local)
            return 0 ;;
    esac
    for d in "${NGINX_VHOST_DIR:-}" "${NGINX_SNIPPET_DIR:-}" "${STATE_DIR:-}" \
             "${ACME_HOME:-}" "${SSL_DIR:-}" "${APP_ENV_DIR:-}"; do
        [[ -n $d ]] || continue
        rd=$(realpath -m -- "$d" 2>/dev/null) || rd=$d
        [[ $real == "$rd" || $real == "$rd"/* ]] && return 0
    done
    for d in "${NGINX_CONF:-}" "${REDIS_SOURCE_CONF:-}"; do
        [[ -n $d ]] || continue
        rd=$(realpath -m -- "$d" 2>/dev/null) || rd=$d
        [[ $real == "$rd" ]] && return 0
    done
    return 1
}

# 校验一条 MANIFEST 记录：目标在白名单内，来源必须在本次备份目录内且不是符号链接。
# 成功时把规范化后的目标路径写到 stdout。
_restore_manifest_entry() {
    local dir=${1:-} orig=${2:-} bak=${3:-} realdir realorig realbak
    realdir=$(realpath -m -- "$dir" 2>/dev/null) || realdir=$dir
    realbak=$(realpath -m -- "$bak" 2>/dev/null) || realbak=$bak
    case $realbak in
        "$realdir"/*) : ;;
        *) log_error "MANIFEST 来源不在备份目录内：$bak"; return 1 ;;
    esac
    [[ ! -L $bak ]] || { log_error "MANIFEST 来源是符号链接，拒绝恢复：$bak"; return 1; }
    realorig=$(realpath -m -- "$orig" 2>/dev/null) || realorig=$orig
    _restore_path_allowed "$realorig" \
        || { log_error "MANIFEST 目标不在托管白名单内：$orig"; return 1; }
    printf '%s' "$realorig"
}

_restore_validate() {
    local dir=$1 root fmt db_file pg_file sites_file
    root=$(readlink -f -- "$BACKUP_ROOT" 2>/dev/null || printf '%s' "$BACKUP_ROOT")
    case $dir in "$root"/run-*) ;;
        *) log_error "恢复源必须位于 ${BACKUP_ROOT}/run-*：$dir"; return 1 ;;
    esac
    [[ -d $dir ]] || { log_error "备份目录不存在：$dir"; return 1; }
    [[ -f $dir/.backup-meta ]] || { log_error "缺少 .backup-meta，不是完整备份：$dir"; return 1; }
    fmt=$(_backup_meta_get "$dir/.backup-meta" BACKUP_FORMAT || printf '')
    [[ $fmt == 1 ]] || { log_error "备份格式不支持：${fmt:-未知}"; return 1; }
    if [[ -f $dir/SHA256SUMS ]]; then
        ( cd "$dir" && sha256sum -c SHA256SUMS >/dev/null 2>&1 ) \
            || { log_error "备份校验失败（SHA256SUMS 不匹配）：$dir"; return 1; }
    elif [[ ${FORCE:-0} -ne 1 ]]; then
        log_error "备份缺少 SHA256SUMS，拒绝恢复：$dir（如确认来源可信，可加 --force）"
        return 1
    else
        log_warn '备份缺少 SHA256SUMS：--force 已放行，但无法校验完整性'
    fi
    db_file=$(_backup_meta_get "$dir/.backup-meta" BACKUP_DB_FILE || printf '')
    if [[ -n $db_file ]]; then
        [[ -f $dir/$db_file ]] || { log_error "数据库备份文件缺失：$dir/$db_file"; return 1; }
        gzip -t "$dir/$db_file" 2>/dev/null \
            || { log_error "数据库备份 gzip 校验失败：$dir/$db_file"; return 1; }
    fi
    pg_file=$(_backup_meta_get "$dir/.backup-meta" BACKUP_PG_FILE || printf '')
    if [[ -n $pg_file ]]; then
        [[ -f $dir/$pg_file ]] || { log_error "PostgreSQL 备份文件缺失：$dir/$pg_file"; return 1; }
        gzip -t "$dir/$pg_file" 2>/dev/null \
            || { log_error "PostgreSQL 备份 gzip 校验失败：$dir/$pg_file"; return 1; }
    fi
    sites_file=$(_backup_meta_get "$dir/.backup-meta" BACKUP_SITES_FILE || printf '')
    if [[ -n $sites_file ]]; then
        [[ -f $dir/$sites_file ]] || { log_error "站点备份文件缺失：$dir/$sites_file"; return 1; }
        tar tzf "$dir/$sites_file" >/dev/null 2>&1 \
            || { log_error "站点备份 tar 校验失败：$dir/$sites_file"; return 1; }
    fi
    printf '%s' "$dir"
}

_restore_print_plan() {
    local dir=$1 only=$2 meta="$1/.backup-meta" db_file pg_file sites_file
    db_file=$(_backup_meta_get "$meta" BACKUP_DB_FILE || printf '')
    pg_file=$(_backup_meta_get "$meta" BACKUP_PG_FILE || printf '')
    sites_file=$(_backup_meta_get "$meta" BACKUP_SITES_FILE || printf '')
    printf '\n===== 恢复计划 =====\n'
    printf '  源备份    ：%s\n' "$dir"
    printf '  生成时间  ：%s\n' "$(_backup_meta_get "$meta" BACKUP_CREATED_AT || printf '未知')"
    printf '  备份类型  ：%s\n' "$(_backup_meta_get "$meta" BACKUP_KIND || printf '未知')"
    printf '  恢复范围  ：%s\n' "$only"
    [[ -n $db_file ]] && printf '  数据库    ：%s\n' "$db_file"
    [[ -n $pg_file ]] && printf '  PostgreSQL：%s\n' "$pg_file"
    [[ -n $sites_file ]] && printf '  站点归档  ：%s\n' "$sites_file"
    printf '  配置条目  ：%s\n' "$(_backup_meta_get "$meta" BACKUP_CONFIG_COUNT || printf '0')"
    printf '  恢复前会先做一份安全备份（当前配置 / 数据库 / PostgreSQL / 站点）。\n'
}

_restore_confirm() {
    local ans
    if ((ASSUME_YES)) && ((FORCE)); then
        log_warn '--yes --force：跳过恢复确认（会覆盖当前数据）'
        return 0
    fi
    if ((ASSUME_YES)); then
        log_warn '-y 不足以跳过恢复确认：请追加 --force，或去掉 -y 后手工输入 yes'
    fi
    read -r -p "输入 yes 确认恢复（会覆盖当前数据）：" ans || true
    [[ ${ans,,} == yes ]]
}

_restore_copy_path() {
    local from=$1 to=$2
    if [[ -d $from ]]; then
        mkdir -p -- "$to" || return 1
        cp -a -- "$from/." "$to/" || return 1
    else
        mkdir -p -- "$(dirname "$to")" || return 1
        cp -a -- "$from" "$to" || return 1
    fi
}

# 从备份目录的 MANIFEST 恢复配置；恢复前的当前文件复制到安全目录，供校验失败回滚。
#
# 单条记录被拒（不在白名单 / 来源在备份目录外 / 是符号链接）只跳过这一条并计入
# 失败数，不再 `return 1` 中断整轮：否则 MANIFEST 里只要有一条旧版本遗留的路径，
# 前面几条已经覆盖、后面几条还没处理，配置就停在一半新一半旧的状态——比漏恢复
# 更糟。真正的复制错误（mkfs/cp 失败）仍然中止并返回 1。
# 返回 0 = 全部成功（或没有记录）；1 = 有跳过项或复制失败。
_restore_config_apply() {
    local dir=$1 safety=$2 line orig arrow bak rel realorig skipped=0
    while IFS=$'\t' read -r orig arrow bak; do
        [[ -n $orig && $orig != \#* && $arrow == '->' && -n $bak ]] || continue
        [[ -e $bak ]] || continue
        if ! realorig=$(_restore_manifest_entry "$dir" "$orig" "$bak"); then
            log_warn "跳过一条备份记录（未通过校验）：$orig"
            skipped=$((skipped + 1))
            continue
        fi
        orig=$realorig
        rel=${orig#/}; rel=${rel//\//__}
        if [[ -e $orig ]]; then
            mkdir -p -- "$safety" || return 1
            cp -a -- "$orig" "$safety/$rel" || return 1
        fi
        _restore_copy_path "$bak" "$orig" || return 1
    done <"$dir/MANIFEST.txt"
    if (( skipped > 0 )); then
        log_error "有 $skipped 条配置未恢复（被校验拒绝，见上面的 [WARN]）"
        return 1
    fi
    return 0
}

_restore_config_rollback() {
    local dir=$1 safety=$2 orig arrow bak rel realorig
    while IFS=$'\t' read -r orig arrow bak; do
        [[ -n $orig && $orig != \#* && $arrow == '->' && -n $bak ]] || continue
        realorig=$(_restore_manifest_entry "$dir" "$orig" "$bak") || continue
        orig=$realorig
        rel=${orig#/}; rel=${rel//\//__}
        [[ -e $safety/$rel ]] || continue
        _restore_copy_path "$safety/$rel" "$orig" || return 1
    done <"$dir/MANIFEST.txt"
}

_restore_db_apply() {
    local file=$1 pass client
    client=$(db_client_bin) || client=''
    [[ -n $client ]] || { log_error '找不到 mysql / mariadb 客户端，无法恢复数据库'; return 1; }
    pass=$(db_cred_password 2>/dev/null || printf '')
    log_info "导入数据库备份：$file"
    # dump 里含 mysql 系统库时权限表会被覆盖，必须 FLUSH PRIVILEGES 才会立即生效
    if [[ -n $pass ]]; then
        if ! { gzip -dc -- "$file"; printf '\nFLUSH PRIVILEGES;\n'; } \
                | MYSQL_PWD=$pass "$client" --protocol=tcp -h127.0.0.1 \
                    -P "${DB_PORT:-3306}" -uroot --default-character-set=utf8mb4; then
            log_error '数据库恢复失败（TCP 凭据）'
            return 1
        fi
    else
        if ! { gzip -dc -- "$file"; printf '\nFLUSH PRIVILEGES;\n'; } \
                | "$client" $(db_socket_opt) --protocol=socket \
                    -uroot --default-character-set=utf8mb4; then
            log_error '数据库恢复失败（socket）'
            return 1
        fi
    fi
    db_wait_ready 10 || log_warn '导入完成后数据库尚未就绪，请检查服务状态'
}

_restore_sites_apply() {
    local file=$1 rc=0
    mkdir -p -- "$WEB_ROOT_BASE" || return 1
    ws_tar_validate "$file"; rc=$?
    if (( rc == 1 )); then
        log_error "站点归档包含绝对路径或 .. 成员，拒绝解包：$file"
        return 1
    fi
    if (( rc == 2 )); then
        log_error "站点归档解压失败（tar 校验失败）：$file"
        return 1
    fi
    log_info "解压站点归档：$file → $WEB_ROOT_BASE"
    tar -xzf "$file" -C "$WEB_ROOT_BASE" --no-same-owner --no-same-permissions \
        >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
    (( rc == 0 )) || { log_error "站点归档解压失败（tar 退出码 $rc）：$file"; return 1; }
    return 0
}

_restore_pg_apply() {
    local file=$1
    if ! declare -F postgresql_restore_file >/dev/null 2>&1; then
        log_error 'PostgreSQL 模块未加载，无法恢复 PostgreSQL 备份'
        return 1
    fi
    postgresql_restore_file "$file"
}

# 只读列表 / dry-run 不拿锁；真正写入前与备份互斥，避免恢复过程中 timer 又做一次备份。
do_restore() {
    local lock rc=0 lock_fd
    if flag restore_list || [[ ${DRY_RUN:-0} -eq 1 ]] || ! command -v flock >/dev/null 2>&1; then
        _do_restore_locked
        return $?
    fi
    lock=$(_backup_lock_file)
    mkdir -p -- "$(dirname -- "$lock")" 2>/dev/null || true
    exec {lock_fd}>"$lock" || return 1
    if ! flock -n "$lock_fd"; then
        log_error "已有备份 / 恢复任务在运行（锁：$lock），已拒绝本次恢复"
        exec {lock_fd}>&-
        return 1
    fi
    _do_restore_locked
    rc=$?
    exec {lock_fd}>&-
    return $rc
}

_do_restore_locked() {
    local dir='' only=${RESTORE_ONLY:-all} only_db=0 only_config=0 only_sites=0
    local meta db_file pg_file sites_file safety pg_port=''
    only=${only,,}

    if flag restore_list; then
        [[ -d $BACKUP_ROOT ]] || { log_info "备份目录不存在：$BACKUP_ROOT"; return 0; }
        local d
        for d in "$BACKUP_ROOT"/run-*; do
            [[ -d $d && -f $d/.backup-meta ]] || continue
            printf '%s\t%s\t%s\n' \
                "${d##*/}" \
                "$(_backup_meta_get "$d/.backup-meta" BACKUP_CREATED_AT || printf '未知')" \
                "$(_backup_meta_get "$d/.backup-meta" BACKUP_KIND || printf '未知')"
        done | sort -r
        return 0
    fi

    case $only in
        all)    only_db=1; only_config=1; only_sites=1 ;;
        db)     only_db=1 ;;
        config) only_config=1 ;;
        sites)  only_sites=1 ;;
        *)      die "restore --only 只支持 all / db / config / sites（当前：$only）" ;;
    esac

    if [[ -n ${RESTORE_FROM:-} ]]; then
        dir=$(readlink -f -- "$RESTORE_FROM" 2>/dev/null || printf '%s' "$RESTORE_FROM")
    elif flag restore_latest; then
        dir=$(_restore_latest_dir) || die '没有找到完整备份（需要 .backup-meta）'
    else
        die 'restore 需要 --from <备份目录> 或 --latest'
    fi
    dir=$(_restore_validate "$dir") || return 1
    meta="$dir/.backup-meta"
    db_file=$(_backup_meta_get "$meta" BACKUP_DB_FILE || printf '')
    pg_file=$(_backup_meta_get "$meta" BACKUP_PG_FILE || printf '')
    sites_file=$(_backup_meta_get "$meta" BACKUP_SITES_FILE || printf '')

    if ((only_db)) && [[ -z $db_file && -z $pg_file ]]; then
        log_error '源备份里没有数据库 / PostgreSQL 文件，不能恢复数据库'
        return 1
    fi
    if ((only_sites)) && [[ -z $sites_file ]]; then
        log_error '源备份里没有站点归档（备份时 BACKUP_INCLUDE_SITES 未开启）'
        return 1
    fi
    if ((only_db)) && [[ -n $db_file ]]; then
        db_server_present || { log_error '未检测到数据库服务端：无法恢复数据库'; return 1; }
        db_wait_ready 1 || { log_error '数据库未就绪：请先启动数据库再恢复'; return 1; }
        local _db_pass
        _db_pass=$(db_cred_password 2>/dev/null || printf '')
        if [[ -n $_db_pass ]]; then
            db_root_login_ok "$_db_pass" \
                || { log_error '凭据文件里的 root 密码无法登录：恢复会失败，已中止'; return 1; }
        elif ! db_root_socket_ok; then
            log_error '既没有可用凭据、socket 免密也登录不了：无法导入数据库'
            return 1
        fi
    fi
    if ((only_db)) && [[ -n $pg_file ]]; then
        if ! declare -F postgresql_present >/dev/null 2>&1 || ! postgresql_present; then
            log_error '未检测到 PostgreSQL 服务端：无法恢复 PostgreSQL 备份'
            return 1
        fi
        if declare -F postgresql_running_port >/dev/null 2>&1; then
            pg_port=$(postgresql_running_port 2>/dev/null || true)
        fi
        [[ -n $pg_port ]] || pg_port=${POSTGRESQL_PORT:-5432}
        postgresql_ready "$pg_port" || { log_error "PostgreSQL 未就绪（端口 $pg_port）：请先启动服务再恢复"; return 1; }
    fi

    _restore_print_plan "$dir" "$only"
    if ((DRY_RUN)); then
        log_info '[dry-run] 恢复计划已打印，未做任何变更'
        return 0
    fi
    _restore_confirm || { log_info '已取消，未做任何变更'; return 1; }

    # 安全备份：只备份本次要覆盖的范围，避免数据库没起来时阻塞纯站点恢复。
    local saved_kind=${BACKUP_KIND:-} saved_inc=${BACKUP_INCLUDE_SITES:-}
    local saved_skipdb=${BACKUP_SKIP_DB:-} saved_skipcfg=${BACKUP_SKIP_CONFIG:-}
    BACKUP_KIND='pre-restore'
    BACKUP_SKIP_DB=no; BACKUP_SKIP_CONFIG=no
    BACKUP_INCLUDE_SITES=no
    ((only_db == 0)) && BACKUP_SKIP_DB=yes
    ((only_config == 0)) && BACKUP_SKIP_CONFIG=yes
    ((only_sites)) && BACKUP_INCLUDE_SITES=yes
    if ! backup_create; then
        BACKUP_KIND=$saved_kind; BACKUP_INCLUDE_SITES=$saved_inc
        BACKUP_SKIP_DB=$saved_skipdb; BACKUP_SKIP_CONFIG=$saved_skipcfg
        die '恢复前的安全备份失败，已中止（当前数据未改动）'
    fi
    BACKUP_KIND=$saved_kind; BACKUP_INCLUDE_SITES=$saved_inc
    BACKUP_SKIP_DB=$saved_skipdb; BACKUP_SKIP_CONFIG=$saved_skipcfg
    log_info "恢复前安全备份：$OG_BACKUP_DIR"

    if ((only_config)); then
        safety="$OG_BACKUP_DIR/config-pre-restore"
        mkdir -p -- "$safety" || die '无法创建恢复前配置安全目录'
        _restore_config_apply "$dir" "$safety" || die '配置恢复失败'
        if [[ -x ${NGINX_BIN:-} ]] && ! nginx_test; then
            log_error '恢复后的 Nginx 配置校验失败，正在回滚配置'
            _restore_config_rollback "$dir" "$safety" || log_error '配置回滚失败，请手工处理'
            die '配置已回滚（Nginx 校验失败）；详见日志'
        fi
        has_systemd && run_nofail systemctl daemon-reload || true
        if has_systemd && ws_systemctl_probe is-active --quiet nginx 2>/dev/null; then
            run_nofail systemctl reload nginx || log_warn 'Nginx reload 失败，请手工处理'
        fi
        [[ -d /etc/mysql || -f /etc/my.cnf ]] && \
            log_warn '数据库配置已恢复，但未自动重启数据库；请确认后手工 systemctl restart'
        [[ -d /etc/postgresql || -f /var/lib/pgsql/data/postgresql.conf ]] && \
            log_warn 'PostgreSQL 配置已恢复，但未自动重启 PostgreSQL；请确认后手工重启'
    fi

    if ((only_db)); then
        [[ -n $db_file ]] && { _restore_db_apply "$dir/$db_file" || die '数据库恢复失败'; }
        [[ -n $pg_file ]] && { _restore_pg_apply "$dir/$pg_file" || die 'PostgreSQL 恢复失败'; }
        if [[ -n $db_file ]]; then
            # 备份里带着当时的 root 凭据：同步回来，否则新 dump 的密码和本地凭据对不上
            local cred_src=$dir/db/root-credentials cred_dst=''
            declare -F db_cred_file >/dev/null 2>&1 && cred_dst=$(db_cred_file 2>/dev/null || printf '')
            if [[ -f $cred_src && -n $cred_dst ]]; then
                mkdir -p -- "$(dirname -- "$cred_dst")" 2>/dev/null || true
                if { install -m 600 -- "$cred_src" "$cred_dst"; } 2>/dev/null \
                   || { cp -a -- "$cred_src" "$cred_dst" && chmod 600 -- "$cred_dst"; }; then
                    log_info "数据库 root 凭据已同步为备份时的版本：$cred_dst"
                else
                    log_warn "数据库 root 凭据同步失败，请手工核对：$cred_dst"
                fi
            else
                log_warn '该备份不含数据库 root 凭据；若 dump 覆盖了 mysql 系统库，当前凭据可能与库内密码不一致'
            fi
            log_warn '数据库已恢复：若 dump 含 mysql 系统库，root 密码与授权已回到备份时的状态；登录失败可用 oneghost db-passwd 重设'
        fi
    fi
    if ((only_sites)); then
        _restore_sites_apply "$dir/$sites_file" || die '站点恢复失败'
    fi

    log_info "恢复完成：$only（源：$dir）"
    log_info "恢复前安全备份：$OG_BACKUP_DIR"
    return 0
}
