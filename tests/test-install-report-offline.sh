#!/usr/bin/env bash
# 离线回归：安装完成后的信息汇总（不联网、不需要 root、不碰真实 /etc）
#
# 锁死的行为：
#   1) 安装成功后一次说明「装了什么、版本、程序与配置路径、数据目录」；
#   2) 站点地址、Nginx 配置、HTTPS 证书与私钥路径、自动续期；
#   3) root 账号只在本终端显示一次密码，绝不写进日志文件；
#   4) 密码未生效时不打印一个不能用的密码，并给出重跑命令；
#   5) 数据库未安装 / 组件沿用本机已有 / 未创建站点时，不能给出误导性结论；
#   6) dry-run 仍走原摘要，不冒充「安装完成」。
#
# 用法：bash tests/test-install-report-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-report.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# --- 运行环境桩（汇总只依赖这些接口） ------------------------------------
declare -A OPT=()
opt()  { printf '%s' "${OPT[$1]-${2-}}"; }
flag() { [[ -n ${OPT[$1]-} ]]; }

php_fpm_present()  { [[ -n $1 && -d $TMP/php-fpm ]]; }
php_fpm_unit()     { printf 'php%s-fpm' "$1"; }
php_pool_dir()     { printf '/etc/php/%s/fpm/pool.d' "$1"; }
db_server_present(){ [[ -f $TMP/db-present ]]; }
db_installed_type(){ printf 'mariadb'; }
db_installed_version(){ [[ ${FAKE_NO_DB_VER:-0} == 1 ]] || printf '11.8'; }
db_detect_unit()   { printf 'mariadb'; }
db_config_dir()    { printf '/etc/mysql/mariadb.conf.d'; }
db_cred_file()     { printf '%s' "$TMP/cred"; }
db_cred_status()   { sed -n 's/^DB_ROOT_PASSWORD_STATUS=//p' "$1" 2>/dev/null | head -n1; }
db_cred_password() { sed -n 's/^DB_ROOT_PASSWORD=//p' "$1" 2>/dev/null | head -n1; }
vhost_file_domain(){ printf '%s' "$1"; }
vhost_conf_path()  { printf '%s/%s.conf' "$NGINX_VHOST_DIR" "$1"; }

mkdir -p "$TMP/bin"
cat >"$TMP/bin/nginx" <<'EOS'
#!/usr/bin/env bash
printf 'nginx version: nginx/1.30.6\n' >&2
EOS
# 模拟「本机已有 PHP 8.3」：未计划装 PHP 时汇总应报真实版本，而不是默认 8.4
cat >"$TMP/bin/php" <<'EOS'
#!/usr/bin/env bash
if [[ ${1:-} == -r ]]; then printf '8.3'; else printf 'PHP 8.3.10 (cli)\n'; fi
EOS
chmod +x "$TMP/bin/nginx" "$TMP/bin/php"
PATH=$TMP/bin:$PATH

setup() {
    OPT=(); OPT[domain]=example.com
    OG_PLAN_COMPS='nginx php mariadb'
    OG_PLAN_NGVER=1.30.6
    OG_PLAN_PHPVER=8.4
    OG_PLAN_DBTYPE=mariadb
    OG_PLAN_DBVER=11.8
    DB_INSTALLED_VERSION=11.8
    DB_ADOPTED=0; FAKE_NO_DB_VER=0
    NGINX_BIN=$TMP/bin/nginx
    NGINX_CONF=$TMP/etc/nginx/nginx.conf
    NGINX_VHOST_DIR=$TMP/etc/nginx/conf.d
    NGINX_SNIPPET_DIR=$TMP/etc/nginx/snippets
    NGINX_LOG_DIR=$TMP/log/nginx
    WEB_ROOT_BASE=$TMP/data/wwwroot
    LOG_DIR=$TMP/log
    BACKUP_ROOT=$TMP/backup
    STATE_DIR=$TMP/state
    PHP_ETC=$TMP/php-etc
    mkdir -p "$PHP_ETC"
    SSL_DIR=$TMP/ssl
    OG_LOG=$TMP/oneghost.log
    OG_BACKUP_DIR=$TMP/backup/run-1
    SCRIPT_DIR=$TMP/script
    RUN_USER=www
    RUN_GROUP=www
    DB_BIND_ADDRESS=127.0.0.1
    OS_FAMILY=debian
    PHP_CACHE_DEFAULT='opcache,apcu,redis'
    PHP_EXT_DEFAULT='curl,gd,zip'
    RENEW_CHECK_TIME='*-*-* 03:17:00'
    : > "$OG_LOG"
    : > "$TMP/db-present"
    mkdir -p "$TMP/php-fpm"
    rm -f "$TMP/cred"
    # 状态标记 = 本脚本装过；没有标记的组件只是本机原有
    mkdir -p "$STATE_DIR/state"
    printf 'x\n' > "$STATE_DIR/state/nginx-1.30.6"
    printf 'x\n' > "$STATE_DIR/state/php-8.4"
    printf 'x\n' > "$STATE_DIR/state/db-mariadb-11.8"
}

