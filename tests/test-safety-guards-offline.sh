#!/usr/bin/env bash
# ===========================================================================
# tests/test-safety-guards-offline.sh —— 入口与危险路径护栏（离线、不需要 root）
# ---------------------------------------------------------------------------
# 锁死 2026-11-11 审计里几条「会真出事」的护栏：
#   1) 需要取值的选项漏写参数时必须立刻报错，而不是 shift 2 原地打转（while 死循环）；
#      主入口、site/app 子命令、renew-all / sync-acme 工具都在覆盖范围内；
#   2) --root 指向系统目录 / 浅层目录 / 相对路径时，清单展示之前就拒绝（dry-run 同样拒绝）；
#   3) --dry-run 真的零系统写入（不建日志 / 备份 / 状态 / 源码缓存目录）；
#   4) 卸载的 --domain 不接受 ../ 路径逃逸；文件删除也过路径护栏；
#   5) 站点根目录护栏函数的单元行为；
#   6) 同一副本目录里的 mirrors.local.conf / runtimes.local.conf 会被真正加载。
#
# 用法：bash tests/test-safety-guards-offline.sh
# ===========================================================================
set -uo pipefail
# 配置权限护栏拒绝「组/其他可写」的配置文件（防注入）。测试夹具必须在任何
# 宿主 umask 下都按 644/755 落盘，否则再合规的代码也会被自带护栏拦下。
umask 022
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-guard.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }

echo '== 1) 选项漏写参数：快速失败，不能死循环 =='
# 屏蔽宿主真实安装的数据库服务端。
# 下面的 status 断言要求「本机没有数据库」，而 db_server_present 会通过
# `command -v mysqld/mariadbd` 探测；宿主机装了它们就会走「已有实例」分支，
# 那句「未检测到 MySQL / MariaDB 服务端」自然打不出来。
# 做法：造一个只含常用基础工具的 PATH，把数据库程序整体排除在外。
# 不能用「放一个 exit 127 的同名桩」——command -v 仍会命中它，
# db_server_present 依然判为存在（实测该写法反而让这条断言必挂）。
CLEAN=$TMP/cleanbin; mkdir -p "$CLEAN"
# 必须覆盖 preflight 的「核心命令」清单（awk sed grep df id uname date cat
# tr sort head install cp mkdir chmod）—— 少了 install / sed 会让 oneghost
# 在核心命令检查处直接退出，根本走不到被测的 --root 校验，
# 表现为「危险 --root 未中止（rc=3）」这种完全跑偏的失败。
for _n in bash sh env timeout mktemp awk sed grep find head tail wc tr cut sort uniq \
          date dirname basename readlink realpath stat id uname cat ls rm mkdir cp mv \
          chmod printf getent nproc df ss systemctl tar gzip sha256sum md5sum \
          xz findmnt lsblk free sync touch ln du install; do
    _p=$(command -v "$_n" 2>/dev/null) || continue
    [[ -e $CLEAN/$_n ]] || ln -s "$_p" "$CLEAN/$_n" 2>/dev/null || true
done
# 包管理器是 preflight 的硬性阻断项，干净 PATH 里没有会让 oneghost 在
# 前置条件检查处退出（rc=3），走不到被测的 --root 校验。
# 用桩补齐：只要 command -v 能找到即可，测试不实际装包。
printf '#!/bin/sh\nexit 0\n' >"$CLEAN/dnf" && chmod +x "$CLEAN/dnf"
run_cli() {
    # 10s 超时：死循环会被 timeout 杀掉（rc=124），护栏生效应返回 2
    PATH="$CLEAN" timeout 10 bash "$ROOT/oneghost" "$@" >"$TMP/out" 2>&1
    printf '%s' "$?"
}
for opt in --domain --config --with --components --nginx-version --php-version \
           --node-version --jdk-version --maven-version --composer-version --redis-version \
           --db --db-version --db-root-password --php-cache --php-ext \
           --root --rewrite --php-pool --email --issue-mode --dns-plugin \
           --set --preset --mirror --mirror-provider --mirror-os-repos \
           --to --from --only; do
    rc=$(run_cli "$opt")
    if [[ $rc == 2 ]]; then ok "缺值快速失败：$opt（rc=2）"
    elif [[ $rc == 124 ]]; then bad "缺值死循环：$opt（timeout 10s）"
    else bad "缺值未按预期失败：$opt（rc=$rc）"; fi
    grep -qF '缺少参数值' "$TMP/out" && ok "缺值提示明确：$opt" || bad "缺值提示缺失：$opt"
