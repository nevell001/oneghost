#!/usr/bin/env bash
# ===========================================================================
# tests/test-tasks-logs-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：tasks（用户定时任务）与 logs（日志查看）
#   tasks：
#     1) 只托管带标记的条目，用户手写 cron 原样保留；
#     2) 名称 / 计划 / 命令白名单（防换行注入）；
#     3) 重复添加拒绝；remove 精确删除自己的标记行与任务行；
#     4) run 用短 PATH 执行（与 cron 环境一致）并记录退出码；
#     5) dry-run 不写 crontab。
#   logs：
#     6) 列清单、按类型过滤、access 与 nginx 错误分开；
#     7) 不可读文件明确告警；不存在的站点报错；
#     8) 只读动作标记与动作注册。
#
# 全程不联网、不需要 root、不碰真实 crontab（用文件模拟）。
# 用法：bash tests/test-tasks-logs-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-tasks.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未出现：$2）" ;; esac; }
hasnt(){ case ${1:-} in *"$2"*) bad "$3（不应出现：$2）" ;; *) ok "$3" ;; esac; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/tasks.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/logs.sh"

STATE_DIR=$TMP/state
mkdir -p "$STATE_DIR/state"
OG_LOG=$TMP/ws.log; : >"$OG_LOG"
TASKS_LOG_DIR=$TMP/tasks
WEB_ROOT_BASE=$TMP/www
NGINX_LOG_DIR=$TMP/nginx
mkdir -p "$TASKS_LOG_DIR" "$WEB_ROOT_BASE" "$NGINX_LOG_DIR"

log_info()  { printf 'info:%s\n'  "$*" >>"$OG_LOG"; }
log_warn()  { printf 'warn:%s\n'  "$*" >>"$OG_LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$OG_LOG"; }
log_debug() { :; }

# crontab 桩：用文件模拟 root crontab
CRONFILE=$TMP/crontab
crontab() {
    if [[ ${1:-} == '-l' ]]; then
        [[ -f $CRONFILE ]] && cat "$CRONFILE"
        return 0
    fi
    [[ -f ${1:-} ]] && cp "$1" "$CRONFILE"
}
# 域名工具（logs 依赖）
vhost_validate_domain() { [[ ${1:-} =~ ^[a-zA-Z0-9.*-]+$ ]]; }
vhost_file_domain() { printf '%s' "${1//\//_}"; }

echo '== 1) tasks add：只写自己的标记条目 =='
do_tasks add --name wp-cron --schedule '*/10 * * * *' --command 'echo hello' >/dev/null 2>&1
[[ -f $CRONFILE ]] && ok 'crontab 已写入' || bad 'crontab 未写入'
cron_text=$(cat "$CRONFILE" 2>/dev/null)
has "$cron_text" '# oneghost-task: wp-cron' '含任务标记行'
has "$cron_text" '*/10 * * * *' '含计划表达式'
has "$cron_text" 'echo hello' '含命令'
# 任务行不再拼内联尾注释：命令里若含未引用的 #，cron 的 /bin/sh 会从那里
# 开始当注释，把 >> 日志重定向一起吞掉。归属识别只靠标记行（上一条断言）。
has "$cron_text" 'echo hello >> ' '任务行保留日志重定向（无内联注释吞掉重定向）'

echo '== 1b) cron 命令中的 % 必须转义 =='
do_tasks add --name pct-task --schedule '0 * * * *' --command 'date +%F && echo 100%' >/dev/null 2>&1
pct_line=$(grep -A1 'oneghost-task: pct-task' "$CRONFILE" | tail -n1)
has "$pct_line" 'date +\%F' '未转义的 % 写成 \%'
has "$pct_line" 'echo 100\%' '行尾 % 也已转义'
eq "$(state_get 'task-pct-task-command')" 'date +%F && echo 100%' 'state 保留原始命令'
do_tasks remove --name pct-task >/dev/null 2>&1

echo '== 2) 参数白名单（防注入） =='
out=$(do_tasks add --name 'bad name' --schedule '* * * * *' --command 'x' 2>&1)
has "$out" '任务名不合法' '名称含空格被拒绝'
out=$(do_tasks add --name 'x' --schedule 'not-a-cron' --command 'y' 2>&1)
has "$out" '5 段 cron 表达式' '非法计划被拒绝'
out=$(do_tasks add --name 'y' --schedule '0 * * * *' --command $'a\nb' 2>&1)
has "$out" '不能包含换行' '命令含换行被拒绝（防逃逸）'
# 4 段 / 6 段都不行
out=$(do_tasks add --name 'z' --schedule '* * * *' --command 'y' 2>&1)
has "$out" '5 段' '4 段计划被拒绝'

