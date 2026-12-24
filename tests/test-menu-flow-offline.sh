#!/usr/bin/env bash
# 离线回归：交互向导的阶段 2 菜单与快速部署（不联网、不需要 root）
#
# 锁死 2026-11 优化后的几条交互契约：
#   1) 阶段 2 什么都没选时，回车默认「套用推荐预设」，而不是生成空清单；
#   2) f 预设恢复默认组件，但保留站点 / 证书选择；
#   3) 数据库类型改变时清掉旧版本号（mysql 8.4 不能被当成 MariaDB 版本）；
#   4) u 撤销恢复到修改前的完整状态（不是无条件删组件）；
#   5) 快速部署只问网络 / 域名 / HTTPS，直接得到默认组件组合；
#   6) 站点根目录提示里的默认值必须是 ${WEB_ROOT_BASE}/<域名>。
#
# 用法：bash tests/test-menu-flow-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-menu.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# --- 最小运行环境（向导只依赖这些） ---------------------------------------
declare -A OPT=()
opt()  { printf '%s' "${OPT[$1]-${2-}}"; }
flag() { [[ -n ${OPT[$1]-} ]]; }
list_contains() {
    local IFS=$' \t\n' list=${1//,/ } item=$2 x
    for x in $list; do [[ $x == "$item" ]] && return 0; done
    return 1
}

log_info()  { printf '[ OK ] %s\n' "$*" >&2; }
log_warn()  { printf '[WARN] %s\n' "$*" >&2; }
log_error() { printf '[FAIL] %s\n' "$*" >&2; }
log_step()  { :; }
log_debug() { :; }
state_get() { printf ''; }
state_set() { :; }

DEFAULT_COMPONENTS='nginx,php,mariadb'
DEFAULT_DOMAIN=''
DEFAULT_WEB_ROOT=''
WEB_ROOT_BASE=/data/wwwroot
LOG_DIR=/var/log/oneghost
BACKUP_ROOT=/var/backups/oneghost
STATE_DIR=/var/lib/oneghost
MIRROR_PROFILE=off
OG_MIRROR_CLI=''
ACME_EMAIL=''
ACME_ISSUE_MODE=webroot
NGINX_PREFIX=/usr/local/nginx
NGINX_CONF=/usr/local/nginx/conf/nginx.conf
SSL_DIR=/etc/nginx/ssl
RUN_USER=www
RUN_GROUP=www
ASSUME_YES=0

# shellcheck disable=SC1091
. "$ROOT/lib/wizard.sh"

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
reset_menu() {
    MENU_COMPS=(); MENU_AUTO=(); MENU_LAST_KEY=''
    MENU_SNAP_VALID=0; MENU_SNAP_LABEL=''
    OPT=()
    OG_MIRROR_CLI=''; MIRROR_PROFILE=off
}

echo '== 1) 阶段 2 默认动作 =='
reset_menu
[[ $(catalog_default_action) == f ]] && ok '空清单回车 = 推荐预设' || bad '空清单回车没有落到 f'
MENU_COMPS=(nginx)
[[ $(catalog_default_action) == d ]] && ok '已选组件回车 = 完成' || bad '已选组件时默认不是 d'
reset_menu
OPT[need_vhost]=1
[[ $(catalog_default_action) == d ]] && ok '只建站（无组件）回车 = 完成，不被预设覆盖' \
    || bad '建站场景被默认预设覆盖'

echo '== 2) f 推荐预设 =='
reset_menu
OPT[domain]=site.example.com
OPT[need_vhost]=1
OPT[no_php]=1
menu_apply_preset >/dev/null 2>&1
[[ ${MENU_COMPS[*]-} == 'nginx php mariadb' ]] && ok '组件恢复为默认组合' \
    || bad "组件为 ${MENU_COMPS[*]-}"
[[ $(opt db) == mariadb ]] && ok '数据库设为默认类型' || bad "db=$(opt db)"
[[ $(opt domain) == site.example.com && $(flag need_vhost && echo y) == y ]] \
    && ok '站点选择保持不变' || bad '预设把站点选择清掉了'
OPT=()
MENU_COMPS=()
OPT[db]=mysql
OPT[db_version]=8.4
menu_apply_preset >/dev/null 2>&1
[[ -z ${OPT[db_version]-} ]] && ok '数据库类型改变时清掉旧版本号' \
    || bad "旧版本号残留：${OPT[db_version]-}"
reset_menu
OPT[db]=mariadb
OPT[db_version]=11.8
menu_apply_preset >/dev/null 2>&1
[[ ${OPT[db_version]-} == 11.8 ]] && ok '同类型保留用户选的版本' \
    || bad "版本被误清：${OPT[db_version]-}"

echo '== 3) u 撤销恢复完整状态 =='
reset_menu
MENU_COMPS=(nginx php mariadb)
MENU_AUTO=('php（PHP 站点需要 PHP-FPM）')
OPT[domain]=a.example.com
OPT[nginx_version]=1.30.6
OPT[db]=mariadb
menu_snapshot '一次修改'
menu_remove php
OPT[db]=mysql
unset 'OPT[domain]'
OPT[hsts]=1
menu_restore_snapshot
[[ ${MENU_COMPS[*]-} == 'nginx php mariadb' ]] && ok '组件恢复' || bad "组件为 ${MENU_COMPS[*]-}"
[[ ${MENU_AUTO[*]-} == 'php（PHP 站点需要 PHP-FPM）' ]] && ok '自动补齐标注恢复' \
    || bad '自动补齐标注丢失'
[[ $(opt db) == mariadb && $(opt domain) == a.example.com ]] && ok 'OPT 键值恢复' \
    || bad 'OPT 未恢复'
[[ -z ${OPT[hsts]-} ]] && ok '撤销后不残留新增键' || bad '残留了 OPT[hsts]'
[[ $(opt nginx_version) == 1.30.6 ]] && ok '未涉及的键保持不变' || bad 'nginx_version 丢失'
menu_restore_snapshot && bad '快照应只能撤销一次' || ok '快照用后失效'

echo '== 4) 快速部署 =='
reset_menu
printf '2\n\n' > "$TMP/in1"
quick_deploy <"$TMP/in1" >"$TMP/out1" 2>&1
out=$(cat "$TMP/out1")
out=$(cat "$TMP/out1")
has "$out" '[ OK ]' '快速部署可走完（仅装组件）'
[[ ${MENU_COMPS[*]-} == 'nginx php mariadb' ]] && ok '默认组件已选中' \
    || bad "组件为 ${MENU_COMPS[*]-}"
[[ -z $(opt domain) ]] && ok '域名留空不建站' || bad "意外设置域名 $(opt domain)"
[[ $MIRROR_PROFILE == off ]] && ok '选 2 = 国际直连' || bad "MIRROR_PROFILE=$MIRROR_PROFILE"

reset_menu
# 域名之后新增了「裸域 301 到 www」询问（默认 no）：
# 输入序列要多给一个答案，否则后面的 HTTPS 答案会被它吃掉
printf '2\nexample.com\nn\nn\n' > "$TMP/in2"
quick_deploy <"$TMP/in2" >"$TMP/out2" 2>&1
out=$(cat "$TMP/out2")
[[ $(opt domain) == example.com ]] && ok '域名写入 OPT' || bad '域名未写入'
[[ $(flag need_vhost && echo y) == y ]] && ok '自动创建 PHP 站点' || bad '未创建站点'
[[ -z ${OPT[https]-} ]] && ok 'HTTPS 选否时不启用' || bad '意外启用了 HTTPS'
has "$out" '/data/wwwroot/example.com' '摘要里给出站点根目录'

reset_menu
printf '1\nexample.com\nn\ny\nali@example.com\n' > "$TMP/in3"
quick_deploy <"$TMP/in3" >"$TMP/out3" 2>&1
[[ ${OPT[https]-} == 1 ]] && ok 'HTTPS 选是时启用' || bad 'HTTPS 未启用'
[[ ${OPT[issue_mode]-} == webroot ]] && ok '默认 webroot 验证' || bad "issue_mode=${OPT[issue_mode]-}"
[[ ${OPT[email]-} == ali@example.com ]] && ok '邮箱写入 OPT' || bad '邮箱未写入'
[[ $MIRROR_PROFILE == cn ]] && ok '选 1 = 国内镜像' || bad "MIRROR_PROFILE=$MIRROR_PROFILE"

echo '== 5) 站点根目录默认值 =='
reset_menu
ASK_LOG=$TMP/ask.log
ASK_QUEUE=$TMP/ask.queue
: > "$ASK_LOG"
printf '1\n1\nexample.com\n' > "$ASK_QUEUE"
# 管道/无 tty 时 bash 不会打印 read -p 的提示，直接断言 stderr 看不到默认值。
# 这里替换 ask，记录它收到的 prompt 与默认值，并按键序返回输入。
ask() {
    printf '%s|%s\n' "$1" "$2" >> "$ASK_LOG"
    local v=''
    if [[ -s $ASK_QUEUE ]]; then
        v=$(sed -n '1p' "$ASK_QUEUE"); sed -i '1d' "$ASK_QUEUE"
    fi
    printf '%s' "${v:-$2}"
}
configure_site >/dev/null 2>&1
has "$(cat "$ASK_LOG")" \
    '站点根目录（直接回车用默认）|/data/wwwroot/example.com' \
    '根目录提示默认值包含域名'
[[ -z ${OPT[web_root]-} ]] && ok '回车不写死 web_root（由域名推导）' \
    || bad "web_root=${OPT[web_root]-}"

echo '== 5b) 伪静态数字选项 1-5 映射 =='
# 数字和英文名都要能用；曾经用户在 [wordpress] 提示下选 2/3/4 不确定是否生效。
# 这里按数字逐个走真实 configure_site，断言落进 OPT[rewrite] 的值。
for _pair in '1 wordpress' '2 thinkphp' '3 laravel' '4 other' '5 none'; do
    _n=${_pair%% *}; _want=${_pair#* }
    reset_menu
    ASK_QUEUE=$TMP/ask.queue
    printf '1\n%s\n192.168.6.62\n\n' "$_n" > "$ASK_QUEUE"
    configure_site >/dev/null 2>&1
    [[ ${OPT[rewrite]-} == "$_want" ]]         && ok "数字 $_n = $_want"         || bad "数字 $_n 映射错误（实际：${OPT[rewrite]-未设置}）"
done
# Laravel 与 WordPress 使用同一 try_files 规则，但状态和文件名必须不同。
reset_menu
ASK_QUEUE=$TMP/ask.queue
printf '1\n3\n192.168.6.62\n\n' > "$ASK_QUEUE"
configure_site >/dev/null 2>&1
[[ ${OPT[rewrite]-} == laravel ]] && ok '选 3 时状态记录为 laravel（不是 wordpress）'     || bad "选 3 后状态仍是 ${OPT[rewrite]-未设置}"

echo '== 6) 版本号只取 major.minor =='
out=$(bash -c '
    . "$1/lib/common.sh"
    for v in 8.4.14 12.3 11.8.9.1 ""; do version_branch "$v"; printf "|"; done
' _ "$ROOT" 2>/dev/null)
[[ $out == '8.4|12.3|11.8||' ]] && ok '补丁号被截断，分支号原样保留' || bad "实际输出：$out"
dbg=$(bash -c '. "$1/lib/common.sh"; LOG_LEVEL=DEBUG; version_branch 12.3.3' _ "$ROOT" 2>&1)
has "$dbg" '版本号只取分支：12.3.3 → 12.3' 'DEBUG 下记录一次截断'
grep -qF 'OPT[php_version]=$(version_branch' "$ROOT/oneghost" \
    && ok '--php-version 入口截断' || bad '--php-version 未走 version_branch'
grep -qF 'OG_PLAN_DBVER=$(version_branch' "$ROOT/oneghost" \
    && ok '数据库版本默认值兜底截断' || bad '数据库默认值未兜底'
grep -qF -- '--nginx-version)  OPT[nginx_version]=${2:-}' "$ROOT/oneghost" \
    && ok 'Nginx 保留完整补丁号' || bad 'Nginx 版本被误截断'

echo '== 7) 版本号即时校验（不再拖到阶段 3 才报错） =='
NGINX_VERSION_DEFAULT=1.30.6
NGINX_VERSION_CHOICES='1.30.6 1.31.8'
PHP_VERSION_CHOICES='8.4 8.5 8.3 8.2'
ASK_QUEUE=$TMP/ver.queue
: > "$ASK_QUEUE"
printf '1.31\n1.30.6\n' > "$ASK_QUEUE"
ask() {
    local v=''
    if [[ -s $ASK_QUEUE ]]; then v=$(sed -n '1p' "$ASK_QUEUE"); sed -i '1d' "$ASK_QUEUE"; fi
    printf '%s' "${v:-$2}"
}
out=$(wizard_pick_version 'Nginx 版本' 1.30.6 "$NGINX_VERSION_CHOICES" Nginx 2>&1)
[[ $out == *1.30.6* ]] && ok '无效版本被拒后重问并接受合法版本' || bad "版本校验输出不符：$out"
[[ $out == *'不在允许清单'* ]] && ok '无效版本给出允许清单' || bad '缺少允许清单提示'
: > "$ASK_QUEUE"; printf '8.4.14\n' > "$ASK_QUEUE"
out=$(wizard_pick_version 'PHP 版本' 8.4 "$PHP_VERSION_CHOICES" PHP branch 2>&1)
[[ $out == *8.4* ]] && ok 'PHP 补丁号归一化后通过（8.4.14 → 8.4）' || bad "PHP 版本归一化失败：$out"
: > "$ASK_QUEUE"; printf 'x\nx\nx\n' > "$ASK_QUEUE"
out=$(wizard_pick_version 'Nginx 版本' 1.30.6 "$NGINX_VERSION_CHOICES" Nginx 2>&1)
[[ $out == *1.30.6* ]] && ok '连续 3 次无效后回落默认版本而不是中止' || bad "回落默认值失败：$out"

echo '== 8) 预设后目录里的数据库版本不再显示为空 =='
# draw_component_catalog 会引用这些配置变量（主入口里由 versions.conf 提供）
NGINX_VERSION_CHOICES='1.30.6 1.31.8'
PHP_VERSION_CHOICES='8.4 8.5 8.3 8.2'
PHP_CACHE_DEFAULT='opcache,apcu,redis'
PHP_EXT_DEFAULT='curl,gd,zip'
MARIADB_VERSION_CHOICES='12.3 11.8 11.4 10.11'; MARIADB_VERSION_DEFAULT='12.3'
MYSQL_VERSION_CHOICES='8.4 9.7'; MYSQL_VERSION_DEFAULT='8.4'
reset_menu
MENU_COMPS=(mariadb)
OPT[db]=mariadb
out=$(draw_component_catalog 2>&1)
[[ $out == *'已选版本 12.3'* ]] && ok 'MariaDB 预设后显示默认版本 12.3' || bad "MariaDB 版本显示为空：$(grep 'MariaDB LTS' <<<"$out")"
reset_menu
MENU_COMPS=(mysql)
OPT[db]=mysql
out=$(draw_component_catalog 2>&1)
[[ $out == *'已选版本 8.4'* ]] && ok 'MySQL 预设后显示默认版本 8.4' || bad "MySQL 版本显示为空：$(grep 'MySQL LTS' <<<"$out")"

echo '== 8b) 非 TTY 输入保留首尾空白（密码不被静默截断） =='
out=$(printf '  spaced secret  \n' | ASSUME_YES=0 ask_secret '密码: ' 2>/dev/null)
[[ $out == '  spaced secret  ' ]] && ok '管道输入的原样保留首尾空白' \
    || bad "管道输入被改写：'$out'"

echo '== 9) root 密码连续失败：自动改用随机密码而不是作废整个向导 =='
reset_menu
OPT[db_pw_mode]=manual
tries=0
menu_pick() { printf '2'; }
ask_secret() { printf 'badpass%d' "$tries"; }
db_password_policy_check() { return 1; }
db_prompt_password mysql >/dev/null 2>&1
rc=$?
[[ $rc -eq 0 ]] && ok '密码连续不符时向导继续（rc=0）' || bad "密码失败把向导终止了（rc=$rc）"
[[ ${OPT[db_pw_mode]-} == auto ]] && ok '自动切换为 auto 随机密码' || bad "模式未切换：${OPT[db_pw_mode]-}"
[[ -z ${OPT[db_root_password]-} ]] && ok '没有残留不可用的手动密码' || bad '残留了手动密码'
unset -f menu_pick ask_secret db_password_policy_check 2>/dev/null || true

echo '== 10) 主菜单动作路由（安装 / 卸载全部 / 升级 / 数据库跨大版本） =='
for pick in 1 2 3 4; do
    ACTION=menu
    OPT=()
    menu_pick() { printf '%s' "$pick"; }
    menu_choose_action >/dev/null 2>&1
    case $pick in
        1) [[ $ACTION == menu && -z ${OPT[components]-} ]] \
               && ok '选 1 保持安装向导（ACTION=menu，不预置组件）' \
               || bad "选 1 路由错误：ACTION=$ACTION components=${OPT[components]-}" ;;
        2) [[ $ACTION == uninstall && -z ${OPT[components]-} ]] \
               && ok '选 2 = 进入卸载组件二级菜单（不预置 all）' \
               || bad "选 2 路由错误：ACTION=$ACTION components=${OPT[components]-}" ;;
        3) [[ $ACTION == upgrade ]] \
               && ok '选 3 = 补丁升级' \
               || bad "选 3 路由错误：ACTION=$ACTION" ;;
        4) [[ $ACTION == db-upgrade ]] \
               && ok '选 4 = 数据库跨大版本升级' \
               || bad "选 4 路由错误：ACTION=$ACTION" ;;
    esac
