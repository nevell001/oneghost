#!/usr/bin/env bash
# ===========================================================================
# tests/test-nginx-repo-offline.sh —— 仓库二进制精确版本与 Nginx repo 模式
# ---------------------------------------------------------------------------
# 不联网、不需要 root；覆盖：
#   1) 版本策略 / 完整版本判断；
#   2) apt / dnf 版本解析、精确安装、锁定与释放；
#   3) 非托管 pin 文件拒绝覆盖；
#   4) Nginx source / repo 分发与状态记录；
#   5) CLI / 配置 / 补全接线。
#
# 用法：bash tests/test-nginx-repo-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-nginx-repo.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${2:-} == "${3:-}" ]]; then ok "$1"; else bad "$1（期望：${3:-}，实际：${2:-}）"; fi; }
has() { if grep -qF -- "$3" <<<"${2:-}"; then ok "$1"; else bad "$1（输出里没有：$3）"; fi; }
hasnt() { if grep -qF -- "$3" <<<"${2:-}"; then bad "$1（不应出现：$3）"; else ok "$1"; fi; }

# shellcheck source=/dev/null
. "$ROOT/lib/common.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/version_pin.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/nginx.sh"
# shellcheck source=/dev/null
. "$ROOT/config/versions.conf"

STATE_DIR=$TMP/state
OG_LOG=$TMP/oneghost.log
VERSION_PIN_APT_DIR=$TMP/pins
mkdir -p "$STATE_DIR/state" "$VERSION_PIN_APT_DIR"
: >"$OG_LOG"
PKG_MGR=apt
OS_FAMILY=debian
DRY_RUN=0
CANDIDATES=''
INSTALL_LOG=$TMP/install.log
: >"$INSTALL_LOG"

apt_update_once() { return 0; }
progress_step() { :; }
pkg_install_raw() { printf '%s\n' "$*" >>"$INSTALL_LOG"; return 0; }
run_nofail() { "$@" >>"$TMP/nofail.log" 2>&1; }
_ws_run_capture() { "$@"; }
safe_install() { mkdir -p "$(dirname "$2")"; cp "$1" "$2"; }
pin_pkg_candidates() {
    printf '%s\n' "$CANDIDATES" | awk 'NF'
}

echo '== 1) 版本语义 =='
pin_is_full_version 1.30.7 && ok '完整补丁号接受' || bad '完整补丁号被拒绝'
pin_is_full_version 1.30 && bad '分支号被当成完整版本' || ok '分支号拒绝'
pin_is_full_version '' && bad '空版本被接受' || ok '空版本拒绝'
NGINX_VERSION_POLICY=pin
eq '策略读取 pin' "$(pin_policy nginx)" 'pin'
unset NGINX_VERSION_POLICY
eq '未配置策略默认 branch' "$(pin_policy php)" 'branch'
eq 'epoch 去前缀' "$(pin_pkg_upstream '1:1.30.7-1~trixie')" '1.30.7'
eq 'rpm 版本去 release' "$(pin_pkg_upstream '1.30.7-1.el10.ngx')" '1.30.7'

echo '== 2) apt 候选解析 / 精确安装 =='
CANDIDATES='1.30.6-1~trixie
1.30.7-1~trixie
1.30.7-2~trixie
1.30.8-1~trixie'
eq '解析最高匹配构建' "$(pin_resolve_pkg nginx 1.30.7)" '1.30.7-2~trixie'
eq '不存在版本返回空' "$(pin_resolve_pkg nginx 1.30.10)" ''
: >"$INSTALL_LOG"
pin_install_pkg nginx 1.30.7-2~trixie
has 'apt 精确版本带 =' "$(cat "$INSTALL_LOG")" 'nginx=1.30.7-2~trixie'
has 'apt 允许降级' "$(cat "$INSTALL_LOG")" '--allow-downgrades'

echo '== 3) apt 锁定与释放 =='
pin_apply_pkg nginx nginx 1.30.7-2~trixie
file=$VERSION_PIN_APT_DIR/oneghost-nginx.pref
[[ -f $file ]] && ok '写入托管 pin 文件' || bad '未写入 pin 文件'
has 'pin 文件带托管标记' "$(cat "$file" 2>/dev/null)" '# Managed by oneghost'
has 'pin 指定完整版本' "$(cat "$file" 2>/dev/null)" 'Pin: version 1.30.7-2~trixie'
eq '状态记录 pin' "$(state_get version-nginx-policy)" 'pin'
eq '状态记录包版本' "$(state_get version-nginx-pin-version)" '1.30.7-2~trixie'
pin_release_pkg nginx
[[ ! -e $file ]] && ok '释放后删除 pin 文件' || bad '释放后 pin 文件仍在'
[[ -z $(state_get version-nginx-policy) ]] && ok '释放后清状态' || bad '释放后状态未清'

