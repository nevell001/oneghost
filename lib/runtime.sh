#!/usr/bin/env bash
# ===========================================================================
# 运行时安装器：Node.js / JDK / Maven
# ---------------------------------------------------------------------------
# 设计要点：
#  1) 全部装在 ${RUNTIME_PREFIX}/<id>/<版本>，再用 current 软链切换；升级 = 先解压
#     到临时目录 → 写版本标记 → 替换目标目录 → 切 current，失败时旧版本仍在；
#  2) 不依赖发行版包管理器：官方 tarball 静态安装，离线/无 root 环境也能测；
#  3) 下载先写 .part 再 mv，成功才校验；校验失败删除缓存包并中止，避免坏包复用；
#  4) profile.d 只写一个由脚本托管的环境脚本（首行含 MANAGED_MARKER），
#     不碰 /etc/environment、不改用户 .bashrc；
#  5) 所有诊断写 stderr，stdout 只留给函数返回值（版本号 / URL / 路径）；
#  6) 幂等：同版本已装直接跳过；重复执行不会重复下载、不会改坏已有链接。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] lib/runtime.sh 只能在 bash 下加载，请用 bash 执行主入口。' >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# 默认值：config/runtimes.conf 正常加载时会覆盖这里；这里保证「只 source 本文件」
# 的测试 / 文档场景也能跑，且顶层不产生输出、不创建任何文件。
# ---------------------------------------------------------------------------
: "${RUNTIME_PREFIX:=/usr/local}"
: "${RUNTIME_PROFILE_DIR:=/etc/profile.d}"
: "${RUNTIME_CACHE_SUBDIR:=runtimes}"
: "${RUNTIME_LINK_BIN:=yes}"
: "${RUNTIME_LINK_DIR:=/usr/local/bin}"
: "${RUNTIME_BIN_LINKS_NODE:=node npm npx}"
: "${RUNTIME_BIN_LINKS_JDK:=java javac}"
: "${RUNTIME_BIN_LINKS_MAVEN:=mvn}"

: "${NODE_VERSION_CHOICES:=26 24 22}"
: "${NODE_VERSION_DEFAULT:=24}"
: "${NODE_DOWNLOAD_BASES:=https://nodejs.org/dist}"
: "${NODE_MIRROR_BASES:=https://npmmirror.com/mirrors/node https://repo.huaweicloud.com/nodejs https://mirrors.tuna.tsinghua.edu.cn/nodejs-release}"
: "${NODE_URL_TEMPLATE:=v%VER%/node-v%VER%-linux-%ARCH%.tar.gz}"
: "${NODE_VERIFY_CHECKSUM:=yes}"

: "${JDK_VERSION_CHOICES:=25 21 17}"
: "${JDK_VERSION_DEFAULT:=21}"
: "${JDK_DOWNLOAD_BASES:=https://api.adoptium.net/v3/binary}"
: "${JDK_MIRROR_BASES:=https://mirrors.tuna.tsinghua.edu.cn/Adoptium}"
: "${JDK_MIRROR_URL_TEMPLATE:=%VER%/jdk/%ARCH%/linux/%FILE%}"
: "${JDK_URL_TEMPLATE:=latest/%VER%/ga/linux/%ARCH%/jdk/hotspot/normal/eclipse}"
: "${JDK_VERIFY_CHECKSUM:=no}"
: "${JDK_ASSETS_BASE:=https://api.adoptium.net/v3/assets}"
: "${RUNTIME_VERIFY_STRICT:=yes}"
: "${RUNTIME_PATCH_POLICY:=latest}"

: "${MAVEN_VERSION_CHOICES:=3.10.3 3.10.2 3.10.1 3.10.0 3.9.16 3.9.11 3.9.10 3.9.9}"
: "${MAVEN_VERSION_DEFAULT:=3.9.16}"
: "${MAVEN_DOWNLOAD_BASES:=https://archive.apache.org/dist}"
: "${MAVEN_MIRROR_BASES:=https://mirrors.tuna.tsinghua.edu.cn/apache https://repo.huaweicloud.com/apache https://mirrors.aliyun.com/apache}"
: "${MAVEN_URL_TEMPLATE:=maven/maven-3/%VER%/binaries/apache-maven-%VER%-bin.tar.gz}"
: "${MAVEN_VERIFY_CHECKSUM:=yes}"

# ---------------------------------------------------------------------------
# 内部小工具（公共库加载顺序由主入口保证；这里仍做存在性判断以便单测）
# ---------------------------------------------------------------------------
_rt_label() {
    local id=${1:-} l=''
    case $id in
        node)  l='Node.js' ;;
        jdk)   l='JDK' ;;
        maven) l='Maven' ;;
    esac
    if declare -F component_label >/dev/null 2>&1; then
        l=$(component_label "$id")
    fi
    printf '%s' "${l:-$id}"
}
_rt_env_var() {
    case ${1:-} in
        node)  printf 'NODE_HOME' ;;
        jdk)   printf 'JAVA_HOME' ;;
        maven) printf 'MAVEN_HOME' ;;
        *)     printf '' ;;
    esac
}
_rt_links_var() {
    case ${1:-} in
        node)  printf 'RUNTIME_BIN_LINKS_NODE' ;;
        jdk)   printf 'RUNTIME_BIN_LINKS_JDK' ;;
        maven) printf 'RUNTIME_BIN_LINKS_MAVEN' ;;
        *)     printf '' ;;
    esac
}
_rt_is_true() {
    local v=${1:-}
    if declare -F is_true >/dev/null 2>&1; then
        is_true "$v"
        return $?
    fi
    case $v in
        1|yes|YES|y|Y|true|TRUE|on|ON) return 0 ;;
        *) return 1 ;;
    esac
}
_rt_die() {
    if declare -F die >/dev/null 2>&1; then
        die "$*"
        return 1
    fi
    printf '[FAIL] %s\n' "$*" >&2
    return 1
}
_rt_log_warn() {
    if declare -F log_warn >/dev/null 2>&1; then log_warn "$*"
    else printf '[WARN] %s\n' "$*" >&2; fi
    return 0
}
_rt_log_debug() { declare -F log_debug >/dev/null 2>&1 && log_debug "$*"; return 0; }

# 机器架构：RT_MACHINE 仅用于离线测试注入（x86_64 / aarch64 / arm64），
# 生产环境留空，实时读 uname -m。
_rt_machine() {
    if [[ -n ${RT_MACHINE:-} ]]; then
        printf '%s' "$RT_MACHINE"
    else
        uname -m 2>/dev/null || printf ''
    fi
}

# ---------------------------------------------------------------------------
# 版本解析
# ---------------------------------------------------------------------------
# Node 的版本清单用的是 LTS 主版本号（26 / 24 / 22），但 nodejs.org/dist 下只有
# v24.x.y 目录，没有 v24。安装前需要把主版本解析成当前最新补丁版本。
# 其它运行时（Adoptium latest/<主要版本>/…、Maven 完整版本）不需要解析。
_rt_normalize_version() {
    local v=${1:-}
    v=${v#v}
    printf '%s' "${v%%[[:space:]]*}"
}

# 解析 Node 主版本 → 最新完整版本；已带完整版本号时原样返回。
# 解析失败返回 1（调用方给出「请联网或显式指定完整版本」的明确提示）。
_rt_resolve_version() {
    local id=${1:-} ver=${2:-} arch='' base='' url='' tmp='' fetched=0 full=''
    [[ $id == node ]] || { printf '%s' "$ver"; return 0; }
    [[ $ver =~ ^[0-9]+$ ]] || { printf '%s' "$ver"; return 0; }
    arch=$(rt_arch node) || arch=''
    [[ -n $arch ]] || { printf '%s' "$ver"; return 0; }
    tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-node-latest.XXXXXX" 2>/dev/null) || {
        _rt_log_warn '无法创建临时文件，无法解析 Node.js 主版本'
        return 1
    }
    while IFS= read -r base; do
        [[ -n $base ]] || continue
        url="${base%/}/latest-v${ver}.x/SHASUMS256.txt"
        if _rt_fetch_text "$url" "$tmp"; then
            fetched=1
            break
        fi
    done < <(_rt_bases_resolve node)
    if (( fetched )); then
        full=$(awk -v arch="$arch" '
            { f = $2; sub(/^\*/, "", f)
              re = "^node-v[0-9]+\\.[0-9]+\\.[0-9]+-linux-" arch "\\.tar\\.gz$"
              if (f ~ re) {
                  sub(/^node-v/, "", f)
                  sub(/-linux-.*$/, "", f)
                  print f
                  exit
              } }' "$tmp" 2>/dev/null)
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    if [[ -n $full ]]; then
        printf '%s' "$full"
        return 0
    fi
    _rt_log_warn "无法解析 Node.js 主版本 ${ver} 的最新补丁版本（SHASUMS 不可达或不含当前架构 $arch）"
    return 1
}

# 判断「已安装版本」是否满足「请求版本」：精确相等，或请求写的是主版本
# （Node 的 24 视为匹配 24.11.0，重跑才不会因为补丁号变化而反复重装）。
_rt_version_matches() {
    local want=${1:-} cur=${2:-}
    [[ -n $want && -n $cur ]] || return 1
    [[ $cur == "$want" ]] && return 0
    [[ $want =~ ^[0-9]+$ ]] || return 1
    [[ ${cur%%.*} == "$want" ]]
}

# ---------------------------------------------------------------------------
# 组件注册
# ---------------------------------------------------------------------------
# 幂等注册 Node.js / JDK / Maven 三个 runtime 组件（注册顺序 node → jdk → maven）。
runtime_register_components() {
    if ! declare -F component_register >/dev/null 2>&1; then
        _rt_log_warn '组件注册表（lib/components.sh）未加载：跳过运行时组件注册'
        return 1
    fi
    component_register node 'Node.js' runtime \
        node_version NODE_VERSION_CHOICES NODE_VERSION_DEFAULT runtime_install
    component_register jdk 'JDK' runtime \
        jdk_version JDK_VERSION_CHOICES JDK_VERSION_DEFAULT runtime_install
    component_register maven 'Maven' runtime \
        maven_version MAVEN_VERSION_CHOICES MAVEN_VERSION_DEFAULT runtime_install 1 jdk
    return 0
}

runtime_ids() {
    printf 'node\njdk\nmaven\n'
    return 0
}

# 主入口选项名（供 --node-version / --jdk-version / --maven-version 解析）
runtime_arg_name() {
    case ${1:-} in
        node)  printf 'node_version' ;;
        jdk)   printf 'jdk_version' ;;
        maven) printf 'maven_version' ;;
        *)     return 1 ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# 安装位置 / 状态探测
