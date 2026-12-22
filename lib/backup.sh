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
    # 排除规则要在「全量 / 选择性」两条路径上都生效。
    # 原来只建在下面的全量分支里，导致「只备份某几个站点」时
    # cache / node_modules / logs 全被打进归档——备份体积可能翻几倍。
    read -r -a pats <<<"${BACKUP_SITE_EXCLUDES:-}" || pats=()
    # BACKUP_SITE_EXCLUDES 留空是合法配置（排除任何目录）：
    # bash 4.2/4.3 + set -u 下展开空数组会 unbound variable，必须加守卫。
    for x in ${pats[@]+"${pats[@]}"}; do
        [[ -n $x ]] || continue
        ex+=("--exclude=$x")
        case $x in
            ./*) ;;
            *) ex+=("--exclude=./$x") ;;
        esac
    done
    # 指定站点时只打包这些目录（仍从 $WEB_ROOT_BASE 相对打包，
    # 保持与全量备份相同的归档结构，恢复逻辑不用区分两种形态）。
    # BACKUP_SITE_NAMES 可能是数组（菜单选的）或逗号串（测试/外部注入），两种都接受
    local _site_sel=''
    if declare -p BACKUP_SITE_NAMES >/dev/null 2>&1; then
        # ${arr[*]} 在空数组 + set -u 下会展开成字面量 "()"（某些 bash 版本），
        # 直接拼进 tar 参数会变成 "站点目录不存在：/path/()"。
        # 用 ${arr[@]+"${arr[@]}"} 惯用法，空数组时得到空串。
        if (( ${#BACKUP_SITE_NAMES[@]} > 0 )); then
            _site_sel="${BACKUP_SITE_NAMES[*]}"
        fi
    fi
    _site_sel=${_site_sel//,/ }
    if [[ -n ${_site_sel// /} ]]; then
        local -a picks=()
        local _n
        IFS=$' \t' read -r -a picks <<<"$_site_sel"
        local -a members=()
        for _n in "${picks[@]}"; do
            _n=${_n// /}
            [[ -n $_n ]] || continue
            [[ -d $WEB_ROOT_BASE/$_n ]] || { log_error "站点目录不存在：$WEB_ROOT_BASE/$_n"; return 1; }
            members+=("./$_n")
        done
        if (( ${#members[@]} )); then
            log_info "站点范围：指定 ${#members[@]} 个目录（${members[*]}）"
            tar -czf "$out" -C "$WEB_ROOT_BASE" "${ex[@]}" "${members[@]}" >>"${OG_LOG:-/dev/null}" 2>&1 \
                || { log_error "站点归档失败：$WEB_ROOT_BASE"; return 1; }
            printf '%s' "$out"
            return 0
        fi
    fi
    # read -a 只按空白拆分，不做路径展开；全局 shopt nullglob 下
    # `for x in */cache/*` 会被展开成零个词，导致排除规则静默丢失。
    # （排除规则已在函数开头统一构建，这里直接使用 $ex）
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
    # 计数必须在 ws_manifest_flush 落盘之后才准：MANIFEST 的条目先攒在内存里
    # （见 _ws_manifest_add），此时文件可能还不存在或还是旧的，直接读会得到 0
    # ——真机实测备份里有 12 项配置，恢复计划却显示「配置条目：0」。
    ws_manifest_flush
    count=$(awk -F'\t' '!/^#/ && NF >= 3 { n++ } END { print n + 0 }' \
        "$OG_BACKUP_DIR/MANIFEST.txt" 2>/dev/null || printf '0')
    # 记录本次备份的「范围」，恢复时据此告诉用户会覆盖什么、什么不动。
    # 全量备份时 *_SCOPE=all 且名字为空，恢复行为与以前完全一致。
    local _bmeta_db_scope='all' _bmeta_db_names='' _bmeta_sites_scope='all'
    local _bmeta_sites_names='' _bmeta_config=1
    if [[ -n ${DB_BACKUP_NAMES:-} ]]; then
        _bmeta_db_scope='selected'
        _bmeta_db_names="${DB_BACKUP_NAMES// /}"
    fi
    local _site_sel2=''
    if declare -p BACKUP_SITE_NAMES >/dev/null 2>&1; then
        _site_sel2="${BACKUP_SITE_NAMES[*]:-}"
    fi
    _site_sel2=${_site_sel2// /,}
    _site_sel2=${_site_sel2//,,/,}
    if [[ -n ${_site_sel2//,/} ]]; then
        _bmeta_sites_scope='selected'
        _bmeta_sites_names="${_site_sel2#,}"
        _bmeta_sites_names="${_bmeta_sites_names%,}"
    fi
    [[ ${BACKUP_SEL_CONFIG:-1} == 0 ]] && _bmeta_config=0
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
BACKUP_DB_SCOPE="${_bmeta_db_scope}"
BACKUP_DB_NAMES="${_bmeta_db_names}"
BACKUP_SITES_SCOPE="${_bmeta_sites_scope}"
BACKUP_SITES_NAMES="${_bmeta_sites_names}"
BACKUP_CONFIG_INCLUDED="${_bmeta_config}"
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

    # BACKUP_SEL_* 来自交互菜单（只手动备份会设置）；未设置时按全量处理，
    # 定时备份与命令行调用行为不变。
    if [[ ${BACKUP_SEL_CONFIG:-1} != 0 ]] && ! is_true "${BACKUP_SKIP_CONFIG:-no}"; then
        while IFS= read -r p; do
            [[ -n $p && -e $p ]] || continue
            backup_path "$p" >/dev/null || return 1
        done < <(_backup_config_targets)
    fi

    if [[ ${BACKUP_SEL_DB:-1} != 0 ]] && ! is_true "${BACKUP_SKIP_DB:-no}"; then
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

    # 站点是否备份：菜单选择优先，没选过（未初始化）时看配置项。
    # 注意不能写成 ${BACKUP_SEL_SITES:-}——它被初始化为 0（全局默认），
    # 那样只要没人走过菜单，BACKUP_INCLUDE_SITES=yes 就永远被忽略，
    # 站点静默不备份（实测：定时备份丢站点文件就是这么来的）。
    local _want_sites=0
    if [[ -n ${BACKUP_SEL_SITES_SET:-} ]]; then
        _want_sites=${BACKUP_SEL_SITES:-0}
    elif is_true "${BACKUP_INCLUDE_SITES:-no}"; then
        _want_sites=1
    fi
    if (( _want_sites )); then
        sites_file=$(_backup_sites_archive) || {
            log_error "站点目录备份失败：$WEB_ROOT_BASE"
            return 1
        }
        sites_file=${sites_file#"$OG_BACKUP_DIR"/}
    fi

    _backup_write_meta "$kind" "$db_file" "$pg_file" "$sites_file" || return 1
    # 必须在生成 SHA256SUMS 之前落盘：校验清单覆盖目录内所有文件，
    # MANIFEST 晚写会让「备份自检」必然报校验失败。
    ws_manifest_flush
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
    # 加密钩子可能改写目录内文件：加密后再保证清单已落盘，保持与校验文件一致。
    ws_manifest_flush
    if ! _backup_run_hook '离站' "${BACKUP_OFFSITE_CMD:-}"; then
        log_error '本次备份未完成离站钩子；本地备份保留，请修复后重跑'
        return 1
    fi
    # 配置条目由 backup_path 写进内存去重集合，必须在钩子全部跑完之后落盘：
    # 钩子 / 校验文件都会读 MANIFEST，提前写出的半份清单会被当成完整清单。
    ws_manifest_flush
    return 0
}

# 安装完成后的基线备份。
# 只告警不阻断：安装本身已经成功，备份失败不该让用户以为安装失败。
# 返回 0 恒成立，调用方无需判断。
install_baseline_backup() {
    # 已有完整备份就不重复做（重跑 install 的常见情形）
    local d has=0
    for d in "${BACKUP_ROOT:-/var/backups/oneghost}"/run-*; do
        [[ -d $d && -f $d/.backup-meta ]] && { has=1; break; }
    done
    if (( has )); then
        log_info '已有备份存在，跳过基线备份（需要新备份请执行 sudo bash oneghost backup）'
        return 0
    fi
    log_step '基线备份（消除「装机 → 首次定时备份」之间的空窗）'
    local _prev_kind=${BACKUP_KIND:-manual} rc=0
    BACKUP_KIND=baseline
    # 备份期间不弹交互菜单
    BACKUP_NONINTERACTIVE=1
    if backup_check_disk_space; then
        if backup_create; then
            backup_track_success || true
            backup_summary "${OG_BACKUP_DIR:-}"
            log_info "基线备份完成：${OG_BACKUP_DIR:-}"
        else
            rc=1
        fi
    else
        rc=1
    fi
    BACKUP_KIND=$_prev_kind
    BACKUP_NONINTERACTIVE=0
    if (( rc != 0 )); then
        backup_cleanup_failed "${OG_BACKUP_DIR:-}"
        backup_track_failure 'baseline' || true
        log_warn '基线备份失败（不影响安装完成）'
        log_warn '  安装已成功；请清理磁盘或排查后手动执行：sudo bash oneghost backup'
        return 0
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 备份可恢复性验证（只读，不导入）
# ---------------------------------------------------------------------------
# 只做结构与完整性校验，不连接数据库执行任何 SQL：
#   - 全量导入需要把 dump 里的库名加前缀改写，而 dump 里的数据内容也可能
#     包含同样的字符串，改写有误伤风险。验证功能不该比被验证对象更危险。
#   - 结构完整 + gzip 可解压 + 版本兼容，已经能挡住绝大多数「备份根本用不了」
#     的情况（截断、空文件、版本不匹配）。
# 真正的内容正确性要靠恢复演练，末尾明确告知用户这一点。
backup_verify_dir() {
    local dir=${1:?} rc=0 step=0 total=5
    local db_file='' dump_hdr='' dump_ver='' my_ver='' n_db=0 tail_ok=0

    printf '\n===== 备份可恢复性验证 =====\n' >&2
    printf '  备份   %s\n\n' "$dir" >&2

    # 1) SHA256SUMS
    step=$((step+1))
    if [[ -f $dir/SHA256SUMS ]]; then
        if ( cd "$dir" && sha256sum -c SHA256SUMS >/dev/null 2>&1 ); then
            printf '  [%d/%d] SHA256 校验 ......... ✓\n' "$step" "$total" >&2
        else
            printf '  [%d/%d] SHA256 校验 ......... ✗ 校验和不匹配（文件被改动或损坏）\n' "$step" "$total" >&2
            rc=1
        fi
    else
        printf '  [%d/%d] SHA256 校验 ......... ⚠ 缺少 SHA256SUMS，无法校验\n' "$step" "$total" >&2
    fi

    db_file=$(find "$dir" -maxdepth 2 -name 'db-*.sql.gz' 2>/dev/null | head -1)
    if [[ -z $db_file ]]; then
        printf '  [%d/%d] gzip 完整性 ......... ⚠ 本次备份不含数据库 dump\n' $((step+1)) "$total" >&2
        printf '  [%d/%d] dump 头部 ........... ⚠ 跳过\n' $((step+2)) "$total" >&2
        printf '  [%d/%d] 版本兼容 ........... ⚠ 跳过\n' $((step+3)) "$total" >&2
        printf '  [%d/%d] 语句结构 ........... ⚠ 跳过\n' $((step+4)) "$total" >&2
        printf '\n  结论：配置备份结构可读（未包含数据库，无法验证数据可恢复性）\n' >&2
        return $rc
    fi

    # 2) gzip 完整性：解压全部内容丢弃，确认不报错
    step=$((step+1))
    if gzip -t "$db_file" 2>/dev/null; then
        printf '  [%d/%d] gzip 完整性 ......... ✓\n' "$step" "$total" >&2
    else
        printf '  [%d/%d] gzip 完整性 ......... ✗ 解压失败（文件截断或损坏）\n' "$step" "$total" >&2
        return 1
    fi

    # 3) dump 头部
    step=$((step+1))
    dump_hdr=$(gzip -dc "$db_file" 2>/dev/null | head -20 | grep -m1 -E '^-- (MySQL|MariaDB) dump' || printf '')
    if [[ -n $dump_hdr ]]; then
        printf '  [%d/%d] dump 头部 ........... ✓  %s\n' "$step" "$total" "${dump_hdr#-- }" >&2
    else
        printf '  [%d/%d] dump 头部 ........... ✗ 不是有效的 dump 文件\n' "$step" "$total" >&2
        rc=1
    fi

    # 4) 版本兼容：dump 头里的 Server version vs 本机
    step=$((step+1))
    dump_ver=$(gzip -dc "$db_file" 2>/dev/null | head -30 \
        | sed -n 's/^-- Server version[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -1)
    my_ver=''
    if declare -F db_server_binary_version >/dev/null 2>&1; then
        my_ver=$(db_server_binary_version "$(db_installed_type 2>/dev/null || printf 'mysql')" 2>/dev/null || printf '')
    fi
    if [[ -n $dump_ver && -n $my_ver ]]; then
        # 只比较大版本：同一大版本的 dump 可以导入，跨大版本才需要评估
        if [[ ${dump_ver%%.*} == "${my_ver%%.*}" ]]; then
            printf '  [%d/%d] 版本兼容 ........... ✓  %s → 本机 %s\n' "$step" "$total" "$dump_ver" "$my_ver" >&2
        else
            printf '  [%d/%d] 版本兼容 ........... ⚠ dump 为 %s，本机 %s（跨大版本导入需评估）\n' \
                "$step" "$total" "$dump_ver" "$my_ver" >&2
        fi
    elif [[ -n $dump_ver ]]; then
        printf '  [%d/%d] 版本兼容 ........... ✓  dump 为 %s（本机版本未知）\n' "$step" "$total" "$dump_ver" >&2
    else
        printf '  [%d/%d] 版本兼容 ........... ⚠ dump 未标注版本\n' "$step" "$total" >&2
    fi

    # 5) 语句结构：CREATE DATABASE 计数 + 结尾是否完整
    step=$((step+1))
    n_db=$(gzip -dc "$db_file" 2>/dev/null | grep -c '^CREATE DATABASE' || printf '0')
    tail_ok=0
    gzip -dc "$db_file" 2>/dev/null | tail -5 | grep -qE '^-- Dump completed' && tail_ok=1
    if (( n_db > 0 && tail_ok )); then
        printf '  [%d/%d] 语句结构 ........... ✓  %s 个 CREATE DATABASE，结尾完整\n' "$step" "$total" "$n_db" >&2
    elif (( n_db > 0 )); then
        printf '  [%d/%d] 语句结构 ........... ⚠  %s 个库，但结尾缺少 Dump completed（可能截断）\n' \
            "$step" "$total" "$n_db" >&2
        rc=1
    else
        printf '  [%d/%d] 语句结构 ........... ⚠  未找到 CREATE DATABASE（全库 dump 通常含此项）\n' \
            "$step" "$total" >&2
    fi

    printf '\n' >&2
    if (( rc == 0 )); then
        printf '  结论：结构完整，可以导入 ✓\n' >&2
    else
        printf '  结论：该备份存在问题，不建议直接用于恢复 ✗\n' >&2
    fi
    # 这句必须说：否则用户会以为「验证通过 = 数据一定对」
    printf '  注意：这是结构验证，不保证数据内容无误；\n' >&2
    printf '        建议定期在测试机做一次真实恢复演练。\n' >&2
    return $rc
}

# 验证最近一次完整备份
backup_verify_latest() {
    local d latest=''
    for d in "${BACKUP_ROOT:-/var/backups/oneghost}"/run-*; do
        [[ -d $d && -f $d/.backup-meta ]] && latest=$d
    done
    if [[ -z $latest ]]; then
        log_warn '没有找到完整备份（需要 .backup-meta）；请先执行 sudo bash oneghost backup'
        return 1
    fi
    backup_verify_dir "$latest"
}

# ---------------------------------------------------------------------------
# 交互入口
# ---------------------------------------------------------------------------
# 原来 `oneghost backup` 直接开跑，用户看不到「备什么 / 存哪 / 多久一次 /
# 保留多久 / 上次什么时候备的」。这些信息散在文档和 versions.conf 里，
# 不摆在眼前就等于没有——尤其是站点默认不备份这条，很多人不知道。
backup_show_status() {
    local avail_mb='' used_mb='' db_mb=0 sites_mb=0 n_backups=0
    local keep_days=${BACKUP_KEEP_DAYS:-7} keep_count=''
    keep_count=$(backup_keep_count 2>/dev/null || printf '0')

    avail_mb=$(df -Pm -- "${BACKUP_ROOT:-/var/backups/oneghost}" 2>/dev/null | awk 'NR==2{print $4}')
    used_mb=$(du -sm -- "${BACKUP_ROOT:-/var/backups/oneghost}" 2>/dev/null | awk '{print $1}')
    [[ $used_mb =~ ^[0-9]+$ ]] || used_mb=0
    n_backups=$(find "${BACKUP_ROOT:-/var/backups/oneghost}" -maxdepth 1 -type d -name 'run-*' \
                -exec test -f '{}/.backup-meta' \; -print 2>/dev/null | wc -l | tr -d ' ')
    if declare -F db_server_present >/dev/null 2>&1 && db_server_present 2>/dev/null; then
        db_mb=$(_backup_db_size_mb 2>/dev/null || printf '0')
    fi
    [[ $db_mb =~ ^[0-9]+$ ]] || db_mb=0
    [[ -d ${WEB_ROOT_BASE:-/nonexistent} ]] && \
        sites_mb=$(du -sm -- "$WEB_ROOT_BASE" 2>/dev/null | awk '{print $1}')
    [[ $sites_mb =~ ^[0-9]+$ ]] || sites_mb=0

    printf '\n===== OneGhost 备份 =====\n' >&2
    printf '  备份位置    %s\n' "${BACKUP_ROOT:-/var/backups/oneghost}" >&2
    if [[ $avail_mb =~ ^[0-9]+$ ]]; then
        printf '              磁盘剩余 %s，现有 %d 份备份占用 %s\n' \
            "$(ws_human_bytes "$(( avail_mb * 1048576 ))" 2>/dev/null || printf '%sMB' "$avail_mb")" \
            "$n_backups" \
            "$(ws_human_bytes "$(( used_mb * 1048576 ))" 2>/dev/null || printf '%sMB' "$used_mb")" >&2
    fi
    printf '  备份内容    配置（Nginx / PHP / 数据库 / 证书 / 状态）\n' >&2
    if (( db_mb > 0 )); then
        printf '              数据库     全库 dump，约 %sMB\n' "$db_mb" >&2
    else
        printf '              数据库     未检测到服务端\n' >&2
    fi
    if is_true "${BACKUP_INCLUDE_SITES:-no}"; then
        printf '              站点文件   ✓ 已启用（%s，约 %sMB）\n' "${WEB_ROOT_BASE:-/data/wwwroot}" "$sites_mb" >&2
    else
        printf '              站点文件   ✗ 未启用（%s 当前 %sMB）\n' "${WEB_ROOT_BASE:-/data/wwwroot}" "$sites_mb" >&2
        if (( sites_mb > 0 )); then
            printf '                         开启后每日 +%sMB，%s 天约 +%sMB\n' \
                "$sites_mb" "$keep_days" "$(( sites_mb * keep_days ))" >&2
            printf '                         config/versions.conf: BACKUP_INCLUDE_SITES="yes"\n' >&2
        fi
    fi
    case ${BACKUP_SCHEDULE:-no} in
        [Yy][Ee][Ss])
            printf '  自动执行    每天 %s（timer 已启用）\n' "${BACKUP_TIME#*-*-* }" >&2 ;;
        *)
            printf '  自动执行    ✗ 未启用（BACKUP_SCHEDULE=no）\n' >&2 ;;
    esac
    if (( keep_count > 0 && keep_count == keep_days * 2 )); then
        printf '  保留策略    %s 天（最多 %s 份 = 天数×2）\n' "$keep_days" "$keep_count" >&2
    else
        printf '  保留策略    %s 天，最多 %s 份\n' "$keep_days" "${keep_count:-不限}" >&2
    fi
    local fails
    fails=$(backup_consecutive_failures 2>/dev/null || printf '0')
    printf '  上次备份    %s\n' "$(_backup_last_ok_desc)" >&2
    (( fails > 0 )) && printf '  连续失败    %s 次（原因：%s）\n' "$fails" "$(backup_last_failure_reason)" >&2
    printf '\n' >&2
}

# 最近一次成功备份的「多久之前」描述
_backup_last_ok_desc() {
    local d latest='' age
    for d in "${BACKUP_ROOT:-/var/backups/oneghost}"/run-*; do
        [[ -d $d && -f $d/.backup-meta ]] && latest=$d
    done
    [[ -n $latest ]] || { printf '从未备份'; return 0; }
    age=$(( ( $(date +%s) - $(stat -c %Y "$latest" 2>/dev/null || date +%s) ) / 3600 ))
    (( age < 0 )) && age=0
    if (( age < 1 )); then printf '不到 1 小时前（%s）' "${latest##*/}"
    elif (( age < 48 )); then printf '%s 小时前（%s）' "$age" "${latest##*/}"
    else printf '%s 天前（%s）' "$(( age / 24 ))" "${latest##*/}"; fi
}