done
unset -f menu_pick

printf '\n== 10b) 主菜单帮助选项 ==\n'
ACTION=menu; OPT=()
_pick_file=$TMP/menu-pick-seq; rm -f "$_pick_file"
menu_pick() {
    if [[ ! -e $_pick_file ]]; then
        : >"$_pick_file"
        printf '7'
    else
        printf '1'
    fi
}
usage_short() { printf 'HELP-SHOWN\n'; }
_help_out=$(menu_choose_action 2>&1)
case $_help_out in *HELP-SHOWN*) ok '选 7 显示帮助' ;; *) bad '选 7 没有显示帮助' ;; esac
[[ $ACTION == menu ]] && ok '帮助后回到主菜单' || bad "帮助后路由错误：ACTION=$ACTION"
unset -f menu_pick usage_short
menu_line=$(grep -n 'menu_choose_action$' "$ROOT/oneghost" | cut -d: -f1)
preflight_line=$(grep -n 'OG_PREFLIGHT_INTERACTIVE=1' "$ROOT/oneghost" | cut -d: -f1)
if [[ -n $menu_line && -n $preflight_line ]] && (( menu_line < preflight_line )); then
    ok '主菜单在阶段 0 体检之前执行（卸载不被安装向导体检挡住）'
else
    bad "主菜单应在体检之前（menu=$menu_line preflight=$preflight_line）"