# ---------------------------------------------------------------------------
runtime_home() { printf '%s/%s/current' "${RUNTIME_PREFIX%/}" "${1:-}"; }
runtime_bin_dir() { printf '%s/bin' "$(runtime_home "${1:-}")"; }
runtime_configured_profile() {
    printf '%s/oneghost-%s.sh' "${RUNTIME_PROFILE_DIR%/}" "${1:-}"
}

# current 软链存在 = 已安装（-e 会跟随软链，悬空链接视为未安装）
runtime_present() {
    local id=${1:-}
    [[ -n $id ]] || return 1
    [[ -e "${RUNTIME_PREFIX%/}/${id}/current" ]]
}

# 版本探测：优先读安装时写的 .oneghost-version，其次执行 bin 探测。
# 输出不带换行；探测失败输出空（调用方据此判断是否需要安装）。
runtime_detect() {
    local id=${1:-} home='' mark='' out='' ver='' bin=''
    case $id in
        node|jdk|maven) ;;
        *) return 1 ;;
    esac
    home=$(runtime_home "$id")
    mark="$home/.oneghost-version"
    if [[ -f $mark ]]; then
        ver=$(head -n 1 "$mark" 2>/dev/null | tr -d '[:space:]')
        if [[ -n $ver ]]; then
            printf '%s' "$ver"
            return 0
        fi
    fi
    bin="$home/bin"
    case $id in
        node)
            [[ -x "$bin/node" ]] || return 0
            out=$("$bin/node" --version 2>/dev/null) || return 0
            ver=${out#v}
            ver=${ver%%[[:space:]]*} ;;
        jdk)
            [[ -x "$bin/java" ]] || return 0
            out=$("$bin/java" -version 2>&1) || return 0
            ver=$(printf '%s\n' "$out" | sed -n 's/.*version "\([^"]*\)".*/\1/p' | head -n 1) ;;
        maven)
            [[ -x "$bin/mvn" ]] || return 0
            out=$("$bin/mvn" -version 2>/dev/null) || return 0
            ver=$(printf '%s\n' "$out" | sed -n 's/^Apache Maven \([0-9][^[:space:]]*\).*/\1/p' | head -n 1) ;;
    esac
    printf '%s' "${ver:-}"
    return 0
}

# ---------------------------------------------------------------------------
# 下载地址
# ---------------------------------------------------------------------------
# CPU 架构 → 下载包架构名：node 用 x64/arm64，Adoptium 用 x64/aarch64，
# Maven 的 URL 模板不含架构（返回 x64 占位，仅为保持接口统一）。
# 第二个参数仅供测试指定机器架构；生产环境省略。
rt_arch() {
    local id=${1:-} mach=${2:-}
    [[ -n $mach ]] || mach=$(_rt_machine)
    case $id in
        node)
            case $mach in
                x86_64|amd64|x64) printf 'x64' ;;
                aarch64|arm64)    printf 'arm64' ;;
                *) return 1 ;;
            esac ;;
        jdk)
            case $mach in
                x86_64|amd64|x64) printf 'x64' ;;
                aarch64|arm64)    printf 'aarch64' ;;
                *) return 1 ;;
            esac ;;
        maven)
            printf 'x64' ;;
        *)
            return 1 ;;
    esac
    return 0
}

# 是否优先使用国内镜像：--mirror cn / 向导选「国内」后 mirror_init 会把
# MIRROR_PROFILE 定为 cn；auto 未解析时也按优先处理（失败自动回落官方）。
_rt_mirror_preferred() {
    if declare -F mirror_enabled >/dev/null 2>&1; then
        mirror_enabled && return 0
    fi
    case ${MIRROR_PROFILE:-off} in
        cn|china|on|yes|custom) return 0 ;;
    esac
    return 1
}

# 下载候选源：镜像优先则 CN 在前，否则官方在前；两段都保留，失败自动回落。
_rt_bases() {
    local id=${1:-} primary='' mirror=''
    case $id in
        node)  primary=${NODE_DOWNLOAD_BASES:-};  mirror=${NODE_MIRROR_BASES:-} ;;
        jdk)   primary=${JDK_DOWNLOAD_BASES:-};   mirror=${JDK_MIRROR_BASES:-} ;;
        maven) primary=${MAVEN_DOWNLOAD_BASES:-}; mirror=${MAVEN_MIRROR_BASES:-} ;;
        *)     return 1 ;;
    esac
    local first=$primary second=''
    if _rt_mirror_preferred; then first=$mirror; second=$primary; fi
    local b seen=' '
    for b in $first $second; do
        [[ -n $b ]] || continue
        case $seen in *" $b "*) continue ;; esac
        seen+="$b "
        printf '%s\n' "$b"
    done
    return 0
}

# 版本解析顺序：官方在前（能拿到最新补丁号），官方不可达再回落镜像。
_rt_bases_resolve() {
    local id=${1:-} primary='' mirror=''
    case $id in
        node)  primary=${NODE_DOWNLOAD_BASES:-};  mirror=${NODE_MIRROR_BASES:-} ;;
        jdk)   primary=${JDK_DOWNLOAD_BASES:-};   mirror=${JDK_MIRROR_BASES:-} ;;
        maven) primary=${MAVEN_DOWNLOAD_BASES:-}; mirror=${MAVEN_MIRROR_BASES:-} ;;
        *)     return 1 ;;
    esac
    local first=$primary second=''
    if _rt_mirror_preferred; then second=$mirror; fi
    local b seen=' '
    for b in $first $second; do
        [[ -n $b ]] || continue
        case $seen in *" $b "*) continue ;; esac
        seen+="$b "
        printf '%s\n' "$b"
    done
    return 0
}

