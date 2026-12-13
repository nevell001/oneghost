#!/usr/bin/env bash
# 离线回归：acme.sh 供应链固定版本
#
# 锁死五件事：
#   1) vendor/ 里的 tarball / 单文件与 config/mirrors.conf、acme.sh.version 哈希一致；
#   2) 下载优先级：镜像开启时 Gitee 固定副本在前、官方同 tag 兜底；关闭时只走官方；
#   3) 哈希不符时 https_install_acme 中止，不安装；
#   4) 不再出现 refs/heads/master（版本必须固定到 tag）；
#   5) tools/sync-acme.sh --check 在离线环境可直接校验一致性。
#
# 用法：bash tests/test-acme-vendor-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/config/mirrors.conf"
# shellcheck disable=SC1091
. "$ROOT/lib/https.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/mirror.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1（未找到：$3）"; fi; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-acme-vendor.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT

LOG=$TMP/log; : >"$LOG"
OG_LOG=$TMP/ws.log; : >"$OG_LOG"
SRC_CACHE_DIR=$TMP/src
ACME_HOME=$TMP/acmehome
mkdir -p "$SRC_CACHE_DIR" "$ACME_HOME"
declare -A OPT=()

log_info()  { printf 'info:%s\n' "$*" >>"$LOG"; }
log_warn()  { printf 'warn:%s\n' "$*" >>"$LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$LOG"; }
log_step()  { printf 'step:%s\n' "$*" >>"$LOG"; }
log_debug() { :; }
die()       { printf 'die:%s\n' "$*" >>"$LOG"; exit 1; }
run()       { "$@"; }

sha256_of() { sha256sum -- "$1" | awk '{print $1}'; }

echo '== 1) vendor/ 与配置、元数据三方一致 =='
VENDOR=$ROOT/vendor
VERSION_FILE=$VENDOR/acme.sh.version
if [[ -f $VERSION_FILE ]]; then ok '存在 vendor/acme.sh.version'; else bad '缺少 vendor/acme.sh.version'; fi
# shellcheck disable=SC1091
. "$VERSION_FILE"

TARBALL=$VENDOR/${ACME_VENDOR_TARBALL:-missing.tar.gz}
SINGLE=$VENDOR/acme.sh
eq '元数据 tag 与配置一致' "${ACME_VENDOR_TAG:-}" "${ACME_TARBALL_URL##*/tags/}"
[[ -f $TARBALL ]] && ok '固定归档存在' || bad '固定归档不存在'
[[ -f $SINGLE ]] && ok '单文件副本存在' || bad '单文件副本不存在'

if [[ -f $TARBALL ]]; then
    actual=$(sha256_of "$TARBALL")
    eq '归档哈希 = config' "$actual" "$ACME_TARBALL_SHA256"
    eq '归档哈希 = vendor 元数据' "$actual" "${ACME_VENDOR_TARBALL_SHA256:-}"
    has '归档 .sha256 文件与内容一致' "$(cat "${TARBALL}.sha256" 2>/dev/null)" "$actual"
    if tar tzf "$TARBALL" >/dev/null 2>&1; then ok '归档可正常解包'; else bad '归档损坏'; fi
    if (( $(tar tzf "$TARBALL" 2>/dev/null | grep -cE '^[^/]+/acme\.sh$') > 0 )); then
        ok '归档内含顶层 acme.sh'
    else
        bad '归档缺少顶层 acme.sh'
    fi
fi

if [[ -f $SINGLE ]]; then
    actual=$(sha256_of "$SINGLE")
    eq '单文件哈希 = config' "$actual" "$ACME_SINGLE_SHA256"
    eq '单文件哈希 = vendor 元数据' "$actual" "${ACME_VENDOR_SINGLE_SHA256:-}"
    has '单文件 .sha256 文件与内容一致' "$(cat "${SINGLE}.sha256" 2>/dev/null)" "$actual"
    has '单文件 VER= 与元数据一致' "$(grep -m1 '^VER=' "$SINGLE" 2>/dev/null)" "VER=${ACME_VENDOR_VERSION:-}"
