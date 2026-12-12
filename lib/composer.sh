#!/usr/bin/env bash
# ===========================================================================
# Composer（PHP 依赖管理器）：单文件 phar 的固定版本安装 / 状态 / 卸载
# ---------------------------------------------------------------------------
# 设计要点：
#  1) 作为可选组件接入注册表，依赖 PHP CLI；PHP 由安装循环先装好（php 注册在前）；
#  2) 版本与 SHA256 都写死在 config/versions.conf：哈希不符立即中止，绝不安装；
#  3) 安装到 ${COMPOSER_BIN}（默认 /usr/local/bin/composer），先写临时文件 →
#     自检 `--version` → 原子替换，失败不破坏已有版本；
#  4) 幂等：已装且哈希吻合直接跳过；用户自装的同版本文件保留，不接管；
#  5) 不自动 self-update；升级走 `upgrade --with composer`（显式修改新版本 +
#     对应 SHA256 后重跑），跨大版本不会被隐式升级；
#  6) 卸载只删本脚本托管的单文件（state/composer-bin + 记录哈希双校验）。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] lib/composer.sh 只能在 bash 下加载，请用 bash 执行主入口。' >&2
    exit 1
fi

# config/versions.conf 正常加载时会覆盖这里；单测 / 文档场景也能独立加载。
: "${COMPOSER_VERSION:=2.11.4}"
: "${COMPOSER_VERSION_CHOICES:=2.11.4 2.11.3}"
: "${COMPOSER_SHA256:=564e8ef1c09f08d3e3244b652e61379ee5153a8ea014debce0490ac9f81ec8de}"
: "${COMPOSER_DOWNLOAD_BASE:=https://getcomposer.org/download}"
: "${COMPOSER_BIN:=/usr/local/bin/composer}"
: "${COMPOSER_CACHE_SUBDIR:=composer}"

# ---------------------------------------------------------------------------
# 小工具：公共库缺失时优雅降级（测试可只 source 本文件）
# ---------------------------------------------------------------------------
_composer_info() {
    if declare -F log_info >/dev/null 2>&1; then log_info "$*"
    else printf '[ OK ] %s\n' "$*" >&2; fi
    return 0
}
_composer_warn() {
    if declare -F log_warn >/dev/null 2>&1; then log_warn "$*"
    else printf '[WARN] %s\n' "$*" >&2; fi
    return 0
}
_composer_die() {
    if declare -F die >/dev/null 2>&1; then
        die "$*"
        return 1
    fi
    printf '[FAIL] %s\n' "$*" >&2
    return 1
}
_composer_step() {
    declare -F progress_step >/dev/null 2>&1 || return 0
    progress_step "$*" || true
    return 0
}
_composer_state_set() {
    declare -F state_set >/dev/null 2>&1 || return 0
    state_set "$1" "$2"
}
_composer_state_get() {
    declare -F state_get >/dev/null 2>&1 || return 0
    state_get "$1"
}
_composer_bin() { printf '%s' "${COMPOSER_BIN:-/usr/local/bin/composer}"; }

_composer_cache_dir() {
    if [[ -n ${COMPOSER_CACHE_DIR:-} ]]; then
        printf '%s' "$COMPOSER_CACHE_DIR"
        return 0
    fi
    printf '%s/%s' "${SRC_CACHE_DIR:-/var/cache/oneghost/src}" "${COMPOSER_CACHE_SUBDIR:-composer}"
}

_composer_cache_file() {
    printf '%s/composer-%s.phar' "$(_composer_cache_dir)" "${1:-}"
}

_composer_url() {
    printf '%s/%s/composer.phar' "${COMPOSER_DOWNLOAD_BASE%/}" "${1:-}"
}

_composer_sha256() {
    local f=${1:-}
    [[ -f $f ]] || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -- "$f" 2>/dev/null | awk '{print $1}'
        return 0
    fi
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 -- "$f" 2>/dev/null | awk '{print $1}'
        return 0
    fi
    return 1
}

# PHP CLI 是硬依赖；单独成函数便于离线测试模拟「PHP 缺失」。
_composer_php_available() {
    command -v php >/dev/null 2>&1
}

