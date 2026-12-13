#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] tools/sync-acme.sh 只能在 bash 下执行，请改用 bash。' >&2
    exit 1
fi
# 版本号散布在多处：mirrors.conf 是唯一真源，但 lib/ 里还有**兜底默认值**
# （$ACME_TARBALL_URL:-...v3.1.x），文档里有示例与目录清单。只改 conf 会让
# 这些地方悄悄停在旧版本——兜底值仅在 mirrors.conf 未加载时才生效，出问题
# 时极难排查。下面把这些位置一并同步，避免依赖人工记忆。
#
# 只替换形如 vX.Y.Z 的 tag，且只在这些固定文件里替换，不做全仓扫描。
_sync_version_refs() {
    local tag=$1 commit=$2 tarball_sha=$3 single_sha=$4 old_tag=$5
    [[ -n $old_tag && $old_tag != "$tag" ]] || return 0
    local f changed=0

    # lib/ 里的兜底默认值：不能用 old_tag 精确匹配——它可能落后不止一个版本
    # （实测 v3.1.6 兜底值在升到 v3.1.7 / v3.1.8 时都没被替换）。这里匹配任意
    # tags/vX.Y.Z，只在这两个文件里改，范围可控。
    for f in "$ROOT/lib/https.sh" "$ROOT/lib/mirror.sh"; do
        [[ -f $f ]] || continue
        if grep -qE "tags/v[0-9]+\.[0-9]+\.[0-9]+" "$f" 2>/dev/null; then
            sed -i.bak -E "s|tags/v[0-9]+\.[0-9]+\.[0-9]+|tags/${tag}|g" "$f" && rm -f "$f.bak"
            say "  更新兜底默认值：${f#$ROOT/}"
            ((changed += 1))
        fi
    done

    # README 的组件表与说明、目录清单；docs 的固定副本说明；vendor/README 的示例
    # acme.sh 版本说明已拆到 docs/verification-log.md（原 startup-flow.md 的增补日志）。
    for f in "$ROOT/README.md" "$ROOT/docs/verification-log.md" "$ROOT/vendor/README.md"; do
        [[ -f $f ]] || continue
        if grep -qF "$old_tag" "$f" 2>/dev/null; then
            sed -i.bak "s|${old_tag}|${tag}|g" "$f" && rm -f "$f.bak"
            say "  更新版本引用：${f#$ROOT/}"
            ((changed += 1))
        fi
    done

    # 验证记录里还带着 commit 与短哈希，一并刷新
    f="$ROOT/docs/verification-log.md"
    if [[ -f $f ]]; then
        sed -i.bak -E "s|commit \`[0-9a-f]{40}\`|commit \`${commit}\`|g" "$f" && rm -f "$f.bak"
        sed -i.bak -E "s|归档 SHA256 \`[0-9a-f]{8}…[0-9a-f]+\`|归档 SHA256 \`${tarball_sha:0:8}…${tarball_sha: -6}\`|g" "$f" && rm -f "$f.bak"
        sed -i.bak -E "s|单文件 SHA256 \`[0-9a-f]{8}…[0-9a-f]+\`|单文件 SHA256 \`${single_sha:0:8}…${single_sha: -6}\`|g" "$f" && rm -f "$f.bak"
    fi

    (( changed > 0 )) && say "共更新 ${changed} 个文件的版本引用" || true
    return 0
}

# 同步 acme.sh 固定版本：下载 GitHub tag 归档 → 校验 → 写入 vendor/ →
# 更新 config/mirrors.conf 的下载地址与 SHA256。
#
# 用法：
#   bash tools/sync-acme.sh --latest
#   bash tools/sync-acme.sh --tag v3.1.8
#   bash tools/sync-acme.sh --tag v3.1.8 --tarball /path/acme.sh.tar.gz
#   bash tools/sync-acme.sh --check          # 只校验，不联网、不写文件
#   bash tools/sync-acme.sh --outdated       # 查上游是否有新 tag（0=最新，1=有新版，2=查询失败）
#
# 约定：vendor/ 下的文件保持上游原样；版本/commit/哈希以 vendor/acme.sh.version 为准。

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
VENDOR=$ROOT/vendor
CONF=$ROOT/config/mirrors.conf
UPSTREAM_REPO="acmesh-official/acme.sh"
GITEE_RAW_BASE="https://gitee.com/nevell/oneghost/raw/main/vendor"

