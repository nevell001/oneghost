#!/usr/bin/env bash
# 离线回归：卸载命令从入口到计划渲染全流程不得因「未初始化的全局变量」崩掉
#
# 线上事故（2026-11-10，CentOS/Anolis 8.10，手工装在一台干净机器上）：
#   $ sudo bash oneghost uninstall --with all --purge-sites --purge-data
#   [ OK ] 日志：/var/log/oneghost/oneghost-20261110.log   备份：/var/backups/oneghost/run-...
#   [ >> ] OneGhost 启动（PID 100154，代码版本 760ed6b，配置 .../config/versions.conf）
#   /home/nevell/oneghost/lib/common.sh: line 371: PKG_MGR: unbound variable
#
# 根因：PKG_MGR / OS_* 只在 detect_os() 里赋值，而 install / vhost / https 这些动作
# 都会经 check_prerequisites → detect_os 走一遍；uninstall（还有 status、backup）
# 直接进自己的流程，第一次调用 pkg_installed 就撞上 set -u。
# 老测试把 pkg_installed 整体打了个桩，正好把这条真实路径盖住了。
#
# 这里锁死四件事：
#   1) 没探测过系统时，pkg_installed / pkg_available / pkg_candidates 一律自愈（ensure_os）；
#   2) 探测不到包管理器时降级为「当作没装」，绝不 terminate；
#   3) 用户那条命令的规划阶段 + dry-run 全流程都能跑完，且不出现 unbound variable；
#   4) 入口脚本在任何动作之前统一补齐探测（静态护栏）。
#
# 用法：bash tests/test-uninstall-cli-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# 真实公共库 / 卸载库：pkg_installed、ensure_os、state_*、list_contains 都用真的，
# 只有必须 root 或读真实系统的函数才打桩。
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/uninstall.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-un-cli.XXXXXX")
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

OG_LOG=$TMP/ws.log; : >"$OG_LOG"
OG_BACKUP_DIR=$TMP/backup; mkdir -p "$OG_BACKUP_DIR"
LOG_LEVEL=INFO
DRY_RUN=0
FORCE=0
ASSUME_YES=0
OG_PRECHECK_DONE=1

# 全部可配置路径指向临时树，绝不碰真实系统
UN_UNIT_DIR=$TMP/systemd
UN_CRON_DIR=$TMP/cron
NGINX_PREFIX=$TMP/opt/nginx
NGINX_CONF=$TMP/etc/nginx/nginx.conf
NGINX_VHOST_DIR=$TMP/etc/nginx/conf.d
NGINX_SNIPPET_DIR=$TMP/etc/nginx/snippets
NGINX_LOG_DIR=$TMP/var/log/nginx
NGINX_BIN=$NGINX_PREFIX/sbin/nginx
WEB_ROOT_BASE=$TMP/data/wwwroot
ACME_WEBROOT=$TMP/data/wwwroot/_acme
SSL_DIR=$TMP/ssl
ACME_HOME=$TMP/acme
STATE_DIR=$TMP/state
LOG_DIR=$TMP/var/log/oneghost
BACKUP_ROOT=$TMP/var/backups/oneghost
SRC_CACHE_DIR=$TMP/src
mkdir -p "$UN_UNIT_DIR" "$UN_CRON_DIR" "$NGINX_PREFIX/sbin" "$NGINX_VHOST_DIR" \
         "$NGINX_SNIPPET_DIR" "$SSL_DIR" "$ACME_HOME" "$STATE_DIR/state" \
         "$WEB_ROOT_BASE" "$LOG_DIR" "$BACKUP_ROOT" "$(dirname "$NGINX_CONF")"
: >"$NGINX_BIN"
MANAGED_MARKER='Managed by oneghost'

declare -A OPT=()
opt()  { printf '%s' "${OPT[$1]-${2-}}"; }
flag() { [[ -n ${OPT[$1]-} ]]; }

