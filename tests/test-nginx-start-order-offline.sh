#!/usr/bin/env bash
# 离线回归：Nginx 安装期的「先校验、再启动」顺序（不联网、不需要 root）
#
# 线上事故（2026-11-10）：主配置路径填错后，脚本先 `systemctl restart nginx`、
# 再 `nginx -t`，终端只剩「Job for nginx.service failed because the control
# process exited with error code」，真正原因（include 的文件不存在）被 systemd 吞掉；
# 而且配置已经落盘、服务被打停，没有任何回滚。
#
# 这里锁死顺序契约：
#   1) nginx -t 失败 → 绝不启动服务，且回滚本次写入；
#   2) 端口被外部进程占用 → 绝不启动服务，且回滚；
#   3) 端口被本脚本的 nginx 占用（重启场景）→ 允许启动；
#   4) 启动失败 → 打印诊断信息并回滚。
#
# 用法：bash tests/test-nginx-start-order-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/nginx.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-nginx.XXXXXX")
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

OG_LOG=/dev/null
DRY_RUN=0
NGINX_BIN=$TMP/nginx       # 只作为路径比对用，不真正执行
NGINX_CONF=$TMP/etc/nginx.conf
OG_CHANGED_DST=(); OG_CHANGED_BAK=()

# 依赖桩（覆盖真实实现，把「动作」记录成文件里的行）
log_info()  { :; }
log_warn()  { :; }
log_error() { :; }
log_step()  { :; }
log_debug() { :; }
nginx_version_installed() { printf '1.28.3'; }
state_has() { return 0; }
state_set()  { :; }
nginx_compile() { :; }
nginx_configure() { :; }
nginx_test_report() { echo 'report' >>"$LOG"; }

# run_case <名称> <nginx -t 退出码> <port_blockers 退出码> <启动退出码> [active]
run_case() {
    local ttest=$1 portrc=$2 startrc=$3 active=${4:-0}
    LOG=$TMP/$RANDOM$RANDOM.log
    : >"$LOG"
    (
        nginx_test() { NGINX_TEST_OUT='nginx: [emerg] open() failed'; return "$ttest"; }
        # 隔离宿主：默认视为「nginx 未在运行」，否则本机真实 nginx 会让用例走 reload 分支
        ws_service_active() { return $((1 - 1 * active)); }
        service_ctl() { echo "svcctl:$1" >>"$LOG"; return "${SVCCTL_RC:-0}"; }
        nginx_port_blockers() { echo port >>"$LOG"; return "$portrc"; }
        service_start_soft()  { echo start >>"$LOG"; return "$startrc"; }
        nginx_diagnose_start_failure() { echo diag >>"$LOG"; }
        rollback_since()      { echo rollback >>"$LOG"; }
        die()                 { echo "die:$*" >>"$LOG"; exit 1; }
        nginx_install 1.28.3
        echo complete >>"$LOG"
    ) >/dev/null 2>&1
    RC=$?
}
has()  { if grep -qF -- "$2" "$LOG" 2>/dev/null; then ok "$1"; else bad "$1（实际记录：$(tr '\n' ' ' <"$LOG" 2>/dev/null)）"; fi; }
hasnt(){ if grep -qF -- "$2" "$LOG" 2>/dev/null; then bad "$1（不该出现：$2）"; else ok "$1"; fi; }

echo '== 1) nginx -t 失败：不启动、要回滚、要中止 =='
run_case 1 0 0
(( RC != 0 )) && ok '中止（非 0 退出）' || bad "应中止，实际退出码 $RC"
hasnt '没有启动服务' 'start'
has   '回滚本次写入' 'rollback'
has   '打印 nginx -t 真实输出' 'report'
has   '说明是校验失败' 'die:'

echo '== 2) 校验通过 + 端口空闲：正常启动，不回滚 =='
run_case 0 0 0
(( RC == 0 )) && ok '执行完成（退出码 0）' || bad "应完成，实际退出码 $RC"
has   '端口检查通过（未误拦）' 'port'
has   '调用了启动' 'start'
hasnt '没有回滚' 'rollback'

echo '== 3) 端口被外部进程占用：不启动、回滚 =='
run_case 0 1 0
(( RC != 0 )) && ok '中止（非 0 退出）' || bad "应中止，实际退出码 $RC"
has   '端口检查执行过' 'port'
hasnt '没有启动服务' 'start'
has   '回滚本次写入' 'rollback'

echo '== 4) 启动失败：打印诊断并回滚 =='
run_case 0 0 1
(( RC != 0 )) && ok '中止（非 0 退出）' || bad "应中止，实际退出码 $RC"
has   '尝试过启动' 'start'
has   '打印诊断信息' 'diag'
has   '回滚本次写入' 'rollback'

