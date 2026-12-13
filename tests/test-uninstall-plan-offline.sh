#!/usr/bin/env bash
# 离线回归：卸载模块的计划生成与安全护栏（不联网、不需要 root、不删真实文件）
#
# 卸载是唯一会删东西的动作，这里锁死四条底线：
#   1) 路径护栏：/、/usr/local、/etc/nginx、/var/lib 这类目录一律拒绝递归删除，
#      含 .. 的路径、相对路径、带空白的路径也拒绝；
#   2) 只删托管内容：首行没有 "Managed by oneghost" 的配置判为用户资产，只登记为保留；
#   3) 数据默认保留：站点目录与数据库 datadir 不带 --purge-* 时绝不会进「删除」清单；
#   4) 计划不重复：同一个文件被多个 scope 命中（主配置在安装前缀里）只出现一次。
#
# 用法：bash tests/test-uninstall-plan-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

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

MANAGED_MARKER='Managed by oneghost'
DRY_RUN=0
FORCE=0
ASSUME_YES=0
OG_LOG=/dev/null
OG_BACKUP_DIR=''
PKG_MGR=''

pkg_installed()  { return 1; }
db_installed()   { return 1; }
db_server_present() { return 1; }
db_detect_unit() { printf 'mariadb'; }
db_cred_file()   { printf '%s' "$TMP/cred"; }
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
LOG_DIR="$TMP/var/log/oneghost"
BACKUP_ROOT="$TMP/var/backups/oneghost"
SRC_CACHE_DIR="$TMP/cache/src"
UN_APT_SOURCES="$TMP/etc/apt/sources.list"
UN_APT_SOURCES_D="$TMP/etc/apt/sources.list.d"
UN_YUM_REPOS_D="$TMP/etc/yum.repos.d"
UN_PHP_KEYRING="$TMP/usr/share/keyrings/sury.gpg"
OS_FAMILY=debian

mkdir -p "$UN_UNIT_DIR" "$UN_CRON_DIR" "$(dirname "$NGINX_CONF")" "$NGINX_VHOST_DIR" \
         "$NGINX_SNIPPET_DIR" "$STATE_DIR/state" "$WEB_ROOT_BASE" "$SSL_DIR" \
         "$UN_APT_SOURCES_D" "$UN_YUM_REPOS_D" "$(dirname "$UN_PHP_KEYRING")"

write_managed() { printf '# Managed by oneghost — DO NOT EDIT\n%s\n' "${2:-body}" > "$1"; }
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
expect_rc '允许 /etc/php.d 托管 ini'    0 '/etc/php.d/99-oneghost.ini' file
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
printf '8.4\n' > "$STATE_DIR/state/vhost-a.com-phpver"
printf 'yes\n' > "$STATE_DIR/state/vhost-a.com-php-pool"
printf 'appdb\n' > "$STATE_DIR/state/vhost-a.com-db"
UN_PURGE_SITES=0
reset_plan
un_plan_site a.com
for _k in root phpver php-pool db; do
    [[ " ${UN_STATES[*]-} " == *" vhost-a.com-${_k} "* ]] \
        && ok "站点状态 vhost-a.com-${_k} 进入清理清单" \
        || bad "站点状态 vhost-a.com-${_k} 未清理"
done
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
: > "$UN_UNIT_DIR/oneghost-renew.timer"
printf 'b.com\n' > "$STATE_DIR/state/cert-b.com"
reset_plan
un_plan_https a.com
un_plan_renew_schedule
has_item oneghost-renew && bad '还有 b.com 证书却删了续期定时器' || ok '仍有其他证书：保留续期定时器'
un_plan_https b.com
un_plan_renew_schedule
has_item oneghost-renew && ok '证书全删后移除续期定时器' || bad '证书全删后未移除续期定时器'
rm -f "$STATE_DIR/state/cert-a.com" "$STATE_DIR/state/cert-b.com"

echo '== 6b) --with site 删掉证书时也复核续期定时器 =='
# 只关心 un_plan_build 的调度条件：站点计划登记证书记录后，必须再问一次续期表。
# 用真实 un_plan_site / un_plan_https 产生 UN_CERT_FDS，避免桩把真实路径盖住。
opt() { printf '%s' "${OPT_DOMAIN:-}"; }
orig_renew=$(declare -f un_plan_renew_schedule)
un_plan_renew_schedule() { RENEW_PLANNED=1; }
write_managed "$NGINX_VHOST_DIR/a.com.conf"
printf 'a.com\n' > "$STATE_DIR/state/cert-a.com"
RENEW_PLANNED=0
UN_SCOPES=(site); OPT_DOMAIN=a.com
un_plan_build
[[ $RENEW_PLANNED == 1 ]] && ok '--with site 删除证书后复核续期定时器' \
    || bad '--with site 删除证书后未复核续期定时器'