# --- 只读系统的桩（不改真实系统） -------------------------------------------
db_installed()   { ((${FAKE_DB:-0})); }
db_detect_unit() { printf 'mariadb'; }
db_cred_file()   { printf '%s' "$TMP/cred"; }
php_fpm_list()   { :; }
php_fpm_unit()   { printf 'php%s-fpm' "$1"; }
php_conf_dir()   { printf '%s' "$TMP/etc/php/$1/fpm/conf.d"; }
php_pool_dir()   { printf '%s' "$TMP/etc/php/$1/fpm/pool.d"; }
vhost_conf_path()   { printf '%s/%s.conf' "$NGINX_VHOST_DIR" "$1"; }
vhost_file_domain() { printf '%s' "${1//\*/wildcard}"; }
nginx_version_installed() { printf '1.27.0'; }

printf '\n== 1) 未探测系统时，包相关函数必须自愈，不能 unbound ==\n'

SAVED_PATH=$PATH
STUB=$TMP/stub-nopkg; mkdir -p "$STUB"

# 1.1 完全没有包管理器
unset PKG_MGR OS_FAMILY 2>/dev/null || true
PKG_MGR=''; OS_FAMILY=''
PATH=$STUB
ERR=$( { pkg_installed nginx; } 2>&1 >/dev/null )
rc=$?
PATH=$SAVED_PATH
[[ $ERR != *'unbound variable'* ]] && ok '没有包管理器时 pkg_installed 不崩' \
    || bad "出现 unbound：$ERR"
(( rc != 0 )) && ok '识别不出包管理器时按「未安装」处理（返回非 0）' \
    || bad "应返回非 0（实际 $rc）"
[[ -z ${PKG_MGR:-} ]] && ok 'PKG_MGR 保持空字符串而不是未定义' || bad "PKG_MGR='$PKG_MGR'"

# 1.2 有 apt-get
STUB_APT=$TMP/stub-apt; mkdir -p "$STUB_APT"
printf '#!/bin/sh\nexit 0\n' >"$STUB_APT/apt-get"; chmod +x "$STUB_APT/apt-get"
PKG_MGR=''; OS_FAMILY=''
PATH=$STUB_APT
ensure_os
PATH=$SAVED_PATH
[[ $PKG_MGR == apt ]] && ok 'ensure_os 认出台式：PKG_MGR=apt' || bad "PKG_MGR='$PKG_MGR'"
[[ $OS_FAMILY == debian ]] && ok 'OS_FAMILY 同步为 debian' || bad "OS_FAMILY='$OS_FAMILY'"

# 1.3 只有 dnf（且没有 apt-get）
STUB_DNF=$TMP/stub-dnf; mkdir -p "$STUB_DNF"
printf '#!/bin/sh\nexit 0\n' >"$STUB_DNF/dnf"; chmod +x "$STUB_DNF/dnf"
PKG_MGR=''; OS_FAMILY=''
PATH=$STUB_DNF
ensure_os
PATH=$SAVED_PATH
[[ $PKG_MGR == dnf ]] && ok 'ensure_os 认出 RHEL 系：PKG_MGR=dnf' || bad "PKG_MGR='$PKG_MGR'"
[[ $OS_FAMILY == rhel ]] && ok 'OS_FAMILY 同步为 rhel' || bad "OS_FAMILY='$OS_FAMILY'"

# 1.4 幂等：已经探测过就不该被覆盖
PKG_MGR=apt; OS_FAMILY=debian
PATH=$STUB_DNF
ensure_os
PATH=$SAVED_PATH
[[ $PKG_MGR == apt ]] && ok 'ensure_os 幂等（不覆盖已有结果）' || bad "被改成 '$PKG_MGR'"

# 1.5 detect_os 之外的其余包函数也要自愈
PKG_MGR=''; OS_FAMILY=''
PATH=$STUB
ERR=$( { pkg_available nginx; pkg_candidates cron >/dev/null; _ws_dep_spec >/dev/null; } 2>&1 >/dev/null )
PATH=$SAVED_PATH
[[ $ERR != *'unbound variable'* ]] && ok 'pkg_available / pkg_candidates / _ws_dep_spec 均自愈' \
    || bad "出现 unbound：$ERR"