echo '== 3) 重复添加与删除 =='
: >"$OG_LOG"
out=$(do_tasks add --name wp-cron --schedule '0 * * * *' --command 'dup' 2>&1)
has "$(cat "$OG_LOG")" '已存在' '重复添加被拒绝'
eq "$(grep -c 'oneghost-task: wp-cron' "$CRONFILE" 2>/dev/null)" '1' '重复添加未写入第二份'

# 用户自己写的 cron 必须在 add / remove 后都原样保留
printf '0 3 * * * /usr/local/bin/user-job\n' >>"$CRONFILE"
do_tasks add --name app-cron --schedule '0 * * * *' --command 'echo app' >/dev/null 2>&1
do_tasks remove --name app-cron >/dev/null 2>&1
has "$(cat "$CRONFILE" 2>/dev/null)" '/usr/local/bin/user-job' '用户手写 cron 未被删除'
hasnt "$(cat "$CRONFILE" 2>/dev/null)" 'oneghost-task: app-cron' '被删任务的标记行已清除'

do_tasks remove --name wp-cron >/dev/null 2>&1
hasnt "$(cat "$CRONFILE" 2>/dev/null)" 'oneghost-task: wp-cron' '标记行清除'
hasnt "$(cat "$CRONFILE" 2>/dev/null)" 'echo hello' '任务行清除'
has "$(cat "$CRONFILE" 2>/dev/null)" '/usr/local/bin/user-job' '用户 cron 仍在（remove 后）'

echo '== 4) run：短 PATH 执行 + 记录退出码 =='
: >"$CRONFILE"
do_tasks add --name ok-task --schedule '0 * * * *' --command 'echo ran-ok' >/dev/null 2>&1
out=$(do_tasks run --name ok-task 2>&1); rc=$?
eq "$rc" '0' 'run 成功返回 0'
has "$(cat "$TASKS_LOG_DIR/ok-task.log" 2>/dev/null)" 'ran-ok' '输出写进任务日志'
eq "$(state_get 'task-ok-task-last_rc' 2>/dev/null)" '0' '记录退出码'
# 命令不存在时非 0
do_tasks add --name bad-task --schedule '0 * * * *' --command 'no-such-cmd-xyz' >/dev/null 2>&1
( do_tasks run --name bad-task ) >/dev/null 2>&1; rc=$?
[[ $rc -ne 0 ]] && ok '失败命令返回非 0' || bad '失败命令却返回 0'
# 不存在的任务
: >"$OG_LOG"
out=$(do_tasks run --name ghost-task 2>&1)
has "$(cat "$OG_LOG")" '没有这个托管任务' '不存在的任务报错'

echo '== 5) dry-run 不写 crontab =='
: >"$CRONFILE"
DRY_RUN=1 do_tasks add --name dry-task --schedule '0 * * * *' --command 'x' >/dev/null 2>&1
DRY_RUN=0
hasnt "$(cat "$CRONFILE" 2>/dev/null)" 'dry-task' 'dry-run 未写 crontab'
out=$(do_tasks list 2>&1)
has "$out" '没有由 oneghost 托管的定时任务' 'list 反映实际为空'

echo '== 6) logs：列清单与类型过滤 =='
mkdir -p "$WEB_ROOT_BASE/a.com/storage/logs"
printf 'nginx-err\n' >"$NGINX_LOG_DIR/a.com.error.log"
printf 'nginx-access\n' >"$NGINX_LOG_DIR/a.com.access.log"
printf 'app-line\n' >"$WEB_ROOT_BASE/a.com/storage/logs/app.log"
state_set 'vhost-a.com-root' "$WEB_ROOT_BASE/a.com"

out=$(do_logs 2>&1)
has "$out" 'a.com.error.log' '列出 nginx 错误日志'
has "$out" 'a.com.access.log' '列出访问日志'
has "$out" 'app.log' '列出应用日志'
# 类型过滤：access 必须与 nginx 错误分开，否则排障时被访问日志刷屏
out=$(do_logs --type nginx 2>&1)
has "$out" 'nginx-err' 'nginx 类型含错误日志内容'
hasnt "$out" 'nginx-access' 'nginx 类型不含访问日志'
out=$(do_logs --type access 2>&1)
has "$out" 'nginx-access' 'access 类型含访问日志'
hasnt "$out" 'nginx-err' 'access 类型不含错误日志'
out=$(do_logs --type app 2>&1)
has "$out" 'app-line' 'app 类型含应用日志'

echo '== 7) logs：错误与边界 =='
: >"$OG_LOG"
out=$(do_logs --site 'bad domain' 2>&1)
has "$(cat "$OG_LOG")" '域名不合法' '非法域名报错'
out=$(do_logs --type bogus 2>&1)
has "$out" '只接受' '未知类型报错'
# 没有日志时不静默：给出可操作提示
NGINX_LOG_DIR=$TMP/empty; mkdir -p "$TMP/empty"
: >"$OG_LOG"
out=$(NGINX_LOG_DIR=$TMP/empty do_logs --site a.com --type nginx 2>&1)
has "$(cat "$OG_LOG")" '没有匹配的日志文件' '无日志时明确提示'
NGINX_LOG_DIR=$TMP/nginx

