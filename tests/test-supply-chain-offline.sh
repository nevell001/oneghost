#!/usr/bin/env bash
# ===========================================================================
# 离线回归：下载供应链校验（根权限执行的内容必须有固定哈希）
# ---------------------------------------------------------------------------
# 锁死三件事：
#   1) 清单内 Nginx 版本都能解析到 64 位 SHA256，未知版本可回落 NGINX_SHA256；
#   2) Nginx 未配置哈希时默认拒绝编译；
#   3) MariaDB repo_setup 固定哈希、JDK 校验默认开启。
# 用法：bash tests/test-supply-chain-offline.sh
# ===========================================================================
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/config/versions.conf"
# shellcheck disable=SC1091
. "$ROOT/config/mirrors.conf"
# shellcheck disable=SC1091
. "$ROOT/config/runtimes.conf"
# shellcheck disable=SC1091
. "$ROOT/lib/nginx.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }
rx()  { if [[ $2 =~ $3 ]]; then ok "$1"; else bad "$1（实际 '$2' 不匹配 $3）"; fi; }

echo '== 1) Nginx 源码包哈希 =='
rx '1.30.6 哈希是 64 位十六进制' "$NGINX_SHA256_1_30_6" '^[0-9a-f]{64}$'
rx '1.31.8 哈希是 64 位十六进制' "$NGINX_SHA256_1_31_8" '^[0-9a-f]{64}$'
eq '1.30.6 按版本解析' "$(nginx_sha256_for 1.30.6)" "$NGINX_SHA256_1_30_6"
eq '1.31.8 按版本解析' "$(nginx_sha256_for 1.31.8)" "$NGINX_SHA256_1_31_8"
eq '清单内版本互不相同' "$([[ $NGINX_SHA256_1_30_6 != "$NGINX_SHA256_1_31_8" ]] && printf yes)" 'yes'
eq '未知版本无兜底时解析失败' "$(nginx_sha256_for 9.9.9 >/dev/null 2>&1; printf '%s' "$?")" '1'
NGINX_SHA256=deadbeef
eq '未知版本回落 NGINX_SHA256' "$(nginx_sha256_for 9.9.9)" 'deadbeef'
unset NGINX_SHA256

echo '== 2) 默认拒绝无哈希源码 =='
eq 'Nginx 校验缺失即拒绝' "$NGINX_DOWNLOAD_CHECKSUM_REQUIRED" 'yes'

echo '== 3) 其他 root 级下载 =='
rx 'MariaDB repo_setup 固定哈希' "$MARIADB_SETUP_SHA256" '^[0-9a-f]{64}$'
eq 'JDK 校验默认开启' "$JDK_VERIFY_CHECKSUM" 'yes'
eq 'Node 校验保持开启' "$NODE_VERIFY_CHECKSUM" 'yes'
eq 'Maven 校验保持开启' "$MAVEN_VERIFY_CHECKSUM" 'yes'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