printf '\n== 2) 复现用户那条命令：PKG_MGR 从未设置，直接进规划阶段 ==\n'

# 造一点「脚本装过」的现场：托管主配置 + 一个站点 + 一份证书状态
printf '%s\n' "# $MANAGED_MARKER" 'worker_processes 1;' >"$NGINX_CONF"
printf '%s\n' "# $MANAGED_MARKER" 'server {}' >"$NGINX_VHOST_DIR/example.com.conf"
mkdir -p "$WEB_ROOT_BASE/example.com" "$SSL_DIR/example.com"
printf '%s\n' "$WEB_ROOT_BASE/example.com" >"$STATE_DIR/state/vhost-example.com-root"
printf '%s\n' "$SSL_DIR/example.com" >"$STATE_DIR/state/cert-example.com"
printf '%s\n' 'mariadb-11.8' >"$STATE_DIR/state/db-mariadb-11.8"
printf '# %s\nDB_ROOT_PASSWORD=xyz\n' "$MANAGED_MARKER" >"$TMP/cred"
printf '%s\n' "# $MANAGED_MARKER" '[Unit]' >"$UN_UNIT_DIR/nginx.service"
FAKE_DB=1

unset PKG_MGR OS_FAMILY 2>/dev/null || true
PKG_MGR=''; OS_FAMILY=''
OPT=([components]=all [purge_sites]=1 [purge_data]=1)
UN_SCOPES=(); UN_PURGE_SITES=0; UN_PURGE_DATA=0
UN_KEEP_PKGS=0; UN_PURGE_ACME=0; UN_PURGE_BACKUP=0
OUT=$TMP/plan.out
ERRF=$TMP/plan.err
# 注意：不要放进 ( ) 子 shell —— 计划结果在数组里，子 shell 里改了外面看不见
un_init_from_cli
un_validate
un_plan_build >"$OUT" 2>"$ERRF"
rc=$?
[[ $rc -eq 0 ]] && ok '规划阶段正常结束（退出码 0）' || bad "退出码 $rc"
! grep -q 'unbound variable' "$ERRF" && ok '规划阶段没有 unbound variable' \
    || bad "规划阶段报 unbound：$(grep 'unbound variable' "$ERRF" | head -n1)"
