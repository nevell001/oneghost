#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 镜像加速模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
# ===========================================================================
# OneGhost 国内镜像加速层（可选）
# ---------------------------------------------------------------------------
# 设计要点：
#  1) 默认关闭。不显式 --mirror cn/auto，就完全不改机器、不做额外网络探测。
#  2) 镜像只是「候选」：逐 URL 探活 + 下载失败自动回落官方上游。镜像站挂了、
#     路径变了、版本没同步，都不会让部署失败，最多是慢一点。
#  3) 系统软件源只做白名单域名替换；先留 <原文件>.oneghost-orig，改完立刻
#     刷新包索引，失败自动还原原始文件，绝不留下一个装不上包的坏源。
#  4) 诊断一律走 stderr，stdout 只返回 URL / 路径，避免污染命令替换。
# ===========================================================================

: "${MIRROR_PROFILE:=off}"
: "${MIRROR_PROVIDER:=auto}"
: "${MIRROR_OS_REPOS:=yes}"
: "${MIRROR_PROBE_ENABLED:=yes}"
: "${MIRROR_PROBE_TIMEOUT:=8}"
: "${MIRROR_DOWNLOAD_TIMEOUT:=300}"
: "${MIRROR_DOWNLOAD_RETRY:=2}"
: "${MIRROR_AUTO_LATENCY:=1.5}"
# 择优时是否测速并按速度排序（见 mirror_pick）；关掉后回到「首个可达」的行为
: "${MIRROR_MEASURE_SPEED:=yes}"
: "${MIRROR_SPEED_WINDOW:=524288}"       # 测速最多取多少字节（512KB）
: "${MIRROR_SPEED_CAP_TIME:=6}"          # 测速最多等多少秒
: "${MIRROR_WARN_SPEED:=81920}"          # 低于 80KB/s 提示「这是慢源」；官方直连通常远低于此

# 注意：本文件由 common.sh 的 ws_init() 在【函数内部】source。bash 的 declare
# 在函数内会隐式创建局部变量，ws_init 一返回这些关联数组就消失了；随后
# mirror_load_table() 里的 MIRROR_URLS=() 会把它们重建为「索引数组」，
# 于是 MIRROR_URLS[nginx] 的下标进入算术上下文，键 nginx 被当成变量名，
# 在 set -u 下报 "nginx: unbound variable"。必须用 -g 强制全局（bash >= 4.2）。
# default（而非普通赋值）：allow_undeclared_variables 时在函数内 source 也不会变成局部变量
declare -gA MIRROR_URLS MIRROR_OFFICIAL MIRROR_PROBE
declare -gA MIRROR_PROBE_CACHE MIRROR_CHOSEN
MIRROR_URLS=() MIRROR_OFFICIAL=() MIRROR_PROBE=()
MIRROR_PROBE_CACHE=() MIRROR_CHOSEN=()
: "${OG_MIRROR_ORIG_FILES:=}"
OG_MIRROR_ORIG_FILES=()
declare -g MIRROR_USED_URL
MIRROR_USED_URL=""
MIRROR_KEYS="nginx sury_key sury_base remi_rpm remi_base mariadb_setup mariadb_apt mariadb_yum mysql_apt mysql_yum mysql_key pgdg_key pgdg_apt pgdg_rpm_key pgdg_rpm acme acme_single"

# ---------------------------------------------------------------------------
# 档位
# ---------------------------------------------------------------------------
mirror_enabled() {
    case ${MIRROR_PROFILE,,} in
        cn|china|on|yes|custom) return 0 ;;
        *) return 1 ;;
    esac
}