echo '== 4) 非托管 pin 文件拒绝覆盖 =='
file=$VERSION_PIN_APT_DIR/oneghost-nginx.pref
printf 'user pin\n' >"$file"
out=$(pin_apply_pkg nginx nginx 1.30.7-2~trixie 2>&1); rc=$?
eq '非托管 pin 返回失败' "$rc" '1'
has '提示非托管' "$out" '非托管'
has '原文件内容保留' "$(cat "$file")" 'user pin'
rm -f "$file"

echo '== 5) dnf versionlock =='
PKG_MGR=dnf
ENTRY_LOG=$TMP/versionlock.log
: >"$ENTRY_LOG"
dnf() {
    case "$1 $2" in
        'versionlock list')
            [[ -s $ENTRY_LOG ]] && cat "$ENTRY_LOG"
            return 0 ;;
        'versionlock add')
            printf '%s\n' "$3" >>"$ENTRY_LOG"; return 0 ;;
        'versionlock delete')
            grep -vxF -- "$3" "$ENTRY_LOG" >"$TMP/vl.tmp" || true
            mv "$TMP/vl.tmp" "$ENTRY_LOG"; return 0 ;;
    esac
    return 0
}
_pin_dnf_ensure_versionlock() { return 0; }
pin_apply_pkg nginx nginx 1.30.7-1.el10.ngx
has 'dnf 写入 versionlock' "$(cat "$ENTRY_LOG")" 'nginx-1.30.7-1.el10.ngx'
eq 'dnf 记录锁定条目' "$(state_get version-nginx-pin-entry)" 'nginx-1.30.7-1.el10.ngx'
pin_release_pkg nginx
hasnt 'dnf 释放删除条目' "$(cat "$ENTRY_LOG")" 'nginx-1.30.7-1.el10.ngx'

echo '== 5b) 多包锁定（PHP 核心包场景） =='
PKG_MGR=apt
CANDIDATES=''
pin_apply_pkgs php 'php8.4-cli=8.4.14-1~deb13' 'php8.4-fpm=8.4.14-1~deb13'
file=$VERSION_PIN_APT_DIR/oneghost-php.pref
[[ -f $file ]] && ok '多包写入同一 pin 文件' || bad '多包 pin 文件缺失'
eq '多包 Package 段数量' "$(grep -c '^Package:' "$file" 2>/dev/null)" '2'
has '多包保留版本' "$(cat "$file")" 'Pin: version 8.4.14-1~deb13'
eq '多包状态记录' "$(state_get version-php-pin-pkgs)" 'php8.4-cli=8.4.14-1~deb13 php8.4-fpm=8.4.14-1~deb13'
pin_release_pkg php
[[ ! -e $file ]] && ok '多包释放删除 pin 文件' || bad '多包释放后 pin 文件仍在'

echo '== 6) Nginx source / repo 分发 =='
PKG_MGR=apt
OS_FAMILY=debian
NGINX_METHOD=repo
NGINX_VERSION_POLICY=pin
NGINX_PKG_DEBIAN=nginx
NGINX_VERSION_DEFAULT=1.30.7
NGINX_BIN=$TMP/nginx
NGINX_CONF=$TMP/etc/nginx.conf
NGINX_PREFIX=$TMP/opt/nginx
NGINX_LOG_DIR=$TMP/log/nginx
NGINX_VHOST_DIR=$TMP/etc/conf.d
NGINX_SNIPPET_DIR=$TMP/etc/snippets
ACME_WEBROOT=$TMP/www/_acme
RUN_USER=www
RUN_GROUP=www
mkdir -p "$(dirname "$NGINX_CONF")" "$NGINX_LOG_DIR" "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR" "$ACME_WEBROOT"
LOG=$TMP/actions.log
: >"$LOG"
state_set() { printf '%s=%s\n' "$1" "$2" >>"$LOG"; }
nginx_repo_setup() { printf 'setup:%s\n' "$1" >>"$LOG"; return 0; }
pin_resolve_pkg() { printf '1.30.7-2~trixie'; }
pin_installed_pkg_version() { printf ''; }
pin_install_pkg() { printf 'install:%s=%s\n' "$1" "$2" >>"$LOG"; return 0; }
pin_apply_pkg() { printf 'pin:%s=%s\n' "$2" "$3" >>"$LOG"; return 0; }
nginx_create_user() { printf 'user\n' >>"$LOG"; }
_nginx_verify_package_modules() { printf 'modules\n' >>"$LOG"; return 0; }
_nginx_repo_prepare_conf() { printf 'conf-prepare\n' >>"$LOG"; }
nginx_configure() { printf 'configure\n' >>"$LOG"; }
_nginx_validate_and_start() { printf 'start\n' >>"$LOG"; }
nginx_install 1.30.7
has 'repo 配置仓库' "$(cat "$LOG")" 'setup:1.30.7'
has 'repo 精确安装包' "$(cat "$LOG")" 'install:nginx=1.30.7-2~trixie'
has 'repo 写版本锁定' "$(cat "$LOG")" 'pin:nginx=1.30.7-2~trixie'
has 'repo 写状态 method' "$(cat "$LOG")" 'nginx-method=repo'
has 'repo 写包版本状态' "$(cat "$LOG")" 'nginx-pkg-version=1.30.7-2~trixie'
has 'repo 继续配置启动' "$(cat "$LOG")" 'start'
has 'repo 校验模块' "$(cat "$LOG")" 'modules'
: >"$LOG"
NGINX_METHOD=source
nginx_install_source() { printf 'source:%s\n' "$1" >>"$LOG"; }
nginx_install 1.30.7
has 'source 分发' "$(cat "$LOG")" 'source:1.30.7'

