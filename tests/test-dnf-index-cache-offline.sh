#!/usr/bin/env bash
# ===========================================================================
# tests/test-dnf-index-cache-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：dnf 可用包索引只建一次，避免「查询慢 → 误判包不存在」
#
# 背景：实测 Rocky 9.9 上 `dnf -q list --available 'php84*'` 跑 29 秒仍未返回
# （国内网络访问官方源）。原实现每判断一个包就单独查一次 dnf，而全项目有 19
# 处调用点——于是「查询超时」被当成「仓库里没有这个包」，脚本报出与事实相反
# 的结论，用户按提示排查反而越走越远。
#
# 断言：
#   1) 首次查询只跑一次 dnf，之后全部走内存/文件索引
#   2) 包名精确匹配（php-cli 不能命中 php-cli-debuginfo）
#   3) 索引里没有的包判为不可用
#   4) dnf 完全不可用时判为不可用（不误报为可用）
#   5) 索引是临时文件，退出时清理；重配软件源后会强制重建
#
# 用法：bash tests/test-dnf-index-cache-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-dnfcache.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true; [[ -n ${_DNF_AVAIL_CACHE:-} ]] && rm -f "$_DNF_AVAIL_CACHE"' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未找到：$2）" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"

PKG_MGR=dnf
OS_FAMILY=rhel
OS_ID=rocky
OS_MAJOR=9
log_warn() { :; }
log_info() { :; }
log_error() { :; }
log_debug() { :; }

DNF_CALLS=$TMP/calls
: >"$DNF_CALLS"

# dnf 桩：一次输出「全量可用列表」，模拟真实 `dnf list --available`
dnf() {
    printf '%s\n' "$*" >>"$DNF_CALLS"
    cat <<'LIST'
php-cli.x86_64                 8.4.28-1.module_php.8.4.el9.remi   remi-modular
php-cli-debuginfo.x86_64       8.4.28-1.module_php.8.4.el9.remi   remi-modular
php-fpm.x86_64                 8.4.28-1.module_php.8.4.el9.remi   remi-modular
php-common.x86_64              8.4.28-1.module_php.8.4.el9.remi   remi-modular
mariadb-server.x86_64          12.3.1-1.el9                      mariadb
LIST
}

echo '== 1) 索引只建一次 =='
_DNF_AVAIL_CACHE=''
pkg_available php-cli && ok '首次查询命中' || bad '首次查询未命中'
first_calls=$(wc -l <"$DNF_CALLS" | tr -d ' ')
[[ $first_calls -eq 1 ]] && ok "首次查询只调用 dnf 一次（实际 ${first_calls}）" \
    || bad "首次查询调用了 ${first_calls} 次 dnf"
[[ -n ${_DNF_AVAIL_CACHE:-} && -f $_DNF_AVAIL_CACHE ]] && ok '索引文件已创建' || bad '索引文件未创建'

# 再查多个包，dnf 调用次数不应增加
pkg_available php-fpm    || bad 'php-fpm 未命中'
pkg_available php-common || bad 'php-common 未命中'
pkg_available mariadb-server || bad 'mariadb-server 未命中'
after_calls=$(wc -l <"$DNF_CALLS" | tr -d ' ')
[[ $after_calls -eq 1 ]] && ok "后续 3 次查询复用索引（dnf 仍只调用 ${after_calls} 次）" \
    || bad "后续查询又调用了 dnf（总计 ${after_calls} 次）"

echo '== 2) 包名精确匹配 =='
# php-cli 必须命中；但它存在的前提是索引按「名字.架构 空白」锚定，
# 否则 php-cli-debuginfo 这类前缀相同的包会造成误判。
pkg_available php-cli && ok 'php-cli 精确命中' || bad 'php-cli 未命中'
if pkg_available php-cli-deb; then
    bad '前缀 php-cli-deb 被误判为存在'
else
    ok '前缀相近的不完整包名不会误命中'
fi

echo '== 3) 不存在的包判为不可用 =='
if pkg_available php-nonexistent; then
    bad '不存在的包被误判为可用'
else
    ok '不存在的包判为不可用'
fi

echo '== 4) dnf 完全不可用时不误报可用 =='
_DNF_AVAIL_CACHE=''
: >"$DNF_CALLS"
dnf() { printf '%s\n' "$*" >>"$DNF_CALLS"; return 1; }
if pkg_available php-cli; then
    bad 'dnf 失败时仍判为可用（危险：会误导后续安装）'
else
    ok 'dnf 失败时判为不可用'
fi

echo '== 5) 缓存失效与清理 =='
# 恢复可用桩
dnf() { printf '%s\n' "$*" >>"$DNF_CALLS"; printf 'php-cli.x86_64  8.4.28-1  remi\n'; }
_DNF_AVAIL_CACHE=''
dnf_avail_cache_init && ok 'force 之外也能正常建索引' || bad '建索引失败'
_cached=$_DNF_AVAIL_CACHE
[[ -f $_cached ]] || bad '索引文件不存在'
dnf_avail_cache_init force && ok 'force 会重建索引' || bad 'force 重建失败'
[[ -f $_cached ]] && bad '重建后旧索引文件未清理' || ok '重建后旧索引文件已清理'

# 源变更后调用方必须 force：检查 php 安装流程里确实这么做了
php_src=$(cat "$ROOT/lib/php.sh")
has "$php_src" 'dnf_avail_cache_init force' 'php_repo_setup 之后强制重建索引'

# 退出时要清理临时文件
sw=$(cat "$ROOT/oneghost")
has "$sw" '_DNF_AVAIL_CACHE' '退出钩子清理 dnf 索引临时文件'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1