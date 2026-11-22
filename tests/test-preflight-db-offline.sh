#!/usr/bin/env bash
# 离线回归：阶段 0「已有组件现状」的数据库探测 + 安装清单处置动作
# （不联网、不需要 root、不动真实 systemd）
#
# 背景：脚本在执行前应当先看清本机有什么。数据库尤其重要 —— 已有实例时
# 安装阶段只会「确保服务启动」，绝不重置 root 密码；清单里也要一眼看出
# 这次是「新装 / 跳过沿用 / 升级 / 冲突」。这里锁死四件事：
#   1) 类型优先级：本脚本状态记录 → 服务端包 → 服务单元 → 客户端提示；
#   2) 只有客户端时不得冒充「服务端已装」；
#   3) 版本解析认得 MariaDB 的 "Distrib 11.8.2" 与 MySQL 的 "Ver 8.4.6"，
#      不会把 MariaDB 客户端的 "Ver 15.1" 当成数据库版本；
#   4) 体检报告与清单文案：运行状态 / 开机自启 / 处置动作都写清楚。
#
# 用法：bash tests/test-preflight-db-offline.sh

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/preflight.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/db.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }
has() { if [[ ${1:-} == *"$2"* ]]; then ok "$3"; else bad "$3（输出里没有：$2）"; fi; }
hasnt() { if [[ ${1:-} == *"$2"* ]]; then bad "$3（不该出现：$2）"; else ok "$3"; fi; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-preflight-db.XXXXXX")
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

STATE_DIR=$TMP/state
WS_DB_STATE_DIR=$STATE_DIR/state
WS_DB_UNIT_DIRS=$TMP/units
WS_PHP_ETC=$TMP/php
FAKE_BIN=$TMP/bin
mkdir -p "$WS_DB_STATE_DIR" "$WS_DB_UNIT_DIRS" "$WS_PHP_ETC" "$FAKE_BIN"
PATH=$FAKE_BIN:$PATH
export PATH

# --- 桩：包探测、包版本、systemctl 客户端输出 -------------------------------
FAKE_PKG=''
_ws_pkg_installed() { [[ -n $FAKE_PKG && $1 == "$FAKE_PKG" ]]; }
_ws_db_pkg_ver() { return 1; }

cat >"$FAKE_BIN/mariadb" <<'EOS'
#!/usr/bin/env bash
printf 'mariadb  Ver 15.1 Distrib 11.8.2-MariaDB, for debian-linux-gnu (aarch64) using EditLine wrapper\n'
EOS
cat >"$FAKE_BIN/mysql" <<'EOS'
#!/usr/bin/env bash
printf 'mysql  Ver 8.4.6 for Linux on aarch64 (MySQL Community Server - GPL)\n'
EOS
cat >"$FAKE_BIN/systemctl" <<'EOS'
#!/usr/bin/env bash
case ${1:-} in
    is-active)  printf '%s\n' "${FAKE_DB_ACTIVE:-inactive}" ;;
    is-enabled) printf '%s\n' "${FAKE_DB_ENABLED:-disabled}" ;;
    *) exit 0 ;;
esac
EOS
chmod +x "$FAKE_BIN"/mariadb "$FAKE_BIN"/mysql "$FAKE_BIN"/systemctl
export FAKE_DB_ACTIVE=inactive FAKE_DB_ENABLED=disabled

reset_db() {
    rm -rf "$WS_DB_STATE_DIR" "$WS_DB_UNIT_DIRS"
    mkdir -p "$WS_DB_STATE_DIR" "$WS_DB_UNIT_DIRS"
    FAKE_PKG=''
    WS_DB_CLIENTS='ws-no-such-client'
    export FAKE_DB_ACTIVE=inactive FAKE_DB_ENABLED=disabled
    WS_ENV_DB_TYPE=''; WS_ENV_DB_VER=''; WS_ENV_DB_UNIT=''; WS_ENV_DB_SRC=''
    WS_ENV_DB_SERVER=no; WS_ENV_DB_CLIENT=no; WS_ENV_DB_DATADIR=''
    WS_ENV_DB_ACTIVE=''; WS_ENV_DB_ENABLED=''
}

