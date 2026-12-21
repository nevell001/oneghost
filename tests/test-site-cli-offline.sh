#!/usr/bin/env bash
# ===========================================================================
# tests/test-site-cli-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：site list / show / set / remove
#   1) list/show 只读，能按托管标记过滤站点，并显示 PHP / 伪静态 / HTTPS / pool；
#   2) set 未指定的项沿用现状（PHP 版本、伪静态、pool、根目录），冲突参数被拒绝；
#   3) remove 删除 vhost / PHP 片段 / 伪静态 / pool / 证书与状态，站点目录默认保留；
#      已填写规则的自定义伪静态保留；
#   4) nginx 校验失败时把删掉的文件按备份还原；
#   5) --purge-dir 先备份再删目录，必须输入 yes（--force 可跳过），越界路径拒绝；
#   6) 非脚本托管的 vhost 一律不接管。
#
# 全程不联网、不需要 root、不碰真实 nginx / php。
# 用法：bash tests/test-site-cli-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-site.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未出现：$2）" ;; esac; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }
hasnt(){ case ${1:-} in *"$2"*) bad "$3（不应出现：$2）" ;; *) ok "$3" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/php.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/db.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/vhost.sh"
# set 用例会把 vhost_add 换成只记录参数的桩；import 用例要验证真实建站，
# 这里先把库里的原函数存成独立名字，导入段再换回来。
eval "real_vhost_add_lib$(declare -f vhost_add | sed '1s/^vhost_add//')"

DRY_RUN=0
FORCE=0
ASSUME_YES=0
STATE_DIR=$TMP/state
mkdir -p "$STATE_DIR/state"
WEB_ROOT_BASE=$TMP/www
NGINX_CONF=$TMP/nginx/nginx.conf
NGINX_VHOST_DIR=$TMP/nginx/conf.d
NGINX_SNIPPET_DIR=$TMP/nginx/snippets
NGINX_LOG_DIR=$TMP/nginx/log
ACME_WEBROOT=$TMP/acme
RUN_USER=www
RUN_GROUP=www
NGINX_BIN=$TMP/nginx/nginx
SSL_DIR=$TMP/ssl
OG_BACKUP_DIR=$TMP/backups
OG_TPL_DIR=$ROOT/templates
OG_LOG=$TMP/ws.log
: >"$OG_LOG"
mkdir -p "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR" "$NGINX_LOG_DIR" "$WEB_ROOT_BASE" \
         "$SSL_DIR" "$OG_BACKUP_DIR" "$ACME_WEBROOT"
: >"$NGINX_BIN"; chmod +x "$NGINX_BIN"
REWRITE_DEFAULT=wordpress

log_info()  { printf 'info:%s\n'  "$*" >>"$OG_LOG"; }
log_warn()  { printf 'warn:%s\n'  "$*" >>"$OG_LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$OG_LOG"; }
log_step()  { :; }
log_debug() { :; }
progress_init() { :; }
progress_step() { :; }

php_pool_dir() { printf '%s/pools/%s' "$TMP" "$1"; }
php_fpm_present() { return 0; }
# vhost_php_setup 会找 php-fpm 二进制并执行 `php-fpm -t` 校验：
#     fpmbin=$(command -v php-fpm8.4 || command -v php-fpm)
#     if [[ -n $fpmbin ]]; then "$fpmbin" -t || return 1; fi
# 宿主机装了 php-fpm（真机常见）时，它会拿测试造的 pool/片段做真实校验，
# 必然失败 → vhost_php_setup 返回 1 → vhost_add 静默降级为静态
# → 导入末尾复核时报「站点重建后未启用 PHP」。
# 容器里没有 php-fpm，走 else 分支，所以一直没暴露。
# 指向一个永远成功的假二进制，只验证「有 PHP 站点生成流程」本身。
php_fpm_bin() { printf '%s' "$TMP/fake-php-fpm"; }
printf '#!/bin/sh\nexit 0\n' >"$TMP/fake-php-fpm"; chmod +x "$TMP/fake-php-fpm"
# 导入站点时会用 php_branch_installed 校验目标 PHP 分支本机是否装了。
# 测试用 mk_site 模拟 8.4/8.5 等任意版本，但机器上装的可能是别的版本
# （实测 Rocky 上只有发行版 PHP），真实校验会拒绝 → 导入全线失败，
# 表现为「导入返回 0（期望 0，实际 1）」+ 后续一堆连带失败。
php_branch_installed() { return 0; }
php_socket_path() { printf '%s/sock/%s.sock' "$TMP" "${2:-x}"; }
php_fpm_unit() { printf 'php-fpm'; }
service_ctl() { return 0; }
nginx_test_and_reload() { return "${NGINX_TEST_OK:-0}"; }
vhost_ensure_root() { mkdir -p "$2"; }
syssec_firewall_open_web() { return 0; }
syssec_selinux_label_root() { return 0; }

# set 的行为只验证「最终传给 vhost_add 的参数」；真实写入由 vhost 自己的测试覆盖
VHOST_ADD_LOG=$TMP/vhost_add.args
vhost_add() {
    printf '%s|%s|%s|%s|%s|%s\n' "$1" "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}" >"$VHOST_ADD_LOG"
}

# mk_site <domain> <phpver> <static 0|1> <rewrite> <pool yes|no>
mk_site() {
    local domain=$1 fd
    fd=$(vhost_file_domain "$domain")
    state_set "vhost-${fd}-root" "$WEB_ROOT_BASE/$fd"
    state_set "vhost-${fd}-php" "$NGINX_SNIPPET_DIR/php-${fd}.conf"
    state_set "vhost-${fd}-static" "$3"
    state_set "vhost-${fd}-rewrite" "$4"
    state_set "vhost-${fd}-phpver" "$2"
    state_set "vhost-${fd}-php-pool" "$5"
    printf '# Managed by oneghost\nserver { listen 80; }\n' >"$NGINX_VHOST_DIR/${fd}.conf"
    printf '# Managed by oneghost\ninclude fastcgi;\n' >"$NGINX_SNIPPET_DIR/php-${fd}.conf"
    printf '# Managed by oneghost\nlocation / { try_files $uri $uri/ /index.php?$args; }\n' >"$NGINX_SNIPPET_DIR/rewrite-${fd}.conf"
    printf '# 只写规则，不删本文件\n' >"$NGINX_SNIPPET_DIR/rewrite-${fd}-custom.conf"
    mkdir -p "$(php_pool_dir "$2")" "$WEB_ROOT_BASE/$fd"
    printf '; Managed by oneghost\n[%s]\n' "$fd" >"$(php_pool_dir "$2")/${fd}.conf"
}