write_cred_ok() {
    cat > "$TMP/cred" <<'EOS'
DB_ROOT_USER=root
DB_ROOT_HOST=localhost
DB_ROOT_PASSWORD=Secret!Pass9
DB_ROOT_PASSWORD_STATUS=ok（已用新密码回读验证可登录）
EOS
    chmod 600 "$TMP/cred"
}

run_report() {
    ws_install_report >"$TMP/stdout" 2>"$TMP/stderr"
}
has()   { if grep -qF -- "$2" "$TMP/stderr"; then ok "$1"; else bad "$1（输出里没有：$2）"; fi; }
hasnt() { if grep -qF -- "$2" "$TMP/stderr"; then bad "$1（不该出现：$2）"; else ok "$1"; fi; }

echo '== 1) 完整安装：组件、路径、账号、站点、收尾 =='
setup
write_cred_ok
mkdir -p "$OG_BACKUP_DIR" && : > "$OG_BACKUP_DIR/MANIFEST.txt"
run_report
has '输出安装完成标题' '========== 安装完成 =========='
has 'Nginx 版本来自真实二进制' 'Nginx    1.30.6（本次已就绪）'
has 'Nginx 程序路径' "$NGINX_BIN"
has 'Nginx 主配置路径' "$NGINX_CONF"
has 'Nginx 站点配置与片段目录' "$NGINX_VHOST_DIR"
has 'PHP 版本' 'PHP      8.4（本次已就绪）'
has 'PHP 主配置路径' '/etc/php/8.4/fpm/php.ini'
has 'PHP-FPM 服务名' 'php8.4-fpm'
has 'PHP pool 目录' '/etc/php/8.4/fpm/pool.d'
has 'PHP 缓存与扩展' '缓存 opcache,apcu,redis'
has '数据库类型与版本' 'MariaDB 11.8（本次已就绪）'
has '数据库调优配置' '/etc/mysql/mariadb.conf.d/99-oneghost.cnf'
has '数据库服务单元' '服务 mariadb'
has '数据库监听地址' '127.0.0.1:3306'
has '站点地址与根目录' "http://example.com → $TMP/data/wwwroot/example.com"
has '站点 Nginx 配置路径' "$NGINX_VHOST_DIR/example.com.conf"
has 'root 账号' '账号 root@localhost'
has 'root 密码显示在终端' '密码 Secret!Pass9'
has '凭据文件路径与权限' "$TMP/cred（600，仅 root 可读）"
has '本次日志路径' "本次日志 $OG_LOG"
has '备份清单' "$OG_BACKUP_DIR/MANIFEST.txt"
has '重置密码命令' 'oneghost db-passwd'
has '下一步提示' 'DNS 已指向本机'
if [[ ! -s $OG_LOG ]]; then ok '汇总不写日志（密码无泄漏路径）'; else bad "日志被写入：$(cat "$OG_LOG")"; fi
if [[ ! -s $TMP/stdout ]]; then ok '汇总只走 stderr，不污染 stdout'; else bad 'stdout 出现内容'; fi

echo '== 2) HTTPS：证书、私钥、续期 =='
setup
write_cred_ok
OPT[https]=1
mkdir -p "$SSL_DIR/example.com"
printf 'cert\n' >"$SSL_DIR/example.com/fullchain.pem"
printf 'key\n'  >"$SSL_DIR/example.com/privkey.pem"
run_report
has '站点地址切换为 https' 'https://example.com'
has '证书路径' "$SSL_DIR/example.com/fullchain.pem"
has '私钥路径与权限' "$SSL_DIR/example.com/privkey.pem（600）"
has '自动续期说明' 'oneghost-renew'
has '手动续期命令' 'oneghost renew'

