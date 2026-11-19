#!/usr/bin/env bash
# ===========================================================================
# version_pin.sh —— 仓库二进制包的精确版本解析 / 安装 / 锁定
# ---------------------------------------------------------------------------
# 组件配置使用 <COMPONENT>_VERSION_POLICY=branch|pin：
#   branch = 跟随仓库当前补丁，不写持久锁定；
#   pin    = 解析完整包版本并写入 apt preferences / dnf versionlock。
# 本模块只处理包管理器；源码编译和官方 tarball 不经过这里。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] version_pin.sh 只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi

VERSION_PIN_APT_DIR=${VERSION_PIN_APT_DIR:-/etc/apt/preferences.d}

pin_policy() {
    local component=${1:-} key
    key="$(printf '%s' "$component" | tr '[:lower:]' '[:upper:]')_VERSION_POLICY"
    printf '%s' "${!key:-branch}"
}

pin_is_full_version() {
    [[ ${1:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+([.+~-][A-Za-z0-9.+~-]*)?$ ]]
}

# 包管理器里的全部候选版本（完整包版本，保留 epoch / 发行版后缀）。
pin_pkg_candidates() {
    local pkg=${1:-}
    [[ -n $pkg ]] || return 1
    ensure_os
    case ${PKG_MGR:-} in
        apt)
            apt-cache madison "$pkg" 2>/dev/null \
                | awk -F'|' 'NF >= 2 {v=$2; gsub(/^[ \t]+|[ \t]+$/, "", v); if (v != "") print v}'
            ;;
        dnf|yum)
            "${PKG_MGR:-}" -q --showduplicates list "$pkg" 2>/dev/null \
                | awk -v p="$pkg" '$1 == p || index($1, p ".") == 1 {print $2}'
            ;;
        *) return 1 ;;
    esac | awk '!seen[$0]++' | sort -V
}

pin_pkg_upstream() {
    local v=${1:-}
    v=${v#*:}
    printf '%s' "${v%%-*}"
}

pin_version_ge() {
    local a=${1:-} b=${2:-}
    [[ -n $a && -n $b ]] || return 1
    [[ $(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n 1) == "$a" ]]
}

# pin_resolve_pkg <pkg> <上游完整版本>：输出最高构建的完整包版本。
pin_resolve_pkg() {
    local pkg=${1:-} ver=${2:-} c best=''
    [[ -n $pkg && -n $ver ]] || return 1
    while IFS= read -r c; do
        [[ -n $c ]] || continue
        [[ $(pin_pkg_upstream "$c") == "$ver" ]] || continue
        if [[ -z $best ]] || pin_version_ge "$c" "$best"; then
            best=$c
        fi
    done < <(pin_pkg_candidates "$pkg" 2>/dev/null || true)
    [[ -n $best ]] || return 1
    printf '%s' "$best"
}

pin_available_text() {
    local pkg=${1:-} out
    out=$(pin_pkg_candidates "$pkg" 2>/dev/null | tr '\n' ' ' || true)
    printf '%s' "${out:-无可用版本}"
}

pin_installed_pkg_version() {
    local pkg=${1:-}
    ensure_os
    case ${PKG_MGR:-} in
        apt) dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null ;;
        dnf|yum) rpm -q --qf '%{VERSION}-%{RELEASE}' "$pkg" 2>/dev/null ;;
        *) return 1 ;;
    esac
}

# 安装指定完整包版本；失败返回 1，由调用方决定是否中止。
pin_install_pkg() {
    local pkg=${1:-} ver=${2:-} rc=0
    [[ -n $pkg && -n $ver ]] || return 1
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将安装精确版本：$pkg=$ver"
        return 0
    fi
    ensure_os
    [[ ${PKG_MGR:-} == apt ]] && apt_update_once
    WS_LIVE_KIND=pkgs
    WS_LIVE_LABEL="安装 $pkg $ver"
    case ${PKG_MGR:-} in
        apt)
            _ws_run_capture pkg_install_raw --allow-downgrades "$pkg=$ver" || rc=$?
            ;;
        dnf|yum)
            _ws_run_capture pkg_install_raw "$pkg-$ver" || rc=$?
            ;;
        *) rc=1 ;;
    esac
    if (( rc != 0 )); then
        log_error "精确版本安装失败（退出码 $rc）：$pkg=$ver"
        declare -F ws_show_cmd_tail >/dev/null 2>&1 && ws_show_cmd_tail
        return 1
    fi
    return 0
}

_pin_dnf_ensure_versionlock() {
    local mgr=${PKG_MGR:-dnf}
    command -v "$mgr" >/dev/null 2>&1 || return 1
    "$mgr" versionlock list >/dev/null 2>&1 && return 0
    log_info '安装 dnf versionlock 插件以持久锁定版本'
    pkg_install_one python3-dnf-plugin-versionlock \
        || pkg_install_one dnf-plugin-versionlock \
        || { log_error 'dnf versionlock 插件不可用：请手工安装 python3-dnf-plugin-versionlock 后重跑'; return 1; }
    "$mgr" versionlock list >/dev/null 2>&1
}