MODE=auto
TAG=""
LOCAL_TARBALL=""
DRY_RUN=0

say()  { printf '[ OK ] %s\n' "$*"; }
info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die()  { local code=${2:-1} msg=$1; printf '[FAIL] %s\n' "$msg" >&2; exit "$code"; }

usage() {
    cat <<'EOF'
用法：
  bash tools/sync-acme.sh --latest
  bash tools/sync-acme.sh --tag v3.1.6
  bash tools/sync-acme.sh --tag v3.1.6 --tarball /path/acme.sh.tar.gz
  bash tools/sync-acme.sh --check          # 只校验，不联网、不写文件
  bash tools/sync-acme.sh --outdated       # 查上游是否有新 tag

选项：
  --latest            取 GitHub 最新 tag（默认）
  --tag <vX.Y.Z>      固定到指定 tag
  --tarball <file>    使用本地源码包（需同时给 --tag，适合离线/代理环境）
  --check             校验 vendor/ 与 config/mirrors.conf 是否一致
  --outdated          对比上游最新 tag；0=已最新，1=有新版，2=查询失败
  --dry-run           只打印将要执行的变更
  -h, --help          显示本帮助
EOF
}

need() {
    command -v "$1" >/dev/null 2>&1 || die "缺少命令：$1"
}

normalize_tag() {
    case $1 in
        v*) printf '%s' "$1" ;;
        *)  printf 'v%s' "$1" ;;
    esac
}

sha256_of() {
    sha256sum -- "$1" 2>/dev/null | awk '{print $1}'
}

