#!/usr/bin/env bash
# ===========================================================================
# OneGhost 配置透明化子命令：config show / check / init / get / path
# ---------------------------------------------------------------------------
# 设计要点：
#  1) 只读动作（show/check/get/path）不创建任何目录、不写入任何文件；
#     init 只往显式指定的目标目录复制，已存在同名文件默认拒绝（--force 才覆盖）。
#  2) stdout 只输出命令结果（表格 / JSON / shell 赋值 / 原始值 / 路径清单），
#     诊断与告警一律走 stderr，方便管道、命令替换与 `--json` 消费。
#  3) 本模块顶层只定义函数与默认值，无副作用；不强制依赖 lib/common.sh，
#     加载顺序（common.sh 先 / 后 / 根本不加载）都能工作：
#     log_* 存在就复用，否则用最小 _cc_log 兜底。[ OK ]/[WARN]/[FAIL] 前缀语义
#     与仓库 common.sh 的 log_* 保持一致。
#  4) bash 4.2 兼容：不使用 declare -n / ${var@Q} / mapfile 关联用法等 4.3+ 特性，
#     也不用 set -e；所有命令失败都显式判断。
#  5) 配置文件只允许「变量赋值 / 注释 / 空行」。校验时先做 bash -n 与行格式检查，
#     通过后才在【子 shell】里 source 取有效值，绝不污染当前 shell。
#  6) 已知变量清单见 _cc_group_lines()；键不在清单里的配置项忽略。
# ===========================================================================

# 解释器守卫（POSIX 语法，位于所有 bash 特性之前）：被 sh 误加载时明确报错。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] lib/config_cmd.sh 只能在 bash 下加载，请改用 bash 执行 oneghost。' >&2
    return 1 2>/dev/null || exit 1
fi

# --- 模块级默认值（只赋值，不做任何动作）-----------------------------------
_CC_CFG_OVERRIDE=''      # config_cmd_main 解析到的 --config
_CC_PASS=0               # config check 通过的检查项数
_CC_FAIL=0               # config check 失败的检查项数
_CC_WARN=0               # config check 警告项数
_CC_LOOKUP_VALUE=''      # _cc_lookup_key 的输出暂存

# ---------------------------------------------------------------------------
# 基础设施：定位仓库、日志兜底、变量取值
# ---------------------------------------------------------------------------

# 当前文件路径。函数体内 BASH_SOURCE[0] 指向「该函数定义所在的文件」。
_cc_module_file() {
    printf '%s' "${BASH_SOURCE[0]}"
}

# 仓库根目录：优先按模块自身位置反推；推不出来再退回 common.sh 已算好的 OG_ROOT。
_cc_root() {
    local f root=''
    f=$(_cc_module_file)
    if [[ -n $f ]]; then
        root=$(cd "$(dirname "$f")/.." 2>/dev/null && pwd) || root=''
    fi
    if [[ -n $root && -d "$root/lib" ]]; then
        printf '%s' "$root"
        return 0
    fi
    if [[ -n ${OG_ROOT:-} && -d ${OG_ROOT:-} ]]; then
        printf '%s' "$OG_ROOT"
        return 0
    fi
    printf '%s' "$root"
}

# 仓库默认配置目录：common.sh 已定义 OG_CONFIG_DIR 时直接复用。
_cc_config_dir() {
    local root
    if [[ -n ${OG_CONFIG_DIR:-} && -d ${OG_CONFIG_DIR:-} ]]; then
        printf '%s' "$OG_CONFIG_DIR"
        return 0
    fi
    root=$(_cc_root)
    [[ -n $root ]] || root=${PWD:-.}
    printf '%s/config' "$root"
}

# 当前「主配置」（versions.conf）路径：--config > 全局 CONFIG_FILE > 仓库默认。
_cc_config_file() {
    if [[ -n ${_CC_CFG_OVERRIDE:-} ]]; then
        printf '%s' "$_CC_CFG_OVERRIDE"
        return 0
    fi
    if [[ -n ${CONFIG_FILE:-} ]]; then
        printf '%s' "$CONFIG_FILE"
        return 0
    fi
    printf '%s/versions.conf' "$(_cc_config_dir)"
}

# 最小日志兜底：common.sh 的 log_* 已加载时直接复用（输出走 stderr）。
_cc_log() {
    local level=$1
    shift
    case $level in
        INFO)
            if declare -F log_info >/dev/null 2>&1; then
                log_info "$@"
            else
                printf '[ OK ] %s\n' "$*" >&2
            fi
            ;;
        WARN)
            if declare -F log_warn >/dev/null 2>&1; then
                log_warn "$@"
            else
                printf '[WARN] %s\n' "$*" >&2
            fi
            ;;
        ERROR)
            if declare -F log_error >/dev/null 2>&1; then
                log_error "$@"
            else
                printf '[FAIL] %s\n' "$*" >&2
            fi
            ;;
        DEBUG)
            if declare -F log_debug >/dev/null 2>&1; then
                log_debug "$@"
            fi
            ;;
        *)
            printf '%s\n' "$*" >&2
            ;;
    esac
}

# 配置文件候选清单（低优先级 → 高优先级，后者覆盖前者）。
# 顺序：仓库默认目录的 versions/mirrors/notify/runtimes/local → --config 副本同目录
#       → 主配置本身 → OG_LOADED_CONFIGS（common.sh 实际加载顺序）
#       → LOADED_CONFIG_FILES（空格分隔的兼容接口）。
_cc_config_candidates() {
    local dir main mdir f seen=' '
    dir=$(_cc_config_dir)
    for f in "$dir/versions.conf" "$dir/mirrors.conf" "$dir/notify.conf" "$dir/runtimes.conf" "$dir/security.conf" "$dir/local.conf"; do
        [[ -f $f ]] || continue
        case $seen in *" $f "*) continue ;; esac
        seen+="$f "
        printf '%s\n' "$f"
    done

    main=$(_cc_config_file)
    mdir=$(dirname "$main" 2>/dev/null || printf '.')
    if [[ $mdir != "$dir" ]]; then
        for f in "$mdir/versions.conf" "$mdir/mirrors.conf" "$mdir/notify.conf" "$mdir/runtimes.conf" "$mdir/local.conf"; do
            [[ -f $f ]] || continue
            case $seen in *" $f "*) continue ;; esac
            seen+="$f "
            printf '%s\n' "$f"
        done
        if [[ -f $main ]]; then
            case $seen in
                *" $main "*) ;;
                *) seen+="$main "; printf '%s\n' "$main" ;;
            esac
        fi
    fi

    # common.sh 新接口：本次真正加载过的配置文件（数组，按加载顺序）。
    if declare -p OG_LOADED_CONFIGS >/dev/null 2>&1; then
        if (( ${#OG_LOADED_CONFIGS[@]} )); then
            local lf
            for lf in "${OG_LOADED_CONFIGS[@]}"; do
                [[ -n $lf && -f $lf ]] || continue
                case $seen in *" $lf "*) continue ;; esac
                seen+="$lf "
                printf '%s\n' "$lf"
            done
        fi
    fi

    # 兼容接口：空格分隔的已加载配置文件列表。
    if [[ -n ${LOADED_CONFIG_FILES:-} ]]; then
        local lf
        for lf in ${LOADED_CONFIG_FILES}; do
            [[ -f $lf ]] || continue
            case $seen in *" $lf "*) continue ;; esac
            seen+="$lf "
            printf '%s\n' "$lf"
        done
    fi
}

# 把仓库内路径显示为相对仓库根的短路径，便于表格展示。
_cc_display_path() {
    local p=$1 root
    root=$(_cc_root)
    if [[ -n $root && $p == "$root"/* ]]; then
        printf '%s' "${p#"$root"/}"
    else
        printf '%s' "$p"
    fi
}

# 本次运行是否被 --set KEY=VALUE 覆盖过（common.sh 的 ws_apply_cli_sets
# 会把生效键名记录到 OG_SET_KEYS）。
_cc_is_cli_key() {
    local key=$1 sk
    if declare -p OG_SET_KEYS >/dev/null 2>&1 && (( ${#OG_SET_KEYS[@]} )); then
        for sk in "${OG_SET_KEYS[@]}"; do
            if [[ $sk == "$key" ]]; then
                return 0
            fi
        done
    fi
    return 1
}

# 判定配置项来源：cli（--set 本次覆盖）/ env（ONEGHOST_<KEY>）/ default（仓库默认
# 文件或 lib 默认）/ file:<路径>（自定义配置副本）。
_cc_source_label() {
    local key=$1 envkey
    if _cc_is_cli_key "$key"; then
        printf 'cli'
        return 0
    fi
    envkey="ONEGHOST_$key"
    if [[ -v $envkey ]]; then
        printf 'env'
        return 0
    fi

    local f found=''
    while IFS= read -r f; do
        if grep -qE "^(export[[:space:]]+)?${key}=" "$f" 2>/dev/null; then
            found=$f
        fi
    done < <(_cc_config_candidates)

    if [[ -z $found ]]; then
        printf 'default'
        return 0
    fi

    # local.conf 是覆盖层：来源直接标 local，便于区分「默认值」与「本机覆盖」。
    if [[ ${found##*/} == local.conf ]]; then
        printf 'local'
        return 0
    fi

    # 仓库自带的默认配置文件统一标 default；自定义副本标 file:<路径>。
    local fdir cabs
    fdir=$(cd "$(dirname "$found")" 2>/dev/null && pwd) || fdir=''
    cabs=$(cd "$(_cc_root)/config" 2>/dev/null && pwd) || cabs=''
    if [[ -n $fdir && -n $cabs && $fdir == "$cabs" ]]; then
        printf 'default'
    else
        printf 'file:%s' "$(_cc_display_path "$found")"
    fi
}

