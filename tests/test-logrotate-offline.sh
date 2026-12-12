#!/usr/bin/env bash
# ===========================================================================
# tests/test-logrotate-offline.sh —— 统一日志轮转规则
# ---------------------------------------------------------------------------
# 1) core 规则覆盖 oneghost 日志 / 数据库慢日志；PHP-FPM pool 日志拆到
#    独立的 /etc/logrotate.d/oneghost-php-fpm（RHEL 发行版自带 php-fpm 规则
#    时与之重叠会 duplicate log entry，必须分开）；
# 2) dry-run 零写入；
# 3) DB 慢日志模板与安装 / refresh 接线。
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-logrotate.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ ${2:-} == "${3:-}" ]]; then ok "$1"; else bad "$1（期望 '${3:-}'，实际 '${2:-}'）"; fi; }
has() { case ${3:-} in *"$2"*) ok "$1" ;; *) bad "$1（未出现：$2）" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"

OG_TPL_DIR=$ROOT/templates
OG_LOG=$TMP/ws.log; : >"$OG_LOG"
LOG_DIR=$TMP/log/oneghost
RUN_USER=www-data
RUN_GROUP=www-data
DB_SLOW_LOG_FILE=$TMP/log/db-slow.log
DRY_RUN=0
SAFE_LOG=$TMP/safe-install.log; : >"$SAFE_LOG"
SAFE_DIR=$TMP/safe; mkdir -p "$SAFE_DIR"
safe_install() {
    local dst=$2 out
    out="$SAFE_DIR/${dst#/}"
    mkdir -p "$(dirname "$out")"
    cp -f -- "$1" "$out"
    printf '%s\t%s\n' "$out" "$dst" >>"$SAFE_LOG"
    return 0
}

echo '== 1) 渲染并安装统一的轮转规则 =='
# 隔离宿主发行版自带的 /etc/logrotate.d/php-fpm（Rocky/Remi 上确实存在，
# 会让「拆分写 oneghost-php-fpm」这条被正确跳过，测试却误判为没写）。
LOG_ROTATE_DISTRO_DIR=$TMP/distro-logrotate
mkdir -p "$LOG_ROTATE_DISTRO_DIR"
ws_logrotate_install
eq '安装返回 0' "$?" '0'
has '写入 oneghost-core' '/etc/logrotate.d/oneghost-core' "$(cat "$SAFE_LOG")"
conf=$(awk -F'\t' '$2=="/etc/logrotate.d/oneghost-core"{print $1; exit}' "$SAFE_LOG")
text=$(cat "$conf" 2>/dev/null || true)
has '覆盖 oneghost 日志' "$LOG_DIR/oneghost-*.log" "$text"
has '覆盖慢查询日志' "$DB_SLOW_LOG_FILE" "$text"
has '脚本日志保留 30 天' 'rotate 30' "$text"
has 'DB 日志保留 8 份' 'rotate 8' "$text"
has '使用 copytruncate 避免 reload' 'copytruncate' "$text"
has '文件名不存在时不报错' 'missingok' "$text"
has '脚本日志说明丢行风险' 'copytruncate 在截断瞬间可能丢行' "$text"
has '慢日志说明丢行风险' '轮转瞬间可能丢少量慢查询行' "$text"
eq '脚本写一个文件即可' "$(grep -Fc '/etc/logrotate.d/oneghost-core' "$SAFE_LOG")" '1'
has '覆盖托管任务日志' "$LOG_DIR/tasks/*.log" "$text"
has '脚本/任务日志默认保留 30 天' 'rotate 30' "$text"
has '脚本/任务日志默认 maxage 30 天' 'maxage 30' "$text"
db_block=$(awk '/db-slow\.log \{/{f=1} f{print} f&&/^\}/{exit}' "$conf")
has 'DB 慢日志默认 maxage 56 天' 'maxage 56' "$db_block"

echo '== 1a) PHP-FPM pool 日志拆到 oneghost-php-fpm =='
pfconf=$(awk -F'\t' '$2=="/etc/logrotate.d/oneghost-php-fpm"{print $1; exit}' "$SAFE_LOG")
if [[ -n $pfconf ]]; then
    ok '拆分写入 oneghost-php-fpm（与发行版规则解耦）'
else
    bad '未写入 /etc/logrotate.d/oneghost-php-fpm'
    pfconf=/dev/null