fi

echo '== 2) URL 全部固定到 tag，不再跟随 master =='
has 'Gitee tarball 指向 vendor 固定副本' "$MIRROR_ACME_URLS" "/vendor/acme.sh-${ACME_VENDOR_TAG}.tar.gz"
has 'Gitee 单文件指向 vendor/acme.sh' "$MIRROR_ACME_SINGLE_URLS" '/vendor/acme.sh'
has '官方归档使用 tags 路径' "$ACME_TARBALL_URL" "/tags/${ACME_VENDOR_TAG}"
has '官方单文件指向同 tag' "$MIRROR_ACME_SINGLE_OFFICIAL" "/${ACME_VENDOR_TAG}/acme.sh"
all_urls=$(printf '%s\n' "$MIRROR_ACME_URLS" "$ACME_TARBALL_URL" "$MIRROR_ACME_SINGLE_URLS" "$MIRROR_ACME_SINGLE_OFFICIAL")
if grep -qE 'refs/heads|/heads/|/master\.tar\.gz' <<<"$all_urls"; then
    bad '仍存在 master/heads 下载地址'
else
    ok '没有 master/heads 下载地址'
fi

echo '== 3) 下载优先级：镜像在前、官方兜底 =='
MIRROR_PROFILE=cn
mirror_load_table
cand=$(mirror_candidates acme)
eq '镜像开启：tarball 首选 Gitee 固定副本' "${cand%%$'\n'*}" "$MIRROR_ACME_URLS"
eq '镜像开启：tarball 官方兜底' "${cand##*$'\n'}" "$ACME_TARBALL_URL"
cand=$(mirror_candidates acme_single)
eq '镜像开启：单文件首选 Gitee 固定副本' "${cand%%$'\n'*}" "$MIRROR_ACME_SINGLE_URLS"
eq '镜像开启：单文件官方兜底' "${cand##*$'\n'}" "$MIRROR_ACME_SINGLE_OFFICIAL"

MIRROR_PROFILE=off
mirror_load_table
eq '镜像关闭：tarball 只走官方' "$(mirror_candidates acme)" "$ACME_TARBALL_URL"
eq '镜像关闭：单文件只走官方' "$(mirror_candidates acme_single)" "$MIRROR_ACME_SINGLE_OFFICIAL"

echo '== 4) 缓存哈希不符 → 中止安装 =='
# 造一个结构合法但内容与固定哈希不符的 tarball，放到按预期哈希命名的缓存位置
mkdir -p "$TMP/fake/acme.sh-9.9.9"
printf '#!/bin/sh\nexit 0\n' > "$TMP/fake/acme.sh-9.9.9/acme.sh"
tar czf "$TMP/fake.tar.gz" -C "$TMP/fake" acme.sh-9.9.9
WRONG=0000000000000000000000000000000000000000000000000000000000000000
cp -f "$TMP/fake.tar.gz" "$SRC_CACHE_DIR/acme.sh-${WRONG:0:12}.tar.gz"
ACME_TARBALL_SHA256=$WRONG
: >"$LOG"
( https_install_acme '' >/dev/null 2>&1 ); rc=$?
eq '哈希不符退出码为 1' "$rc" '1'
has '说明哈希不符并给出处理办法' "$(cat "$LOG")" 'SHA256 校验不通过'
has '提示用 sync-acme.sh 更新固定哈希' "$(cat "$LOG")" 'tools/sync-acme.sh'
[[ -f $SRC_CACHE_DIR/acme.sh-${WRONG:0:12}.tar.gz ]] && bad '校验失败后坏缓存仍残留' || ok '校验失败后已删除坏缓存'
[[ -x $ACME_HOME/acme.sh ]] && bad '哈希不符时不应安装 acme.sh' || ok '哈希不符时没有安装 acme.sh'