((${#UN_ITEMS[@]} > 0)) && ok "计划条目非空（${#UN_ITEMS[@]} 项）" || bad '计划为空'
list_contains "${UN_SCOPES[*]-}" all && bad 'all 没有被展开成具体范围' \
    || ok '--with all 展开成 nginx/php/db/site/https/oneghost'
has_item() { local kind=$1 it; for it in "${UN_ITEMS[@]-}"; do [[ ${it%%|*} == "$kind" ]] && return 0; done; return 1; }
has_item file && ok '计划里有要删的文件（托管配置）' || bad '计划里没有文件条目'
has_item unit && ok '计划里有要停的服务单元' || bad '计划里没有 unit 条目'
has_item wipedir && ok '--purge-data：数据目录进入「不可恢复」清单' || bad '缺 wipedir 条目'
printf '%s\n' "${UN_KEEP[@]-}" | grep -q 'oneghost_db_credentials\|cred' \
    && ok 'root 密码凭据登记为「保留」' || bad '凭据文件未登记保留'

printf '\n== 2.1) 命令行兼容：--all / --purge-all ==\n'

# 历史用法 `uninstall --all` 只设置 OPT[all]；不读取它就会退回交互向导，
# 线上表现为「有时候能卸载有时候不能」。
UN_SCOPES=(); OPT=([all]=1)
un_init_from_cli
list_contains "${UN_SCOPES[*]-}" all && ok 'uninstall --all 等价于 --with all' \
    || bad "uninstall --all 未生效（范围：${UN_SCOPES[*]-空}）"

UN_SCOPES=(); UN_PURGE_ALL=0; UN_PURGE_SITES=0; UN_PURGE_DATA=0
UN_PURGE_ACME=0; UN_PURGE_BACKUP=0
OPT=([purge_all]=1)
un_init_from_cli
if [[ $UN_PURGE_ALL == 1 && $UN_PURGE_SITES == 1 && $UN_PURGE_DATA == 1 \
      && $UN_PURGE_ACME == 1 && $UN_PURGE_BACKUP == 1 ]]; then
    ok '--purge-all 打开全部范围与删除开关'
else
    bad "--purge-all 开关不全（all=$UN_PURGE_ALL sites=$UN_PURGE_SITES data=$UN_PURGE_DATA acme=$UN_PURGE_ACME backup=$UN_PURGE_BACKUP）"
fi
list_contains "${UN_SCOPES[*]-}" all && ok '--purge-all 范围覆盖 all' || bad '--purge-all 范围不是 all'
UN_PURGE_ALL=0; UN_PURGE_SITES=0; UN_PURGE_DATA=0; UN_PURGE_ACME=0; UN_PURGE_BACKUP=0

printf '\n== 3) 全流程 dry-run：从 do_uninstall 走到汇总 ==\n'

DRY_RUN=1
ASSUME_YES=1
UN_SCOPES=(); UN_PURGE_SITES=0; UN_PURGE_DATA=0; UN_ITEMS=(); UN_KEEP=(); UN_FAILED=()
OPT=([components]=all)
PKG_MGR=''; OS_FAMILY=''
OUT=$TMP/run.out; ERRF=$TMP/run.err
do_uninstall >"$OUT" 2>"$ERRF"
rc=$?
[[ $rc -eq 0 ]] && ok 'do_uninstall 正常结束（退出码 0）' || bad "退出码 $rc"
! grep -q 'unbound variable' "$ERRF" && ok '全流程没有 unbound variable' \
    || bad "报 unbound：$(grep 'unbound variable' "$ERRF" | head -n1)"
grep -q '卸载清单\|卸载计划' "$ERRF" && ok '渲染出卸载清单' || bad '没有渲染清单'
grep -q '卸载结果' "$ERRF" && ok '走到收尾汇总' || bad '没有汇总'
grep -q '\[dry-run\]' "$ERRF" && ok 'dry-run 下所有破坏性动作被跳过' || bad '缺少 dry-run 提示'
[[ -f $NGINX_CONF ]] && ok 'dry-run 未删除真实文件' || bad '文件被删了（dry-run 失效）'
[[ -d $WEB_ROOT_BASE/example.com ]] && ok 'dry-run 未删除站点目录' || bad '站点目录被删了'
[[ ! -d $BACKUP_ROOT/uninstall-var_data ]] && ok 'dry-run 不产生备份包' || bad '意外产生备份包'

printf '\n== 3b) 有失败步骤时 do_uninstall 返回非 0 ==\n'
DRY_RUN=0
out=$( (
    un_init_from_cli() { UN_SCOPES=(nginx); UN_FAILED=(); }
    un_validate()      { :; }
    un_plan_build()    { UN_ITEMS=('file|scope|/tmp/ws-forced-failure|测试失败'); }
    un_phase()         { :; }
    un_note()          { :; }
    un_render_plan()   { :; }
    un_ask_confirm()   { :; }
    un_execute()       { UN_FAILED=('/tmp/ws-forced-failure'); }
    un_summary()       { :; }
    do_uninstall
) 2>&1 )
rc=$?
[[ $rc == 1 ]] && ok '失败清单非空时返回 1' || bad "失败清单非空时返回 $rc"
grep -qF 'exit "$_ws_menu_rc"' "$ROOT/oneghost" \
    && ok '主入口把动作退出码交给调用方' \
    || bad '主入口仍会吞掉动作退出码'

printf '\n== 3c) 执行层：打包权限 / 真删 / 确认矩阵 ==\n'
EXEC=$TMP/unexec
mkdir -p "$EXEC/archive-app" "$EXEC/backup"
printf 'secret\n' >"$EXEC/archive-app/key.pem"
OG_BACKUP_DIR=$EXEC/backup
DRY_RUN=0
tar_out=$(un_archive "$EXEC/archive-app"); rc=$?
[[ $rc == 0 && -f $tar_out ]] && ok 'un_archive 生成归档' || bad "un_archive 未生成归档（rc=$rc）"
[[ $(stat -c %a "$tar_out" 2>/dev/null) == 600 ]] && ok '归档权限为 600' \
    || bad "归档权限不是 600：$(stat -c %a "$tar_out" 2>/dev/null)"
tar tzf "$tar_out" 2>/dev/null | grep -q 'archive-app/key.pem' \
    && ok '归档包含目录内容' || bad '归档未包含目录内容'

mkdir -p "$EXEC/site"
printf 'index\n' >"$EXEC/site/index.html"
UN_FAILED=()
un_rm_dir "$EXEC/site" '测试站点' >/dev/null 2>&1
[[ ! -e $EXEC/site ]] && ok 'un_rm_dir 真正删除目录' || bad 'un_rm_dir 未删除目录'
ls "$EXEC/backup"/uninstall-*site* >/dev/null 2>&1 && ok '删除目录前已归档' || bad '删除目录前未归档'
UN_FAILED=()
un_rm_dir /tmp '测试：公共目录' >/dev/null 2>&1
[[ ${UN_FAILED[*]-} == *'/tmp'* ]] && ok 'un_rm_dir 拒绝公共目录并记失败' \
    || bad 'un_rm_dir 未拦截公共目录'

printf '\n== 3d) 备份失败时不得删除目录（证书/私钥保护） ==\n'
mkdir -p "$EXEC/archive-fail"
printf 'key\n' >"$EXEC/archive-fail/privkey.pem"
OG_BACKUP_DIR=$EXEC/backup
UN_FAILED=()
un_archive() { return 1; }
un_rm_dir "$EXEC/archive-fail" '测试：备份失败' >/dev/null 2>&1
[[ -d $EXEC/archive-fail ]] && ok '备份失败时保留目录' || bad '备份失败仍删除了目录'
[[ ${UN_FAILED[*]-} == *archive-fail* ]] && ok '备份失败记入失败清单' || bad '备份失败未记失败'
# 显式 --force 才允许无备份删除
FORCE=1
un_rm_dir "$EXEC/archive-fail" '测试：--force' >/dev/null 2>&1
[[ ! -e $EXEC/archive-fail ]] && ok '--force 允许无备份删除' || bad '--force 未删除'
FORCE=0
unset -f un_archive
printf '\n== 3f) nginx 失败时的还原助手 ==\n'
mkdir -p "$EXEC/rollback"
printf 'old\n' >"$EXEC/rollback/site.conf"
printf 'old\n' >"$EXEC/rollback/site.conf.bak"
UN_ROLLBACK_DST=("$EXEC/rollback/site.conf")
UN_ROLLBACK_BAK=("$EXEC/rollback/site.conf.bak")
UN_ROLLBACK_DIR_DST=(); UN_ROLLBACK_DIR_ARC=()
rm -f "$EXEC/rollback/site.conf"
_un_rollback_deleted_items >/dev/null 2>&1
[[ -f $EXEC/rollback/site.conf ]] && ok '按文件备份还原配置' || bad '未还原文件配置'
mkdir -p "$EXEC/rollback/cert"
printf 'key\n' >"$EXEC/rollback/cert/privkey.pem"
arc=$EXEC/rollback/cert.tar.gz
( cd "$EXEC/rollback" && tar czf "$arc" cert )
rm -rf "$EXEC/rollback/cert"
UN_ROLLBACK_DST=(); UN_ROLLBACK_BAK=()
UN_ROLLBACK_DIR_DST=("$EXEC/rollback/cert")
UN_ROLLBACK_DIR_ARC=("$arc")
_un_rollback_deleted_items >/dev/null 2>&1
[[ -f $EXEC/rollback/cert/privkey.pem ]] && ok '按归档还原证书目录' || bad '未还原证书目录'

printf '\n== 3g) 卸载范围二级菜单：a 全选 ==\n'
out=$( (
    un_phase() { :; }
    un_note() { :; }
    menu_item() { :; }
    menu_note() { :; }
    menu_sub() { :; }
    un_scope_state() { printf 'normal'; }
    un_runtime_menu_state() { printf 'normal'; }
    un_extra_summary() { printf '默认'; }
    menu_pick() { printf 'a'; }
    UN_SCOPES=()
    un_wizard_scopes
    printf '|%s' "${UN_SCOPES[*]}"
) 2>/dev/null )
[[ $out == *'|all'* ]] && ok '选 a 全选组件' || bad "选 a 未全选：$out"
out=$( (
    un_phase() { :; }
    un_note() { :; }
    menu_item() { :; }
    menu_note() { :; }
    menu_sub() { :; }
    un_scope_state() { printf 'normal'; }
    un_runtime_menu_state() { printf 'normal'; }
    un_extra_summary() { printf '默认'; }
    _p=$TMP/scope-pick; rm -f "$_p"
    menu_pick() {
        if [[ ! -e $_p ]]; then : >"$_p"; printf '1'; else printf 'd'; fi
    }
    UN_SCOPES=()
    un_wizard_scopes
    printf '|%s' "${UN_SCOPES[*]}"
) 2>/dev/null )
[[ $out == *'|nginx'* ]] && ok '选 1 后 d 只卸 Nginx' || bad "单选组件失败：$out"
out=$( (
    un_phase() { :; }
    un_note() { :; }
    menu_item() { :; }
    menu_note() { :; }
    menu_sub() { :; }
    un_scope_state() { printf 'normal'; }
    un_runtime_menu_state() { printf 'normal'; }
    un_extra_summary() { printf '默认'; }
    menu_pick() { printf 'b'; }
    UN_SCOPES=(nginx)
    UN_WIZARD_BACK=0
    un_wizard_scopes
    printf '|back=%s|scopes=%s' "$UN_WIZARD_BACK" "${UN_SCOPES[*]-}"
) 2>/dev/null )
[[ $out == *'|back=1|scopes='* ]] && ok '选 b 返回且清空已选范围' || bad "返回处理失败：$out"
out=$( (
    un_init_from_cli() { UN_SCOPES=(); }
    un_inventory() { :; }
    un_wizard_scopes() { UN_WIZARD_BACK=1; }
    un_validate() { printf 'VALIDATE-CALLED\n'; }
    un_plan_build() { printf 'PLAN-CALLED\n'; }
    un_ask_confirm() { :; }
    un_summary() { :; }
    ASSUME_YES=0; DRY_RUN=0; FORCE=0
    UN_PURGE_SITES=0; UN_PURGE_DATA=0; UN_PURGE_BACKUP=0
    do_uninstall
    printf '|rc=%s' "$?"
) 2>/dev/null )
[[ $out == *'|rc=0'* && $out != *VALIDATE-CALLED* && $out != *PLAN-CALLED* ]] \
    && ok 'do_uninstall 在 b 返回后不生成清单' || bad "返回后仍继续卸载：$out"

printf '\n== 3e) nginx 校验失败必须记失败并回滚 ==\n'
UN_SRC=$(cat "$ROOT/lib/uninstall.sh")
case $UN_SRC in *"UN_FAILED+=('nginx: 配置校验失败"*) ok 'nginx 失败写入 UN_FAILED' ;; *) bad 'nginx 失败未记入 UN_FAILED' ;; esac
case $UN_SRC in *_un_rollback_deleted_items*) ok 'nginx 失败会尝试还原删除项' ;; *) bad 'nginx 失败无还原逻辑' ;; esac
case $UN_SRC in *'本次有失败项：保留状态记录'*) ok '有失败项时保留状态记录' ;; *) bad '失败时仍清状态记录' ;; esac

