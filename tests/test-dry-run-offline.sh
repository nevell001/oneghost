#!/usr/bin/env bash
# 离线回归：--dry-run 必须「只描述、不落盘、不报假错」（不需要 root、不联网）
#
# 线上实测过的问题：
#   * Nginx：dry-run 下源码包没下载，完整性校验直接 die「源码包损坏」；
#   * PHP：dry-run 下 gpg 公钥没下载，dearmor 失败；
#   * vhost：没装 Nginx 的机器上 dry-run 建站直接 die；
#   * safe_install：先 mkdir 再判断 dry-run，预演本身创建了目录；
#   * 镜像：dry-run 仍会改写系统软件源。
#
# 用法：bash tests/test-dry-run-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-dry.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
for m in nginx php vhost mirror; do
    # shellcheck disable=SC1091
    . "$ROOT/lib/$m.sh"
done

DRY_RUN=1
OG_LOG=''
MIRROR_PROFILE=off
MIRROR_OS_REPOS=yes
MIRROR_PROVIDER=auto
NGINX_PREFIX=$TMP/nginx
NGINX_BIN=$TMP/nginx/sbin/nginx
NGINX_CONF=$TMP/nginx/conf/nginx.conf
NGINX_VHOST_DIR=$TMP/nginx/conf.d
NGINX_SNIPPET_DIR=$TMP/nginx/snippets
NGINX_LOG_DIR=$TMP/log/nginx
WEB_ROOT_BASE=$TMP/www
ACME_WEBROOT=$TMP/www/_acme
SRC_CACHE_DIR=$TMP/cache
RUN_USER=www
RUN_GROUP=www
OS_FAMILY=debian
PKG_MGR=apt

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
# 用 stdin 传内容：内容超过约 128KB 时 <<<"$1" 会变成 grep 的命令行参数，
# 触发 "Argument list too long"，断言全部失败且原因极难看出
# （实测 oneghost 长到 132KB 后多个测试同时挂掉）。
# 两个坑叠在一起，必须同时避开：
#  1) <<<"$1" 在内容 >128KB 时变成 grep 命令行参数 → "Argument list too long"
#  2) `printf | grep -q` 在 pipefail 下：grep 命中即退出，printf 收到 SIGPIPE(141)，
#     管道整体判为失败 → 断言反向失败（看起来像「内容里没有」，实际是有的）
# 因此用 here-string 换成变量 + grep 直接读文件/stdin，不参与管道状态。
has() {
    local _content=${1:-} _pat=$2 _name=$3
    local _tmp
    _tmp=$(mktemp "${TMPDIR:-/tmp}/ws-assert.XXXXXX") || { bad "$_name（临时文件创建失败）"; return; }
    printf '%s' "$_content" >"$_tmp"
    if grep -qF -- "$_pat" "$_tmp"; then ok "$_name"; else bad "$_name（输出里没有：$_pat）"; fi
    rm -f "$_tmp"
}
no_path() { if [[ -e $2 ]]; then bad "$1（不应存在：$2）"; else ok "$1"; fi; }

echo '== 1) safe_install 不创建目录 =='
src=$TMP/src.conf
printf 'x\n' > "$src"
out=$(safe_install "$src" "$TMP/should-not-exist/nginx.conf" 2>&1)
has "$out" '[dry-run] 将写入配置' '输出将写入提示'
no_path '目标目录未被创建' "$TMP/should-not-exist"

echo '== 2) Nginx dry-run 不再误报源码包损坏 =='
out=$(nginx_install 1.30.6 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok 'nginx_install 返回 0' || bad "nginx_install 退出码 $rc"
has "$out" '将编译安装 Nginx 1.30.6' '给出编译预览'
no_path '未创建 Nginx 安装前缀' "$NGINX_PREFIX"

echo '== 3) PHP dry-run 不碰仓库公钥 =='
out=$(php_install 8.4 opcache gd 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok 'php_install 返回 0' || bad "php_install 退出码 $rc"
has "$out" '将配置 PHP 8.4 软件源' '给出仓库配置预览'
has "$out" '缓存=opcache 扩展=gd' '列出缓存与扩展'

echo '== 4) vhost dry-run 不要求 Nginx 已安装、不建站点目录 =='
out=$(vhost_add example.com "$WEB_ROOT_BASE/example.com" 8.4 0 yes 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok 'vhost_add 返回 0' || bad "vhost_add 退出码 $rc（$(tail -1 <<<"$out")）"
has "$out" '将创建站点 example.com' '给出建站预览'
no_path '未创建站点根目录' "$WEB_ROOT_BASE/example.com"

echo '== 5) 镜像 dry-run 不改写系统源 =='
MIRROR_PROFILE=cn
out=$(mirror_setup_os_repos 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok 'mirror_setup_os_repos 返回 0' || bad "退出码 $rc"
has "$out" '不改写任何文件' '明确说明未改写'

echo '== 6) --mirror-check 只列当前系统会用到的候选 =='
MIRROR_URLS[nginx]='https://nginx.example/%FILE%'
MIRROR_URLS[sury_base]='https://sury.example/'
MIRROR_URLS[mariadb_apt]='https://maria.example/repo'
MIRROR_URLS[mysql_key]=''
MIRROR_URLS[remi_rpm]='https://remi.example/%PATH%'
MIRROR_URLS[mariadb_yum]='https://maria.example/yum'
MIRROR_URLS[mysql_yum]='https://mysql.example'
MIRROR_OFFICIAL[nginx]='https://nginx.org/download/%FILE%'
MIRROR_OFFICIAL[sury_base]='https://packages.sury.org/php/'
MIRROR_OFFICIAL[mariadb_apt]='https://apt.mariadb.org/mariadb/repo'
MIRROR_OFFICIAL[remi_rpm]='https://rpms.remirepo.net/%PATH%'
MIRROR_OFFICIAL[mariadb_yum]='http://yum.mariadb.org'
MIRROR_OFFICIAL[mysql_yum]='https://repo.mysql.com/yum'
mirror_probe_url() { return 0; }

OS_FAMILY=debian
out=$(mirror_check 2>&1)
has "$out" 'nginx' 'Debian：保留 nginx'
has "$out" 'sury_base' 'Debian：保留 sury'
has "$out" 'mariadb_apt' 'Debian：保留 MariaDB apt'
grep -q 'remi_rpm' <<<"$out" && bad 'Debian：出现了 remi（yum 专用）' || ok 'Debian：不列 remi'
grep -q 'mysql_yum' <<<"$out" && bad 'Debian：出现了 MySQL yum' || ok 'Debian：不列 MySQL yum'
grep -q 'mysql_key' <<<"$out" && bad '空候选类型仍被列出' || ok '没有镜像候选的类型不列'

OS_FAMILY=rhel
out=$(mirror_check 2>&1)
has "$out" 'remi_rpm' 'RHEL：保留 remi'
has "$out" 'mysql_yum' 'RHEL：保留 MySQL yum'
grep -q 'sury_base' <<<"$out" && bad 'RHEL：出现了 sury' || ok 'RHEL：不列 sury'
grep -q 'mariadb_apt' <<<"$out" && bad 'RHEL：出现了 MariaDB apt' || ok 'RHEL：不列 MariaDB apt'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