# 安全基线兜底：把候选补丁版本抬到 config/security.conf 里该分支的最低修复版本。
# 背景：JDK_VERSION_POLICY=branch 取的是 Adoptium latest，而上游 latest 不一定
# 就是安全修复构建（Java4Shell 的修复是 21.0.13.1+2，而不是 21.0.13+9）。
# 只告警不阻止安装，等于把一个已知有漏洞的运行时交给用户。这里在安装前就抬到
# 基线：拿不到基线版本时明确失败，而不是静默装旧版。
# 用法：_rt_jdk_security_floor <分支> <候选版本>；输出应安装的版本（可能等于候选）。
_rt_jdk_security_floor() {
    local branch=${1:-} cand=${2:-} min=''
    [[ -n $branch && -n $cand ]] || { printf '%s' "$cand"; return 0; }
    # 基线变量由 config/security.conf 提供；未加载时视为没有基线数据
    if declare -F jdk_security_min >/dev/null 2>&1; then
        min=$(jdk_security_min "$branch" 2>/dev/null || printf '')
    else
        local key="JDK_SECURITY_MIN_${branch//[^0-9A-Za-z_]/_}"
        declare -p "$key" >/dev/null 2>&1 && min=${!key:-}
    fi
    [[ -n $min ]] || { printf '%s' "$cand"; return 0; }
    # 候选已达标则原样返回。先去掉构建号（+2 / +9），再补到四段比较：
    #   21.0.13.1+2 → 21.0.13.1.0；21.0.13+9 → 21.0.13.0.0
    # 直接拿带 +2 的字符串去匹配正则会失败，从而误判成「低于基线」。
    local c=${cand%%+*} m=${min%%+*} cdots mdots
    if [[ $c =~ ^[0-9]+(\.[0-9]+)*$ ]] && [[ $m =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
        cdots=$(printf '%s' "$c" | tr -cd '.' | wc -c | tr -d ' ')
        while [[ ${cdots:-0} -lt 3 ]]; do c+=".0"; cdots=$((cdots + 1)); done
        mdots=$(printf '%s' "$m" | tr -cd '.' | wc -c | tr -d ' ')
        while [[ ${mdots:-0} -lt 3 ]]; do m+=".0"; mdots=$((mdots + 1)); done
        if [[ $(printf '%s\n%s\n' "$c" "$m" | sort -V | tail -n1) == "$c" ]]; then
            printf '%s' "$cand"
            return 0
        fi
    fi
    log_warn "JDK ${branch} 候选 ${cand} 低于安全基线 ${min}：改为安装基线版本"
    log_warn "  （低于基线的构建存在已公开漏洞；确认无需修复时可用 --set JDK_SECURITY_MIN_${branch}=\"\" 放行）"
    # 返回带构建号的完整名，供后续按 release_name 精确下载（Adoptium 的修复构建
    # 形如 jdk-21.0.13.1+2）。构建号不能用候选的：更新号变了，build 号也随之改变
    # （21.0.13+9 → 21.0.13.1+2），沿用旧 build 号会查到不存在的构建。
    # 这里按 1..9 顺序探测真实存在的构建；都查不到时只返回基线版本号，
    # 由调用方回落到 latest 并在版本不符时明确报错。
    # min 为空时（基线变量没加载 / 被清空）不能探测：URL 会变成 jdk-+1，
    # API 会忽略无效构建名直接返回 latest，导致误判「找到了」。
    [[ -n $min ]] || { printf '%s' "$cand"; return 0; }
    local b found=''
    arch=$(rt_arch jdk 2>/dev/null) || arch=''
    [[ -n $arch ]] || { printf '%s' "$min"; return 0; }
    for b in 1 2 3 4 5 6 7 8 9; do
        # 必须接住返回值判断：只重定向 stdout 会让「失败时打印的错误」也混进来
        found=$(_rt_jdk_asset_name "$branch" "$arch" "${min}+${b}" 2>/dev/null) || found=''
        if [[ -n $found ]]; then
            printf '%s+%s' "$min" "$b"
            return 0
        fi
    done
    printf '%s' "$min"
}

# Adoptium 某 LTS 主版本当前最新补丁版本，如 21.0.13；API 不可达返回空。
_rt_jdk_latest_version() {
    local ver=${1:-} arch='' tmp='' url='' rec='' out=''
    [[ -n $ver ]] || return 1
    arch=$(rt_arch jdk) || return 1
    tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-jdk-latest.XXXXXX" 2>/dev/null) || return 1
    url="${JDK_ASSETS_BASE%/}/latest/${ver}/hotspot?architecture=${arch}&image_type=jdk&os=linux"
    if _rt_fetch_text "$url" "$tmp"; then
        # release_name 才是安装包对应的补丁版本（如 jdk-25.0.5.1+2）；
        # semver 可能只写到 25.0.5，不能用来判断上游是否换了包。
        rec=$(grep -oE '"release_name"[[:space:]]*:[[:space:]]*"[^"]+"' "$tmp" 2>/dev/null | head -n1 || true)
        if [[ -n $rec ]]; then
            out=$(printf '%s' "$rec" | grep -oE 'jdk-[0-9]+(\.[0-9]+)+' | sed 's/^jdk-//' | head -n1 || true)
        fi
        if [[ -z $out ]]; then
            rec=$(grep -oE '"semver"[[:space:]]*:[[:space:]]*"[^"]+"' "$tmp" 2>/dev/null | head -n1 || true)
            out=$(printf '%s' "$rec" | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1 || true)
        fi
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    [[ -n $out ]] || return 1
    printf '%s' "$out"
}

# Adoptium 资产文件名（如 OpenJDK21U-jdk_aarch64_linux_hotspot_21.0.13_9.tar.gz）。
# 国内镜像按「文件名」组织，必须先从官方 API 解析出来。
_rt_jdk_asset_name() {
    local ver=${1:-} arch=${2:-} tmp='' url='' name='' exact=${3:-}
    [[ -n $ver && -n $arch ]] || return 1
    tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-jdk-asset.XXXXXX" 2>/dev/null) || return 1
    # exact=完整构建名（如 21.0.13.1+2）时按 release_name 精确查询：安全基线抬版本后
    # 必须真的下到该构建，不能又回到 latest（latest 不一定是修复版）。
    if [[ -n $exact ]]; then
        url="${JDK_ASSETS_BASE%/}/release_name/eclipse/jdk-${exact//+/%2B}?architecture=${arch}&image_type=jdk&os=linux"
        if _rt_fetch_text "$url" "$tmp"; then
            name=$(grep -oE 'OpenJDK[^"]*\.tar\.gz' "$tmp" 2>/dev/null | head -n1 || true)
        fi
        rm -f -- "$tmp" 2>/dev/null || true
        # 精确查询是「要么命中、要么失败」：这里绝不能回落到 latest，
        # 否则探测构建号时任何编号都会被 latest 的资产“证明存在”，
        # 从而选中一个不存在的构建（线上实测 +1 被误判为有效）。
        [[ -n $name ]] || return 1
        printf '%s' "$name"
        return 0
    fi
    url="${JDK_ASSETS_BASE%/}/latest/${ver}/hotspot?architecture=${arch}&image_type=jdk&os=linux"
    if _rt_fetch_text "$url" "$tmp"; then
        name=$(grep -oE 'OpenJDK[^"]*\.tar\.gz' "$tmp" 2>/dev/null | head -n1 || true)
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    # API 不可达时（例如只开放了镜像站），直接读国内镜像的目录列表挑最新文件。
    if [[ -z $name ]]; then
        local base
        for base in ${JDK_MIRROR_BASES:-}; do
            [[ -n $base ]] || continue
            tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-jdk-list.XXXXXX" 2>/dev/null) || continue
            if _rt_fetch_text "${base%/}/${ver}/jdk/${arch}/linux/" "$tmp"; then
                name=$(grep -oE 'OpenJDK[^"<>]*\.tar\.gz' "$tmp" 2>/dev/null | sort -V | tail -n1 || true)
            fi
            rm -f -- "$tmp" 2>/dev/null || true
            [[ -n $name ]] && break
        done
    fi
    [[ -n $name ]] || return 1
    printf '%s' "$name"
}

# 候选下载 URL：镜像启用时优先国内镜像；JDK 需要先解出资产文件名。
# 最后一个参数 no_network=1 时不发网络请求（dry-run），JDK 只给官方 URL。
_rt_urls_for() {
    local id=${1:-} ver=${2:-} no_network=${3:-0}
    local base url name='' arch=''
    local mirror_pref=0
    _rt_mirror_preferred && mirror_pref=1
    case $id in
        jdk)
            arch=$(rt_arch jdk) || arch=''
            # RT_JDK_EXACT：安全基线抬版本后要下的精确构建（如 21.0.13.1+2）。
            # 不指定时按主版本的 latest 解析。
            if (( mirror_pref )) && [[ $no_network != 1 ]] && [[ -n $arch ]]; then
                name=$(_rt_jdk_asset_name "$ver" "$arch" "${RT_JDK_EXACT:-}") || name=''
                if [[ -n $name ]]; then
                    for base in ${JDK_MIRROR_BASES:-}; do
                        [[ -n $base ]] || continue
                        url=$(printf '%s' "${JDK_MIRROR_URL_TEMPLATE:-%VER%/jdk/%ARCH%/linux/%FILE%}" \
                            | sed -e "s|%VER%|$ver|g" -e "s|%ARCH%|$arch|g" -e "s|%FILE%|$name|g")
                        printf '%s/%s\n' "${base%/}" "$url"
                    done
                fi
            elif (( mirror_pref )) && [[ $no_network == 1 ]]; then
                _rt_log_warn "预演不联网：JDK 国内镜像需要先解析文件名，实装时会先尝试 ${JDK_MIRROR_BASES%% *}，失败回落官方"
            fi
            for base in ${JDK_DOWNLOAD_BASES:-}; do
                url=$(runtime_url jdk "$ver" "$base") || url=''
                [[ -n $url ]] && printf '%s\n' "$url"
            done
            ;;
        *)
            for base in $(_rt_bases "$id"); do
                url=$(runtime_url "$id" "$ver" "$base") || url=''
                [[ -n $url ]] && printf '%s\n' "$url"
            done
            ;;
    esac
    return 0
}

