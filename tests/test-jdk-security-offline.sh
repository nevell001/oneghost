#!/usr/bin/env bash
# ===========================================================================
# tests/test-jdk-security-offline.sh —— JDK 安全基线告警
# ---------------------------------------------------------------------------
# 不联网、不需要 root、不写系统目录；用临时目录模拟 /usr/local/jdk。
# 覆盖：
#   1) 基线数据与架构 / CPU 指令集判定；
#   2) 托管 JDK 版本读取（标记文件 / java -version）与历史目录；
#   3) health 的 warn / ok / strict / 无基线 / 未安装 / 关闭；
#   4) JSON 与告警节流键；
#   5) 主入口、health、配置加载和 config 分组的接线。
#
# 用法：bash tests/test-jdk-security-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-jdk-security.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${2:-} == "${3:-}" ]]; then ok "$1"; else bad "$1（期望：${3:-}，实际：${2:-}）"; fi; }
has() { if grep -qF -- "$3" <<<"${2:-}"; then ok "$1"; else bad "$1（输出里没有：$3）"; fi; }
hasnt() { if grep -qF -- "$3" <<<"${2:-}"; then bad "$1（不应出现：$3）"; else ok "$1"; fi; }

# shellcheck source=/dev/null
. "$ROOT/config/security.conf"
# shellcheck source=/dev/null
. "$ROOT/lib/jdk_security.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/health.sh"

reset_health() {
    health_reset
    NOTIFY_CALLS=()
}

JDK_SECURITY_CHECK=yes
JDK_SECURITY_ALERT_LEVEL=warn
JDK_SECURITY_ARCH_OVERRIDE=x86_64
JDK_SECURITY_CPUINFO=$TMP/cpuinfo
RUNTIME_PREFIX=$TMP/rt
mkdir -p "$RUNTIME_PREFIX/jdk" "$TMP/cpuinfo.d"
printf 'processor\t: 0\nflags\t\t: avx512f avx512bw avx512vbmi bmi2\n' >"$JDK_SECURITY_CPUINFO"

setup_jdk() {
    local ver=$1 name=${2:-$1}
    mkdir -p "$RUNTIME_PREFIX/jdk/$name"
    printf '%s\n' "$ver" >"$RUNTIME_PREFIX/jdk/$name/.oneghost-version"
}

clear_jdk() {
    rm -rf "$RUNTIME_PREFIX/jdk"
    mkdir -p "$RUNTIME_PREFIX/jdk"
}

echo '== 1) 基线数据 =='
eq '21 基线' "$JDK_SECURITY_MIN_21" '21.0.13.1'
eq '17 基线' "$JDK_SECURITY_MIN_17" '17.0.21.1'
eq '25 基线' "$JDK_SECURITY_MIN_25" '25.0.5.1'
eq '公告编号' "$JDK_SECURITY_ADVISORY_21" 'CVE-2026-114938'
has '受影响架构' "$JDK_SECURITY_AFFECTED_ARCH" 'x86_64'
has 'CPU 指令集' "$JDK_SECURITY_CPU_FLAGS" 'avx512vbmi'
eq '21 最低版本读取' "$(jdk_security_min 21)" '21.0.13.1'
eq '未知分支无基线' "$(jdk_security_min 99)" ''

echo '== 2) 硬件判定 =='
jdk_security_hardware_state; eq '完整 AVX-512 标志按受影响处理' "$?" '0'
printf 'processor\t: 0\nflags\t\t: avx512f avx512bw\n' >"$JDK_SECURITY_CPUINFO"
jdk_security_hardware_state; eq '缺少 AVX-512 标志不受影响' "$?" '1'
JDK_SECURITY_ARCH_OVERRIDE=aarch64
jdk_security_hardware_state; eq 'ARM64 不受影响' "$?" '1'
JDK_SECURITY_ARCH_OVERRIDE=riscv64
jdk_security_hardware_state; eq '未知架构无法判断' "$?" '2'
JDK_SECURITY_ARCH_OVERRIDE=x86_64
JDK_SECURITY_CPUINFO=$TMP/not-exists
jdk_security_hardware_state; eq 'cpuinfo 不可读无法判断' "$?" '2'
JDK_SECURITY_CPUINFO=$TMP/cpuinfo
printf 'processor\t: 0\nflags\t\t: avx512f avx512bw avx512vbmi bmi2\n' >"$JDK_SECURITY_CPUINFO"