printf 'b.com\n' > "$STATE_DIR/state/cert-b.com"
RENEW_PLANNED=0; UN_SCOPES=(https); OPT_DOMAIN=''
un_plan_build
[[ $RENEW_PLANNED == 1 ]] && ok '--with https 仍会复核续期定时器' \
    || bad '--with https 未复核续期定时器'
rm -f "$STATE_DIR/state/cert-a.com" "$STATE_DIR/state/cert-b.com"
RENEW_PLANNED=0; UN_SCOPES=(nginx); OPT_DOMAIN=''
un_plan_build
[[ $RENEW_PLANNED == 0 ]] && ok '不删证书的范围不空转续期检查' \
    || bad '无关范围仍触发续期检查'
eval "$orig_renew"
unset -f opt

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

echo '== 10) Nginx：--sbin-path 落在 prefix 外的二进制也要删 =='
NGINX_CONF="$TMP/etc/nginx/nginx.conf"
write_managed "$NGINX_CONF"
BIN_OUTSIDE="$TMP/usr/sbin/nginx"
mkdir -p "$(dirname "$BIN_OUTSIDE")" && : > "$BIN_OUTSIDE"
NGINX_BIN="$BIN_OUTSIDE"
printf '1.30.6\n' > "$STATE_DIR/state/nginx-1.30.6"
reset_plan
un_plan_nginx
has_item "$BIN_OUTSIDE" && ok 'prefix 外的源码二进制进入删除清单' || bad '源码二进制残留在清单外'
[[ $(item_kind "$BIN_OUTSIDE") == file ]] && ok '二进制按「文件」处理' || bad '二进制类型不对'
[[ " ${UN_STATES[*]-} " == *' nginx-1.30.6 '* ]] && ok '清理 nginx 版本状态记录' || bad 'nginx 状态记录没清'

# 发行版包提供的同一个路径不能删
pkg_installed() { [[ $1 == nginx ]]; }
reset_plan
un_plan_nginx
has_item "$BIN_OUTSIDE" && bad '发行版 nginx 的二进制被误删' || ok '软件包提供的二进制不删'
kept '由 nginx 软件包提供' && ok '并登记为保留' || bad '缺少保留说明'
pkg_installed() { return 1; }

echo '== 11) PHP：purge 清配置；托管源/公钥归 php scope =='
un_php_versions() { printf '8.4'; }
php_conf_dir() { printf '%s/etc/php/%s/fpm/conf.d' "$TMP" "$1"; }
php_pool_dir() { printf '%s/etc/php/%s/fpm/pool.d' "$TMP" "$1"; }
mkdir -p "$(php_conf_dir 8.4)" "$(php_pool_dir 8.4)"
write_managed "$UN_APT_SOURCES_D/oneghost-php.list"
UN_KEEP_PKGS=0
reset_plan
un_plan_php
[[ $(item_kind "$UN_APT_SOURCES_D/oneghost-php.list") == file ]] \
    && ok '托管 PHP 源文件进入删除清单' || bad 'PHP 源文件没进清单'
# 无本脚本安装记录的 PHP（用户自己 apt 装的）：只删托管配置，不 stop / 不 purge
has_item unit && bad '非托管 PHP 仍计划停止服务' || ok '非托管 PHP 不停服务'
[[ $(item_kind 'php8.4-cli php8.4-fpm php8.4-common php8.4-mysql') == purge ]] \
    && bad '非托管 PHP 仍计划卸载软件包' || ok '非托管 PHP 不卸载软件包'
kept '没有本脚本安装记录' && ok '明确说明非托管 PHP 不卸包' || bad '缺少非托管 PHP 说明'
# 本脚本装过的 PHP（有状态记录）才走 purge
printf '8.4\n' > "$STATE_DIR/state/php-8.4"
printf 'php8.4-cli php8.4-fpm\n' > "$STATE_DIR/state/php-8.4-pkgs"
reset_plan
un_plan_php
[[ $(item_kind 'php8.4-cli php8.4-fpm') == purge ]] \
    && ok '托管 PHP 按记录的包清单 purge' || bad '托管 PHP 没有走 purge'
has_item 'php8.4-fpm' && ok '托管 PHP 停止服务' || bad '托管 PHP 没停服务'
# 历史状态文件里的逗号分隔（旧版 IFS 泄漏写出来的）也要能正确拆包
printf 'php8.4-cli,php8.4-fpm,php8.4-gd\n' > "$STATE_DIR/state/php-8.4-pkgs"
reset_plan
un_plan_php
[[ $(item_kind 'php8.4-cli php8.4-fpm php8.4-gd') == purge ]] \
    && ok '旧状态里的逗号包清单被归一化' || bad '逗号包清单没有被拆分'