# 取某个配置项的有效值：ONEGHOST_<KEY> 环境覆盖 > 当前 shell 变量 >
# 配置文件（子 shell source，只读、不污染当前进程）。
# 找到返回 0，值放在 _CC_LOOKUP_VALUE；完全找不到返回 1。
_cc_lookup_key() {
    local key=$1 envkey
    envkey="ONEGHOST_$key"
    _CC_LOOKUP_VALUE=''

    if _cc_is_cli_key "$key"; then
        # --set 的值已经由 ws_apply_cli_sets 写进当前 shell 变量
        if [[ -v $key ]]; then
            _CC_LOOKUP_VALUE=${!key}
        fi
        return 0
    fi
    if [[ -v $envkey ]]; then
        _CC_LOOKUP_VALUE=${!envkey}
        return 0
    fi
    if [[ -v $key ]]; then
        _CC_LOOKUP_VALUE=${!key}
        return 0
    fi

    # 兜底：从配置文件读（取候选清单里最后一个命中的文件，与来源展示一致）
    local f found=''
    while IFS= read -r f; do
        if grep -qE "^(export[[:space:]]+)?${key}=" "$f" 2>/dev/null; then
            found=$f
        fi
    done < <(_cc_config_candidates)
    if [[ -n $found ]]; then
        _CC_LOOKUP_VALUE=$( (
            # 子 shell 内 source：只为了拿值，文件里的变量不会影响调用方。
            . "$found" >/dev/null 2>&1
            printf '%s' "${!key-}"
        ) 2>/dev/null )
        return 0
    fi
    return 1
}

# 敏感值脱敏：密码 / secret / token / webhook URL 一律只显示 ********。
_cc_mask_value() {
    local key=$1 val=$2 lc
    case $key in
        *PASSWORD* | *SECRET* | *TOKEN* | *WEBHOOK_URL* | *WEBHOOK_KEYWORD* | \
            *API_KEY* | *PRIVATE_KEY*)
            [[ -n $val ]] && printf '********'
            return 0
            ;;
    esac
    lc=${val,,}
    case $lc in
        *whsec_* | *'password='* | *'secret='* | *'token='* | *'?key='*)
            [[ -n $val ]] && printf '********'
            return 0
            ;;
    esac
    printf '%s' "$val"
}

# JSON 字符串转义：反斜杠、双引号、换行、回车、制表符与其余控制字符。
_cc_json_escape() {
    local s=$1 out='' c esc i
    for ((i = 0; i < ${#s}; i++)); do
        c=${s:i:1}
        case $c in
            '\') out+='\\' ;;
            '"') out+='\"' ;;
            $'\n') out+='\n' ;;
            $'\r') out+='\r' ;;
            $'\t') out+='\t' ;;
            [[:cntrl:]])
                if printf -v esc '\\u%04x' "'$c" 2>/dev/null; then
                    out+=$esc
                else
                    out+='?'
                fi
                ;;
            *) out+=$c ;;
        esac
    done
    printf '%s' "$out"
}