out=$( (
    un_confirm_text() { printf '确认? '; }
    ws_cancel() { printf 'CANCELED'; }
    DRY_RUN=1; ASSUME_YES=0; UN_PURGE_SITES=0; UN_PURGE_DATA=1; UN_PURGE_BACKUP=0; FORCE=0
    un_ask_confirm; printf '|rc=%s' "$?"
) 2>/dev/null)
[[ $out == *'|rc=0'* && $out != *CANCELED* ]] && ok 'dry-run 不询问直接返回 0' \
    || bad "dry-run 仍进入确认：$out"
out=$( (
    un_confirm_text() { printf '确认? '; }
    ws_cancel() { printf 'CANCELED'; }
    DRY_RUN=0; ASSUME_YES=0; UN_PURGE_SITES=0; UN_PURGE_DATA=1; UN_PURGE_BACKUP=0; FORCE=0
    printf 'no\n' | un_ask_confirm; printf '|rc=%s' "$?"
) 2>/dev/null)
[[ $out == *CANCELED* ]] && ok '输入 no 时取消卸载' || bad "输入 no 未取消：$out"
# 通用 confirm 的提示是 [y/N]，只接受完整的 y；yes 等前缀不应放行
out=$( ( ASSUME_YES=0; printf 'y\n' | confirm '确认?' >/dev/null 2>&1; printf '|rc=%s' "$?" ) )
[[ $out == *'|rc=0'* ]] && ok 'confirm 接受完整 y' || bad "confirm 未接受 y：$out"
out=$( ( ASSUME_YES=0; printf 'yes\n' | confirm '确认?' >/dev/null 2>&1; printf '|rc=%s' "$?" ) )
[[ $out == *'|rc=1'* ]] && ok 'confirm 不接受 yes（提示只写了 [y/N]）' || bad "confirm 仍接受 yes：$out"
out=$( ( ASSUME_YES=0; printf 'yep\n' | confirm '确认?' >/dev/null 2>&1; printf '|rc=%s' "$?" ) )
[[ $out == *'|rc=1'* ]] && ok 'confirm 不接受 yep 这类前缀' || bad "confirm 仍接受 yep：$out"
out=$( (
    un_confirm_text() { printf '确认? '; }
    ws_cancel() { printf 'CANCELED'; }
    DRY_RUN=0; ASSUME_YES=0; UN_PURGE_SITES=0; UN_PURGE_DATA=1; UN_PURGE_BACKUP=0; FORCE=0
    printf 'y\n' | un_ask_confirm; printf '|rc=%s' "$?"
) 2>/dev/null)
[[ $out == *CANCELED* ]] && ok '单键 y 不能跳过卸载确认（必须完整 yes）'     || bad "单键 y 仍能继续卸载：$out"
out=$( (
    un_confirm_text() { printf '确认? '; }
    ws_cancel() { printf 'CANCELED'; }
    DRY_RUN=0; ASSUME_YES=0; UN_PURGE_SITES=0; UN_PURGE_DATA=1; UN_PURGE_BACKUP=0; FORCE=0
    printf 'yes\n' | un_ask_confirm; printf '|rc=%s' "$?"
) 2>/dev/null)
[[ $out == *'|rc=0'* && $out != *CANCELED* ]] && ok '输入 yes 继续卸载' \
    || bad "输入 yes 未继续：$out"
