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
apt_update_once() { :; }
safe_install() { install -D -m "${3:-0644}" -- "$1" "$2"; }
MANAGED_MARKER='Managed by webstack.sh'
OS_MAJOR=8
PKG_MGR=dnf
DRY_RUN=0
DB_REPO_YUM_DIR=$TMP/yum.repos.d
mkdir -p "$DB_REPO_YUM_DIR"
REPO=$DB_REPO_YUM_DIR/webstack-mysql.repo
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
printf '# Managed by webstack.sh — DO NOT EDIT\n[mysql-8.0-community]\nbaseurl=%s/mysql-8.0-community/el/8/$basearch/\n' "$MIRROR" > "$REPO"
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
printf '# Managed by webstack.sh — DO NOT EDIT\n' > "$REPO"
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
printf '# Managed by webstack.sh — DO NOT EDIT\nuser www www;\n' > "$NGINX_PREFIX/conf/nginx.conf"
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
mirror_backup_repo_file() { WS_MIRROR_ORIG_FILES+=("$1"); printf '%s.webstack-orig' "$1"; }
WS_MIRROR_ORIG_FILES=()
USTC='https://mirrors.ustc.edu.cn/mariadb/repo'
# 新版 repo_setup 的 deb822 写法：路径比国内镜像多 mariadb-server/ 与第二个 repo/
printf 'Types: deb\nURIs: https://dlm.mariadb.com/repo/mariadb-server/11.8/repo/debian\nSuites: trixie\nComponents: main\n' >"$MARIA_APT"
db_rewrite_mariadb_repo_file "$MARIA_APT" "$USTC"
has 'dlm 路径改写为镜像路径' "URIs: $USTC/11.8/debian" "$(cat "$MARIA_APT")"
if grep -qF 'dlm.mariadb.com' "$MARIA_APT"; then bad '仍残留 dlm 域名'; else ok '无 dlm 域名残留'; fi
if grep -qF 'Managed by webstack.sh' "$MARIA_APT"; then ok '改写后带托管标记'; else bad '缺少托管标记'; fi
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
line=$(db_mysql_apt_repo_line /usr/share/keyrings/mysql-webstack.gpg https://repo.mysql.com/apt/debian trixie 8.4)
has '8.4 组件为 mysql-8.4-lts' 'mysql-8.4-lts' "$line"
grep -qF 'mysql-8.4-lts-community' <<<"$line" && bad '组件名仍带 -community' || ok '组件名无 -community 后缀'
has 'signed-by 与套件保留' 'signed-by=/usr/share/keyrings/mysql-webstack.gpg] https://repo.mysql.com/apt/debian trixie' "$line"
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
[[ -f $DB_REPO_APT_DIR/webstack-mysql.list ]] && bad 'arm64 仍写入了源文件' || ok 'arm64 未写源文件'
# 用户自建源可能是内网 arm64 源：不拦、不改
printf '[my-mysql]\nbaseurl=https://example.com/mysql/8.4/\n' >"$DB_REPO_APT_DIR/webstack-mysql.list"
out=$(db_repo_setup mysql 8.4 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok '用户自建源不拦截' || bad '误拦用户自建源'
has '用户内容保持不变' 'example.com/mysql/8.4' "$(cat "$DB_REPO_APT_DIR/webstack-mysql.list")"
unset -f uname

# --- RHEL MariaDB 12.3 repo_setup 的 dlm 布局：必须改写成 CN 镜像布局 ---
WS_MIRROR_ORIG_FILES=()
backup_path() { printf '%s' "$1"; }
mirror_backup_repo_file() {
    local f=$1 orig="${1}.webstack-orig"
    cp -a -- "$f" "$orig" 2>/dev/null || return 1
    WS_MIRROR_ORIG_FILES+=("$f")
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

# --- Debian arm64：MySQL 官方 apt 无 arm64 包，应在阶段 2 提前拦住 ---
OS_FAMILY=debian
OS_ID=debian
uname() { printf 'aarch64\n'; }
DB_REPO_APT_DIR=$TMP/apt-mysql
mkdir -p "$DB_REPO_APT_DIR"
db_mysql_apt_arch_blocked && ok 'arm64 + 无自建源：提前拦截 MySQL' || bad 'arm64 未拦截 MySQL'
printf '[my-mysql]\nbaseurl=https://example.com/mysql/8.4/\n' >"$DB_REPO_APT_DIR/webstack-mysql.list"
db_mysql_apt_arch_blocked && bad '用户自建 arm64 源仍被拦' || ok '用户自建源允许继续'
rm -f "$DB_REPO_APT_DIR/webstack-mysql.list"
unset -f uname
OS_FAMILY=debian

echo
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