fi
pftext=$(cat "$pfconf" 2>/dev/null || true)
has '覆盖 FPM pool 日志' '/var/log/php-fpm/*.log' "$pftext"
has 'FPM 日志创建属主正确' "create 0640 $RUN_USER $RUN_GROUP" "$pftext"
has 'FPM 配 su（目录属主非 root）' "su $RUN_USER $RUN_GROUP" "$pftext"
fpm_block=$(awk '/^\/var\/log\/php-fpm\/\*\.log \{/{f=1} f{print} f&&/^\}/{exit}' "$pfconf")
has 'FPM 使用 SIGUSR1 reopen' 'kill -USR1' "$fpm_block"
if grep -q 'copytruncate' <<<"$fpm_block"; then
    bad 'FPM 块仍使用 copytruncate'
else
    ok 'FPM 块不再使用 copytruncate'
fi
has 'FPM 默认 8 份（8 周）' 'rotate 8' "$fpm_block"
has 'FPM 默认 maxage 56 天' 'maxage 56' "$fpm_block"

echo '== 1b) LOG_KEEP_DAYS 覆盖：rotate 与 maxage 同时生效 =='
LOG_KEEP_DAYS=90
ws_logrotate_install
conf=$(awk -F'\t' '$2=="/etc/logrotate.d/oneghost-core"{print $1; exit}' "$SAFE_LOG")
text=$(cat "$conf")
has '脚本/任务日志 90 天 rotate' 'rotate 90' "$text"
has '脚本/任务日志 maxage 90' 'maxage 90' "$text"
has '周轮转按 90 天折算 13 份' 'rotate 13' "$text"
pfconf=$(awk -F'\t' '$2=="/etc/logrotate.d/oneghost-php-fpm"{print $1; exit}' "$SAFE_LOG")
fpm_block=$(awk '/^\/var\/log\/php-fpm\/\*\.log \{/{f=1} f{print} f&&/^\}/{exit}' "$pfconf")
has 'FPM 保留跟随 LOG_KEEP_DAYS' 'rotate 13' "$fpm_block"
has 'FPM maxage 90' 'maxage 90' "$fpm_block"
LOG_KEEP_DAYS=auto
eq 'auto → 脚本默认 30 天' "$(_log_keep_days 30 auto)" '30'
eq '显式 90 → 90 天' "$(_log_keep_days 30 90)" '90'
eq '非法值回落默认天数' "$(_log_keep_days 30 ninety)" '30'

echo '== 1c) Nginx 保留天数独立可配 =='
eq 'auto → Nginx 14 天' "$(_log_keep_days 14 auto NGINX_LOG_KEEP_DAYS)" '14'
eq '显式 90 → Nginx 90 天' "$(_log_keep_days 14 90 NGINX_LOG_KEEP_DAYS)" '90'
NGXKEEP=$TMP/nginx-logrotate.conf
render_tpl "$OG_TPL_DIR/nginx-logrotate.tpl" "$NGXKEEP" \
    'NGINX_LOG_DIR=/var/log/nginx' 'RUN_USER=www' 'RUN_GROUP=www' \
    'NGINX_ROTATE=90' 'NGINX_MAXAGE=90'
NGXT=$(cat "$NGXKEEP")
has 'Nginx 模板 rotate 可配' 'rotate 90' "$NGXT"
has 'Nginx 模板 maxage 可配' 'maxage 90' "$NGXT"
has 'nginx_configure 传入 NGINX_ROTATE' 'NGINX_ROTATE=' "$(cat "$ROOT/lib/nginx.sh")"
has '配置提供 LOG_KEEP_DAYS' 'LOG_KEEP_DAYS="auto"' "$(cat "$ROOT/config/versions.conf")"
has '配置提供 NGINX_LOG_KEEP_DAYS' 'NGINX_LOG_KEEP_DAYS="auto"' "$(cat "$ROOT/config/versions.conf")"

echo '== 2) dry-run 不写系统配置 =='
: >"$SAFE_LOG"
DRY_RUN=1
ws_logrotate_install >/dev/null 2>&1
eq 'dry-run 返回 0' "$?" '0'
[[ ! -s $SAFE_LOG ]] && ok 'dry-run 零写入' || bad 'dry-run 写了配置'
DRY_RUN=0

echo '== 3) 模板与安装 / refresh 接线 =='
has 'DB 模板显式慢日志路径' 'slow_query_log_file = {{DB_SLOW_LOG_FILE}}' \
    "$(cat "$ROOT/templates/db-tuning.cnf.tpl")"
has 'db_configure 渲染慢日志路径' 'DB_SLOW_LOG_FILE=$slow_log' "$(cat "$ROOT/lib/db.sh")"
has '安装流程写入轮转规则' 'ws_logrotate_install' "$(cat "$ROOT/oneghost")"
has 'refresh 写入轮转规则' 'ws_logrotate_install' "$(cat "$ROOT/lib/selfupdate.sh")"
has '卸载清理轮转规则' '/etc/logrotate.d/oneghost-core' "$(cat "$ROOT/lib/uninstall.sh")"

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