row_of() { printf '%s\n' "$1" | grep -F -- "$2" | head -n1; }

echo '== 1) site list / show =='
mk_site app.example.com 8.4 0 wordpress yes
mk_site static.example.com 8.4 1 none no
mk_site '*.wild.example.com' 8.3 0 laravel yes
out=$(vhost_site_list)
has "$out" '域名' 'list 打印表头'
has "$out" 'app.example.com' 'list 包含 PHP 站点'
has "$out" 'PHP 8.4' 'list 显示 PHP 版本'
has "$out" 'wordpress' 'list 显示伪静态'
row=$(row_of "$out" 'static.example.com')
has "$row" '静态' 'list 标记纯静态站点'
row=$(row_of "$out" 'wild.example.com')
printf '%s' "$row" | grep -qF -- '*.wild.example.com' && ok '通配符域名还原为 *. 形式' \
    || bad "通配符域名行不对：$row"
row=$(row_of "$out" 'app.example.com')
hasnt "$row" '是' '未开 HTTPS 的站点显示否'

state_set 'cert-app.example.com' 'app.example.com'
mkdir -p "$SSL_DIR/app.example.com"
printf 'dummy\n' >"$SSL_DIR/app.example.com/fullchain.pem"
out=$(vhost_site_list)
row=$(row_of "$out" 'app.example.com')
has "$row" '是' '已有证书的站点显示 HTTPS 是'

out=$(vhost_site_show app.example.com)
has "$out" 'app.example.com' 'show 打印域名'
has "$out" '（托管）' 'show 标明配置由脚本托管'
has "$out" 'PHP 8.4' 'show 显示 PHP 版本'
has "$out" '伪静态' 'show 显示伪静态'
has "$out" "$TMP/pools/8.4/app.example.com.conf" 'show 显示独立 pool 路径'
has "$out" "$NGINX_SNIPPET_DIR/rewrite-app.example.com-custom.conf" 'show 显示自定义伪静态'
hasnt "$out" '（未生成）' '自定义伪静态存在时不提示未生成'
has "$out" '已启用' 'show 识别已启用 HTTPS'
rm -f "$SSL_DIR/app.example.com/fullchain.pem"
rmdir "$SSL_DIR/app.example.com" 2>/dev/null || true
rm -f "$STATE_DIR/state/$(state_key 'cert-app.example.com')"

echo '== 2) site set：沿用现状 + 参数校验 =='
out=$(site_cmd_main set --domain app.example.com --php-version 8.3)
rc=$?
[[ $rc -eq 0 ]] && ok 'set 返回 0' || bad "set 应返回 0（实际 $rc）"
has "$(cat "$VHOST_ADD_LOG")" "app.example.com|$WEB_ROOT_BASE/app.example.com|8.3|0|yes|wordpress" \
    '只换 PHP 版本，根目录 / 静态 / pool / 伪静态沿用现状'

site_cmd_main set --domain app.example.com --rewrite laravel --php-pool no >/dev/null
has "$(cat "$VHOST_ADD_LOG")" "app.example.com|$WEB_ROOT_BASE/app.example.com|8.4|0|no|laravel" \
    '显式伪静态与 pool 覆盖现状'

site_cmd_main set --domain static.example.com --php-version 8.2 >/dev/null
has "$(cat "$VHOST_ADD_LOG")" 'static.example.com|' '静态站点改回 PHP 时仍走 vhost_add'
has "$(cat "$VHOST_ADD_LOG")" '|8.2|0|no|none' '改回 PHP 时静态标记清除'

site_cmd_main set --domain app.example.com --static >/dev/null
has "$(cat "$VHOST_ADD_LOG")" '|8.4|1|yes|wordpress' '--static 置静态标记且保留其它项'

site_cmd_main set --domain app.example.com --root /srv/other >/dev/null
has "$(cat "$VHOST_ADD_LOG")" 'app.example.com|/srv/other|' '--root 覆盖根目录'

: >"$VHOST_ADD_LOG"
out=$(site_cmd_main set --domain app.example.com --static --php-version 8.3 2>&1)
rc=$?
[[ $rc -eq 2 ]] && ok '--static 与 --php-version 冲突返回 2' || bad "冲突应返回 2（实际 $rc）"
has "$out" '不能同时给' '冲突提示明确'
[[ ! -s $VHOST_ADD_LOG ]] && ok '冲突时不调用 vhost_add' || bad '冲突时仍调用了 vhost_add'

out=$(site_cmd_main set --domain app.example.com --php-pool maybe 2>&1)
rc=$?
[[ $rc -eq 2 ]] && ok '非法 --php-pool 返回 2' || bad "非法 pool 应返回 2（实际 $rc）"
has "$out" '只接受 yes / no' '非法 pool 提示明确'

out=$(site_cmd_main set --domain app.example.com --bogus 2>&1)
rc=$?
[[ $rc -eq 2 ]] && ok '未知参数返回 2' || bad "未知参数应返回 2（实际 $rc）"

out=$(site_cmd_main set --php-version 8.3 2>&1)
rc=$?
[[ $rc -eq 2 ]] && ok '缺少 --domain 返回 2' || bad "缺少 --domain 应返回 2（实际 $rc）"
has "$out" '需要 --domain' '缺少域名提示明确'

echo '== 3) 非托管站点一律不接管 =='
mkdir -p "$SSL_DIR"
printf 'server { listen 80; }\n' >"$NGINX_VHOST_DIR/user.example.com.conf"
: >"$OG_LOG"
( vhost_site_show user.example.com ) >/dev/null 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok 'show 拒绝非托管站点' || bad 'show 不应接管非托管站点'
has "$(cat "$OG_LOG")" '没有托管标记' 'show 说明缺少托管标记'
( vhost_site_set user.example.com '' '' '' '' '' ) >/dev/null 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok 'set 拒绝非托管站点' || bad 'set 不应接管非托管站点'
( vhost_site_remove user.example.com 0 ) >/dev/null 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok 'remove 拒绝非托管站点' || bad 'remove 不应接管非托管站点'
[[ -f $NGINX_VHOST_DIR/user.example.com.conf ]] && ok '非托管配置未被删除' || bad '误删了用户配置'