# 保留策略调整
backup_configure_retention() {
    [[ -t 0 ]] || return 0
    local ans d
    printf '\n  ===== 备份保留策略 =====\n' >&2
    printf '  当前：%s 天（最多 %s 份）\n\n' "${BACKUP_KEEP_DAYS:-7}" "$(backup_keep_count)" >&2
    # 只留两个最常用的预设 + 自定义：选项一多反而选不出来。
    # 14/30/90 天这些完全可以用「自定义」输入。
    printf '  保留多久？\n' >&2
    printf '    1) 3 天   —— 磁盘紧张 / 数据可再生\n' >&2
    printf '    2) 7 天   —— 常规（默认）\n' >&2
    printf '    3) 自定义 —— 输入天数\n' >&2
    printf '    0) 返回\n' >&2
    printf '  选择 [2]: ' >&2
    read -r ans || return 0
    case ${ans:-2} in
        0|q|Q) return 0 ;;
        1) d=3 ;;
        2) d=7 ;;
        3)
            printf '  输入保留天数（正整数）: ' >&2
            read -r d || return 0
            [[ $d =~ ^[0-9]+$ ]] || { printf '  无效天数，未修改\n' >&2; return 0; }
            (( d >= 1 )) || { printf '  天数至少为 1，未修改\n' >&2; return 0; } ;;
        *) printf '  未修改\n' >&2; return 0 ;;
    esac
    local db_mb=0 est
    if declare -F db_server_present >/dev/null 2>&1 && db_server_present 2>/dev/null; then
        db_mb=$(_backup_db_size_mb 2>/dev/null || printf '0')
    fi
    [[ $db_mb =~ ^[0-9]+$ ]] || db_mb=0
    est=$(( db_mb * d ))
    printf '\n  将保留 %s 天（最多 %s 份），按每次 %sMB 估算约占 %sMB\n' \
        "$d" "$(( d * 2 ))" "$db_mb" "$est" >&2
    printf '  修改需写入 config/versions.conf：BACKUP_KEEP_DAYS="%s"\n' "$d" >&2
    printf '  是否立即应用到本次（不改文件）？[Y/n]: ' >&2
    read -r ans || ans=''
    case ${ans,,} in
        n|no) printf '  已取消\n' >&2; return 0 ;;
    esac
    BACKUP_KEEP_DAYS=$d
    BACKUP_KEEP_COUNT=auto
    printf '  ✓ 本次生效：%s 天 / 最多 %s 份\n' "$d" "$(( d * 2 ))" >&2
    return 0
}

