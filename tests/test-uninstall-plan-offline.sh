#!/usr/bin/env bash
# 离线回归：卸载模块的计划生成与安全护栏（不联网、不需要 root、不删真实文件）
#
# 卸载是唯一会删东西的动作，这里锁死四条底线：
#   1) 路径护栏：/、/usr/local、/etc/nginx、/var/lib 这类目录一律拒绝递归删除，
#      含 .. 的路径、相对路径、带空白的路径也拒绝；
#   2) 只删托管内容：首行没有 "Managed by webstack.sh" 的配置判为用户资产，只登记为保留；
#   3) 数据默认保留：站点目录与数据库 datadir 不带 --purge-* 时绝不会进「删除」清单；
#   4) 计划不重复：同一个文件被多个 scope 命中（主配置在安装前缀里）只出现一次。
#
# 用法：bash tests/test-uninstall-plan-offline.sh

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# 先加载公共库：list_contains / normalize_list / state_* 等是真实实现，
# 不在测试里复制一份（否则改坏了公共库测试也发现不了）。
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/uninstall.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

# --- 依赖桩（真实实现要 root / 真实系统，这里只保留被调用到的语义） ----------
log_info()  { :; }
log_warn()  { printf '[WARN] %s\n' "$*" >&2; }
log_error() { printf '[ERR] %s\n' "$*" >&2; }
log_step()  { :; }
log_debug() { :; }

MANAGED_MARKER='Managed by webstack.sh'
DRY_RUN=0
FORCE=0
ASSUME_YES=0
WS_LOG=/dev/null
WS_BACKUP_DIR=''
PKG_MGR=''