rm -f "$STATE_DIR/state/php-8.4" "$STATE_DIR/state/php-8.4-pkgs"
: > "$UN_PHP_KEYRING"
printf '8.4\n' > "$STATE_DIR/state/php-sury-keyring"
reset_plan
un_plan_php
has_item "$UN_PHP_KEYRING" && ok '本脚本导入的 sury 公钥进删除清单' || bad 'sury 公钥没进清单'
rm -f "$UN_PHP_KEYRING" "$STATE_DIR/state/php-sury-keyring"

echo '== 12) --purge-all：凭据 / 镜像源副本 / 状态 / 源码缓存一起清 =='
UN_PURGE_ALL=1; UN_PURGE_BACKUP=1; UN_PURGE_ACME=1
: > "$TMP/cred"
: > "$UN_APT_SOURCES_D/nginx.oneghost-orig"
mkdir -p "$SRC_CACHE_DIR"
reset_plan
un_plan_storage
has_item "$TMP/cred" && ok '数据库凭据文件进入删除清单' || bad '凭据文件没进清单'
has_item "$UN_APT_SOURCES_D/nginx.oneghost-orig" && ok '系统源原始副本进入删除清单' || bad 'oneghost-orig 没进清单'
has_item "$STATE_DIR" && ok '脚本状态目录进入删除清单' || bad '状态目录没进清单'
has_item "$SRC_CACHE_DIR" && ok '源码缓存进入删除清单' || bad '源码缓存没进清单'
UN_PURGE_ALL=0; UN_PURGE_BACKUP=0; UN_PURGE_ACME=0

echo '== 13) 数据库：非托管实例不停止 / 不卸包；托管实例才处理 =='
db_installed()   { return 0; }
db_server_present() { return 0; }
db_detect_unit() { printf 'mysqld'; }
pkg_installed()  { [[ $1 == mysql-server ]]; }
UN_KEEP_PKGS=0
reset_plan
un_plan_db
has_item unit && bad '非托管数据库仍计划停止服务' || ok '非托管数据库不停服务'
[[ $(item_kind mysql-server) == pkg ]] && bad '非托管数据库仍计划卸载软件包' \
    || ok '非托管数据库不卸载软件包'
kept '不停止服务、不卸载软件包、不删除数据目录' && ok '明确说明非托管数据库整段跳过' || bad '缺少非托管数据库说明'
# 本脚本装过（状态记录存在）才允许停服务 / 卸包
printf '8.4\n' > "$STATE_DIR/state/db-mysql-8.4"
printf 'mysql-server\n' > "$STATE_DIR/state/db-mysql-8.4-pkg"
reset_plan
un_plan_db
[[ $(item_kind mysql-server) == pkg ]] && ok '托管数据库按记录卸载软件包' \
    || bad "清单里没有 mysql-server：$(printf '%s ' "${UN_ITEMS[@]-}")"
[[ $(item_kind mysqld) == unit ]] && ok '托管数据库停止服务' || bad '托管数据库没停服务'
rm -f "$STATE_DIR/state/db-mysql-8.4" "$STATE_DIR/state/db-mysql-8.4-pkg"
pkg_installed()  { return 1; }

echo '== 14) 运行时菜单：Node / JDK / Maven 可单独选择 =='
UN_SCOPES=()
un_toggle_runtime_id jdk
[[ "${UN_SCOPES[*]-}" == 'jdk' ]] && ok '单选 JDK' || bad "单选 JDK 失败：${UN_SCOPES[*]-}"
un_toggle_runtime_id maven
[[ "${UN_SCOPES[*]-}" == 'jdk maven' ]] && ok '再选 Maven 保留两项' || bad "多选运行时失败：${UN_SCOPES[*]-}"
un_toggle_runtime_id node
[[ "${UN_SCOPES[*]-}" == 'runtime' ]] && ok '三项选齐自动折叠为整组 runtime' || bad "未折叠：${UN_SCOPES[*]-}"
un_toggle_runtime_id jdk
[[ "${UN_SCOPES[*]-}" == 'node maven' ]] && ok '从整组切单项：展开后移除 JDK' || bad "展开切换失败：${UN_SCOPES[*]-}"
un_toggle_runtime_all
[[ "${UN_SCOPES[*]-}" == 'runtime' ]] && ok '整组开关归一化为 runtime' || bad "整组开关失败：${UN_SCOPES[*]-}"
UN_SCOPES=(runtime)
un_runtime_scope_on maven && ok '整组选中时单项状态为已选' || bad '整组选中时单项未显示已选'
un_toggle_runtime_all
[[ -z "${UN_SCOPES[*]-}" ]] && ok '再按整组取消后为空' || bad "整组取消失败：${UN_SCOPES[*]-}"

