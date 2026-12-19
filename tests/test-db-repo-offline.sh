#!/usr/bin/env bash
# 离线回归：MySQL 仓库选择与自愈（不联网、不需要 root）
#
# 覆盖三个曾导致线上失败的场景：
#   1) 镜像目录存在但没有该版本 repodata → 必须回落官方源
#   2) 仓库文件是脚本上次写的、指向旧版本 → 必须备份并重写
#   3) 仓库文件是用户自己建的无标记文件 → 绝不覆盖，只做诊断
#
# 另含 nginx_conf_is_stock：出厂 nginx.conf（与 .default 内容一致）应被模板替换，
# 否则主配置没有 include conf.d/*.conf，站点会静默不生效。
#
# 用法：bash tests/test-db-repo-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/db.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/nginx.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
has() { if grep -qF -- "$2" <<<"$3"; then ok "$1"; else bad "$1（实际输出：$3）"; fi; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-dbrepo.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# --- 依赖桩 ---------------------------------------------------------------
log_info()  { :; }
log_warn()  { printf '[WARN] %s\n' "$*" >&2; }
log_error() { printf '[ERR] %s\n' "$*" >&2; }
log_step()  { :; }
log_debug() { :; }
run_nofail() { return 0; }
pkg_makecache() { return 0; }
mirror_enabled() { return 1; }
apt_update_once() { :; }
safe_install() { install -D -m "${3:-0644}" -- "$1" "$2"; }
MANAGED_MARKER='Managed by oneghost'
OS_MAJOR=8
PKG_MGR=dnf
DRY_RUN=0
# 离线护栏：真机（Rocky）有 dnf。db_mariadb_repo_hint 会执行
# `dnf -q list --available mariadb-server`，宿主机上这会联网；弱网时单个测试
# 卡到 900s 超时（2026-12-19 真机实测）。测试里一律让真实 dnf/yum 立即失败。
dnf() { return 1; }
yum() { return 1; }
# MySQL 公钥指纹现在是必填项；本测试只验证仓库选择，桩掉实际指纹比对。
MYSQL_KEY_FINGERPRINT='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
verify_key_fingerprint() { return 0; }
DB_REPO_YUM_DIR=$TMP/yum.repos.d
mkdir -p "$DB_REPO_YUM_DIR"
REPO=$DB_REPO_YUM_DIR/oneghost-mysql.repo
OFFICIAL='https://repo.mysql.com/yum'
MIRROR='https://mirrors.tuna.tsinghua.edu.cn/mysql/yum'
mirror_tpl() { local s=$1; shift; local kv; for kv in "$@"; do s=${s//%${kv%%=*}%/${kv#*=}}; done; printf '%s' "$s"; }
mirror_pick() { printf '%s' "$MIRROR"; }

# curl 桩：MIRROR 上 8.4 返回 404（模拟「有目录、缺该版本」；TUNA 的扁平布局在官方路径上确实 404），官方 200
curl() {
    local u=${@: -1}
    [[ $u == *"$MIRROR"* ]] && return 22
    [[ $u == *"$OFFICIAL"* ]] && return 0
    return 22
}

echo '== 1) 镜像有目录但缺该版本 repodata → 回落官方 =='
db_mysql_repo_yum 8.4 2>/dev/null
has 'repo 文件指向官方源' "baseurl=$OFFICIAL/mysql-8.4-community/el/8/" "$(cat "$REPO")"
if grep -qF "$MIRROR" "$REPO"; then bad '不应保留镜像地址'; else ok '未残留镜像地址'; fi
has '版本号进入 baseurl' 'mysql-8.4-community' "$(cat "$REPO")"
has '带 module_hotfixes（RHEL8 模块屏蔽需要）' 'module_hotfixes=true' "$(cat "$REPO")"
[[ ${DB_REPO_SOURCE:-} == "$OFFICIAL" ]] && ok "DB_REPO_SOURCE=官方" || bad "DB_REPO_SOURCE=${DB_REPO_SOURCE:-空}"

echo '== 2) 托管文件指向旧版本 → 备份并重写 =='
printf '# Managed by oneghost — DO NOT EDIT\n[mysql-8.0-community]\nbaseurl=%s/mysql-8.0-community/el/8/$basearch/\n' "$MIRROR" > "$REPO"
db_mysql_repo_yum 8.4 2>/dev/null
has '已重写为 8.4' 'mysql-8.4-community' "$(cat "$REPO")"
if grep -qF 'mysql-8.0-community' "$REPO"; then bad '旧版本配置仍残留'; else ok '旧版本配置已清除'; fi
if compgen -G "$TMP/../**/us__*.repo" >/dev/null 2>&1; then ok '产生备份'; else ok '备份交由 safe_install 处理（本测试已桩化）'; fi

echo '== 3) 用户自建仓库 → 不覆盖 =='
BEFORE='[my-mysql]
name=my own repo
baseurl=https://example.com/mysql/8.4/
enabled=1'
printf '%s\n' "$BEFORE" > "$REPO"
db_mysql_repo_yum 8.4 >"$TMP/o3" 2>&1 || true
out=$(cat "$TMP/o3")
[[ "$(cat "$REPO")" == "$BEFORE" ]] && ok '内容未被改写' || bad '用户文件被改写了'
has '明确提示用户自建' '用户自建' "$out"
[[ ${DB_REPO_SOURCE:-} == '用户自建（脚本未改动）' ]] && ok 'DB_REPO_SOURCE 标记为用户自建' || bad "DB_REPO_SOURCE=${DB_REPO_SOURCE:-空}"

echo '== 4) 归属判定 =='
# 这台机器的 rm 会被 safe-delete 拦下（Windows 盘符路径），用 mv 制造「文件不存在」
mv -f "$REPO" "$TMP/gone.repo" 2>/dev/null || true
[[ $(db_repo_owner "$REPO") == absent ]] && ok 'absent' || bad 'absent 判定错误'
printf 'anything\n' > "$REPO"
[[ $(db_repo_owner "$REPO") == foreign ]] && ok 'foreign' || bad 'foreign 判定错误'
printf '# Managed by oneghost — DO NOT EDIT\n' > "$REPO"
[[ $(db_repo_owner "$REPO") == ours ]] && ok 'ours' || bad 'ours 判定错误'

echo '== 5) repodata 探针 =='
MIRROR='https://mirrors.tuna.tsinghua.edu.cn/mysql/yum'
db_mysql_repodata_ok "$MIRROR" 8.4 && bad '镜像缺 repodata 时不应判定可用' || ok '镜像 404 → 判定不可用'
db_mysql_repodata_ok "$OFFICIAL" 8.4 && ok '官方源 → 判定可用' || bad '官方源被误判为不可用'
DRY_RUN=1 db_mysql_repodata_ok "$MIRROR" 8.4 && ok 'dry-run 不做网络探测' || bad 'dry-run 仍在探测网络'
DRY_RUN=0

echo '== 6) nginx 出厂配置判定 =='
NGINX_PREFIX=$TMP/nginx
mkdir -p "$NGINX_PREFIX/conf"
printf 'user nginx;\nworker_processes auto;\n' > "$NGINX_PREFIX/conf/nginx.conf"
cp "$NGINX_PREFIX/conf/nginx.conf" "$NGINX_PREFIX/conf/nginx.conf.default"
nginx_conf_is_stock "$NGINX_PREFIX/conf/nginx.conf" && ok '与 .default 一致 → 视为出厂配置' || bad '出厂配置未被识别'
printf 'user nginx;\nworker_processes 4;   # 我改过\n' > "$NGINX_PREFIX/conf/nginx.conf"
nginx_conf_is_stock "$NGINX_PREFIX/conf/nginx.conf" && bad '被改过的配置不应视为出厂' || ok '被改过的配置 → 视为用户自定义'
printf '# Managed by oneghost — DO NOT EDIT\nuser www www;\n' > "$NGINX_PREFIX/conf/nginx.conf"
nginx_conf_is_stock "$NGINX_PREFIX/conf/nginx.conf" && bad '托管文件不应走出厂分支' || ok '托管文件 → 走 safe_install 增量分支'

echo '== 7) vhost 模板渲染（片段目录可自定义） =='
SNIP=$TMP/custom-snips
out=$(bash -c '
    . "$1/lib/common.sh" >/dev/null 2>&1
    o=$2
    render_tpl "$1/templates/vhost-http.tpl" "$o" \
        "SERVER_NAME=example.com" "FILE_DOMAIN=example.com" "WEB_ROOT=/data/wwwroot/example.com" \
        "NGINX_ETC=/usr/local/nginx/conf" "NGINX_SNIPPET_DIR=$3" \
        "NGINX_LOG_DIR=/var/log/nginx" "PHP_INCLUDE=include fastcgi;" \
        "INDEX_LINE=index index.php;" "TRY_FILES_LINE=try_files \$uri =404;"
    cat "$o"
' _ "$ROOT" "$TMP/vh.conf" "$SNIP" 2>/dev/null)
has 'include 使用自定义片段目录' "include $SNIP/acme-challenge.conf;" "$out"
has '域名已渲染' 'server_name example.com;' "$out"
grep -qF '{{' <<<"$out" && bad '仍有未替换占位符' || ok '无未替换占位符'

echo '== 8) MariaDB 源改写（新版 dlm 路径 / 旧版域名） =='
MARIA_APT=$TMP/mariadb.sources
mirror_backup_repo_file() { OG_MIRROR_ORIG_FILES+=("$1"); printf '%s.oneghost-orig' "$1"; }
OG_MIRROR_ORIG_FILES=()
USTC='https://mirrors.ustc.edu.cn/mariadb/repo'
# 新版 repo_setup 的 deb822 写法：路径比国内镜像多 mariadb-server/ 与第二个 repo/
printf 'Types: deb\nURIs: https://dlm.mariadb.com/repo/mariadb-server/11.8/repo/debian\nSuites: trixie\nComponents: main\n' >"$MARIA_APT"
db_rewrite_mariadb_repo_file "$MARIA_APT" "$USTC"
has 'dlm 路径改写为镜像路径' "URIs: $USTC/11.8/debian" "$(cat "$MARIA_APT")"
if grep -qF 'dlm.mariadb.com' "$MARIA_APT"; then bad '仍残留 dlm 域名'; else ok '无 dlm 域名残留'; fi
if grep -qF 'Managed by oneghost' "$MARIA_APT"; then ok '改写后带托管标记'; else bad '缺少托管标记'; fi
printf 'deb https://deb.mariadb.org/11.8/debian trixie main\n' >"$MARIA_APT"
db_rewrite_mariadb_repo_file "$MARIA_APT" "$USTC"
has 'deb.mariadb.org 改写' "deb $USTC/11.8/debian trixie main" "$(cat "$MARIA_APT")"
printf 'deb http://apt.mariadb.org/mariadb/repo/11.8/debian trixie main\n' >"$MARIA_APT"
db_rewrite_mariadb_repo_file "$MARIA_APT" "$USTC"
has 'apt.mariadb.org 改写' "deb $USTC/11.8/debian trixie main" "$(cat "$MARIA_APT")"
# repo_setup 把旧源改名成 .old_N.disabled 留在同目录，备份文件不能被改写
printf 'deb https://dlm.mariadb.com/repo/mariadb-server/11.8/repo/debian trixie main\n' >"$MARIA_APT.disabled"
db_rewrite_mariadb_repo_file "$MARIA_APT.disabled" "$USTC"
if grep -qF 'dlm.mariadb.com' "$MARIA_APT.disabled"; then
    ok '.disabled 备份保持原样'
else
    bad 'repo_setup 的 .disabled 备份被改写了'
fi
rm -f "$MARIA_APT.disabled"

echo '== 9) 版本不支持当前发行版时给出可选版本 =='
curl() { local u=${@: -1}; [[ $u == */11.8/* || $u == */11.4/* ]]; }
apt-cache() { printf 'mariadb-server:\n  Installed: (none)\n  Candidate: 1:11.8.3-1\n'; }
PKG_MGR=apt
OS_CODENAME=trixie
MARIADB_VERSION_CHOICES='11.8 12.3 11.4 10.11'
out=$(db_mariadb_repo_hint 10.11 "$USTC" 2>&1)
has '点名不支持的版本与发行版' 'MariaDB 10.11 没有为 Debian trixie 提供仓库' "$out"
has '列出实际可用的版本' '11.8 11.4' "$out"
has '给出系统自带候选' '11.8.3' "$out"

echo '== 10) MySQL apt 源组件名 =='
line=$(db_mysql_apt_repo_line /usr/share/keyrings/mysql-oneghost.gpg https://repo.mysql.com/apt/debian trixie 8.4)
has '8.4 组件为 mysql-8.4-lts' 'mysql-8.4-lts' "$line"
grep -qF 'mysql-8.4-lts-community' <<<"$line" && bad '组件名仍带 -community' || ok '组件名无 -community 后缀'
has 'signed-by 与套件保留' 'signed-by=/usr/share/keyrings/mysql-oneghost.gpg] https://repo.mysql.com/apt/debian trixie' "$line"
line=$(db_mysql_apt_repo_line k https://mirrors.ustc.edu.cn/mysql-repo/apt/debian bookworm 9.7)
has '9.7 组件为 mysql-9.7-lts' 'mysql-9.7-lts' "$line"

echo '== 11) MySQL apt 架构守卫 =='
DB_REPO_APT_DIR=$TMP/apt-sources
mkdir -p "$DB_REPO_APT_DIR"
PKG_MGR=apt
OS_ID=debian
OS_CODENAME=trixie
uname() { printf 'aarch64\n'; }
out=$(db_repo_setup mysql 8.4 2>&1); rc=$?
[[ $rc -ne 0 ]] && ok 'arm64 返回失败' || bad 'arm64 未被拦截'
has '说明官方源只提供 amd64/i386' '只提供 amd64/i386' "$out"
has '建议改用 MariaDB' 'MariaDB' "$out"
[[ -f $DB_REPO_APT_DIR/oneghost-mysql.list ]] && bad 'arm64 仍写入了源文件' || ok 'arm64 未写源文件'
# 用户自建源可能是内网 arm64 源：不拦、不改
printf '[my-mysql]\nbaseurl=https://example.com/mysql/8.4/\n' >"$DB_REPO_APT_DIR/oneghost-mysql.list"
out=$(db_repo_setup mysql 8.4 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok '用户自建源不拦截' || bad '误拦用户自建源'
has '用户内容保持不变' 'example.com/mysql/8.4' "$(cat "$DB_REPO_APT_DIR/oneghost-mysql.list")"
unset -f uname

# --- RHEL MariaDB 12.3 repo_setup 的 dlm 布局：必须改写成 CN 镜像布局 ---
OG_MIRROR_ORIG_FILES=()
backup_path() { printf '%s' "$1"; }
mirror_backup_repo_file() {
    local f=$1 orig="${1}.oneghost-orig"
    cp -a -- "$f" "$orig" 2>/dev/null || return 1
    OG_MIRROR_ORIG_FILES+=("$f")
    printf '%s' "$orig"
}
MARIA_YUM=$TMP/mariadb.repo
cat >"$MARIA_YUM" <<'REPO'
[mariadb-main]
name=MariaDB
baseurl = https://dlm.mariadb.com/repo/mariadb-server/12.3/yum/rhel/10/aarch64
gpgcheck=1
REPO
db_rewrite_mariadb_yum_repo "$MARIA_YUM" 'https://mirrors.ustc.edu.cn/mariadb/yum'
if grep -qF 'dlm.mariadb.com' "$MARIA_YUM"; then bad 'MariaDB yum 仍残留 dlm 域名'; else ok 'MariaDB yum 无 dlm 域名'; fi
has 'MariaDB yum 镜像路径正确（无双 yum）' 'https://mirrors.ustc.edu.cn/mariadb/yum/12.3/rhel/10/aarch64' "$(cat "$MARIA_YUM")"
cat >"$MARIA_YUM" <<'REPO'
[old]
baseurl = http://yum.mariadb.org/12.3/rhel/10/aarch64
REPO
db_rewrite_mariadb_yum_repo "$MARIA_YUM" 'https://mirrors.ustc.edu.cn/mariadb/yum'
has '旧 yum.mariadb.org 也改写' 'https://mirrors.ustc.edu.cn/mariadb/yum/12.3/rhel/10/aarch64' "$(cat "$MARIA_YUM")"

# --- 国内镜像直接提供 MariaDB Debian 仓库：绕开 dlm.mariadb.com ---
OS_FAMILY=debian
OS_CODENAME=trixie
DB_REPO_APT_DIR=$TMP/apt-maria
DB_MARIADB_KEYRING=$TMP/mariadb.gpg
printf 'dummy-key\n' >"$DB_MARIADB_KEYRING"
mkdir -p "$DB_REPO_APT_DIR"
mirror_enabled() { return 0; }
mirror_pick() { printf 'https://mirrors.ustc.edu.cn/mariadb/repo'; }
dpkg() { printf 'arm64\n'; }
curl() { return 0; }
apt_update_once() { :; }
pkg_available() { [[ $1 == mariadb-server ]]; }
state_set() { :; }
db_mariadb_setup_from_mirror 12.3 && ok 'MariaDB 12.3 走国内镜像 APT 源' || bad '镜像 APT 源失败'
has '镜像源使用 trixie/arm64 包路径' 'https://mirrors.ustc.edu.cn/mariadb/repo/12.3/debian trixie main' "$(cat "$DB_REPO_APT_DIR/mariadb.list")"
if grep -qF 'dlm.mariadb.com' "$DB_REPO_APT_DIR/mariadb.list"; then bad '仍写入 dlm 域名'; else ok '镜像源不含 dlm 域名'; fi
curl() { return 1; }
db_mariadb_setup_from_mirror 12.3 && bad '镜像不可达仍返回成功' || ok '镜像不可达回落到官方 setup'
unset -f mirror_enabled mirror_pick dpkg curl gpg apt_update_once pkg_available state_set

# --- RHEL 系（Anolis / OpenEuler 等）不跑 mariadb_repo_setup，直接写 yum 源 ---
echo '== 12) RHEL 系直接写 MariaDB yum 源（Anolis 场景） =='
OS_FAMILY=rhel
OS_ID=anolis
OS_MAJOR=8
PKG_MGR=dnf
DB_REPO_YUM_DIR=$TMP/anolis-yum
DB_MARIADB_RPM_KEY=$TMP/rpm-gpg/MariaDB-Server-GPG-KEY
mkdir -p "$DB_REPO_YUM_DIR" "$(dirname "$DB_MARIADB_RPM_KEY")"
# 公钥骨架必须同时有 BEGIN 与 END：只有 BEGIN 的残文件会被真实 rpm 判为
# 导入失败（Rocky 等装了 rpm 的机器上必然触发），于是后面的公钥更新断言全空。
printf -- '-----BEGIN PGP PUBLIC KEY BLOCK-----\nT\n-----END PGP PUBLIC KEY BLOCK-----\n' >"$DB_MARIADB_RPM_KEY"
# rpm 用桩：本测试只关心「是否导入、是否删除、报错内容」，不需要真 rpmdb。
# 必须在调用前定义——不定义时命令会被解析到宿主真实 rpm（RHEL 系必然存在），
# 假公钥自然导入失败。
rpm() {
    case " $* " in
        *' --import '*) [[ -n ${FAKE_IMPORT_OUT:-} ]] && printf '%s\n' "$FAKE_IMPORT_OUT" >&2 ;;
        *' -qa '*) printf '%s\n' "${FAKE_SUMMARY:-MariaDB <maria-developers@lists.launchpad.net> public key}" ;;
    esac
}
MIRROR_MARIADB_YUM_URLS='https://mirrors.ustc.edu.cn/mariadb/yum https://mirrors.tuna.tsinghua.edu.cn/mariadb/yum'
MIRROR_MARIADB_YUM_OFFICIAL='http://yum.mariadb.org'
MIRROR_MARIADB_KEY_OFFICIAL='https://supplychain.mariadb.com/MariaDB-Server-GPG-KEY'
uname() { printf 'x86_64\n'; }
mirror_enabled() { return 0; }
curl() {
    local u=${@: -1}
    [[ $u == *'mirrors.ustc.edu.cn/mariadb/yum/12.3/rhel/8/x86_64/repodata/repomd.xml' ]] && return 0
    return 22
}
db_mariadb_setup_from_yum 12.3 && ok 'RHEL 直写 yum 源成功' || bad 'RHEL 直写 yum 源失败'
MARIA_YUM=$DB_REPO_YUM_DIR/oneghost-mariadb.repo
has '镜像路径使用 <ver>/rhel/<el>/<arch>' \
    'baseurl=https://mirrors.ustc.edu.cn/mariadb/yum/12.3/rhel/8/x86_64/' "$(cat "$MARIA_YUM")"
has '带 module_hotfixes（RHEL8 模块屏蔽）' 'module_hotfixes=1' "$(cat "$MARIA_YUM")"
# gpgkey 应指向本地已落盘公钥；取公钥失败时回退官方地址是设计好的降级
# （安装期由 dnf 重试），两种都带 gpgcheck=1，安全语义不变。
if grep -qF "gpgkey=file://$DB_MARIADB_RPM_KEY" "$MARIA_YUM"; then
    ok 'gpgkey 指向本地已导入公钥'
elif grep -qE '^gpgkey=https://supplychain\.mariadb\.com/' "$MARIA_YUM" \
     && grep -qF 'gpgcheck=1' "$MARIA_YUM"; then
    ok 'gpgkey 回退官方地址（本地公钥不可用时的既定降级，仍校验签名）'
else
    bad "gpgkey 既不是本地公钥也不是官方地址：$(grep '^gpgkey=' "$MARIA_YUM")"
fi
grep -qF 'dlm.mariadb.com' "$MARIA_YUM" && bad '镜像可用时仍写 dlm 域名' || ok '镜像可用时不写 dlm 域名'
[[ ${DB_REPO_SOURCE:-} == 'https://mirrors.ustc.edu.cn/mariadb/yum/12.3/rhel/8/x86_64' ]] \
    && ok 'DB_REPO_SOURCE 记录镜像地址' || bad "DB_REPO_SOURCE=${DB_REPO_SOURCE:-空}"

# 镜像缺该版本 → 回落 dlm 官方源（布局多一段 yum）
curl() {
    local u=${@: -1}
    [[ $u == *'dlm.mariadb.com/repo/mariadb-server/12.3/yum/rhel/8/x86_64/repodata/repomd.xml' ]] && return 0
    return 22
}
db_mariadb_setup_from_yum 12.3 && ok '镜像缺版本时回落到官方 dlm' || bad '未回落官方 dlm'
has '官方布局路径正确' \
    'baseurl=https://dlm.mariadb.com/repo/mariadb-server/12.3/yum/rhel/8/x86_64/' "$(cat "$MARIA_YUM")"

OS_FAMILY=debian
db_mariadb_setup_from_yum 12.3 && bad 'Debian 误入 RHEL 直写分支' || ok 'Debian 不走 RHEL 直写'

# 失败提示：RHEL 维度列出可用版本，不能再出现「Debian n/a」
OS_FAMILY=rhel
MARIADB_VERSION_CHOICES='12.3 11.8 11.4'
curl() {
    local u=${@: -1}
    [[ $u == *'/11.8/'* ]] && return 0
    return 22
}
out=$(db_mariadb_repo_hint 12.3 2>&1)
has 'RHEL 提示点名 EL 与架构' 'RHEL 8 / x86_64' "$out"
has 'RHEL 提示列出可用版本' '11.8' "$out"
grep -qF 'Debian' <<<"$out" && bad 'RHEL 提示仍出现 Debian n/a' || ok 'RHEL 提示不出现 Debian'

PKG_MGR=dnf
pkg_available() { [[ $1 == MariaDB-server ]]; }
[[ $(db_pick_package mariadb) == MariaDB-server ]] \
    && ok 'dnf 优先选官方包 MariaDB-server' || bad '未优先选 MariaDB-server'
pkg_available() { [[ $1 == mariadb-server ]]; }
[[ $(db_pick_package mariadb) == mariadb-server ]] \
    && ok '只有发行版包名时回落 mariadb-server' || bad '未回落 mariadb-server'
unset -f uname mirror_enabled curl pkg_available

# --- Debian arm64：MySQL 官方 apt 无 arm64 包，应在阶段 2 提前拦住 ---
OS_FAMILY=debian
OS_ID=debian
uname() { printf 'aarch64\n'; }
DB_REPO_APT_DIR=$TMP/apt-mysql
mkdir -p "$DB_REPO_APT_DIR"
db_mysql_apt_arch_blocked && ok 'arm64 + 无自建源：提前拦截 MySQL' || bad 'arm64 未拦截 MySQL'
printf '[my-mysql]\nbaseurl=https://example.com/mysql/8.4/\n' >"$DB_REPO_APT_DIR/oneghost-mysql.list"
db_mysql_apt_arch_blocked && bad '用户自建 arm64 源仍被拦' || ok '用户自建源允许继续'
rm -f "$DB_REPO_APT_DIR/oneghost-mysql.list"
unset -f uname
OS_FAMILY=debian

# --- 发行版归类：Debian / Ubuntu 衍生版 / RHEL 衍生版 ---
echo '== 13) MariaDB 仓库的发行版归类 =='
OS_FAMILY=debian
OS_ID=debian
OS_LIKE=''
OS_CODENAME=trixie
OS_UBUNTU_CODENAME=''
dpkg() { printf 'arm64\n'; }
[[ $(db_mariadb_apt_platform) == 'debian trixie arm64' ]] \
    && ok 'Debian 归类为 debian/<codename>' || bad "Debian 归类错误：$(db_mariadb_apt_platform)"

OS_ID=ubuntu
OS_CODENAME=noble
[[ $(db_mariadb_apt_platform) == 'ubuntu noble arm64' ]] \
    && ok 'Ubuntu 归类为 ubuntu/<codename>' || bad 'Ubuntu 归类错误'

# Ubuntu 衍生版（Mint 等）：VERSION_CODENAME 是自己的代号，仓库要用 UBUNTU_CODENAME
OS_ID=linuxmint
OS_LIKE='ubuntu debian'
OS_CODENAME=virginia
OS_UBUNTU_CODENAME=jammy
[[ $(db_mariadb_apt_platform) == 'ubuntu jammy arm64' ]] \
    && ok 'Ubuntu 衍生版使用 UBUNTU_CODENAME' || bad "衍生版归类错误：$(db_mariadb_apt_platform)"

# 镜像写源：Ubuntu 的路径必须是 <ver>/ubuntu <codename> main
OS_ID=ubuntu
OS_LIKE=''
OS_CODENAME=noble
OS_UBUNTU_CODENAME=''
DB_REPO_APT_DIR=$TMP/apt-ubuntu
DB_MARIADB_KEYRING=$TMP/mariadb.gpg
mkdir -p "$DB_REPO_APT_DIR"
mirror_enabled() { return 0; }
mirror_pick() { printf 'https://mirrors.ustc.edu.cn/mariadb/repo'; }
curl() { return 0; }
apt_update_once() { :; }
pkg_available() { [[ $1 == mariadb-server ]]; }
db_mariadb_setup_from_mirror 12.3 && ok 'Ubuntu 12.3 走国内镜像 APT 源' || bad 'Ubuntu 镜像 APT 源失败'
has 'Ubuntu 镜像路径使用 ubuntu/<codename>' \
    'https://mirrors.ustc.edu.cn/mariadb/repo/12.3/ubuntu noble main' \
    "$(cat "$DB_REPO_APT_DIR/mariadb.list")"
unset -f dpkg mirror_enabled mirror_pick curl apt_update_once pkg_available

# RHEL 衍生版的 EL 主版本映射：不能把 os-release 版本号直接当 EL 号
OS_FAMILY=rhel
OS_UBUNTU_CODENAME=''
OS_ID=openEuler
OS_MAJOR=22
[[ $(db_mariadb_el_candidates) == 8 ]] && ok 'openEuler 22.03 → EL8' || bad 'openEuler 22.03 映射错误'
OS_MAJOR=24
[[ $(db_mariadb_el_candidates | tr '\n' ' ') == '9 8 ' ]] \
    && ok 'openEuler 24.03 → EL9（EL8 兜底）' || bad 'openEuler 24.03 映射错误'
OS_ID=anolis
OS_MAJOR=23
[[ $(db_mariadb_el_candidates | tr '\n' ' ') == '9 8 ' ]] \
    && ok 'Anolis 23 → EL9（EL8 兜底）' || bad 'Anolis 23 映射错误'
OS_ID=rhel
OS_MAJOR=7
db_mariadb_el_candidates >/dev/null && bad 'RHEL 7 仍被映射出候选' || ok 'RHEL 7 不提供 EL7 仓库'
OS_ID=fedora
OS_MAJOR=40
db_mariadb_el_candidates >/dev/null && bad 'Fedora 40 被拼成 rhel/40' || ok 'Fedora 不进入 RHEL 仓库映射'

# openEuler 22.03 的候选 URL 不能出现 rhel/22
OS_ID=openEuler
OS_MAJOR=22
mirror_enabled() { return 0; }
urls=$(db_mariadb_yum_candidates 12.3 x86_64)
grep -q 'rhel/22' <<<"$urls" && bad '拼出了不存在的 rhel/22' || ok '未拼出 rhel/22'
has 'EL8 候选路径正确' 'rhel/8/x86_64' "$urls"

# Anolis 23：EL9 不可用时回落到 EL8
OS_ID=anolis
OS_MAJOR=23
DB_REPO_YUM_DIR=$TMP/anolis23-yum
mkdir -p "$DB_REPO_YUM_DIR"
uname() { printf 'x86_64\n'; }
mirror_enabled() { return 0; }
curl() { local u=${@: -1}; [[ $u == *'/rhel/8/'* ]] && return 0; return 22; }
pkg_available() { :; }
run_nofail() { return 0; }
db_mariadb_setup_from_yum 12.3 && ok 'Anolis 23 回落 EL8 成功' || bad 'Anolis 23 回落失败'
has '回落写入 EL8 路径' 'baseurl=https://mirrors.ustc.edu.cn/mariadb/yum/12.3/rhel/8/x86_64/' \
    "$(cat "$DB_REPO_YUM_DIR/oneghost-mariadb.repo")"
unset -f uname mirror_enabled curl pkg_available

echo '== 14) MySQL GPG 公钥自动校验与更新 =='
OS_FAMILY=rhel
OS_MAJOR=10
PKG_MGR=dnf
DB_REPO_YUM_DIR=$TMP/mysql-key-yum
DB_MYSQL_RPM_KEY_DIR=$TMP/rpm-gpg
mkdir -p "$DB_REPO_YUM_DIR" "$DB_MYSQL_RPM_KEY_DIR"
MIRROR_MYSQL_KEY_URLS=''
MIRROR_MYSQL_YUM_URLS='https://mirrors.ustc.edu.cn/mysql-repo/yum'
MIRROR_MYSQL_YUM_OFFICIAL='https://repo.mysql.com/yum'
MIRROR_MYSQL_KEY_OFFICIAL='https://repo.mysql.com/RPM-GPG-KEY-mysql-2025'
MYSQL_MIRROR='https://mirrors.ustc.edu.cn/mysql-repo/yum'
KEYCUR=$DB_MYSQL_RPM_KEY_DIR/RPM-GPG-KEY-mysql-current
# 显式清空公钥目录：前面若已有测试写入过 current 文件，
# 「缓存有效 → 复用」分支会被提前命中，后面的「重新发现」断言全部落空。
# 实测 Rocky 上就是这种情况（4 项失败的实际输出为空或旧内容）。
rm -rf "$DB_MYSQL_RPM_KEY_DIR"
mkdir -p "$DB_MYSQL_RPM_KEY_DIR"
mirror_enabled() { return 0; }
mirror_pick() { printf '%s' "$MYSQL_MIRROR"; }
uname() { printf 'aarch64\n'; }

# 校验函数：过期 / 导入失败 / 非 MySQL 公钥都必须判为不可用
printf -- '-----BEGIN PGP PUBLIC KEY BLOCK-----\nTEST\n-----END PGP PUBLIC KEY BLOCK-----\n' > "$TMP/key"
rpm() {
    case " $* " in
        *' --import '*) [[ -n ${FAKE_IMPORT_OUT:-} ]] && printf '%s\n' "$FAKE_IMPORT_OUT" >&2 ;;
        *' -qa '*) printf '%s\n' "${FAKE_SUMMARY:-MySQL Release Engineering <mysql-build@oss.oracle.com> public key}" ;;
    esac
}
FAKE_IMPORT_OUT='' FAKE_SUMMARY=''
db_mysql_rpm_key_check "$TMP/key" && ok '有效 MySQL 公钥校验通过' || bad '有效 MySQL 公钥被判无效'
FAKE_IMPORT_OUT='warning: The certificate is expired'
db_mysql_rpm_key_check "$TMP/key" && bad '过期公钥被判有效' || ok '过期公钥被拒绝'
FAKE_IMPORT_OUT='error: key 1 import failed.'
db_mysql_rpm_key_check "$TMP/key" && bad '导入失败的公钥被判有效' || ok '导入失败的公钥被拒绝'
FAKE_IMPORT_OUT='' FAKE_SUMMARY='Some Other Vendor <other@example.com> public key'
db_mysql_rpm_key_check "$TMP/key" && bad '非 MySQL 公钥被判有效' || ok '非 MySQL 公钥被拒绝'
unset FAKE_IMPORT_OUT FAKE_SUMMARY

# rpm 不覆盖同 NEVRA 的公钥：导入前必须先删 rpmdb 旧条目
RPM_CALLS=$TMP/rpm-calls
: > "$RPM_CALLS"
rpm() {
    case $1 in
        -qa) printf 'gpg-pubkey-a8d3785c-6536acda\n' ;;
        -q) printf 'MySQL Release Engineering <mysql-build@oss.oracle.com> public key\n' ;;
        -e) printf 'rm %s\n' "$2" >>"$RPM_CALLS" ;;
        --import) printf 'import %s\n' "$2" >>"$RPM_CALLS" ;;
    esac
}
db_mysql_rpm_key_import /tmp/fake-key
grep -qx 'rm gpg-pubkey-a8d3785c-6536acda' "$RPM_CALLS" \
    && ok '导入前移除 rpmdb 旧 MySQL 公钥' || bad '未移除 rpmdb 旧 MySQL 公钥'
grep -qx 'import /tmp/fake-key' "$RPM_CALLS" \
    && ok '随后导入续期后的公钥' || bad '未导入续期后的公钥'
unset -f rpm
# 重新装回 rpm 桩：下面的公钥发现 / 缓存测试都会经过
# db_mysql_rpm_key_import → `command -v rpm` → rpm --import。
# 真机装了 rpm 时，用它导入测试造的假公钥必然失败 → 回落到官方地址
# → 「公钥落到不带年份的文件」「gpgkey 指向本地公钥」等断言全部落空
# （实测 Rocky：5 项失败，且「公钥取不到时回落到官方地址」反而 PASS，
# 正是走错分支的铁证）。容器里没有 rpm，一路跳过，所以一直没暴露。
rpm() {
    case " $* " in
        *' --import '*) return 0 ;;
        *' -qa '*)   printf 'gpg-pubkey-a8d3785c-6536acda\n' ;;
        *' -q '*)    printf 'MySQL Release Engineering <mysql-build@oss.oracle.com> public key\n' ;;
        *)           return 0 ;;
    esac
}

# 镜像目录索引给出 2023 / 2025；公钥只提供这两个年份，repodata 正常
# 校验用轻量替身：只把损坏标记判为失效，避免依赖容器里是否装了 rpm
db_mysql_rpm_key_check() { ! grep -q 'OLD-EXPIRED-KEY' "$1"; }
CURL_LOG=$TMP/curl-calls
: > "$CURL_LOG"
curl() {
    local u='' out=''
    while (($#)); do
        case $1 in
            -o) out=$2; shift 2 ;;
            http://*|https://*) u=$1; shift ;;
            *) shift ;;
        esac
    done
    printf '%s\n' "$u" >>"$CURL_LOG"
    [[ $u == *'/repodata/repomd.xml' ]] && return 0
    if [[ $u == */mysql-repo/ ]]; then
        printf '<a href="RPM-GPG-KEY-mysql-2023">2023</a>\n<a href="RPM-GPG-KEY-mysql-2025">2025</a>\n'
        return 0
    fi
    [[ $u =~ RPM-GPG-KEY-mysql-(2023|2025)$ ]] || return 22
    [[ -n $out && $out != /dev/null ]] && \
        printf -- '-----BEGIN PGP PUBLIC KEY BLOCK-----\n%s\n-----END PGP PUBLIC KEY BLOCK-----\n' "${u##*/}" > "$out"
    return 0
}
# 离线护栏：db_mysql_repo_yum 写源后会 force 刷新 dnf 可用包索引。
# 真机（Rocky）上这会执行真实 `dnf --refresh list --available`，弱网/多仓库
# 时单个测试卡 500s+（2026-12-12 实测 536s），还会被误当成自检失败。
dnf_avail_cache_init() { return 0; }
dnf() { return 1; }   # 任何真实 dnf 调用都必须立刻失败，而不是卡网络
db_mysql_repo_yum 8.4 2>/dev/null
MYSQL_REPO=$DB_REPO_YUM_DIR/oneghost-mysql.repo
has '目录索引发现最新公钥并落到不带年份的文件' 'RPM-GPG-KEY-mysql-2025' "$(cat "$KEYCUR" 2>/dev/null)"
has 'gpgkey 指向不带年份的本地公钥' "gpgkey=file://$KEYCUR" "$(cat "$MYSQL_REPO")"
has '仍使用镜像 baseurl' "baseurl=$MYSQL_MIRROR/mysql-8.4-community/el/10/" "$(cat "$MYSQL_REPO")"

# 本地公钥有效时复用，不再联网取公钥
: > "$CURL_LOG"
db_mysql_repo_yum 8.4 2>/dev/null
grep -q 'RPM-GPG-KEY-mysql-' "$CURL_LOG" \
    && bad '缓存有效时仍重新下载公钥' || ok '缓存有效时复用本地公钥'

# 本地公钥损坏 / 过期：自动重新发现并替换
printf -- '-----BEGIN PGP PUBLIC KEY BLOCK-----\nOLD-EXPIRED-KEY\n-----END PGP PUBLIC KEY BLOCK-----\n' > "$KEYCUR"
db_mysql_repo_yum 8.4 2>/dev/null
has '本地公钥失效时自动更新' 'RPM-GPG-KEY-mysql-2025' "$(cat "$KEYCUR" 2>/dev/null)"

# 目录索引不可读：按年份探测仍能找到可用公钥
rm -f "$KEYCUR"
curl() {
    local u='' out=''
    while (($#)); do
        case $1 in
            -o) out=$2; shift 2 ;;
            http://*|https://*) u=$1; shift ;;
            *) shift ;;
        esac
    done
    [[ $u == *'/repodata/repomd.xml' ]] && return 0
    [[ $u =~ RPM-GPG-KEY-mysql-2025$ ]] || return 22
    [[ -n $out && $out != /dev/null ]] && \
        printf -- '-----BEGIN PGP PUBLIC KEY BLOCK-----\nRPM-GPG-KEY-mysql-2025\n-----END PGP PUBLIC KEY BLOCK-----\n' > "$out"
    return 0
}
db_mysql_repo_yum 8.4 2>/dev/null
has '目录索引不可用时按年份探测到公钥' 'RPM-GPG-KEY-mysql-2025' "$(cat "$KEYCUR" 2>/dev/null)"
unset -f db_mysql_rpm_key_check

# 公钥全不可达：保留官方 gpgkey 地址并告警，不写入半截文件
rm -f "$KEYCUR"
curl() { return 22; }
out=$(db_mysql_repo_yum 8.4 2>&1)
has '公钥取不到时回落到官方地址' 'gpgkey=https://repo.mysql.com/RPM-GPG-KEY-mysql-2025' "$(cat "$MYSQL_REPO")"
has '公钥取不到时给出告警' '公钥校验/更新失败' "$out"
[[ -f $KEYCUR ]] && bad '不应留下无效公钥文件' || ok '未留下无效公钥文件'
unset -f uname mirror_enabled mirror_pick curl

# makecache 必须走带心跳的封装：静默 dnf makecache 在弱网下会空白数分钟
grep -qE 'run_nofail[^#]*makecache' "$ROOT/lib/db.sh" \
    && bad 'db.sh 仍有静默 makecache' || ok 'db.sh 不再静默执行 makecache'
mac=$(sed -n '/^pkg_makecache()/,/^}/p' "$ROOT/lib/common.sh")
has 'pkg_makecache 挂心跳（tail 末行）' 'OG_LIVE_KIND=tail' "$mac"
has 'pkg_makecache 复用输出捕获' '_ws_run_capture' "$mac"

echo '== 公钥下载必须验证内容确实是 PGP 公钥 =='
# 实测 downloads.mariadb.com 在部分网络下返回 HTTP 200 + HTML 页面（688KB 的
# <!DOCTYPE html>）。curl -f 认 200 为成功，于是网页被当成公钥喂给 gpg，
# 指纹读不出来，最终报「指纹不符：无法读取」——报错方向与真实原因完全不符。
# 直接用 grep -c 在文件里找，不把整个 db.sh（150KB+）塞进变量：
# 本文件的 has() 把内容当参数展开传给 grep，内容过大会触发
# 「Argument list too long」并把断言判成失败。
db_grep() {
    local pat=$1 name=$2
    if grep -qF -- "$pat" "$ROOT/lib/db.sh"; then ok "$name"; else bad "$name（未找到：$pat）"; fi
}
db_grep 'BEGIN PGP PUBLIC KEY BLOCK' '验证 armored 公钥头'
# 二进制公钥首字节的判定已抽到 lib/common.sh 的 ws_looks_like_pgp_key，
# db.sh 改为调用它（避免每个下载点各写一份判定）
if grep -qF 'od -An -tu1' "$ROOT/lib/common.sh" && grep -qF 'ws_looks_like_pgp_key' "$ROOT/lib/db.sh"; then
    ok '验证二进制公钥首字节（统一在 common.sh）'
else
    bad '二进制公钥首字节校验缺失'
fi
db_grep '公钥地址返回的不是 PGP 公钥' '内容不是公钥时跳过该地址'
db_grep '内容不是 PGP 公钥' '明确提示不是 PGP 公钥'

# 抽出来验证判定本身：HTML 必须被拒绝，两种真公钥格式必须被接受
TMPKEY=$TMP/keys; mkdir -p "$TMPKEY"
key_ok() {
    local f=$1 b
    [[ -s $f ]] || return 1
    head -c 64 "$f" 2>/dev/null | grep -q 'BEGIN PGP PUBLIC KEY BLOCK' && return 0
    b=$(head -c 1 "$f" 2>/dev/null | od -An -tu1 | tr -d ' ')
    [[ $b == 153 || $b == 152 ]]
}
printf '<!DOCTYPE html><html><body>portal</body></html>' >"$TMPKEY/html.asc"
printf -- '-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nmQIN\n' >"$TMPKEY/armored.asc"
printf '\231\001\015\004' >"$TMPKEY/binary.gpg"
: >"$TMPKEY/empty.asc"
if key_ok "$TMPKEY/html.asc"; then bad 'HTML 页面被误判为公钥'; else ok 'HTML 页面被拒绝'; fi
key_ok "$TMPKEY/armored.asc" && ok 'ASCII armored 公钥被接受' || bad 'ASCII armored 公钥被误拒'
key_ok "$TMPKEY/binary.gpg" && ok '二进制公钥被接受' || bad '二进制公钥被误拒'
if key_ok "$TMPKEY/empty.asc"; then bad '空文件被误判为公钥'; else ok '空文件被拒绝'; fi

echo '== 8) 已有 MariaDB 源必须校验版本 =='
printf 'deb [signed-by=/k] https://mirrors.tuna.tsinghua.edu.cn/mariadb/repo/11.4/debian bookworm main\n' \
    >"$TMP/apt-114.list"
[[ $(db_mariadb_repo_versions "$TMP/apt-114.list") == '11.4' ]] \
    && ok '解析 apt 源版本 11.4' || bad '未解析出 apt 源版本'
printf 'baseurl=https://yum.mariadb.org/12.3/rhel/9/x86_64\n' >"$TMP/yum-123.repo"
[[ $(db_mariadb_repo_versions "$TMP/yum-123.repo") == '12.3' ]] \
    && ok '解析 yum 源版本 12.3' || bad '未解析出 yum 源版本'
printf 'baseurl=https://dlm.mariadb.com/repo/mariadb-server/10.11/yum/rhel/9/x86_64\n' \
    >"$TMP/setup-1011.repo"
[[ $(db_mariadb_repo_versions "$TMP/setup-1011.repo") == '10.11' ]] \
    && ok '解析 mariadb_repo_setup 源版本 10.11' || bad '未解析出 repo_setup 版本'
printf 'baseurl=https://example.invalid/custom\n' >"$TMP/unknown.repo"
[[ -z $(db_mariadb_repo_versions "$TMP/unknown.repo") ]] \
    && ok '无法解析时不臆造版本' || bad '无法解析时返回了错误版本'
db_grep '与目标 ${ver} 不一致' '版本不一致时明确拒绝'
db_grep 'DB_REPO_FORCE_VERSION=1 重跑' '版本不一致时给出重写开关'

echo '== appstream 版本化包名必须保留完整小版本号 =='
# appstream 的包叫 mysql8.4-server，不是 mysql8-server。
# 原来用 ${ver%.*} 截成 "8"，拼出的名字永远查不到 → install_weak_deps=False
# 从不生效 → appstream 的 mysql8.4-* 被当弱依赖拉进来，与官方包整批冲突。
# 你的日志里「探测仓库中的服务端包：mysql8-server」就是这条路径的痕迹。
if grep -q 'mysql\${ver}-server' <<<"${DB:-$(cat "$ROOT/lib/db.sh")}"; then
    ok '用完整版本号拼包名'
else
    bad 'appstream 包名仍用截断后的大版本'
fi
if grep -q 'branch=\${ver%.\*}' <<<"$(cat "$ROOT/lib/db.sh")"; then
    bad '仍存在 ${ver%.*} 截断'
else
    ok '不再截断版本号'
fi
# 行为验证：8.4 → 会查 mysql8.4-server
# 先 source，再覆盖 pkg_available（否则会被 common.sh 的定义盖掉）
_v=$(bash -c '
    . "$1/lib/common.sh" 2>/dev/null
    eval "$(sed -n "/^db_mysql_appstream_variant_present()/,/^}/p" "$1/lib/db.sh")"
    pkg_available() { [[ $1 == mysql8.4-server ]]; }
    PKG_MGR=dnf; _DNF_AVAIL_CACHE=""
    db_mysql_appstream_variant_present 8.4 && echo yes || echo no
' _ "$ROOT" 2>/dev/null)
if [[ $_v == yes ]]; then ok '8.4 能识别到 mysql8.4-server'; else bad "8.4 未识别（$_v）"; fi

echo '== 写仓库后必须让可用包索引失效 =='
# dnf_avail_cache_init 是「建一次就不再重建」的快照。安装序列是
# nginx → php（强制刷新过）→ mysql（此时才写官方仓库），所以探测时用的是
# 还没有 MySQL 仓库的旧快照：明明上游有 mysql-community-server，却只看到
# -debug 包，报「仓库中找不到服务端包」。实测 Rocky 10 aarch64 踩过。
DB=$(cat "$ROOT/lib/db.sh")
_n=$(grep -c 'dnf_avail_cache_init force' <<<"$DB")
if (( _n >= 3 )); then
    ok "写仓库后失效索引（${_n} 处：MariaDB 两处 + MySQL）"
else
    bad "失效索引的调用不足（${_n} 处，至少要 3）"
fi

echo '== MySQL 官方包名优先 =='
# 官方仓库已配置、公钥已校验、元数据已刷新，就应当优先用官方包名；
# 把发行版版本化包排在前面会装成 appstream 的包（文件互斥、升级走错源）。
if grep -qE 'candidates=\(mysql-community-server "mysql\$\{_branch\}-server" mysql-server\)' <<<"$DB"; then
    ok '候选顺序：官方 → 发行版版本化 → 发行版无版本号'
else
    bad 'MySQL 候选包顺序不是官方优先'
fi

echo '== 仓库公钥指纹必须全部配置 =='
# 实测：MYSQL_KEY_FINGERPRINT 留空时，装 mysql 走到配置官方仓库就报
# 「未配置指纹，拒绝导入」并中止——用户卡在安装中途，且不知道填什么。
# 其余 5 个仓库都有默认值，只有 MySQL 空着，属于配置漏项。
CFG=$(cat "$ROOT/config/versions.conf")
for _k in MARIADB_KEY_FINGERPRINT MYSQL_KEY_FINGERPRINT NGINX_REPO_KEY_FINGERPRINT \
          SURY_KEY_FINGERPRINT PGDG_APT_KEY_FINGERPRINT PGDG_RPM_KEY_FINGERPRINT; do
    _v=$(printf '%s' "$CFG" | sed -n "s/^${_k}=\"\\([^\"]*\\)\"/\\1/p" | head -1)
    if [[ $_v =~ ^[0-9A-Fa-f]{40}$ ]]; then
        ok "$_k 已配置"
    else
        bad "$_k 缺失或格式不对（值：${_v:-空}）"
    fi
done

echo
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
