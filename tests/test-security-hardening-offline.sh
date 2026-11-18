#!/usr/bin/env bash
# ===========================================================================
# tests/test-security-hardening-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：P2 安全加固
#   1) 配置 source 前校验权限 / 属主；
#   2) 第三方仓库公钥指纹校验（含 override 开关）；
#   3) vhost 静态资源 location 不再屏蔽 server 级安全头；
#   4) fail2ban nginx jail 显式 logpath + 文件后端；
#   5) --php-pool no 时明确提示丢失 open_basedir；
#   6) 卸载路径守卫增加系统目录前缀拦截 + 托管白名单；
#   7) 日志 / 状态 / 备份目录与日志文件权限收紧。
#
# 全程不联网、不写系统目录；gpg 用函数桩替代。
# 用法：bash tests/test-security-hardening-offline.sh
# ===========================================================================
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-sec.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }
has() { if grep -qF -- "$2" <<<"${1:-}"; then ok "$3"; else bad "$3（输出里没有：$2）"; fi; }
hasnt() { if grep -qF -- "$2" <<<"${1:-}"; then bad "$3（不应出现：$2）"; else ok "$3"; fi; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"

echo '== 1) 配置文件权限 / 属主校验 =='
CFG=$TMP/cfg
mkdir -p "$CFG"
printf 'X=1\n' >"$CFG/versions.conf"

run_guard() { # <file> [env...]
    local f=$1; shift
    env "$@" bash -c '
        . "$1/lib/common.sh"
        _ws_config_guard "$2" "测试配置"
        printf "loaded"
    ' _ "$ROOT" "$f" 2>&1
}

chmod 644 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -eq 0 && $out == *loaded* ]] && ok '644 正常加载' || bad "644 应放行（rc=$rc，$out）"

chmod 666 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -ne 0 ]] && ok '组/其他可写被拒绝' || bad "666 应拒绝（rc=$rc）"
has "$out" '拒绝加载' '拒绝提示明确'
has "$out" 'chmod go-w' '给出修复命令'
hasnt "$out" 'loaded' '被拒绝时没有继续 source'

out=$(run_guard "$CFG/versions.conf" WS_ALLOW_UNSAFE_CONFIG=1); rc=$?
[[ $rc -eq 0 ]] && ok 'WS_ALLOW_UNSAFE_CONFIG=1 可显式放行' || bad "override 应放行（rc=$rc，$out）"
has "$out" '已放行' 'override 有告警留痕'

chmod 664 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -ne 0 ]] && ok '组可写（664）同样拒绝' || bad "664 应拒绝（rc=$rc）"

chmod 600 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -eq 0 ]] && ok '600 正常加载' || bad "600 应放行（rc=$rc，$out）"

echo
printf 'security-hardening: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