done

echo '== 1b) 显式空值同样立即失败 =='
for opt in --domain --config --set --with --root --mirror; do
    rc=$(run_cli "$opt" '')
    if [[ $rc == 2 ]]; then ok "空值快速失败：$opt（rc=2）"
    elif [[ $rc == 124 ]]; then bad "空值死循环：$opt（timeout 10s）"
    else bad "空值未按预期失败：$opt（rc=$rc）"; fi
done

echo '== 1c) 子命令 / 工具漏值快速失败 =='
# site / app 子命令在非 root 的完整入口里会先被权限检查挡住，直接调解析函数锁定护栏
# shellcheck disable=SC1091
. "$ROOT/lib/vhost.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/app.sh"
progress_init() { :; }
progress_finish() { :; }
check_site_missing() {
    local label=$1 out rc; shift
    out=$(site_cmd_main "$@" 2>&1); rc=$?
    if [[ $rc == 2 ]]; then ok "子命令快速失败：$label"
    elif [[ $rc == 124 ]]; then bad "子命令死循环：$label"
    else bad "子命令未按预期失败：$label（rc=$rc）"; fi
    grep -qF '缺少值' <<<"$out" && ok "子命令缺值提示：$label" \
        || bad "子命令缺值提示缺失：$label（$out）"
}
check_site_missing 'show --domain' show --domain
check_site_missing 'set --domain' set --domain
check_site_missing 'set --root' set --domain example.com --root
check_site_missing 'set --php-version' set --domain example.com --php-version
check_site_missing 'remove --domain' remove --domain
check_site_missing 'set --domain 空值' set --domain ''

check_app_missing() {
    local label=$1 out rc; shift
    out=$(app_cmd_main "$@" 2>&1); rc=$?
    if [[ $rc == 2 ]]; then ok "app 快速失败：$label"
    elif [[ $rc == 124 ]]; then bad "app 死循环：$label"
    else bad "app 未按预期失败：$label（rc=$rc）"; fi
    grep -qF '缺少值' <<<"$out" && ok "app 缺值提示：$label" \
        || bad "app 缺值提示缺失：$label（$out）"
}
check_app_missing 'add --port' add --port
check_app_missing 'add 中间 --port' add --type jar --name demo --port
check_app_missing 'add --type' add --type
check_app_missing 'remove --name' remove --name
check_app_missing 'add --type 空值' add --type ''

rc=$(run_cli config --config)
eq 'config --config 缺值返回 2' "$rc" '2'
grep -qF -- '--config 缺少值' "$TMP/out" && ok 'config 缺值提示明确' || bad 'config 缺值提示缺失'
rc=$(run_cli config get PHP_MEMORY_LIMIT --config=)
eq 'config --config= 空值返回 2' "$rc" '2'

timeout 10 bash "$ROOT/tools/renew-all.sh" --config >"$TMP/out" 2>&1; rc=$?
eq 'renew-all --config 缺值返回 2' "$rc" '2'
grep -qF '缺少参数值' "$TMP/out" && ok 'renew-all 缺值提示明确' || bad 'renew-all 缺值提示缺失'
timeout 10 bash "$ROOT/tools/renew-all.sh" --domain '' >"$TMP/out" 2>&1; rc=$?
eq 'renew-all --domain 空值返回 2' "$rc" '2'