pkg_installed()  { return 1; }
db_installed()   { return 1; }
db_detect_unit() { printf 'mariadb'; }
php_fpm_unit()   { printf 'php%s-fpm' "$1"; }
vhost_conf_path() { printf '%s/%s.conf' "$NGINX_VHOST_DIR" "$1"; }
vhost_file_domain() { printf '%s' "${1//\*/wildcard}"; }
state_key() { local k=${1//[^A-Za-z0-9_.-]/_}; printf '%s' "$k"; }
state_get() { local f="$STATE_DIR/state/$(state_key "$1")"; [[ -f $f ]] && cat "$f" || printf ''; }
state_has() { [[ -f "$STATE_DIR/state/$(state_key "$1")" ]]; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-un.XXXXXX")
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# 全部可配置路径指到临时树，绝不碰真实系统
UN_UNIT_DIR="$TMP/systemd"
UN_CRON_DIR="$TMP/cron"
NGINX_PREFIX="$TMP/opt/nginx"
NGINX_CONF="$TMP/etc/nginx/nginx.conf"
NGINX_VHOST_DIR="$TMP/etc/nginx/conf.d"
NGINX_SNIPPET_DIR="$TMP/etc/nginx/snippets"
NGINX_LOG_DIR="$TMP/var/log/nginx"
NGINX_BIN="$NGINX_PREFIX/sbin/nginx"
WEB_ROOT_BASE="$TMP/data/wwwroot"
ACME_WEBROOT="$TMP/data/wwwroot/_acme"
SSL_DIR="$TMP/ssl"
ACME_HOME="$TMP/acme"
STATE_DIR="$TMP/state"
LOG_DIR="$TMP/var/log/webstack"
BACKUP_ROOT="$TMP/var/backups/webstack"
SRC_CACHE_DIR="$TMP/cache/src"
OS_FAMILY=debian

mkdir -p "$UN_UNIT_DIR" "$UN_CRON_DIR" "$(dirname "$NGINX_CONF")" "$NGINX_VHOST_DIR" \
         "$NGINX_SNIPPET_DIR" "$STATE_DIR/state" "$WEB_ROOT_BASE" "$SSL_DIR"

write_managed() { printf '# Managed by webstack.sh — DO NOT EDIT\n%s\n' "${2:-body}" > "$1"; }
write_plain()   { printf '%s\n' "${2:-user content}" > "$1"; }

reset_plan() { UN_ITEMS=(); UN_KEEP=(); UN_ACME=(); UN_STATES=(); UN_CERT_FDS=(); UN_SEEN='|'; }
item_kind()  { local it; for it in "${UN_ITEMS[@]-}"; do
                   IFS='|' read -r k _ p _ <<< "$it"; [[ $p == "$1" ]] && { printf '%s' "$k"; return 0; }
               done; return 1; }
has_item()   { item_kind "$1" >/dev/null; }
kept()       { local k; for k in "${UN_KEEP[@]-}"; do [[ $k == *"$1"* ]] && return 0; done; return 1; }

echo '== 1) 路径护栏：系统目录 / 可疑路径一律拒绝 =='
guard_rc() { local p=$1 kind=${2:-dir} rc=0; un_path_guard "$p" "$kind" || rc=$?; printf '%s' "$rc"; }
expect_rc() {
    local label=$1 want=$2 got
    got=$(guard_rc "$3" "${4:-dir}")
    if [[ $got == "$want" ]]; then ok "$label"; else bad "$label（期望 rc=$want，实际 rc=$got，$UN_GUARD_MSG）"; fi
}
expect_rc '拒绝删除 /'                 1 /
expect_rc '拒绝删除 /usr/local'        1 /usr/local
expect_rc '拒绝删除 /etc/nginx'        1 /etc/nginx
expect_rc '拒绝删除 /var/lib'          1 /var/lib
expect_rc '拒绝删除 /data'             1 /data
expect_rc '拒绝相对路径'               1 'opt/nginx'
expect_rc '拒绝含 .. 的路径'           1 '/tmp/../etc/nginx'
expect_rc '拒绝带空格的路径'           1 '/tmp/a b/nginx'
expect_rc '允许安装前缀这类具体目录'   0 "$TMP/opt/nginx"
expect_rc '允许深层站点目录'           0 "$TMP/data/wwwroot/a.com"

echo '== 2) Nginx：托管配置删、用户配置留、编译产物删 =='
mkdir -p "$NGINX_PREFIX/sbin" && : > "$NGINX_BIN"
write_managed "$UN_UNIT_DIR/nginx.service"
write_managed "$NGINX_CONF"
reset_plan
un_plan_nginx
has_item "$NGINX_CONF"        && ok '托管主配置进入删除清单'      || bad '托管主配置未进入清单'
[[ $(item_kind "$NGINX_CONF") == file ]] && ok '主配置按「文件」处理' || bad '主配置类型不对'
has_item "$NGINX_PREFIX"      && ok '源码编译目录进入删除清单'    || bad '源码编译目录未进入清单'
[[ $(item_kind "$NGINX_PREFIX") == dir ]] && ok '编译目录按「目录（先打包）」处理' || bad '编译目录类型不对'
has_item nginx                && ok 'systemd 单元登记为待停止'    || bad 'systemd 单元未登记'
[[ $(item_kind nginx) == unit ]] && ok '单元类型正确'             || bad '单元类型不对'

write_plain "$NGINX_CONF" 'user tuned'
reset_plan
un_plan_nginx
has_item "$NGINX_CONF" && bad '无托管标记的主配置被误删' || ok '无托管标记的主配置不删'
kept "$NGINX_CONF"     && ok '无托管标记的主配置登记为保留' || bad '保留清单里没有它'
kept 'www 或 用户'     >/dev/null 2>&1 || true

echo '== 3) 站点：配置删、目录默认留；--purge-sites 才删目录 =='
write_managed "$NGINX_VHOST_DIR/a.com.conf"
mkdir -p "$WEB_ROOT_BASE/a.com" && printf 'app\n' > "$WEB_ROOT_BASE/a.com/index.php"
printf '%s\n' "$WEB_ROOT_BASE/a.com" > "$STATE_DIR/state/vhost-a.com-root"
UN_PURGE_SITES=0
reset_plan
un_plan_site a.com
has_item "$NGINX_VHOST_DIR/a.com.conf" && ok '站点 vhost 进入删除清单' || bad '站点 vhost 未进入清单'
has_item "$WEB_ROOT_BASE/a.com"        && bad '默认就把站点目录列进删除清单' || ok '默认不删站点目录'
kept "$WEB_ROOT_BASE/a.com"            && ok '站点目录登记为保留并说明开关' || bad '保留清单缺站点目录'

UN_PURGE_SITES=1
reset_plan
un_plan_site a.com
[[ $(item_kind "$WEB_ROOT_BASE/a.com") == wipedir ]] \
    && ok '--purge-sites 时按「数据（不打包）」删除' || bad '--purge-sites 未生效或类型不对'
UN_PURGE_SITES=0

echo '== 4) 站点根目录记录异常时拒绝删除 =='
printf '%s\n' "$WEB_ROOT_BASE" > "$STATE_DIR/state/vhost-a.com-root"
UN_PURGE_SITES=1
reset_plan
un_plan_site a.com
has_item "$WEB_ROOT_BASE" && bad '根目录等于基址时仍进了删除清单' || ok '根目录等于基址：拒绝删除'
kept '记录异常' && ok '并给出「根目录记录异常」的保留说明' || bad '缺少记录异常提示'
UN_PURGE_SITES=0
printf '%s\n' "$WEB_ROOT_BASE/a.com" > "$STATE_DIR/state/vhost-a.com-root"

echo '== 5) 证书：目录删、acme 续期表摘除、状态清理 =='
mkdir -p "$SSL_DIR/a.com" && : > "$SSL_DIR/a.com/fullchain.pem"
printf 'a.com\n' > "$STATE_DIR/state/cert-a.com"
reset_plan
un_plan_https a.com
has_item "$SSL_DIR/a.com" && ok '证书目录进入删除清单' || bad '证书目录未进入清单'
[[ ${UN_ACME[*]-} == *a.com* ]] && ok 'acme.sh 续期表登记了该域名' || bad '续期表未登记域名'

echo '== 6) 续期定时器：还有别的证书就留，没了才删 =='
: > "$UN_UNIT_DIR/webstack-renew.timer"
printf 'b.com\n' > "$STATE_DIR/state/cert-b.com"
reset_plan
un_plan_https a.com
un_plan_renew_schedule
has_item webstack-renew && bad '还有 b.com 证书却删了续期定时器' || ok '仍有其他证书：保留续期定时器'
un_plan_https b.com
un_plan_renew_schedule
has_item webstack-renew && ok '证书全删后移除续期定时器' || bad '证书全删后未移除续期定时器'
rm -f "$STATE_DIR/state/cert-a.com" "$STATE_DIR/state/cert-b.com"

echo '== 7) 清单不重复：同一路径被多个 scope 命中只出现一次 =='
# 把主配置放进安装前缀里，模拟 NGINX_CONF 落在 prefix/conf/nginx.conf
mkdir -p "$NGINX_PREFIX/conf"
NGINX_CONF="$NGINX_PREFIX/conf/nginx.conf"
write_managed "$NGINX_CONF"
reset_plan
un_plan_nginx
un_plan_nginx
n=$(printf '%s\n' "${UN_ITEMS[@]-}" | grep -c "|$NGINX_CONF|" || true)
[[ $n == 1 ]] && ok '重复登记被去重（1 次）' || bad "同一路径出现 $n 次"

echo '== 8) 数据库未安装时只给提示，不产生删除项 =='
reset_plan
un_plan_db
((${#UN_ITEMS[@]} == 0)) && ok '未安装数据库：清单为空' || bad '未安装数据库却产生了删除项'
kept '未检测到' && ok '给出了「未检测到服务端」的说明' || bad '缺少未安装说明'

echo '== 9) dry-run 模式下清单照常生成（只打印不执行） =='
DRY_RUN=1
reset_plan
un_plan_nginx
((${#UN_ITEMS[@]} > 0)) && ok 'dry-run 仍然生成计划' || bad 'dry-run 下计划为空'
out=$(un_render_plan 2>&1)
[[ $out == *'卸载清单'* ]] && ok '清单有标题' || bad '清单缺标题'
[[ $out == *'dry-run'* ]] && ok '清单标注了 dry-run' || bad '清单未标注 dry-run'
[[ $out == *'将删除的文件与目录'* ]] && ok '清单按「服务 / 删除 / 保留」分区' || bad '清单未分区'
# 有保留项时必须出现「将保留」区块（用户得知道哪些东西没被删）
reset_plan
write_plain "$NGINX_VHOST_DIR/keep.com.conf" 'user tuned'
printf '%s\n' "$WEB_ROOT_BASE/keep.com" > "$STATE_DIR/state/vhost-keep.com-root"
mkdir -p "$WEB_ROOT_BASE/keep.com"
un_plan_site keep.com
out=$(un_render_plan 2>&1)
[[ $out == *'将保留'* ]] && ok '有保留项时打印「将保留」区块' || bad '有保留项却没打印「将保留」'
[[ $out == *'keep.com'* ]] && ok '保留区块里点名具体路径' || bad '保留区块没列出路径'
DRY_RUN=0

echo
printf '结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
