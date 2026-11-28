#!/usr/bin/env bash
# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 改名迁移模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
# ===========================================================================
# 旧命名（webstack）→ OneGhost 的现存系统迁移
# ---------------------------------------------------------------------------
# v1.3.0 起运行时标识统一为 oneghost：目录、systemd 单元、配置文件、状态键。
# 已部署的机器上这些仍是 webstack，直接换代码会导致：
#   - 日志 / 备份写到新路径，旧数据「消失」
#   - systemd 找不到旧单元（服务描述与实际不符）
#   - 状态目录对不上 → 重跑时以为什么都没装过 → 重复安装 / 覆盖用户配置
#
# 因此第一次用新版本运行时先做一次性迁移，规则：
#   1) 目标不存在、旧路径存在 → 移动（mv，同文件系统是原子的）
#   2) 两者都存在 → 保留新路径不动，旧路径原样留着并告警（不合并，避免覆盖）
#   3) 迁移完成后写标记，之后不再尝试
# 只移动「本脚本自己的东西」，不碰任何用户数据。
# ===========================================================================

OG_RENAME_MARKER_NAME='renamed_from_webstack'

# 迁移标记：存在即表示已完成（或确认无需）迁移
og_rename_marker() { printf '%s' "${STATE_DIR:-}/state/${OG_RENAME_MARKER_NAME}"; }

og_rename_done() {
    local m
    m=$(og_rename_marker)
    [[ -n ${STATE_DIR:-} && -f $m ]]
}

# 为迁移而设置的「正在迁移」标志：期间不要因为旧状态目录缺失就认为全新安装
OG_RENAME_IN_PROGRESS=0

# _og_mv_dir <旧> <新> <标签>
# 返回 0 = 已就绪（移动成功 / 本来就没有旧目录）；1 = 两者并存或移动失败
_og_mv_dir() {
    local old=${1:?} new=${2:?} label=${3:-目录}
    [[ -d $old ]] || return 0                 # 没有旧目录：无需迁移
    if [[ -d $new ]]; then
        # 新旧并存：不合并。用户可能已经在新路径上跑过，合并有覆盖风险。
        log_warn "检测到新旧两套${label}并存，保留新路径不动：$old → $new"
        log_warn "  如确认旧的是残留，可手工删除：rm -rf $old"
        return 1
    fi
    mkdir -p "$(dirname "$new")" 2>/dev/null || true
    if mv -- "$old" "$new" 2>/dev/null; then
        log_info "已迁移${label}：$old → $new"
        return 0
    fi
    log_warn "无法移动${label}（跨文件系统或权限不足）：$old → $new"
    log_warn "  改用复制：cp -a $old $new && rm -rf $old"
    if cp -a -- "$old" "$new" 2>/dev/null; then
        log_info "已复制${label}到新路径（旧目录保留，确认无误后可删除）"
        return 0
    fi
    return 1
}

# systemd 单元改名：停旧单元 → 移文件 → 启用新单元
_og_mv_unit() {
    local old=${1:?} new=${2:?} kind=${3:-service} unit_dirs
    unit_dirs="${OG_SYSTEMD_DIR:-/etc/systemd/system}"
    [[ -f $unit_dirs/$old ]] || return 0
    if [[ -f $unit_dirs/$new ]]; then
        log_debug "单元已存在新名，跳过：$unit_dirs/$new"
        return 0
    fi
    # 先禁用旧的，避免迁移后旧 timer 仍在触发
    if declare -F ws_systemctl_mutate >/dev/null 2>&1; then
        ws_systemctl_mutate disable --now "$old" >/dev/null 2>&1 || true
    fi
    if mv -- "$unit_dirs/$old" "$unit_dirs/$new" 2>/dev/null; then
        log_info "已迁移 systemd 单元：$old → $new"
        # 迁移后按原状态重新启用（旧单元若 enabled，新单元也应 enabled）
        if declare -F ws_systemctl_mutate >/dev/null 2>&1; then
            ws_systemctl_mutate enable --now "$new" >/dev/null 2>&1 || true
        fi
        return 0
    fi
    log_warn "无法迁移 systemd 单元：$unit_dirs/$old"
    return 1
}

# 目录迁移（主流程）
og_rename_migrate_dirs() {
    local rc=0
    _og_mv_dir "${OLD_STATE_DIR:-/var/lib/webstack}"     "${STATE_DIR:-/var/lib/oneghost}"     '状态目录' || rc=1
    _og_mv_dir "${OLD_LOG_DIR:-/var/log/webstack}"       "${LOG_DIR:-/var/log/oneghost}"       '日志目录' || rc=1
    _og_mv_dir "${OLD_BACKUP_ROOT:-/var/backups/webstack}" "${BACKUP_ROOT:-/var/backups/oneghost}" '备份目录' || rc=1
    _og_mv_dir "${OLD_CACHE_DIR:-/var/cache/webstack}"   "${SRC_CACHE_DIR:-/var/cache/oneghost}" '下载缓存' || rc=1
    return "$rc"
}

# systemd 单元迁移
og_rename_migrate_units() {
    local name
    for name in backup health renew; do
        _og_mv_unit "webstack-${name}.timer" "oneghost-${name}.timer" timer || true
        _og_mv_unit "webstack-${name}.service" "oneghost-${name}.service" service || true
    done
    if declare -F ws_systemctl_mutate >/dev/null 2>&1; then
        ws_systemctl_mutate daemon-reload >/dev/null 2>&1 || true
    fi
    return 0
}