echo '== 4b) 空哈希：联网前直接拒绝 =='
rm -rf "$ACME_HOME"; mkdir -p "$ACME_HOME"
ACME_TARBALL_SHA256=''
ACME_SINGLE_SHA256=$WRONG
: >"$LOG"
( https_install_acme '' >/dev/null 2>&1 ); rc=$?
eq '空 tarball 哈希退出码为 1' "$rc" '1'
has '说明 tarball 哈希未配置' "$(cat "$LOG")" 'ACME_TARBALL_SHA256 未配置'
[[ -x $ACME_HOME/acme.sh ]] && bad '空哈希时不应安装 acme.sh' || ok '空哈希时没有安装 acme.sh'

echo '== 4c) 含 ../ 的归档：校验通过也拒绝解包 =='
rm -rf "$SRC_CACHE_DIR" "$ACME_HOME"; mkdir -p "$SRC_CACHE_DIR" "$ACME_HOME"
tar czf "$TMP/evil.tar.gz" -C "$TMP/fake" --transform='s,^,../,' acme.sh-9.9.9 2>/dev/null
EVIL_HASH=$(sha256_of "$TMP/evil.tar.gz")
cp -f "$TMP/evil.tar.gz" "$SRC_CACHE_DIR/acme.sh-${EVIL_HASH:0:12}.tar.gz"
ACME_TARBALL_SHA256=$EVIL_HASH
ACME_SINGLE_SHA256=$WRONG
: >"$LOG"
( https_install_acme '' >/dev/null 2>&1 ); rc=$?
eq '不安全归档退出码为 1' "$rc" '1'
has '明确提示拒绝绝对路径或 .. 成员' "$(cat "$LOG")" '绝对路径或 .. 成员'
[[ -f $SRC_CACHE_DIR/acme.sh-${EVIL_HASH:0:12}.tar.gz ]] && bad '不安全归档缓存仍残留' || ok '不安全归档缓存已删除'
[[ -x $ACME_HOME/acme.sh ]] && bad '不安全归档不应安装 acme.sh' || ok '不安全归档没有安装 acme.sh'

echo '== 5) 哈希一致 → 正常解包安装 =='
rm -rf "$SRC_CACHE_DIR"; mkdir -p "$SRC_CACHE_DIR" "$ACME_HOME"
cat > "$TMP/fake/acme.sh-9.9.9/acme.sh" <<'FAKE'
#!/bin/sh
home=''; prev=''
for a in "$@"; do
  [ "$prev" = '--home' ] && home=$a
  prev=$a
done
if [ -n "$home" ]; then
  mkdir -p "$home"
  printf '#!/bin/sh\nexit 0\n' > "$home/acme.sh"
  chmod +x "$home/acme.sh"
fi
exit 0
FAKE
chmod +x "$TMP/fake/acme.sh-9.9.9/acme.sh"
tar czf "$TMP/fake-ok.tar.gz" -C "$TMP/fake" acme.sh-9.9.9
GOOD=$(sha256_of "$TMP/fake-ok.tar.gz")
cp -f "$TMP/fake-ok.tar.gz" "$SRC_CACHE_DIR/acme.sh-${GOOD:0:12}.tar.gz"
ACME_TARBALL_SHA256=$GOOD
: >"$LOG"
( https_install_acme '' >/dev/null 2>&1 ); rc=$?
eq '哈希一致时安装成功' "$rc" '0'
has '记录了校验通过' "$(cat "$LOG")" 'SHA256 校验通过'
[[ -x $ACME_HOME/acme.sh ]] && ok '安装后 acme.sh 可执行' || bad '安装后未找到 acme.sh'