echo '== 1) 版本文本解析 =='
eq 'MariaDB 取 Distrib 而不是 Ver 15.1' \
    "$(_ws_db_ver_text 'mariadb  Ver 15.1 Distrib 11.8.2-MariaDB, for debian-linux-gnu')" '11.8'
eq 'MySQL 取 Ver' "$(_ws_db_ver_text 'mysql  Ver 8.4.6 for Linux on aarch64')" '8.4'
eq 'apt 版本带 epoch 时跳过 1:' "$(_ws_db_ver_text '1:11.8.2+maria~deb13')" '11.8'
eq 'rpm / Debian 补丁后缀只取 major.minor' "$(_ws_db_ver_text '8.0.44-0ubuntu0.24.04.1')" '8.0'
out=$(_ws_db_ver_text 'not a version'); RC=$?
eq '无法解析时输出为空' "$out" ''
(( RC != 0 )) && ok '无法解析时返回非 0' || bad "无法解析时应返回非 0，实际 $RC"

echo '== 2) 服务单元探测 =='
: >"$WS_DB_UNIT_DIRS/mariadb.service"
eq '只有 mariadb 单元 → mariadb' "$(_ws_db_find_unit mariadb)" 'mariadb'
eq 'mysql 类型回落到唯一的 mariadb 单元' "$(_ws_db_find_unit mysql)" 'mariadb'
: >"$WS_DB_UNIT_DIRS/mysqld.service"
eq 'mysql 类型优先 mysqld' "$(_ws_db_find_unit mysql)" 'mysqld'
eq 'mariadb 类型优先 mariadb' "$(_ws_db_find_unit mariadb)" 'mariadb'
rm -f "$WS_DB_UNIT_DIRS"/*.service
out=$(_ws_db_find_unit mariadb); RC=$?
eq '没有单元时输出为空' "$out" ''
(( RC != 0 )) && ok '没有单元时返回非 0' || bad "没有单元时应返回非 0，实际 $RC"

echo '== 3) 数据库现状采集 =='
reset_db
: >"$WS_DB_STATE_DIR/db-mariadb-11.8"
SRV_FAKE=$TMP/srvbin/mariadbd
mkdir -p "${SRV_FAKE%/*}"
printf '#!/usr/bin/env bash\nprintf "mariadbd  Ver 11.8.2-MariaDB\\n"\n' >"$SRV_FAKE"
chmod +x "$SRV_FAKE"
WS_DB_SERVER_BINS=$SRV_FAKE
_ws_probe_db_state
eq '状态记录 → 类型' "$WS_ENV_DB_TYPE" 'mariadb'
eq '状态记录 → 版本' "$WS_ENV_DB_VER" '11.8'
# 只有状态记录 + 二进制、没有 systemd unit / init.d / 包 => 属于卸载残留。
# 这种残骸起不来也管不了，报成「已有实例」会让用户以为数据库还在跑
# （实测 Debian 13 卸载后重装：体检显示有 MariaDB 12.3，实际连 unit 都没有）。
eq '状态记录 + 二进制但无 unit → 判为残留' "$WS_ENV_DB_SRC" 'residual'
eq '状态记录 + 二进制但无 unit → 不算服务端' "$WS_ENV_DB_SERVER" 'no'
# 光有 unit 仍然不够：必须「包已安装」或「数据目录非空」才算可用实例。
: >"$WS_DB_UNIT_DIRS/mariadb.service"
_ws_probe_db_state
eq '只有 unit、无包无数据 → 仍判残留' "$WS_ENV_DB_SRC" 'residual'
eq '只有 unit、无包无数据 → 不算服务端' "$WS_ENV_DB_SERVER" 'no'
# 补上数据目录才算真正的可用实例
DATADIR_FAKE=$TMP/datadir-mysql
mkdir -p "$DATADIR_FAKE" && : >"$DATADIR_FAKE/ibdata1"
WS_DB_DATADIRS=$DATADIR_FAKE
_ws_probe_db_state
eq '有 unit + 数据目录 → 服务端存在' "$WS_ENV_DB_SERVER" 'yes'
WS_DB_DATADIRS=/var/lib/mysql
rm -rf "$DATADIR_FAKE"
rm -f "$WS_DB_UNIT_DIRS/mariadb.service"
unset WS_DB_SERVER_BINS

reset_db
FAKE_PKG=mariadb-server
WS_DB_CLIENTS=mariadb
_ws_probe_db_state
eq '只有服务端包 → 类型' "$WS_ENV_DB_TYPE" 'mariadb'
eq '只有服务端包 → 来源' "$WS_ENV_DB_SRC" 'pkg'
eq '只有服务端包 → 服务端存在' "$WS_ENV_DB_SERVER" 'yes'
eq '没有状态记录时用客户端补版本' "$WS_ENV_DB_VER" '11.8'

reset_db
: >"$WS_DB_UNIT_DIRS/mariadb.service"
_ws_probe_db_state
eq '只有服务单元 → 类型' "$WS_ENV_DB_TYPE" 'mariadb'
eq '只有服务单元 → 来源判残留' "$WS_ENV_DB_SRC" 'residual'
eq '只有服务单元 → 单元名' "$WS_ENV_DB_UNIT" 'mariadb'
eq '只有服务单元（无包 / 二进制）→ 不算服务端' "$WS_ENV_DB_SERVER" 'no'

# 包卸载后常见：unit / init.d 残留 + 数据目录还在，必须提示而不是当成已有实例。
reset_db
: >"$WS_DB_UNIT_DIRS/mariadb.service"
RESID=$TMP/residual-mysql
mkdir -p "$RESID/old"
printf 'x\n' >"$RESID/old/data"
RESID_CNF=$TMP/residual.cnf
printf '[mysqld]\ndatadir=%s\n' "$RESID" >"$RESID_CNF"
WS_DB_CONFIG_FILE=$RESID_CNF
WS_DB_SERVER_BINS=$TMP/no-such-mariadbd
_ws_probe_db_state
eq '残留 unit + 数据目录 → 不算服务端' "$WS_ENV_DB_SERVER" 'no'
eq '残留数据目录仍被记录' "$WS_ENV_DB_DATADIR" "$RESID"
unset WS_DB_CONFIG_FILE WS_DB_SERVER_BINS

reset_db
WS_DB_CLIENTS=mariadb
_ws_probe_db_state
eq '只有客户端 → 客户端标记' "$WS_ENV_DB_CLIENT" 'yes'
eq '只有客户端 → 不算服务端' "$WS_ENV_DB_SERVER" 'no'
eq '只有客户端 → 类型只作提示' "$WS_ENV_DB_TYPE" 'mariadb'
eq '只有客户端 → 来源标记' "$WS_ENV_DB_SRC" 'client'

reset_db
: >"$WS_DB_STATE_DIR/db-mysql-8.4"
FAKE_PKG=mariadb-server
: >"$WS_DB_UNIT_DIRS/mariadb.service"
_ws_probe_db_state
eq '状态记录优先于包名与单元' "$WS_ENV_DB_TYPE" 'mysql'
eq '状态记录版本优先' "$WS_ENV_DB_VER" '8.4'

echo '== 3b) 手装 MySQL：版本看服务端二进制，datadir 看 my.cnf =='
reset_db
SRV_BIN=$TMP/srvbin
mkdir -p "$SRV_BIN"
cat >"$SRV_BIN/mysqld" <<'EOS'
#!/usr/bin/env bash
printf 'mysqld  Ver 8.4.6 for Linux on aarch64 (MySQL Community Server - GPL)\n'
EOS
chmod +x "$SRV_BIN/mysqld"
: >"$WS_DB_UNIT_DIRS/mysqld.service"
CNF=$TMP/my.cnf
mkdir -p "$TMP/mysql-data"
printf '[mysqld]\ndatadir=%s\nsocket=%s/mysql.sock\n' "$TMP/mysql-data" "$TMP/mysql-data" >"$CNF"
WS_DB_SERVER_BINS=$SRV_BIN/mysqld
WS_DB_CONFIG_FILE=$CNF
WS_DB_CLIENTS=mariadb          # 发行版旧客户端（11.8）不该盖掉服务端版本
_ws_probe_db_state
eq '手装实例 → 类型按单元名' "$WS_ENV_DB_TYPE" 'mysql'
eq '版本取 mysqld 而不是发行版客户端' "$WS_ENV_DB_VER" '8.4'
eq 'datadir 从 my.cnf 读取' "$WS_ENV_DB_DATADIR" "$TMP/mysql-data"

CLIENT_BIN=$TMP/mysqlbin
mkdir -p "$CLIENT_BIN"
cat >"$CLIENT_BIN/mysql" <<'EOS'
#!/usr/bin/env bash
printf 'mysql  Ver 9.9.9 for Linux on aarch64\n'
EOS
chmod +x "$CLIENT_BIN/mysql"
eq '客户端不在 PATH 也能发现' \
   "$( PATH=/usr/bin:/bin WS_DB_CLIENT_DIRS=$CLIENT_BIN WS_DB_CLIENTS=mysql _ws_db_client_bin )" "$CLIENT_BIN/mysql"
eq '按客户端目录探测版本' \
   "$( PATH=/usr/bin:/bin WS_DB_CLIENT_DIRS=$CLIENT_BIN WS_DB_CLIENTS=mysql _ws_db_client_ver )" '9.9'
unset WS_DB_SERVER_BINS WS_DB_CONFIG_FILE

echo '== 4) 运行 / 自启状态归一 =='
reset_db
: >"$WS_DB_UNIT_DIRS/mariadb.service"
export FAKE_DB_ACTIVE=active FAKE_DB_ENABLED=enabled
_ws_probe_db_state
eq '运行状态 active' "$WS_ENV_DB_ACTIVE" 'active'
eq '自启状态 enabled' "$WS_ENV_DB_ENABLED" 'enabled'
export FAKE_DB_ACTIVE='System has not been booted with systemd'
_ws_probe_db_state
eq '无法识别的输出归为 unknown' "$WS_ENV_DB_ACTIVE" 'unknown'

echo '== 5) 清单处置动作 =='
reset_db
eq '未装 → 新装' \
    "$(db_plan_action mariadb 12.3 '' '' no no)" \
    '新装（官方仓库安装 + 初始化 root 密码）'
eq '只有客户端 → 新装但不动客户端' \
    "$(db_plan_action mariadb 12.3 mariadb 11.8 no yes)" \
    '新装（本机只有客户端，不动它）'
eq '已有同类型实例 → 跳过并保护数据' \
    "$(db_plan_action mariadb 12.3 mariadb 11.8 yes no)" \
    '跳过安装，沿用本机 MariaDB 11.8（不重置 root 密码、不改写 my.cnf）'
eq '已有不同类型实例 → 冲突' \
    "$(db_plan_action mariadb 12.3 mysql 8.4 yes no)" \
    '冲突：本机已有 MySQL 8.4，本次不会安装，也不会改动它'
: >"$STATE_DIR/state/db-mariadb-12.3"
eq '本脚本已装同版本 → 已就绪' \
    "$(db_plan_action mariadb 12.3 mariadb 12.3 yes no)" \
    '已就绪（重跑只补齐配置 / 服务）'

echo '== 6) 阶段 0 报告文案 =='
stub_env() {
    WS_ENV_OS_FILE=/etc/os-release; WS_ENV_OS_NAME='Test Linux'; WS_ENV_OS_ID=debian
    WS_ENV_OS_VER=13; WS_ENV_OS_CODENAME=trixie; WS_ENV_OS_FAMILY=debian; WS_ENV_OS_TESTED=yes
    WS_ENV_PKG_MGR=apt; WS_ENV_ARCH=aarch64; WS_ENV_KERNEL='Linux aarch64'
    WS_ENV_BASH=${BASH_VERSION:-5.2}; WS_ENV_USER=root; WS_ENV_UID=0; WS_ENV_GID=0
    WS_ENV_EUID=0; WS_ENV_SUDO='已是 root'; WS_ENV_INIT='systemd（运行中）'
    WS_ENV_WRITE_ETC=yes; WS_ENV_WRITE_LOCAL=yes; WS_ENV_DISK_MB=8192; WS_ENV_MEM_MB=4096
    WS_ENV_BUSY_PORTS=''; WS_ENV_CORE_MISSING=''; WS_ENV_BUILD_MISSING=''
    WS_ENV_NGINX_PKG=no; WS_ENV_NGINX_SRC=no; WS_ENV_NGINX_VER=''
    WS_ENV_PHP_FPM=''; WS_ENV_PHP_CLI_VER=''
    WS_ENV_DB_SERVER=no; WS_ENV_DB_CLIENT=no; WS_ENV_DB_TYPE=''; WS_ENV_DB_VER=''
    WS_ENV_DB_UNIT=''; WS_ENV_DB_SRC=''; WS_ENV_DB_ACTIVE=''; WS_ENV_DB_ENABLED=''
    WS_ENV_DB_PKG=''; WS_ENV_DB_DATADIR=''
    WS_ENV_APACHE=no; WS_ENV_PANEL=no; WS_ENV_TIME_SYNC=yes
    _ws_repo_count() { printf '1'; }
}
report() { preflight_check report-only 2>&1; }

stub_env
out=$(report) || true
has "$out" '数据库现状' '报告包含数据库现状一项'
has "$out" '未安装 MySQL / MariaDB' '未装数据库时明确说明'
has "$out" 'Nginx 现状' '报告包含 Nginx 现状'
has "$out" 'PHP 现状' '报告包含 PHP 现状'

stub_env
WS_ENV_DB_SERVER=yes WS_ENV_DB_TYPE=mariadb WS_ENV_DB_VER=11.8
WS_ENV_DB_SRC=state WS_ENV_DB_UNIT=mariadb WS_ENV_DB_PKG=mariadb-server
WS_ENV_DB_ACTIVE=active WS_ENV_DB_ENABLED=enabled
out=$(report) || true
has "$out" 'MariaDB 11.8' '报告写出版本'
has "$out" '本脚本安装记录' '报告点明来源'
has "$out" '服务=mariadb' '报告写出服务单元'
has "$out" '运行=运行中' '报告写出运行状态'
has "$out" '自启=是' '报告写出开机自启'
hasnt "$out" '已有实例当前未运行' '运行中的实例不误报 WARN'

stub_env
WS_ENV_DB_SERVER=yes WS_ENV_DB_TYPE=mariadb WS_ENV_DB_VER=11.8
WS_ENV_DB_UNIT=mariadb WS_ENV_DB_ACTIVE=inactive WS_ENV_DB_ENABLED=disabled
out=$(report) || true
has "$out" '运行=未运行' '未运行时状态可见'
has "$out" '自启=否' '未设自启时状态可见'
# 汇总区只在体检通过后打印；bash 3.2 会先被「解释器过低」拦下，macOS 自带
# bash 3.2 下跳过这两项（正式验证环境是 Debian 13 / bash 5.2 容器）。
if (( BASH_VERSINFO[0] >= 4 )); then
    has "$out" '已有实例当前未运行' '未运行的已有实例给出 WARN 说明'
    has "$out" '绝不重置 root 密码' 'WARN 说明保护既有密码'
else
    printf '  [SKIP] bash 3.2 会提前终止体检，跳过汇总区文案断言\n'
fi

stub_env
WS_ENV_DB_CLIENT=yes
out=$(report) || true
has "$out" '只检测到 mysql / mariadb 客户端' '只有客户端时不冒充服务端'

stub_env
WS_ENV_DB_DATADIR=$TMP/residual-mysql
out=$(report) || true
has "$out" '检测到残留数据目录' '残留数据目录单独提示'
has "$out" '不要直接用低版本安装覆盖' '残留数据目录给出保护建议'

stub_env
WS_ENV_NGINX_PKG=yes WS_ENV_NGINX_SRC=no
out=$(report) || true
has "$out" '[FAIL]' '仓库版 nginx 仍按硬性冲突处理'
has "$out" '已有软件' '冲突项点名已有软件'

echo '== 7) 源码版 Nginx 识别：--sbin-path 落在 /usr/sbin 时不许误报未安装 =='
NGINX_BIN=$FAKE_BIN/nginx
NGINX_PREFIX=$TMP/prefix
NGINX_CONF=$TMP/nginx.conf
printf '#!/bin/sh\nexit 0\n' >"$NGINX_BIN"
chmod +x "$NGINX_BIN"
_ws_nginx_source_installed && bad '没有托管配置时不该判为源码版' || ok '无托管配置时不算源码版'
printf '# %s\n' "$MANAGED_MARKER" >"$NGINX_CONF"
_ws_nginx_source_installed && ok '二进制 + 托管标记即识别为源码版' \
    || bad 'NGINX_BIN 存在且有托管标记时应识别为源码版'
stub_env
WS_ENV_NGINX_SRC=yes WS_ENV_NGINX_VER=1.30.6
out=$(report) || true
has "$out" '本脚本源码版 1.30.6' '报告把源码版 Nginx 写清楚'
hasnt "$out" '[FAIL]' '源码版存在时不误判为「已有软件」冲突'

echo '== 端口占用：自托管 Nginx 不算故障 =='
# 用户已装好本站 Nginx 后再跑一次（改配置 / 建站），80/443 必然被占用。
# 旧实现在这种情况下也报「端口已被占用」，听起来像故障，每次都要解释。
pf_src=$(cat "$ROOT/lib/preflight.sh")
has "$pf_src" '_ws_port_owner_is_self_nginx' '提供自托管占用者判定'
has "$pf_src" '由本脚本安装的 Nginx 占用（正常）' '自托管时显示为正常状态'
has "$pf_src" '已被其他程序占用' '其他程序占用时仍告警'

# 判定函数行为：exe 命中安装前缀 -> 自己人；apache -> 外人
if declare -F _ws_port_owner_is_self_nginx >/dev/null 2>&1; then
    NGINX_PREFIX=/usr/local/nginx
    ws_port_owner() { case $1 in 80) printf '11|/usr/local/nginx/sbin/nginx|nginx' ;; 443) printf '22|/usr/sbin/apache2|apache2' ;; esac; }
    if _ws_port_owner_is_self_nginx 80; then ok '自有前缀的 nginx 识别为自托管'; else bad '自有前缀的 nginx 未识别'; fi
    if _ws_port_owner_is_self_nginx 443; then bad 'apache 被误判为自托管'; else ok '其他程序不被误判'; fi
else
    ok '跳过行为断言（preflight 未加载本模块）'
fi

echo '== 已有凭据时密码说明不能说「自动生成」 =='
# 重跑时 db_target_password 会沿用凭据文件里的旧密码（幂等的关键），
# 清单若仍写「自动生成」，会让人误以为密码变了。
db_src=$(cat "$ROOT/lib/db.sh")
has "$db_src" '沿用已有 root 密码' '已有凭据时显示沿用'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