# runtime_url <id> <ver> <base>：按 URL 模板替换 %VER% / %ARCH%
runtime_url() {
    local id=${1:-} ver=${2:-} base=${3:-} templ='' arch=''
    [[ -n $id && -n $ver && -n $base ]] || return 1
    arch=$(rt_arch "$id") || arch=''
    [[ -n $arch ]] || return 1
    case $id in
        node)  templ=${NODE_URL_TEMPLATE:-} ;;
        jdk)   templ=${JDK_URL_TEMPLATE:-} ;;
        maven) templ=${MAVEN_URL_TEMPLATE:-} ;;
        *)     return 1 ;;
    esac
    [[ -n $templ ]] || return 1
    templ=${templ//%VER%/$ver}
    templ=${templ//%ARCH%/$arch}
    printf '%s/%s' "${base%/}" "$templ"
    return 0
}

# ---------------------------------------------------------------------------
# 下载 / 校验
# ---------------------------------------------------------------------------
# 候选源逐个尝试，成功 mv 到 dest；全部失败返回 1。dry-run 只打印不联网。
rt_download() {
    local id=${1:-} ver=${2:-} dest=${3:-} desc=${4:-}
    local part='' url='' size=0 rc=0 bytes=0 u=''
    [[ -n $id && -n $ver && -n $dest ]] || return 1
    [[ -n $desc ]] || desc="$id $ver"
    part="${dest}.part"
    local -a urls=()

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        while IFS= read -r u; do [[ -n $u ]] && urls+=("$u"); done < <(_rt_urls_for "$id" "$ver" 1)
        url=${urls[0]:-}
        if _rt_mirror_preferred; then
            log_info "[dry-run] 国内网络：${desc} 优先使用国内镜像（预演不联网）：${url:-（安装时解析镜像文件名）}"
        else
            log_info "[dry-run] 将下载 ${desc}：${url:-（官方源，预演不联网）}"
        fi
        return 0
    fi

    while IFS= read -r u; do [[ -n $u ]] && urls+=("$u"); done < <(_rt_urls_for "$id" "$ver" 0)
    if (( ${#urls[@]} == 0 )); then
        _rt_log_warn "运行时下载源为空：$id"
        return 1
    fi
    if ! mkdir -p -- "$(dirname "$dest")" 2>/dev/null; then
        _rt_log_warn "无法创建运行时缓存目录：$(dirname "$dest")"
        return 1
    fi
    if _rt_mirror_preferred; then
        log_info "国内网络：${desc} 优先使用国内镜像下载，失败自动回落官方"
    fi
    for url in "${urls[@]}"; do
        [[ -n $url ]] || continue
        rm -f -- "$part" 2>/dev/null || true
        size=0
        if declare -F _ws_http_size >/dev/null 2>&1; then
            size=$(_ws_http_size "$url")
        fi
        [[ ${size:-} =~ ^[0-9]+$ ]] || size=0
        # 这是「即将尝试」而不是「已成功」：原来用 log_info 会打 [OK]，
        # 与紧跟其后的「下载源不可用，尝试下一个」叠在一起，看起来像
        # 同一个 URL 既成功又失败（实测日志里就是这个观感）。
        if declare -F log_raw >/dev/null 2>&1; then log_raw STEP "下载 ${desc}：$url"
        else printf '  [ ..  ] 下载 %s：%s\n' "$desc" "$url" >&2; fi
        # 超时按文件大小估算，而不是一律 1800 秒。
        # 原来固定 --max-time 1800 且 --retry 2：单个源最坏 1800×3 = 90 分钟，
        # Node.js 有 3 个源就是 4.5 小时——源不可达时表现为长时间静默卡死
        # （Composer 那次 34 分钟就是这个模式，只是这里的上限更离谱）。
        # 估算方式：按 512 KB/s 的保守国内带宽算预计耗时，再给 3 倍余量，
        # 并夹在 [120s, 1800s] 之间。小文件（几 MB）几十秒就能判死，
        # 大文件（JDK 196MB）仍然给足时间。
        local _max_time=1800 _need
        if (( size > 0 )); then
            _need=$(( size / 524288 * 3 + 60 ))
            (( _need < 120 )) && _need=120
            (( _need > 1800 )) && _need=1800
            _max_time=$_need
        else
            # 拿不到大小（_ws_http_size 失败）说明这个源大概率也有问题，
            # 给较短的超时，尽快换下一个源。
            _max_time=${RT_FETCH_MAX_TIME_UNKNOWN:-180}
        fi
        local _retry=${RT_FETCH_RETRY:-1}
        [[ $_retry =~ ^[0-9]+$ ]] || _retry=1
        rc=0
        if declare -F _ws_run_capture >/dev/null 2>&1; then
            OG_LIVE_KIND=file OG_LIVE_FILE="$part" OG_LIVE_TOTAL="$size" \
            OG_CMD_LABEL="下载 ${desc}" \
                _ws_run_capture curl -fsSL -L --retry "$_retry" --retry-delay 2 \
                    --connect-timeout 15 --max-time "$_max_time" \
                    -o "$part" "$url" || rc=$?
        else
            curl -fsSL -L --retry "$_retry" --retry-delay 2 \
                --connect-timeout 15 --max-time "$_max_time" \
                -o "$part" "$url" >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
        fi
        if (( rc == 0 )) && [[ -s $part ]]; then
            if ! mv -f -- "$part" "$dest" 2>/dev/null; then
                _rt_log_warn "无法写入下载文件：$dest"
                rm -f -- "$part" 2>/dev/null || true
                continue
            fi
            bytes=$(wc -c < "$dest" 2>/dev/null || printf '0')
            [[ ${bytes:-} =~ ^[0-9]+$ ]] || bytes=0
            if declare -F ws_human_bytes >/dev/null 2>&1; then
                log_info "已下载：$dest（$(ws_human_bytes "$bytes")）"
            else
                log_info "已下载：$dest（${bytes} 字节）"
            fi
            return 0
        fi
        _rt_log_warn "下载源不可用或文件为空，尝试下一个：$url"
        rm -f -- "$part" 2>/dev/null || true
    done
    _rt_log_warn "全部下载源均失败：$desc（$id $ver）"
    return 1
}

# 拉取一个小文本文件（校验清单）；成功返回 0，文件非空即视为成功
_rt_fetch_text() {
    local url=${1:-} out=${2:-} rc=0
    [[ -n $url && -n $out ]] || return 1
    rm -f -- "$out" 2>/dev/null || true
    if declare -F _ws_run_capture >/dev/null 2>&1; then
        _ws_run_capture curl -fsSL -L --connect-timeout 10 --max-time 120 \
            -o "$out" "$url" || rc=$?
    else
        curl -fsSL -L --connect-timeout 10 --max-time 120 \
            -o "$out" "$url" >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
    fi
    (( rc == 0 )) && [[ -s $out ]]
}

_rt_sha256() {
    local f=${1:-}
    [[ -f $f ]] || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -- "$f" 2>/dev/null | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 -- "$f" 2>/dev/null | awk '{print $1}'
    else
        return 1
    fi
}
_rt_sha512() {
    local f=${1:-}
    [[ -f $f ]] || return 1
    if command -v sha512sum >/dev/null 2>&1; then
        sha512sum -- "$f" 2>/dev/null | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 512 -- "$f" 2>/dev/null | awk '{print $1}'
    else
        return 1
    fi
}

# 校验清单不可用时的出口：严格模式（默认）直接失败，避免「带校验开关却静默跳过」。
# 返回 0 = 允许继续（宽松），1 = 应当中止。
_rt_verify_unavailable() {
    local msg=${1:-校验信息不可用}
    if _rt_is_true "${RUNTIME_VERIFY_STRICT:-yes}"; then
        _rt_log_warn "$msg；RUNTIME_VERIFY_STRICT=yes，按失败处理（可在 config/runtimes.conf 关闭严格模式）"
        return 1
    fi
    _rt_log_warn "$msg；严格模式关闭，跳过校验"
    return 0
}

# 校验 Node.js：拉同版本的 SHASUMS256.txt 比对；拉不到 → 告警跳过；不符 → 失败。
_rt_verify_node() {
    local ver=${1:-} file=${2:-} arch='' name='' tmp='' base='' url='' fetched=0
    local want='' got=''
    arch=$(rt_arch node) || arch=''
    if [[ -z $arch ]]; then
        _rt_log_warn "无法识别 CPU 架构（$(uname -m 2>/dev/null)），跳过 Node.js 校验"
        return 0
    fi
    name="node-v${ver}-linux-${arch}.tar.gz"
    tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-node-sums.XXXXXX" 2>/dev/null) || {
        _rt_log_warn '无法创建临时文件，跳过 Node.js 校验'
        return 0
    }
    while IFS= read -r base; do
        [[ -n $base ]] || continue
        url="${base%/}/v${ver}/SHASUMS256.txt"
        _rt_fetch_text "$url" "$tmp" || continue
        fetched=1
        want=$(awk -v n="$name" '{ f=$2; sub(/^\*/, "", f); if (f == n) { print $1; exit } }' "$tmp" 2>/dev/null)
        # 镜像清单可能滞后、不含刚发布的版本：继续试下一个源，而不是直接判失败
        [[ -n $want ]] && break
    done < <(_rt_bases_resolve node)
    if (( fetched == 0 )); then
        rm -f -- "$tmp" 2>/dev/null || true
        if ! _rt_verify_unavailable '拉取 Node.js SHASUMS256.txt 失败（网络 / 镜像不可用）'; then
            return 1
        fi
        return 0
    fi
    if [[ -z $want ]]; then
        rm -f -- "$tmp" 2>/dev/null || true
        if ! _rt_verify_unavailable "SHASUMS256.txt 中找不到 $name"; then
            return 1
        fi
        return 0
    fi
    if ! got=$(_rt_sha256 "$file"); then
        rm -f -- "$tmp" 2>/dev/null || true
        if ! _rt_verify_unavailable '本机缺少 sha256 校验工具（sha256sum / shasum）'; then
            return 1
        fi
        return 0
    fi
    if [[ ${got,,} != "${want,,}" ]]; then
        rm -f -- "$tmp" "$file" 2>/dev/null || true
        _rt_die "Node.js 安装包 SHA256 校验不通过（期望 ${want:0:12}…，实际 ${got:0:12}…）：已删除坏包 $file"
        return 1
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    log_info "SHA256 校验通过：$(basename "$file")"
    return 0
}

# 校验 Maven：Apache 归档提供 <tarball>.sha512；拉不到 → 告警跳过；不符 → 失败。
_rt_verify_maven() {
    local ver=${1:-} file=${2:-} tmp='' base='' url='' fetched=0
    local want='' got=''
    tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-maven-sums.XXXXXX" 2>/dev/null) || {
        _rt_log_warn '无法创建临时文件，跳过 Maven 校验'
        return 0
    }
    while IFS= read -r base; do
        [[ -n $base ]] || continue
        url=$(runtime_url maven "$ver" "$base") || url=''
        [[ -n $url ]] || continue
        _rt_fetch_text "${url}.sha512" "$tmp" || continue
        fetched=1
        want=$(tr -d '\r' < "$tmp" 2>/dev/null \
            | awk '{print $1}' \
            | grep -oiE '^[0-9a-f]{128}$' | head -n 1 || true)
        # 国内镜像可能返回 HTML / 缺文件：继续尝试下一个源（含官方）
        [[ -n $want ]] && break
    done < <(_rt_bases maven)
    if (( fetched == 0 )); then
        rm -f -- "$tmp" 2>/dev/null || true
        if ! _rt_verify_unavailable '拉取 Maven .sha512 失败（网络 / 镜像不可用）'; then
            return 1
        fi
        return 0
    fi
    if [[ -z $want ]]; then
        rm -f -- "$tmp" 2>/dev/null || true
        if ! _rt_verify_unavailable 'Maven .sha512 内容无法解析（可能是镜像返回了 HTML）'; then
            return 1
        fi
        return 0
    fi
    if ! got=$(_rt_sha512 "$file"); then
        rm -f -- "$tmp" 2>/dev/null || true
        if ! _rt_verify_unavailable '本机缺少 sha512 校验工具（sha512sum / shasum）'; then
            return 1
        fi
        return 0
    fi
    if [[ ${got,,} != "${want,,}" ]]; then
        rm -f -- "$tmp" "$file" 2>/dev/null || true
        _rt_die "Maven 安装包 SHA512 校验不通过（期望 ${want:0:12}…，实际 ${got:0:12}…）：已删除坏包 $file"
        return 1
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    log_info "SHA512 校验通过：$(basename "$file")"
    return 0
}

# 校验 JDK：Adoptium assets API 返回 binary.package.checksum（sha256）。
_rt_verify_jdk() {
    local ver=${1:-} file=${2:-} arch='' tmp='' want='' got='' url='' base=''
    arch=$(rt_arch jdk) || arch=''
    if [[ -z $arch ]]; then
        _rt_verify_unavailable '无法识别 CPU 架构，无法查 JDK 校验和' && return 0
        return 1
    fi
    base=${JDK_ASSETS_BASE:-https://api.adoptium.net/v3/assets}
    url="${base%/}/latest/${ver}/hotspot?architecture=${arch}&image_type=jdk&os=linux"
    tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-jdk-sums.XXXXXX" 2>/dev/null) || {
        _rt_verify_unavailable '无法创建临时文件，无法查 JDK 校验和' && return 0
        return 1
    }
    if ! _rt_fetch_text "$url" "$tmp"; then
        rm -f -- "$tmp" 2>/dev/null || true
        if ! _rt_verify_unavailable "拉取 Adoptium checksum 失败：$url"; then
            return 1
        fi
        return 0
    fi
    want=$(sed -n 's/.*"checksum"[[:space:]]*:[[:space:]]*"\([0-9a-fA-F]\{64\}\)".*/\1/p' "$tmp" 2>/dev/null | head -n1)
    rm -f -- "$tmp" 2>/dev/null || true
    if [[ -z $want ]]; then
        if ! _rt_verify_unavailable 'Adoptium 响应里没有可解析的 checksum'; then
            return 1
        fi
        return 0
    fi
    if ! got=$(_rt_sha256 "$file"); then
        if ! _rt_verify_unavailable '本机缺少 sha256 校验工具（sha256sum / shasum）'; then
            return 1
        fi
        return 0
    fi
    if [[ ${got,,} != "${want,,}" ]]; then
        rm -f -- "$file" 2>/dev/null || true
        _rt_die "JDK 安装包 SHA256 校验不通过（期望 ${want:0:12}…，实际 ${got:0:12}…）：已删除坏包 $file"
        return 1
    fi
    log_info "SHA256 校验通过：$(basename "$file")"
    return 0
}

# rt_verify <id> <ver> <tarball>：按配置开关做可选校验；dry-run 直接跳过。
rt_verify() {
    local id=${1:-} ver=${2:-} file=${3:-}
    [[ -n $id && -n $ver && -n $file && -f $file ]] || return 0
    [[ ${DRY_RUN:-0} -eq 1 ]] && return 0
    case $id in
        node)
            _rt_is_true "${NODE_VERIFY_CHECKSUM:-yes}" || { _rt_log_debug 'Node.js 校验已关闭，跳过'; return 0; }
            _rt_verify_node "$ver" "$file" ;;
        maven)
            _rt_is_true "${MAVEN_VERIFY_CHECKSUM:-yes}" || { _rt_log_debug 'Maven 校验已关闭，跳过'; return 0; }
            _rt_verify_maven "$ver" "$file" ;;
        jdk)
            _rt_is_true "${JDK_VERIFY_CHECKSUM:-no}" || { _rt_log_debug 'JDK 校验默认关闭，跳过'; return 0; }
            _rt_verify_jdk "$ver" "$file" ;;
        *) return 0 ;;
    esac
}