echo '== 5b) 复用已存在 acme.sh：来源记录 / 版本告警 / 强制重装 =='
printf '#!/bin/sh\nif [ "${1:-}" = --version ]; then echo v2.0.0; fi\nexit 0\n' >"$ACME_HOME/acme.sh"
chmod +x "$ACME_HOME/acme.sh"
: >"$LOG"
( https_install_acme '' >/dev/null 2>&1 ); rc=$?
eq '复用已有 acme.sh 返回 0' "$rc" '0'
[[ -f $ACME_HOME/.oneghost-provenance ]] && ok '生成来源记录文件' || bad '缺少来源记录文件'
prov=$(cat "$ACME_HOME/.oneghost-provenance" 2>/dev/null)
has '来源记录版本' "$prov" 'ACME_VERSION=2.0.0'
has '来源记录哈希' "$prov" 'ACME_SHA256='
has '版本过旧时告警' "$(cat "$LOG")" '版本过旧'
hasnt '复用时没有重新下载' "$(cat "$LOG")" '安装 acme.sh（下载到本地后执行'

: >"$LOG"
OPT[force_reinstall_acme]=1
( https_install_acme '' >/dev/null 2>&1 ); rc=$?
eq '显式强制重装返回 0' "$rc" '0'
has '强制重装确实重新安装' "$(cat "$LOG")" '安装 acme.sh（下载到本地后执行'
OPT=()

echo '== 6) 单文件兜底同样校验哈希 =='
rm -rf "$SRC_CACHE_DIR" "$ACME_HOME"; mkdir -p "$SRC_CACHE_DIR" "$ACME_HOME"
SINGLE_HASH=1111111111111111111111111111111111111111111111111111111111111111
SDIR=$SRC_CACHE_DIR/acme.sh-single-${SINGLE_HASH:0:12}
mkdir -p "$SDIR"
cp -f "$TMP/fake/acme.sh-9.9.9/acme.sh" "$SDIR/acme.sh"
real_single=$(sha256_of "$SDIR/acme.sh")
ACME_TARBALL_SHA256=$WRONG
ACME_SINGLE_SHA256=$SINGLE_HASH
mirror_download() { return 1; }
_https_try_urls() { [[ $1 == *acme.sh-single* ]]; }
: >"$LOG"
( https_install_acme '' >/dev/null 2>&1 ); rc=$?
eq '单文件哈希不符也中止' "$rc" '1'
has '单文件哈希不符有明确提示' "$(cat "$LOG")" 'acme.sh 单文件 SHA256 校验不通过'
[[ -f $SDIR/acme.sh ]] && bad '单文件校验失败后坏缓存仍残留' || ok '单文件校验失败后已删除坏缓存'

# 校验失败会删掉坏副本；重新放回正确文件并按真实哈希命名，才应当安装成功
SDIR=$SRC_CACHE_DIR/acme.sh-single-${real_single:0:12}
mkdir -p "$SDIR"
cp -f "$TMP/fake/acme.sh-9.9.9/acme.sh" "$SDIR/acme.sh"
ACME_SINGLE_SHA256=$real_single
: >"$LOG"
( https_install_acme '' >/dev/null 2>&1 ); rc=$?
eq '单文件哈希一致时安装成功' "$rc" '0'
[[ -x $ACME_HOME/acme.sh ]] && ok '单文件安装后 acme.sh 可执行' || bad '单文件安装后未找到 acme.sh'

echo '== 7) 同步工具离线自检 =='
if bash "$ROOT/tools/sync-acme.sh" --check >"$TMP/check.out" 2>&1; then
    ok 'tools/sync-acme.sh --check 通过'
else
    bad "tools/sync-acme.sh --check 失败：$(tr '\n' ' ' <"$TMP/check.out")"
fi
if bash "$ROOT/tools/sync-acme.sh" --help >/dev/null 2>&1; then ok '--help 可用'; else bad '--help 不可用'; fi

echo '== 8) vendor 归档必须能进仓库 =='
if command -v git >/dev/null 2>&1 && git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    if git -C "$ROOT" check-ignore -q "vendor/$(basename "$TARBALL")"; then
        bad 'vendor 归档被 .gitignore 忽略'
    else
        ok 'vendor 归档未被 .gitignore 忽略'
    fi
else
    ok '非 git 环境，跳过 .gitignore 检查'
fi