fi
grep -qF '2 卸载组件' "$ROOT/oneghost" \
    && ok '帮助文本列出卸载组件' || bad '帮助文本未列出卸载组件'
grep -qF '3 升级已安装组件' "$ROOT/oneghost" \
    && ok '帮助文本列出升级' || bad '帮助文本未列出升级'
grep -qF '4 数据库跨大版本升级' "$ROOT/oneghost" \
    && ok '帮助文本列出数据库跨大版本升级' || bad '帮助文本未列出数据库跨大版本升级'

echo '== 11) 阶段 2 菜单分组与序号 =='
out=$( (
    runtime_ids() { printf 'node\njdk\nmaven\n'; }
    # Bash 4.4 在 $( ( ... ) ) 内解析单行 case 会误报 ;;，保持多行。
    component_label() {
        case $1 in
            node) printf 'Node.js' ;;
            jdk) printf 'JDK' ;;
            maven) printf 'Maven' ;;
        esac
    }
    runtime_arg_name() { printf '%s_version\n' "$1"; }
    component_default_version() { printf '24'; }
    component_choices() { printf '26 24 22'; }
    redis_present() { return 0; }
    reset_menu
    draw_component_catalog
) 2>&1 )
has "$out" '3) Composer' 'Composer 紧跟 PHP'
has "$out" '4) MariaDB' 'MariaDB 在数据库组首位'
has "$out" '5) MySQL' 'MySQL 与 MariaDB 相邻'
has "$out" '6) PostgreSQL' 'PostgreSQL 在数据库组内'
has "$out" 'x) 清除数据库选择' '解锁数据库改为 x'
has "$out" '7) Redis' 'Redis 在缓存组首位'
has "$out" '8) Memcached' 'Memcached 紧跟 Redis'
has "$out" '9) Node.js' 'Node.js 在运行时组首位'
has "$out" '10) JDK' 'JDK 紧跟 Node.js'
has "$out" '11) Maven' 'Maven 紧跟 JDK'
has "$out" '12) 站点 / 虚拟主机' '站点在组件之后'
has "$out" '13) HTTPS 证书' 'HTTPS 紧跟站点'
has "$out" '14) fail2ban' 'fail2ban 在安全组末尾'
case $out in *'15)'*) bad '仍存在旧序号 15' ;; *) ok '不再暴露旧序号 15' ;; esac
reset_menu
OPT[db]=mysql
out=$(draw_component_catalog 2>&1)
has "$out" '输入 x 清除数据库选择' '数据库锁定提示指向 x'
grep -qF "3) menu_snapshot 'Composer';" "$ROOT/lib/wizard.sh" \
    && ok '分发 3 = Composer' || bad '分发 3 不是 Composer'