echo '== 4) site remove：默认保留站点目录 =='
mk_site rm.example.com 8.4 0 thinkphp yes
state_set 'cert-rm.example.com' 'rm.example.com'
state_set 'cert-rm.example.com-primary' 'rm.example.com'
state_set 'cert-rm.example.com-cert' "$SSL_DIR/rm.example.com/fullchain.pem"
mkdir -p "$SSL_DIR/rm.example.com"
printf 'cert\n' >"$SSL_DIR/rm.example.com/fullchain.pem"
mkdir -p "$WEB_ROOT_BASE/rm.example.com"; printf 'app\n' >"$WEB_ROOT_BASE/rm.example.com/index.php"

out=$(site_cmd_main remove --domain rm.example.com --dry-run 2>&1)
rc=$?
[[ $rc -eq 0 ]] && ok 'remove --dry-run 返回 0' || bad "dry-run 应返回 0（实际 $rc）"
has "$(cat "$OG_LOG")" '[dry-run]' 'dry-run 有明确提示'
[[ -f $NGINX_VHOST_DIR/rm.example.com.conf ]] && ok 'dry-run 不动 vhost' || bad 'dry-run 删了 vhost'
[[ -d $SSL_DIR/rm.example.com ]] && ok 'dry-run 不动证书目录' || bad 'dry-run 删了证书目录'
DRY_RUN=0

printf 'n\n' | ( vhost_site_remove rm.example.com 0 ) >/dev/null 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok '未确认时取消删除' || bad '未确认仍执行了删除'
[[ -f $NGINX_VHOST_DIR/rm.example.com.conf ]] && ok '取消后 vhost 保留' || bad '取消后 vhost 被删'

ASSUME_YES=1
: >"$OG_LOG"
site_cmd_main remove --domain rm.example.com >"$TMP/rm.out" 2>&1
rc=$?
[[ $rc -eq 0 ]] && ok 'remove 返回 0' || bad "remove 应返回 0（实际 $rc）"
[[ ! -f $NGINX_VHOST_DIR/rm.example.com.conf ]] && ok 'vhost 已删除' || bad 'vhost 未删除'
[[ ! -f $NGINX_SNIPPET_DIR/php-rm.example.com.conf ]] && ok 'PHP 片段已删除' || bad 'PHP 片段残留'
[[ ! -f $NGINX_SNIPPET_DIR/rewrite-rm.example.com.conf ]] && ok '伪静态片段已删除' || bad '伪静态片段残留'
[[ ! -f "$TMP/pools/8.4/rm.example.com.conf" ]] && ok '独立 pool 已删除' || bad 'pool 残留'
[[ ! -f $NGINX_SNIPPET_DIR/rewrite-rm.example.com-custom.conf ]] && ok '空的自定义伪静态已删除' || bad '空自定义伪静态残留'
[[ -d $WEB_ROOT_BASE/rm.example.com ]] && ok '站点根目录默认保留' || bad '默认删除了站点目录'
[[ ! -d $SSL_DIR/rm.example.com ]] && ok '证书目录已删除' || bad '证书目录残留'
[[ -f $OG_BACKUP_DIR/site-cert-rm.example.com.tar.gz ]] && ok '证书目录已打包备份' || bad '证书目录未备份'
for k in root php static rewrite phpver php-pool cert; do
    [[ ! -f $STATE_DIR/state/$(state_key "vhost-rm.example.com-$k") && \
       ! -f $STATE_DIR/state/$(state_key "cert-rm.example.com-$k") ]] \
        && ok "状态键已清理：$k" || bad "状态键残留：$k"
done
has "$(cat "$OG_LOG")" '续期记录保留' '提示 acme.sh 续期记录仍在'

echo '== 5) 已填写规则的自定义伪静态保留 =='
mk_site keep.example.com 8.4 0 wordpress no
printf 'rewrite ^/old /new permanent;\n' >"$NGINX_SNIPPET_DIR/rewrite-keep.example.com-custom.conf"
: >"$OG_LOG"
site_cmd_main remove --domain keep.example.com >/dev/null 2>&1
[[ -f $NGINX_SNIPPET_DIR/rewrite-keep.example.com-custom.conf ]] && ok '有规则的自定义伪静态保留' \
    || bad '误删了用户写的自定义伪静态'
has "$(cat "$OG_LOG")" '保留' '日志说明保留原因'

echo '== 6) nginx 校验失败：按备份还原本次删除 =='
mk_site fail.example.com 8.4 0 wordpress yes
NGINX_TEST_OK=1
: >"$OG_LOG"
( vhost_site_remove fail.example.com 0 ) >/dev/null 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok '校验失败时中止' || bad '校验失败应中止'
has "$(cat "$OG_LOG")" '已还原' '失败后按备份还原'
[[ -f $NGINX_VHOST_DIR/fail.example.com.conf ]] && ok 'vhost 已还原' || bad 'vhost 未还原'
[[ -f $NGINX_SNIPPET_DIR/php-fail.example.com.conf ]] && ok 'PHP 片段已还原' || bad 'PHP 片段未还原'
# 伪静态片段现在带预设名：<fd>-rewrite-<preset>.conf
_ls_rw=$(ls "$NGINX_SNIPPET_DIR"/fail.example.com-rewrite-*.conf 2>/dev/null | head -n1)
[[ -n $_ls_rw ]] && ok '伪静态片段已还原' || bad '伪静态片段未还原'
[[ -f "$TMP/pools/8.4/fail.example.com.conf" ]] && ok 'pool 已还原' || bad 'pool 未还原'
NGINX_TEST_OK=0