# pin_apply_pkgs <component> <pkg=version> [...]
pin_apply_pkgs() {
    local component=${1:-} spec pkg ver file tmp entry
    shift || true
    [[ -n $component && $# -gt 0 ]] || return 1
    state_set "version-${component}-policy" pin
    case ${PKG_MGR:-} in
        apt)
            file="$VERSION_PIN_APT_DIR/webstack-${component}.pref"
            if [[ -f $file ]] && ! grep -qF "$MANAGED_MARKER" "$file" 2>/dev/null; then
                log_error "已存在非托管 apt 锁定文件：$file；请先手工处理后再重跑"
                return 1
            fi
            tmp=$(mktemp) || return 1
            printf '# %s\n' "$MANAGED_MARKER" >"$tmp"
            for spec in "$@"; do
                pkg=${spec%%=*}; ver=${spec#*=}
                [[ -n $pkg && -n $ver && $spec == *=* ]] || { rm -f "$tmp"; log_error "锁定参数无效：$spec"; return 1; }
                printf '\nPackage: %s\nPin: version %s\nPin-Priority: 1001\n' "$pkg" "$ver" >>"$tmp"
            done
            safe_install "$tmp" "$file" 0644 || { rm -f "$tmp"; return 1; }
            rm -f "$tmp"
            state_set "version-${component}-pin-file" "$file"
            state_set "version-${component}-pin-pkgs" "$*"
            if [[ $# -eq 1 ]]; then
                state_set "version-${component}-pin-pkg" "${1%%=*}"
                state_set "version-${component}-pin-version" "${1#*=}"
            fi
            log_info "已锁定 ${component}：$*（apt preferences：$file）"
            ;;
        dnf|yum)
            _pin_dnf_ensure_versionlock || return 1
            local entries=''
            for spec in "$@"; do
                pkg=${spec%%=*}; ver=${spec#*=}
                [[ -n $pkg && -n $ver && $spec == *=* ]] || { log_error "锁定参数无效：$spec"; return 1; }
                entry="$pkg-$ver"
                if ! run_nofail "${PKG_MGR:-}" versionlock add "$entry"; then
                    log_error "dnf versionlock 添加失败：$entry"
                    return 1
                fi
                if ! "${PKG_MGR:-}" versionlock list 2>/dev/null | grep -qF -- "$entry"; then
                    log_error "dnf versionlock 未生效：$entry（请检查插件版本）"
                    return 1
                fi
                entries+=" $entry"
            done
            state_set "version-${component}-pin-entries" "${entries# }"
            state_set "version-${component}-pin-mgr" "${PKG_MGR:-dnf}"
            if [[ $# -eq 1 ]]; then
                state_set "version-${component}-pin-pkg" "${1%%=*}"
                state_set "version-${component}-pin-version" "${1#*=}"
                state_set "version-${component}-pin-entry" "${entries# }"
            fi
            log_info "已锁定 ${component}：$*（dnf versionlock）"
            ;;
        *) return 1 ;;
    esac
}

# pin_apply_pkg <component> <pkg> <完整版本>
pin_apply_pkg() {
    local component=${1:-} pkg=${2:-} ver=${3:-}
    pin_apply_pkgs "$component" "$pkg=$ver"
}

# 释放本组件持久锁定；不碰用户自己写的 pin。
pin_release_pkg() {
    local component=${1:-} file entry entries e mgr
    [[ -n $component ]] || return 1
    file=$(state_get "version-${component}-pin-file" 2>/dev/null || printf '')
    if [[ -n $file && -f $file ]] && grep -qF "$MANAGED_MARKER" "$file" 2>/dev/null; then
        rm -f -- "$file"
        log_info "已删除版本锁定文件：$file"
    elif [[ -n $file && -f $file ]]; then
        log_warn "保留非托管锁定文件：$file"
    fi
    entry=$(state_get "version-${component}-pin-entry" 2>/dev/null || printf '')
    entries=$(state_get "version-${component}-pin-entries" 2>/dev/null || printf '')
    mgr=$(state_get "version-${component}-pin-mgr" 2>/dev/null || printf '')
    [[ -n $entries ]] && entry="${entry:+$entry }$entries"
    if [[ -n $entry && -n $mgr ]]; then
        for e in $entry; do
            run_nofail "$mgr" versionlock delete "$e" \
                || log_warn "dnf versionlock 删除失败（可手工执行：$mgr versionlock delete $e）"
        done
    fi
    local k f
    for k in "version-${component}-policy" \
             "version-${component}-pin-pkg" \
             "version-${component}-pin-version" \
             "version-${component}-pin-file" \
             "version-${component}-pin-entry" \
             "version-${component}-pin-entries" \
             "version-${component}-pin-pkgs" \
             "version-${component}-pin-mgr"; do
        f="$STATE_DIR/state/$(state_key "$k")"
        [[ -f $f ]] && rm -f -- "$f"
    done
}