# ---------------------------------------------------------------------------
# profile.d 环境脚本 / bin 软链
# ---------------------------------------------------------------------------
_rt_link_points_to() {
    local id=${1:-} dst=${2:-} prefix='' tgt=''
    [[ -n $id && -n $dst && -L $dst ]] || return 1
    prefix="${RUNTIME_PREFIX%/}/${id}/"
    tgt=$(readlink -- "$dst" 2>/dev/null) || tgt=''
    case $tgt in "$prefix"*) return 0 ;; esac
    tgt=$(readlink -f -- "$dst" 2>/dev/null) || tgt=''
    case $tgt in "$prefix"*) return 0 ;; esac
    return 1
}

# 建/更新命令软链；只管理「指向本组件安装前缀」的链接，别家的同名命令一律不动。
_rt_link_bins() {
    local id=${1:-} home=${2:-} var='' names='' name='' src='' dst=''
    _rt_is_true "${RUNTIME_LINK_BIN:-yes}" || return 0
    var=$(_rt_links_var "$id")
    [[ -n $var && -v $var ]] || return 0
    names=${!var}
    [[ -n ${names// /} ]] || return 0
    if ! mkdir -p -- "${RUNTIME_LINK_DIR}" 2>/dev/null; then
        _rt_log_warn "无法创建软链目录：${RUNTIME_LINK_DIR}（跳过命令软链）"
        return 0
    fi
    for name in $names; do
        [[ -n $name ]] || continue
        src="${home}/bin/${name}"
        if [[ ! -e $src ]]; then
            _rt_log_debug "跳过软链：$src 不存在"
            continue
        fi
        dst="${RUNTIME_LINK_DIR%/}/${name}"
        if [[ -e $dst || -L $dst ]]; then
            if ! _rt_link_points_to "$id" "$dst"; then
                _rt_log_warn "已存在且不由本脚本管理，跳过软链：$dst（如需接管请先手工移除）"
                continue
            fi
        fi
        if ln -sfn "$src" "$dst" 2>/dev/null; then
            _rt_log_debug "已更新软链：$dst → $src"
        else
            _rt_log_warn "创建软链失败：$dst"
        fi
    done
    return 0
}

# 渲染 templates/profile.d.tpl → ${RUNTIME_PROFILE_DIR}/oneghost-<id>.sh（0644）
_rt_render_profile() {
    local id=${1:-} home=${2:-} profile=${3:-} envvar='' label='' tpl='' tmp=''
    envvar=$(_rt_env_var "$id")
    [[ -n $envvar ]] || { _rt_log_warn "未知运行时，无法生成环境脚本：$id"; return 1; }
    label=$(_rt_label "$id")
    tpl="${OG_TPL_DIR:-${OG_ROOT:-.}/templates}/profile.d.tpl"
    if [[ ! -f $tpl ]]; then
        _rt_log_warn "缺少环境脚本模板：$tpl"
        return 1
    fi
    if ! declare -F render_tpl >/dev/null 2>&1; then
        _rt_log_warn '缺少 render_tpl（公共库未加载），无法生成环境脚本'
        return 1
    fi
    if ! mkdir -p -- "$(dirname "$profile")" 2>/dev/null; then
        _rt_log_warn "无法创建环境脚本目录：$(dirname "$profile")"
        return 1
    fi
    tmp=$(mktemp "${TMPDIR:-/tmp}/oneghost-profile.XXXXXX" 2>/dev/null) || {
        _rt_log_warn '无法创建临时文件，无法生成环境脚本'
        return 1
    }
    if ! render_tpl "$tpl" "$tmp" \
            "LABEL=$label" \
            "HOME=$home" \
            "BIN_DIR=$home/bin" \
            "ENV_VAR=$envvar" \
            "MANAGED_MARKER=${MANAGED_MARKER:-Managed by oneghost}"; then
        rm -f -- "$tmp" 2>/dev/null || true
        return 1
    fi
    if declare -F safe_install >/dev/null 2>&1; then
        safe_install "$tmp" "$profile" 0644; local rc=$?
        if (( rc != 0 && rc != 3 )); then
            rm -f -- "$tmp" 2>/dev/null || true
            return 1
        fi
    elif ! install -m 0644 -- "$tmp" "$profile" 2>/dev/null; then
        rm -f -- "$tmp" 2>/dev/null || true
        return 1
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    # safe_install 对「无托管标记的用户文件」只写 .oneghost.dist、不覆盖：此时
    # 运行时装好了但 PATH/JAVA_HOME 不会生效。必须明确告警，不能假装成功。
    if [[ -f $profile ]] && ! grep -qF "${MANAGED_MARKER:-Managed by oneghost}" "$profile" 2>/dev/null; then
        _rt_log_warn "环境脚本未被接管（已存在且无托管标记）：$profile"
        _rt_log_warn "  参考模板在 ${profile}.oneghost.dist；手工合并后重新登录，或加 --force 覆盖用户文件"
        return 0
    fi
    log_info "已写入登录环境脚本：$profile"
    return 0
}

# 同版本已装时的「补齐」：上次可能停在解压之后、profile 写入之前，或用户手工
# 删过软链 / 环境脚本。这里只补缺失项，不重新下载、不覆盖用户改过的托管文件。
_rt_repair_install() {
    local id=${1:-} ver=${2:-} home=${3:-} profile=${4:-}
    _rt_link_bins "$id" "$home"
    if [[ ! -f $profile ]]; then
        _rt_render_profile "$id" "$home" "$profile" \
            || _rt_log_warn "环境脚本仍缺失：$profile（检查 ${RUNTIME_PROFILE_DIR} 是否可写后重跑）"
    elif ! grep -qF "${MANAGED_MARKER:-Managed by oneghost}" "$profile" 2>/dev/null; then
        _rt_log_warn "环境脚本 $profile 是用户文件（无托管标记）：未覆盖，PATH / JAVA_HOME 需手工配置"
    fi
    if declare -F state_set >/dev/null 2>&1; then
        state_set "runtime-${id}-${ver}" "$ver"
        state_set "runtime-${id}-profile" "$profile"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 安装 / 报告 / 卸载
# ---------------------------------------------------------------------------
# runtime_install <id> <ver>
# 进度契约：本函数正好占用一格进度（第一行 progress_step）。
runtime_install() {
    local id=${1:-} ver=${2:-}
    local label='' home='' profile='' cache='' tmpdir='' target='' cur='' rc=0 download_ver=''
    ver=$(_rt_normalize_version "$ver")
    label=$(_rt_label "$id")
    progress_step "运行时：${label} ${ver}"

    if [[ -z $id || -z $ver ]]; then
        _rt_die '运行时安装参数缺失：需要 <id> <版本>'
        return 1
    fi
    case $id in
        node|jdk|maven) ;;
        *) _rt_die "未知运行时：$id（仅支持 node / jdk / maven）"; return 1 ;;
    esac
    local policy_key policy
    policy_key="$(printf '%s' "$id" | tr '[:lower:]' '[:upper:]')_VERSION_POLICY"
    policy=${!policy_key:-branch}
    if [[ $policy == pin ]]; then
        [[ $ver =~ ^[0-9]+(\.[0-9]+)+$ ]] \
            || _rt_die "${id} 的 pin 策略需要完整版本号（如 24.11.0 / 21.0.13.1 / 3.9.16），当前：${ver:-空}"
    fi
    home=$(runtime_home "$id")
    profile=$(runtime_configured_profile "$id")
    # 先做架构校验：预演也要能拦住「当前 CPU 没有对应官方包」，不能等实装才失败。
    if [[ -z $(rt_arch "$id" 2>/dev/null) ]]; then
        _rt_die "不支持的 CPU 架构：$(_rt_machine)（${label} 暂无对应安装包）"
        return 1
    fi

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        if _rt_mirror_preferred; then
            log_info "[dry-run] 国内网络：${label} ${ver} 将优先使用国内镜像，失败回落官方"
        else
            log_info "[dry-run] 国际网络：${label} ${ver} 直连官方源"
        fi
        log_info "[dry-run] 将下载 ${label} ${ver} 到缓存：${SRC_CACHE_DIR}/${RUNTIME_CACHE_SUBDIR}/${id}-${ver}.tar.gz"
        log_info "[dry-run] 将解压到 ${RUNTIME_PREFIX%/}/${id}/${ver}，并把 ${home} 软链切到该版本"
        log_info "[dry-run] 将写入登录环境脚本：$profile"
        log_info "[dry-run] 将更新 ${RUNTIME_LINK_DIR%/}/ 下由本脚本托管的命令软链（当前开关 RUNTIME_LINK_BIN=${RUNTIME_LINK_BIN:-yes}）"
        if [[ $id == node && $ver =~ ^[0-9]+$ ]]; then
            log_info "[dry-run] Node.js 主版本 ${ver} 会先联网解析成最新补丁版本（预演不联网，仅说明流程）"
        fi
        return 0
    fi

    download_ver=$ver
    if [[ $id == jdk && $ver =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        local _cur_jdk _latest_jdk _ver_base=${ver%%+*}
        _cur_jdk=$(runtime_detect "$id" 2>/dev/null || printf '')
        if [[ -n $_cur_jdk && ${_cur_jdk%%+*} == "$_ver_base" ]]; then
            log_info "JDK ${ver} 已安装（实际 ${_cur_jdk}）→ 跳过（重复执行安全）"
            _rt_repair_install "$id" "$_cur_jdk" "$(runtime_home "$id")" "$(runtime_configured_profile "$id")"
            state_set "runtime-${id}-policy" "$policy" 2>/dev/null || true
            return 0
        fi
        _latest_jdk=$(_rt_jdk_latest_version "${ver%%.*}" 2>/dev/null || printf '')
        if [[ -z $_latest_jdk ]]; then
            _rt_die "无法从 Adoptium 解析 JDK ${ver} 的精确构建；请检查网络或改用 JDK 主版本"
            return 1
        fi
        if [[ ${_latest_jdk%%+*} != "$_ver_base" ]]; then
            _rt_die "Adoptium 当前最新构建为 ${_latest_jdk}，无法下载历史精确版本 ${ver}；请改用主版本或先在该分支安装当前构建"
            return 1
        fi
        download_ver=${ver%%.*}
    fi

    # 补丁策略 latest：同一 LTS 主版本先向上游解析最新补丁；Node.js 直接把 ver
    # 换成完整补丁版本下载，JDK 仍用主版本拼 API URL，但用 latest_patch 做比较。
    local latest_patch='' orig_ver=$ver
    if [[ ${RUNTIME_PATCH_POLICY:-latest} == latest && $ver =~ ^[0-9]+$ ]]; then
        case $id in
            node)
                local resolved=''
                if resolved=$(_rt_resolve_version node "$ver"); then
                    latest_patch=$resolved
                    ver=$resolved
                    # download_ver 决定下载 URL（v%VER%/node-v%VER%-linux-%ARCH%.tar.gz），
                    # 必须同步成完整补丁版本。原来只改了 ver 没改 download_ver，
                    # 于是 URL 拼成 /dist/v24/node-v24-linux-arm64.tar.gz → 全源 404
                    # （实测 Rocky 10 aarch64：四个镜像 + 官方全部失败）。
                    download_ver=$resolved
                    log_info "补丁策略 latest：Node.js 主版本 ${orig_ver} → 最新补丁 ${ver}"
                else
                    log_warn "补丁策略 latest：无法解析 Node.js ${ver} 最新补丁（网络 / 镜像不可用），按已装版本判断"
                fi ;;
            jdk)
                if latest_patch=$(_rt_jdk_latest_version "$ver"); then
                    log_info "补丁策略 latest：JDK ${orig_ver} 上游最新补丁 ${latest_patch}"
                else
                    latest_patch=''
                    log_warn "补丁策略 latest：无法解析 JDK ${ver} 最新补丁（Adoptium API 不可用），按已装版本判断"
                fi
                # 安全基线兜底：上游 latest 不一定是安全修复构建（Java4Shell 的修复是
                # 21.0.13.1+2，而不是 21.0.13+9）。低于基线时抬到基线版本再安装。
                if [[ -n $latest_patch ]]; then
                    latest_patch=$(_rt_jdk_security_floor "$ver" "$latest_patch")
                fi ;;
        esac
    fi

    cur=''
    if runtime_present "$id"; then
        cur=$(runtime_detect "$id")
    fi
    local cur_base='' latest_base=''
    cur_base=${cur%%+*}; latest_base=${latest_patch%%+*}
    if [[ -n $cur ]]; then
        if [[ $id == jdk && -n $latest_patch ]]; then
            if [[ $cur_base == "$latest_base" ]]; then
                log_info "${label} ${ver} 已安装（$home，实际 ${cur}，已是最新补丁）→ 跳过"
                _rt_repair_install "$id" "$cur" "$home" "$profile"
                return 0
            fi
            log_info "补丁升级：本机 JDK ${cur}，上游最新补丁 ${latest_patch} → 安装新补丁"
        elif _rt_version_matches "$ver" "$cur"; then
            log_info "${label} ${ver} 已安装（$home，实际 ${cur}）→ 跳过（重复执行安全）"
            _rt_repair_install "$id" "$cur" "$home" "$profile"
            return 0
        fi
    fi

    # Node 的清单里写的是 LTS 主版本（26 / 24 / 22），下载目录却是 v24.x.y：
    # 真正下载前先解析成最新补丁版本；解析失败给出「联网或指定完整版本」的指引。
    if [[ $id == node && $ver =~ ^[0-9]+$ ]]; then
        local resolved=''
        if ! resolved=$(_rt_resolve_version node "$ver"); then
            _rt_die "Node.js ${ver} 是主版本号，但无法解析最新补丁版本；请检查网络 / 镜像（config/runtimes.conf 的 NODE_DOWNLOAD_BASES）后重试"
            return 1
        fi
        log_info "Node.js 主版本 ${ver} → 最新补丁版本 ${resolved}"
        ver=$resolved
        # download_ver 决定下载 URL（v%VER%/node-v%VER%-linux-%ARCH%.tar.gz）：
        # 只改 ver 不改 download_ver 会拼出 /dist/v24/node-v24-linux-*.tar.gz
        # 这种必然 404 的路径（该分支只在 PATCH_POLICY=latest 之外走到，
        # 实测 keep 策略下首次安装就是全源 404）。
        download_ver=$resolved
        if [[ -n $cur ]] && _rt_version_matches "$ver" "$cur"; then
            log_info "${label} ${ver} 已安装（$home，实际 ${cur}）→ 跳过（重复执行安全）"
            _rt_repair_install "$id" "$cur" "$home" "$profile"
            return 0
        fi
    fi

    # JDK 的安装目录仍按 LTS 主版本（/usr/local/jdk/25），但缓存、版本标记与
    # 状态键用解析出的完整补丁：上游补丁更新后不会误用旧的 jdk-25.tar.gz。
    local install_ver=$ver
    if [[ $id == jdk && -n $latest_patch ]]; then
        install_ver=$latest_patch
    fi
    # Maven 依赖的 Java 版本不够时先提醒：装完才发现 mvn 跑不起来，
    # 用户得自己回头找原因（Maven 的报错是 "UnsupportedClassVersionError"，
    # 不会直接说「你的 JDK 太旧」）。
    if [[ $id == maven ]]; then
        runtime_check_maven_java "$install_ver" || true
    fi
    cache="${SRC_CACHE_DIR}/${RUNTIME_CACHE_SUBDIR}/${id}-${install_ver}.tar.gz"
    if ! mkdir -p -- "$(dirname "$cache")" 2>/dev/null; then
        _rt_die "无法创建运行时缓存目录：$(dirname "$cache")"
        return 1
    fi
    if ! mkdir -p -- "${RUNTIME_PREFIX%/}/${id}" 2>/dev/null; then
        _rt_die "无法创建运行时安装目录：${RUNTIME_PREFIX%/}/${id}"
        return 1
    fi

    # 安全基线抬版本时按精确构建下载，避免又从 latest 拿回未修复的旧构建
    RT_JDK_EXACT=''
    if [[ $id == jdk && -n $latest_patch && $latest_patch == *+* ]]; then
        RT_JDK_EXACT=$latest_patch
    fi
    if [[ -s $cache ]]; then
        log_info "使用已缓存的安装包：$cache"
    else
        if ! rt_download "$id" "$download_ver" "$cache" "${label} ${install_ver}"; then
            declare -F ws_show_cmd_tail >/dev/null 2>&1 && ws_show_cmd_tail
            _rt_die "${label} ${install_ver} 下载失败：请检查网络 / 镜像，或手工把安装包放到 $cache"
            return 1
        fi
    fi
    if ! rt_verify "$id" "$download_ver" "$cache"; then
        rm -f -- "$cache" 2>/dev/null || true
        _rt_die "${label} ${install_ver} 安装包校验失败（已删除坏包），请重试或检查下载源"
        return 1
    fi
    ws_tar_validate "$cache"; rc=$?
    if (( rc != 0 )); then
        rm -f -- "$cache" 2>/dev/null || true
        if (( rc == 1 )); then
            _rt_die "安装包包含绝对路径或 .. 成员，拒绝解包（已删除缓存）：$cache"
        else
            _rt_die "安装包损坏（tar 无法读取），已删除缓存：$cache"
        fi
        return 1
    fi

    tmpdir=$(mktemp -d "${RUNTIME_PREFIX%/}/${id}/.install-${ver}.XXXXXX" 2>/dev/null) || {
        _rt_die "无法创建临时解压目录：${RUNTIME_PREFIX%/}/${id}"
        return 1
    }
    rc=0
    if declare -F _ws_run_capture >/dev/null 2>&1; then
        OG_CMD_LABEL="解压 ${label} ${ver}" OG_LIVE_KIND=tail \
            _ws_run_capture tar -xzf "$cache" -C "$tmpdir" --strip-components=1 \
                --no-same-owner --no-same-permissions || rc=$?
    else
        tar -xzf "$cache" -C "$tmpdir" --strip-components=1 \
            --no-same-owner --no-same-permissions \
            >>"${OG_LOG:-/dev/null}" 2>&1 || rc=$?
    fi
    if (( rc != 0 )); then
        rm -rf -- "$tmpdir" 2>/dev/null || true
        declare -F ws_show_cmd_tail >/dev/null 2>&1 && ws_show_cmd_tail
        _rt_die "${label} ${ver} 解压失败（退出码 $rc）：$cache"
        return 1
    fi
    if [[ ! -d "$tmpdir/bin" ]]; then
        rm -rf -- "$tmpdir" 2>/dev/null || true
        _rt_die "${label} 安装包结构异常：解压后缺少 bin 目录（$cache）"
        return 1
    fi
    # mktemp -d 建出来是 0700：直接 mv 到位会让普通登录用户无法执行 node/java/mvn。
    # 统一放开到 0755（目录内文件权限由 tar 保留的原包权限决定）。
    if ! chmod 0755 -- "$tmpdir" 2>/dev/null; then
        rm -rf -- "$tmpdir" 2>/dev/null || true
        _rt_die "无法设置安装目录权限：$tmpdir"
        return 1
    fi
    if ! printf '%s\n' "$install_ver" > "$tmpdir/.oneghost-version" 2>/dev/null; then
        rm -rf -- "$tmpdir" 2>/dev/null || true
        _rt_die "无法写入版本标记：$tmpdir/.oneghost-version"
        return 1
    fi

    target="${RUNTIME_PREFIX%/}/${id}/${ver}"
    case $target in
        "${RUNTIME_PREFIX%/}/${id}/"*) ;;
        *)
            rm -rf -- "$tmpdir" 2>/dev/null || true
            _rt_die "安装目标路径异常，拒绝继续：$target"
            return 1 ;;
    esac
    if [[ -e $target || -L $target ]]; then
        log_info "替换已有安装目录：$target"
        if ! rm -rf -- "$target" 2>/dev/null; then
            rm -rf -- "$tmpdir" 2>/dev/null || true
            _rt_die "无法删除旧安装目录：$target"
            return 1
        fi
    fi
    if ! mv -- "$tmpdir" "$target" 2>/dev/null; then
        rm -rf -- "$tmpdir" 2>/dev/null || true
        _rt_die "${label} ${ver} 安装失败：无法移动到 $target"
        return 1
    fi
    tmpdir=''

    if ! ln -sfn "$ver" "${RUNTIME_PREFIX%/}/${id}/current" 2>/dev/null; then
        _rt_die "无法更新 current 软链：${RUNTIME_PREFIX%/}/${id}/current"
        return 1
    fi

    _rt_link_bins "$id" "$home"
    if ! _rt_render_profile "$id" "$home" "$profile"; then
        _rt_die "${label} ${ver} 已解压，但环境脚本生成失败：$profile（修复后可直接重跑）"
        return 1
    fi

    if declare -F state_set >/dev/null 2>&1; then
        state_set "runtime-${id}-${install_ver}" "$install_ver"
        state_set "runtime-${id}-policy" "$policy"
        state_set "runtime-${id}-profile" "$profile"
    fi
    if [[ -f $profile ]] && ! grep -qF "${MANAGED_MARKER:-Managed by oneghost}" "$profile" 2>/dev/null; then
        log_warn "${label} ${install_ver} 已安装：$home（但环境脚本未接管，PATH / JAVA_HOME 需手工配置）"
    else
        log_info "${label} ${install_ver} 安装完成：$home"
    fi
    return 0
}