mirror_resolve_auto() {
    local cache_line ts val now t res=off
    now=$(date +%s)
    cache_line=$(state_get mirror-auto)
    if [[ -n $cache_line ]]; then
        ts=${cache_line%% *}; val=${cache_line#* }
        if [[ ${ts:-0} =~ ^[0-9]+$ ]] && (( now - ts < 86400 )); then
            printf '%s' "$val"; return 0
        fi
    fi
    # 测官方上游（nginx.org 首页目录）的握手+首字节耗时；超时/失败按「需要加速」处理
    if command -v curl >/dev/null 2>&1; then
        t=$(curl -o /dev/null -sS -w '%{time_total}' --connect-timeout 3 \
              --max-time 8 https://nginx.org/download/ 2>/dev/null) || t=999
    else
        t=999
    fi
    [[ -n $t ]] || t=999
    if awk -v t="$t" -v th="${MIRROR_AUTO_LATENCY}" 'BEGIN{exit !(t+0 > th+0)}'; then res=cn; fi
    # 只读动作 / dry-run 不写探测缓存：status 不能因为「跑了一次」就改了系统或状态目录
    if [[ ${DRY_RUN:-0} -eq 0 && ${OG_READONLY_RUN:-0} -eq 0 ]]; then
        state_set mirror-auto "$now $res"
    fi
    printf '%s' "$res"
}

mirror_register() {
    MIRROR_URLS[$1]=$2
    MIRROR_OFFICIAL[$1]=$3
    MIRROR_PROBE[$1]=${4:-}
}

# 从 mirrors.conf 载入 URL 表；放在 mirror_init 中执行，确保用户配置已 source
mirror_load_table() {
    # 重新声明为「全局关联数组」而不是简单 MIRROR_URLS=()：即使上面的声明因
    # 加载路径变化失效，这里也保证下标是字符串键，不会被当成算术表达式求值。
    declare -gA MIRROR_URLS=() MIRROR_OFFICIAL=() MIRROR_PROBE=()
    local nginx_official acme_official
    nginx_official=${MIRROR_NGINX_OFFICIAL:-}
    [[ -z $nginx_official ]] && \
        nginx_official="${NGINX_DOWNLOAD_BASE:-https://nginx.org/download}/%FILE%"
    acme_official=${MIRROR_ACME_OFFICIAL:-}
    [[ -z $acme_official ]] && \
        acme_official="${ACME_TARBALL_URL:-https://codeload.github.com/acmesh-official/acme.sh/tar.gz/refs/tags/v3.1.8}"

    mirror_register nginx "${MIRROR_NGINX_URLS:-}" "$nginx_official" ''
    mirror_register sury_key "${MIRROR_SURY_KEY_URLS:-}" "${MIRROR_SURY_KEY_OFFICIAL:-https://packages.sury.org/php/apt.gpg}" ''
    mirror_register sury_base "${MIRROR_SURY_BASE_URLS:-}" "${MIRROR_SURY_BASE_OFFICIAL:-https://packages.sury.org/php/}" "${MIRROR_SURY_BASE_PROBE:-dists/%CODENAME%/Release}"
    mirror_register remi_rpm "${MIRROR_REMI_RPM_URLS:-}" "${MIRROR_REMI_RPM_OFFICIAL:-https://rpms.remirepo.net/%PATH%}" ''
    mirror_register remi_base "${MIRROR_REMI_BASE_URLS:-}" "${MIRROR_REMI_BASE_OFFICIAL:-https://rpms.remirepo.net/}" "${MIRROR_REMI_SPEED_PROBE:-enterprise/%MAJOR%/php84/%ARCH%/repodata/repomd.xml}"
    mirror_register mariadb_setup "${MIRROR_MARIADB_SETUP_URLS:-}" "${MIRROR_MARIADB_SETUP_OFFICIAL:-https://downloads.mariadb.com/MariaDB/mariadb_repo_setup}" ''
    mirror_register mariadb_apt "${MIRROR_MARIADB_APT_URLS:-}" "${MIRROR_MARIADB_APT_OFFICIAL:-https://apt.mariadb.org/mariadb/repo}" ''
    mirror_register mariadb_yum "${MIRROR_MARIADB_YUM_URLS:-}" "${MIRROR_MARIADB_YUM_OFFICIAL:-https://yum.mariadb.org}" ''
    mirror_register mysql_apt "${MIRROR_MYSQL_APT_URLS:-}" "${MIRROR_MYSQL_APT_OFFICIAL:-https://repo.mysql.com/apt/%OS%}" "${MIRROR_MYSQL_APT_PROBE:-dists/%CODENAME%/Release}"
    mirror_register mysql_yum "${MIRROR_MYSQL_YUM_URLS:-}" "${MIRROR_MYSQL_YUM_OFFICIAL:-https://repo.mysql.com/yum}" "${MIRROR_MYSQL_YUM_PROBE:-mysql-%VER%-community/el/%OS_MAJOR%/%ARCH%/repodata/repomd.xml}"
    mirror_register mysql_key "${MIRROR_MYSQL_KEY_URLS:-}" "${MIRROR_MYSQL_KEY_OFFICIAL:-https://repo.mysql.com/RPM-GPG-KEY-mysql-2025}" ''
    mirror_register pgdg_key "${MIRROR_PGDG_KEY_URLS:-}" "${MIRROR_PGDG_KEY_OFFICIAL:-https://www.postgresql.org/media/keys/ACCC4CF8.asc}" ''
    mirror_register pgdg_apt "${MIRROR_PGDG_APT_URLS:-}" "${MIRROR_PGDG_APT_OFFICIAL:-https://apt.postgresql.org/pub/repos/apt}" "${MIRROR_PGDG_APT_PROBE:-dists/%CODENAME%-pgdg/Release}"
    mirror_register pgdg_rpm_key "${MIRROR_PGDG_RPM_KEY_URLS:-}" "${MIRROR_PGDG_RPM_KEY_OFFICIAL:-https://download.postgresql.org/pub/repos/yum/keys/PGDG-RPM-GPG-KEY-RHEL}" ''
    mirror_register pgdg_rpm "${MIRROR_PGDG_RPM_URLS:-}" "${MIRROR_PGDG_RPM_OFFICIAL:-https://download.postgresql.org/pub/repos/yum}" ''
    mirror_register acme "${MIRROR_ACME_URLS:-}" "$acme_official" ''
    mirror_register acme_single "${MIRROR_ACME_SINGLE_URLS:-}" "${MIRROR_ACME_SINGLE_OFFICIAL:-}" ''
}

# OG_MIRROR_CLI 由主入口在解析到 --mirror 时设置；档位会持久化到 state 目录
mirror_init() {
    local saved
    if [[ -n ${OG_MIRROR_CLI:-} ]]; then
        MIRROR_PROFILE=$OG_MIRROR_CLI
        # dry-run 不落盘：预演把档位持久化了，正式运行时用户会莫名沿用「预演时选过」的设置
        if [[ ${DRY_RUN:-0} -eq 1 || ${OG_READONLY_RUN:-0} -eq 1 ]]; then
            log_info "镜像档位 ${MIRROR_PROFILE} 仅本次生效，不写状态文件（dry-run / 只读动作）"
        else
            state_set mirror-profile "$MIRROR_PROFILE"
            log_info "镜像档位已设置并持久化：$MIRROR_PROFILE"
        fi
    else
        saved=$(state_get mirror-profile)
        [[ -n $saved ]] && MIRROR_PROFILE=$saved
    fi
    case ${MIRROR_PROFILE,,} in
        off|none|no|0|disable*) MIRROR_PROFILE=off ;;
        auto)
            if [[ ${OG_READONLY_RUN:-0} -eq 1 ]]; then
                # status / check 只读：不做上游延迟探测（既慢又可能在弱网下卡 8 秒）
                log_info '只读动作：跳过 auto 延迟探测（档位保持 auto）'
            else
                MIRROR_PROFILE=$(mirror_resolve_auto)
                log_info "auto 探测官方上游后的档位：$MIRROR_PROFILE"
            fi ;;
        cn|china|on|yes|custom) MIRROR_PROFILE=cn ;;
        *) log_warn "未知镜像档位 '$MIRROR_PROFILE'，按 off 处理"; MIRROR_PROFILE=off ;;
    esac
    mirror_load_table
    if mirror_enabled; then
        log_info "镜像加速：启用（provider=${MIRROR_PROVIDER}，系统源=${MIRROR_OS_REPOS}）"
    else
        log_debug '镜像加速：关闭，全部直连官方上游'
    fi
}

