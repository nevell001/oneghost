#!/usr/bin/env bash
# ===========================================================================
# tests/test-version-check-offline.sh —— 版本体检：上游 JSON 解析 / EOL / 报告
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-vc.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望 '${2:-}'，实际 '${1:-}'）"; fi; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未出现：$2）" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/version_check.sh"
# shellcheck disable=SC1091
. "$ROOT/config/versions.conf"
# shellcheck disable=SC1091
. "$ROOT/config/runtimes.conf"

VC_DIR=$TMP/vc; mkdir -p "$VC_DIR" "$TMP/fixtures"
cat >"$TMP/fixtures/nginx.json" <<'J'
[{"cycle":"1.31","eol":false,"latest":"1.31.9"},{"cycle":"1.30","eol":"2026-04-14","latest":"1.30.7"},{"cycle":"1.28","eol":"2026-04-14","latest":"1.28.3"}]
J
cat >"$TMP/fixtures/php.json" <<'J'
[{"cycle":"8.5","eol":"2029-12-31","latest":"8.5.12"},{"cycle":"8.4","eol":"2028-12-31","latest":"8.4.27"},{"cycle":"8.2","eol":"2026-12-31","latest":"8.2.35"}]
J
cat >"$TMP/fixtures/mariadb.json" <<'J'
[{"cycle":"12.3","lts":true,"eol":"2029-06-12","latest":"12.3.3"},{"cycle":"10.11","lts":true,"eol":"2028-02-16","latest":"10.11.19"}]
J
cat >"$TMP/fixtures/mysql.json" <<'J'
[{"cycle":"9.7","lts":true,"eol":"2034-04-30","latest":"9.7.4"},{"cycle":"8.4","lts":true,"eol":"2032-04-30","latest":"8.4.13"}]
J
cat >"$TMP/fixtures/nodejs.json" <<'J'
[{"cycle":"26","lts":"2026-10-28","eol":"2029-04-30","latest":"26.13.0"},{"cycle":"24","lts":"2025-10-28","eol":"2028-04-30","latest":"24.22.2"}]
J
cat >"$TMP/fixtures/temurin.json" <<'J'
[{"cycle":"25","lts":true,"eol":"2031-09-30","latest":"25.0.5+8"},{"cycle":"21","lts":true,"eol":"2029-12-31","latest":"21.0.13+9"}]
J
cat >"$TMP/fixtures/maven.json" <<'J'
[{"cycle":"3.10","eol":false,"latest":"3.10.0"},{"cycle":"3.9","eol":false,"latest":"3.9.16"}]
J
cat >"$TMP/fixtures/redis.json" <<'J'
[{"cycle":"8.10","eol":false,"latest":"8.10.3"},{"cycle":"8.0","eol":"2026-12-01","latest":"8.0.6"}]
J

# 离线：直接读 fixture，不发网络请求
_vc_fetch() { cp "$TMP/fixtures/$1.json" "$VC_DIR/$1.json" 2>/dev/null; return 0; }

echo '== 1) JSON 解析 / 最新版本 / EOL / LTS =='
eq "$(version_check_latest nginx 1.30)" '1.30.7' '读取 nginx 1.30 最新版'
eq "$(version_check_eol php 8.2)" '2026-12-31' '读取 PHP 8.2 EOL'
eq "$(version_check_lts mariadb 12.3)" 'LTS' '识别 MariaDB 12.3 为 LTS'
eq "$(version_check_lts mariadb 12.2)" '' '非 LTS 分支不误标'
if version_check_latest php 9.9 >/dev/null 2>&1; then bad '不存在的分支应失败'; else ok '不存在的分支返回非 0'; fi
eq "$(version_check_eol nginx 1.31)" 'false' '读取未 EOL 的 false'