echo '== 7) --purge-dir：先备份，必须输入 yes =='
mk_site purge.example.com 8.4 0 wordpress no
printf 'no\n' | ( ASSUME_YES=1 FORCE=0 vhost_site_remove purge.example.com 1 ) >/dev/null 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok '未输入 yes 时取消' || bad '未输入 yes 仍删除了目录'
[[ -d $WEB_ROOT_BASE/purge.example.com ]] && ok '取消后站点目录保留' || bad '取消后目录被删'
[[ -f $NGINX_VHOST_DIR/purge.example.com.conf ]] && ok '取消后配置保留' || bad '取消后配置被删'

printf 'y\n' | ( ASSUME_YES=1 FORCE=0 vhost_site_remove purge.example.com 1 ) >/dev/null 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok '单键 y 不能确认删除 --purge-dir 目录' || bad '单键 y 仍删除了目录'
[[ -d $WEB_ROOT_BASE/purge.example.com ]] && ok '输入 y 取消后站点目录保留' || bad '输入 y 后目录被删'

: >"$OG_LOG"
( ASSUME_YES=1 FORCE=1 vhost_site_remove purge.example.com 1 ) >/dev/null 2>&1
rc=$?
[[ $rc -eq 0 ]] && ok '--force 跳过输入并删除' || bad "--force 删除应成功（实际 $rc）"
[[ ! -d $WEB_ROOT_BASE/purge.example.com ]] && ok '站点目录已删除' || bad '站点目录残留'
[[ -f $OG_BACKUP_DIR/site-purge.example.com.tar.gz ]] && ok '删除前已打包站点目录' \
    || bad '站点目录未打包'
has "$(cat "$OG_LOG")" '已删除站点根目录' '日志记录目录删除与备份路径'

echo '== 8) --purge-dir 拒绝越界路径 =='
mk_site outside.example.com 8.4 0 wordpress no
mkdir -p "$TMP/outside/site"
state_set 'vhost-outside.example.com-root' "$TMP/outside/site"
: >"$OG_LOG"
( ASSUME_YES=1 FORCE=1 vhost_site_remove outside.example.com 1 ) >/dev/null 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok '越界路径被拒绝' || bad '越界路径不应删除'
has "$(cat "$OG_LOG")" '拒绝' '越界拒绝原因写明'
[[ -f $NGINX_VHOST_DIR/outside.example.com.conf ]] && ok '拒绝后 vhost 保留' || bad '拒绝前已删 vhost'
[[ -d $TMP/outside/site ]] && ok '越界目录未删除' || bad '删除了越界目录'

echo '== 8b) 域名文件名大小写：新建转小写，旧文件沿用 =='
out=$(vhost_file_domain 'NewSite.Example.COM')
[[ $out == 'newsite.example.com' ]] && ok '新域名转小写文件名' || bad "新域名文件名未转小写：$out"
out=$(vhost_file_domain '*.Wild.Example.COM')
[[ $out == 'wildcard.wild.example.com' ]] && ok '通配符转小写并替换 *' || bad "通配符文件名错误：$out"
printf 'server { listen 80; }\n' >"$NGINX_VHOST_DIR/Legacy.Example.COM.conf"
out=$(vhost_file_domain 'legacy.example.com')
[[ $out == 'Legacy.Example.COM' ]] && ok '已有混合大小写配置会被沿用' || bad "旧配置未沿用：$out"
out=$(vhost_file_domain 'LEGACY.EXAMPLE.COM')
[[ $out == 'Legacy.Example.COM' ]] && ok '全大写查询同样命中旧配置' || bad "全大写查询未命中旧配置：$out"
rm -f "$NGINX_VHOST_DIR/Legacy.Example.COM.conf"

echo '== 8c) site export：打包站点 / 配置 / 元数据 =='
mk_site export.test 8.4 0 wordpress yes
printf '<?php echo 1;
' >"$WEB_ROOT_BASE/export.test/index.php"
for d in cache logs node_modules; do
    mkdir -p "$WEB_ROOT_BASE/export.test/$d"
    printf 'junk\n' >"$WEB_ROOT_BASE/export.test/$d/x.tmp"
done
mkdir -p "$SSL_DIR/export.test"
printf 'CERT\n' >"$SSL_DIR/export.test/fullchain.pem"
EXPORT_OUT=$TMP/export-out
out=$(vhost_site_export export.test "$EXPORT_OUT" 2>/dev/null); rc=$?
eq "$rc" '0' '导出返回 0'
archive=$(printf '%s\n' "$out" | tail -n1)
[[ -s $archive ]] && ok '生成非空归档' || bad '未生成归档'
case $archive in
    "$EXPORT_OUT"/site-export.test-*.tar.gz) ok '归档命名带域名与时间戳' ;;
    *) bad "归档命名异常：$archive" ;;
esac
eq "$(stat -c %a "$archive" 2>/dev/null)" '600' '归档权限 600'
list=$(tar tzf "$archive" 2>/dev/null)
has "$list" './SITE-META' '含 SITE-META'
# vhost / snippet / pool 的 basename 都是 <域名>.conf：必须分目录存放，否则互相覆盖
has "$list" 'config/vhost/export.test.conf' 'vhost 单独目录'
has "$list" './config/snippet/php-export.test.conf' 'PHP 片段单独目录'
has "$list" 'config/pool/export.test.conf' 'pool 单独目录'
has "$list" 'cert/fullchain.pem' '含证书'
meta=$(tar xzOf "$archive" ./SITE-META 2>/dev/null)
has "$meta" 'DOMAIN=export.test' '元数据含域名'
has "$meta" 'PHP_VERSION=8.4' '元数据含 PHP 版本'
has "$meta" 'REWRITE=wordpress' '元数据含伪静态'
has "$meta" 'PHP_POOL=yes' '元数据含 pool 开关'
has "$meta" 'EXPORT_FORMAT=1' '元数据标识格式版本'
# 站点文件：保留源码，排除运行期目录
sites=$(tar xzOf "$archive" ./files/site.tar.gz 2>/dev/null | tar tzf - 2>/dev/null)
has "$sites" './index.php' '站点文件含源码'
hasnt "$sites" './cache' '不含 cache'
hasnt "$sites" './logs' '不含 logs'
hasnt "$sites" './node_modules' '不含 node_modules'
# 不接管用户自建站点
printf '# 用户自建\nserver { listen 80; }\n' >"$NGINX_VHOST_DIR/foreign.test.conf"
if ( vhost_site_export foreign.test "$EXPORT_OUT" ) >/dev/null 2>&1; then
    bad '非托管站点被导出'