# ---------------------------------------------------------------------------
# URL 候选 / 探活 / 下载
# ---------------------------------------------------------------------------
# %KEY% 占位符替换（不会碰 shell 的 $变量）
mirror_tpl() {
    local s=$1 kv k v
    shift
    for kv in "$@"; do
        [[ $kv == *=* ]] || continue
        k=${kv%%=*}; v=${kv#*=}
        s=${s//%$k%/$v}
    done
    printf '%s' "$s"
}

mirror_probe_url() {
    local url=$1 rc
    if [[ ${MIRROR_PROBE_CACHE[$url]+set} ]]; then
        return "${MIRROR_PROBE_CACHE[$url]}"
    fi
    if ! is_true "${MIRROR_PROBE_ENABLED}"; then
        rc=0
    elif curl -fsSIL --connect-timeout 3 --max-time "${MIRROR_PROBE_TIMEOUT}" \
            -o /dev/null "$url" >>"${OG_LOG:-/dev/null}" 2>&1; then
        rc=0
    # 部分镜像站拒绝 HEAD，退回 Range GET（只取 1 字节，max-time 兜底防整包下载）
    elif curl -fsSL --connect-timeout 3 --max-time "${MIRROR_PROBE_TIMEOUT}" \
            --range 0-0 -o /dev/null "$url" >>"${OG_LOG:-/dev/null}" 2>&1; then
        rc=0
    else
        rc=1
    fi
    MIRROR_PROBE_CACHE[$url]=$rc
    return "$rc"
}

mirror_raw_candidates() {
    local key=$1; shift
    local u urls official
    urls=$(mirror_tpl "${MIRROR_URLS[$key]:-}" "$@")
    official=$(mirror_tpl "${MIRROR_OFFICIAL[$key]:-}" "$@")
    for u in $urls; do [[ -n $u ]] && printf '%s\n' "$u"; done
    [[ -n $official ]] && printf '%s\n' "$official"
}

# 实际使用的候选：关闭镜像时只留官方，开启时「镜像在前、官方兜底」
mirror_candidates() {
    local key=$1; shift
    if ! mirror_enabled; then
        local official
        official=$(mirror_tpl "${MIRROR_OFFICIAL[$key]:-}" "$@")
        [[ -n $official ]] && printf '%s\n' "$official"
        return 0
    fi
    mirror_raw_candidates "$key" "$@"
}

# 择优结果落盘：mirror_pick 常在 $(...) 子 shell 中运行，内存数组传不回主进程
mirror_note_chosen() {
    local k=$1 v=$2 d="${STATE_DIR:-/var/lib/oneghost}/mirror-chosen"
    [[ ${DRY_RUN:-0} -eq 1 || ${OG_READONLY_RUN:-0} -eq 1 ]] && return 0
    mkdir -p "$d" 2>/dev/null || return 0
    printf '%s\n' "$v" > "$d/$k" 2>/dev/null || true
}

# 候选连带上限的传输耗时（秒）。比单纯探活更能反映「能连上但很慢」的源：
# 线上实测官方 rpms.remirepo.net 连 TLS 就要 2~4 秒、小文件只有 6~8KB/s，
# 而镜像站 0.1 秒内即可连上、传输快 20~70 倍。测速失败返回非 0。
mirror_time_limited() {
    local url=$1 cap=${2:-${MIRROR_SPEED_CAP_TIME}} t
    [[ ${DRY_RUN:-0} -eq 1 || ${OG_READONLY_RUN:-0} -eq 1 ]] && t=0
    if [[ -z ${t:-} ]]; then
        t=$(curl -fsSL --connect-timeout 3 --max-time "$cap" \
                --range "0-$(( MIRROR_SPEED_WINDOW - 1 ))" \
                -o /dev/null -w '%{time_total}' "$url" 2>/dev/null) || return 1
    fi
    [[ -n $t ]] || return 1
    printf '%s' "$t"
}

# 下载速度（字节/秒）：按「最少耗时」换算，用来给候选排序并在日志里报实际数字。
mirror_speed_bps() {
    local t=$1 bytes=${2:-${MIRROR_SPEED_WINDOW}}
    [[ -n $t ]] || { printf '0'; return 0; }
    awk -v b="$bytes" -v t="$t" 'BEGIN{ s = (t > 0) ? b / t : 0; printf "%d", s }'
}

# 写一行「某类来源的实测速度」，让用户一眼看出是镜像还是官方直连在拖慢安装
mirror_log_speed() {
    local label=$1 url=$2 t=$3 bps
    [[ -n $t ]] || return 0
    bps=$(mirror_speed_bps "$t")
    if (( bps > 0 && bps < MIRROR_WARN_SPEED )); then
        log_warn "${label} 实测约 $(awk -v s="$bps" 'BEGIN{printf "%.0f", s/1024}')KB/s（偏慢）：$url"
        log_warn '  慢源会拖长安装：可在 config/mirrors.conf 调整候选顺序，或改用国内镜像/内网源'
    else
        log_info "${label} 实测约 $(awk -v s="$bps" 'BEGIN{printf "%.0f", s/1024}')KB/s：$url"
    fi
}

# 择优候选：逐个探活，顺带测速，返回「耗时<空格>URL」；探活失败或无测速探针时耗时为空。
mirror_pick_candidates() {
    local key=$1; shift
    local official probe_tpl u purl t
    official=$(mirror_tpl "${MIRROR_OFFICIAL[$key]:-}" "$@")
    probe_tpl=${MIRROR_PROBE[$key]:-}
    while IFS= read -r u; do
        [[ -n $u ]] || continue
        purl=$u
        [[ -n $probe_tpl ]] && purl="${u%/}/$(mirror_tpl "$probe_tpl" "$@")"
        mirror_probe_url "$purl" || continue
        t=''
        if is_true "${MIRROR_MEASURE_SPEED}" && [[ -n $probe_tpl ]]; then
            t=$(mirror_time_limited "$purl") || t=''
        fi
        printf '%s %s\n' "${t:--}" "$u"
    done < <(mirror_candidates "$key" "$@")
}

# 返回最合适的 URL（用于把仓库 base 写进配置文件），无可达候选则官方上游。
# 「最合适」= 可达且实测最快：只比「谁能连上」会挑中「连得上但只有几 KB/s」的源，
# 这正是线上 remi 卡十几分钟的原因。官方上游永远参与比较，镜像全慢时也能量出差距。
mirror_pick() {
    local key=$1; shift
    local official rows best_url='' best_t='' t u chosen_t=''
    official=$(mirror_tpl "${MIRROR_OFFICIAL[$key]:-}" "$@")
    mirror_enabled || { printf '%s' "$official"; return 0; }
    rows=$(mirror_pick_candidates "$key" "$@")
    if [[ -z $rows ]]; then
        mirror_note_chosen "$key" "$official"
        # 不能静默回落：用户以为「镜像加速已启用」，实际走的是官方（可能极慢）。
        log_warn "未找到可达的国内镜像候选（$key），本轮使用官方上游：$official"
        printf '%s' "$official"
        return 0
    fi
    # 有实测耗时的候选按耗时升序；没有测速的候选保留原顺序排在测速候选之后
    local measured ranked
    measured=$(printf '%s\n' "$rows" | awk '$1 != "-"' | sort -g -k1,1)
    ranked=$(printf '%s\n' "$rows" | awk '$1 == "-"')
    while IFS=' ' read -r t u; do
        [[ -n $u ]] || continue
        if [[ $t != '-' ]]; then
            best_url=$u; best_t=$t
            break
        fi
        [[ -z $best_url ]] && best_url=$u
    done < <(printf '%s\n%s\n' "$measured" "$ranked" | awk 'NF')
    [[ -n $best_url ]] || best_url=$official
    # 官方直连被选中时也要说清楚：此时没有可用的国内镜像候选
    [[ $best_url == "$official" ]] && log_warn "未找到可用的国内镜像，回落到官方上游：$official"
    MIRROR_CHOSEN[$key]=$best_url
    mirror_note_chosen "$key" "$best_url"
    chosen_t=$best_t
    if [[ -n $chosen_t ]]; then
        mirror_log_speed "镜像择优（$key）" "$best_url" "$chosen_t"
    else
        log_debug "镜像择优：$key → $best_url（无测速数据）"
    fi
    printf '%s' "$best_url"
}

# 逐个候选下载，全失败返回 1（由调用方决定 die 还是继续）；成功时 MIRROR_USED_URL 记录来源
mirror_download() {
    local key=$1 dest=$2 label=$3; shift 3
    local u rc
    mkdir -p "$(dirname "$dest")" 2>/dev/null || return 1
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将下载 $label → $dest"
        return 0
    fi
    while IFS= read -r u; do
        [[ -n $u ]] || continue
        log_info "下载 $label：$u"
        # 心跳里显示真实下载进度：先问远端大小，再原地刷新已下载字节 / 百分比 / 速度。
        # 非终端（CI / 重定向）不额外发 HEAD 请求，保持原行为。
        OG_LIVE_KIND=file
        OG_LIVE_FILE="${dest}.part"
        OG_LIVE_LABEL="下载 $label"
        OG_LIVE_TOTAL=0
        progress_supported && OG_LIVE_TOTAL=$(_ws_http_size "$u")
        if _ws_run_capture curl -fsSL --retry "${MIRROR_DOWNLOAD_RETRY}" --retry-delay 1 \
                --connect-timeout 10 --max-time "${MIRROR_DOWNLOAD_TIMEOUT}" \
                -o "${dest}.part" "$u" \
           && [[ -s "${dest}.part" ]]; then
            # 防「200 但是错误页/HTML」：tarball 先验证完整性和成员路径再接受该候选
            if [[ $dest == *.tar.gz || $dest == *.tgz ]]; then
                ws_tar_validate "${dest}.part"; rc=$?
                if (( rc != 0 )); then
                    if (( rc == 1 )); then
                        log_warn "候选 tarball 含绝对路径或 .. 成员，跳过：$u"
                    else
                        log_warn "候选返回的不是有效 tarball，跳过：$u"
                    fi
                    rm -f "${dest}.part"
                    continue
                fi
            fi
            mv -f "${dest}.part" "$dest" || return 1
            MIRROR_USED_URL=$u
            log_info "下载完成：$label（$(wc -c < "$dest" | tr -d '[:space:]') bytes）"
            return 0
        fi
        log_warn "候选不可用，尝试下一个：$u"
        rm -f "${dest}.part"
    done < <(mirror_candidates "$key" "$@")
    log_error "所有下载候选均失败：$label"
    return 1
}

# ---------------------------------------------------------------------------
# 仓库文件：备份 → 前缀替换 → 刷新索引 → 失败回滚
# ---------------------------------------------------------------------------
mirror_os_base() {
    case ${MIRROR_PROVIDER:-auto} in
        tuna)     printf 'https://mirrors.tuna.tsinghua.edu.cn' ;;
        ustc)     printf 'https://mirrors.ustc.edu.cn' ;;
        huawei)   printf 'https://repo.huaweicloud.com' ;;
        tencent)  printf 'https://mirrors.cloud.tencent.com' ;;
        custom)   printf '%s' "${MIRROR_CUSTOM_OS_BASE:-https://mirrors.aliyun.com}" ;;
        *)        printf 'https://mirrors.aliyun.com' ;;
    esac
}