# shell 单引号转义：' → '\''，保证 `source` 后能原样还原。
_cc_shell_escape() {
    local s=$1 out='' c i
    for ((i = 0; i < ${#s}; i++)); do
        c=${s:i:1}
        if [[ $c == "'" ]]; then
            out+="'\\''"
        else
            out+=$c
        fi
    done
    printf '%s' "$out"
}

# 当前 locale 下 bash 是否按字节切分字符串（C / POSIX locale）。探测用固定汉字：
# C locale 下 "网" 是 3 个字节、UTF-8 locale 下是 1 个字符。
_cc_byte_locale() {
    local probe='网'
    ((${#probe} == 3))
}

# 字符串显示宽度：ASCII=1 列，CJK 等宽字符=2 列。
# C locale 下需要自行按 UTF-8 字节序列解码，否则中文会被算成 3 列并截出半个字符。
_cc_display_width() {
    local s=$1 i=0 n=${#s} val w=0
    if _cc_byte_locale; then
        while ((i < n)); do
            printf -v val '%d' "'${s:i:1}" 2>/dev/null || val=63
            if ((val < 0x80)); then
                w=$((w + 1))
                i=$((i + 1))
            elif ((val >= 0xC0)); then
                w=$((w + 2))
                if ((val >= 0xF0)); then
                    i=$((i + 4))
                elif ((val >= 0xE0)); then
                    i=$((i + 3))
                else
                    i=$((i + 2))
                fi
            else
                w=$((w + 1))
                i=$((i + 1))
            fi
        done
    else
        while ((i < n)); do
            printf -v val '%d' "'${s:i:1}" 2>/dev/null || val=63
            if ((val < 0x80)); then
                w=$((w + 1))
            elif ((val >= 0x2E80)); then
                w=$((w + 2))
            else
                w=$((w + 1))
            fi
            i=$((i + 1))
        done
    fi
    printf '%s' "$w"
}

# 按显示宽度截断字符串（不切断多字节字符），不加省略号。
_cc_truncate_display() {
    local s=$1 limit=$2 i=0 n=${#s} val used=0 out='' ch cw step
    if _cc_byte_locale; then
        while ((i < n)); do
            ch=${s:i:1}
            printf -v val '%d' "'$ch" 2>/dev/null || val=63
            step=1
            cw=1
            if ((val >= 0xC0)); then
                cw=2
                if ((val >= 0xF0)); then
                    step=4
                elif ((val >= 0xE0)); then
                    step=3
                else
                    step=2
                fi
            elif ((val >= 0x80)); then
                step=1
            fi
            ((used + cw > limit)) && break
            out+=${s:i:step}
            used=$((used + cw))
            i=$((i + step))
        done
    else
        while ((i < n)); do
            ch=${s:i:1}
            printf -v val '%d' "'$ch" 2>/dev/null || val=63
            if ((val < 0x80)); then
                cw=1
            elif ((val >= 0x2E80)); then
                cw=2
            else
                cw=1
            fi
            ((used + cw > limit)) && break
            out+=$ch
            used=$((used + cw))
            i=$((i + 1))
        done
    fi
    printf '%s' "$out"
}

# 表格单元格：按显示宽度补齐；超宽时安全截断并加 "..."。
_cc_fit() {
    local s=$1 w=$2 width pad
    width=$(_cc_display_width "$s")
    if ((width <= w)); then
        printf '%s' "$s"
        pad=$((w - width))
        if ((pad > 0)); then
            printf '%*s' "$pad" ''
        fi
    else
        printf '%s...' "$(_cc_truncate_display "$s" $((w - 3)))"
    fi
}

# 已知配置项分组：组名<TAB>键列表（空格分隔），顺序即展示顺序。
_cc_group_lines() {
    printf '%s\t%s\n' \
        '网络与镜像' 'MIRROR_PROFILE MIRROR_PROVIDER MIRROR_OS_REPOS MIRROR_AUTO_LATENCY' \
        '仓库公钥' 'SURY_KEY_FINGERPRINT MARIADB_KEY_FINGERPRINT MYSQL_KEY_FINGERPRINT ALLOW_UNVERIFIED_REPO_KEYS' \
        '版本' 'NGINX_VERSION_DEFAULT PHP_VERSION_DEFAULT PHP_VERSION_POLICY DB_DEFAULT MARIADB_VERSION_DEFAULT MYSQL_VERSION_DEFAULT NODE_VERSION_DEFAULT NODE_VERSION_POLICY JDK_VERSION_DEFAULT JDK_VERSION_POLICY MAVEN_VERSION_DEFAULT MAVEN_VERSION_POLICY REDIS_VERSION_DEFAULT' \
        'Nginx' 'NGINX_METHOD NGINX_VERSION_POLICY NGINX_PKG_DEBIAN NGINX_PKG_RHEL NGINX_REPO_STABLE_DEBIAN NGINX_REPO_MAINLINE_DEBIAN NGINX_REPO_STABLE_RHEL NGINX_REPO_MAINLINE_RHEL NGINX_REPO_KEY_URL NGINX_REPO_KEY_FINGERPRINT NGINX_APT_KEYRING NGINX_APT_LIST NGINX_RPM_KEY_FILE NGINX_YUM_REPO NGINX_SOURCE_FALLBACK NGINX_WORKER_CONNECTIONS NGINX_WORKER_RLIMIT_NOFILE NGINX_LIMIT_ENABLE NGINX_LIMIT_REQ_RATE NGINX_LIMIT_CONN NGINX_OCSP_STAPLING NGINX_OCSP_RESOLVER' \
        '目录' 'NGINX_PREFIX NGINX_CONF WEB_ROOT_BASE LOG_DIR BACKUP_ROOT STATE_DIR SRC_CACHE_DIR SSL_DIR ACME_HOME RUNTIME_PREFIX RUNTIME_PROFILE_DIR COMPOSER_BIN' \
        '日志保留' 'LOG_KEEP_DAYS NGINX_LOG_KEEP_DAYS JOURNAL_MAX_USE' \
        '运行身份与参数' 'RUN_USER RUN_GROUP CLIENT_MAX_BODY_SIZE PHP_MEMORY_LIMIT PHP_UPLOAD_MAX_FILESIZE PHP_FPM_MAX_CHILDREN PHP_FPM_START_SERVERS PHP_FPM_MIN_SPARE_SERVERS PHP_FPM_MAX_SPARE_SERVERS DB_BIND_ADDRESS DB_BIND_FORCE DB_INNODB_BUFFER_POOL DB_MAX_CONNECTIONS DB_BACKUP_BEFORE_UPGRADE RENEW_CHECK_TIME REDIS_BIND_ADDRESS REDIS_PORT FIREWALL_AUTO_OPEN SELINUX_AUTO_ADAPT' \
        'HTTPS' 'ACME_CA ACME_ISSUE_MODE ACME_EMAIL ACME_WILDCARD' \
        '通知' 'NOTIFY_CHANNELS NOTIFY_WEBHOOK_TYPE NOTIFY_MAIL_TO' \
        '健康检查' 'HEALTH_SCHEDULE HEALTH_TIME HEALTH_CHECK_PORTS HEALTH_DISK_WARN HEALTH_DISK_CRIT HEALTH_MEM_WARN HEALTH_MEM_CRIT HEALTH_CERT_WARN_DAYS HEALTH_CERT_CRIT_DAYS HEALTH_BACKUP_WARN_HOURS HEALTH_BACKUP_CRIT_HOURS' \
        'JDK 安全基线' 'JDK_SECURITY_CHECK JDK_SECURITY_ALERT_LEVEL JDK_SECURITY_MIN_17 JDK_SECURITY_MIN_21 JDK_SECURITY_MIN_25 JDK_SECURITY_MIN_27 JDK_SECURITY_ADVISORY_17 JDK_SECURITY_ADVISORY_21 JDK_SECURITY_ADVISORY_25 JDK_SECURITY_ADVISORY_27 JDK_SECURITY_AFFECTED_ARCH JDK_SECURITY_CPU_FLAGS' \
        'PHP 安全基线' 'PHP_SECURITY_CHECK PHP_SECURITY_ALERT_LEVEL PHP_SECURITY_MIN_82 PHP_SECURITY_MIN_83 PHP_SECURITY_MIN_84 PHP_SECURITY_MIN_85 PHP_SECURITY_ADVISORY' \
        '系统基线' 'SYSCTL_TUNE SWAP_SIZE AUTO_SECURITY_UPDATES' \
        'Composer' 'COMPOSER_VERSION COMPOSER_SHA256 COMPOSER_DOWNLOAD_BASE' \
        'Memcached' 'MEMCACHED_PKG MEMCACHED_UNIT MEMCACHED_DROPIN MEMCACHED_BIND_ADDRESS MEMCACHED_PORT MEMCACHED_MEMORY_MB MEMCACHED_MAX_CONNECTIONS' \
        'PostgreSQL' 'POSTGRESQL_VERSION POSTGRESQL_PKG_DEBIAN POSTGRESQL_PKG_RHEL POSTGRESQL_UNIT POSTGRESQL_BIND_ADDRESS POSTGRESQL_PORT PGDG_APT_BASE PGDG_APT_KEY_FINGERPRINT PGDG_RPM_BASE PGDG_RPM_KEY_FINGERPRINT' \
        'fail2ban' 'FAIL2BAN_ENABLE FAIL2BAN_IGNOREIP FAIL2BAN_BANTIME FAIL2BAN_FINDITIME FAIL2BAN_MAXRETRY FAIL2BAN_JAILS FAIL2BAN_JAIL_FILE'
}

# ---------------------------------------------------------------------------
# config show
# ---------------------------------------------------------------------------

_cc_show_human() {
    local cfg group keys key val src
    cfg=$(_cc_config_file)
    printf '有效配置（主配置：%s）\n' "$cfg"
    printf '%s  %s  %s  %s\n' \
        "$(_cc_fit '分组' 16)" \
        "$(_cc_fit '键' 24)" \
        "$(_cc_fit '有效值' 26)" \
        "$(_cc_fit '来源' 26)"
    printf '%s\n' "$(printf -- '-%.0s' {1..98})"
    while IFS=$'\t' read -r group keys; do
        [[ -n $group ]] || continue
        for key in $keys; do
            if _cc_lookup_key "$key"; then
                val=$_CC_LOOKUP_VALUE
            else
                val=''
            fi
            val=$(_cc_mask_value "$key" "$val")
            src=$(_cc_source_label "$key")
            printf '%s  %s  %s  %s\n' \
                "$(_cc_fit "$group" 16)" \
                "$(_cc_fit "$key" 24)" \
                "$(_cc_fit "$val" 26)" \
                "$(_cc_fit "$src" 26)"
        done
    done < <(_cc_group_lines)
    printf '\n说明：来源 default = 仓库默认配置/lib 默认值；file:<路径> = 自定义配置副本；\n'
    printf '      cli = 本次 --set 覆盖；env = ONEGHOST_<KEY> 环境覆盖。\n'
}

_cc_show_json() {
    local cfg group keys key val src first=1
    cfg=$(_cc_config_file)
    printf '{"config_file":"%s","items":[' "$(_cc_json_escape "$cfg")"
    while IFS=$'\t' read -r group keys; do
        [[ -n $group ]] || continue
        for key in $keys; do
            if _cc_lookup_key "$key"; then
                val=$_CC_LOOKUP_VALUE
            else
                val=''
            fi
            val=$(_cc_mask_value "$key" "$val")
            src=$(_cc_source_label "$key")
            if ((first)); then
                first=0
            else
                printf ','
            fi
            printf '{"group":"%s","key":"%s","value":"%s","source":"%s"}' \
                "$(_cc_json_escape "$group")" \
                "$(_cc_json_escape "$key")" \
                "$(_cc_json_escape "$val")" \
                "$(_cc_json_escape "$src")"
        done
    done < <(_cc_group_lines)
    printf ']}\n'
}

_cc_show_shell() {
    local group keys key val
    while IFS=$'\t' read -r group keys; do
        [[ -n $group ]] || continue
        for key in $keys; do
            if _cc_lookup_key "$key"; then
                val=$_CC_LOOKUP_VALUE
            else
                val=''
            fi
            val=$(_cc_mask_value "$key" "$val")
            printf "%s='%s'\n" "$key" "$(_cc_shell_escape "$val")"
        done
    done < <(_cc_group_lines)
}

_cc_cmd_show() {
    local json=${1:-0} shell=${2:-0}
    if [[ ! -f $(_cc_config_file) ]]; then
        _cc_log WARN "主配置文件不存在：$(_cc_config_file)（将显示当前进程内的变量；只读）"
    fi
    if ((json)); then
        _cc_show_json
    elif ((shell)); then
        _cc_show_shell
    else
        _cc_show_human
    fi
    return 0
}

# ---------------------------------------------------------------------------
# config check
# ---------------------------------------------------------------------------

_cc_check_item() {
    local st=$1 label=$2 detail=${3:-}
    case $st in
        OK)
            _CC_PASS=$((_CC_PASS + 1))
            if [[ -n $detail ]]; then
                printf '  [ OK ] %s：%s\n' "$label" "$detail"
            else
                printf '  [ OK ] %s\n' "$label"
            fi
            ;;
        WARN)
            _CC_WARN=$((_CC_WARN + 1))
            if [[ -n $detail ]]; then
                printf '  [WARN] %s：%s\n' "$label" "$detail"
            else
                printf '  [WARN] %s\n' "$label"
            fi
            ;;
        FAIL)
            _CC_FAIL=$((_CC_FAIL + 1))
            if [[ -n $detail ]]; then
                printf '  [FAIL] %s：%s\n' "$label" "$detail"
            else
                printf '  [FAIL] %s\n' "$label"
            fi
            ;;
    esac
}

# 文件权限（八进制）。stat 语法 GNU / BSD 都试一遍，取不到返回空。
_cc_stat_mode() {
    local mode
    mode=$(stat -c '%a' "$1" 2>/dev/null) || mode=''
    if [[ -z $mode ]]; then
        mode=$(stat -f '%Lp' "$1" 2>/dev/null) || mode=''
    fi
    printf '%s' "$mode"
}

# 路径类配置项：*_DIR / *_CONF / *_ROOT / *_HOME 以及已知的非后缀路径键。
_cc_is_path_key() {
    case $1 in
        NGINX_PREFIX | NGINX_CONF | NGINX_VHOST_DIR | NGINX_SNIPPET_DIR | NGINX_LOG_DIR | NGINX_BIN | \
            WEB_ROOT_BASE | ACME_WEBROOT | SSL_DIR | ACME_HOME | STATE_DIR | BACKUP_ROOT | LOG_DIR | \
            SRC_CACHE_DIR | RUNTIME_PREFIX | RUNTIME_PROFILE_DIR | COMPOSER_BIN | DB_CONFIG_FILE | DB_CONFIG_DIR | DB_DATA_DIR | \
            FAIL2BAN_JAIL_FILE | MEMCACHED_DROPIN | *_DIR | *_CONF | *_ROOT | *_HOME)
            return 0
            ;;
    esac
    return 1
}

# 校验单个文件；结果直接打印，计数累加到 _CC_PASS/_CC_FAIL/_CC_WARN。
# 配置行是否夹带「会被 source 执行的命令」。
# 配置文件必须是纯变量赋值，但 bash 里 `A=1; rm -rf /` 也是合法语法；仅在子 shell
# source 取值的 check 会真的执行它。这里做引号感知扫描：单引号内一律安全；双引号内
# 仍会执行 $(...) 与反引号；注释在未加引号的 # 处截止。
_cc_line_has_command() {
    local line=${1-} i ch next q='' prev=''
    for ((i = 0; i < ${#line}; i++)); do
        ch=${line:i:1}
        if [[ $q == "'" ]]; then
            [[ $ch == "'" ]] && q=''
            prev=$ch
            continue
        fi
        if [[ $q == '"' ]]; then
            case $ch in
                '"') q='' ;;
                '\\') i=$((i + 1)) ;;
                '`') return 0 ;;
                '$') next=${line:i+1:1}; [[ $next == '(' ]] && return 0 ;;
            esac
            prev=$ch
            continue
        fi
        case $ch in
            "'"|'"') q=$ch ;;
            '#' ) [[ -z $prev || $prev == ' ' || $prev == $'\t' ]] && return 1 ;;
            '`' ) return 0 ;;
            ';'|'&'|'|'|'<'|'>') return 0 ;;
            '$' ) next=${line:i+1:1}; [[ $next == '(' ]] && return 0 ;;
        esac
        prev=$ch
    done
    return 1
}