timeout 10 bash "$ROOT/tools/sync-acme.sh" --tag >"$TMP/out" 2>&1; rc=$?
eq 'sync-acme --tag 缺值快速失败' "$rc" '1'
grep -qF '需要参数' "$TMP/out" && ok 'sync-acme 缺值提示明确' || bad 'sync-acme 缺值提示缺失'
timeout 10 bash "$ROOT/tools/sync-acme.sh" --tarball '' >"$TMP/out" 2>&1; rc=$?
eq 'sync-acme --tarball 空值快速失败' "$rc" '1'

echo '== 2) 站点根目录护栏单元 =='
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
guard_rc() { ws_guard_site_root "$1" "${2:-/data/wwwroot}" "${3:-0}" >/dev/null 2>&1; printf '%s' "$?"; }
eq '拒绝 /'                    "$(guard_rc /)" '1'
eq '拒绝 /etc'                 "$(guard_rc /etc)" '1'
eq '拒绝 /etc/nginx 子目录'    "$(guard_rc /etc/nginx/site)" '1'
eq '拒绝 /usr/local 子目录'    "$(guard_rc /usr/local/site)" '1'
eq '拒绝 /var/lib 子目录'      "$(guard_rc /var/lib/site)" '1'
eq '拒绝相对路径'              "$(guard_rc data/wwwroot/a)" '1'
eq '拒绝含 .. 的路径'          "$(guard_rc /data/wwwroot/../etc)" '1'
eq '拒绝含空白的路径'          "$(guard_rc '/data/www root/a')" '1'
eq '拒绝等于根基址'            "$(guard_rc /data/wwwroot /data/wwwroot)" '1'
eq '拒绝等于根基址（尾斜杠）'  "$(guard_rc /data/wwwroot/ /data/wwwroot)" '1'
eq '接受正常站点目录'          "$(guard_rc /data/wwwroot/example.com)" '0'
eq '默认拒绝基址外目录'        "$(guard_rc /srv/web/example.com)" '1'
eq '显式放行基址外目录'        "$(guard_rc /srv/web/example.com /data/wwwroot 1)" '0'
eq '放行但层级过浅仍拒绝'      "$(guard_rc /srv/other /data/wwwroot 1)" '1'
grep -qF -- '--allow-outside-webroot' "$ROOT/oneghost" \
    && ok '主入口帮助列出 --allow-outside-webroot' \
    || bad '主入口未暴露 --allow-outside-webroot'
grep -qF -- '--allow-outside-webroot' "$ROOT/lib/vhost.sh" \
    && ok 'site set 支持 --allow-outside-webroot' \
    || bad 'site set 缺少 --allow-outside-webroot'
grep -qF -- '--allow-outside-webroot' "$ROOT/tools/oneghost-completion.bash" \
    && ok '补全包含 --allow-outside-webroot' \
    || bad '补全缺少 --allow-outside-webroot'

echo '== 2b) 已有站点目录不改顶层属主/权限 =='
RUN_USER=www; RUN_GROUP=www
ACME_WEBROOT=$TMP/acme; mkdir -p "$ACME_WEBROOT"
EXIST_ROOT=$TMP/existing-site; mkdir -p "$EXIST_ROOT"
printf 'user-owned\n' >"$EXIST_ROOT/index.html"
CHOWN_LOG=$TMP/chown.log; CHMOD_LOG=$TMP/chmod.log
: >"$CHOWN_LOG"; : >"$CHMOD_LOG"
(
    chown() { printf '%s\n' "$*" >>"$CHOWN_LOG"; }
    chmod() { printf '%s\n' "$*" >>"$CHMOD_LOG"; }
    vhost_ensure_root example.com "$EXIST_ROOT" >/dev/null 2>&1
)
grep -qF "$EXIST_ROOT" "$CHOWN_LOG" && bad '已有站点目录被 chown' || ok '已有站点目录未被 chown'
grep -qF "$EXIST_ROOT" "$CHMOD_LOG" && bad '已有站点目录被 chmod' || ok '已有站点目录未被 chmod'
NEW_ROOT=$TMP/new-site
: >"$CHOWN_LOG"; : >"$CHMOD_LOG"
(
    chown() { printf '%s\n' "$*" >>"$CHOWN_LOG"; }
    chmod() { printf '%s\n' "$*" >>"$CHMOD_LOG"; }
    vhost_ensure_root example.com "$NEW_ROOT" >/dev/null 2>&1
)
grep -qF "$NEW_ROOT" "$CHOWN_LOG" && ok '新建站点目录会 chown' || bad '新建站点目录未 chown'
grep -qF "$NEW_ROOT" "$CHMOD_LOG" && ok '新建站点目录会 chmod' || bad '新建站点目录未 chmod'