grep -qF "x|unlock) menu_snapshot '数据库选择'" "$ROOT/lib/wizard.sh" \
    && ok '分发 x = 解锁数据库' || bad '分发 x 未接解锁'
grep -qF "menu_snapshot 'fail2ban'; configure_fail2ban" "$ROOT/lib/wizard.sh" \
    && ok '分发 14 = fail2ban' || bad '分发 14 不是 fail2ban'
grep -qF "fail2ban 已锁定" "$ROOT/lib/wizard.sh" \
    && ok '分发 14 在不可用时直接拒绝' || bad '分发 14 不可用时仍进入子菜单'
grep -qF '${FAIL2BAN_IGNOREIP:-127.0.0.1/8 ::1}' "$ROOT/lib/wizard.sh" \
    && ok 'fail2ban ignoreip 默认值展开正确' || bad 'fail2ban ignoreip 默认值仍写错'

echo '== 11b) arm64 上 MySQL 在清单里直接标为不可选 =='
# 之前的实现：用户选中 MySQL 才报错并退回清单，菜单看不出该改选哪个，
# 实测用户会反复输入同一个序号（连续 12 次）。现在清单渲染即判定。
wiz=$(cat "$ROOT/lib/wizard.sh")
has '清单渲染含 arm64 判定' "$wiz" 'db_mysql_apt_arch_blocked'
has '不可选时给出改选提示' "$wiz" '请选 4) MariaDB'
has '选中后有明确下一步引导' "$wiz" '按回车返回组件清单，然后输入 4 选 MariaDB'
has '明确说明不支持二进制安装' "$wiz" '不支持 arm64 二进制安装 MySQL'
# 判定函数本身存在且能区分架构
if grep -q '^db_mysql_apt_arch_blocked()' "$ROOT"/lib/*.sh; then
    ok 'db_mysql_apt_arch_blocked 已定义'
else
    bad 'db_mysql_apt_arch_blocked 未定义'
fi

echo '== 12) 安装成功退出 / 其它动作回到菜单 =='

echo '== 12) 安装成功退出 / 其它动作回到菜单 =='
menu_should_exit_after_action menu 0 && ok '安装成功（阶段 2 前）→ 退出主菜单' || bad '安装成功仍回到菜单'
menu_should_exit_after_action install 0 && ok '安装成功（向导已切到 install）→ 退出主菜单' || bad '交互式安装成功仍回到菜单'
menu_should_exit_after_action menu 1 && bad '安装失败不应退出菜单' || ok '安装失败 → 保留菜单'
menu_should_exit_after_action install 1 && bad '交互式安装失败不应退出菜单' || ok '交互式安装失败 → 保留菜单'
for act in upgrade uninstall db-upgrade self-update backup restore health; do
    menu_should_exit_after_action "$act" 0 && bad "$act 不应自动退出" || ok "$act 成功 → 保留菜单"
done
grep -qF 'menu_should_exit_after_action "$ACTION" "$_ws_menu_rc"' "$ROOT/oneghost" \
    && ok '主入口按动作类型判断是否退出' || bad '主入口未接退出判断'
grep -qF '安装完成，已退出主菜单' "$ROOT/oneghost" \
    && ok '安装成功给出退出提示' || bad '安装成功缺少退出提示'
exit_line=$(grep -n 'exec bash "$SCRIPT_DIR/oneghost"' "$ROOT/oneghost" | tail -n1 | cut -d: -f1)
exit_guard_line=$(grep -n '安装完成，已退出主菜单' "$ROOT/oneghost" | cut -d: -f1)
if [[ -n $exit_line && -n $exit_guard_line ]] && (( exit_guard_line < exit_line )); then
    ok '退出判断发生在菜单重入之前'
else
    bad "退出判断位置不对（guard=$exit_guard_line exec=$exit_line）"
fi

echo '== 主菜单序号必须连续递增 =='
# 菜单是给人按序号输入的：出现 1 2 3 4 6 5 这种顺序会让人以为漏了一项或按错。
# 上一版加「数据库降级」时就插在了 5 前面，渲染出 4 / 6 / 5 / 0。
_lib=$(cat "$ROOT/lib/wizard.sh")
_seq=$(printf '%s\n' "$_lib" | awk '/^menu_choose_action\(\)/,/menu_pick/' \
        | grep -oE "menu_item [0-9] '" | grep -oE '[0-9]' | tr '\n' ' ')
# 去掉末尾的 0（退出项）
_seq_main=$(printf '%s' "$_seq" | sed 's/0 $//')
if [[ ${_seq_main// /} == "1234567" ]]; then
    ok "主菜单序号连续：${_seq_main}"
else
    bad "主菜单序号异常：${_seq_main}（期望 1 2 3 4 5 6 7）"
fi

# 分发分支必须与序号对应（编号交换后若漏改 case，按 5 会走错动作）
_dispatch=$(printf '%s\n' "$_lib" | awk '/choice=\$\(menu_pick .请选择要执行的动作/,/esac/')
if printf '%s' "$_dispatch" | grep -A1 '^[[:space:]]*5)' | grep -q 'db-downgrade'; then
    ok '序号 5 → db-downgrade'
else
    bad '序号 5 未对应 db-downgrade'
fi
if printf '%s' "$_dispatch" | grep -A1 '^[[:space:]]*6)' | grep -q 'self-update'; then
    ok '序号 6 → self-update'
else
    bad '序号 6 未对应 self-update'
fi

# 帮助文本里的主菜单描述也要一致
_help=$(cat "$ROOT/oneghost")
has_h() { if [[ $2 == *"$3"* ]]; then ok "$1"; else bad "$1（未找到：$3）"; fi; }
has_h '帮助文本含降级序号' "$_help" '5 数据库跨大版本降级、6 更新 OneGhost 方案'
has_h '帮助文本含主菜单帮助项' "$_help" '7 查看帮助'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
