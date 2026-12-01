#!/usr/bin/env bash
# PHP 核心包精确版本 / 多包锁定离线测试
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-php-pin.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$1"; }
eq(){ [[ ${2:-} == "${3:-}" ]] && ok "$1" || bad "$1（期望：${3:-}，实际：${2:-}）"; }
has(){ case ${2:-} in *"$3"*) ok "$1" ;; *) bad "$1（未出现：$3）" ;; esac; }
. "$ROOT/lib/common.sh"
. "$ROOT/lib/version_pin.sh"
. "$ROOT/lib/php.sh"
. "$ROOT/config/versions.conf"
STATE_DIR=$TMP/state; mkdir -p "$STATE_DIR/state"
OG_LOG=$TMP/log; : >"$OG_LOG"; BACKUP_ROOT=$TMP/backup; mkdir -p "$BACKUP_ROOT"
VERSION_PIN_APT_DIR=$TMP/pins; mkdir -p "$VERSION_PIN_APT_DIR"
PKG_MGR=apt; OS_FAMILY=debian; DRY_RUN=0; PHP_VERSION_POLICY=pin
LOG=$TMP/actions; : >"$LOG"
php_repo_setup(){ :; }
php_fix_php_common(){ :; }
php_fpm_present(){ return 0; }
# php_fpm_validate 会先找 php-fpm<ver>/php-fpm 二进制再执行 -t。
# 不桩掉的话：宿主机装了 php-fpm（真机很常见）→ 真的执行 php-fpm -t →
# 因为配置是测试造的假配置而失败 → 报「找不到二进制」或「配置校验失败」。
# 容器里没有 php-fpm 反而走另一条路径，所以两边结果不一致。
php_fpm_bin(){ printf '%s' "$TMP/fake-php-fpm"; }
printf '#!/bin/sh\nexit 0\n' >"$TMP/fake-php-fpm"; chmod +x "$TMP/fake-php-fpm"
pkg_available(){ return 0; }
pkg_install(){ printf 'plain:%s\n' "$*" >>"$LOG"; }
pin_resolve_pkg(){ printf '8.4.14-1~deb13'; }
pin_install_pkg(){ printf 'exact:%s=%s\n' "$1" "$2" >>"$LOG"; }
pin_apply_pkgs(){ printf 'pin:%s\n' "$*" >>"$LOG"; printf 'version-php-policy=pin\n' >>"$LOG"; }
php_configure(){ :; }
service_ctl(){ :; }
state_set(){ printf '%s=%s\n' "$1" "$2" >>"$LOG"; }
state_has(){ return 0; }
php_install 8.4.14 '' ''
has '精确核心包安装' "$(cat "$LOG")" 'exact:php8.4-cli=8.4.14-1~deb13'
has '精确 fpm 安装' "$(cat "$LOG")" 'exact:php8.4-fpm=8.4.14-1~deb13'
has '核心包多包锁定' "$(cat "$LOG")" 'pin:php php8.4-cli=8.4.14-1~deb13 php8.4-fpm=8.4.14-1~deb13'
has '状态写分支' "$(cat "$LOG")" 'php-8.4=8.4'
has '策略状态' "$(cat "$LOG")" 'version-php-policy=pin'
eq 'PHP pin 策略配置' "$PHP_VERSION_POLICY" 'pin'
printf '\nphp pin 离线测试：PASS=%s FAIL=%s\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