# 给 status 汇总用的一行：版本 + 路径；未安装给出明确提示（不返回非 0）
runtime_status_line() {
    local id=${1:-} label='' ver='' home=''
    label=$(_rt_label "$id")
    if ! runtime_present "$id"; then
        printf '%s 未安装' "$label"
        return 0
    fi
    ver=$(runtime_detect "$id")
    home=$(runtime_home "$id")
    if [[ -n $ver ]]; then
        printf '%s %s  %s' "$label" "$ver" "$home"
    else
        printf '%s 已安装（版本探测失败）  %s' "$label" "$home"
    fi
    return 0
}

# 安装完成汇总用：逐行输出不带前缀的细节；未安装输出空
runtime_report_lines() {
    local id=${1:-} label='' ver='' home='' profile=''
    runtime_present "$id" || return 0
    label=$(_rt_label "$id")
    ver=$(runtime_detect "$id")
    home=$(runtime_home "$id")
    profile=$(runtime_configured_profile "$id")
    printf '%s %s\n' "$label" "${ver:-（版本未知）}"
    printf '  安装目录 %s\n' "$home"
    printf '  可执行   %s\n' "$(runtime_bin_dir "$id")"
    printf '  环境脚本 %s\n' "$profile"
    return 0
}

# 卸载模块用：逐行 "dir|路径|描述" 或 "file|路径|描述"
# 目录项即使不存在也输出（卸载执行时会跳过不存在的路径），保证计划可解释。
runtime_uninstall_items() {
    local id=${1:-} label='' dir='' profile='' var='' names='' name='' dst=''
    [[ -n $id ]] || return 0
    label=$(_rt_label "$id")
    dir="${RUNTIME_PREFIX%/}/${id}"
    printf 'dir|%s|%s 运行时安装目录（含 current 软链与已安装版本）\n' "$dir" "$label"
    profile=$(runtime_configured_profile "$id")
    # 只登记本脚本托管的环境脚本：同名用户文件（无托管标记）绝不进入删除清单
    if [[ ! -f $profile ]] || grep -qF "${MANAGED_MARKER:-Managed by oneghost}" "$profile" 2>/dev/null; then
        printf 'file|%s|%s 登录环境脚本（脚本托管）\n' "$profile" "$label"
    fi
    var=$(_rt_links_var "$id")
    if [[ -n $var && -v $var ]]; then
        names=${!var}
        for name in $names; do
            [[ -n $name ]] || continue
            dst="${RUNTIME_LINK_DIR%/}/${name}"
            if _rt_link_points_to "$id" "$dst"; then
                printf 'file|%s|%s 命令软链（脚本托管）\n' "$dst" "$name"
            fi
        done
    fi
    return 0
}

