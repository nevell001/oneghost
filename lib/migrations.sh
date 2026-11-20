#!/usr/bin/env bash
# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 迁移模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
# 托管配置 schema 版本迁移。
# self-update 换上新代码后，旧版本写下的系统级配置需要按新模板重建；
# 这里记录已完成的最高版本，让 refresh 只跑增量迁移。
# 版本号存 $STATE_DIR/state/schema_version；没有任何记录时视为 0。
WS_SCHEMA_TARGET=1

ws_schema_current() {
    local v=''
    if [[ -n ${STATE_DIR:-} && -f $STATE_DIR/state/schema_version ]]; then
        v=$(sed -n '1{s/[[:space:]]//g;p;q;}' "$STATE_DIR/state/schema_version" 2>/dev/null) || v=''
    fi
    [[ $v =~ ^[0-9]+$ ]] || v=0
    printf '%s' "$v"
}

ws_schema_migrate() {
    local cur v
    cur=$(ws_schema_current)
    if (( cur >= WS_SCHEMA_TARGET )); then
        log_debug "配置 schema 已是最新：$cur"
        return 0
    fi
    log_step "配置 schema 升级：$cur → $WS_SCHEMA_TARGET"
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将记录配置 schema 版本：$WS_SCHEMA_TARGET"
        return 0
    fi
    # 非交互 install 走到这里时运行时目录还没创建；dry-run 已在上面提前返回。
    mkdir -p "$STATE_DIR/state" || { log_error "无法创建状态目录：$STATE_DIR/state"; return 1; }
    for ((v = cur + 1; v <= WS_SCHEMA_TARGET; v++)); do
        if declare -F "ws_migrate_$v" >/dev/null 2>&1; then
            "ws_migrate_$v" || {
                log_error "schema 迁移 $v 失败，已中止（已完成的版本不会回退）"
                return 1
            }
        fi
        printf '%s\n' "$v" > "$STATE_DIR/state/schema_version" \
            || { log_error "无法写入 schema 版本：$STATE_DIR/state/schema_version"; return 1; }
        log_info "配置 schema 版本：$v"
    done
    return 0
}

# v1：引入 schema 版本号本身。配置内容由 refresh 按模板重建，无需额外迁移。
ws_migrate_1() { return 0; }