echo '== 9) --outdated：0=已最新 / 1=有新版 / 2=查询失败 =='
STUB=$TMP/bin; mkdir -p "$STUB"
cat > "$STUB/curl" <<'CURL'
#!/bin/sh
printf '%s\n' "${FAKE_TAGS_JSON:-}"
exit "${FAKE_CURL_RC:-0}"
CURL
printf '#!/bin/sh\nexit 1\n' > "$STUB/git"
chmod +x "$STUB/curl" "$STUB/git"
run_outdated() {
    FAKE_TAGS_JSON=$1 FAKE_CURL_RC=${2:-0} \
        PATH="$STUB:$PATH" bash "$ROOT/tools/sync-acme.sh" --outdated 2>&1
}

# 当前固定版本从 vendor/acme.sh.version 动态读取，不要硬编码 tag：
# 每次同步 acme.sh 都会改这个文件，硬编码会让测试在同步后误报失败
# （实测把 v3.1.6 写死后，升到 v3.1.7 就有 3 项挂掉）。
_cur_tag=$(sed -n 's/^ACME_VENDOR_TAG="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' \
    "$ROOT/vendor/acme.sh.version" 2>/dev/null | head -n1)
[[ -n $_cur_tag ]] || die '测试前置失败：读不到 vendor/acme.sh.version 的 tag' 2>/dev/null || true
_older_tag='v0.0.1'      # 比任何已发布 tag 都旧，保证「本地更新」的判断成立
_newer_tag='v99.99.99'   # 比当前高得多，保证稳定判定为「有新版」

out=$(run_outdated "[{\"name\":\"$_cur_tag\"},{\"name\":\"$_newer_tag\"}]"); rc=$?
eq '有新版返回 1' "$rc" '1'
has '提示新版本 tag' "$out" "$_newer_tag"
has '给出升级命令' "$out" "sync-acme.sh --tag $_newer_tag"

out=$(run_outdated "[{\"name\":\"$_cur_tag\"},{\"name\":\"$_older_tag\"}]"); rc=$?
eq '已最新返回 0' "$rc" '0'
has '明确输出已最新' "$out" '已是最新'

out=$(run_outdated '[{"name":"v3.1.0"}]'); rc=$?
eq '本地版本更高时不报 outdated' "$rc" '0'
has '说明本地高于上游' "$out" '高于上游最新 tag'

out=$(run_outdated '' 22); rc=$?
eq '查询失败返回 2' "$rc" '2'
has '查询失败给出原因' "$out" '无法获取 GitHub 最新 tag'

PATH="$STUB:$PATH" bash "$ROOT/tools/sync-acme.sh" --outdated --tag v3.1.6 >/dev/null 2>&1
eq '--outdated 与 --tag 互斥' "$?" '2'

echo '== 10) 同 tag / 同哈希时不重写固定文件 =='
SYNC_REPO=$TMP/sync-repo
mkdir -p "$SYNC_REPO/tools" "$SYNC_REPO/config"
cp "$ROOT/tools/sync-acme.sh" "$SYNC_REPO/tools/"
cp "$ROOT/config/mirrors.conf" "$SYNC_REPO/config/"
cp -a "$VENDOR" "$SYNC_REPO/vendor"
tag_cur=$(sed -n 's/^ACME_VENDOR_TAG="\(.*\)"$/\1/p' "$SYNC_REPO/vendor/acme.sh.version" | head -n1)
before=$(stat -c '%y %n' \
    "$SYNC_REPO/vendor/$(basename "$TARBALL")" "$SYNC_REPO/vendor/acme.sh" \
    "$SYNC_REPO/vendor/acme.sh.version" "$SYNC_REPO/config/mirrors.conf")
out=$(PATH="$STUB:$PATH" bash "$SYNC_REPO/tools/sync-acme.sh" \
    --tag "$tag_cur" --tarball "$SYNC_REPO/vendor/$(basename "$TARBALL")" 2>&1); rc=$?