# 该运行时在状态目录里登记过的键（卸载时逐个清理）
runtime_state_keys() {
    local id=${1:-} d='' f=''
    [[ -n $id ]] || return 0
    d="${STATE_DIR:-}/state"
    [[ -n ${STATE_DIR:-} && -d $d ]] || return 0
    for f in "$d"/runtime-"$id"-*; do
        [[ -f $f ]] || continue
        printf '%s\n' "${f##*/}"
    done
    return 0
}

# usage 帮助片段（主入口在 --help 里拼接）
runtime_help_text() {
    printf '  --node-version V     指定 Node.js 版本（--with node 时生效；可选：%s；默认 %s）\n' \
        "${NODE_VERSION_CHOICES:-}" "${NODE_VERSION_DEFAULT:-}"
    printf '  --jdk-version V      指定 JDK 版本（--with jdk 时生效；可选：%s；默认 %s）\n' \
        "${JDK_VERSION_CHOICES:-}" "${JDK_VERSION_DEFAULT:-}"
    printf '  --maven-version V    指定 Maven 版本（--with maven 时生效；可选：%s；默认 %s）\n' \
        "${MAVEN_VERSION_CHOICES:-}" "${MAVEN_VERSION_DEFAULT:-}"
    printf '                       运行时安装前缀 %s，登录环境脚本目录 %s\n' \
        "${RUNTIME_PREFIX:-}" "${RUNTIME_PROFILE_DIR:-}"
    printf '                       依赖：maven 依赖 jdk（--with maven 会自动补 jdk）\n'
    return 0
}