# 校验归档结构并输出顶层目录名（acme.sh-<ver>）
tarball_top() {
    local file=$1 list types top name line
    list=$(tar tzf "$file" 2>/dev/null) || return 1
    types=$(LC_ALL=C tar tzvf "$file" 2>/dev/null) || return 1
    while IFS= read -r name; do
        while [[ $name == ./* ]]; do name=${name#./}; done
        [[ -z $name ]] && continue
        case $name in
            /*|..|../*|*/..|*/../*) return 1 ;;
        esac
    done <<< "$list"
    # 只允许普通文件与目录；链接 / 设备 / FIFO 会被 tar 解包成越界写入入口
    while IFS= read -r line; do
        [[ -z $line ]] && continue
        case ${line:0:1} in
            -|d) ;;
            *) return 1 ;;
        esac
    done <<< "$types"
    # 一次列出并匹配，避免 grep -q 提前关闭管道触发 pipefail（SIGPIPE）
    list=$(printf '%s\n' "$list" | grep -E '^[^/]+/acme\.sh$') || return 1
    top=${list%%/*}
    [[ -n $top && $list == "$top/acme.sh" ]] || return 1
    printf '%s' "$top"
}

resolve_latest_tag() {
    local json tag=""
    if command -v curl >/dev/null 2>&1; then
        json=$(curl -fsSL --connect-timeout 8 --max-time 30 \
            "https://api.github.com/repos/${UPSTREAM_REPO}/tags?per_page=100" 2>/dev/null) || json=""
        tag=$(printf '%s\n' "$json" \
            | grep -oE '"name"[[:space:]]*:[[:space:]]*"v[0-9]+\.[0-9]+\.[0-9]+"' \
            | sed -E 's/.*"([^"]+)"$/\1/' | sort -V | tail -n1)
    fi
    if [[ -z $tag ]] && command -v git >/dev/null 2>&1; then
        tag=$(git ls-remote --tags --refs "https://github.com/${UPSTREAM_REPO}.git" 'v*' 2>/dev/null \
            | sed 's#.*refs/tags/##' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1)
    fi
    [[ -n $tag ]] || return 1
    printf '%s' "$tag"
}

resolve_commit() {
    local tag=$1 json sha=""
    if command -v curl >/dev/null 2>&1; then
        json=$(curl -fsSL --connect-timeout 8 --max-time 30 \
            "https://api.github.com/repos/${UPSTREAM_REPO}/commits/${tag}" 2>/dev/null) || json=""
        sha=$(printf '%s\n' "$json" \
            | sed -n 's/.*"sha"[[:space:]]*:[[:space:]]*"\([0-9a-f]\{40\}\)".*/\1/p' | head -n1)
    fi
    if [[ -z $sha ]] && command -v git >/dev/null 2>&1; then
        sha=$(git ls-remote "https://github.com/${UPSTREAM_REPO}.git" "refs/tags/${tag}^{}" 2>/dev/null \
            | awk '{print $1; exit}')
    fi
    printf '%s' "${sha:-unknown}"
}

# 下载 tag 归档到 $2；$1 = tag，$3 = 本地文件（可选）
fetch_tarball() {
    local tag=$1 dest=$2 local_file=${3:-} u
    local -a urls=(
        "https://codeload.github.com/${UPSTREAM_REPO}/tar.gz/refs/tags/${tag}"
        "https://github.com/${UPSTREAM_REPO}/archive/refs/tags/${tag}.tar.gz"
    )
    if [[ -n $local_file ]]; then
        [[ -f $local_file ]] || die "本地源码包不存在：$local_file"
        if [[ $local_file == "$dest" ]]; then
            tarball_top "$dest" >/dev/null || die "不是有效的 acme.sh 源码包：$dest"
            return 0
        fi
        cp -f -- "$local_file" "${dest}.part" || die "复制本地源码包失败：$local_file"
    else
        for u in "${urls[@]}"; do
            info "下载 ${tag}：$u"
            if curl -fL --retry 2 --retry-delay 1 --connect-timeout 10 --max-time 300 \
                    -o "${dest}.part" "$u" 2>/dev/null; then
                break
            fi
            rm -f -- "${dest}.part"
            warn "下载失败，尝试下一个地址"
        done
        [[ -f ${dest}.part ]] || die "无法下载 ${tag}：GitHub 不可达；请在可联网机器下载后用 --tarball 传入"
    fi
    tarball_top "${dest}.part" >/dev/null || {
        rm -f -- "${dest}.part"
        die "不是有效的 acme.sh 源码包（缺少顶层 acme.sh）"
    }
    mv -f -- "${dest}.part" "$dest" || die "写入失败：$dest"
}

# 保留行尾注释，只替换 KEY="..." 的赋值部分
conf_set() {
    local key=$1 value=$2 file=$3 tmp
    tmp=$(mktemp) || return 1
    awk -v key="$key" -v val="$value" '
        BEGIN { done = 0 }
        $0 ~ "^" key "=" {
            comment = ""
            if (match($0, /[ \t]+#.*$/)) comment = substr($0, RSTART)
            print key "=\"" val "\"" comment
            done = 1
            next
        }
        { print }
        END { if (!done) print key "=\"" val "\"" }
    ' "$file" > "$tmp" || { rm -f -- "$tmp"; return 1; }
    # 内容无变化时不替换文件：避免仅仅重跑同步就改动 mtime / 产生无意义 diff。
    if cmp -s -- "$tmp" "$file"; then
        rm -f -- "$tmp"
        return 0
    fi
    mv -f -- "$tmp" "$file"
}

# 写 .sha256 辅助文件；内容一致时不重写。
write_sha_file() {
    local file=$1 hash=$2 name=$3 want
    want=$(printf '%s  %s' "$hash" "$name")
    [[ -f $file && $(cat "$file" 2>/dev/null) == "$want" ]] && return 0
    printf '%s\n' "$want" >"$file"
}

# 只读校验：vendor/ 与 config/mirrors.conf 是否一致
verify_vendor() {
    local fail=0 tarball single actual metadata_tag version
    [[ -f $VENDOR/acme.sh.version ]] || { warn "缺少 $VENDOR/acme.sh.version"; return 1; }
    # shellcheck disable=SC1091
    . "$VENDOR/acme.sh.version"
    metadata_tag=${ACME_VENDOR_TAG:-}
    version=${ACME_VENDOR_VERSION:-}
    tarball="$VENDOR/${ACME_VENDOR_TARBALL:-acme.sh-${metadata_tag}.tar.gz}"
    single="$VENDOR/acme.sh"

    [[ -f $CONF ]] || { warn "缺少 $CONF"; return 1; }
    # shellcheck disable=SC1091
    . "$CONF"

    [[ -n $metadata_tag && -n $version ]] || { warn 'acme.sh.version 缺少 TAG / VERSION'; fail=1; }
    [[ -f $tarball ]] || { warn "缺少固定归档：$tarball"; fail=1; }
    [[ -f $single ]] || { warn "缺少单文件副本：$single"; fail=1; }

    if [[ -f $tarball ]]; then
        actual=$(sha256_of "$tarball")
        if [[ -z $actual ]]; then
            warn "无法计算 SHA256：$tarball"; fail=1
        elif [[ $actual != "${ACME_TARBALL_SHA256:-}" ]]; then
            warn "归档哈希与 config 不一致：actual=$actual config=${ACME_TARBALL_SHA256:-未设置}"; fail=1
        elif [[ $actual != "${ACME_VENDOR_TARBALL_SHA256:-}" ]]; then
            warn "归档哈希与 acme.sh.version 不一致"; fail=1
        else
            say "归档哈希一致：$actual"
        fi
        if [[ -f ${tarball}.sha256 ]]; then
            grep -qF "$actual" "${tarball}.sha256" || { warn "归档 .sha256 文件不一致"; fail=1; }
        fi
        tarball_top "$tarball" >/dev/null || { warn "归档结构异常（缺少顶层 acme.sh）"; fail=1; }
    fi

    if [[ -f $single ]]; then
        actual=$(sha256_of "$single")
        if [[ -z $actual ]]; then
            warn "无法计算 SHA256：$single"; fail=1
        elif [[ $actual != "${ACME_SINGLE_SHA256:-}" ]]; then
            warn "单文件哈希与 config 不一致：actual=$actual config=${ACME_SINGLE_SHA256:-未设置}"; fail=1
        elif [[ $actual != "${ACME_VENDOR_SINGLE_SHA256:-}" ]]; then
            warn "单文件哈希与 acme.sh.version 不一致"; fail=1
        else
            say "单文件哈希一致：$actual"
        fi
        if [[ -f ${single}.sha256 ]]; then
            grep -qF "$actual" "${single}.sha256" || { warn "单文件 .sha256 文件不一致"; fail=1; }
        fi
        grep -qE "^VER=${version//./\\.}$" "$single" 2>/dev/null \
            || { warn "单文件 VER= 与 acme.sh.version 不一致"; fail=1; }
    fi

    [[ ${ACME_TARBALL_URL:-} == *"/tags/${metadata_tag}"* ]] \
        || { warn "ACME_TARBALL_URL 未指向 ${metadata_tag}：${ACME_TARBALL_URL:-未设置}"; fail=1; }
    [[ ${MIRROR_ACME_URLS:-} == *"/vendor/acme.sh-${metadata_tag}.tar.gz"* ]] \
        || { warn "MIRROR_ACME_URLS 未指向 vendor/acme.sh-${metadata_tag}.tar.gz"; fail=1; }
    [[ ${MIRROR_ACME_SINGLE_URLS:-} == *"/vendor/acme.sh"* ]] \
        || { warn "MIRROR_ACME_SINGLE_URLS 未指向 vendor/acme.sh"; fail=1; }
    [[ ${MIRROR_ACME_SINGLE_OFFICIAL:-} == *"/${metadata_tag}/acme.sh"* ]] \
        || { warn "MIRROR_ACME_SINGLE_OFFICIAL 未指向 ${metadata_tag}/acme.sh"; fail=1; }

    if ((fail == 0)); then
        say "vendor/ 与 config/mirrors.conf 一致（${metadata_tag}）"
        return 0
    fi
    return 1
}

# 只联网查最新 tag：0=已最新，1=有新版，2=查询失败
check_outdated() {
    local current latest newer
    [[ -f $VENDOR/acme.sh.version ]] || die "缺少 $VENDOR/acme.sh.version" 2
    # shellcheck disable=SC1091
    . "$VENDOR/acme.sh.version"
    current=${ACME_VENDOR_TAG:-}
    [[ $current =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || die "acme.sh.version 里的 TAG 不合法：${current:-未设置}" 2
    latest=$(resolve_latest_tag) \
        || die '无法获取 GitHub 最新 tag（网络不可达）；可稍后重试，或用 --tag 手动指定' 2
    info "当前固定：$current"
    info "上游最新：$latest"
    if [[ $latest == "$current" ]]; then
        say "已是最新：$current"
        return 0
    fi
    # sort -V 取较大者：latest 更新才算 outdated；本地高于上游说明 tag 被撤回/预发布
    newer=$(printf '%s\n%s\n' "$current" "$latest" | sort -V | tail -n1)
    if [[ $newer == "$latest" ]]; then
        warn "发现新版本：$latest（当前固定 $current）"
        info "审阅后升级：bash tools/sync-acme.sh --tag $latest"
        return 1
    fi
    warn "当前固定 $current 高于上游最新 tag $latest（可能是预发布或已撤回），不提示升级"
    return 0
}

while (($#)); do
    case $1 in
        --latest)  MODE=latest ;;
        --tag)
            (($# >= 2)) && [[ -n ${2:-} ]] || die '--tag 需要参数（示例：--tag v3.1.6）'
            TAG=$(normalize_tag "$2"); shift ;;
        --tarball)
            (($# >= 2)) && [[ -n ${2:-} ]] || die '--tarball 需要参数（本地源码包路径）'
            LOCAL_TARBALL=$2; shift ;;
        --check)   MODE=check ;;
        --outdated) MODE=outdated ;;
        --dry-run) DRY_RUN=1 ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知参数：$1（--help 查看用法）" ;;
    esac
    shift
done

if [[ $MODE == check ]]; then
    verify_vendor
    exit $?
fi

if [[ $MODE == outdated ]]; then
    [[ -z $TAG && -z $LOCAL_TARBALL && $DRY_RUN -eq 0 ]] \
        || die '--outdated 不能与 --tag / --tarball / --dry-run 同时使用' 2
    check_outdated
    exit $?
fi

need tar
need sha256sum
need awk
[[ -z $LOCAL_TARBALL ]] && need curl

if [[ -n $TAG ]]; then
    [[ $TAG =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "tag 格式不合法：$TAG（示例 v3.1.6）"
elif [[ -n $LOCAL_TARBALL ]]; then
    die '--tarball 必须同时给出 --tag（本地文件无法推断版本）'
else
    info '未指定 --tag，按 GitHub 最新 tag 同步'
    TAG=$(resolve_latest_tag) || die '无法获取最新 tag：GitHub 不可达，请改用 --tag + --tarball'
fi

VERSION=${TAG#v}
info "目标版本：${TAG}（${VERSION}）"

if ((DRY_RUN == 1)); then
    info "[dry-run] 将写入 vendor/acme.sh-${TAG}.tar.gz、vendor/acme.sh、哈希文件与 acme.sh.version"
    info "[dry-run] 将更新 ${CONF}：ACME_TARBALL_URL / MIRROR_ACME_* / *_SHA256"
    exit 0
fi

commit=$(resolve_commit "$TAG")
[[ $commit == unknown ]] && warn '未能解析 tag 对应 commit（不影响同步，元数据记为 unknown）'

work=$(mktemp -d "${TMPDIR:-/tmp}/ws-acme-sync.XXXXXX") || die '无法创建临时目录'
trap 'rm -rf -- "$work"' EXIT

tarball="$VENDOR/acme.sh-${TAG}.tar.gz"
single="$VENDOR/acme.sh"
license="$VENDOR/LICENSE.acme.sh"
mkdir -p "$VENDOR" || die "无法创建目录：$VENDOR"

new_tarball="$work/acme.sh-${TAG}.tar.gz"
info "准备归档：$tarball"
fetch_tarball "$TAG" "$new_tarball" "$LOCAL_TARBALL"
top=$(tarball_top "$new_tarball") || die '归档结构异常'
tar xzf "$new_tarball" -C "$work" --no-same-owner --no-same-permissions || die '解压归档失败'
new_single="$work/${top}/acme.sh"
new_license="$work/${top}/LICENSE.md"
[[ -f $new_single ]] || die '归档里没有 acme.sh'
[[ -f $new_license ]] || die '归档里没有 LICENSE.md'
grep -qE "^VER=${VERSION//./\\.}$" "$new_single" \
    || die "下载内容与目标 tag 不一致：没有找到 VER=${VERSION}"

tarball_sha=$(sha256_of "$new_tarball")
single_sha=$(sha256_of "$new_single")
[[ -n $tarball_sha && -n $single_sha ]] || die '计算 SHA256 失败'

# 目标 tag / 两个哈希都与现有 vendor 完全一致：保留原文件与原 SYNCED_AT，
# 只补缺失的辅助文件；conf_set 自身也会在内容相同时跳过写入。
unchanged=0
if [[ -f $VENDOR/acme.sh.version && -f $tarball && -f $single ]] \
   && ( . "$VENDOR/acme.sh.version"
        [[ ${ACME_VENDOR_TAG:-} == "$TAG" ]] &&
        [[ ${ACME_VENDOR_VERSION:-} == "$VERSION" ]] &&
        [[ ${ACME_VENDOR_TARBALL:-} == "acme.sh-${TAG}.tar.gz" ]] &&
        [[ ${ACME_VENDOR_TARBALL_SHA256:-} == "$tarball_sha" ]] &&
        [[ ${ACME_VENDOR_SINGLE_SHA256:-} == "$single_sha" ]]) \
   && [[ $(sha256_of "$tarball") == "$tarball_sha" ]] \
   && [[ $(sha256_of "$single") == "$single_sha" ]]; then
    unchanged=1
fi

if ((unchanged)); then
    # shellcheck disable=SC1091
    . "$VENDOR/acme.sh.version"
    commit=${ACME_VENDOR_COMMIT:-$commit}
    if [[ ! -f $license ]] || ! cmp -s -- "$new_license" "$license"; then
        cp -f -- "$new_license" "$license" || die '写入 LICENSE.acme.sh 失败'
        chmod 644 "$license"
    fi
    write_sha_file "${tarball}.sha256" "$tarball_sha" "acme.sh-${TAG}.tar.gz" || die '写入归档 .sha256 失败'
    write_sha_file "${single}.sha256" "$single_sha" 'acme.sh' || die '写入单文件 .sha256 失败'
    conf_set ACME_TARBALL_URL \
        "https://codeload.github.com/${UPSTREAM_REPO}/tar.gz/refs/tags/${TAG}" "$CONF" \
        || die "更新 ACME_TARBALL_URL 失败"
    conf_set MIRROR_ACME_URLS "${GITEE_RAW_BASE}/acme.sh-${TAG}.tar.gz" "$CONF" \
        || die "更新 MIRROR_ACME_URLS 失败"
    conf_set MIRROR_ACME_SINGLE_URLS "${GITEE_RAW_BASE}/acme.sh" "$CONF" \
        || die "更新 MIRROR_ACME_SINGLE_URLS 失败"
    conf_set MIRROR_ACME_SINGLE_OFFICIAL \
        "https://raw.githubusercontent.com/${UPSTREAM_REPO}/${TAG}/acme.sh" "$CONF" \
        || die "更新 MIRROR_ACME_SINGLE_OFFICIAL 失败"
    conf_set ACME_TARBALL_SHA256 "$tarball_sha" "$CONF" || die "更新 ACME_TARBALL_SHA256 失败"
    conf_set ACME_SINGLE_SHA256 "$single_sha" "$CONF" || die "更新 ACME_SINGLE_SHA256 失败"
    say "内容未变化：acme.sh ${TAG}（commit ${commit}）"
    say "  vendor/acme.sh-${TAG}.tar.gz  ${tarball_sha}（未重写）"
    say "  vendor/acme.sh                ${single_sha}（未重写）"
    say "${CONF} 无变化"
    info '固定文件与元数据均未重写，无需提交'
    exit 0
fi

cp -f -- "$new_tarball" "$tarball" || die '写入归档失败'
cp -f -- "$new_single" "$single" || die '提取 acme.sh 单文件失败'
cp -f -- "$new_license" "$license" || die '提取 LICENSE.md 失败'
chmod 644 "$tarball" "$single" "$license"

write_sha_file "${tarball}.sha256" "$tarball_sha" "acme.sh-${TAG}.tar.gz" || die '写入归档 .sha256 失败'
write_sha_file "${single}.sha256" "$single_sha" 'acme.sh' || die '写入单文件 .sha256 失败'

# 记下即将被覆盖的旧 tag：供随后同步 lib/ 兜底默认值与文档里的版本引用
PREV_TAG=''
if [[ -f "${VENDOR}/acme.sh.version" ]]; then
    PREV_TAG=$(sed -n 's/^ACME_VENDOR_TAG="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' \
        "${VENDOR}/acme.sh.version" 2>/dev/null | head -n1)
fi

cat > "${VENDOR}/acme.sh.version" <<EOF
# OneGhost vendor 元数据（由 tools/sync-acme.sh 生成/更新，请勿手工编辑）
# 固定版本 + 哈希的目的：安装 acme.sh 时不再无条件跟随 master，
# 下载内容与项目内固定副本逐字节一致，哈希不符直接中止。
ACME_VENDOR_NAME="acme.sh"
ACME_VENDOR_TAG="${TAG}"
ACME_VENDOR_VERSION="${VERSION}"
ACME_VENDOR_COMMIT="${commit}"
ACME_VENDOR_TARBALL="acme.sh-${TAG}.tar.gz"
ACME_VENDOR_TARBALL_SHA256="${tarball_sha}"
ACME_VENDOR_SINGLE_SHA256="${single_sha}"
ACME_VENDOR_SYNCED_AT="$(date +%F)"
ACME_VENDOR_SOURCE="https://github.com/${UPSTREAM_REPO}"
ACME_VENDOR_LICENSE="GPL-3.0-only"
EOF

conf_set ACME_TARBALL_URL \
    "https://codeload.github.com/${UPSTREAM_REPO}/tar.gz/refs/tags/${TAG}" "$CONF" \
    || die "更新 ACME_TARBALL_URL 失败"
conf_set MIRROR_ACME_URLS "${GITEE_RAW_BASE}/acme.sh-${TAG}.tar.gz" "$CONF" \
    || die "更新 MIRROR_ACME_URLS 失败"
conf_set MIRROR_ACME_SINGLE_URLS "${GITEE_RAW_BASE}/acme.sh" "$CONF" \
    || die "更新 MIRROR_ACME_SINGLE_URLS 失败"
conf_set MIRROR_ACME_SINGLE_OFFICIAL \
    "https://raw.githubusercontent.com/${UPSTREAM_REPO}/${TAG}/acme.sh" "$CONF" \
    || die "更新 MIRROR_ACME_SINGLE_OFFICIAL 失败"
conf_set ACME_TARBALL_SHA256 "$tarball_sha" "$CONF" || die "更新 ACME_TARBALL_SHA256 失败"
conf_set ACME_SINGLE_SHA256 "$single_sha" "$CONF" || die "更新 ACME_SINGLE_SHA256 失败"

# 旧 tag 在写 conf 之前抓，否则已经被改掉就无从比较
_sync_version_refs "$TAG" "$commit" "$tarball_sha" "$single_sha" "${PREV_TAG:-}"

say "已同步 acme.sh ${TAG}（commit ${commit}）"
say "  vendor/acme.sh-${TAG}.tar.gz  ${tarball_sha}"
say "  vendor/acme.sh                ${single_sha}"
say "已更新 ${CONF}"
info '下一步：提交 vendor/、config/mirrors.conf 以及被同步的版本引用文件，并推送到 Gitee'
info '  自检：bash tools/sync-acme.sh --check && bash tools/selfcheck.sh'