echo '== 7) 接线 =='
SW=$(cat "$ROOT/oneghost")
CC=$(cat "$ROOT/lib/config_cmd.sh")
CP=$(cat "$ROOT/tools/oneghost-completion.bash")
CFG=$(cat "$ROOT/config/versions.conf")
has 'CLI 解析 --nginx-method' "$SW" '--nginx-method'
has 'CLI 帮助说明 repo' "$SW" 'nginx.org 官方仓库二进制'
has '模块加载 version_pin' "$SW" 'runtime version_pin'
has '配置默认 source' "$CFG" 'NGINX_METHOD="source"'
has '配置公钥指纹' "$CFG" '8540A6F18833A80E9C1653A42FD21310B49F6B46'
has 'config 分组 Nginx' "$CC" "'Nginx' 'NGINX_METHOD"
has '补全包含 --nginx-method' "$CP" '--nginx-method'
has '补全 source/repo' "$CP" "'source repo'"

echo '== 8) 仓库地址与仓库文件 =='
unset -f nginx_repo_setup
. "$ROOT/lib/nginx.sh"
eq 'stable Debian 地址' "$(nginx_repo_base 1.30.7)" 'https://nginx.org/packages/debian'
eq 'mainline Debian 地址' "$(nginx_repo_base 1.31.9)" 'https://nginx.org/packages/mainline/debian'
OS_FAMILY=debian
OS_CODENAME=trixie
NGINX_APT_KEYRING=$TMP/nginx-keyring.gpg
NGINX_APT_LIST=$TMP/oneghost-nginx.list
NGINX_YUM_REPO=$TMP/oneghost-nginx.repo
: >"$LOG"
_nginx_download_key() { printf 'dummy-key\n' >"$1"; }
gpg() {
    local out=''
    while (($#)); do
        [[ $1 == -o ]] && { out=$2; shift 2; continue; }
        shift
    done
    [[ -n $out ]] && : >"$out"
    return 0
}
nginx_repo_setup 1.30.7
has 'Debian 写入托管源' "$(cat "$NGINX_APT_LIST" 2>/dev/null)" '# Managed by oneghost'
has 'Debian 源使用 trixie/nginx' "$(cat "$NGINX_APT_LIST" 2>/dev/null)" 'trixie nginx'
[[ -f $NGINX_APT_KEYRING ]] && ok 'Debian 生成 keyring' || bad '未生成 keyring'
OS_FAMILY=rhel
OS_MAJOR=10
NGINX_RPM_KEY_FILE=$TMP/nginx-rpm.key
rpm() { return 0; }
pkg_makecache_raw() { return 0; }
nginx_repo_setup 1.30.7
has 'RHEL 写入 yum 源' "$(cat "$NGINX_YUM_REPO" 2>/dev/null)" '[nginx-oneghost]'
has 'RHEL 源路径含主版本/架构' "$(cat "$NGINX_YUM_REPO" 2>/dev/null)" 'rhel/10/'
has 'RHEL 启用 gpgcheck' "$(cat "$NGINX_YUM_REPO" 2>/dev/null)" 'gpgcheck=1'

echo '== 9) 仓库包模块校验 =='
NGINX_BIN=$TMP/fake-nginx
printf '%s\n' '#!/bin/sh' 'echo "configure arguments: --with-http_ssl_module --with-http_v2_module --with-http_realip_module --with-stream=dynamic"' >"$NGINX_BIN"
chmod +x "$NGINX_BIN"
_nginx_verify_package_modules; eq '必要模块齐全通过' "$?" '0'
printf '%s\n' '#!/bin/sh' 'echo "configure arguments: --with-http_ssl_module --with-http_realip_module"' >"$NGINX_BIN"
chmod +x "$NGINX_BIN"
out=$(_nginx_verify_package_modules 2>&1); rc=$?
eq '缺少 HTTP2 必要模块失败' "$rc" '1'
has '列出缺少模块' "$out" '--with-http_v2_module'

printf '\nnginx repo / version pin 离线测试：PASS=%s FAIL=%s\n' "$PASS" "$FAIL"
(( FAIL == 0 ))