# 本脚本改写过的 .oneghost-orig 登记表：mirror_restore_all 只恢复这里记录的文件，
# 不再用 glob 扫描 /etc 下所有 *.oneghost-orig（可能来自其它工具或旧实验）。
mirror_registry_file() {
    printf '%s/mirror-orig-files' "${STATE_DIR:-/var/lib/oneghost}"
}

mirror_register_orig() {
    local orig=$1 reg dir
    [[ -n $orig ]] || return 0
    reg=$(mirror_registry_file)
    dir=${reg%/*}
    mkdir -p "$dir" 2>/dev/null || return 0
    grep -qxF -- "$orig" "$reg" 2>/dev/null || printf '%s\n' "$orig" >>"$reg" 2>/dev/null || true
}

# 同目录临时文件 + mv：避免 sed/cat 直接截断源文件，中途失败留下半个 repo。
# 保留原文件的权限位与属主（mktemp 默认 600 / 当前用户）。
mirror_replace_file() {
    local src=$1 dst=$2 tmp=''
    [[ -f $src ]] || return 1
    tmp=$(mktemp "${dst}.oneghost-tmp.XXXXXX" 2>/dev/null) || {
        log_warn "无法在目标目录创建临时文件：$dst"
        return 1
    }
    if ! cat -- "$src" >"$tmp"; then
        unlink "$tmp" 2>/dev/null || true
        return 1
    fi
    chmod --reference="$dst" "$tmp" 2>/dev/null || chmod 0644 "$tmp" 2>/dev/null || true
    chown --reference="$dst" "$tmp" 2>/dev/null || true
    if ! mv -f -- "$tmp" "$dst" 2>/dev/null; then
        unlink "$tmp" 2>/dev/null || true
        return 1
    fi
    return 0
}

# 留一份 .oneghost-orig（同名保留 = 可反复恢复），并登记到常规备份清单
mirror_backup_repo_file() {
    local f=$1 orig="${1}.oneghost-orig" tmp
    [[ ${DRY_RUN:-0} -eq 1 || ${OG_READONLY_RUN:-0} -eq 1 ]] && return 1
    [[ -f $f ]] || return 1
    if [[ ! -f $orig ]]; then
        tmp="${orig}.tmp.$$"
        cp -a -- "$f" "$tmp" 2>/dev/null || return 1
        if ! mv -f -- "$tmp" "$orig" 2>/dev/null; then
            unlink "$tmp" 2>/dev/null || true
            return 1
        fi
    fi
    OG_MIRROR_ORIG_FILES+=("$f")
    mirror_register_orig "$orig"
    backup_path "$f" >/dev/null 2>&1 || true
    printf '%s' "$orig"
}

# 把文件里的官方仓库前缀替换成镜像前缀；无匹配时不动文件
mirror_rewrite_repo_file() {
    local f=$1 off=$2 mir=$3 orig tmp lit
    [[ ${DRY_RUN:-0} -eq 1 || ${OG_READONLY_RUN:-0} -eq 1 ]] && return 0
    [[ -f $f ]] || return 1
    # 镜像前缀为空时绝不能继续 sed：会把官方 URL 替换成空串，留下相对 baseurl
    # （真机事故：upgrade 路径没加载镜像表 → remi_base 空 → baseurl=enterprise/...）。
    [[ -n $mir ]] || { log_warn "镜像地址为空，拒绝改写仓库文件：$f"; return 1; }
    grep -qF "$off" "$f" 2>/dev/null || { log_debug "未匹配官方前缀，跳过：$f"; return 0; }
    [[ $off == "$mir" ]] && return 0
    orig=$(mirror_backup_repo_file "$f") || { log_warn "无法备份仓库文件：$f"; return 1; }
    # 转义正则元字符，避免 URL 里的 . / ? 造成误匹配
    lit=$(printf '%s' "$off" | sed -e 's/[][\\.^$*+?(){}|]/\\&/g')
    tmp=$(mktemp)
    sed -e "s|${lit}|${mir}|g" "$f" > "$tmp"
    if ! grep -qF "$MANAGED_MARKER" "$tmp"; then
        { printf '# %s — mirror source; original saved at %s\n' "$MANAGED_MARKER" "$orig"; cat "$tmp"; } > "${tmp}.2"
        mv -f "${tmp}.2" "$tmp" || { rm -f "${tmp}.2" "$tmp"; log_warn "写入镜像源失败：$f（临时文件替换失败，未改动原文件）"; return 1; }
    fi
    mirror_replace_file "$tmp" "$f" || { rm -f "$tmp"; log_warn "写入镜像源失败：$f"; return 1; }
    rm -f "$tmp"
    log_info "仓库源已指向国内镜像：$f → $mir"
    return 0
}

# 恢复本次会话中从 start 下标起被改写的文件
mirror_restore_from() {
    local start=${1:-0} i f orig
    if [[ ${DRY_RUN:-0} -eq 1 || ${OG_READONLY_RUN:-0} -eq 1 ]]; then
        log_info '[dry-run] 将还原本阶段改写的源文件；本次不改写任何文件'
        return 0
    fi
    (( start < 0 )) && start=0
    for ((i=start; i<${#OG_MIRROR_ORIG_FILES[@]}; i++)); do
        f=${OG_MIRROR_ORIG_FILES[$i]}
        orig="$f.oneghost-orig"
        if [[ -f $orig ]]; then
            mirror_replace_file "$orig" "$f" && log_warn "已还原原始源文件：$f"
        fi
    done
}

# 全局恢复：只恢复本脚本登记过的 .oneghost-orig，供 mirror --restore 与
# 「切换回 off」使用。不能扫描 /etc 下所有 *.oneghost-orig：其它工具或旧实验
# 留下的文件一旦被误当成原件，会用错误内容覆盖当前源。
mirror_restore_all() {
    local reg orig f found=0 failed=0
    MIRROR_RESTORE_FAILED=()
    if [[ ${DRY_RUN:-0} -eq 1 || ${OG_READONLY_RUN:-0} -eq 1 ]]; then
        log_info '[dry-run] 将恢复本脚本登记过的源文件；本次不改写任何文件'
        return 0
    fi
    reg=$(mirror_registry_file)
    if [[ ! -f $reg ]]; then
        log_info '没有登记过被 OneGhost 改写过的源文件，无需恢复'
        return 0
    fi
    while IFS= read -r orig; do
        [[ -n $orig ]] || continue
        # 登记表只接受 /etc 下的 *.oneghost-orig，防止被篡改后恢复任意路径。
        case $orig in
            /etc/*.oneghost-orig) ;;
            *) log_warn "登记表中有非法路径，已忽略：$orig"; continue ;;
        esac
        [[ -f $orig ]] || continue
        f=${orig%.oneghost-orig}
        if mirror_replace_file "$orig" "$f" 2>/dev/null; then
            log_info "已恢复：$f（备份保留在 $orig）"
            found=$((found + 1))
        else
            log_warn "恢复失败，请手工处理：$f"
            MIRROR_RESTORE_FAILED+=("$orig")
            failed=1
        fi
    done < "$reg"
    if (( found == 0 )); then
        log_info '未发现被 OneGhost 改写过的源文件，无需恢复'
        return 0
    fi
    # 恢复后强制刷新索引
    case ${PKG_MGR:-} in
        apt) APT_UPDATED=0; apt-get update -qq >>"${OG_LOG:-/dev/null}" 2>&1 || \
                 log_warn '恢复后 apt 索引刷新失败，请手工执行 apt-get update' ;;
        dnf|yum) "${PKG_MGR:-}" makecache -y >>"${OG_LOG:-/dev/null}" 2>&1 || \
                 log_warn "恢复后 ${PKG_MGR:-} makecache 失败，请手工处理" ;;
    esac
    # 调用方（--purge-all）必须知道哪些原件没还原成功：这些 *.oneghost-orig
    # 一旦跟着删除，原系统源就永久丢失了。
    (( failed )) && return 1
    return 0
}

# 刷新包索引；失败只回滚本阶段改写的文件，不误伤更早完成的组件
mirror_verify_repos() {
    local start=${1:-0} ok=1 out='' _ln
    case ${PKG_MGR:-} in
        apt)
            APT_UPDATED=0
            out=$(apt-get update -qq 2>&1) || ok=0
            ;;
        dnf|yum)
            out=$("${PKG_MGR:-}" makecache -y --setopt=timeout=60 --setopt=retries=2 2>&1) || ok=0
            ;;
        *) return 0 ;;
    esac
    [[ -n $out ]] && printf '%s\n' "$out" >>"${OG_LOG:-/dev/null}"
    if (( ok == 0 )); then
        log_warn '镜像源刷新索引失败，自动还原本阶段改写的源文件并回落到官方上游'
        # 把真正让 makecache 失败的末尾几行打出来：上一次只有一句笼统的
        # 「刷新索引失败」，用户看不到是哪个仓库 / 哪个错误，没法排查。
        if [[ -n $out ]]; then
            while IFS= read -r _ln; do log_warn "  $_ln"; done < <(printf '%s\n' "$out" | tail -n 5)
        fi
        mirror_restore_from "$start"
        APT_UPDATED=0
        return 1
    fi
    APT_UPDATED=1
    return 0
}

# 系统软件源：仅替换白名单里的官方域名，用户自定义源一律不动
mirror_setup_os_repos() {
    mirror_enabled || return 0
    is_true "${MIRROR_OS_REPOS}" || {
        log_info '镜像加速已启用，但按配置保持系统软件源不变'
        return 0
    }
    # dry-run 绝不改写系统源：这里一旦落盘，预演结束后机器会一直指向镜像站
    if [[ ${DRY_RUN:-0} -eq 1 || ${OG_READONLY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将把系统软件源切换到国内镜像（$(mirror_os_base)），本次不改写任何文件"
        return 0
    fi
    local base f tmp mark=${#OG_MIRROR_ORIG_FILES[@]} changed=0 orig
    base=$(mirror_os_base)
    log_step "配置系统软件源国内镜像（$base，仅替换发行版官方域名）"

    if [[ ${OS_FAMILY:-} == debian ]]; then
        for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list \
                 /etc/apt/sources.list.d/*.sources; do
            [[ -f $f ]] || continue
            # 已托管 = 之前由本脚本换过，重复执行直接跳过（幂等）
            grep -qF "$MANAGED_MARKER" "$f" 2>/dev/null && continue
            grep -qE 'deb\.debian\.org|security\.debian\.org|archive\.ubuntu\.com|security\.ubuntu\.com|ports\.ubuntu\.com' "$f" 2>/dev/null || continue
            orig=$(mirror_backup_repo_file "$f") || continue
            tmp=$(mktemp)
            sed -E \
                -e "s|https?://deb\.debian\.org/debian|${base}/debian|g" \
                -e "s|https?://security\.debian\.org/debian-security|${base}/debian-security|g" \
                -e "s|https?://[a-z0-9.-]*archive\.ubuntu\.com/ubuntu|${base}/ubuntu|g" \
                -e "s|https?://security\.ubuntu\.com/ubuntu|${base}/ubuntu|g" \
                -e "s|https?://ports\.ubuntu\.com/ubuntu-ports|${base}/ubuntu-ports|g" \
                "$f" > "$tmp"
            if ! cmp -s "$tmp" "$f"; then
                { printf '# %s — mirror source; original saved at %s\n' "$MANAGED_MARKER" "$orig"; cat "$tmp"; } > "${tmp}.2"
                if ! mirror_replace_file "${tmp}.2" "$f"; then
                    log_warn "写入镜像源失败：$f"
                    rm -f "${tmp}.2" "$tmp"
                    continue
                fi
                rm -f "${tmp}.2"
                changed=$((changed + 1))
                log_info "系统源已切换：$f"
            fi
            rm -f "$tmp"
        done
    else
        # RHEL 系：只在文件里已有明确 baseurl 时做域名替换，绝不猜测 metalink 布局；
        # Fedora 使用 metalink 就近调度，默认不动它的系统源。
        for f in /etc/yum.repos.d/*.repo; do
            [[ -f $f ]] || continue
            grep -qF "$MANAGED_MARKER" "$f" 2>/dev/null && continue
            grep -qE '^baseurl=.*(mirror\.centos\.org|dl\.rockylinux\.org|repo\.almalinux\.org)' "$f" 2>/dev/null || continue
            orig=$(mirror_backup_repo_file "$f") || continue
            tmp=$(mktemp)
            sed -E \
                -e "s|^(baseurl=)https?://mirror\.centos\.org/centos|\\1${base}/centos|g" \
                -e "s|^(baseurl=)https?://dl\.rockylinux\.org/pub/rocky|\\1${base}/rocky|g" \
                -e "s|^(baseurl=)https?://repo\.almalinux\.org/almalinux|\\1${base}/almalinux|g" \
                -e 's|^(mirrorlist|metalink)=|# \1=|g' \
                "$f" > "$tmp"
            if ! cmp -s "$tmp" "$f"; then
                { printf '# %s — mirror source; original saved at %s\n' "$MANAGED_MARKER" "$orig"; cat "$tmp"; } > "${tmp}.2"
                if ! mirror_replace_file "${tmp}.2" "$f"; then
                    log_warn "写入镜像源失败：$f"
                    rm -f "${tmp}.2" "$tmp"
                    continue
                fi
                rm -f "${tmp}.2"
                changed=$((changed + 1))
                log_info "系统源已切换：$f"
            fi
            rm -f "$tmp"
        done
        if (( changed == 0 )); then
            # 「私有源」在这里指**用户自己机器上的**仓库写法（metalink /
            # 内网镜像 / 公司仓库），不是 OneGhost 的源——项目不提供任何
            # 自有仓库，全部指向公开上游或公共镜像。措辞要说清楚，
            # 否则用户会以为脚本偷偷接了自己的源。
            log_warn '本机系统源使用 metalink / 自建镜像，不是可直接替换的 baseurl 形式，未做改动'
            log_warn '  这不影响安装：第三方仓库（Remi / MariaDB / MySQL / PGDG）仍走镜像加速'
            log_warn '  如需让系统源也走国内镜像，请自行修改 /etc/yum.repos.d/*.repo'
        fi
    fi

    if (( changed == 0 )); then
        log_info '未发现可安全替换的官方系统源（可能已是国内源或自建源），保持原样'
        return 0
    fi
    if ! mirror_verify_repos "$mark"; then
        log_warn '系统源已还原为原始配置，本次继续使用官方上游（不影响后续安装）'
        MIRROR_OS_REPOS=no
        return 1
    fi
    log_info "系统源镜像生效（改写了 $changed 个文件，原始副本 *.oneghost-orig 已保留）"
    return 0
}

# ---------------------------------------------------------------------------
# 状态 / 探测（只读）
# ---------------------------------------------------------------------------
# 某个镜像键对当前发行版是否有意义（用于 status 展示过滤）。
# apt 系（Debian/Ubuntu）才有 sury / mariadb_apt / mysql_apt / pgdg_apt；
# yum 系才有 *_yum / *_rpm。展示不属于本机的项只会误导排查。
mirror_status_key_applicable() {
    local key=${1:-}
    case ${OS_FAMILY:-} in
        debian)
            case $key in
                *_yum|*_rpm|remi_rpm|pgdg_rpm_key) return 1 ;;
            esac ;;
        rhel)
            case $key in
                sury_key|sury_base|mariadb_apt|mysql_apt|pgdg_apt) return 1 ;;
            esac ;;
    esac
    return 0
}

mirror_status() {
    printf '\n===== 镜像加速状态 =====\n'
    printf '  档位        : %s（持久化：%s）\n' "$MIRROR_PROFILE" \
        "$(state_get mirror-profile | grep -v '^$' || printf '未设置')"
    printf '  供应商      : %s  系统源替换: %s\n' "${MIRROR_PROVIDER}" "${MIRROR_OS_REPOS}"
    printf '  实际选用    :\n'
    local k f found=0
    # 状态目录里可能残留「与本发行版无关」的条目：例如在 RHEL 系上
    # 显示 sury_base（那是 Debian/Ubuntu 才用的 PHP 源），只会让排查的人
    # 困惑「我什么时候配了 sury」。按当前发行版过滤掉不适用的键。
    for f in "${STATE_DIR:-/var/lib/oneghost}"/mirror-chosen/*; do
        [[ -f $f ]] || continue
        k=$(basename "$f")
        mirror_status_key_applicable "$k" || continue
        printf '    %-14s → %s\n' "$k" "$(cat "$f")"
        found=$((found + 1))
    done
    if (( found == 0 )); then
        for k in "${!MIRROR_CHOSEN[@]}"; do
            mirror_status_key_applicable "$k" || continue
            printf '    %-14s → %s\n' "$k" "${MIRROR_CHOSEN[$k]}"
            found=$((found + 1))
        done
    fi
    (( found > 0 )) || printf '    （本次尚未触发下载/仓库择优）\n'
    printf '  最近下载来源: %s\n' "${MIRROR_USED_URL:-（无）}"
    printf '  恢复命令    : sudo bash oneghost mirror --mirror-restore\n'
}

# --mirror-check 只列当前系统真正会用到的候选：Debian 不探 remi/yum，
# RHEL 不探 sury/apt；配置里没有镜像候选（只有官方直连）的类型也不列。
mirror_key_applies() {
    local key=$1
    [[ -n ${MIRROR_URLS[$key]:-} ]] || return 1
    case ${OS_FAMILY:-} in
        debian)
            case $key in
                remi_rpm|remi_base|mariadb_yum|mysql_yum) return 1 ;;
            esac ;;
        rhel)
            case $key in
                sury_key|sury_base|mariadb_apt|mysql_apt|mysql_key) return 1 ;;
            esac ;;
    esac
    return 0
}

# 组件源连通性自检：一次性把「装机会用到的每个下载源」都测一遍。
# 与 mirror_check 的分工：那个查的是 apt/yum 仓库候选，这个查的是
# Nginx 源码 / Node / JDK / Maven / Composer / acme.sh 这些**具体文件**的 URL。
# 用途：装机前先知道哪个源在当前网络下不通，而不是装到一半才发现。
mirror_source_check() {
    printf '\n===== 组件下载源自检（只读，不下载正文）=====\n'
    local tmo=${MIRROR_PROBE_TIMEOUT:-8}
    [[ $tmo =~ ^[0-9]+$ ]] || tmo=8
    printf '  超时 %ss/个；只取响应头，不下载文件\n\n' "$tmo"

    local arch; arch=$(uname -m 2>/dev/null || printf 'x86_64')
    local ngv=${NGINX_VERSION_DEFAULT:-1.30.9}
    # Node 的默认值只是主版本号（24），而 URL 需要完整补丁号。
    # 自检时现查一次上游 index.json；查不到就退回主版本号拼路径
    # （此时该 URL 必然 404，报告里会显示出来，用户能看到「版本没解析出来」）。
    local ndv=${NODE_VERSION_DEFAULT:-24}
    if [[ $ndv =~ ^[0-9]+$ ]]; then
        # SHASUMS256.txt 只有几十 KB，比 index.json（几 MB）快得多；
        # 从中取任意一个 node-v<完整版本>- 前缀即可。
        local _full
        _full=$(curl -fsSL --max-time 10 \
                "https://npmmirror.com/mirrors/node/latest-v${ndv}.x/SHASUMS256.txt" 2>/dev/null \
                | grep -oE "node-v${ndv}\.[0-9]+\.[0-9]+-" | head -1 \
                | sed -E "s/^node-v//; s/-$//") || _full=''
        [[ -n $_full ]] && ndv=$_full
    fi
    local jdv=${JDK_VERSION_DEFAULT:-21}
    local mav=${MAVEN_VERSION:-3.9.16}
    local cv=${COMPOSER_VERSION:-2.11.4}

    # 每组格式：组件名|URL|说明
    local -a items=()
    # Nginx：直接展开配置里的镜像模板 + 官方，不用 mirror_raw_candidates
    # （那个函数依赖 mirror_init 的内部状态，自检命令应当能在任何档位下跑）
    local u _ngfile="nginx-${ngv}.tar.gz"
    for u in ${MIRROR_NGINX_URLS:-}; do
        [[ -n $u ]] || continue
        items+=("Nginx|${u//%FILE%/$_ngfile}|镜像")
    done
    items+=("Nginx|${NGINX_DOWNLOAD_BASE:-https://nginx.org/download}/${_ngfile}|官方")

    items+=("Composer|https://getcomposer.org/download/${cv}/composer.phar|官方")
    items+=("Composer|https://mirrors.aliyun.com/composer/composer.phar|阿里云（仅最新版）")
    items+=("Composer|https://mirrors.cloud.tencent.com/composer/composer.phar|腾讯云（仅最新版）")

    # 架构名各组件不同：Node 用 arm64/x64，JDK 用 aarch64/x64。
    # 必须调 rt_arch，不能自己映射——之前我在这里把 JDK 也映射成 arm64，
    # 于是清华的 .../21/jdk/arm64/linux/ 必然 404（真实目录是 aarch64），
    # 报告里显示「清华不可达」，而实际下载路径是对的。
    local na_node na_jdk
    if declare -F rt_arch >/dev/null 2>&1; then
        na_node=$(rt_arch node 2>/dev/null || printf '%s' "$arch")
        na_jdk=$(rt_arch jdk 2>/dev/null || printf '%s' "$arch")
    else
        case $arch in
            x86_64|amd64) na_node=x64;  na_jdk=x64 ;;
            aarch64|arm64) na_node=arm64; na_jdk=aarch64 ;;
            *) na_node=$arch; na_jdk=$arch ;;
        esac
    fi
    local na=$na_node
    items+=("Node.js|https://npmmirror.com/mirrors/node/v${ndv}/node-v${ndv}-linux-${na}.tar.gz|npmmirror")
    items+=("Node.js|https://mirrors.huaweicloud.com/nodejs/v${ndv}/node-v${ndv}-linux-${na}.tar.gz|华为云")

    items+=("Maven|https://mirrors.tuna.tsinghua.edu.cn/apache/maven/maven-3/${mav}/binaries/apache-maven-${mav}-bin.tar.gz|清华")
    items+=("Maven|https://archive.apache.org/dist/maven/maven-3/${mav}/binaries/apache-maven-${mav}-bin.tar.gz|Apache")

    items+=("JDK|https://mirrors.tuna.tsinghua.edu.cn/Adoptium/${jdv}/jdk/${na_jdk}/linux/|清华（目录，需解析文件名）")
    items+=("JDK|https://mirrors.huaweicloud.com/adoptium/${jdv}/jdk/${na_jdk}/linux/|华为云（目录，需解析文件名）")

    items+=("acme.sh|https://get.acme.sh|官方")
    items+=("acme.sh|https://mirrors.huaweicloud.com/acme.sh/master.zip|华为云")

    local line name url note code ok_n=0 bad_n=0
    local -a bad_list=()
    local last_name=''
    for line in "${items[@]}"; do
        IFS='|' read -r name url note <<<"$line"
        [[ -n $url ]] || continue
        code=$(curl -sS -o /dev/null -w '%{http_code}' -I -L \
               --connect-timeout "$tmo" --max-time $(( tmo * 3 )) "$url" 2>/dev/null) || code='000'
        if [[ $code == 200 || $code == 301 || $code == 302 || $code == 403 ]]; then
            # 403 也算可达（目录列表常被禁），至少说明能连上
            ok_n=$((ok_n + 1))
            [[ $name != "$last_name" ]] && { printf '  %-10s\n' "$name"; last_name=$name; }
            # 成功用绿色标签，URL 保持默认色（可复制，不该被颜色干扰）
            printf '    %s %-3s %-14s %s\n' \
                "$(og_colorize ok '[ OK ]')" "$code" "$note" "${url#https://}"
        else
            bad_n=$((bad_n + 1))
            bad_list+=("$name|$url|$code")
            [[ $name != "$last_name" ]] && { printf '  %-10s\n' "$name"; last_name=$name; }
            # 失败整行标红：这是报告里最需要一眼看到的信息
            printf '    %s %-3s %-14s %s\n' \
                "$(og_colorize err '[FAIL]')" "$code" "$note" "${url#https://}"
        fi
    done

    if (( bad_n == 0 )); then
        printf '\n  小结：%s\n' "$(og_colorize ok "${ok_n} 个可达，0 个不可达")"
    else
        printf '\n  小结：%s 个可达，%s 个不可达\n' \
            "$(og_colorize ok "$ok_n")" "$(og_colorize err "$bad_n")"
    fi
    if (( bad_n == 0 )); then
        printf '  ✓ 全部可达，安装时不会有下载卡顿\n\n'
        return 0
    fi

    # 全部不可达 → 基本可以断定是断网 / DNS 故障，而不是某个源挂了。
    # 这种时候给「换镜像」「自建源」之类的建议是误导，用户要先解决网络。
    if (( ok_n == 0 )); then
        printf '\n  %s 所有源都不可达：本机很可能没有外网，或 DNS 解析失败。\n' \
            "$(og_colorize warn '⚠')"
        printf '    这不是镜像问题，换档位也不会变好。逐项确认：\n'
        local _dns='' _ip='' _gw=''
        _dns=$(getent hosts mirrors.aliyun.com 2>/dev/null | head -1 || printf '')
        if [[ -z $_dns ]]; then
            printf '      [X] DNS 解析失败（getent hosts mirrors.aliyun.com 无结果）\n'
            printf '          检查 /etc/resolv.conf，或试试 ping 223.5.5.5 这类纯 IP\n'
        else
            printf '      [OK] DNS 可解析：%s\n' "$_dns"
        fi
        if declare -F _ws_http_size >/dev/null 2>&1; then
            _ip=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 6 \
                  https://mirrors.aliyun.com 2>/dev/null) || _ip='000'
        fi
        if [[ ${_ip:-000} == 000 ]]; then
            printf '      [X] 无法连接 mirrors.aliyun.com（出站被拦 / 代理未配置）\n'
            printf '          若在代理后面：export https_proxy=http://host:port 后重跑\n'
        else
            printf '      [OK] mirrors.aliyun.com 可达（HTTP %s）→ 是个别源的问题，不是断网\n' "$_ip"
        fi
        printf '\n    离线安装：把所需压缩包放进 %s 后重跑，脚本会直接使用缓存。\n\n' \
            "${SRC_CACHE_DIR:-/var/cache/oneghost/src}"
        return 0
    fi

    # 按组件汇总：只要该组件**还有**可用源就不用慌
    printf '\n  按组件看（任一源可达即可）：\n'
    local comp
    for comp in Nginx Composer Node.js Maven JDK acme.sh; do
        local total=0 good=0
        for line in "${items[@]}"; do
            [[ ${line%%|*} == "$comp" ]] || continue
            total=$((total + 1))
        done
        for line in "${items[@]}"; do
            [[ ${line%%|*} == "$comp" ]] || continue
            u=${line#*|}; u=${u%%|*}
            local c2
            c2=$(curl -sS -o /dev/null -w '%{http_code}' -I -L \
                 --connect-timeout "$tmo" --max-time $(( tmo * 3 )) "$u" 2>/dev/null) || c2='000'
            [[ $c2 == 200 || $c2 == 301 || $c2 == 302 || $c2 == 403 ]] && good=$((good + 1))
        done
        if (( good > 0 )); then
            printf '    %-10s %s %d/%d 可用 → 正常\n' "$comp" \
                "$(og_colorize ok '✓')" "$good" "$total"
        else
            printf '    %-10s %s 0/%d 可用 → 该组件将安装失败\n' "$comp" \
                "$(og_colorize err '✗')" "$total"
        fi
    done
    printf '\n  处理建议：\n'
    printf '    - 先确认本机能否访问外网：curl -I https://mirrors.aliyun.com\n'
    printf '    - 换镜像档位再测：bash oneghost mirror --mirror cn --source-check\n'
    printf '    - 某个源长期不通时，可用 --config 指定自建镜像\n\n'
    return 0
}

mirror_check() {
    printf '\n===== 镜像候选探测（只读，不改任何配置）=====\n'
    printf '  当前档位: %s  探活超时: %ss\n' "$MIRROR_PROFILE" "$MIRROR_PROBE_TIMEOUT"
    # 占位符必须补全并与 el 映射一致：
    #  - mysql_yum 探针用 %OS_MAJOR%（mirrors.conf），缺了会渲染成空 → 探测 URL
    #    少一段，RHEL 系上整行「不可达」；
    #  - %MAJOR% / remi 的 %PATH% 必须走 os_el_major：openEuler 24 裸拼成
    #    remi-release-24.rpm / el/24/，同样是必然不可达的假阴性。
    local _el
    _el=$(os_el_major "${OS_MAJOR:-9}" 2>/dev/null) || _el=${OS_MAJOR:-9}
    local sample_kv=(
        "FILE=nginx-${NGINX_VERSION_DEFAULT:-1.30.9}.tar.gz"
        "CODENAME=${OS_CODENAME:-bookworm}"
        "OS=${OS_ID:-debian}"
        "OS_MAJOR=${OS_MAJOR:-12}"
        "MAJOR=${_el}"
        "PATH=enterprise/remi-release-${_el}.rpm"
        "ARCH=$(uname -m 2>/dev/null || printf 'x86_64')"
        "VER=8.4"
    )
    local key probe_tpl u purl state t bps official
    local seen_official=0
    for key in $MIRROR_KEYS; do
        seen_official=0
        mirror_key_applies "$key" || continue
        probe_tpl=${MIRROR_PROBE[$key]:-}
        official=$(mirror_tpl "${MIRROR_OFFICIAL[$key]:-}" "${sample_kv[@]}")
        while IFS= read -r u; do
            [[ -n $u ]] || continue
            # 有的候选列表把官方地址也写进去了（如 remi_base），mirror_raw_candidates
            # 还会再追加一次官方兜底：同一地址只列一次，否则报表里会出现两遍官方源。
            if [[ -n $official && $u == "$official" ]] && (( seen_official )); then continue; fi
            if [[ -n $official && $u == "$official" ]]; then seen_official=1; fi
            purl=$u
            if [[ -n $probe_tpl ]]; then
                purl="${u%/}/$(mirror_tpl "$probe_tpl" "${sample_kv[@]}")"
            fi
            t=''
            if mirror_probe_url "$purl"; then
                state='可达'
                # 探针是真实文件时才测速：比「能否连上」更能反映下载体验
                if [[ -n $probe_tpl ]]; then t=$(mirror_time_limited "$purl") || t=''; fi
            else
                state='不可达'
            fi
            if [[ -n $t ]]; then
                bps=$(mirror_speed_bps "$t")
                printf '  %-14s %-7s %7s %s\n' "$key" "$state" \
                    "$(awk -v s="$bps" 'BEGIN{printf "%.0fKB/s", s/1024}')" "$u"
            else
                printf '  %-14s %-7s %7s %s\n' "$key" "$state" '-' "$u"
            fi
        done < <(mirror_raw_candidates "$key" "${sample_kv[@]}")
    done
    printf '\n  说明：不可达的候选会被自动跳过，最后一个官方地址是必然兜底；\n'
    printf '        「实测速度」为取前 %dKB 的实测值，择优时按它从快到慢排序。\n' \
        "$(( MIRROR_SPEED_WINDOW / 1024 ))"
    printf '  启用：sudo bash oneghost --mirror cn install --all\n\n'
}