echo '== 3) 版本读取与托管目录 =='
clear_jdk
setup_jdk '21.0.13' 21
eq '从标记文件读取版本' "$(jdk_security_version_from_home "$RUNTIME_PREFIX/jdk/21")" '21.0.13'
setup_jdk '25.0.5.1' 25
ln -s 25 "$RUNTIME_PREFIX/jdk/current"
out=$(jdk_security_managed_versions)
has '扫描历史 JDK 目录' "$out" '21.0.13'
has '扫描当前 JDK 目录' "$out" '25.0.5.1'
eq 'current 不重复报告' "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" '2'
rm -f "$RUNTIME_PREFIX/jdk/current"
mkdir -p "$RUNTIME_PREFIX/jdk/java-only/bin"
cat >"$RUNTIME_PREFIX/jdk/java-only/bin/java" <<'EOF'
#!/bin/sh
echo 'openjdk version "21.0.13.1" 2026-10-20' >&2
EOF
chmod +x "$RUNTIME_PREFIX/jdk/java-only/bin/java"
eq '无标记文件时读取 java -version' \
    "$(jdk_security_version_from_home "$RUNTIME_PREFIX/jdk/java-only")" '21.0.13.1'

echo '== 3b) Adoptium 构建号（+9）不能破坏分支识别与基线判定 =='
# 旧实现用 ${v%%.*} 取「第一段」：21.0.13+9 会变成 21.0.13+9，基线键不存在，
# 最新版 JDK 反而被整段跳过；21.0.13+9 也会被 sort -V 判成低于 21.0.13.1。
eq '构建号版本取分支' "$(jdk_security_branch 21.0.13+9)" '21'
eq '四段版本取分支' "$(jdk_security_branch 17.0.21.1)" '17'
eq 'LTS 后缀版本取分支' "$(jdk_security_branch 21.0.13+9LTS)" '21'
eq '无法识别时返回非 0' "$(jdk_security_branch notaversion 2>/dev/null; echo $?)" '1'
eq '构建号先剥离再比较（21.0.13+9 → 21.0.13.0）' \
   "$(jdk_security_version_ge '21.0.13+9' '21.0.13'; echo $?)" '0'
eq '构建号不等于公告的 .1 修复号' \
   "$(jdk_security_version_ge '21.0.13+9' '21.0.13.1'; echo $?)" '1'
eq '公告 .1 版本自身达标' \
   "$(jdk_security_version_ge '21.0.13.1' '21.0.13.1'; echo $?)" '0'
eq '更高更新号达标' \
   "$(jdk_security_version_ge '21.0.14+1' '21.0.13.1'; echo $?)" '0'
eq '低段数不会误判达标' \
   "$(jdk_security_version_ge '21.0.12+9' '21.0.13.1'; echo $?)" '1'
clear_jdk
setup_jdk '21.0.13+9' 21
reset_health
health_check_jdk_security
eq '带构建号的版本进入 21 分支检查' "${HEALTH_KEYS[0]:-}" 'security-jdk-21'
eq '带构建号的低版本仍为 warn' "${HEALTH_STATUS[0]:-}" 'warn'
clear_jdk
setup_jdk '17.0.21.1' 17
reset_health
health_check_jdk_security
eq '四段修复版本进入 17 分支' "${HEALTH_KEYS[0]:-}" 'security-jdk-17'
eq '四段修复版本达标 ok' "${HEALTH_STATUS[0]:-}" 'ok'

echo '== 4) health：受影响硬件上的低版本 =='
clear_jdk
setup_jdk '21.0.13' 21
reset_health
health_check_jdk_security
eq '低版本产生一项检查' "${#HEALTH_KEYS[@]}" '1'
eq '检查 key' "${HEALTH_KEYS[0]:-}" 'security-jdk-21'
eq '受影响硬件为 warn' "${HEALTH_STATUS[0]:-}" 'warn'
has 'detail 含 CVE' "${HEALTH_DETAILS[0]:-}" 'CVE-2026-114938'
has 'detail 含基线版本' "${HEALTH_DETAILS[0]:-}" '21.0.13.1'
reset_health
health_check_jdk_security
health_print_json >"$TMP/health.json"
has 'JSON 含 security-jdk key' "$(cat "$TMP/health.json")" '"key": "security-jdk-21"'
has 'JSON 含 warning' "$(cat "$TMP/health.json")" '"status": "warning"'