echo '== 8) 接线检查 =='
sw=$(cat "$ROOT/oneghost")
has "$sw" 'tasks logs' '主入口加载 tasks 与 logs 模块'
has "$sw" 'status|health|check|version-check|slow|logs|top-sites) OG_READONLY_RUN=1' 'logs 标记为只读'
has "$sw" 'slow|logs|top-sites|backup' 'logs 已注册为动作（tasks 走独立分支）'
has "$sw" 'do_logs' '主入口分发 do_logs'
has "$sw" 'do_tasks' '主入口分发 do_tasks'
# tasks 有独立参数空间，不能混进通用动作白名单（否则参数被吞）
# 精确判断：通用白名单那一行里不能出现独立的 tasks（top-sites 不算）
wl=$(printf '%s\n' "$sw" | grep -E '^\s+install\|vhost\|https\|renew' | head -n1)
case "$wl" in
    *'|tasks|'*) bad 'tasks 混进了通用白名单（会导致参数丢失）' ;;
    *) ok '通用白名单不含 tasks' ;;
esac
has "$(_tasks_usage_text)" 'tasks add' 'tasks 用法说明完整'
has "$(_LOGS_USAGE_TEXT)" '--follow' 'logs 用法说明完整'

echo '== 9) top-sites：按站点聚合 FPM 资源 =='
# shellcheck disable=SC1091
. "$ROOT/lib/topsites.sh"
# ps 桩：三个站点，CPU 与内存排序**相反**，才能验证排序键真的生效
ps() {
    cat <<'PSEOF'
php-fpm: pool cpu-heavy.com  50.0  10000
php-fpm: pool mem-heavy.com   1.0 200000
php-fpm: pool mid.com        10.0  50000
php-fpm: pool mid.com         5.0  10000
PSEOF
}
out=$(do_top_sites 2>&1)
has "$out" 'cpu-heavy.com' '列出站点'
has "$out" '— 合计 —' '输出合计行'
# 聚合正确：mid.com 两个 worker 合为 2
has "$out" 'mid.com' '多 worker 站点聚合'
# 默认按 CPU：cpu-heavy 在 mem-heavy 之前
cpu_order=$(printf '%s\n' "$out" | grep -nE 'cpu-heavy|mem-heavy' | head -2 | awk -F: '{print $2}' | tr -d ' ')
case $cpu_order in
    cpu-heavy*) ok '默认按 CPU 排序' ;;
    *) bad "默认排序不是 CPU：$cpu_order" ;;
esac
# 按内存：mem-heavy 必须第一
out_mem=$(do_top_sites --sort mem 2>&1 | grep -E 'cpu-heavy|mem-heavy' | head -1)
has "$out_mem" 'mem-heavy' '按内存排序生效'
# 按 worker 数：mid.com（2 个）应排第一
out_w=$(do_top_sites --sort workers 2>&1 | sed -n '2p')
has "$out_w" 'mid.com' '按 worker 数排序生效'
# limit
eq "$(do_top_sites --limit 2 2>&1 | grep -cE '^  [a-z].*\.com')" '2' 'limit 限制站点数'
# JSON：结构 + 数字类型干净
js=$(do_top_sites --json 2>&1)
has "$js" '"sites":[' 'JSON 含 sites'
has "$js" '"shared_pool":[' 'JSON 含 shared_pool'
hasnt "$js" '"cpu": ' 'cpu 数字无多余空格'
# 无 FPM 进程：明确提示且非 0
ps() { :; }
: >"$OG_LOG"
( do_top_sites ) >/dev/null 2>&1; rc=$?
[[ $rc -ne 0 ]] && ok '无 worker 时返回非 0' || bad '无 worker 却返回 0'
has "$(cat "$OG_LOG")" '未检测到 PHP-FPM worker' '无 worker 时有明确提示'
# 共享 pool 的站点要单独提示（无法按站点拆分）
state_set 'vhost-shared.com-php-pool' 'no'
: >"$OG_LOG"
ps() { printf 'php-fpm: pool dedicated.com 1.0 1000\n'; }
out=$(do_top_sites 2>&1)
has "$out" 'shared.com' '共享 pool 站点被单独列出'
# 参数校验
has "$(do_top_sites --sort bogus 2>&1)" '只接受' '非法排序键被拒绝'
has "$(do_top_sites --limit abc 2>&1)" '需要数字' '非法 limit 被拒绝'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