echo '== 3) dry-run：危险 --root 在清单前拒绝，且零目录写入 =='
LOG_T=$TMP/dry/log; BAK_T=$TMP/dry/backup; ST_T=$TMP/dry/state; SRC_T=$TMP/dry/src
rc=$(run_cli --dry-run -y --no-progress \
    --set "LOG_DIR=$LOG_T" --set "BACKUP_ROOT=$BAK_T" \
    --set "STATE_DIR=$ST_T" --set "SRC_CACHE_DIR=$SRC_T" \
    install --with nginx --domain example.com --root /etc)
if (( EUID == 0 )); then
    [[ $rc == 1 ]] && ok '危险 --root 令安装中止' || bad "危险 --root 未中止（rc=$rc）"
    grep -qF '站点根目录不安全' "$TMP/out" && ok '给出「站点根目录不安全」原因' || bad '缺少拒绝原因'
else
    # 非 root 时入口会先因权限中止，走不到 --root 检查；护栏单元行为已在第 2 节覆盖，
    # 这里再静态确认入口确实接线，避免 root / 非 root 两条路径都漏测。
    [[ $rc == 1 ]] && ok '非 root：安装动作在清单前中止' || bad "非 root 未中止（rc=$rc）"
    if grep -qF 'ws_guard_site_root' "$ROOT/oneghost" && \
       grep -qF '站点根目录不安全' "$ROOT/oneghost"; then
        ok '非 root：入口的站点根目录护栏接线完整'
    else
        bad '入口缺少站点根目录护栏接线'
    fi
fi
for d in "$LOG_T" "$BAK_T" "$ST_T" "$SRC_T"; do
    [[ -e $d ]] && bad "dry-run 创建了目录：$d" || ok "dry-run 未创建：$(basename "$d")"
done

echo '== 4) 卸载域名 / 文件路径护栏 =='
# shellcheck disable=SC1091
. "$ROOT/lib/uninstall.sh"
for d in '../nginx' 'a/b' '..' '.hidden/..'; do
    un_valid_domain "$d" && bad "非法域名被接受：$d" || ok "拒绝非法域名：$d"
done
for d in 'example.com' '*.example.com' 'a-b.example.com'; do
    un_valid_domain "$d" && ok "接受合法域名：$d" || bad "误拒合法域名：$d"
done
DRY_RUN=1
OG_LOG=$TMP/un.log; : >"$OG_LOG"
UN_FAILED=()
un_rm_file /etc/nginx '测试：精确系统目录' >/dev/null 2>&1
[[ $(printf '%s' "${UN_FAILED[*]-}") == *'/etc/nginx'* ]] \
    && ok 'un_rm_file 拒绝删除系统目录并记失败' || bad 'un_rm_file 未拦截系统目录'
UN_FAILED=()