out=$( (
    un_confirm_text() { printf '确认? '; }
    ws_cancel() { printf 'CANCELED'; }
    DRY_RUN=0; ASSUME_YES=1; UN_PURGE_SITES=0; UN_PURGE_DATA=1; UN_PURGE_BACKUP=0; FORCE=1
    un_ask_confirm </dev/null; printf '|rc=%s' "$?"
) 2>/dev/null)
[[ $out == *'|rc=0'* && $out != *CANCELED* ]] && ok '--force -y 跳过数据删除确认' \
    || bad "--force -y 仍进入确认：$out"

printf '\n== 3d) 源恢复失败的原件不跟着 --purge-all 删除 ==\n'
ORIG_FAIL=$TMP/etc/apt/sources.list.oneghost-orig
ORIG_OK=$TMP/etc/apt/sources.list.d/vendor.oneghost-orig
UN_ITEMS=(
    "file|mirror|$ORIG_FAIL|系统源原件"
    "file|mirror|$ORIG_OK|系统源原件"
    "file|nginx|$NGINX_CONF|托管配置"
)
UN_FAILED=()
MIRROR_RESTORE_FAILED=("$ORIG_FAIL")
un_keep_restore_failed_orig
printf '%s\n' "${UN_ITEMS[@]}" | grep -qxF "file|mirror|$ORIG_FAIL|系统源原件" \
    && bad '恢复失败的原件仍留在删除清单' \
    || ok '恢复失败的原件被移出删除清单'