# 固定哈希：默认 COMPOSER_SHA256 对应 COMPOSER_VERSION；
# 允许用 COMPOSER_SHA256_<版本>（点换成下划线）显式追加其它版本的哈希。
_composer_expected_sha() {
    local ver=${1:-} var=''
    [[ -n $ver ]] || return 1
    var="COMPOSER_SHA256_$(printf '%s' "$ver" | tr '.' '_')"
    if [[ -v $var && -n ${!var} ]]; then
        printf '%s' "${!var}"
        return 0
    fi
    if [[ $ver == "${COMPOSER_VERSION:-}" && -n ${COMPOSER_SHA256:-} ]]; then
        printf '%s' "$COMPOSER_SHA256"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# 查询：已安装版本 / 归属
# ---------------------------------------------------------------------------
composer_present() {
    local bin
    bin=$(_composer_bin)
    [[ -f $bin ]]
}

composer_installed_version() {
    local bin=${1:-} out=''
    [[ -n $bin ]] || bin=$(_composer_bin)
    [[ -f $bin && -x $bin ]] || return 1
    local -a _to=()
    command -v timeout >/dev/null 2>&1 && _to=(timeout 15)
    out=$("${_to[@]}" "$bin" --version --no-ansi 2>/dev/null </dev/null | head -n1) || return 1
    printf '%s' "$out" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1
}

# 归属判定：state 记录路径一致，且「当前哈希 == 记录哈希」或「当前版本 == 记录版本」。
# 用户手工替换 / self-update 到别的版本后，不再视为脚本托管，卸载时保留。
composer_managed() {
    local bin rec_bin rec_sha rec_ver cur_sha cur_ver
    bin=$(_composer_bin)
    [[ -f $bin ]] || return 1
    rec_bin=$(_composer_state_get composer-bin)
    [[ -n $rec_bin && $rec_bin == "$bin" ]] || return 1
    rec_sha=$(_composer_state_get composer-sha256)
    if [[ -n $rec_sha ]]; then
        cur_sha=$(_composer_sha256 "$bin" 2>/dev/null || printf '')
        [[ -n $cur_sha && $cur_sha == "$rec_sha" ]] && return 0
    fi
    rec_ver=$(_composer_state_get composer-version)
    [[ -n $rec_ver ]] || return 1
    cur_ver=$(composer_installed_version "$bin" 2>/dev/null || printf '')
    [[ -n $cur_ver && $cur_ver == "$rec_ver" ]]
}

composer_status_line() {
    local bin ver
    bin=$(_composer_bin)
    if [[ ! -e $bin ]]; then
        printf '未安装'
        return 0
    fi
    ver=$(composer_installed_version "$bin" 2>/dev/null || printf '')
    if composer_managed; then
        printf 'Composer %s  %s' "${ver:-已安装（版本探测失败）}" "$bin"
    else
        printf 'Composer %s  %s（非本脚本托管）' "${ver:-已安装（版本探测失败）}" "$bin"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 下载与校验
# ---------------------------------------------------------------------------
_composer_fetch() {
    local url=${1:-} dest=${2:-} rc=0
    [[ -n $url && -n $dest ]] || return 1
    mkdir -p -- "$(dirname "$dest")" 2>/dev/null || return 1
    rm -f -- "$dest.part" 2>/dev/null || true
    # 超时策略：原来 --max-time 600 + --retry 2，最坏情况要卡 30 分钟。
    # 实测 Debian arm64 + 国内网络访问 getcomposer.org：20:10:10 开始下载，
    # 20:44:09 才结束——整整 34 分钟，全程无输出，用户以为卡死按了回车。
    # Composer 的 phar 只有约 3MB，正常情况 10 秒内就该完成。
    # 改为：连接 10s、整体 45s、重试 0 次（单源最多约 45 秒），
    # 并把「慢」如实报出来，而不是静默等待。
    local _max=${COMPOSER_FETCH_MAX_TIME:-45}
    [[ $_max =~ ^[0-9]+$ ]] || _max=45
    local _retry=${COMPOSER_FETCH_RETRY:-0}
    [[ $_retry =~ ^[0-9]+$ ]] || _retry=0
    local _t0=$SECONDS
    if declare -F _ws_run_capture >/dev/null 2>&1; then
        _ws_run_capture curl -fsSL -L --retry "$_retry" --retry-delay 2 \
            --connect-timeout 10 --max-time "$_max" -o "$dest.part" "$url" || rc=$?
    else
        curl -fsSL -L --retry "$_retry" --retry-delay 2 \
            --connect-timeout 10 --max-time "$_max" -o "$dest.part" "$url" || rc=$?
    fi
    local _dt=$(( SECONDS - _t0 ))
    if (( _dt >= 30 )); then
        _composer_warn "下载耗时 ${_dt}s：$url（国内网络建议配置 COMPOSER_DOWNLOAD_BASE 指向可达镜像）"
    fi
    if (( rc != 0 )) || [[ ! -s $dest.part ]]; then
        rm -f -- "$dest.part" 2>/dev/null || true
        return 1
    fi
    mv -f -- "$dest.part" "$dest" || {
        rm -f -- "$dest.part" 2>/dev/null || true
        return 1
    }
    return 0
}

# 返回缓存文件路径（stdout）；失败返回 1（调用方负责 die 文案）。
_composer_prepare_cache() {
    local ver=${1:-} sha='' file='' got='' url=''
    sha=$(_composer_expected_sha "$ver") || return 1
    if [[ ! $sha =~ ^[0-9a-fA-F]{64}$ ]]; then
        _composer_warn "COMPOSER_SHA256 格式无效（需要 64 位十六进制）：$sha"
        return 1
    fi
    file=$(_composer_cache_file "$ver")
    if [[ -f $file ]]; then
        got=$(_composer_sha256 "$file" 2>/dev/null || printf '')
        if [[ -n $got && $got == "$sha" ]]; then
            printf '%s' "$file"
            return 0
        fi
        _composer_warn "Composer 缓存哈希不符，删除后重新下载：$file"
        rm -f -- "$file" 2>/dev/null || true
    fi
    # 候选源顺序：国内网络先把公共镜像放前面，官方源最后兜底。
    # 实测国内访问 getcomposer.org 会先等 4 分钟超时；镜像 3MB 通常秒级。
    # 每个候选都必须通过 SHA256 校验才算成功——镜像站若同步了别的版本，
    # 哈希不符会被拒，不会把错版本装上。所以「多试一个源」是安全的。
    local -a _srcs=()
    local _official _custom=0
    _official=$(_composer_url "$ver")
    [[ ${COMPOSER_DOWNLOAD_BASE:-} == "https://getcomposer.org/download" ]] || _custom=1
    if [[ ${MIRROR_PROFILE:-off} != off && $_custom -eq 0 ]]; then
        _srcs+=("https://mirrors.cloud.tencent.com/composer/composer.phar")
        _srcs+=("https://mirrors.aliyun.com/composer/composer.phar")
        _srcs+=("$_official")
    else
        _srcs+=("$_official")
        if [[ ${MIRROR_PROFILE:-off} != off ]]; then
            _srcs+=("https://mirrors.cloud.tencent.com/composer/composer.phar")
            _srcs+=("https://mirrors.aliyun.com/composer/composer.phar")
        fi
    fi
    local _u _ok=0 _tried=0
    for _u in "${_srcs[@]}"; do
        _tried=$((_tried + 1))
        _composer_info "下载 Composer ${ver}：$_u"
        if _composer_fetch "$_u" "$file"; then
            got=$(_composer_sha256 "$file" 2>/dev/null || printf '')
            if [[ $got == "$sha" ]]; then
                _ok=1
                local _sz
                _sz=$(wc -c <"$file" 2>/dev/null | tr -d ' ')
                [[ $_sz =~ ^[0-9]+$ ]] && \
                    _composer_info "已下载：$file（$(ws_human_bytes "$_sz" 2>/dev/null || printf '%s B' "$_sz")）"
                break
            fi
            _composer_warn "来源哈希不符，换下一个：$_u"
            _composer_info "  期望 ${sha:0:16}…  实际 ${got:0:16}…"
            rm -f -- "$file" 2>/dev/null || true
        else
            _composer_warn "下载失败，换下一个来源：$_u"
        fi
    done
    if (( !_ok )); then
        _composer_die "下载 Composer ${ver} 失败（已尝试 ${_tried} 个来源；检查网络 / COMPOSER_DOWNLOAD_BASE）"
        return 1
    fi
    got=$(_composer_sha256 "$file" 2>/dev/null || printf '')
    if [[ -z $got ]]; then
        rm -f -- "$file" 2>/dev/null || true
        _composer_die '本机缺少 sha256sum / shasum，无法校验 Composer 下载文件'
        return 1
    fi
    if [[ $got != "$sha" ]]; then
        rm -f -- "$file" 2>/dev/null || true
        _composer_die "Composer ${ver} SHA256 校验失败（期望 $sha，实际 $got），已删除下载文件"
        return 1
    fi
    printf '%s' "$file"
    return 0
}

# 在替换目标文件之前自检：必须能执行且版本号吻合。
_composer_verify_file() {
    local file=${1:-} ver=${2:-} out=''
    [[ -f $file ]] || return 1
    chmod 0755 "$file" 2>/dev/null || return 1
    # 只取 stdout：以 root 运行时 Composer 会先往 stderr 打
    # 「Do not run Composer as root/super user!」，用 2>&1 | head -n1 会把这句
    # 警告当成版本输出，导致自检必然失败（实测 Debian 13 root 下装不上）。
    # 版本信息本身走 stdout，不受影响。
    local -a _to=()
    command -v timeout >/dev/null 2>&1 && _to=(timeout 20)
    out=$("${_to[@]}" "$file" --version --no-ansi 2>/dev/null </dev/null | head -n1) || out=''
    # 兜底：万一版本只在合并输出里，再整体匹配一次（不取首行）
    if [[ $out != *"$ver"* ]]; then
        local all; all=$("${_to[@]}" "$file" --version --no-ansi 2>&1 </dev/null || true)
        [[ $all == *"$ver"* ]] && out=$all
    fi
    if [[ $out != *"$ver"* ]]; then
        _composer_warn "Composer 自检失败：期望版本 $ver，实际输出：${out:-（无输出）}"
        return 1
    fi
    return 0
}

_composer_record() {
    local ver=${1:-} sha=${2:-} bin=${3:-}
    _composer_state_set composer-bin "$bin"
    _composer_state_set composer-version "$ver"
    _composer_state_set composer-sha256 "$sha"
}

# ---------------------------------------------------------------------------
# 安装（component_install_one 以 composer_install <id> <ver> 调用）
# ---------------------------------------------------------------------------
composer_install() {
    local id=${1:-composer} ver=${2:-} bin='' cache='' sha='' cur='' tmp='' bak=''
    ver=${ver:-$COMPOSER_VERSION}
    _composer_step "Composer ${ver}"

    if [[ -z $ver ]]; then
        _composer_die 'Composer 安装缺少版本（COMPOSER_VERSION / --composer-version）'
        return 1
    fi
    if ! _composer_php_available; then
        _composer_die 'Composer 需要 PHP CLI：请把 php 加入 --with（或先安装 PHP），再重跑'
        return 1
    fi
    sha=$(_composer_expected_sha "$ver") || {
        _composer_die "没有 Composer ${ver} 的固定 SHA256：请在 versions.conf 配置 COMPOSER_SHA256（或 COMPOSER_SHA256_$(printf '%s' "$ver" | tr '.' '_')）"
        return 1
    }
    bin=$(_composer_bin)
    cache=$(_composer_cache_file "$ver")

    if [[ -f $bin ]]; then
        cur=$(composer_installed_version "$bin" 2>/dev/null || printf '')
        if composer_managed; then
            if [[ $cur == "$ver" ]]; then
                local cur_sha
                cur_sha=$(_composer_sha256 "$bin" 2>/dev/null || printf '')
                if [[ $cur_sha == "$sha" ]]; then
                    _composer_info "Composer ${ver} 已安装（脚本托管），跳过下载"
                    _composer_record "$ver" "$sha" "$bin"
                    return 0
                fi
            fi
        elif [[ $cur == "$ver" ]]; then
            _composer_info "Composer ${ver} 已存在且非本脚本托管：保留现有文件，不接管（卸载也不会删除）"
            return 0
        elif [[ ${FORCE:-0} -ne 1 ]]; then
            _composer_die "已存在且不由本脚本托管：$bin（版本 ${cur:-未知}）；确认覆盖请加 --force（会先备份）或手工移除"
            return 1
        else
            bak="${bin}.oneghost.bak.$(date +%Y%m%d%H%M%S)"
            if ! cp -p -- "$bin" "$bak" 2>/dev/null; then
                _composer_die "无法备份现有 Composer：$bin"
                return 1
            fi
            _composer_warn "已备份现有 Composer：$bak"
        fi
    fi

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        _composer_info "[dry-run] 将下载 Composer ${ver}（SHA256 ${sha:0:12}…）并安装到 $bin"
        _composer_info "[dry-run] 安装前执行 $bin --version 自检，失败不替换"
        return 0
    fi

    if ! cache=$(_composer_prepare_cache "$ver"); then
        return 1
    fi
    mkdir -p -- "$(dirname "$bin")" 2>/dev/null || {
        _composer_die "无法创建目录：$(dirname "$bin")"
        return 1
    }
    tmp=$(mktemp "${bin%/*}/.composer.XXXXXX" 2>/dev/null) || {
        _composer_die "无法在 ${bin%/*} 创建临时文件"
        return 1
    }
    if ! cp -- "$cache" "$tmp" 2>/dev/null; then
        rm -f -- "$tmp" 2>/dev/null || true
        _composer_die "复制 Composer 到临时文件失败：$tmp"
        return 1
    fi
    if ! _composer_verify_file "$tmp" "$ver"; then
        rm -f -- "$tmp" 2>/dev/null || true
        _composer_die "Composer ${ver} 自检失败：未替换 $bin"
        return 1
    fi
    if ! mv -f -- "$tmp" "$bin" 2>/dev/null; then
        rm -f -- "$tmp" 2>/dev/null || true
        _composer_die "安装 Composer 失败：无法写入 $bin"
        return 1
    fi
    _composer_record "$ver" "$sha" "$bin"
    _composer_info "Composer ${ver} 安装完成：$bin"
    return 0
}

# ---------------------------------------------------------------------------
# 卸载 / 状态汇总
# ---------------------------------------------------------------------------
# 卸载模块用：逐行 "file|路径|描述"；只登记脚本托管且哈希/版本仍吻合的文件。
composer_uninstall_items() {
    local bin
    bin=$(_composer_bin)
    [[ -f $bin ]] || return 0
    composer_managed || return 0
    printf 'file|%s|Composer（脚本托管，单文件）\n' "$bin"
    return 0
}

composer_state_keys() {
    local d='' f=''
    d="${STATE_DIR:-}/state"
    [[ -n ${STATE_DIR:-} && -d $d ]] || return 0
    for f in "$d"/composer-*; do
        [[ -f $f ]] || continue
        printf '%s\n' "${f##*/}"
    done
    return 0
}

# ---------------------------------------------------------------------------
# 注册 / 帮助
# ---------------------------------------------------------------------------
composer_register_components() {
    if ! declare -F component_register >/dev/null 2>&1; then
        _composer_warn '组件注册表（lib/components.sh）未加载：跳过 Composer 注册'
        return 1
    fi
    component_register composer 'Composer' runtime \
        composer_version COMPOSER_VERSION_CHOICES COMPOSER_VERSION composer_install 1 php
    return 0
}
composer_report_lines() {
    local bin ver
    composer_present || return 0
    bin=$(_composer_bin)
    ver=$(composer_installed_version "$bin" 2>/dev/null || printf '')
    printf 'Composer %s（%s）\n' "${ver:-版本未知}" "$(composer_managed && printf '本次已就绪' || printf '本机已有、未改动')"
    printf '  可执行 %s\n' "$bin"
    return 0
}