# ---------------------------------------------------------------------------
# Maven ↔ JDK 兼容性
# ---------------------------------------------------------------------------
# Maven 自身要求的 Java 版本（来源：maven.apache.org/docs/history.html）：
#   3.9.x / 3.10.x → Java 8+
#   4.0.x          → Java 17+（尚未 GA，本脚本未收录）
# 本脚本可选的 JDK 是 17 / 21 / 25，都满足 3.9/3.10 的要求。
#
# 但仍要检查：用户机器上可能已有更老的 java（如发行版自带的 Java 8 或更早），
# 或者用 --jdk-version 指定了范围外的版本。装完 Maven 才发现跑不起来，
# 比在选组件时就提示要糟得多。
maven_min_java_major() {
    case ${1:-} in
        3.9.*|3.10.*) printf '8' ;;
        4.*)          printf '17' ;;
        *)            printf '8' ;;     # 未知版本按最宽松处理，不误拦
    esac
}

# 把 java 版本串归一成主版本号：1.8.0_392 → 8；21.0.13 → 21
_rt_java_major() {
    local v=${1:-}
    [[ -n $v ]] || return 1
    if [[ $v =~ ^1\.([0-9]+) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    elif [[ $v =~ ^([0-9]+) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    else
        return 1
    fi
}

# 返回 0 = 兼容；1 = 不兼容（原因写 stdout，供调用方打印）
runtime_maven_jdk_compat() {
    local mver=${1:-} jv=${2:-} need jmajor
    [[ -n $mver ]] || return 0
    need=$(maven_min_java_major "$mver")
    [[ -n $jv ]] || return 0                 # 没有 JDK 信息：交给依赖补齐逻辑处理
    jmajor=$(_rt_java_major "$jv") || return 0
    if (( jmajor < need )); then
        printf 'Maven %s 需要 Java %s+，当前 Java 是 %s' "$mver" "$need" "$jv"
        return 1
    fi
    return 0
}

# 检查当前生效的 java（PATH 上或 JAVA_HOME）是否满足 Maven 要求；不满足只告警。
runtime_check_maven_java() {
    local mver=${1:-} jv='' msg=''
    [[ -n $mver ]] || return 0
    if [[ -n ${JAVA_HOME:-} && -x ${JAVA_HOME}/bin/java ]]; then
        jv=$("${JAVA_HOME}/bin/java" -version 2>&1 | awk -F'"' '/version/ {print $2; exit}')
    elif command -v java >/dev/null 2>&1; then
        jv=$(java -version 2>&1 | awk -F'"' '/version/ {print $2; exit}')
    fi
    [[ -n $jv ]] || return 0
    if ! msg=$(runtime_maven_jdk_compat "$mver" "$jv"); then
        _rt_log_warn "$msg"
        _rt_log_warn "  Maven 会装上，但执行 mvn 时可能失败；建议同时选 JDK $(maven_min_java_major "$mver") 或更高版本"
        return 1
    fi
    return 0
}