printf '%s\n' "${UN_ITEMS[@]}" | grep -qxF "file|mirror|$ORIG_OK|系统源原件" \
    && ok '恢复成功的原件仍按计划删除' || bad '恢复成功的原件被误删出清单'
printf '%s\n' "${UN_ITEMS[@]}" | grep -qxF "file|nginx|$NGINX_CONF|托管配置" \
    && ok '其他删除项不受影响' || bad '其他删除项被误删'
[[ ${UN_FAILED[*]-} == *"$ORIG_FAIL"* ]] && ok '失败原件登记为未完成项' \
    || bad '失败原件没有登记到 UN_FAILED'
unset MIRROR_RESTORE_FAILED

echo '== 3i) 数据库包已删但状态残留时清理状态 =='
printf '8.4\n' > "$STATE_DIR/state/db-mysql-8.4"
printf 'mysql-community-server\n' > "$STATE_DIR/state/db-mysql-8.4-pkg"
UN_STATES=(); UN_ITEMS=()
db_server_present() { return 1; }
un_plan_db >/dev/null 2>&1
unset -f db_server_present
[[ " ${UN_STATES[*]-} " == *' db-mysql-8.4 '* && " ${UN_STATES[*]-} " == *' db-mysql-8.4-pkg '* ]] \
    && ok '残留数据库状态进入清理清单' || bad '残留数据库状态未登记'