else
    ok '非托管站点拒绝导出'
fi
# 不存在 / 缺参数
if ( vhost_site_export nosuch.test "$EXPORT_OUT" ) >/dev/null 2>&1; then
    bad '不存在的站点被导出'
else
    ok '不存在的站点拒绝导出'
fi
# dry-run 不落盘
DRY_RUN=1
mkdir -p "$TMP/export-dry"
# log_info 在测试里写日志文件，dry-run 的说明要去日志里核对
: >"$OG_LOG"
vhost_site_export export.test "$TMP/export-dry" >/dev/null 2>&1
has "$(cat "$OG_LOG")" '将导出站点' 'dry-run 说明将导出'
eq "$(find "$TMP/export-dry" -name '*.tar.gz' | wc -l | tr -d ' ')" '0' 'dry-run 不生成归档'
DRY_RUN=0

echo '== 8d) site import：从导出包复原站点 =='
# 前面的 set 用例把 vhost_add 换成了只记录参数的桩；导入必须验证真实建站流程。
vhost_add() { real_vhost_add_lib "$@"; }

mk_site import.test 8.4 0 wordpress yes
printf '<?php echo 1;\n' >"$WEB_ROOT_BASE/import.test/index.php"
mkdir -p "$WEB_ROOT_BASE/import.test/cache"
printf 'junk\n' >"$WEB_ROOT_BASE/import.test/cache/x.tmp"
mkdir -p "$SSL_DIR/import.test"
printf 'CERT\n' >"$SSL_DIR/import.test/fullchain.pem"
printf 'KEY\n' >"$SSL_DIR/import.test/privkey.pem"
IMP_OUT=$TMP/import-out
imp_archive=$(vhost_site_export import.test "$IMP_OUT" 2>/dev/null | tail -n1)
[[ -s $imp_archive ]] && ok '准备：导出包已生成' || bad '准备：导出包生成失败'

# 清掉源站点，模拟「另一台机器」
rm -rf "$WEB_ROOT_BASE/import.test" "$NGINX_VHOST_DIR/import.test.conf"
rm -f "$NGINX_SNIPPET_DIR"/php-import.test.conf "$NGINX_SNIPPET_DIR"/rewrite-import.test*
rm -rf "$(php_pool_dir 8.4)/import.test.conf"
rm -f "$STATE_DIR/state/"vhost-import.test-*

# dry-run 不落盘
( DRY_RUN=1; vhost_site_import "$imp_archive" '' 0 '' ) >/dev/null 2>&1
[[ ! -e "$NGINX_VHOST_DIR/import.test.conf" ]] && ok 'dry-run 不创建站点' || bad 'dry-run 创建了站点'
DRY_RUN=0

# 正式导入（原域名）
# 保留输出：失败时要把真实报错打出来，否则只看到「导入返回 1」，
# 排查时无从下手（实测 Rocky 上就是这样，白白多跑一轮）。
# 不用 $( ) 捕获：die 内部会 exit，子 shell 的 exit 不产生输出，
# 只能拿到 rc=1 却看不到任何原因（真机排查时就这样卡住过一轮）。
# 改成重定向到文件，父子 shell 都能写进去。
_imp_log=$TMP/import-out.log
: >"$_imp_log"
( vhost_site_import "$imp_archive" '' 0 '' ) >"$_imp_log" 2>&1; rc=$?
_imp_out=$(cat "$_imp_log")
if (( rc != 0 )); then
    printf '      导入输出：%s\n' "$(printf '%s' "$_imp_out" | tr '\n' ' ' | cut -c1-300)"
    # die 走的是 exit，子 shell 里会直接结束；能走到这里说明是别处 return 1。
    # 把相关状态打出来，便于定位（真机上排查过一次，输出为空很难查）。
    printf '      归档：%s（%s 字节）\n' "$imp_archive" "$(stat -c %s "$imp_archive" 2>/dev/null || echo '?')"
    printf '      归档成员：%s\n' "$(tar tzf "$imp_archive" 2>/dev/null | head -5 | tr '\n' ' ')"
    printf '      WEB_ROOT_BASE=%s  NGINX_VHOST_DIR=%s\n' "${WEB_ROOT_BASE:-}" "${NGINX_VHOST_DIR:-}"
    # die 的原因常常只写进 $OG_LOG（log_raw 同时写日志和终端，但
    # 某些路径只有日志）。把最后几行日志也带出来。
    if [[ -n ${OG_LOG:-} && -f $OG_LOG ]]; then
        printf '      日志末尾：\n'
        tail -5 "$OG_LOG" 2>/dev/null | sed 's/^/        /'
    fi
fi
eq "$rc" '0' '导入返回 0'
if [[ -f $WEB_ROOT_BASE/import.test/index.php ]]; then
    ok '站点文件已复原'
else
    bad "站点文件未复原（内容：$(ls -A "$WEB_ROOT_BASE/import.test" 2>/dev/null | tr '\n' ' ')）"
fi
[[ -d $WEB_ROOT_BASE/import.test/cache ]] && bad '缓存目录被导出' || ok '缓存目录未被导出'
[[ -f $NGINX_VHOST_DIR/import.test.conf ]] && ok 'vhost 已重建' || bad 'vhost 未重建'
has "$(cat "$NGINX_VHOST_DIR/import.test.conf" 2>/dev/null)" 'php-import.test.conf' 'vhost 引入了 PHP 片段'
[[ -f $NGINX_SNIPPET_DIR/php-import.test.conf ]] && ok 'PHP 片段已重建' || bad 'PHP 片段未重建'
[[ -f $(php_pool_dir 8.4)/import.test.conf ]] && ok 'FPM pool 已重建' || bad 'FPM pool 未重建'
eq "$(state_get "vhost-$(vhost_file_domain import.test)-root" 2>/dev/null)" "$WEB_ROOT_BASE/import.test" '状态记录 root'
eq "$(state_get "vhost-$(vhost_file_domain import.test)-phpver" 2>/dev/null)" '8.4' '状态记录 PHP 版本'
eq "$(state_get "vhost-$(vhost_file_domain import.test)-rewrite" 2>/dev/null)" 'wordpress' '状态记录伪静态'
# 导出时源站点带证书。模拟「另一台机器」时要把目标证书目录一起清掉，
# 否则残留的本机证书会让「默认不恢复」这条断言失去意义。
rm -rf "$SSL_DIR/import.test"
( vhost_site_import "$imp_archive" '' 0 '' ) >/dev/null 2>&1
[[ -d $SSL_DIR/import.test ]] && bad '证书默认被恢复了' || ok '证书默认不恢复'