# 子菜单接线：第一次选 1（Node），第二次 b 返回。
# menu_pick 在 $(...) 子 shell 里执行，不能用变量计数（改了不落回父 shell，
# 会永远返回 1 导致菜单死循环）；改成从文件里逐行取。
menu_sub()  { :; }
menu_item() { :; }
menu_note() { :; }
_PICK_FILE=$TMP/picks
printf '1\nb\n' >"$_PICK_FILE"
menu_pick() {
    local a
    a=$(sed -n '1p' "$_PICK_FILE" 2>/dev/null)
    sed -i '1d' "$_PICK_FILE" 2>/dev/null
    printf '%s' "${a:-b}"
}
UN_SCOPES=()
un_wizard_runtime
[[ "${UN_SCOPES[*]-}" == 'node' ]] && ok '运行时子菜单选择 Node 只加入 node' || bad "子菜单选择异常：${UN_SCOPES[*]-}"
unset -f menu_sub menu_item menu_note menu_pick


echo '== 孤儿站点目录：报告但不删 =='
# 真机场景：先 --domain IP 建站（自动创建 /data/wwwroot/<IP>），后来用 --root
# 指到别处，旧目录就成了孤儿。状态记录只认新路径，卸载清单不能漏报。
mkdir -p "$WEB_ROOT_BASE/orphan.com" && printf 'x\n' >"$WEB_ROOT_BASE/orphan.com/index.html"
mkdir -p "$WEB_ROOT_BASE/live.com" && printf '%s\n' "$WEB_ROOT_BASE/live.com" >"$STATE_DIR/state/vhost-live.com-root"
UN_ITEMS=(); UN_KEEP=(); UN_SEEN='|'
un_report_orphan_dirs
kept "$WEB_ROOT_BASE/orphan.com" && ok '孤儿目录登记为保留' || bad '孤儿目录没有被报告'
kept '没有站点记录引用' && ok '孤儿目录说明来源' || bad '孤儿目录缺少说明'
kept "$WEB_ROOT_BASE/live.com" && bad '有记录的站点被误报为孤儿' || ok '有记录的站点不误报'
has_item "$WEB_ROOT_BASE/orphan.com" && bad '孤儿目录被列进删除清单' || ok '孤儿目录不进删除清单（只报告）'
rm -rf "$WEB_ROOT_BASE/orphan.com" "$WEB_ROOT_BASE/live.com" "$STATE_DIR/state/vhost-live.com-root"

echo '== SELinux 规则在卸载时清理 =='
_un_src=$(cat "$ROOT/lib/uninstall.sh")
case $_un_src in *un_cleanup_selinux*) ok '卸载时调用规则清理' ;; *) bad '卸载未调用 un_cleanup_selinux' ;; esac
case $_un_src in *'semanage fcontext -d'*) ok '用 semanage fcontext -d 删除规则' ;; *) bad '没有删除规则的调用' ;; esac
case $_un_src in *'WEB_ROOT_BASE%/}/'*) ok '只清 WEB_ROOT_BASE 下的规则' ;; *) bad '未限定 WEB_ROOT_BASE 前缀' ;; esac
case $_un_src in *'dry-run] 将清理站点目录的 SELinux'*) ok 'dry-run 下不执行清理' ;; *) bad 'dry-run 未保护 SELinux 清理' ;; esac

echo '== nginx 残留目录不再叫「源码编译安装目录」 =='
case $_un_src in *'不含 nginx 二进制'*) ok '区分二进制缺失的情形' ;; *) bad '缺少残留目录描述' ;; esac

echo '== remi 的 php-* 依赖带入 nginx-filesystem 要点名 =='
# 真机：dnf history 显示 18:10:31 装 nginx-filesystem，18:10:32 oneghost 在装
# php-cli 等包——它是依赖带入，不是脚本直接装的。dnf 不会自动清这类孤儿包。
_un_src2=$(cat "$ROOT/lib/uninstall.sh")
case $_un_src2 in *'nginx-filesystem（由 remi 的 php-* 依赖带入'*) ok '保留清单点名 nginx-filesystem' ;; *) bad '未点名 nginx-filesystem' ;; esac
case $_un_src2 in *'dnf remove nginx-filesystem'*) ok '给出清除命令' ;; *) bad '缺少清除命令' ;; esac
case $_un_src2 in *'保留目录里你的自定义文件'*) ok '说明 rpm 会保留自定义文件' ;; *) bad '缺少副作用说明' ;; esac
echo
printf '结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