echo '== 5) health：修复版本 / 不受影响硬件 / 严格模式 =='
clear_jdk
setup_jdk '21.0.13.1' 21
reset_health
health_check_jdk_security
eq '达到基线为 ok' "${HEALTH_STATUS[0]:-}" 'ok'
clear_jdk
setup_jdk '21.0.13' 21
JDK_SECURITY_ARCH_OVERRIDE=aarch64
reset_health
health_check_jdk_security
eq 'ARM64 低版本降为 ok' "${HEALTH_STATUS[0]:-}" 'ok'
has 'ARM64 说明不受影响' "${HEALTH_DETAILS[0]:-}" '不受该 CVE 影响'
JDK_SECURITY_ARCH_OVERRIDE=x86_64
printf 'processor\t: 0\nflags\t\t: avx512f\n' >"$JDK_SECURITY_CPUINFO"
reset_health
health_check_jdk_security
eq '缺少指令集时降为 ok' "${HEALTH_STATUS[0]:-}" 'ok'
printf 'processor\t: 0\nflags\t\t: avx512f avx512bw avx512vbmi bmi2\n' >"$JDK_SECURITY_CPUINFO"
JDK_SECURITY_ALERT_LEVEL=crit
reset_health
health_check_jdk_security
eq '严格模式升级为 crit' "${HEALTH_STATUS[0]:-}" 'crit'
JDK_SECURITY_ALERT_LEVEL=warn

echo '== 6) health：历史残留与不可判断 =='
clear_jdk
setup_jdk '21.0.13' 21
setup_jdk '21.0.13.1' 21.0.13.1
reset_health
health_check_jdk_security
eq '历史低版本存在时仍告警' "${HEALTH_STATUS[0]:-}" 'warn'
has 'detail 列出托管版本' "${HEALTH_DETAILS[0]:-}" '21.0.13'
clear_jdk
setup_jdk '21.0.13' 21
JDK_SECURITY_ARCH_OVERRIDE=riscv64
reset_health
health_check_jdk_security
eq '无法判断硬件时按受影响告警' "${HEALTH_STATUS[0]:-}" 'warn'
has '说明无法确认指令集' "${HEALTH_DETAILS[0]:-}" '无法确认 AVX-512'
JDK_SECURITY_ARCH_OVERRIDE=x86_64

echo '== 7) health：未安装 / 关闭 / 告警键 =='
clear_jdk
reset_health
health_check_jdk_security
eq '未安装时跳过' "${HEALTH_STATUS[0]:-}" 'skip'
has '未安装说明' "${HEALTH_DETAILS[0]:-}" '未安装脚本托管的 JDK'
setup_jdk '21.0.13' 21
JDK_SECURITY_CHECK=no
reset_health
health_check_jdk_security
eq '关闭后跳过' "${HEALTH_STATUS[0]:-}" 'skip'
has '关闭说明' "${HEALTH_DETAILS[0]:-}" 'JDK_SECURITY_CHECK=no'
JDK_SECURITY_CHECK=yes
reset_health
health_check_jdk_security
NOTIFY_CHANNELS=webhook
NOTIFY_CALLS=()
notify_send() { NOTIFY_CALLS+=("$1|$2|${4:-}"); return 0; }
health_notify 1
has '告警节流键带 security-jdk' "${NOTIFY_CALLS[0]:-}" '|health-security-jdk-21'

echo '== 8) 接线 =='
SW=$(cat "$ROOT/oneghost")
CM=$(cat "$ROOT/lib/common.sh")
HE=$(cat "$ROOT/lib/health.sh")
CC=$(cat "$ROOT/lib/config_cmd.sh")
has '模块循环加载 jdk_security' "$SW" 'jdk_security php_security composer'
has 'health 调用基线检查' "$HE" 'health_check_jdk_security'
has 'ws_init 加载安全基线' "$CM" '安全基线配置'
has 'config 分组包含 JDK 基线' "$CC" 'JDK_SECURITY_MIN_21'
has 'health 帮助提及安全基线' "$SW" 'JDK 的安全基线告警'
has 'README 提及安全基线' "$(cat "$ROOT/README.md")" '安全基线'

printf '\njdk 安全基线离线测试：PASS=%s FAIL=%s\n' "$PASS" "$FAIL"
(( FAIL == 0 ))