# 托管配置文件名迁移（脚本自己生成的 .cnf / .ini / .local / .repo）
og_rename_migrate_configs() {
    local f base new
    local -a dirs=(
        "${DB_CONFIG_DIR:-/etc/my.cnf.d}"
        /etc/php.d
        /etc/fail2ban/jail.d
        /etc/sysctl.d
    )
    for dir in "${dirs[@]}"; do
        [[ -d $dir ]] || continue
        for f in "$dir"/*webstack*.cnf "$dir"/*webstack*.ini "$dir"/*webstack*.local \
                 "$dir"/*webstack*.repo "$dir"/*webstack*.list "$dir"/*webstack*.conf; do
            [[ -f $f ]] || continue
            base=${f##*/}
            new="${f%/*}/${base//webstack/oneghost}"
            [[ -e $new ]] && continue
            if mv -- "$f" "$new" 2>/dev/null; then
                log_info "已迁移配置文件：$base → ${new##*/}"
            fi
        done
    done
    return 0
}

# 入口：幂等，可重复调用
og_rename_migrate() {
    local m
    og_rename_done && return 0
    [[ -n ${STATE_DIR:-} ]] || return 0

    # 没有任何旧痕迹：全新机器，直接标记完成，不做任何事
    if [[ ! -d ${OLD_STATE_DIR:-/var/lib/webstack} ]] \
       && [[ ! -d ${OLD_LOG_DIR:-/var/log/webstack} ]] \
       && [[ ! -d ${OLD_BACKUP_ROOT:-/var/backups/webstack} ]] \
       && [[ ! -f ${OG_SYSTEMD_DIR:-/etc/systemd/system}/webstack-backup.timer ]] \
       && ! compgen -G "${DB_CONFIG_DIR:-/etc/my.cnf.d}/*webstack*" >/dev/null 2>&1; then
        og_rename_mark_write 'fresh' && return 0
        return 0
    fi

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info '[dry-run] 检测到旧命名（webstack）的运行时数据，正式执行时会迁移到 oneghost 路径'
        [[ -d ${OLD_STATE_DIR:-/var/lib/webstack} ]] && \
            log_info "[dry-run] 状态目录：${OLD_STATE_DIR:-/var/lib/webstack} → ${STATE_DIR}"
        [[ -d ${OLD_LOG_DIR:-/var/log/webstack} ]] && \
            log_info "[dry-run] 日志目录：${OLD_LOG_DIR:-/var/log/webstack} → ${LOG_DIR:-/var/log/oneghost}"
        [[ -d ${OLD_BACKUP_ROOT:-/var/backups/webstack} ]] && \
            log_info "[dry-run] 备份目录：${OLD_BACKUP_ROOT:-/var/backups/webstack} → ${BACKUP_ROOT:-/var/backups/oneghost}"
        return 0
    fi

    log_step '迁移旧命名（webstack → oneghost）'
    OG_RENAME_IN_PROGRESS=1
    og_rename_migrate_dirs  || true
    og_rename_migrate_units || true
    og_rename_migrate_configs || true
    OG_RENAME_IN_PROGRESS=0

    og_rename_mark_write 'migrated' || true
    log_info '旧命名迁移完成（旧路径若仍存在，说明与新路径并存，已按上面的告警保留）'
    return 0
}

og_rename_mark_write() {
    local m kind=${1:-migrated}
    m=$(og_rename_marker)
    mkdir -p "$(dirname "$m")" 2>/dev/null || return 1
    {
        printf 'from=webstack\n'
        printf 'to=oneghost\n'
        printf 'kind=%s\n' "$kind"
        printf 'at=%s\n' "$(date -Is)"
    } > "$m" 2>/dev/null || return 1
    return 0
}
# 只读动作里的提醒：只报告、不改动（只读动作必须保持零变更）。
# 有旧路径数据但还没迁移时，告诉用户跑一次 install（或 --dry-run 看计划）。
og_rename_notice_if_pending() {
    og_rename_done && return 0
    [[ -n ${OLD_STATE_DIR:-} && -d $OLD_STATE_DIR ]] || return 0
    local n=0
    [[ -d $OLD_STATE_DIR ]] && (( n++ ))
    [[ -n ${OLD_LOG_DIR:-} && -d $OLD_LOG_DIR ]] && (( n++ ))
    [[ -n ${OLD_BACKUP_ROOT:-} && -d $OLD_BACKUP_ROOT ]] && (( n++ ))
    (( n > 0 )) || return 0
    printf '\n[ATTN] 检测到旧命名（webstack）的运行时数据尚未迁移：\n' >&2
    [[ -d ${OLD_STATE_DIR:-} ]] && printf '         状态目录 %s\n' "$OLD_STATE_DIR" >&2
    [[ -n ${OLD_LOG_DIR:-} && -d ${OLD_LOG_DIR:-} ]] && printf '         日志目录 %s\n' "$OLD_LOG_DIR" >&2
    [[ -n ${OLD_BACKUP_ROOT:-} && -d ${OLD_BACKUP_ROOT:-} ]] && printf '         备份目录 %s\n' "$OLD_BACKUP_ROOT" >&2
    printf '       下面显示的是新路径（%s）的内容，可能为空。\n' "${STATE_DIR:-}" >&2
    printf '       执行一次 install 会自动迁移（先看计划：sudo bash %s/oneghost install --dry-run）。\n\n' \
        "${SCRIPT_DIR:-.}" >&2
    return 0
}