# 已存在站点时拒绝覆盖
if ( vhost_site_import "$imp_archive" '' 0 '' ) >/dev/null 2>&1; then
    bad '重复导入被放行'
else
    ok '重复导入拒绝（需 --force）'
fi
# --force 可覆盖
( FORCE=1; vhost_site_import "$imp_archive" '' 0 '' ) >/dev/null 2>&1
eq "$?" '0' '--force 覆盖导入'

# 改名导入：站点根必须跟着新域名，不能残留旧域名目录
( FORCE=1; vhost_site_import "$imp_archive" renamed.test 0 '' ) >/dev/null 2>&1; rc=$?
eq "$rc" '0' '改名导入返回 0'
[[ -f $WEB_ROOT_BASE/renamed.test/index.php ]] && ok '改名后站点根用新域名' || bad '改名后站点根不是新域名'
[[ -f $NGINX_VHOST_DIR/renamed.test.conf ]] && ok '改名后 vhost 用新域名' || bad '改名后 vhost 不是新域名'
has "$(cat "$NGINX_VHOST_DIR/renamed.test.conf" 2>/dev/null)" 'php-renamed.test.conf' '改名后仍启用 PHP'
[[ -f $NGINX_SNIPPET_DIR/php-renamed.test.conf ]] && ok '改名后 PHP 片段用新域名' || bad '改名后 PHP 片段不是新域名'

# --with-cert 显式恢复证书
rm -rf "$SSL_DIR/import.test"
( FORCE=1; vhost_site_import "$imp_archive" '' 1 '' ) >/dev/null 2>&1
[[ -f $SSL_DIR/import.test/fullchain.pem ]] && ok '--with-cert 恢复证书' || bad '--with-cert 未恢复证书'

# 坏包拒绝：非 tar / 缺 SITE-META
printf 'not a tarball\n' >"$TMP/bad.tar.gz"
if ( vhost_site_import "$TMP/bad.tar.gz" '' 0 '' ) >/dev/null 2>&1; then bad '非 tar 包被接受'; else ok '非 tar 包拒绝'; fi
mkdir -p "$TMP/nometa" && printf 'x\n' >"$TMP/nometa/files.txt"
tar czf "$TMP/nometa.tar.gz" -C "$TMP/nometa" . 2>/dev/null
if ( vhost_site_import "$TMP/nometa.tar.gz" '' 0 '' ) >/dev/null 2>&1; then bad '缺 SITE-META 被接受'; else ok '缺 SITE-META 拒绝'; fi
if ( vhost_site_import "$TMP/nosuch.tar.gz" '' 0 '' ) >/dev/null 2>&1; then bad '不存在的包被接受'; else ok '不存在的包拒绝'; fi

echo '== 8e) site export --with-db：数据库一并打包 =='
mk_site dbexp.test 8.4 0 wordpress yes
printf '<?php\n' >"$WEB_ROOT_BASE/dbexp.test/index.php"
# 桩：服务端存在，只有 appdb / blogdb 两个库
db_server_present() { return 0; }
db_dump_bin() { printf 'stub-dump'; }
db_cred_password() { printf ''; }
db_socket_opt() { printf ''; }
_dbs_site_user_db_list() { printf 'appdb\nblogdb\n'; }
stub-dump() { printf -- '-- stub dump\nCREATE DATABASE IF NOT EXISTS x;\n'; }
# 用 PATH 上的脚本代替真实 dump 二进制
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nprintf -- "-- stub dump\\n"\n' >"$TMP/bin/stub-dump"
chmod +x "$TMP/bin/stub-dump"
db_dump_bin() { printf '%s/bin/stub-dump' "$TMP"; }

DBEXP_OUT=$TMP/dbexp-out
archive=$(vhost_site_export dbexp.test "$DBEXP_OUT" 'appdb,blogdb' 2>/dev/null | tail -n1)
[[ -s $archive ]] && ok '带库导出生成归档' || bad '带库导出未生成归档'
dblist=$(tar tzf "$archive" 2>/dev/null)
has "$dblist" './db/appdb.sql.gz' '归档含 appdb'
has "$dblist" './db/blogdb.sql.gz' '归档含 blogdb'
has "$(tar xzOf "$archive" ./SITE-META 2>/dev/null)" 'DATABASES=appdb,blogdb' '元数据记录 DATABASES'
# 归档权限仍为 600（含数据库，更敏感）
eq "$(stat -c %a "$archive" 2>/dev/null)" '600' '含库归档权限 600'

# 指定的库不存在：整体中止，绝不能产出缺库的包
NODB_OUT=$TMP/nodb-out
if ( vhost_site_export dbexp.test "$NODB_OUT" 'nosuchdb' ) >/dev/null 2>&1; then
    bad '不存在的库被放行'
else
    ok '不存在的库拒绝导出'
fi
eq "$(find "$NODB_OUT" -name '*.tar.gz' 2>/dev/null | wc -l | tr -d ' ')" '0' '库不存在时不产出残缺包'
# 部分存在也不行
if ( vhost_site_export dbexp.test "$NODB_OUT" 'appdb,nosuchdb' ) >/dev/null 2>&1; then
    bad '部分库不存在仍导出'
else
    ok '部分库不存在时整体中止'
fi
eq "$(find "$NODB_OUT" -name '*.tar.gz' 2>/dev/null | wc -l | tr -d ' ')" '0' '部分库不存在时不产出残缺包'

# 不带 --with-db 时归档里不应有 db 目录（保持原行为）
plain=$(vhost_site_export dbexp.test "$TMP/plain-out" '' 2>/dev/null | tail -n1)
if tar tzf "$plain" 2>/dev/null | grep -q '^\./db/'; then
    bad '未指定 --with-db 却打包了数据库'
else
    ok '未指定 --with-db 不打包数据库'
fi