out=$( (
    un_init_from_cli() { UN_SCOPES=(db); }
    un_validate() { :; }
    un_plan_build() { UN_ITEMS=(); UN_STATES=('db-mysql-8.4' 'db-mysql-8.4-pkg'); }
    un_ask_confirm() { :; }
    un_render_plan() { :; }
    un_summary() { :; }
    ASSUME_YES=0; DRY_RUN=0; FORCE=0; UN_PURGE_SITES=0; UN_PURGE_DATA=0; UN_PURGE_BACKUP=0
    UN_FAILED=()
    do_uninstall
    printf '|rc=%s' "$?"
) 2>/dev/null )
[[ $out == *'|rc=0'* && ! -e $STATE_DIR/state/db-mysql-8.4 ]] \
    && ok '只剩状态记录时也会清理' || bad "状态清理未执行：$out"

printf '\n== 3h) 包已删但状态保留时仍能识别 PHP 版本 ==\n'
printf '8.5\n' > "$STATE_DIR/state/php-8.5"
printf 'php-cli,php-fpm\n' > "$STATE_DIR/state/php-8.5-pkgs"
out=$(un_php_versions)
case " $out " in *' 8.5 '*) ok '从状态补回 PHP 8.5' ;; *) bad "状态中的 PHP 8.5 未补回：$out" ;; esac

printf '\n== 4) 静态护栏 ==\n'

grep -q '^ensure_os$' "$ROOT/oneghost" \
    && ok 'oneghost 在任何动作分发前统一调用 ensure_os' \
    || bad 'oneghost 缺少分发前的 ensure_os'
# 只查代码行：注释里出现 `$PKG_MGR` 是在讲这个坑，不算违规
if grep -vE '^[[:space:]]*#' "$ROOT/lib/"*.sh "$ROOT/oneghost" 2>/dev/null \
   | grep -vE '^[^:]*:[0-9]+:[[:space:]]*#' \
   | grep -qE '(^|[^:{])[$]PKG_MGR([^}]|$)|[$]\{PKG_MGR\}'; then
    bad '仍有裸 $PKG_MGR（set -u 下随时会崩）'
else
    ok '全仓没有裸 $PKG_MGR'
fi
grep -q 'PKG_MGR=""' "$ROOT/lib/common.sh" \
    && ok 'PKG_MGR 在公共库里有空字符串默认值' \
    || bad 'PKG_MGR 没有默认值'

printf '\n---- 结果：%d 通过 / %d 失败 ----\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