echo '== 3) 密码未生效：不打印不可用密码，给出重跑命令 =='
setup
cat > "$TMP/cred" <<'EOS'
DB_ROOT_PASSWORD=NotWorking!9
DB_ROOT_PASSWORD_STATUS=未生效（自动改密全部失败，见安装日志末尾的手工修复步骤）
EOS
chmod 600 "$TMP/cred"
run_report
has '明确提示未生效' 'root 密码未生效'
hasnt '不把失败的新密码当结果展示' 'NotWorking!9'
has '给出重跑命令' 'oneghost install --with mariadb'

echo '== 3b) 沿用既有实例：不误报自动改密失败，也不用目标版本冒充现状 =='
setup
DB_ADOPTED=1
DB_INSTALLED_VERSION=''
FAKE_NO_DB_VER=1
OG_PLAN_DBVER=10.11
cat > "$TMP/cred" <<'EOS'
DB_ROOT_PASSWORD=OldNotWorking!9
DB_ROOT_PASSWORD_STATUS=未生效（旧记录）
EOS
chmod 600 "$TMP/cred"
run_report
has '沿用实例说明密码未改动' '本脚本未管理 root 密码（沿用既有实例，本次未改动）'
hasnt '不误报自动改密失败' '自动改密失败'
hasnt '不提示重跑 install 改密' 'oneghost install --with mariadb'
hasnt '不拿目标版本冒充实际版本' 'MariaDB 10.11'

echo '== 4) 数据库未安装：不能出现 root 账号与重置命令 =='
setup
rm -f "$TMP/db-present"
OG_PLAN_COMPS='nginx php'
OG_PLAN_DBTYPE=none
run_report
has '数据库标记为未安装' '数据库   未安装'
hasnt '不展示 root 账号' 'root@localhost'
hasnt '不给重置密码命令' 'db-passwd'

echo '== 5) 组件沿用本机已有：不冒充本次安装 =='
setup
rm -f "$STATE_DIR"/state/*
OG_PLAN_COMPS=''
OG_PLAN_DBTYPE=''
OG_PLAN_DBVER=''
run_report
if [[ $(grep -c '沿用本机已有' "$TMP/stderr") -ge 3 ]]; then
    ok 'Nginx / PHP / 数据库标注沿用已有'
else
    bad '未标注沿用已有'
fi
has '沿用已有 PHP 时版本取实际值而非默认值' 'PHP      8.3（沿用本机已有）'
hasnt '未安装 PHP 时不展示缓存清单' '缓存 opcache'

echo '== 5b) 既有数据库非本脚本安装：不改密码，也不冒充本次安装 =='
setup
rm -f "$STATE_DIR/state/db-mariadb-11.8" "$TMP/cred"
run_report
has '数据库标注沿用已有且未改动' 'MariaDB 11.8（沿用本机已有、未改动）'
has '说明 root 密码未由本脚本管理' '本脚本未管理 root 密码'
hasnt '不展示不能确认的密码' '密码 Secret'

echo '== 6) 未创建站点：给出创建命令而不是空站点块 =='
setup
write_cred_ok
unset 'OPT[domain]'
run_report
has '明确说明未创建站点' '本次未创建站点'
has '给出 vhost 创建命令' 'oneghost vhost --domain example.com'

echo '== 7) 入口接线：安装成功走完整汇总，dry-run 仍走原摘要 =='
# 用变量接收 awk 输出再判断，不走 grep -q 管道：
# do_install 有上百行，超过管道缓冲，grep -q 命中即退出会让 awk 收到 SIGPIPE，
# pipefail 下整条管道判失败 —— 明明包含却报「未包含」。
_DI=$(awk '/^do_install\(\)/,/^}/' "$ROOT/oneghost")
if [[ $_DI == *'ws_install_report'* ]]; then
    ok 'do_install 调用完整汇总'
else
    bad 'do_install 未调用 ws_install_report'
fi
if [[ $_DI == *'ws_summary'* ]]; then
    ok 'dry-run 分支保留 ws_summary'
else
    bad 'dry-run 分支丢了 ws_summary'
fi
if grep -q '^ws_install_report()' "$ROOT/lib/common.sh"; then
    ok '汇总函数定义在公共库中'
else
    bad '未找到 ws_install_report 定义'
fi

printf '\n---- 结果：通过 %d / 失败 %d ----\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