# 从列表里多选：参数是 "名称<TAB>MB" 的行；结果写入全局 BACKUP_PICK_NAMES
# 返回 0 = 有选择；1 = 用户取消
BACKUP_PICK_NAMES=()
_backup_pick_from_list() {
    local title=${1:?} empty_hint=${2:-没有可选项}
    local -a names=() sizes=()
    local line ans i n total=0
    BACKUP_PICK_NAMES=()
    while IFS=$'\t' read -r line; do
        [[ -n $line ]] || continue
        names+=("${line%%$'\t'*}")
        sizes+=("${line##*$'\t'}")
        total=$(( total + ${line##*$'\t'} ))
    done < <("$3")

    if (( ${#names[@]} == 0 )); then
        printf '   %s\n' "$empty_hint" >&2
        return 1
    fi
    printf '\n  ===== %s =====\n' "$title" >&2
    for i in "${!names[@]}"; do
        printf '    %d) %-28s %sMB\n' "$((i+1))" "${names[$i]}" "${sizes[$i]}" >&2
    done
    printf '    a) 全部（共 %sMB）\n' "$total" >&2
    printf '    0) 返回\n' >&2
    printf '  选择一个或多个（序号用逗号分隔，如 1,3）：' >&2
    # 必须从终端读，不能从标准输入：上面的 `while ... done < <(...)` 占用了
    # stdin，管道的后续输入会被那个循环吃掉，read 拿到的是空串
    # （实测：选 2 再选 1，结果永远为空）。交互场景下 /dev/tty 一定可用；
    # 非交互场景根本进不到这里。
    if [[ -t 0 ]]; then
        read -r ans < /dev/tty || return 1
    else
        read -r ans || return 1
    fi
    case ${ans,,} in
        0|q) return 1 ;;
        a|all|全部)
            BACKUP_PICK_NAMES=("${names[@]}"); return 0 ;;
    esac
    local -a picks=()
    IFS=',' read -r -a picks <<<"$ans" || picks=()
    # 直接回车 / 只有分隔符时 picks 为空：bash 4.2/4.3 + set -u 下
    # 展开 "${picks[@]}" 会报 unbound variable 并中止整个备份会话。
    ((${#picks[@]})) || { printf '  未选择任何项\n' >&2; return 1; }
    local p
    for p in ${picks[@]+"${picks[@]}"}; do
        p=${p// /}
        [[ $p =~ ^[0-9]+$ ]] || continue
        (( p >= 1 && p <= ${#names[@]} )) || continue
        BACKUP_PICK_NAMES+=("${names[$((p-1))]}")
    done
    (( ${#BACKUP_PICK_NAMES[@]} )) || { printf '  未选择任何项\n' >&2; return 1; }
    return 0
}

# 恢复的交互入口：选备份 → 选范围 → 确认。
# 返回 0 = 已设置 RESTORE_FROM / RESTORE_ONLY 可以继续；1 = 取消。
# 与备份菜单同样的兼容策略：非终端 / 已带 --from 或 --latest 时不进菜单。
# set -u 下未初始化的变量会被读成错误，这里显式给默认值
: "${RESTORE_FROM:=}"
: "${RESTORE_ONLY:=}"
: "${RESTORE_ONLY_PICK:=}"

restore_wants_interactive() {
    [[ ${ASSUME_YES:-0} -eq 1 ]] && return 1
    [[ ${DRY_RUN:-0} -eq 1 ]] && return 1
    flag restore_list && return 1
    [[ -n ${RESTORE_FROM:-} ]] && return 1
    flag restore_latest && return 1
    [[ -t 0 ]] || return 1
    return 0
}

restore_interactive_menu() {
    local -a names=() lines=() 
    local line n t k sz desc i ans pick idx
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        lines+=("$line")
        names+=("${line%%$'\t'*}")
    done < <(backup_list_with_detail)

    if (( ${#names[@]} == 0 )); then
        printf '\n===== OneGhost 恢复 =====\n' >&2
        printf '  备份目录 %s 下没有可用备份（需要 .backup-meta）\n' \
            "${BACKUP_ROOT:-/var/backups/oneghost}" >&2
        printf '  先执行一次备份：sudo bash %s/oneghost backup\n\n' "${SCRIPT_DIR:-.}" >&2
        return 1
    fi

    printf '\n===== OneGhost 恢复 =====\n' >&2
    printf '  备份目录 %s（共 %d 份）\n\n' "${BACKUP_ROOT:-/var/backups/oneghost}" "${#names[@]}" >&2
    for i in "${!lines[@]}"; do
        IFS=$'\t' read -r n t k sz desc <<<"${lines[$i]}"
        printf '  %2d) %-11s %s  %-9s %-6s %s\n' "$((i+1))" "$t" "" "$k" "$sz" "$desc" >&2
    done
    printf '   0) 退出\n' >&2
    printf '  选择要恢复的备份 [1]: ' >&2
    read -r ans || return 1
    [[ ${ans:-1} == 0 || ${ans:-1} == q ]] && return 1
    [[ ${ans:-1} =~ ^[0-9]+$ ]] || { printf '  无效选择\n' >&2; return 1; }
    idx=$(( ${ans:-1} - 1 ))
    (( idx >= 0 && idx < ${#names[@]} )) || { printf '  序号超出范围\n' >&2; return 1; }

    local dir=${BACKUP_ROOT:-/var/backups/oneghost}/${names[$idx]}
    local meta=$dir/.backup-meta
    IFS=$'\t' read -r n t k sz desc <<<"${lines[$idx]}"

    # 展示这份备份到底含什么，再选范围
    printf '\n===== 恢复 %s =====\n' "${names[$idx]}" >&2
    printf '  备份时间 %s\n' "$t" >&2
    printf '  来源     %s\n' "$k" >&2
    printf '  体积     %s\n' "$sz" >&2
    printf '  包含     %s\n\n' "$desc" >&2

    local has_db has_sites has_cfg
    has_db=0; has_sites=0; has_cfg=0
    [[ -n $(_backup_meta_get "$meta" BACKUP_DB_FILE 2>/dev/null || printf '') ]] && has_db=1
    [[ -n $(_backup_meta_get "$meta" BACKUP_PG_FILE 2>/dev/null || printf '') ]] && has_db=1
    [[ -n $(_backup_meta_get "$meta" BACKUP_SITES_FILE 2>/dev/null || printf '') ]] && has_sites=1
    [[ $(_backup_meta_get "$meta" BACKUP_CONFIG_COUNT 2>/dev/null || printf '0') =~ ^[1-9] ]] && has_cfg=1

    printf '  1) 全部恢复（按备份范围）\n' >&2
    (( has_db ))    && printf '  2) 只恢复数据库\n' >&2
    (( has_sites )) && printf '  3) 只恢复站点\n' >&2
    (( has_cfg ))   && printf '  4) 只恢复配置\n' >&2
    printf '  0) 取消\n' >&2
    printf '  选择 [1]: ' >&2
    read -r ans || return 1
    case ${ans:-1} in
        0|q) return 1 ;;
        1) RESTORE_ONLY_PICK=all ;;
        2) (( has_db ))    || { printf '  这份备份不含数据库\n' >&2; return 1; }; RESTORE_ONLY_PICK=db ;;
        3) (( has_sites )) || { printf '  这份备份不含站点\n' >&2; return 1; }; RESTORE_ONLY_PICK=sites ;;
        4) (( has_cfg ))   || { printf '  这份备份不含配置\n' >&2; return 1; }; RESTORE_ONLY_PICK=config ;;
        *) printf '  无效选择\n' >&2; return 1 ;;
    esac
    RESTORE_FROM=$dir
    return 0
}

# 列出备份：每行「目录名<TAB>时间<TAB>来源<TAB>体积<TAB>范围描述」
# 给恢复菜单用。范围描述从 .backup-meta 读，让人一眼看出这份备份
# 到底含哪些库 / 站点——只看目录名根本判断不出来。
backup_list_with_detail() {
    local base=${BACKUP_ROOT:-/var/backups/oneghost} d meta kind created size
    local db_scope db_names sites_scope sites_names cfg desc
    for d in "$base"/run-*; do
        [[ -d $d && -f $d/.backup-meta ]] || continue
        meta=$d/.backup-meta
        created=$(_backup_meta_get "$meta" BACKUP_CREATED_AT 2>/dev/null || printf '')
        kind=$(_backup_meta_get "$meta" BACKUP_KIND 2>/dev/null || printf '未知')
        size=$(du -sm -- "$d" 2>/dev/null | awk '{print $1}')
        [[ $size =~ ^[0-9]+$ ]] || size=0
        db_scope=$(_backup_meta_get "$meta" BACKUP_DB_SCOPE 2>/dev/null || printf 'all')
        db_names=$(_backup_meta_get "$meta" BACKUP_DB_NAMES 2>/dev/null || printf '')
        sites_scope=$(_backup_meta_get "$meta" BACKUP_SITES_SCOPE 2>/dev/null || printf 'all')
        sites_names=$(_backup_meta_get "$meta" BACKUP_SITES_NAMES 2>/dev/null || printf '')
        cfg=$(_backup_meta_get "$meta" BACKUP_CONFIG_INCLUDED 2>/dev/null || printf '1')
        desc=''
        [[ $cfg != 0 ]] && desc='配置'
        if [[ $db_scope == selected && -n $db_names ]]; then
            desc+="${desc:+ · }库:${db_names//,/,}"
        elif [[ $db_scope == all ]]; then
            desc+="${desc:+ · }全库"
        fi
        # 站点：有归档才写「站点」字样；没有就明确写「无站点」。
        # 只写「配置 · 全库」会让人以为站点也在里面——实际 BACKUP_INCLUDE_SITES=no
        # 时站点根本没备。恢复时才发现「没有站点归档」，为时已晚。
        local _sites_file_val
        _sites_file_val=$(_backup_meta_get "$meta" BACKUP_SITES_FILE 2>/dev/null || printf '')
        if [[ $sites_scope == selected && -n $sites_names ]]; then
            desc+="${desc:+ · }站点:${sites_names//,/,}"
        elif [[ -n $_sites_file_val ]]; then
            desc+="${desc:+ · }全部站点"
        else
            desc+="${desc:+ · }无站点"
        fi
        # 时间压缩成 2026-11-28 18:53：原始 ISO 串太长，列表里会挤掉后面的信息
        if [[ $created =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})T([0-9]{2}:[0-9]{2}) ]]; then
            created="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
        fi
        printf '%s\t%s\t%s\t%sMB\t%s\n' "${d##*/}" "$created" "$kind" "$size" "$desc"
    done | sort -r
}

# 选择备份位置。只改本次运行的 BACKUP_ROOT，不写配置文件。
# 返回 0 = 继续；1 = 取消（保持原目录）
backup_choose_location() {
    [[ -t 0 ]] || return 0
    local ans dir avail
    printf '\n  ===== 备份位置 =====\n' >&2
    printf '  默认：%s\n' "${BACKUP_ROOT:-/var/backups/oneghost}" >&2
    avail=$(df -Pm -- "${BACKUP_ROOT:-/var/backups/oneghost}" 2>/dev/null | awk 'NR==2{print $4}')
    [[ $avail =~ ^[0-9]+$ ]] && printf '        磁盘剩余 %sGB\n' "$(( avail / 1024 ))" >&2
    printf '    1) 使用默认目录\n' >&2
    printf '    2) 指定其他目录\n' >&2
    printf '    0) 返回\n' >&2
    printf '  选择 [1]: ' >&2
    read -r ans || return 1
    case ${ans:-1} in
        0|q) return 1 ;;
        1) return 0 ;;
        2) ;;
        *) return 1 ;;
    esac
    printf '  输入目录（绝对路径，如 /data/backups）: ' >&2
    read -r dir || return 1
    [[ -n $dir ]] || return 1
    case $dir in
        /*) ;;
        *) printf '  必须是绝对路径\n' >&2; return 1 ;;
    esac
    # 护栏：备份目录会被写入、也可能被清理策略删除，绝不能落在系统目录
    case ${dir%/} in
        ''|/|/etc|/etc/*|/usr|/usr/*|/bin|/boot|/sbin|/lib|/lib64|/proc|/sys|/dev|/root|/var|/var/log|/var/lib)
            printf '  拒绝使用系统目录：%s\n' "$dir" >&2
            printf '  建议用独立的备份盘或 /data/backups 这类目录\n' >&2
            return 1 ;;
    esac
    if [[ ! -d $dir ]]; then
        printf '  目录不存在，创建？[y/N]: ' >&2
        read -r ans || ans=''
        case ${ans,,} in
            y|yes) mkdir -p -- "$dir" 2>/dev/null || { printf '  创建失败：%s\n' "$dir" >&2; return 1; } ;;
            *) printf '  已取消\n' >&2; return 1 ;;
        esac
    fi
    [[ -w $dir ]] || { printf '  目录不可写：%s\n' "$dir" >&2; return 1; }
    avail=$(df -Pm -- "$dir" 2>/dev/null | awk 'NR==2{print $4}')
    if [[ $avail =~ ^[0-9]+$ ]] && (( avail < 1024 )); then
        printf '  目标分区剩余仅 %sMB，备份很可能失败\n' "$avail" >&2
        printf '  仍要继续？[y/N]: ' >&2
        read -r ans || ans=''
        case ${ans,,} in y|yes) ;; *) return 1 ;; esac
    fi
    BACKUP_ROOT=$dir
    # 必须同时重建 OG_BACKUP_DIR：它在 ws_prepare_runtime_dirs（进程启动时）
    # 就已经用**旧的** BACKUP_ROOT 建好了 run-* 目录。只改 BACKUP_ROOT
    # 不改 OG_BACKUP_DIR，会导致「提示说写到 /data/backups，实际全写进
    # /var/backups/oneghost」——实测就是这样，用户完全看不出来。
    # 旧的 run 目录若已存在（可能已写入内容），保持原位不动，另建新的。
    local _new_run
    if _new_run=$(mktemp -d "$dir/run-$OG_TIMESTAMP-XXXXXX" 2>/dev/null); then
        OG_BACKUP_DIR=$_new_run
    else
        OG_BACKUP_DIR="$dir/run-$OG_TIMESTAMP-$$"
        mkdir -p -- "$OG_BACKUP_DIR" 2>/dev/null || true
    fi
    chmod 700 -- "$OG_BACKUP_DIR" 2>/dev/null || true
    printf '  ✓ 本次备份写到：%s\n' "$dir" >&2
    return 0
}

# 选择备份内容：设置 BACKUP_SEL_DB / BACKUP_SEL_SITES 与 BACKUP_DB_NAMES / BACKUP_SITE_NAMES
# 返回 0 = 继续备份；1 = 用户取消
BACKUP_SEL_DB=1
BACKUP_SEL_CONFIG=1
BACKUP_SEL_SITES=0
BACKUP_DB_NAMES=()
BACKUP_SITE_NAMES=()
# 交互选库写这里：db_backup_dump（lib/db.sh）与 _backup_write_meta 都读
# DB_BACKUP_NAMES（逗号分隔）。以前交互选择写进 BACKUP_DB_NAMES、dump 读
# DB_BACKUP_NAMES，两个名字对不上，选完仍全库导出。
DB_BACKUP_NAMES=''
backup_choose_content() {
    DB_BACKUP_NAMES=''
    # 只在 backup_interactive_menu 里调用（那里已保证是终端）。
    # 这里不再重复 -t 0 检查：多余的守卫会让「非交互时静默走全量」这条
    # 隐性行为更难被发现，也让单元测试必须绕过它。
    local ans
    local sites_on=${BACKUP_INCLUDE_SITES:-no}
    printf '\n  ===== 选择备份内容 =====\n' >&2
    printf '    1) 全部（配置 + 数据库 + 站点）\n' >&2
    printf '    2) 只备份数据库\n' >&2
    printf '    3) 只备份站点\n' >&2
    printf '    4) 自定义（逐项挑选）\n' >&2
    printf '    0) 返回\n' >&2
    printf '  选择 [1]: ' >&2
    read -r ans || return 1
    case ${ans:-1} in
        0|q) return 1 ;;
        1)
            # 用户选「全部」就是「全部」：不能因为 BACKUP_INCLUDE_SITES=no
            # 就静默降级成「配置 + 数据库」。实测有人选了这个选项，
            # 备份日志里写着「站点未包含」，恢复时才发现站点根本没备。
            # 选项名承诺了什么就必须做什么；真要排除站点，用户会选 2 或 4。
            BACKUP_SEL_CONFIG=1; BACKUP_SEL_DB=1; BACKUP_SEL_SITES=1
            # 必须置位：backup_create 只在 BACKUP_SEL_SITES_SET 非空时才采用菜单
            # 的选择，否则回落到 BACKUP_INCLUDE_SITES=no —— 用户选了「全部」，
            # 站点却静默没进去（真机实测：日志写着「BACKUP_INCLUDE_SITES=no
            # 已按本次选择临时覆盖」，统计里却是「站点 未包含」）。
            BACKUP_SEL_SITES_SET=1
            if ! is_true "$sites_on"; then
                local _sz
                _sz=$(du -sm "${WEB_ROOT_BASE:-/data/wwwroot}" 2>/dev/null | awk '{print $1}')
                [[ $_sz =~ ^[0-9]+$ ]] || _sz=0
                if (( _sz > 0 )); then
                    printf '  注意：本次将包含站点文件（%s，约 %sMB）。\n' \
                        "${WEB_ROOT_BASE:-/data/wwwroot}" "$_sz" >&2
                    printf '        BACKUP_INCLUDE_SITES=no 已按本次选择临时覆盖（仅本次）。\n' >&2
                fi
            fi
            return 0 ;;
        2)
            BACKUP_SEL_CONFIG=0; BACKUP_SEL_SITES=0
            _backup_pick_from_list '选择数据库（隐藏系统库）' \
                '没有可供备份的业务库（只有系统库）' backup_list_databases || return 1
            if (( ${#BACKUP_PICK_NAMES[@]} )); then
                DB_BACKUP_NAMES=$(IFS=','; printf '%s' "${BACKUP_PICK_NAMES[*]}")
            fi
            BACKUP_SEL_DB=1
            # 选 2 同样要置位，否则 BACKUP_INCLUDE_SITES=yes 时仍会打包站点。
            BACKUP_SEL_SITES_SET=1
            return 0 ;;
        3)
            BACKUP_SEL_CONFIG=0; BACKUP_SEL_DB=0
            _backup_pick_from_list '选择站点目录' \
                "没有找到站点目录（${WEB_ROOT_BASE:-/data/wwwroot} 为空）" backup_list_sites || return 1
            BACKUP_SITE_NAMES=("${BACKUP_PICK_NAMES[@]}")
            BACKUP_SEL_SITES=1
            BACKUP_SEL_SITES_SET=1
            return 0 ;;
        4)
            printf '\n  包含配置？[Y/n]: ' >&2
            read -r ans || ans=''
            case ${ans,,} in n|no) BACKUP_SEL_CONFIG=0 ;; *) BACKUP_SEL_CONFIG=1 ;; esac

            printf '  包含数据库？[Y/n]: ' >&2
            read -r ans || ans=''
            case ${ans,,} in
                n|no) BACKUP_SEL_DB=0 ;;
                *)
                    BACKUP_SEL_DB=1
                    _backup_pick_from_list '选择数据库（隐藏系统库）' \
                        '没有可供备份的业务库' backup_list_databases \
                        && DB_BACKUP_NAMES=$(IFS=','; printf '%s' "${BACKUP_PICK_NAMES[*]}") \
                        || BACKUP_SEL_DB=0 ;;
            esac

            printf '  包含站点？[y/N]: ' >&2
            read -r ans || ans=''
            case ${ans,,} in
                y|yes) BACKUP_SEL_SITES=1
                       _backup_pick_from_list '选择站点目录' \
                           "没有找到站点目录" backup_list_sites \
                           && BACKUP_SITE_NAMES=("${BACKUP_PICK_NAMES[@]}") \
                           || BACKUP_SEL_SITES=0 ;;
                *) BACKUP_SEL_SITES=0 ;;
            esac
            if (( !BACKUP_SEL_CONFIG && !BACKUP_SEL_DB && !BACKUP_SEL_SITES )); then
                printf '  什么都没选，已取消\n' >&2
                return 1
            fi
            BACKUP_SEL_SITES_SET=1
            return 0 ;;
        *) printf '  无效选择\n' >&2; return 1 ;;
    esac
}

# 交互主循环：返回后由调用方继续备份；用户选 0 时返回 1（跳过备份）
backup_interactive_menu() {
    local ans
    while :; do
        backup_show_status
        printf '  1) 立即备份\n' >&2
        printf '  2) 备份前调整选项（站点 / 保留策略）\n' >&2
        printf '  3) 查看历史备份\n' >&2
        printf '  4) 验证最近一次备份\n' >&2
        printf '  0) 退出\n' >&2
        printf '  选择 [1]: ' >&2
        read -r ans || return 1
        case ${ans:-1} in
            0|q|Q) return 1 ;;
            1)
               # 走完三选：内容 → 位置 → 确认
               BACKUP_SEL_SITES_SET=1
               backup_choose_content || continue
               backup_choose_location || true
               return 0 ;;
            2) backup_configure_retention ;;
            3) # do_restore 不接参数：列表模式靠 OPT[restore_list] 判定。
               # 之前写成 do_restore list，参数被忽略 → 走的是恢复流程 →
               # 缺 --from 直接失败退出（实测点「查看历史备份」脚本就挂了）。
               OPT[restore_list]=1
               do_restore || log_warn '列出备份失败，请检查 /var/backups/oneghost 权限'
               unset 'OPT[restore_list]' ;;
            4) backup_verify_latest || true ;;
            *) printf '  无效选择\n' >&2 ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# 备份失败追踪
# ---------------------------------------------------------------------------
# health 原来只看「最后一次成功备份是多少小时前」。这挡不住一种危险情况：
# 备份连续失败，但最后一次成功还在 36 小时阈值内 → 一直显示正常。
# 等超过 36 小时才报警，用户已经连着丢了好几次备份机会。
# 这里记录「上次尝试 / 连续失败次数」，health 据此提前告警。
_backup_track_file() {
    local name=$1
    printf '%s/state/backup-%s' "${STATE_DIR:-/var/lib/oneghost}" "$name"
}

backup_track_failure() {
    local reason=${1:-unknown} f n=0
    f=$(_backup_track_file consecutive-failures)
    mkdir -p -- "$(dirname "$f")" 2>/dev/null || return 0
    [[ -f $f ]] && n=$(sed -n '1s/[^0-9]//g; 1p' "$f" 2>/dev/null)
    [[ $n =~ ^[0-9]+$ ]] || n=0
    n=$(( n + 1 ))
    printf '%s\n' "$n" > "$f" 2>/dev/null || true
    printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$reason" > "$(_backup_track_file last-failure)" 2>/dev/null || true
    return 0
}

backup_track_success() {
    local f
    f=$(_backup_track_file consecutive-failures)
    printf '0\n' > "$f" 2>/dev/null || true
    printf '%s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" > "$(_backup_track_file last-success)" 2>/dev/null || true
    return 0
}

# 读连续失败次数；文件不存在返回 0
backup_consecutive_failures() {
    local f v
    f=$(_backup_track_file consecutive-failures)
    [[ -f $f ]] || { printf '0'; return 0; }
    v=$(sed -n '1s/[^0-9]//g; 1p' "$f" 2>/dev/null)
    [[ $v =~ ^[0-9]+$ ]] || v=0
    printf '%s' "$v"
}

# 上次失败原因（供提示用）；无则空
backup_last_failure_reason() {
    local f v
    f=$(_backup_track_file last-failure)
    [[ -f $f ]] || return 0
    v=$(sed -n '1p' "$f" 2>/dev/null)
    printf '%s' "${v#* }"
}

# 备份前的磁盘空间检查。
# 不检查的后果：dump 跑到一半磁盘满 → 留下一个残缺的 .sql.gz，用户以为备份
# 成功了，真要用的时候才发现打不开。gzip 校验能挡住「用坏备份」，但挡不住
# 「以为有备份」——所以宁可在开始前拒绝，也不要中途失败。
#   need_mb = 估算需求：数据库大小 × 2（dump 输出 + gzip 压缩期间的峰值）
#             + 站点大小 × 1.1（tar 增量）
# 返回 0 = 空间够；1 = 不够（已打印原因）
backup_check_disk_space() {
    local need=0 db_mb=0 sites_mb=0 avail_mb='' root_mb=''
    # 数据库大小：优先问服务端，问不到就用上次备份的均值兜底
    if declare -F db_server_present >/dev/null 2>&1 && db_server_present 2>/dev/null; then
        db_mb=$(_backup_db_size_mb 2>/dev/null || printf '0')
    fi
    [[ $db_mb =~ ^[0-9]+$ ]] || db_mb=0
    need=$(( db_mb * 2 ))
    if is_true "${BACKUP_INCLUDE_SITES:-no}" && [[ -d ${WEB_ROOT_BASE:-/nonexistent} ]]; then
        sites_mb=$(du -sm -- "${WEB_ROOT_BASE}" 2>/dev/null | awk '{print $1}')
        [[ $sites_mb =~ ^[0-9]+$ ]] || sites_mb=0
        need=$(( need + sites_mb + sites_mb / 10 ))
    fi
    # 至少要留 200MB 给系统本身（日志、临时文件）
    need=$(( need + 200 ))
    avail_mb=$(df -Pm -- "${BACKUP_ROOT:-/var/backups/oneghost}" 2>/dev/null | awk 'NR==2{print $4}')
    if ! [[ $avail_mb =~ ^[0-9]+$ ]]; then
        log_warn "无法探测 ${BACKUP_ROOT} 所在分区的可用空间，跳过磁盘检查"
        return 0
    fi
    if (( avail_mb < need )); then
        log_error "磁盘空间不足：需要约 ${need}MB，实际可用 ${avail_mb}MB（${BACKUP_ROOT}）"
        if (( db_mb > 0 )); then
            log_error "  数据库约 ${db_mb}MB（dump 与压缩峰值按 2 倍估算）"
        fi
        if (( sites_mb > 0 )); then
            log_error "  站点约 ${sites_mb}MB"
        fi
        log_error '  处理：清理旧备份（restore --list 查看）或扩容后重试'
        return 1
    fi
    # 剩余空间紧张时提醒，不阻断
    if (( avail_mb - need < 1024 )); then
        log_warn "备份后剩余空间约 $(( avail_mb - need ))MB，建议关注磁盘使用"
    fi
    return 0
}

# 数据库大小（MB）：问服务端 information_schema；拿不到返回 0（调用方按 0 处理）
# 统一的 SQL 查询入口：返回制表符分隔的行。失败返回 1。
_backup_sql() {
    local sql=${1:?} pass
    pass=$(db_cred_password 2>/dev/null || printf '')
    if [[ -n $pass ]]; then
        MYSQL_PWD=$pass mysql --protocol=tcp -h127.0.0.1 -P "${DB_PORT:-3306}" -uroot -N -B -e "$sql" 2>/dev/null
    else
        mysql $(db_socket_opt) --protocol=socket -uroot -N -B -e "$sql" 2>/dev/null
    fi
}

_backup_db_size_mb() {
    local out
    db_server_present 2>/dev/null || return 1
    out=$(_backup_sql "SELECT COALESCE(ROUND(SUM(data_length+index_length)/1048576),0) FROM information_schema.tables") || return 1
    [[ $out =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$out"
}

# 列出可备份的业务库：每行 "库名<TAB>大小MB"。
# 刻意隐藏 information_schema / performance_schema / mysql / sys —— 这些
# 不该出现在「选哪个库来备份」的菜单里：选了也没意义（系统库随实例自带），
# 混在业务库里只会让人误选。
backup_list_databases() {
    db_server_present 2>/dev/null || return 0
    _backup_sql "SELECT table_schema, COALESCE(ROUND(SUM(data_length+index_length)/1048576),0)
                 FROM information_schema.tables
                 WHERE table_schema NOT IN ('information_schema','performance_schema','mysql','sys')
                 GROUP BY table_schema ORDER BY table_schema" 2>/dev/null || return 1
}

# 列出可备份的站点目录：每行 "目录名<TAB>大小MB"。
# 只取 $WEB_ROOT_BASE 下的一级目录（一个目录 = 一个站点），跳过隐藏目录
# 和 ACME 验证目录（后者是证书挑战用的，没有备份价值）。
backup_list_sites() {
    local base=${WEB_ROOT_BASE:-/data/wwwroot} d name mb
    [[ -d $base ]] || return 0
    for d in "$base"/*/; do
        [[ -d $d ]] || continue
        name=${d%/}; name=${name##*/}
        case $name in
            .*|_acme) continue ;;
        esac
        mb=$(du -sm -- "${d%/}" 2>/dev/null | awk '{print $1}')
        [[ $mb =~ ^[0-9]+$ ]] || mb=0
        printf '%s\t%s\n' "$name" "$mb"
    done
}

# 备份失败时清理残缺目录：半成品既占空间，又可能被后续的 restore --list
# 当成候选（虽然缺 .backup-meta 会被拒，但用户看着目录在、以为是好的）。
backup_cleanup_failed() {
    local d=${1:-${OG_BACKUP_DIR:-}}
    [[ -n $d && -d $d ]] || return 0
    case $d in "${BACKUP_ROOT}"/run-*) ;;
        *) return 0 ;;
    esac
    # 目录里已有 .backup-meta 说明是完整备份：不删，交给保留策略
    [[ -f $d/.backup-meta ]] && return 0
    if rm -rf -- "$d" 2>/dev/null; then
        log_warn "已清理残缺备份目录：$d"
    else
        log_warn "无法清理残缺备份目录（请手工删除）：$d"
    fi
    return 0
}

# 备份结果统计：给人看的大小与耗时
backup_summary() {
    local dir=${1:-${OG_BACKUP_DIR:-}} total
    [[ -n $dir && -d $dir ]] || return 0
    total=$(du -sm -- "$dir" 2>/dev/null | awk '{print $1}')
    [[ $total =~ ^[0-9]+$ ]] || total=0
    local db_f pg_f sites_f
    db_f=$(find "$dir" -maxdepth 2 -name 'db-*.sql.gz' -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}')
    pg_f=$(find "$dir" -maxdepth 2 -name '*.sql*' -path '*/pg/*' -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}')
    # 归档文件名是 sites.tar.gz（_backup_sites_archive 写的），旧模式
    # 'sites-*.tar*' 要求 sites- 后面至少一个字符，永远匹配不到，导致站点
    # 明明打包了、统计却报「未包含」（真机实测 43MB 归档被判为不存在）。
    sites_f=$(find "$dir" -maxdepth 1 -name 'sites*.tar*' -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}')
    # ws_human_bytes 接收的是**字节数**；du 给的是 MB，要先乘 1048576。
    # 之前直接把 "${total}M" 传进去，算出来是 "1B1MB" 这种乱码。
    local _b
    _b=$(( total * 1048576 ))
    log_info "备份统计：总计 $(ws_human_bytes "$_b" 2>/dev/null || printf '%sMB' "$total")"
    (( db_f > 0 ))    && log_info "  数据库     $(ws_human_bytes "$db_f" 2>/dev/null || printf '%sB' "$db_f")"
    (( pg_f > 0 ))    && log_info "  PostgreSQL $(ws_human_bytes "$pg_f" 2>/dev/null || printf '%sB' "$pg_f")"
    (( sites_f > 0 )) && log_info "  站点       $(ws_human_bytes "$sites_f" 2>/dev/null || printf '%sB' "$sites_f")"
    # 没打包站点时不要断言「因为 BACKUP_INCLUDE_SITES=no」：菜单选择、
    # 站点目录为空、打包失败都会走到这里，写死原因会把用户带偏。
    (( sites_f == 0 )) && log_info '  站点     未包含'
}

# 保留策略：先按天数，再按份数；只处理 BACKUP_ROOT/run-*，且不删本次目录。
# 保留策略里「份数上限」的取值解析。
#   auto（默认）= 天数 × 2 —— 每天自动备份一次时用不到，但给一天内多次
#                 手动备份留余量，防止短时间堆满磁盘。
#   数字        = 硬上限，按用户自己的意图。
#   0           = 不按份数清理。
backup_keep_count() {
    local days=${BACKUP_KEEP_DAYS:-7} count=${BACKUP_KEEP_COUNT:-auto}
    [[ $days =~ ^[0-9]+$ ]] || days=0
    case ${count,,} in
        ''|auto) (( days > 0 )) && printf '%s' "$(( days * 2 ))"; return 0 ;;
    esac
    [[ $count =~ ^[0-9]+$ ]] || count=0
    printf '%s' "$count"
}

backup_prune() {
    local days=${BACKUP_KEEP_DAYS:-7} count d i n
    count=$(backup_keep_count)
    [[ $days =~ ^[0-9]+$ ]] || days=0
    [[ $count =~ ^[0-9]+$ ]] || count=0
    local -a dirs=()

    # 语义：先按天数筛（保证至少保留 N 天），再在剩余里按份数截断
    # （防止一天内多次备份堆满）。两个条件不是「先到先删」——
    # 那样 7 天 / 14 份里份数永远不起作用（每天一份时 7 天先到）。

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
    # 按目录 mtime 排序（新→旧），而不是按名字 sort -r：
    # 目录名形如 run-<时间戳>-<6位随机>，同一秒内创建的几份备份，
    # 字典序由随机后缀决定，与真实先后无关——清理时可能删掉更新的那份。
    while IFS=$'\t' read -r _mt d; do
        [[ -n $d && -f $d/.backup-meta ]] || continue
        dirs+=("$d")
    done < <(find "$BACKUP_ROOT" -maxdepth 1 -type d -name 'run-*' \
                 -printf '%T@\t%p\n' 2>/dev/null | sort -rn -k1,1)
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
        has_systemd && run_nofail ws_systemctl_mutate daemon-reload || true
        log_info '已移除脚本托管的备份定时任务'
    fi
    return 0
}

backup_install_schedule() {
    local cfg=${CONFIG_FILE:-$OG_CONFIG_DIR/versions.conf} svc tmp rh=2 rmin=40 trust_uid=0
    local unitd=${BACKUP_UNIT_DIR:-/etc/systemd/system} cronf=${BACKUP_CRON_FILE:-/etc/cron.d/oneghost-backup}
    trust_uid=$(ws_code_trust_uid 2>/dev/null || printf '0')
    [[ $trust_uid =~ ^[0-9]+$ ]] || trust_uid=0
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
Environment=ONEGHOST_TRUST_UID=${trust_uid}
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
        run_nofail ws_systemctl_mutate daemon-reload || true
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
        has_systemd && run_nofail ws_systemctl_mutate daemon-reload || true
        log_info '已移除旧的备份 systemd timer，改用 cron 调度'
    fi
    # 从 OnCalendar / HH:MM 里取时间
    if [[ ${BACKUP_TIME:-} =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]]; then
        rh=$((10#${BASH_REMATCH[1]})); rmin=$((10#${BASH_REMATCH[2]}))
    elif [[ -n ${BACKUP_TIME:-} ]]; then
        log_warn "BACKUP_TIME 不是合法的 HH:MM：${BACKUP_TIME}，cron 回退为 02:40"
    fi
    tmp=$(mktemp) || return 1
    printf '# Managed by oneghost — DO NOT EDIT\n%d %d * * * root env BACKUP_KIND=scheduled ONEGHOST_TRUST_UID=%s /bin/bash %s/oneghost backup --config %s --no-progress\n' \
        "$rmin" "$rh" "$trust_uid" "$(ws_cron_quote "$OG_ROOT")/oneghost" "$(ws_cron_quote "$cfg")" >"$tmp"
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

# 是否需要进交互菜单。
# 兼容策略：以下任一情况直接备份，不弹菜单 —— 否则 cron / systemd timer /
# 脚本调用会卡在菜单上等输入：
#   - 显式 --yes / --quiet
#   - BACKUP_KIND=scheduled（定时任务）
#   - stdin 不是终端（重定向 / 管道 / cron）
#   - DRY_RUN
backup_wants_interactive() {
    [[ ${BACKUP_NONINTERACTIVE:-0} == 1 ]] && return 1
    [[ ${ASSUME_YES:-0} -eq 1 ]] && return 1
    [[ ${BACKUP_KIND:-manual} == scheduled ]] && return 1
    [[ ${DRY_RUN:-0} -eq 1 ]] && return 1
    [[ -t 0 ]] || return 1
    return 0
}

do_backup() {
    local lock rc=0 lock_fd
    # 交互模式下先展示现状 + 菜单；用户选 0 则整段跳过
    if backup_wants_interactive; then
        backup_interactive_menu || { log_info '已取消备份'; return 0; }
    fi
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
        # 跳过也要算一次失败：如果恢复任务长期占着锁（或上一次备份卡死），
        # 定时备份会天天跳过而 health 看不出问题（最后成功时间可能还没过期）。
        # 计入计数后，连续跳过会被 health 提前报出来。
        backup_track_failure 'lock-conflict' || true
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
    # 备份前检查磁盘：中途满盘会留下残缺 dump，用户以为备份成功
    if ! backup_check_disk_space; then
        if declare -F notify_send >/dev/null 2>&1 && [[ $kind == scheduled ]]; then
            notify_send FAILURE 'OneGhost 备份跳过：磁盘空间不足' \
                "备份目录：${BACKUP_ROOT:-未知}
请清理磁盘后重试" 'backup-disk' || true
        fi
        [[ -n ${BACKUP_FAIL_TRACKER:-} ]] || backup_track_failure 'disk'
        die '磁盘空间不足，已中止备份（未产生任何文件）'
    fi
    progress_init 2
    progress_step '备份配置 / 数据库 / 站点'
    log_step "开始${kind}备份（配置、数据库、站点按配置）"
    local _bk_start
    _bk_start=$(date +%s)
    if ! backup_create; then
        # 失败前已经备份成功的配置文件仍要留下清单：回滚依赖它。
        ws_manifest_flush
        backup_cleanup_failed "${OG_BACKUP_DIR:-}"
        backup_track_failure 'create' || true
        if declare -F notify_send >/dev/null 2>&1 && [[ $kind == scheduled ]]; then
            notify_send FAILURE 'OneGhost 自动备份失败' \
                "备份目录：${OG_BACKUP_DIR:-未生成}
请查看日志：${OG_LOG:-未初始化}" 'backup-fail' || true
        fi
        die '备份失败；请查看日志后重试'
    fi
    backup_track_success || true
    progress_step '清理过期备份'
    backup_prune || log_warn '备份清理失败；旧备份保留，请手工检查'
    progress_finish
    log_info "备份清单：$OG_BACKUP_DIR/MANIFEST.txt"
    log_info "备份校验：$OG_BACKUP_DIR/SHA256SUMS"
    backup_summary "${OG_BACKUP_DIR:-}"
    log_info "耗时 $(( $(date +%s) - _bk_start ))s"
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
    local only_db=$3 only_config=$4 only_sites=$5
    db_file=$(_backup_meta_get "$meta" BACKUP_DB_FILE || printf '')
    pg_file=$(_backup_meta_get "$meta" BACKUP_PG_FILE || printf '')
    sites_file=$(_backup_meta_get "$meta" BACKUP_SITES_FILE || printf '')
    printf '\n===== 恢复计划 =====\n'
    printf '  源备份    ：%s\n' "$dir"
    printf '  生成时间  ：%s\n' "$(_backup_meta_get "$meta" BACKUP_CREATED_AT || printf '未知')"
    printf '  备份类型  ：%s\n' "$(_backup_meta_get "$meta" BACKUP_KIND || printf '未知')"
    printf '  恢复范围  ：%s\n' "$only"
    # 只列本次真正会动的对象：--only sites 时把数据库一并列出来，会让用户
    # 以为数据库也要被覆盖（真机实测 --only sites 的计划里仍写着数据库文件）。
    if [[ ${only_db:-1} != 0 ]]; then
        [[ -n $db_file ]] && printf '  数据库    ：%s\n' "$db_file"
        [[ -n $pg_file ]] && printf '  PostgreSQL：%s\n' "$pg_file"
    else
        printf '  数据库    ：不动（本次范围不含数据库）\n'
        printf '  PostgreSQL：不动（本次范围不含数据库）\n'
    fi
    if [[ ${only_sites:-1} != 0 ]]; then
        [[ -n $sites_file ]] && printf '  站点归档  ：%s\n' "$sites_file"
    else
        printf '  站点归档  ：不动（本次范围不含站点）\n'
    fi
    if [[ ${only_config:-1} != 0 ]]; then
        # 优先实时数 MANIFEST：老备份的 meta 里 BACKUP_CONFIG_COUNT 可能是 0
        # （修好计数前生成的），照抄会显示「配置条目：0」而实际恢复 12 项。
        local _cfg_n
        _cfg_n=$(awk -F'\t' '!/^#/ && NF >= 3 { n++ } END { print n + 0 }' \
            "$meta/../MANIFEST.txt" 2>/dev/null || printf '')
        [[ $_cfg_n =~ ^[0-9]+$ ]] || _cfg_n=$(_backup_meta_get "$meta" BACKUP_CONFIG_COUNT || printf '0')
        printf '  配置条目  ：%s\n' "$_cfg_n"
    else
        printf '  配置条目  ：不动（本次范围不含配置）\n'
    fi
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
        # 登记到「本次写入」列表：恢复走的是 _restore_copy_path，不经过
        # safe_install，不登记的话收尾会报「本次没有写入或更新任何配置文件」，
        # 与上面十几条「已恢复」直接矛盾（真机实测）。
        if declare -p OG_CHANGED_DST >/dev/null 2>&1; then
            local _seen=0 _c
            for _c in "${OG_CHANGED_DST[@]}"; do [[ $_c == "$orig" ]] && { _seen=1; break; }; done
            (( _seen )) || OG_CHANGED_DST+=("$orig")
        fi
    done <"$dir/MANIFEST.txt"
    if (( skipped > 0 )); then
        # 跳过项只告警不失败：到这里有效记录都已复制完成。若在这里 return 1，
        # 调用方会直接 die——nginx -t / 回滚 / reload 全部不执行，系统停在
        # 「一半新一半旧」且 reload 缺失的状态，正是本函数注释要避免的局面。
        # 返回 0 让调用方继续走 nginx -t：配置坏了会触发回滚。
        log_error "有 $skipped 条配置未恢复（被校验拒绝，见上面的 [WARN]）；继续校验已恢复的配置"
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
    # 归档由本脚本以保属主方式打包（www:www / setgid 位都在包里）。
    # 恢复必须保留属主：--no-same-owner 会把整站解成 root:root，
    # PHP-FPM（www）立刻写不进 uploads / storage，恢复完站点是坏的。
    # 成员路径已过 ws_tar_validate（拒绝绝对路径 / ..），root 解包安全。
    tar -xzf "$file" -C "$WEB_ROOT_BASE" \
        >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
    (( rc == 0 )) || { log_error "站点归档解压失败（tar 退出码 $rc）：$file"; return 1; }
    # 非 root 恢复（罕见）拿不到属主：兜底归一到 WEB 运行身份，避免整站 root 属主。
    if (( EUID != 0 )) && declare -F vhost_fix_owner >/dev/null 2>&1; then
        log_warn '非 root 恢复无法保留归档属主；请恢复后执行 vhost --fix-owner 修正站点属主'
    fi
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
    local lock rc=0 lock_fd install_lock=''
    # 交互入口：没给 --from / --latest 时进菜单选备份与范围。
    # 选了 0 就整段跳过（不要继续走到「缺参数」的 die）。
    if restore_wants_interactive; then
        restore_interactive_menu || { log_info '已取消恢复'; return 0; }
    fi
    if flag restore_list || [[ ${DRY_RUN:-0} -eq 1 ]] || ! command -v flock >/dev/null 2>&1; then
        _do_restore_locked
        return $?
    fi
    # 恢复会改站点 / 配置 / 数据库：先与 install/vhost/upgrade 共用互斥锁，
    # 再拿备份锁与定时备份互斥；两层锁都拿不到就立即失败。
    ws_acquire_lock install OG_RESTORE_LOCK_FD || return 1
    install_lock=${OG_RESTORE_LOCK_FD:-}
    lock=$(_backup_lock_file)
    mkdir -p -- "$(dirname -- "$lock")" 2>/dev/null || true
    if ! exec {lock_fd}>"$lock"; then
        ws_release_lock "$install_lock"
        return 1
    fi
    if ! flock -n "$lock_fd"; then
        log_error "已有备份 / 恢复任务在运行（锁：$lock），已拒绝本次恢复"
        exec {lock_fd}>&-
        ws_release_lock "$install_lock"
        return 1
    fi
    _do_restore_locked
    rc=$?
    exec {lock_fd}>&-
    ws_release_lock "$install_lock"
    return $rc
}

# 恢复前展示备份范围并确认。全量备份不打扰用户（行为与以前一致）。
# 返回 0 = 继续；1 = 用户取消
_restore_show_scope() {
    local meta=${1:?} only_db=${2:-0} only_sites=${3:-0}
    local db_scope sites_scope db_names sites_names cfg
    db_scope=$(_backup_meta_get "$meta" BACKUP_DB_SCOPE || printf 'all')
    sites_scope=$(_backup_meta_get "$meta" BACKUP_SITES_SCOPE || printf 'all')
    db_names=$(_backup_meta_get "$meta" BACKUP_DB_NAMES || printf '')
    sites_names=$(_backup_meta_get "$meta" BACKUP_SITES_NAMES || printf '')
    cfg=$(_backup_meta_get "$meta" BACKUP_CONFIG_INCLUDED || printf '1')

    local selected=0
    [[ $db_scope == selected ]] && (( only_db )) && selected=1
    [[ $sites_scope == selected ]] && (( only_sites )) && selected=1
    [[ $cfg == 0 ]] && selected=1
    (( selected )) || return 0        # 全量备份：不打扰

    printf '\n===== 本次备份的范围 =====\n' >&2
    if (( only_db )); then
        if [[ $db_scope == selected ]]; then
            printf '  数据库  只含：%s\n' "${db_names//,/, }" >&2
            printf '          其他数据库不会被修改，保持当前状态\n' >&2
        else
            printf '  数据库  全库\n' >&2
        fi
    fi
    if (( only_sites )); then
        if [[ $sites_scope == selected ]]; then
            printf '  站点    只含：%s\n' "${sites_names//,/, }" >&2
            printf '          其他站点目录不会被修改\n' >&2
        else
            printf '  站点    全部\n' >&2
        fi
    fi
    [[ $cfg == 0 ]] && printf '  配置    不含（本次备份只记录了数据）\n' >&2
    printf '\n' >&2

    # 非交互调用（脚本 / cron）不等待确认：沿用 --yes 的语义
    if [[ ${ASSUME_YES:-0} -eq 1 ]] || [[ ! -t 0 ]]; then
        return 0
    fi
    local ans
    printf '  确认按上述范围恢复？输入 yes 继续，其他任意键取消：' >&2
    read -r ans || return 1
    [[ ${ans,,} == yes ]] || { log_info '已取消恢复'; return 1; }
    return 0
}

_do_restore_locked() {
    # 菜单里选的范围存在 RESTORE_ONLY_PICK（主入口会在分发前把 RESTORE_ONLY
    # 重置成 --only 的值或 all，直接用 RESTORE_ONLY 会被覆盖掉）。
    local dir='' only=${RESTORE_ONLY_PICK:-${RESTORE_ONLY:-all}}
    local only_db=0 only_config=0 only_sites=0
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

    # 选择性备份（只含部分库 / 站点）恢复前必须把范围摆出来：
    # 用户以为「恢复备份 = 回到备份时的状态」，但这份备份里没有的库
    # 根本不会被碰，保持现状。不说清楚就会出现「恢复完发现某个库还是旧的」。
    _restore_show_scope "$meta" "$only_db" "$only_sites" || return 1

    if ((only_db)) && [[ -z $db_file && -z $pg_file ]]; then
        if [[ $only == db ]]; then
            log_error '源备份里没有数据库 / PostgreSQL 文件，不能恢复数据库'
            return 1
        fi
        log_info '本次备份不含数据库，跳过数据库恢复'
        only_db=0
    fi
    # 「全部恢复」时备份里没有某种内容属于正常（比如站点备份没开），
    # 应当只跳过那一部分，不能整个中止；只有用户**明确要求**只恢复站点
    # 而备份里又没有时，才是真的没法执行。
    # 实测：选「全部恢复」被这里拦下，提示「没有站点归档（BACKUP_INCLUDE_SITES 未开启）」
    # 然后直接退出——这正是用户最需要恢复的时候，却什么都做不了。
    if ((only_sites)) && [[ -z $sites_file ]]; then
        if [[ $only == sites ]]; then
            log_error '源备份里没有站点归档（备份时 BACKUP_INCLUDE_SITES 未开启）'
            return 1
        fi
        log_info '本次备份不含站点归档，跳过站点恢复'
        only_sites=0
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

    _restore_print_plan "$dir" "$only" "$only_db" "$only_config" "$only_sites"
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
        has_systemd && run_nofail ws_systemctl_mutate daemon-reload || true
        if has_systemd && ws_systemctl_probe is-active --quiet nginx 2>/dev/null; then
            run_nofail systemctl reload nginx || log_warn 'Nginx reload 失败，请手工处理'
        fi
        # 只在本次真的恢复过对应配置文件时才提示重启：单纯「机器上有 /etc/my.cnf」
        # 并不代表这次动了它（--only config 也可能只含 nginx 片段）。
        if [[ -f $dir/MANIFEST.txt ]] && \
           grep -qE '^(/etc/mysql|/etc/my\.cnf|/etc/my\.cnf\.d)(/|$|\s)' "$dir/MANIFEST.txt" 2>/dev/null; then
            log_warn '数据库配置已恢复，但未自动重启数据库；请确认后手工 systemctl restart'
        fi
        if [[ -f $dir/MANIFEST.txt ]] && \
           grep -qE '^(/etc/postgresql|/var/lib/pgsql)(/|$|\s)' "$dir/MANIFEST.txt" 2>/dev/null; then
            log_warn 'PostgreSQL 配置已恢复，但未自动重启 PostgreSQL；请确认后手工重启'
        fi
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