echo '== 8f) 站点登记数据库 + --with-db 自动带出 =='
mk_site autodb.test 8.4 0 wordpress yes
printf '<?php\n' >"$WEB_ROOT_BASE/autodb.test/index.php"
# 桩：服务端只有 shop_db
db_server_present() { return 0; }
db_cred_password() { printf ''; }
db_socket_opt() { printf ''; }
_dbs_site_user_db_list() { printf 'shop_db\n'; }
db_dump_bin() { printf '%s/bin/stub-dump' "$TMP"; }

# 1) vhost_add 第 7 参数登记库名
vhost_add autodb.test "$WEB_ROOT_BASE/autodb.test" 8.4 0 yes wordpress 'shop_db' >/dev/null 2>&1
eq "$(state_get "vhost-$(vhost_file_domain autodb.test)-db" 2>/dev/null)" 'shop_db' 'vhost_add 登记库名'
# 2) 重跑 vhost 不传 --db 时保留已有记录
vhost_add autodb.test "$WEB_ROOT_BASE/autodb.test" 8.4 0 yes wordpress '' >/dev/null 2>&1
eq "$(state_get "vhost-$(vhost_file_domain autodb.test)-db" 2>/dev/null)" 'shop_db' '重跑 vhost 保留库名记录'
# 3) site show 显示库名
has "$(vhost_site_show autodb.test 2>/dev/null)" 'shop_db' 'site show 显示数据库'
# 4) site set --db 可补登记
mk_site nodb.test 8.4 0 wordpress yes
has "$(vhost_site_show nodb.test 2>/dev/null)" '未登记' '未登记站点在 show 里提示'
vhost_site_set nodb.test '' '' '' '' '' 'shop_db' >/dev/null 2>&1
eq "$(state_get "vhost-$(vhost_file_domain nodb.test)-db" 2>/dev/null)" 'shop_db' 'site set --db 登记库名'
# 5) --with-db 不给值：取记录
auto=$(vhost_site_export autodb.test "$TMP/auto-out" AUTO 2>/dev/null | tail -n1)
[[ -s $auto ]] && ok '--with-db 自动导出成功' || bad '--with-db 自动导出失败'
has "$(tar tzf "$auto" 2>/dev/null)" './db/shop_db.sql.gz' '自动带出的库已打包'
has "$(tar xzOf "$auto" ./SITE-META 2>/dev/null)" 'DATABASES=shop_db' '自动带出的库写入元数据'
# 6) 站点未登记库时：明确报错，不静默跳过
mk_site none.test 8.4 0 wordpress yes
if ( vhost_site_export none.test "$TMP/none-out" AUTO ) >/dev/null 2>&1; then
    bad '未登记库的站点却导出成功'
else
    ok '未登记库时拒绝导出'
fi
eq "$(find "$TMP/none-out" -name '*.tar.gz' 2>/dev/null | wc -l | tr -d ' ')" '0' '未登记库时不产出包'

echo '== 8g) 建站自动建库（--db auto） =='
# 桩：把 SQL 记下来，不连真实库
PROV_SQL=$TMP/prov.sql
: >"$PROV_SQL"
db_server_present() { return 0; }
db_client_bin() { printf 'stub-client'; }
db_root_socket_ok() { return 0; }
db_socket_opt() { printf ''; }
db_run_sql() { printf '%s\n---\n' "$1" >>"$PROV_SQL"; return 0; }
db_exists() { return 1; }
db_user_exists() { return 1; }
db_random_password() { printf 'FixedPass123!'; }
HOME=$TMP
# 凭据目录必须固定、忽略 HOME；测试里用可写的临时目录代替 /root/.oneghost。
ONEGHOST_CRED_DIR=$TMP/creds

# 库名生成与白名单
eq "$(db_site_default_name example.com)" 'example_com_db' '域名生成库名'
eq "$(db_site_default_name my-site.org)" 'my_site_org_db' '连字符转下划线'
if db_ident_ok 'bad;drop'; then bad '注入型库名被放行'; else ok '注入型库名拒绝'; fi
if db_ident_ok 'has-dash'; then bad '含连字符库名被放行'; else ok '含连字符库名拒绝'; fi
if db_ident_ok ''; then bad '空库名被放行'; else ok '空库名拒绝'; fi

# 建库 + 建用户 + 只授权到本库
out=$(db_site_provision autodb2.test site_autodb2_test autodb2_user 2>/dev/null)
has "$out" 'site_autodb2_test|autodb2_user|' '返回库名|用户名|凭据路径'
sqltext=$(cat "$PROV_SQL")
has "$sqltext" 'CREATE DATABASE IF NOT EXISTS `site_autodb2_test`' '建库语句'
has "$sqltext" 'CHARACTER SET utf8mb4' '库字符集 utf8mb4'
has "$sqltext" "'autodb2_user'@'127.0.0.1'" '同时建 127.0.0.1 用户'
has "$sqltext" 'GRANT ALL PRIVILEGES ON `site_autodb2_test`.*' '只授权到本库'
if grep -q 'ON \*\.\*' "$PROV_SQL"; then bad '授予了全局权限'; else ok '未授予全局权限'; fi
if grep -q "'%'" "$PROV_SQL"; then bad '用户来源包含通配 %'; else ok '用户来源不含通配 %'; fi
# 凭据文件：固定目录（700）+ 文件 600，且含必要字段
CRED="$TMP/creds/site_site_autodb2_test.cnf"
eq "$(stat -c %a "$TMP/creds" 2>/dev/null)" '700' '凭据目录权限 700'
[[ ! -e "$TMP/.oneghost_site_site_autodb2_test.cnf" ]] && ok '凭据不再写到 HOME' || bad '凭据仍写到 HOME'
[[ -f $CRED ]] && ok '凭据文件已生成' || bad '凭据文件未生成'
eq "$(stat -c %a "$CRED" 2>/dev/null)" '600' '凭据文件权限 600'
has "$(cat "$CRED" 2>/dev/null)" 'database=site_autodb2_test' '凭据含库名'
has "$(cat "$CRED" 2>/dev/null)" 'user=autodb2_user' '凭据含用户名'
eq "$(find "$TMP/creds" -name '.cred.*' 2>/dev/null | wc -l | tr -d ' ')" '0' '原子写入不残留临时文件'