echo '== 5) 副本目录的 *.local.conf 会真正被加载 =='
CFG=$TMP/cfg
mkdir -p "$CFG"
cat >"$CFG/versions.conf" <<'EOS'
LOG_DIR=/tmp/ws-local-test/log
BACKUP_ROOT=/tmp/ws-local-test/backup
STATE_DIR=/tmp/ws-local-test/state
SRC_CACHE_DIR=/tmp/ws-local-test/src
EOS
printf 'MIRROR_PROFILE="cn"\n' >"$CFG/mirrors.local.conf"
printf 'NODE_VERSION_DEFAULT="22"\n' >"$CFG/runtimes.local.conf"
out=$(CFG=$CFG DRY_RUN=1 bash -c '
    . "$1/lib/common.sh"
    DRY_RUN=1
    ws_init "$CFG/versions.conf" >/dev/null 2>&1
    printf "%s|%s" "$MIRROR_PROFILE" "${NODE_VERSION_DEFAULT:-}"
' _ "$ROOT" 2>/dev/null)
[[ $out == 'cn|22' ]] && ok "同目录 local.conf 生效（$out）" || bad "local.conf 未生效（实际 $out）"

echo '== 6) 非托管运行时不会被 uninstall 删除 =='
# 模拟：用户自己解压的 /usr/local/node，脚本从未装过（无状态记录）
RT_DIR=$TMP/rt
mkdir -p "$RT_DIR/node/current/bin" "$RT_DIR/profile"
: >"$RT_DIR/node/current/bin/node"
RUNTIME_PREFIX=$TMP/rt
runtime_ids() { printf 'node\n'; }
component_label() { printf 'Node.js'; }
runtime_state_keys() { :; }
runtime_uninstall_items() {
    printf 'dir|%s|Node.js 运行时安装目录\n' "$RT_DIR/node"
    printf 'file|%s|Node.js 登录环境脚本\n' "$RT_DIR/profile/oneghost-node.sh"
}
UN_ITEMS=(); UN_KEEP=(); UN_FAILED=(); UN_SCOPES=(runtime)
un_plan_runtime >/dev/null 2>&1
((${#UN_ITEMS[@]} == 0)) && ok '非托管运行时没有进入删除清单' \
    || bad "非托管运行时被登记删除：${UN_ITEMS[*]-}"
[[ $(printf '%s' "${UN_KEEP[*]-}") == *'不是本脚本安装'* ]] && ok '明确说明非托管运行时保留' \
    || bad '缺少非托管运行时保留说明'
# 有状态记录 + current 下有本脚本版本标记，才进入删除清单
runtime_state_keys() { printf 'runtime-node-24.11.0\n'; }
mkdir -p "$RT_DIR/node/current"
printf '24.11.0\n' >"$RT_DIR/node/current/.oneghost-version"
UN_ITEMS=(); UN_KEEP=()
un_plan_runtime >/dev/null 2>&1
((${#UN_ITEMS[@]} > 0)) && ok '托管运行时进入删除清单' || bad '托管运行时没有进入清单'
unset -f runtime_ids component_label runtime_state_keys runtime_uninstall_items 2>/dev/null || true
UN_SCOPES=(); UN_ITEMS=()

echo '== 7) config check 拦截配置文件里的命令注入（且不执行） =='
INJ=$TMP/bad.conf
MARK=$TMP/injected.marker
cat >"$INJ" <<EOF
OK_KEY="value"
BAD_KEY="x"; touch $MARK
EOF
bash "$ROOT/oneghost" config check "$INJ" >"$TMP/cc.out" 2>&1
[[ $? -eq 1 ]] && ok '夹带命令的配置校验失败（rc=1）' || bad '夹带命令的配置未被拒绝'
grep -qF '疑似夹带命令' "$TMP/cc.out" && ok '点名疑似命令注入的行' || bad '缺少命令注入提示'
[[ ! -e $MARK ]] && ok '校验过程没有执行配置里的命令' || bad 'config check 执行了配置文件里的命令'
# 正常行（含注释里的分号、单引号内的分号）不应误报
cat >"$TMP/good.conf" <<EOF
A="1"   # 注释里可以有 ; 和括号
B='semi;colon'
EOF
bash "$ROOT/oneghost" config check "$TMP/good.conf" >/dev/null 2>&1
[[ $? -eq 0 ]] && ok '正常注释/单引号内容不误报' || bad '正常配置被误报'

echo '== 8) --set 只允许覆盖配置文件里定义过的键 =='
bash "$ROOT/oneghost" --set PATH=/nonexistent status >"$TMP/set.out" 2>&1
[[ $? -eq 0 ]] && ok '--set PATH 被忽略后命令仍能运行' || bad '--set PATH 破坏了运行环境'
grep -qF '不是配置文件里定义的键' "$TMP/set.out" && ok '明确告警并忽略非法 --set 键' || bad '缺少非法 --set 告警'
bash "$ROOT/oneghost" --dry-run -y --no-progress --set PHP_MEMORY_LIMIT=512M install --with php >"$TMP/set2.out" 2>&1
grep -qF 'PHP_MEMORY_LIMIT=512M' "$TMP/set2.out" && ok '合法 --set 仍生效' || bad '合法 --set 未生效'

echo '== 9) config show/get 的 --config 位置参数生效 =='
CUSTOM=$TMP/custom.conf
printf 'PHP_MEMORY_LIMIT="512M"\n' >"$CUSTOM"
# 配置在 source 前要过权限守卫：默认 umask 002 会生成 664，先收紧到 644。
chmod go-w "$CUSTOM"
out=$(bash "$ROOT/oneghost" config show --shell --config "$CUSTOM" 2>/dev/null | grep '^PHP_MEMORY_LIMIT=')
[[ $out == *512M* ]] && ok 'config show --config（子命令后置）读到自定义值' || bad "config show --config 值错误：$out"
out=$(bash "$ROOT/oneghost" config get PHP_MEMORY_LIMIT --config "$CUSTOM" 2>/dev/null)
[[ $out == '512M' ]] && ok 'config get --config 读到自定义值' || bad "config get --config 值错误：$out"

echo '== 9b) 配置权限护栏：组/其他可写拒载，放行开关生效 =='
# 护栏锁用例：664 的配置可被本机其他账户注入，必须拒载；
# 显式 OG_ALLOW_UNSAFE_CONFIG=1 才放行。防止将来有人删掉守卫而不自知。
LOOSE=$TMP/loose.conf
printf 'PHP_MEMORY_LIMIT="512M"\n' >"$LOOSE"
chmod 666 "$LOOSE"
out=$(bash "$ROOT/oneghost" config show --shell --config "$LOOSE" 2>&1); rc=$?
[[ $rc -ne 0 && $out == *'组/其他用户可写'* ]] \
    && ok '组/其他可写配置被拒载' || bad "组/其他可写配置未被拒载（rc=$rc）"
out=$(OG_ALLOW_UNSAFE_CONFIG=1 bash "$ROOT/oneghost" config show --shell --config "$LOOSE" 2>/dev/null | grep '^PHP_MEMORY_LIMIT=')
[[ $out == *512M* ]] && ok 'OG_ALLOW_UNSAFE_CONFIG=1 时放行' || bad "放行开关未生效：$out"
chmod 644 "$LOOSE"

echo '== 10) status / check 是严格只读：不建日志 / 备份 / 状态目录 =='
RO=$TMP/readonly
rc=$(run_cli --set "LOG_DIR=$RO/log" --set "BACKUP_ROOT=$RO/bak" \
    --set "STATE_DIR=$RO/state" --set "SRC_CACHE_DIR=$RO/src" status)
[[ $rc == 0 ]] && ok 'status 正常结束（rc=0）' || bad "status 退出码 $rc"
[[ ! -e $RO ]] && ok 'status 未创建任何运行目录' || bad "status 创建了目录：$(find "$RO" -maxdepth 1 2>/dev/null | tr '\n' ' ')"
grep -qF '只读动作' "$TMP/out" && ok 'status 明确提示只读动作不建目录' || bad 'status 缺少只读提示'
grep -qF '数据库' "$TMP/out" && ok 'status 输出数据库状态段' || bad 'status 缺少数据库段'
# 本意是「没有数据库实例时，不得展示密码未生效之类误导话术」。
# 但 db_server_present 会检查绝对路径 /usr/sbin/mysqld，干净 PATH 挡不住 ——
# 宿主机装了 MySQL 时（真机常见），status 会如实报告「已有实例」，
# 这是**正确行为**，不该判失败。
# 改为按实际情况二选一：有实例就要求如实说明，没有就要求那句提示。二者
# 都不能出现「误导话术」。
# 三种情况都算合理，只要如实反映本机状态：
#   a) 本机没有服务端 → 输出「未检测到 MySQL / MariaDB 服务端」
#   b) 本机有服务端且能识别类型 → 输出类型名（MySQL / MariaDB）
#   c) 本机有服务端但类型识别不出（干净 PATH 下没有 rpm/dpkg，
#      db_installed_type 拿不到包信息）→ 输出「既有实例」之类的说明。
# c 是**正确行为**：有二进制但查不到包时，不该硬猜类型。
if grep -qF '未检测到 MySQL / MariaDB 服务端' "$TMP/out"; then
    ok '无数据库时如实说明未检测到服务端'
elif grep -qE 'MySQL|MariaDB' "$TMP/out"; then
    ok '宿主机已有数据库，status 如实报告（非误导）'
elif grep -qE '既有实例|本机既有' "$TMP/out"; then
    ok '有服务端但类型未知时说明为既有实例（不硬猜）'
else
    bad '无数据库时数据库段输出不符'
fi
# 无论哪种情况，都不能出现这些误导话术
if grep -qE '密码未生效|重跑 install 可补齐' "$TMP/out"; then
    bad '输出含误导话术（密码未生效 / 重跑 install 可补齐）'
else
    ok '不含密码未生效等误导话术'
fi

echo '== 11) 新增软件源后必须强制刷新 apt 索引 =='
APT_LOG=$TMP/apt.log
: >"$APT_LOG"
run() { printf 'run:%s\n' "$*" >>"$APT_LOG"; }
PKG_MGR=apt
APT_UPDATED=1
apt_update_once
[[ ! -s $APT_LOG ]] && ok '普通调用在已刷新时不再重复 update' || bad '重复执行了 apt-get update'
apt_update_once force
grep -qF 'apt-get update' "$APT_LOG" && ok 'force 会刷新索引（新建 PHP/DB 源后必须）' || bad 'force 没有刷新索引'
APT_UPDATED=0
unset -f run
# 不再把并不存在的 apt 包 xz 当依赖（Debian 包名是 xz-utils，且当前无组件需要）
_ws_dep_spec | grep -qw xz && bad '依赖表仍包含无用的 xz' || ok '依赖表不再包含 xz'
PKG_MGR=''

# 干净 PATH 必须覆盖 preflight 的硬性检查项，否则测的就不是 --root 校验，
# 而是「缺包管理器 / 缺核心命令」——失败信息会完全跑偏（实测 rc=3）。
_preflight_core="awk sed grep df id uname date cat tr sort head install cp mkdir chmod"
_missing_in_clean=""
for _c in $_preflight_core; do
    [[ -e $CLEAN/$_c ]] || _missing_in_clean="$_missing_in_clean $_c"
done
if [[ -z $_missing_in_clean ]]; then
    ok '干净 PATH 覆盖了 preflight 核心命令清单'
else
    bad "干净 PATH 缺核心命令：$_missing_in_clean（oneghost 会提前退出，测不到 --root 校验）"
fi
if [[ -x $CLEAN/dnf || -x $CLEAN/apt-get ]]; then
    ok '干净 PATH 提供了包管理器桩'
else
    bad '干净 PATH 无包管理器，preflight 会硬性阻断'
fi

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
