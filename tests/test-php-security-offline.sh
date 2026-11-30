#!/usr/bin/env bash
# PHP 安全基线告警离线测试
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-php-sec.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$1"; }
eq(){ [[ ${2:-} == "${3:-}" ]] && ok "$1" || bad "$1（期望：${3:-}，实际：${2:-}）"; }
has(){ case ${2:-} in *"$3"*) ok "$1" ;; *) bad "$1（未出现：$3）" ;; esac; }
. "$ROOT/lib/common.sh"
. "$ROOT/lib/php_security.sh"
. "$ROOT/lib/health.sh"
. "$ROOT/config/security.conf"
PHP_SECURITY_CHECK=yes
PHP_SECURITY_ALERT_LEVEL=warn
PHP_SECURITY_INSTALLED=$TMP/installed
php_security_installed_versions() { cat "$PHP_SECURITY_INSTALLED" 2>/dev/null; }
set_installed(){ printf '%s\n' "$@" >"$PHP_SECURITY_INSTALLED"; }
reset_h(){ health_reset; NOTIFY_CALLS=(); }

echo '== 1) 基线与解析 =='
eq '8.4 基线' "$(php_security_min 8.4)" '8.4.28'
eq '8.2 基线' "$(php_security_min 8.2)" '8.2.36'
eq '8.5 基线' "$(php_security_min 8.5)" '8.5.13'
eq 'PHP 版本解析' "$(printf 'PHP 8.4.28 (cli) (built: x)\n' | _php_sec_parse)" '8.4.28'
has '公告含 PHP2Shell' "$PHP_SECURITY_ADVISORY" 'CVE-2026-109618'

echo '== 2) health 状态 =='
set_installed $'8.4\t8.4.27\t/etc/php/8.4/fpm'
reset_h; health_check_php_security
eq '低版本 key' "${HEALTH_KEYS[0]:-}" 'security-php-8.4'
eq '低版本 warn' "${HEALTH_STATUS[0]:-}" 'warn'
has 'detail 含基线' "${HEALTH_DETAILS[0]:-}" '8.4.28'
status_json=$(health_print_json)
has 'JSON 含 security-php' "$status_json" '"key": "security-php-8.4"'
has 'JSON warning' "$status_json" '"status": "warning"'
set_installed $'8.4\t8.4.28\t/etc/php/8.4/fpm'
reset_h; health_check_php_security
eq '达到基线 ok' "${HEALTH_STATUS[0]:-}" 'ok'
set_installed $'8.2\t8.2.36\t/etc/php/8.2/fpm' $'8.3\t8.3.37\t/etc/php/8.3/fpm' $'8.5\t8.5.13\t/etc/php/8.5/fpm'
reset_h; health_check_php_security
eq '多分支分别检查' "${#HEALTH_KEYS[@]}" '3'
eq '8.2 边界 ok' "${HEALTH_STATUS[0]:-}" 'ok'
eq '8.3 边界 ok' "${HEALTH_STATUS[1]:-}" 'ok'
eq '8.5 边界 ok' "${HEALTH_STATUS[2]:-}" 'ok'

echo '== 3) 异常与严格模式 =='
set_installed $'8.4\t?\t/etc/php/8.4/fpm'
reset_h; health_check_php_security
eq '无法识别版本告警' "${HEALTH_STATUS[0]:-}" 'warn'
has '说明无法识别' "${HEALTH_DETAILS[0]:-}" '无法识别'
PHP_SECURITY_ALERT_LEVEL=crit
set_installed $'8.4\t8.4.27\t/etc/php/8.4/fpm'
reset_h; health_check_php_security
eq '严格模式 crit' "${HEALTH_STATUS[0]:-}" 'crit'
PHP_SECURITY_ALERT_LEVEL=warn
PHP_SECURITY_CHECK=no
reset_h; health_check_php_security
eq '关闭检查 skip' "${HEALTH_STATUS[0]:-}" 'skip'
has '关闭说明' "${HEALTH_DETAILS[0]:-}" 'PHP_SECURITY_CHECK=no'
PHP_SECURITY_CHECK=yes
set_installed ''
reset_h; health_check_php_security
eq '未安装 skip' "${HEALTH_STATUS[0]:-}" 'skip'
has '未安装说明' "${HEALTH_DETAILS[0]:-}" '未检测到 PHP'

echo '== 4) 告警与接线 =='
set_installed $'8.4\t8.4.27\t/etc/php/8.4/fpm'
reset_h; health_check_php_security
NOTIFY_CHANNELS=webhook
NOTIFY_CALLS=()
notify_send(){ NOTIFY_CALLS+=("$1|$2|${4:-}"); return 0; }
health_notify 1
has '告警节流键' "${NOTIFY_CALLS[0]:-}" 'health-security-php-8.4'
SW=$(cat "$ROOT/oneghost"); HE=$(cat "$ROOT/lib/health.sh"); CC=$(cat "$ROOT/lib/config_cmd.sh")
has '模块加载 php_security' "$SW" 'jdk_security php_security'
has 'health 调用 PHP 检查' "$HE" 'health_check_php_security'
has 'config 分组 PHP 基线' "$CC" 'PHP_SECURITY_MIN_84'
has 'README 提及 PHP 安全基线' "$(cat "$ROOT/README.md")" 'PHP 安全基线'

echo '== 5) PHP 8.6 分支 =='
# 8.6 于 2026-11-19 首发，晚于 PHP2Shell 修复批次；首发版本即应达标。
eq '8.6 基线' "$(php_security_min 86)" '8.6.0'
eq '8.6.0 达标' "$(php_security_version_ge 8.6.0 "$(php_security_min 86)"; echo $?)" '0'
eq '8.6.1 达标' "$(php_security_version_ge 8.6.1 "$(php_security_min 86)"; echo $?)" '0'
set_installed $'8.6\t8.6.0\t/etc/php/8.6/fpm'
reset_h; health_check_php_security
eq '8.6 安装后产生检查项' "${HEALTH_KEYS[0]:-}" 'security-php-8.6'
eq '8.6.0 为 ok' "${HEALTH_STATUS[0]:-}" 'ok'
# 版本矩阵里必须含 8.6，且分支列表由配置驱动（向导 / version-check 自动跟上）
has '8.6 已列入可选版本' "$(cat "$ROOT/config/versions.conf")" '8.6'
eq '分支归一 php8.6' "$(. "$ROOT/lib/common.sh" 2>/dev/null; version_branch 8.6.0 2>/dev/null)" '8.6'

printf '\nphp 安全基线离线测试：PASS=%s FAIL=%s\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