eq '同内容同步返回 0' "$rc" '0'
has '明确说明内容未变化' "$out" '内容未变化'
has '说明固定文件未重写' "$out" '未重写'
after=$(stat -c '%y %n' \
    "$SYNC_REPO/vendor/$(basename "$TARBALL")" "$SYNC_REPO/vendor/acme.sh" \
    "$SYNC_REPO/vendor/acme.sh.version" "$SYNC_REPO/config/mirrors.conf")
if [[ $before == "$after" ]]; then
    ok '归档 / 单文件 / 元数据 / mirrors.conf 的 mtime 均未变化'
else
    bad "同内容同步仍改写了文件：$(printf '%s' "$after" | tr '\n' ' ')"
fi

echo '== 11) 同步时一并更新散布的版本引用 =='
# 版本号除了 mirrors.conf，还散落在 lib/ 的兜底默认值与文档示例里。
# 只改 conf 会让这些地方悄悄停在旧版本——而兜底值仅在 mirrors.conf 未加载时
# 生效，出问题极难定位。这里验证同步函数确实覆盖了它们。
eval "$(sed -n '/^_sync_version_refs()/,/^}/p' "$ROOT/tools/sync-acme.sh")"
FAKE=$TMP/verrefs; mkdir -p "$FAKE/lib" "$FAKE/docs" "$FAKE/vendor"
# 该函数按 $ROOT 拼文件路径：测试期间临时指向假目录，结束后还原
_REAL_ROOT=$ROOT
ROOT=$FAKE
say() { :; }
printf 'ACME_TARBALL_URL=${ACME_TARBALL_URL:-https://x/tar.gz/refs/tags/v0.0.1}\n' >"$FAKE/lib/https.sh"
printf 'x="https://x/tar.gz/refs/tags/v0.0.1"\n' >"$FAKE/lib/mirror.sh"
printf '| acme.sh | [GitHub v0.0.1](https://x/v0.0.1) |\n' >"$FAKE/README.md"
printf 'tag `v0.0.1`（commit `%s`）归档 SHA256 `%s…%s`\n' \
    '0000000000000000000000000000000000000000' '00000000' '000000' >"$FAKE/docs/verification-log.md"
printf 'bash tools/sync-acme.sh --tag v0.0.1\n' >"$FAKE/vendor/README.md"
NEWSHA='abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789'
_sync_version_refs 'v9.9.9' '1111111111111111111111111111111111111111' "$NEWSHA" "$NEWSHA" 'v0.0.1'
# 兜底默认值必须跟着改（本文件签名：has <名称> <内容> <子串>）
has 'lib/https.sh 兜底值已更新' "$(cat "$FAKE/lib/https.sh")" 'tags/v9.9.9'
has 'lib/mirror.sh 兜底值已更新' "$(cat "$FAKE/lib/mirror.sh")" 'tags/v9.9.9'
has 'README 版本引用已更新' "$(cat "$FAKE/README.md")" 'v9.9.9'
has '文档 tag 已更新' "$(cat "$FAKE/docs/verification-log.md")" 'v9.9.9'
has '文档 commit 已更新' "$(cat "$FAKE/docs/verification-log.md")" '1111111111111111111111111111111111111111'
has '文档 SHA256 摘要已更新' "$(cat "$FAKE/docs/verification-log.md")" 'abcdef01…456789'
has 'vendor/README 示例已更新' "$(cat "$FAKE/vendor/README.md")" 'v9.9.9'
# 旧版本不得残留（eq <名称> <实际> <期望>）
eq '无旧版本残留' "$(grep -rl 'v0\.0\.1' "$FAKE" 2>/dev/null | wc -l | tr -d ' ')" '0'
# 同 tag 时不做无谓改写
before=$(cat "$FAKE/lib/https.sh")
_sync_version_refs 'v9.9.9' '1111111111111111111111111111111111111111' "$NEWSHA" "$NEWSHA" 'v9.9.9'
eq '同 tag 时文件不变' "$(cat "$FAKE/lib/https.sh")" "$before"
ROOT=$_REAL_ROOT

printf '\n合计：%d 通过 / %d 失败\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