echo '== 5) 已在运行：只 reload，不重新启动 =='
LOG=$TMP/reload.log; : >"$LOG"
(
    nginx_test() { NGINX_TEST_OUT=''; return 0; }
    nginx_port_blockers() { echo port >>"$LOG"; return 0; }
    ws_service_active() { return 0; }
    service_ctl() { echo "svcctl:$1" >>"$LOG"; return 0; }
    service_start_soft() { echo start >>"$LOG"; return 0; }
    nginx_diagnose_start_failure() { echo diag >>"$LOG"; }
    rollback_since()      { echo rollback >>"$LOG"; }
    die()                 { echo "die:$*" >>"$LOG"; exit 1; }
    nginx_install 1.28.3
    echo complete >>"$LOG"
) >/dev/null 2>&1
RC=$?
(( RC == 0 )) && ok 'reload 分支执行完成' || bad "reload 分支应完成，实际退出码 $RC"
has   '调用了 reload' 'svcctl:enable-reload'
hasnt '没有重新启动' 'start'
hasnt '没有回滚' 'rollback'

echo '== 6) 空 PID 文件：跳过 reload，不误报失败 =='
LOG=$TMP/empty-pid.log; : >"$LOG"
: >"$TMP/nginx.pid"
(
    NGINX_PID_FILE=$TMP/nginx.pid
    has_systemd() { return 0; }
    ws_systemctl_probe() { return 1; }
    log_warn() { echo "warn:$*" >>"$LOG"; }
    kill() { echo "kill:$*" >>"$LOG"; }
    nginx_reload; echo "rc=$?" >>"$LOG"
) >/dev/null 2>&1
RC=$?
(( RC == 0 )) && ok '空 PID 文件不导致失败' || bad "空 PID 应跳过，实际退出码 $RC"
hasnt '没有执行 kill' 'kill:'
has   '说明 PID 文件为空' 'PID 文件为空'
has   '返回成功' 'rc=0'

echo '== 7) 服务已停止：按新配置启动而不是 reload =='
LOG=$TMP/start-instead.log; : >"$LOG"
(
    has_systemd() { return 0; }
    ws_systemctl_probe() { return 1; }
    nginx_test() { return 0; }
    service_start_soft() { echo start >>"$LOG"; return 0; }
    log_info() { echo "info:$*" >>"$LOG"; }
    nginx_test_and_reload; rc=$?; echo "rc=$rc" >>"$LOG"; exit "$rc"
) >/dev/null 2>&1
RC=$?
(( RC == 0 )) && ok '停止状态按新配置启动成功' || bad "启动分支应成功，实际退出码 $RC"
has '调用了启动' 'start'
has '说明已按新配置启动' '已按新配置启动'
has '返回成功' 'rc=0'

echo '== 8) 停止状态且启动失败：返回 1 =='
LOG=$TMP/start-fail.log; : >"$LOG"
(
    has_systemd() { return 0; }
    ws_systemctl_probe() { return 1; }
    nginx_test() { return 0; }
    service_start_soft() { return 1; }
    log_error() { echo "error:$*" >>"$LOG"; }
    nginx_test_and_reload; rc=$?; echo "rc=$rc" >>"$LOG"; exit "$rc"
) >/dev/null 2>&1
RC=$?
(( RC != 0 )) && ok '启动失败返回非 0' || bad "启动失败应返回非 0，实际 $RC"
has '打印启动失败原因' '按新配置启动失败'

echo '== 9) 端口占用判定：本脚本的 nginx 及其 .old 不算外部占用 =='
# 源码升级时 nginx make install 会把旧二进制改名为 nginx.old，运行中的旧进程
# 仍指向它。必须识别为自己人，否则升级会在编译完成后被自己的端口占用挡住。
RC=0
(
    NGINX_BIN=$TMP/nginx
    ws_port_owner() { case $1 in 80) printf '111|%s|nginx' "$NGINX_BIN.old" ;; 443) printf '111|%s|nginx' "$NGINX_BIN" ;; esac; }
    nginx_port_blockers
) >/dev/null 2>&1 || RC=$?
(( RC == 0 )) && ok '本脚本的 nginx.old 不算外部占用' || bad "nginx.old 被误判为外部占用（rc=$RC）"

RC=0
(
    NGINX_BIN=$TMP/nginx
    ws_port_owner() { case $1 in 80) printf '222|/usr/bin/python3|python3' ;; *) return 1 ;; esac; }
    log_error() { :; }
    nginx_port_blockers
) >/dev/null 2>&1 || RC=$?
(( RC != 0 )) && ok '其他程序占用仍会被拦下' || bad '外部程序占用未被拦下'

echo '== 10) 二进制升级后：运行中的 Nginx 应 restart 而不是只 reload =='
LOG=$TMP/restart.log; : >"$LOG"
(
    NGINX_BINARY_CHANGED=1
    NGINX_BIN=$TMP/nginx
    nginx_test() { return 0; }
    nginx_port_blockers() { return 0; }
    ws_service_active() { return 0; }
    service_ctl() { echo "svcctl:$1" >>"$LOG"; return 0; }
    service_start_soft() { echo start >>"$LOG"; return 0; }
    rollback_since() { echo rollback >>"$LOG"; }
    die() { echo "die:$*" >>"$LOG"; exit 1; }
    log_info() { :; }; log_warn() { :; }
    _nginx_validate_and_start 0
    echo complete >>"$LOG"
) >/dev/null 2>&1
RC=$?
(( RC == 0 )) && ok '二进制变化时重启分支正常完成' || bad "重启分支失败（rc=$RC）"
has '二进制变化时调用 restart' 'svcctl:restart'
hasnt '二进制变化时不只 reload' 'svcctl:enable-reload'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