_cc_check_file() {
    local file=$1
    local base=${file##*/}
    printf '检查配置文件：%s\n' "$file"

    if [[ ! -e $file ]]; then
        _cc_check_item FAIL '文件存在性' '文件不存在'
        printf '\n'
        return 0
    fi
    if [[ ! -f $file ]]; then
        _cc_check_item FAIL '文件类型' '不是普通文件'
        printf '\n'
        return 0
    fi
    _cc_check_item OK '文件存在性' '存在'
    if [[ ! -r $file ]]; then
        _cc_check_item FAIL '可读性' '当前用户不可读'
        printf '\n'
        return 0
    fi
    _cc_check_item OK '可读性' '可读'

    # 敏感配置文件权限：notify.conf 可能含 webhook 地址，宽于 600 只告警。
    if [[ $base == 'notify.conf' ]]; then
        local mode
        mode=$(_cc_stat_mode "$file")
        if [[ -n $mode && $mode =~ ^[0-7]+$ ]]; then
            if (( (8#$mode) & 8#077 )); then
                _cc_check_item WARN '权限' "当前 $mode，宽于 600（建议 chmod 600 $file）"
            else
                _cc_check_item OK '权限' "当前 $mode（仅属主可读写）"
            fi
        fi
    fi

    # 1) bash 语法
    local syncerr='' rc=0
    syncerr=$(bash -n "$file" 2>&1) || rc=$?
    if ((rc != 0)); then
        syncerr=$(printf '%s' "$syncerr" | head -n 3 | tr '\n' ' ')
        _cc_check_item FAIL '语法检查（bash -n）' "$syncerr"
        printf '\n'
        return 0
    fi
    _cc_check_item OK '语法检查（bash -n）' '通过'

    # 2) 行格式：只允许变量赋值 / 注释 / 空行
    local line lineno=0 bad=0 trimmed
    local -a badlines=()
    while IFS= read -r line || [[ -n $line ]]; do
        lineno=$((lineno + 1))
        trimmed=${line#"${line%%[![:space:]]*}"}
        [[ -z $trimmed ]] && continue
        [[ $trimmed == '#'* ]] && continue
        if [[ ! $trimmed =~ ^(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*= ]]; then
            bad=$((bad + 1))
            badlines+=("第 $lineno 行：$trimmed")
        elif _cc_line_has_command "$trimmed"; then
            bad=$((bad + 1))
            badlines+=("第 $lineno 行疑似夹带命令（禁止 ; & | < > 反引号 \$( )）：$trimmed")
        fi
    done < "$file"
    if ((bad)); then
        local b
        for b in "${badlines[@]}"; do
            _cc_check_item FAIL '行格式' "$b（只允许变量赋值 / 注释 / 空行）"
        done
        printf '\n'
        return 0
    fi
    _cc_check_item OK '行格式' "仅变量赋值 / 注释 / 空行（共 $lineno 行）"

    # 3) 取有效值：先收集赋值键名，去重后在子 shell 里 source。
    local keylist k
    keylist=$(sed -n -e 's/^[[:space:]]*export[[:space:]]\{1,\}//' \
        -e 's/^[[:space:]]*\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$file" 2>/dev/null)
    local -a keys=()
    local seen=' '
    for k in $keylist; do
        [[ -n $k ]] || continue
        case $seen in *" $k "*) continue ;; esac
        seen+="$k "
        keys+=("$k")
    done

    local -A vals=()
    if (( ${#keys[@]} )); then
        local dump kk vv
        dump=$( (
            # 子 shell 内 source：配置里的 $(...) 只在子进程执行，不污染调用方。
            . "$file" >/dev/null 2>&1
            for kk in "${keys[@]}"; do
                printf '%s\t%s\n' "$kk" "${!kk-}"
            done
        ) 2>/dev/null ) || dump=''
        while IFS=$'\t' read -r kk vv; do
            [[ -n $kk ]] || continue
            vals["$kk"]=$vv
        done <<< "$dump"
    fi

    # 4) 枚举值
    local -a enum_keys=(MIRROR_PROFILE DB_DEFAULT ACME_CA ACME_ISSUE_MODE
        ACME_WILDCARD ACME_INCLUDE_WWW NGINX_HSTS NOTIFY_CHANNELS
        HEALTH_SCHEDULE HEALTH_CHECK_PORTS SYSCTL_TUNE AUTO_SECURITY_UPDATES FAIL2BAN_ENABLE
        JDK_SECURITY_CHECK PHP_SECURITY_CHECK JDK_SECURITY_ALERT_LEVEL PHP_SECURITY_ALERT_LEVEL
        NGINX_METHOD NGINX_VERSION_POLICY NGINX_SOURCE_FALLBACK
        NGINX_LIMIT_ENABLE NGINX_OCSP_STAPLING DB_BIND_FORCE
        PHP_VERSION_POLICY NODE_VERSION_POLICY JDK_VERSION_POLICY MAVEN_VERSION_POLICY)
    local ek ev allowed desc token badtoken
    for ek in "${enum_keys[@]}"; do
        [[ -n ${vals[$ek]+x} ]] || continue
        ev=${vals[$ek]}
        [[ -z $ev ]] && continue
        allowed=''
        desc=''
        case $ek in
            MIRROR_PROFILE) allowed='off cn auto'; desc='off|cn|auto' ;;
            DB_DEFAULT) allowed='mariadb mysql none'; desc='mariadb|mysql|none' ;;
            ACME_CA) allowed='letsencrypt zerossl buypass'; desc='letsencrypt|zerossl|buypass' ;;
            NGINX_METHOD) allowed='source repo'; desc='source|repo' ;;
            NGINX_VERSION_POLICY) allowed='branch pin'; desc='branch|pin' ;;
            PHP_SECURITY_ALERT_LEVEL) allowed='warn crit'; desc='warn|crit' ;;
            PHP_VERSION_POLICY | NODE_VERSION_POLICY | JDK_VERSION_POLICY | MAVEN_VERSION_POLICY) allowed='branch pin'; desc='branch|pin' ;;
            ACME_ISSUE_MODE) allowed='webroot standalone dns'; desc='webroot|standalone|dns' ;;
            ACME_WILDCARD | ACME_INCLUDE_WWW | NGINX_HSTS | \
            HEALTH_SCHEDULE | HEALTH_CHECK_PORTS | JDK_SECURITY_CHECK | PHP_SECURITY_CHECK | NGINX_SOURCE_FALLBACK | \
            NGINX_LIMIT_ENABLE | NGINX_OCSP_STAPLING | DB_BIND_FORCE | \
            SYSCTL_TUNE | AUTO_SECURITY_UPDATES | FAIL2BAN_ENABLE) allowed='yes no'; desc='yes|no' ;;
            JDK_SECURITY_ALERT_LEVEL) allowed='warn crit'; desc='warn|crit' ;;
            NOTIFY_CHANNELS)
                badtoken=''
                local rest=$ev
                while [[ -n $rest ]]; do
                    token=${rest%%,*}
                    if [[ $rest == *,* ]]; then rest=${rest#*,}; else rest=''; fi
                    token=${token#"${token%%[![:space:]]*}"}
                    token=${token%"${token##*[![:space:]]}"}
                    [[ -z $token ]] && continue
                    case $token in
                        webhook | mail | none) ;;
                        *) badtoken=$token ;;
                    esac
                done
                if [[ -n $badtoken ]]; then
                    _cc_check_item FAIL "枚举 $ek=$ev" "含非法值 $badtoken（允许 webhook,mail,none 组合）"
                else
                    _cc_check_item OK "枚举 $ek=$ev" 'webhook,mail,none 组合'
                fi
                continue
                ;;
        esac
        case " $allowed " in
            *" $ev "*) _cc_check_item OK "枚举 $ek=$ev" "允许 $desc" ;;
            *) _cc_check_item FAIL "枚举 $ek=$ev" "非法值，允许 $desc" ;;
        esac
    done

    # JDK 安全基线：最低版本必须是完整补丁号，架构 / CPU 标志只做基本格式校验。
    local jb jk jv
    for jb in 17 21 25 27; do
        jk="JDK_SECURITY_MIN_$jb"
        [[ -n ${vals[$jk]+x} ]] || continue
        jv=${vals[$jk]}
        if [[ $jv =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
            _cc_check_item OK "$jk=$jv" '完整版本号'
        else
            _cc_check_item FAIL "$jk=$jv" '格式无效，应为完整版本号（如 21.0.13.1）'
        fi
    done
    if [[ -n ${vals[JDK_SECURITY_AFFECTED_ARCH]+x} ]]; then
        jv=${vals[JDK_SECURITY_AFFECTED_ARCH]}
        case $jv in
            '') _cc_check_item OK 'JDK_SECURITY_AFFECTED_ARCH=空' '按默认 x86_64 处理' ;;
            *[!A-Za-z0-9_.-]*) _cc_check_item FAIL "JDK_SECURITY_AFFECTED_ARCH=$jv" '只允许字母、数字、下划线、点和短横线' ;;
            *) _cc_check_item OK "JDK_SECURITY_AFFECTED_ARCH=$jv" '架构标识' ;;
        esac
    fi
    if [[ -n ${vals[JDK_SECURITY_CPU_FLAGS]+x} ]]; then
        jv=${vals[JDK_SECURITY_CPU_FLAGS]}
        case $jv in
            '') _cc_check_item OK 'JDK_SECURITY_CPU_FLAGS=空' '空值按受影响处理' ;;
            *[!A-Za-z0-9_[:space:]]*) _cc_check_item FAIL "JDK_SECURITY_CPU_FLAGS=$jv" '只允许指令集名称与空白' ;;
            *) _cc_check_item OK 'JDK_SECURITY_CPU_FLAGS' '指令集清单' ;;
        esac
    fi

    local php_branch phk phv
    # 不要硬编码分支列表：新增 PHP 版本时必须同步这里，否则新分支的安全基线
    # 静默不参与校验（8.6 加进来时就漏过——循环停在 85）。
    # 改为按「已配置的 PHP_SECURITY_MIN_*」逐个检查，新增配置自动生效。
    local -a _php_branches=()
    local _k _sec_root
    for _k in "${!vals[@]}"; do
        [[ $_k =~ ^PHP_SECURITY_MIN_([0-9]+)$ ]] && _php_branches+=("${BASH_REMATCH[1]}")
    done
    ((${#_php_branches[@]})) || _php_branches=(82 83 84 85)
    # 仓库根目录：运行时用 OG_ROOT；单独 source 本模块（测试 / 工具）时按
    # 本文件位置推导。以前写的是 $ROOT——运行时不存在，每次 config check
    # 都报 unbound variable，security.conf 的兜底扫描从未执行过。
    _sec_root=${OG_ROOT:-}
    [[ -n $_sec_root ]] || _sec_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd) || _sec_root=''
    while IFS= read -r _k; do
        [[ -n $_k ]] && _php_branches+=("$_k")
    done < <(grep -oE '^PHP_SECURITY_MIN_[0-9]+' "$_sec_root/config/security.conf" 2>/dev/null | sed 's/.*_//')
    mapfile -t _php_branches < <(printf '%s\n' "${_php_branches[@]}" | sort -uV)
    for php_branch in "${_php_branches[@]}"; do
        phk="PHP_SECURITY_MIN_$php_branch"
        [[ -n ${vals[$phk]+x} ]] || continue
        phv=${vals[$phk]}
        if [[ $phv =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
            _cc_check_item OK "$phk=$phv" '完整版本号'
        else
            _cc_check_item FAIL "$phk=$phv" '格式无效，应为完整版本号（如 8.4.28）'
        fi
    done

    # Nginx 仓库模式：目标版本必须是完整补丁号，公钥指纹固定。
    if [[ ${vals[NGINX_METHOD]:-} == repo ]]; then
        local ngv=${vals[NGINX_VERSION_DEFAULT]:-}
        if [[ $ngv =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            _cc_check_item OK "NGINX_METHOD=repo / NGINX_VERSION_DEFAULT=$ngv" '仓库模式使用完整补丁版本'
        else
            _cc_check_item FAIL "NGINX_METHOD=repo / NGINX_VERSION_DEFAULT=$ngv" '仓库模式需要完整补丁版本（如 1.30.9）'
        fi
        if [[ -n ${vals[NGINX_REPO_KEY_FINGERPRINT]+x} ]]; then
            local ngf=${vals[NGINX_REPO_KEY_FINGERPRINT]}
            if [[ $ngf =~ ^[0-9A-Fa-f]{40}$ ]]; then
                _cc_check_item OK 'NGINX_REPO_KEY_FINGERPRINT' '40 位公钥指纹'
            else
                _cc_check_item FAIL "NGINX_REPO_KEY_FINGERPRINT=$ngf" '应为 40 位十六进制指纹'
            fi
        fi
    fi

    # Nginx 并发 / 限流：auto 或 1-65535；速率形如 20r/s、600r/m。
    local nw
    for nw in NGINX_WORKER_CONNECTIONS NGINX_WORKER_RLIMIT_NOFILE; do
        [[ -n ${vals[$nw]+x} ]] || continue
        local nv=${vals[$nw]}
        if [[ $nv == auto ]]; then
            _cc_check_item OK "$nw=auto" '按 CPU / 内存推导'
        elif [[ $nv =~ ^[0-9]+$ ]] && (( 10#$nv >= 1 && 10#$nv <= 65535 )); then
            _cc_check_item OK "$nw=$nv" '1-65535'
        else
            _cc_check_item FAIL "$nw=$nv" '必须是 auto 或 1-65535 的整数'
        fi
    done
    if [[ -n ${vals[NGINX_LIMIT_REQ_RATE]+x} ]]; then
        local nlr=${vals[NGINX_LIMIT_REQ_RATE]}
        if [[ $nlr =~ ^[0-9]+[rR]/[sm]$ ]]; then
            _cc_check_item OK "NGINX_LIMIT_REQ_RATE=$nlr" '速率格式（20r/s / 600r/m）'
        else
            _cc_check_item FAIL "NGINX_LIMIT_REQ_RATE=$nlr" '格式应为 数字+r/s 或 数字+r/m'
        fi
    fi
    if [[ -n ${vals[NGINX_LIMIT_CONN]+x} ]]; then
        local nlc=${vals[NGINX_LIMIT_CONN]}
        if [[ $nlc =~ ^[0-9]+$ ]] && (( 10#$nlc >= 1 && 10#$nlc <= 100000 )); then
            _cc_check_item OK "NGINX_LIMIT_CONN=$nlc" '1-100000'
        else
            _cc_check_item FAIL "NGINX_LIMIT_CONN=$nlc" '必须是 1-100000 的整数'
        fi
    fi
    if [[ -n ${vals[NGINX_OCSP_RESOLVER]+x} ]]; then
        local nor=${vals[NGINX_OCSP_RESOLVER]}
        if [[ -n $nor && $nor != *';'* && $nor != *'{'* && $nor != *'}'* ]]; then
            _cc_check_item OK "NGINX_OCSP_RESOLVER=$nor" 'OCSP resolver 地址（空格分隔）'
        else
            _cc_check_item FAIL "NGINX_OCSP_RESOLVER=$nor" '不能为空，且不能含 ; { }'
        fi
    fi

    # 日志保留：auto 或 1-3650 天；数值同时用于 rotate（份数）与 maxage（按天硬删）。
    local lk lv
    for lk in LOG_KEEP_DAYS NGINX_LOG_KEEP_DAYS; do
        [[ -n ${vals[$lk]+x} ]] || continue
        lv=${vals[$lk]}
        if [[ $lv == auto ]]; then
            _cc_check_item OK "$lk=auto" '沿用各组默认保留天数'
        elif [[ $lv =~ ^[0-9]+$ ]] && (( 10#$lv >= 1 && 10#$lv <= 3650 )); then
            _cc_check_item OK "$lk=$lv" '1-3650 天（rotate + maxage）'
        else
            _cc_check_item FAIL "$lk=$lv" '必须是 auto 或 1-3650 的整数（天）'
        fi
    done

    # journald 上限：none / 空 = 不启用脚本上限；否则数字 + K/M/G/T（如 500M）。
    if [[ -n ${vals[JOURNAL_MAX_USE]+x} ]]; then
        local jmu=${vals[JOURNAL_MAX_USE]}
        if [[ -z $jmu || $jmu == none ]]; then
            _cc_check_item OK "JOURNAL_MAX_USE=${jmu:-空}" '不启用脚本上限（保留发行版默认）'
        elif [[ $jmu =~ ^[0-9]+[KMGTP]?$ ]]; then
            _cc_check_item OK "JOURNAL_MAX_USE=$jmu" 'journald SystemMaxUse'
        else
            _cc_check_item FAIL "JOURNAL_MAX_USE=$jmu" '必须是 none / 空，或数字 + K/M/G/T（如 500M）'
        fi
    fi

    # PHP-FPM pm.* 进程数：非负整数；脚本会再按 max_children 收口。
    if [[ -n ${vals[PHP_FPM_MAX_CHILDREN]+x} ]]; then
        local pfmc=${vals[PHP_FPM_MAX_CHILDREN]}
        if [[ $pfmc == auto ]]; then
            _cc_check_item OK 'PHP_FPM_MAX_CHILDREN=auto' '按内存 / pool 数推导'
        elif [[ $pfmc =~ ^[0-9]+$ ]] && (( 10#$pfmc >= 1 && 10#$pfmc <= 200 )); then
            _cc_check_item OK "PHP_FPM_MAX_CHILDREN=$pfmc" '1-200（每个 pool）'
        else
            _cc_check_item FAIL "PHP_FPM_MAX_CHILDREN=$pfmc" '必须是 auto 或 1-200 的整数'
        fi
    fi
    local pfk pfv
    for pfk in PHP_FPM_START_SERVERS PHP_FPM_MIN_SPARE_SERVERS PHP_FPM_MAX_SPARE_SERVERS; do
        [[ -n ${vals[$pfk]+x} ]] || continue
        pfv=${vals[$pfk]}
        if [[ $pfv =~ ^[0-9]+$ ]] && (( 10#$pfv <= 10000 )); then
            _cc_check_item OK "$pfk=$pfv" '0-10000 的整数'
        else
            _cc_check_item FAIL "$pfk=$pfv" '必须是 0-10000 的整数'
        fi
    done
    if [[ -n ${vals[DB_INNODB_BUFFER_POOL]+x} ]]; then
        local dbp=${vals[DB_INNODB_BUFFER_POOL]}
        if [[ $dbp == auto || $dbp =~ ^[0-9]+[GgMmKk]?$ ]]; then
            _cc_check_item OK "DB_INNODB_BUFFER_POOL=$dbp" 'auto 或容量（如 512M / 2G）'
        else
            _cc_check_item FAIL "DB_INNODB_BUFFER_POOL=$dbp" '必须是 auto 或数字 + K/M/G'
        fi
    fi
    if [[ -n ${vals[DB_MAX_CONNECTIONS]+x} ]]; then
        local dbmc=${vals[DB_MAX_CONNECTIONS]}
        if [[ $dbmc == auto || ( $dbmc =~ ^[0-9]+$ && 10#$dbmc -ge 1 && 10#$dbmc -le 100000 ) ]]; then
            _cc_check_item OK "DB_MAX_CONNECTIONS=$dbmc" 'auto 或 1-100000'
        else
            _cc_check_item FAIL "DB_MAX_CONNECTIONS=$dbmc" '必须是 auto 或 1-100000 的整数'
        fi
    fi
    if [[ -n ${vals[DB_BIND_ADDRESS]+x} ]]; then
        local dbba=${vals[DB_BIND_ADDRESS]}
        case $dbba in
            ''|localhost|::1|127.*) _cc_check_item OK "DB_BIND_ADDRESS=$dbba" '回环地址（默认仅本机）' ;;
            *) _cc_check_item WARN "DB_BIND_ADDRESS=$dbba" '非回环：安装时会二次确认，请先配置安全组/防火墙' ;;
        esac
    fi

    # 4b) swap 大小：空或「数字 + 可选 K/M/G/T」
    if [[ -n ${vals[SWAP_SIZE]+x} ]]; then
        local sv=${vals[SWAP_SIZE]}
        if [[ -z $sv ]]; then
            _cc_check_item OK 'SWAP_SIZE=空' '不创建 swap'
        elif [[ $sv =~ ^[0-9]+([KkMmGgTt])?$ ]]; then
            _cc_check_item OK "SWAP_SIZE=$sv" '数字 + 可选 K/M/G/T'
        else
            _cc_check_item FAIL "SWAP_SIZE=$sv" '格式无效，应为空或数字 + 可选 K/M/G/T（如 2G）'
        fi
    fi

    # 4c) Composer：固定版本 + 64 位 SHA256 + 下载地址
    if [[ -n ${vals[COMPOSER_VERSION]+x} ]]; then
        local cv=${vals[COMPOSER_VERSION]}
        if [[ $cv =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            _cc_check_item OK "COMPOSER_VERSION=$cv" '固定语义化版本'
        else
            _cc_check_item FAIL "COMPOSER_VERSION=$cv" '格式无效，应为完整版本号（如 2.11.4）'
        fi
    fi
    if [[ -n ${vals[COMPOSER_SHA256]+x} ]]; then
        local cs=${vals[COMPOSER_SHA256]}
        if [[ -z $cs ]]; then
            _cc_check_item FAIL 'COMPOSER_SHA256=空' '必须配置固定哈希，否则安装会中止'
        elif [[ $cs =~ ^[0-9a-fA-F]{64}$ ]]; then
            _cc_check_item OK 'COMPOSER_SHA256' '64 位十六进制（安装前强制校验）'
        else
            _cc_check_item FAIL 'COMPOSER_SHA256' '格式无效，应为 64 位十六进制'
        fi
    fi
    if [[ -n ${vals[COMPOSER_DOWNLOAD_BASE]+x} ]]; then
        local cu=${vals[COMPOSER_DOWNLOAD_BASE]}
        case $cu in
            https://*) _cc_check_item OK "COMPOSER_DOWNLOAD_BASE=$cu" 'HTTPS 下载地址' ;;
            '')        _cc_check_item FAIL 'COMPOSER_DOWNLOAD_BASE=空' '必须提供下载地址' ;;
            *)         _cc_check_item FAIL "COMPOSER_DOWNLOAD_BASE=$cu" '必须使用 https://' ;;
        esac
    fi

    # 4d) fail2ban：时间格式 / 重试次数 / ignoreip / jail 清单
    if [[ -n ${vals[FAIL2BAN_IGNOREIP]+x} ]]; then
        local fip=${vals[FAIL2BAN_IGNOREIP]}
        if [[ -z $fip ]]; then
            _cc_check_item FAIL 'FAIL2BAN_IGNOREIP=空' '至少保留 127.0.0.1/8 ::1，避免把本机锁死'
        elif [[ $fip =~ ^[A-Za-z0-9:._/-]+([[:space:]]+[A-Za-z0-9:._/-]+)*$ ]]; then
            _cc_check_item OK "FAIL2BAN_IGNOREIP=$fip" '地址 / CIDR / 主机名，空格分隔'
        else
            _cc_check_item FAIL "FAIL2BAN_IGNOREIP=$fip" '含非法字符（只允许地址 / CIDR / 主机名）'
        fi
    fi
    local fbkey fbval
    for fbkey in FAIL2BAN_BANTIME FAIL2BAN_FINDITIME; do
        [[ -n ${vals[$fbkey]+x} ]] || continue
        fbval=${vals[$fbkey]}
        if [[ ! $fbval =~ ^[0-9]+[smhdw]?$ && ! ( $fbkey == FAIL2BAN_BANTIME && $fbval =~ ^-[0-9]+[smhdw]?$ ) ]]; then
            _cc_check_item FAIL "$fbkey=$fbval" '格式无效，应为数字 + 可选 s/m/h/d/w（bantime 可为 -1）'
        else
            _cc_check_item OK "$fbkey=$fbval" '时间格式有效'
        fi
    done
    if [[ -n ${vals[FAIL2BAN_MAXRETRY]+x} ]]; then
        local fmr=${vals[FAIL2BAN_MAXRETRY]}
        if [[ $fmr =~ ^[0-9]+$ ]] && (( 10#$fmr >= 1 && 10#$fmr <= 100 )); then
            _cc_check_item OK "FAIL2BAN_MAXRETRY=$fmr" '1-100'
        else
            _cc_check_item FAIL "FAIL2BAN_MAXRETRY=$fmr" '必须是 1-100 的整数'
        fi
    fi
    if [[ -n ${vals[FAIL2BAN_JAILS]+x} ]]; then
        local fj badj='' seenj=' '
        for fj in ${vals[FAIL2BAN_JAILS]}; do
            case $seenj in *" $fj "*) continue ;; esac
            seenj="$seenj$fj "
            case $fj in
                sshd|nginx-http-auth|nginx-limit-req) ;;
                *) badj=$fj ;;
            esac
        done
        if [[ -z ${vals[FAIL2BAN_JAILS]} ]]; then
            _cc_check_item FAIL 'FAIL2BAN_JAILS=空' '至少启用 sshd'
        elif [[ -n $badj ]]; then
            _cc_check_item FAIL "FAIL2BAN_JAILS=${vals[FAIL2BAN_JAILS]}" "含不支持的 jail：$badj（可选 sshd / nginx-http-auth / nginx-limit-req）"
        else
            _cc_check_item OK "FAIL2BAN_JAILS=${vals[FAIL2BAN_JAILS]}" 'sshd / nginx-http-auth / nginx-limit-req'
        fi
    fi

    # 4e) 仓库公钥指纹：默认必须配置；填写时必须是 40 位十六进制。
    # 只有显式 ALLOW_UNVERIFIED_REPO_KEYS=yes 才允许留空临时放行。
    local fpk fpv fvp allow_unverified=${vals[ALLOW_UNVERIFIED_REPO_KEYS]:-no}
    for fpk in MARIADB_KEY_FINGERPRINT MYSQL_KEY_FINGERPRINT SURY_KEY_FINGERPRINT; do
        [[ -n ${vals[$fpk]+x} ]] || continue
        fpv=${vals[$fpk]}
        fvp=${fpv//[[:space:]]/}
        if [[ -z $fvp ]]; then
            if [[ $allow_unverified == yes ]]; then
                _cc_check_item WARN "$fpk=空" '未配置指纹；已由 ALLOW_UNVERIFIED_REPO_KEYS=yes 临时放行'
            else
                # 静态校验只告警：默认配置可以留空，但真正导入仓库公钥时
                # verify_key_fingerprint 会硬失败，必须填指纹或显式 override。
                _cc_check_item WARN "$fpk=空" '未配置指纹，导入仓库公钥时会被拒绝；请填写 40 位指纹（或 ALLOW_UNVERIFIED_REPO_KEYS=yes 临时放行）'
            fi
        elif [[ $fvp =~ ^[0-9A-Fa-f]{40}$ ]]; then
            _cc_check_item OK "$fpk=${fvp^^}" '40 位十六进制指纹'
        else
            _cc_check_item FAIL "$fpk=$fpv" '应为 40 位十六进制指纹（gpg --show-keys 的 fpr）'
        fi
    done
    if [[ -n ${vals[ALLOW_UNVERIFIED_REPO_KEYS]+x} ]]; then
        case ${vals[ALLOW_UNVERIFIED_REPO_KEYS]} in
            no)  _cc_check_item OK 'ALLOW_UNVERIFIED_REPO_KEYS=no' '公钥指纹不符时中止导入' ;;
            yes) _cc_check_item WARN 'ALLOW_UNVERIFIED_REPO_KEYS=yes' '指纹不符仅告警：仅限临时手工操作' ;;
            *)   _cc_check_item FAIL "ALLOW_UNVERIFIED_REPO_KEYS=${vals[ALLOW_UNVERIFIED_REPO_KEYS]}" '只能是 yes / no' ;;
        esac
    fi

    # 4f) Redis 源码版：默认无密码，只允许回环监听；端口在合法区间
    if [[ -n ${vals[REDIS_BIND_ADDRESS]+x} ]]; then
        local rb=${vals[REDIS_BIND_ADDRESS]} rbad=''
        local -a raddrs=()
        read -r -a raddrs <<<"$rb"
        if ((${#raddrs[@]} == 0)); then
            _cc_check_item FAIL 'REDIS_BIND_ADDRESS=空' '必须监听回环地址 127.x / ::1'
        else
            local ra
            for ra in "${raddrs[@]}"; do
                if [[ $ra == localhost || $ra == ::1 || $ra =~ ^127(\.[0-9]{1,3}){3}$ ]]; then
                    continue
                fi
                rbad=$ra
            done
            if [[ -n $rbad ]]; then
                _cc_check_item FAIL "REDIS_BIND_ADDRESS=$rb" "含非回环地址 $rbad（源码版无密码，禁止监听公网）"
            else
                _cc_check_item OK "REDIS_BIND_ADDRESS=$rb" '回环地址（无密码缓存不对外暴露）'
            fi
        fi
    fi
    if [[ -n ${vals[REDIS_PORT]+x} ]]; then
        local rp=${vals[REDIS_PORT]}
        if [[ $rp =~ ^[0-9]+$ ]] && (( 10#$rp >= 1 && 10#$rp <= 65535 )); then
            _cc_check_item OK "REDIS_PORT=$rp" '1-65535'
        else
            _cc_check_item FAIL "REDIS_PORT=$rp" '必须是 1-65535 的整数'
        fi
    fi

    # 4g) Memcached：只允许回环监听，端口 / 内存 / 连接数在安全范围
    if [[ -n ${vals[MEMCACHED_BIND_ADDRESS]+x} ]]; then
        local mcb=${vals[MEMCACHED_BIND_ADDRESS]}
        case $mcb in
            127.*|::1) _cc_check_item OK "MEMCACHED_BIND_ADDRESS=$mcb" '回环地址（无认证缓存不对外暴露）' ;;
            '')        _cc_check_item FAIL 'MEMCACHED_BIND_ADDRESS=空' '必须监听回环地址 127.x / ::1' ;;
            *)         _cc_check_item FAIL "MEMCACHED_BIND_ADDRESS=$mcb" '只允许回环地址 127.x / ::1' ;;
        esac
    fi
    if [[ -n ${vals[MEMCACHED_PORT]+x} ]]; then
        local mcp=${vals[MEMCACHED_PORT]}
        if [[ $mcp =~ ^[0-9]+$ ]] && (( 10#$mcp >= 1 && 10#$mcp <= 65535 )); then
            _cc_check_item OK "MEMCACHED_PORT=$mcp" '1-65535'
        else
            _cc_check_item FAIL "MEMCACHED_PORT=$mcp" '必须是 1-65535 的整数'
        fi
    fi
    if [[ -n ${vals[MEMCACHED_MEMORY_MB]+x} ]]; then
        local mcm=${vals[MEMCACHED_MEMORY_MB]}
        if [[ $mcm =~ ^[0-9]+$ ]] && (( 10#$mcm >= 1 && 10#$mcm <= 65536 )); then
            _cc_check_item OK "MEMCACHED_MEMORY_MB=$mcm" '1-65536'
        else
            _cc_check_item FAIL "MEMCACHED_MEMORY_MB=$mcm" '必须是 1-65536 的整数（MB）'
        fi
    fi
    if [[ -n ${vals[MEMCACHED_MAX_CONNECTIONS]+x} ]]; then
        local mcc=${vals[MEMCACHED_MAX_CONNECTIONS]}
        if [[ $mcc =~ ^[0-9]+$ ]] && (( 10#$mcc >= 1 && 10#$mcc <= 100000 )); then
            _cc_check_item OK "MEMCACHED_MAX_CONNECTIONS=$mcc" '1-100000'
        else
            _cc_check_item FAIL "MEMCACHED_MAX_CONNECTIONS=$mcc" '必须是 1-100000 的整数'
        fi
    fi
    if [[ -n ${vals[MEMCACHED_UNIT]+x} ]]; then
        local mcu=${vals[MEMCACHED_UNIT]}
        if [[ $mcu =~ ^[A-Za-z0-9_.@-]+$ ]]; then
            _cc_check_item OK "MEMCACHED_UNIT=$mcu" 'systemd unit 名称'
        else
            _cc_check_item FAIL "MEMCACHED_UNIT=$mcu" '含非法字符'
        fi
    fi

    # 4h) PostgreSQL：只允许回环监听，包名 / unit / 端口合法
    if [[ -n ${vals[POSTGRESQL_BIND_ADDRESS]+x} ]]; then
        local pgb=${vals[POSTGRESQL_BIND_ADDRESS]}
        case $pgb in
            127.*|::1) _cc_check_item OK "POSTGRESQL_BIND_ADDRESS=$pgb" '回环地址（对外访问需自行配置 pg_hba.conf）' ;;
            '')        _cc_check_item FAIL 'POSTGRESQL_BIND_ADDRESS=空' '必须监听回环地址 127.x / ::1' ;;
            *)         _cc_check_item FAIL "POSTGRESQL_BIND_ADDRESS=$pgb" '只允许回环地址 127.x / ::1' ;;
        esac
    fi
    if [[ -n ${vals[POSTGRESQL_PORT]+x} ]]; then
        local pgp=${vals[POSTGRESQL_PORT]}
        if [[ $pgp =~ ^[0-9]+$ ]] && (( 10#$pgp >= 1 && 10#$pgp <= 65535 )); then
            _cc_check_item OK "POSTGRESQL_PORT=$pgp" '1-65535'
        else
            _cc_check_item FAIL "POSTGRESQL_PORT=$pgp" '必须是 1-65535 的整数'
        fi
    fi
    if [[ -n ${vals[POSTGRESQL_VERSION]+x} ]]; then
        local pgv=${vals[POSTGRESQL_VERSION]}
        case $pgv in
            auto|'') _cc_check_item OK 'POSTGRESQL_VERSION=auto' '跟随发行版默认大版本' ;;
            *)
                if [[ ! $pgv =~ ^[0-9]+$ ]]; then
                    _cc_check_item FAIL "POSTGRESQL_VERSION=$pgv" '只接受 auto 或大版本号（如 17）'
                elif [[ -n ${POSTGRESQL_VERSION_CHOICES:-} && " ${POSTGRESQL_VERSION_CHOICES} " != *" $pgv "* ]]; then
                    _cc_check_item FAIL "POSTGRESQL_VERSION=$pgv" "不在 POSTGRESQL_VERSION_CHOICES（${POSTGRESQL_VERSION_CHOICES}）内"
                else
                    _cc_check_item OK "POSTGRESQL_VERSION=$pgv" '显式大版本（发行版无版本化包时用 PGDG 官方仓库）'
                fi ;;
        esac
    fi
    if [[ -n ${vals[POSTGRESQL_UNIT]+x} ]]; then
        local pgu=${vals[POSTGRESQL_UNIT]}
        if [[ $pgu =~ ^[A-Za-z0-9_.@-]+$ ]]; then
            _cc_check_item OK "POSTGRESQL_UNIT=$pgu" 'systemd unit 名称'
        else
            _cc_check_item FAIL "POSTGRESQL_UNIT=$pgu" '含非法字符'
        fi
    fi
    local pgpk
    for pgpk in POSTGRESQL_PKG_DEBIAN POSTGRESQL_PKG_RHEL; do
        [[ -n ${vals[$pgpk]+x} ]] || continue
        if [[ ${vals[$pgpk]} =~ ^[A-Za-z0-9][A-Za-z0-9+._-]*$ ]]; then
            _cc_check_item OK "$pgpk=${vals[$pgpk]}" '软件包名'
        else
            _cc_check_item FAIL "$pgpk=${vals[$pgpk]}" '含非法字符'
        fi
    done

    # 5) 路径类：必须绝对路径、不能含空格
    local pk pv
    if (( ${#keys[@]} )); then
        for pk in "${keys[@]}"; do
            _cc_is_path_key "$pk" || continue
            [[ -n ${vals[$pk]+x} ]] || continue
            pv=${vals[$pk]}
            [[ -z $pv ]] && continue
            case $pv in
                /*)
                    case $pv in
                        *' '*)
                            _cc_check_item FAIL "路径 $pk=$pv" '不能包含空格'
                            ;;
                        *) _cc_check_item OK "路径 $pk=$pv" '绝对路径' ;;
                    esac
                    ;;
                *)
                    _cc_check_item FAIL "路径 $pk=$pv" '必须是绝对路径（以 / 开头）'
                    ;;
            esac
        done
    fi

    printf '\n'
    return 0
}

_cc_cmd_check() {
    local -a files=()
    if (($#)); then
        files=("$@")
    else
        files=("$(_cc_config_file)")
        # 存在覆盖层时一并检查：语法错误会让所有动作在启动阶段失败。
        local _lc
        _lc="$(dirname "$(_cc_config_file)")/local.conf"
        [[ -f $_lc ]] && files+=("$_lc")
    fi
    local file
    for file in "${files[@]}"; do
        _cc_check_file "$file"
    done
    printf '汇总：通过 %d / 失败 %d（警告 %d）\n' "$_CC_PASS" "$_CC_FAIL" "$_CC_WARN"
    if ((_CC_FAIL > 0)); then
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# config init
# ---------------------------------------------------------------------------

_cc_cmd_init() {
    local dest=${1:-} force=${2:-0}
    local src_dir
    src_dir=$(_cc_config_dir)

    if [[ -z ${dest:-} ]]; then
        if [[ -n ${_CC_CFG_OVERRIDE:-} ]]; then
            dest=$(dirname "$_CC_CFG_OVERRIDE")
        else
            dest="$PWD/oneghost.local"
        fi
    fi

    if [[ ! -f "$src_dir/versions.conf" ]]; then
        _cc_log ERROR "找不到仓库默认配置：$src_dir/versions.conf（模块可能不完整）"
        return 1
    fi

    if ! mkdir -p "$dest" 2>/dev/null; then
        _cc_log ERROR "无法创建目标目录：$dest"
        return 1
    fi
    if [[ ! -d $dest || ! -w $dest ]]; then
        _cc_log ERROR "目标目录不可写：$dest"
        return 1
    fi

    local name src dst rc=0
    local -a copied=()
    for name in versions.conf mirrors.conf notify.conf runtimes.conf; do
        src="$src_dir/$name"
        [[ -f $src ]] || continue
        dst="$dest/$name"
        if [[ -e $dst ]] && ((force == 0)); then
            printf '  [FAIL] 目标已存在，未覆盖：%s（如需覆盖请加 --force）\n' "$dst"
            rc=1
            continue
        fi
        # install -m 600 原子写入：不要先 cp（默认 644）再 chmod，中间存在密钥可读窗口
        if ! install -m 600 -- "$src" "$dst" 2>/dev/null; then
            printf '  [FAIL] 复制失败：%s -> %s\n' "$src" "$dst"
            rc=1
            continue
        fi
        printf '  [ OK ] 已写入：%s（600）\n' "$dst"
        copied+=("$dst")
    done

    if (( ${#copied[@]} )); then
        printf '\n已初始化 %d 个配置文件到：%s\n' "${#copied[@]}" "$dest"
        printf '下一步：\n  sudo bash oneghost --config %s/versions.conf install --with nginx,php,mariadb\n' "$dest"
        printf '   （修改 %s 下的副本后，用上面的 --config 指定即可；仓库文件不会被改动。）\n' "$dest"
        printf '   安全基线 config/security.conf 由方案版本维护，不复制到副本；health 始终读取仓库版本。\n'
    fi
    if ((rc != 0)); then
        printf '\n提示：目标目录里已有同名文件，确认要覆盖时重跑：bash oneghost config init %s --force\n' "$dest"
    fi
    return $rc
}

# ---------------------------------------------------------------------------
# config get
# ---------------------------------------------------------------------------

_cc_cmd_get() {
    local key=${1:-}
    if [[ -z $key ]]; then
        _cc_log ERROR 'config get 需要一个配置项名称，例如：config get NGINX_VERSION_DEFAULT'
        return 2
    fi
    if [[ ! $key =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        _cc_log ERROR "非法配置项名称：$key"
        return 2
    fi
    if _cc_lookup_key "$key"; then
        # 原始值，不带换行；敏感值同样脱敏，避免 --json/get 泄露密钥。
        _cc_mask_value "$key" "$_CC_LOOKUP_VALUE"
        return 0
    fi
    _cc_log ERROR "未知或未设置的配置项：$key"
    return 1
}

# ---------------------------------------------------------------------------
# config path
# ---------------------------------------------------------------------------

_cc_cmd_path() {
    local dir main f
    dir=$(_cc_config_dir)
    main=$(_cc_config_file)

    printf '配置解析顺序（只读，不创建任何目录）：\n'
    printf '  仓库默认目录：%s\n' "$dir"
    for f in versions.conf mirrors.conf notify.conf runtimes.conf security.conf local.conf; do
        if [[ -f "$dir/$f" ]]; then
            printf '    [ OK ] %s\n' "$dir/$f"
        elif [[ $f == 'security.conf' ]]; then
            printf '    [WARN] %s（不存在：JDK 安全基线告警将跳过）\n' "$dir/$f"
        elif [[ $f == 'runtimes.conf' ]]; then
            printf '    [WARN] %s（不存在，可选；Node.js/JDK/Maven 用内置默认值）\n' "$dir/$f"
        elif [[ $f == 'local.conf' ]]; then
            printf '    [ -- ] %s（不存在，可选；用于只写要覆盖的键）\n' "$dir/$f"
        else
            printf '    [WARN] %s（不存在）\n' "$dir/$f"
        fi
    done

    printf '  当前生效主配置：%s' "$main"
    if [[ -f $main ]]; then
        printf '（存在）\n'
    else
        printf '（不存在）\n'
    fi
    if [[ -n ${_CC_CFG_OVERRIDE:-} || ( -n ${CONFIG_FILE:-} && ${CONFIG_FILE} != "$dir/versions.conf" ) ]]; then
        printf '    同目录优先：%s 下的 mirrors.conf / notify.conf / runtimes.conf / local.conf 会覆盖仓库默认\n' "$(dirname "$main")"
    fi

    if declare -p OG_LOADED_CONFIGS >/dev/null 2>&1 && (( ${#OG_LOADED_CONFIGS[@]} )); then
        printf '  本次进程已加载：\n'
        for f in "${OG_LOADED_CONFIGS[@]}"; do
            [[ -n $f ]] && printf '    %s\n' "$f"
        done
    fi
    printf '\n说明：按 仓库默认 → 自定义副本同目录 → 主配置 → local.conf 的顺序加载，后者覆盖前者。\n'
    return 0
}

# ---------------------------------------------------------------------------
# 帮助与入口
# ---------------------------------------------------------------------------

_cc_cmd_help() {
    cat <<'EOF'
用法：bash oneghost config <子命令> [选项]

子命令：
  show                 查看有效配置及各配置项来源（默认子命令）
  check [FILE...]      校验配置文件（无参数时校验当前主配置）；支持一次校验多个文件
  init [DEST]          复制仓库默认配置到 DEST（默认 ./oneghost.local）；
                       传 --config FILE 时使用该文件所在目录；已存在同名文件默认拒绝
  get KEY              打印某个配置项的有效值（不带换行；敏感键脱敏为 ********）
  path                 打印配置文件解析顺序与是否存在

来源（show 的「来源」列）：default = 仓库默认配置 / lib 默认值；
file:<路径> = --config 指定的自定义副本；cli = 本次 --set 覆盖；
env = ONEGHOST_<KEY> 环境变量覆盖。

公共选项：
  --json               show 输出机器可读 JSON（值正确转义）
  --shell              show 输出可 source 的 KEY='value' 赋值
  --sources            显式显示「来源」列（show 默认已显示）
  --config FILE        show/check 使用指定配置文件；init 取该文件所在目录
  --force              init 覆盖已存在的同名文件
  -h, --help           显示本帮助

检查项：文件存在性 / 可读性 / bash -n 语法 / 行格式（只允许变量赋值、注释、空行；拦截 ; & | < > 反引号 $() 命令注入）/
枚举值（MIRROR_PROFILE、DB_DEFAULT、ACME_CA、ACME_ISSUE_MODE、ACME_WILDCARD、
ACME_INCLUDE_WWW、NGINX_HSTS、NOTIFY_CHANNELS）/ 路径类（必须绝对路径、不含空格）/
notify.conf 权限（宽于 600 告警）。

示例：
  bash oneghost config show
  bash oneghost config show --json
  bash oneghost config show --shell
  bash oneghost config check
  bash oneghost config check /tmp/my-versions.conf
  bash oneghost config init /etc/oneghost
  bash oneghost config get NGINX_VERSION_DEFAULT
  bash oneghost config path
EOF
}

# 入口：Lead 把 `oneghost config` 之后的原始参数整体传进来。
# 返回 0 成功 / 1 校验或执行失败 / 2 用法错误。
config_cmd_main() {
    _CC_CFG_OVERRIDE=''
    _CC_PASS=0
    _CC_FAIL=0
    _CC_WARN=0

    local subcmd='' json=0 shell=0 sources=0 force=0
    local -a pos=()
    while (($#)); do
        case $1 in
            --json) json=1; shift ;;
            --shell) shell=1; shift ;;
            --sources) sources=1; shift ;;
            --config)
                (($# >= 2)) && [[ -n ${2:-} ]] || {
                    printf '[FAIL] config 参数 --config 缺少值\n' >&2
                    return 2
                }
                _CC_CFG_OVERRIDE=$2
                shift 2
                ;;
            --config=*)
                _CC_CFG_OVERRIDE=${1#*=}
                [[ -n $_CC_CFG_OVERRIDE ]] || {
                    printf '[FAIL] config 参数 --config= 缺少值\n' >&2
                    return 2
                }
                shift
                ;;
            --force) force=1; shift ;;
            -h | --help) subcmd='help'; shift ;;
            --)
                shift
                while (($#)); do pos+=("$1"); shift; done
                ;;
            -*)
                printf '[FAIL] 未知选项：%s\n' "$1" >&2
                _cc_cmd_help >&2
                return 2
                ;;
            *)
                if [[ -z $subcmd ]]; then
                    subcmd=$1
                else
                    pos+=("$1")
                fi
                shift
                ;;
        esac
    done

    case $subcmd in
        '' | show) _cc_cmd_show "$json" "$shell" "$sources" ;;
        check)
            if (( ${#pos[@]} )); then
                _cc_cmd_check "${pos[@]}"
            else
                _cc_cmd_check
            fi
            ;;
        init)
            if (( ${#pos[@]} )); then
                _cc_cmd_init "${pos[0]}" "$force"
            else
                _cc_cmd_init '' "$force"
            fi
            ;;
        get)
            if (( ${#pos[@]} )); then
                _cc_cmd_get "${pos[0]}"
            else
                _cc_cmd_get ''
            fi
            ;;
        path) _cc_cmd_path ;;
        help) _cc_cmd_help; return 0 ;;
        *)
            printf '[FAIL] 未知 config 子命令：%s\n' "$subcmd" >&2
            _cc_cmd_help >&2
            return 2
            ;;
    esac
}