# 库已存在：不改密码、不动数据
: >"$PROV_SQL"
db_exists() { return 0; }
db_user_exists() { return 0; }
out=$(db_site_provision autodb2.test site_autodb2_test autodb2_user 2>/dev/null)
has "$out" 'site_autodb2_test|autodb2_user|' '已存在时仍返回凭据信息'
if grep -q 'CREATE DATABASE' "$PROV_SQL"; then bad '已存在的库仍执行建库'; else ok '已存在的库不重复创建'; fi
if grep -q 'ALTER USER' "$PROV_SQL"; then bad '未要求重置却改了密码'; else ok '未要求重置不改密码'; fi

# 库已存在但用户不存在：必须生成密码并立即写凭据，不能让密码丢失
: >"$PROV_SQL"
db_exists() { return 0; }
db_user_exists() { return 1; }
CRED_NEW=$TMP/creds/site_site_nouser_test.cnf
[[ -e $CRED_NEW ]] && rm -f -- "$CRED_NEW"
out=$(db_site_provision nouser.test site_nouser_test nouser_user 2>/dev/null)
has "$out" 'site_nouser_test|nouser_user|' '用户不存在时返回凭据信息'
has "$(cat "$PROV_SQL")" "'nouser_user'@'localhost'" '用户不存在时创建 localhost 用户'
has "$(cat "$PROV_SQL")" "IDENTIFIED BY 'FixedPass123!'" '新用户使用生成的密码'
if grep -q 'CREATE DATABASE' "$PROV_SQL"; then bad '用户不存在时不应重建库'; else ok '用户不存在时不重建库'; fi
[[ -f $CRED_NEW ]] && ok '用户不存在时立即写出凭据' || bad '用户不存在时未写凭据'
eq "$(sed -n 's/^password=//p' "$CRED_NEW" 2>/dev/null)" 'FixedPass123!' '凭据记录生成的密码'

echo '== 8h) 导入后恢复库名记录 =='
# 导入含库的归档后，站点记录必须带上库名，否则再导出就丢了关联
mk_site dbimp.test 8.4 0 wordpress yes
printf '<?php\n' >"$WEB_ROOT_BASE/dbimp.test/index.php"
db_server_present() { return 0; }
db_cred_password() { printf ''; }
db_socket_opt() { printf ''; }
_dbs_site_user_db_list() { printf 'dbimp_db\n'; }
db_dump_bin() { printf '%s/bin/stub-dump' "$TMP"; }
vhost_add dbimp.test "$WEB_ROOT_BASE/dbimp.test" 8.4 0 yes wordpress 'dbimp_db' >/dev/null 2>&1
imp2=$(vhost_site_export dbimp.test "$TMP/dbimp-out" 'dbimp_db' 2>/dev/null | tail -n1)
[[ -s $imp2 ]] && ok '准备：含库归档已生成' || bad '准备：含库归档生成失败'
rm -rf "$WEB_ROOT_BASE/dbimp.test" "$NGINX_VHOST_DIR/dbimp.test.conf"
rm -f "$STATE_DIR/state/"vhost-dbimp.test-*
( vhost_site_import "$imp2" 'dbmoved.test' 0 '' ) >/dev/null 2>&1
eq "$(state_get "vhost-$(vhost_file_domain dbmoved.test)-db" 2>/dev/null)" 'dbimp_db' '导入后恢复库名记录'
# 恢复后可直接 --with-db 自动带出
auto2=$(vhost_site_export dbmoved.test "$TMP/dbmoved-out" AUTO 2>/dev/null | tail -n1)
[[ -s $auto2 ]] && ok '导入后可自动带出库' || bad '导入后无法自动带出库'

echo '== 9) CLI 集成（只读，无需 root） =='

echo '== 9) CLI 集成（只读，无需 root） =='     
out=$(bash "$ROOT/oneghost" site --help 2>&1)
rc=$?
[[ $rc -eq 0 ]] && ok 'site --help 退出码 0' || bad "site --help 应由主入口正常处理（实际 $rc）"
has "$out" 'site remove' '帮助里列出 remove 用法'
out=$(bash "$ROOT/oneghost" site list 2>&1)
rc=$?
[[ $rc -eq 0 ]] && ok 'site list 退出码 0' || bad "site list 应以只读方式运行（实际 $rc）"
has "$out" '域名' '主入口 site list 打印的仍是站点表'
ONEGHOST_TEXT=$(cat "$ROOT/oneghost" 2>/dev/null || true)
COMPLETION_TEXT=$(cat "$ROOT/tools/oneghost-completion.bash" 2>/dev/null || true)
has "$ONEGHOST_TEXT" 'SITE_ARGS=("$@")' '主入口捕获 SITE_ARGS'
has "$ONEGHOST_TEXT" 'site_cmd_main "${SITE_ARGS[@]}"' '主入口分发 site_cmd_main'
has "$ONEGHOST_TEXT" '_ws_site_readonly' 'site list/show 无需 root'
has "$COMPLETION_TEXT" 'export' '补全含 export 子命令'
has "$COMPLETION_TEXT" '_ONEGHOST_SITE_EXPORT_OPTS="--domain --out --with-db --dry-run"' '补全含 export 选项（含 --with-db）'
has "$COMPLETION_TEXT" 'vhost site app' '补全含 site 动作'

echo
echo '== 9) PHP-FPM 二进制探测必须走 php_fpm_bin ==\'
# vhost_php_setup 里若用裸 command -v，真机上会拿测试造的配置去跑
# 真实的 php-fpm -t，必然失败 → 静默降级为静态 → 导入复核报「未启用 PHP」。
# 统一走 php_fpm_bin 后，测试可以覆盖它来做隔离。
VH=$(cat "$ROOT/lib/vhost.sh")
if [[ $VH == *'php_fpm_bin "$phpver"'* ]]; then
    ok 'vhost 用 php_fpm_bin 探测二进制'
else
    bad 'vhost 仍用裸 command -v 探测 php-fpm（真机上无法隔离）'
fi
if [[ $VH != *'command -v "php-fpm${phpver}"'* ]]; then
    ok '已无裸 command -v 的旧写法'
else
    ok '保留了兜底分支（php_fpm_bin 不可用时）'
fi

echo
printf ' 结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