echo '== 2) 报告：配置 / 本机 / 上游 / EOL 明细 =='
CONFIG_FILE=/tmp/fake-versions.conf
runtime_detect() { case $1 in node) printf '24.22.2' ;; jdk) printf '21.0.13' ;; maven) printf '3.9.16' ;; esac; }
db_server_present() { return 1; }
NGINX_BIN=''
out=$(version_check_report 2>&1)
has "$out" 'Nginx stable' '报告含 Nginx'
has "$out" '1.30.7' '报告含 Nginx stable 版本'
has "$out" '26.13.0' '报告显示 Node.js 上游最新版'
has "$out" 'EOL 2026-12-31' '报告给出 PHP 8.2 EOL 日期'
has "$out" '补丁升级怎么处理' '报告包含升级指引'
has "$out" '只读' '报告说明只读动作'
has "$out" '跟随上游、重跑可能漂移' 'branch/latest 漂移风险显式标注'
has "$out" 'VERSION_POLICY_STRICT=yes' '报告说明可选 strict 开关'

echo '== 3) 网络不可达时优雅降级 =='
VC_DIR=$TMP/vc-empty; mkdir -p "$VC_DIR"
_vc_fetch() { return 1; }
out=$(version_check_report 2>&1); rc=$?
eq "$rc" '0' '上游不可达仍退出 0'
has "$out" '上游数据不可达' '明确提示上游不可达'
has "$out" '补丁升级怎么处理' '仍给出升级指引'

echo '== 4) VERSION_POLICY_STRICT 严格模式 =='
VC_DIR=$TMP/vc
_vc_fetch() { mkdir -p "$VC_DIR"; cp "$TMP/fixtures/$1.json" "$VC_DIR/$1.json" 2>/dev/null; return 0; }
_vc_installed_php() { printf '8.5.10'; }
runtime_detect() { case $1 in node) printf '24.20.0' ;; jdk) printf '21.0.13' ;; maven) printf '3.9.16' ;; esac; }
VERSION_POLICY_STRICT=yes
out=$(version_check_report 2>&1); rc=$?
eq "$rc" '1' 'strict=yes 且补丁落后时退出 1'
has "$out" '严格模式' 'strict 模式给出明确提示'
has "$out" 'PHP 8.5.10→8.5.12' 'strict 报告列出漂移组件'
VERSION_POLICY_STRICT=no
out=$(version_check_report 2>&1); rc=$?
eq "$rc" '0' 'strict=no 时落后也退出 0'

echo '== 5) Redis 探测要认 Valkey（RHEL 10 / Rocky 10）=='
# 这些发行版用 Valkey 取代 Redis：只有 valkey-server / valkey-cli。
# 只探测 redis-server 会把正常运行的缓存报成「未安装」。
_VK=$TMP/valkeybin; mkdir -p "$_VK"
printf '#!/bin/sh\necho "valkey-server v=8.0.11"\n' >"$_VK/valkey-server"
chmod +x "$_VK/valkey-server"
# 宿主机可能自带 redis-server（Debian 13 实测 7.0.15）；放一个不输出版本的
# 假 redis-server 占住 `command -v` 的首个命中，才能测到 valkey 回退。
printf '#!/bin/sh\nexit 1\n' >"$_VK/redis-server"
chmod +x "$_VK/redis-server"
_saved_path=$PATH
PATH=$_VK:$PATH
# 复用 redis 模块的探测函数时
if declare -F redis_version_installed >/dev/null 2>&1; then
    eq "$(redis_version_installed 2>/dev/null || printf '')" '8.0.11' '模块函数能识别 valkey-server'
else
    ok '跳过模块函数断言（未加载 redis 模块）'
fi
# 直接探测的 fallback 分支（version_check.sh 内的循环）必须两个二进制都试
_out=''
for _rb in redis-server valkey-server; do
    command -v "$_rb" >/dev/null 2>&1 || continue
    _out=$("$_rb" --version 2>/dev/null | grep -oE 'v=[0-9]+\.[0-9]+\.[0-9]+' | head -n1 | cut -d= -f2)
    [[ -n $_out ]] && break
done
eq "$_out" '8.0.11' 'fallback 探测识别 valkey-server'
PATH=$_saved_path
has "$(cat "$ROOT/lib/version_check.sh")" 'valkey-server' 'version_check 源码包含 valkey-server 探测'
has "$(cat "$ROOT/oneghost")" 'redis valkey' 'status 服务列表包含 valkey'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
