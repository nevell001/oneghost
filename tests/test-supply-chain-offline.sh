#!/usr/bin/env bash
# ===========================================================================
# 离线回归：下载供应链校验（根权限执行的内容必须有固定哈希）
# ---------------------------------------------------------------------------
# 锁死四件事：
#   1) 清单内 Nginx 版本都能解析到 64 位 SHA256，未知版本可回落 NGINX_SHA256；
#   2) Nginx 未配置哈希时默认拒绝编译；
#   3) MariaDB repo_setup / acme.sh 固定哈希，缺失或格式非法直接拒绝；
#   4) tar 归档成员路径安全，含绝对路径 / .. 的归档不会进入解包流程。
# 用法：bash tests/test-supply-chain-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-supply.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/config/versions.conf"
# shellcheck disable=SC1091
. "$ROOT/config/mirrors.conf"
# shellcheck disable=SC1091
. "$ROOT/config/runtimes.conf"
# shellcheck disable=SC1091
. "$ROOT/lib/nginx.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/db.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/https.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/mirror.sh"

OG_LOG=$TMP/ws.log; : >"$OG_LOG"
SRC_CACHE_DIR=$TMP/src; mkdir -p "$SRC_CACHE_DIR"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }
rx()  { if [[ $2 =~ $3 ]]; then ok "$1"; else bad "$1（实际 '$2' 不匹配 $3）"; fi; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未出现：$2）" ;; esac; }

echo '== 1) Nginx 源码包哈希 =='
rx '1.30.9 哈希是 64 位十六进制' "$NGINX_SHA256_1_30_9" '^[0-9a-f]{64}$'
rx '1.31.11 哈希是 64 位十六进制' "$NGINX_SHA256_1_31_11" '^[0-9a-f]{64}$'
eq '1.30.9 按版本解析' "$(nginx_sha256_for 1.30.9)" "$NGINX_SHA256_1_30_9"
eq '1.31.11 按版本解析' "$(nginx_sha256_for 1.31.11)" "$NGINX_SHA256_1_31_11"
eq '默认版本有对应哈希' "$(nginx_sha256_for "$NGINX_VERSION_DEFAULT")" "$NGINX_SHA256_1_30_9"
eq 'mainline 版本有对应哈希' "$(nginx_sha256_for "$NGINX_MAINLINE")" "$NGINX_SHA256_1_31_11"
eq '版本选项都可解析出哈希' \
   "$(for v in $NGINX_VERSION_CHOICES; do nginx_sha256_for "$v" >/dev/null || printf 'missing:%s ' "$v"; done)" ''
# 旧版本键保留：已装 1.30.7 / 1.31.9 的机器 upgrade 时仍要能核对
rx '1.30.7 哈希是 64 位十六进制' "$NGINX_SHA256_1_30_7" '^[0-9a-f]{64}$'
rx '1.31.9 哈希是 64 位十六进制' "$NGINX_SHA256_1_31_9" '^[0-9a-f]{64}$'
eq '1.30.7 按版本解析' "$(nginx_sha256_for 1.30.7)" "$NGINX_SHA256_1_30_7"
eq '1.31.9 按版本解析' "$(nginx_sha256_for 1.31.9)" "$NGINX_SHA256_1_31_9"
uniq_sha=$(printf '%s\n' "$NGINX_SHA256_1_30_8" "$NGINX_SHA256_1_31_10" \
    "$NGINX_SHA256_1_30_7" "$NGINX_SHA256_1_31_9" | sort -u | wc -l | tr -d ' ')
eq '清单内版本哈希互不相同' "$uniq_sha" '4'
eq '未知版本无兜底时解析失败' "$(nginx_sha256_for 9.9.9 >/dev/null 2>&1; printf '%s' "$?")" '1'
NGINX_SHA256=deadbeef
eq '未知版本回落 NGINX_SHA256' "$(nginx_sha256_for 9.9.9)" 'deadbeef'
unset NGINX_SHA256

echo '== 2) 默认拒绝无哈希源码 =='
eq 'Nginx 校验缺失即拒绝' "$NGINX_DOWNLOAD_CHECKSUM_REQUIRED" 'yes'

echo '== 3) 其他 root 级下载 =='
rx 'MariaDB repo_setup 固定哈希' "$MARIADB_SETUP_SHA256" '^[0-9a-f]{64}$'
rx 'acme tarball 固定哈希' "$ACME_TARBALL_SHA256" '^[0-9a-f]{64}$'
rx 'acme 单文件固定哈希' "$ACME_SINGLE_SHA256" '^[0-9a-f]{64}$'
eq 'JDK 校验默认开启' "$JDK_VERIFY_CHECKSUM" 'yes'
eq 'Node 校验保持开启' "$NODE_VERIFY_CHECKSUM" 'yes'
eq 'Maven 校验保持开启' "$MAVEN_VERIFY_CHECKSUM" 'yes'

echo '== 4) 空哈希 / 非法哈希必须失败 =='
printf 'payload\n' > "$TMP/payload"
out=$( ( _https_verify_sha256 "$TMP/payload" '' '测试包' ) 2>&1 ); rc=$?
eq '空哈希退出码为 1' "$rc" '1'
has "$out" '未配置 SHA256' 'acme 空哈希有明确提示'
out=$( ( _https_verify_sha256 "$TMP/payload" 'deadbeef' '测试包' ) 2>&1 ); rc=$?
eq '非法哈希退出码为 1' "$rc" '1'
has "$out" '格式非法' 'acme 非法哈希有明确提示'

out=$( ( db_verify_mariadb_setup "$TMP/payload" '' ) 2>&1 ); rc=$?
eq 'MariaDB 空哈希退出码为 1' "$rc" '1'
has "$out" 'MARIADB_SETUP_SHA256 未配置' 'MariaDB 空哈希有明确提示'
out=$( ( db_verify_mariadb_setup "$TMP/payload" 'deadbeef' ) 2>&1 ); rc=$?
eq 'MariaDB 非法哈希退出码为 1' "$rc" '1'
has "$out" '格式非法' 'MariaDB 非法哈希有明确提示'
out=$( ( db_verify_mariadb_setup "$TMP/payload" '0000000000000000000000000000000000000000000000000000000000000000' ) 2>&1 ); rc=$?
eq 'MariaDB 哈希不匹配退出码为 1' "$rc" '1'
has "$out" '校验不通过' 'MariaDB 哈希不匹配有明确提示'
printf 'payload\n' > "$TMP/payload"
good=$(sha256sum -- "$TMP/payload" | awk '{print $1}')
( db_verify_mariadb_setup "$TMP/payload" "$good" ) >/dev/null 2>&1
eq 'MariaDB 哈希一致时通过' "$?" '0'

echo '== 5) tar 成员路径校验 =='
printf 'ok\n' > "$TMP/safe.txt"
tar czf "$TMP/safe.tar.gz" -C "$TMP" safe.txt
ws_tar_validate "$TMP/safe.tar.gz"; eq '普通归档通过' "$?" '0'
tar czf "$TMP/parent.tar.gz" -C "$TMP" --transform='s,^,../,' safe.txt 2>/dev/null
ws_tar_validate "$TMP/parent.tar.gz"; eq '拒绝 .. 成员' "$?" '1'
tar czf "$TMP/abs.tar.gz" -C "$TMP" --transform='s,^,/,' safe.txt 2>/dev/null
ws_tar_validate "$TMP/abs.tar.gz"; eq '拒绝绝对路径成员' "$?" '1'
printf 'not a tar\n' > "$TMP/broken.tar.gz"
ws_tar_validate "$TMP/broken.tar.gz"; eq '损坏归档返回 2' "$?" '2'

# 不依赖宿主 umask / 属主的成员：导入包在目标机重新打包时常见
# `--owner=0 --group=0 --numeric-owner`，属主列变成 0/0。
# 校验只看权限位首字符，不应受属主列影响。
tar czf "$TMP/zeros.tar.gz" --owner=0 --group=0 --numeric-owner -C "$TMP" safe.txt
ws_tar_validate "$TMP/zeros.tar.gz"; eq '数字属主归档通过' "$?" '0'
tar czf "$TMP/ustar.tar.gz" --format=ustar --owner=0 --group=0 -C "$TMP" safe.txt
ws_tar_validate "$TMP/ustar.tar.gz"; eq 'ustar 格式归档通过' "$?" '0'
# 名字含空格：按空格切分会把名字截断，校验形同虚设（历史坑）
mkdir -p "$TMP/spaced"
printf 'ok\n' > "$TMP/spaced/file with spaces.txt"
tar czf "$TMP/spaced.tar.gz" -C "$TMP/spaced" 'file with spaces.txt'
ws_tar_validate "$TMP/spaced.tar.gz"; eq '名字含空格的归档通过' "$?" '0'

# _tar_member_type 必须是函数局部变量：漏了 local 会把上一轮的值留在全局，
# 影响后续调用（实测修复前调用结束后全局可见 '-'）。
_tar_member_type='SENTINEL'
ws_tar_validate "$TMP/safe.tar.gz"
eq '_tar_member_type 未泄漏到全局' "${_tar_member_type:-}" 'SENTINEL'
unset _tar_member_type

# 成员类型策略：普通文件 / 目录 / 包内相对链接 / 硬链接允许；
# 绝对路径链接、设备、FIFO 拒绝。
# 允许相对链接是必须的：Node.js 官方包就用 bin/npm -> ../lib/node_modules/...
# 提供命令入口（实测 24.22.3 有 3 个）。一律拒绝会让正常安装包过不去。
mkdir -p "$TMP/members"
printf 'ok\n' > "$TMP/members/file.txt"
ln -sf file.txt "$TMP/members/link.txt"
ln -f "$TMP/members/file.txt" "$TMP/members/hard.txt"
mkfifo "$TMP/members/pipe"
tar czf "$TMP/symlink.tar.gz" -C "$TMP/members" file.txt link.txt
ws_tar_validate "$TMP/symlink.tar.gz"; eq '包内相对符号链接允许' "$?" '0'
tar czf "$TMP/hardlink.tar.gz" -C "$TMP/members" file.txt hard.txt
ws_tar_validate "$TMP/hardlink.tar.gz"; eq '硬链接允许' "$?" '0'
tar czf "$TMP/fifo.tar.gz" -C "$TMP/members" file.txt pipe
ws_tar_validate "$TMP/fifo.tar.gz"; eq '拒绝 FIFO 成员' "$?" '1'
tar czf "$TMP/dir-ok.tar.gz" -C "$TMP/members" file.txt
ws_tar_validate "$TMP/dir-ok.tar.gz"; eq '普通文件归档仍通过' "$?" '0'

# 绝对路径符号链接必须拒绝：可指向 /etc/passwd 等包外任意位置
mkdir -p "$TMP/evil"
printf 'x\n' > "$TMP/evil/f.txt"
ln -sf /etc/passwd "$TMP/evil/esc"
tar czf "$TMP/abslink.tar.gz" -C "$TMP/evil" f.txt esc 2>/dev/null
ws_tar_validate "$TMP/abslink.tar.gz"; eq '拒绝绝对路径符号链接' "$?" '1'

echo '== 6) Nginx 遇到不安全归档不编译 =='
mkdir -p "$TMP/nginx-src/nginx-9.9.9"
printf '#!/bin/sh\nexit 0\n' > "$TMP/nginx-src/nginx-9.9.9/configure"
tar czf "$SRC_CACHE_DIR/nginx-9.9.9.tar.gz" -C "$TMP/nginx-src" \
    --transform='s,^,../,' nginx-9.9.9 2>/dev/null
NGINX_SHA256_9_9_9=$(sha256sum -- "$SRC_CACHE_DIR/nginx-9.9.9.tar.gz" | awk '{print $1}')
out=$(nginx_compile 9.9.9 2>&1); rc=$?
eq 'Nginx 不安全归档退出码为 1' "$rc" '1'
has "$out" '绝对路径或 .. 成员' 'Nginx 明确拒绝不安全成员'
[[ ! -e $SRC_CACHE_DIR/nginx-9.9.9 ]] && ok '未解包不安全归档' || bad '不安全归档仍被解包'
[[ ! -f $SRC_CACHE_DIR/nginx-9.9.9.tar.gz ]] && ok '已删除不安全缓存' || bad '不安全缓存仍残留'

echo '== 7) mirror_download 拒绝不安全 / 损坏的 tarball =='
progress_supported() { return 1; }
_ws_http_size() { printf '0'; }
_ws_run_capture() { "$@"; }
# mirror_download 会直接调用 curl；离线自检不能依赖宿主机安装 curl。
# 这里只实现 file:// 复制，覆盖安全 / 不安全 / 损坏归档三条路径。
curl() {
    local -a args=("$@")
    local i=0 out='' url='' a=''
    while ((i < ${#args[@]})); do
        a=${args[i]}
        case $a in
            -o) i=$((i + 1)); out=${args[i]:-} ;;
            --retry|--retry-delay|--connect-timeout|--max-time) i=$((i + 1)) ;;
            -*) ;;
            *) url=$a ;;
        esac
        i=$((i + 1))
    done
    [[ $url == file://* ]] || return 22
    [[ -n $out ]] || return 0
    [[ -f ${url#file://} ]] || return 22
    cp -- "${url#file://}" "$out"
}
mirror_candidates() { printf 'file://%s\n' "$MIRROR_TEST_CAND"; }
MIRROR_DOWNLOAD_RETRY=0
MIRROR_DOWNLOAD_TIMEOUT=10
MIRROR_TEST_CAND=$TMP/safe.tar.gz
mirror_download test "$TMP/download-safe.tar.gz" '安全归档' >/dev/null 2>&1
eq '安全 tarball 接受' "$?" '0'
MIRROR_TEST_CAND=$TMP/parent.tar.gz
mirror_download test "$TMP/download-bad.tar.gz" '不安全归档' >/dev/null 2>&1
eq '不安全 tarball 拒绝' "$?" '1'
[[ ! -f $TMP/download-bad.tar.gz ]] && ok '不安全候选未落盘' || bad '不安全候选仍落盘'
MIRROR_TEST_CAND=$TMP/broken.tar.gz
mirror_download test "$TMP/download-broken.tar.gz" '损坏归档' >/dev/null 2>&1
eq '损坏 tarball 拒绝' "$?" '1'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
