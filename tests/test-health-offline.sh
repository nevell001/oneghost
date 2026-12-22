#!/usr/bin/env bash
# ===========================================================================
# tests/test-health-offline.sh —— 健康检查阈值 / 退出码 / JSON / 告警 / 定时器
# ---------------------------------------------------------------------------
# 锁死几件容易回退的事：
#   1) 退出码：0 正常或告警 / 2 严重（告警写状态文件），跳过项不提升级别；
#   2) 文本与 JSON 的结论一致，JSON 字段可被脚本直接消费；
#   3) 未安装的服务只跳过，不会误报严重；已安装但停掉必须是严重；
#   4) 证书 / 备份 / 磁盘 / 内存阈值边界；
#   5) 异常按检查项推给 notify_send（health-<key>），便于 12h 节流；
#   6) health 只读：不创建日志 / 备份 / 状态目录；
#   7) timer 渲染、启用、关闭与无 systemd 时的降级；CLI / refresh / 卸载 / 补全接线。
#
# 用法：bash tests/test-health-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-health.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ ${2:-} == "${3:-}" ]]; then ok "$1"; else bad "$1（期望 '${3:-}'，实际 '${2:-}'）"; fi; }
has() { case ${2:-} in *"$3"*) ok "$1" ;; *) bad "$1（未出现：$3）" ;; esac; }
hasnt() { case ${2:-} in *"$3"*) bad "$1（不应出现：$3）" ;; *) ok "$1" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/health.sh"

OG_LOG=$TMP/ws.log
: >"$OG_LOG"
OG_ROOT=$TMP/root
CONFIG_FILE=$TMP/versions.conf
mkdir -p "$OG_ROOT/tools" "$TMP/units"
printf '#!/bin/sh\n' >"$OG_ROOT/oneghost"
printf 'HEALTH_SCHEDULE="yes"\n' >"$CONFIG_FILE"
OS_FAMILY=debian
STATE_DIR=$TMP/state
BACKUP_ROOT=$TMP/backups
LOG_DIR=$TMP/log
HEALTH_UNIT_DIR=$TMP/units
NGINX_BIN=$TMP/nginx
printf '#!/bin/sh\n' >"$NGINX_BIN"
chmod +x "$NGINX_BIN"
DRY_RUN=0
HEALTH_SCHEDULE=yes
HEALTH_TIME='*-*-* 07:00:00'
HEALTH_RANDOM_DELAY='15m'
HEALTH_CHECK_PORTS=yes
HEALTH_DISK_WARN=85
HEALTH_DISK_CRIT=95
HEALTH_MEM_WARN=90
HEALTH_MEM_CRIT=98
HEALTH_CERT_WARN_DAYS=14
HEALTH_CERT_CRIT_DAYS=7
HEALTH_BACKUP_WARN_HOURS=36
HEALTH_BACKUP_CRIT_HOURS=72
BACKUP_SCHEDULE=yes
NOTIFY_CHANNELS=none

# ---- 可控接缝 --------------------------------------------------------------
FAKE_ACTIVE=''
FAKE_PORTS=''
FAKE_DISK=40
FAKE_MEM=50
FAKE_CERT_DAYS=60
FAKE_BACKUP_EPOCH=''
FAKE_REBOOT=1
FAKE_DB_INSTALLED=0
FAKE_REDIS_INSTALLED=0
FAKE_PHP_UNITS='php8.4-fpm'
FAKE_LOGROTATE_RULES=''
FAKE_LOGROTATE_BIN=1
FAKE_LOGROTATE_AGE=''
NOTIFY_CALLS=()

has_systemd() { return 0; }
systemctl() { printf '%s\n' "$*" >>"$TMP/systemctl.log"; return 0; }
run_nofail() { "$@" >>"$TMP/run_nofail.log" 2>&1; }
notify_send() { NOTIFY_CALLS+=("$1|$2|${4:-}"); return 0; }

# 所有检查都走这些接缝：测试只改 FAKE_*，不依赖本机真实服务。
install_stubs() {
    _health_unit_exists() { [[ -n ${1:-} ]]; }
    _health_unit_active() { [[ " ${FAKE_ACTIVE:-} " == *" $1 "* ]]; }
    _health_port_listening() { [[ " ${FAKE_PORTS:-} " == *" $1 "* ]]; }
    _health_disk_used_pct() { printf '%s' "$FAKE_DISK"; }
    _health_mem_used_pct() { printf '%s' "$FAKE_MEM"; }
    _health_cert_days() {
        [[ -n ${FAKE_CERT_DAYS:-} ]] || return 1
        printf '%s' "$FAKE_CERT_DAYS"
    }
    _health_backup_latest_epoch() {
        [[ -n ${FAKE_BACKUP_EPOCH:-} ]] || return 1
        printf '%s' "$FAKE_BACKUP_EPOCH"
    }
    _health_reboot_required() { return "$FAKE_REBOOT"; }
    _health_php_units() {
        local u
        for u in ${FAKE_PHP_UNITS:-}; do printf '%s\n' "$u"; done
    }
    db_server_present() { [[ ${FAKE_DB_INSTALLED:-0} == 1 ]]; }
    db_detect_unit() { printf 'mariadb'; }
    redis_present() { [[ ${FAKE_REDIS_INSTALLED:-0} == 1 ]]; }
    redis_unit() { printf 'redis-server'; }
    _health_logrotate_rules() {
        local f
        for f in ${FAKE_LOGROTATE_RULES:-}; do printf '%s\n' "$f"; done
    }
    _health_logrotate_bin() { [[ ${FAKE_LOGROTATE_BIN:-1} == 1 ]]; }
    _health_logrotate_state_age() { [[ -n ${FAKE_LOGROTATE_AGE:-} ]] && printf '%s' "$FAKE_LOGROTATE_AGE"; }
}
install_stubs

reset_env() {
    FAKE_ACTIVE='nginx php8.4-fpm mariadb'
    FAKE_PORTS='80 443'
    FAKE_DISK=40
    FAKE_MEM=50
    FAKE_CERT_DAYS=60
    FAKE_BACKUP_EPOCH=$(( $(date +%s) - 3600 ))
    FAKE_REBOOT=1
    FAKE_DB_INSTALLED=1
    FAKE_REDIS_INSTALLED=0
    FAKE_PHP_UNITS='php8.4-fpm'
    FAKE_LOGROTATE_RULES=''
    FAKE_LOGROTATE_BIN=1
    FAKE_LOGROTATE_AGE=''
    BACKUP_SCHEDULE=yes
    NOTIFY_CHANNELS=none
    NOTIFY_CALLS=()
    HEALTH_CHECK_PORTS=yes
    HEALTH_DISK_WARN=85
    HEALTH_DISK_CRIT=95
    HEALTH_MEM_WARN=90
    HEALTH_MEM_CRIT=98
    HEALTH_CERT_WARN_DAYS=14
    HEALTH_CERT_CRIT_DAYS=7
    HEALTH_BACKUP_WARN_HOURS=36
    HEALTH_BACKUP_CRIT_HOURS=72
    rm -rf "$STATE_DIR" "$BACKUP_ROOT"
    mkdir -p "$STATE_DIR/certs"
    printf 'domain=example.com\nfullchain=%s/fullchain.pem\n' "$TMP" \
        >"$STATE_DIR/certs/example.com"
}

OUT=''
RC=0
# 不用命令替换包住 do_health：那会把 NOTIFY_CALLS 等全局变量留在子 shell。
run_health() {
    local mode=${1:-text} out=$TMP/health.out
    RC=0
    do_health "$mode" >"$out" 2>>"$OG_LOG" || RC=$?
    OUT=$(cat "$out")
}

echo '== 1) 全绿：退出码 0，文本 / JSON 一致 =='
reset_env
run_health text
eq '全部正常时退出码 0' "$RC" '0'
for label in 'Nginx 服务' 'PHP-FPM 服务 php8.4-fpm' '数据库服务' 'HTTP 端口 80' 'HTTPS 端口 443' \
             '磁盘使用' '内存使用' '证书 example.com' '最近备份' '待重启'; do
    has "文本包含 $label" "$OUT" "$label"
done
has 'Nginx 显示 active' "$OUT" 'active（unit=nginx）'
has '结论为正常' "$OUT" '结论：正常（退出码 0）'
hasnt '没有 FAIL' "$OUT" '[FAIL]'
eq '全绿不发送告警' "${#NOTIFY_CALLS[@]}" '0'
run_health json
eq 'JSON 模式退出码 0' "$RC" '0'
has 'JSON status=ok' "$OUT" '"status": "ok"'
has 'JSON exit_code=0' "$OUT" '"exit_code": 0'
has 'JSON 含 checks 数组' "$OUT" '"checks": ['
has 'JSON 含检查项 key' "$OUT" '"key": "service-nginx"'

echo '== 1b) Nginx 临时目录：显式配置、可写、不在只读系统目录 =='
reset_env
NGINX_CONF=$TMP/nginx-tmp.conf
RUN_USER=$(id -un 2>/dev/null || printf root)
mkdir -p "$TMP/ngx-tmp/client_body" "$TMP/ngx-tmp/fastcgi"
printf 'client_body_temp_path %s;\nfastcgi_temp_path %s;\n' \
    "$TMP/ngx-tmp/client_body" "$TMP/ngx-tmp/fastcgi" >"$NGINX_CONF"
run_health text
eq '临时目录正常时退出码 0' "$RC" '0'
has '临时目录检查通过' "$OUT" '[ OK ] Nginx 临时目录'
has '报告目录数量' "$OUT" '2 个目录可写'

# ProtectSystem=full 下 /usr 只读：写成默认的安装前缀路径必须报严重
rmdir "$TMP/ngx-tmp/fastcgi"
run_health text
eq '目录缺失判严重' "$RC" '2'
has '点名缺失目录' "$OUT" '（不存在）'

printf 'fastcgi_temp_path /usr/share;\n' >"$NGINX_CONF"
run_health text
eq '落在 /usr 下判严重' "$RC" '2'
has '点名只读系统目录' "$OUT" '位于只读系统目录'

# 老版本托管配置（没有 *_temp_path）只能告警：仓库模式默认值本身在 /var 下
printf 'worker_processes 1;\n' >"$NGINX_CONF"
run_health text
eq '未显式配置只告警' "$RC" '0'
has '未显式配置提示' "$OUT" '[WARN] Nginx 临时目录'
has '给出重跑建议' "$OUT" '重跑 oneghost'
unset NGINX_CONF RUN_USER

echo '== 1c) 日志轮转：规则 / logrotate / 最近运行 =='
reset_env
FAKE_LOGROTATE_RULES='/etc/logrotate.d/oneghost-core /etc/logrotate.d/oneghost-nginx'
FAKE_LOGROTATE_AGE=3600
run_health text
eq '轮转正常时退出码 0' "$RC" '0'
has '轮转检查通过' "$OUT" '[ OK ] 日志轮转'
has '报告规则数量' "$OUT" '2 份'
has '报告最近运行小时数' "$OUT" '最近运行 1 小时前'

FAKE_LOGROTATE_BIN=0
run_health text
eq '缺少 logrotate 只告警' "$RC" '0'
has '轮转告警' "$OUT" '[WARN] 日志轮转'
has '点名 logrotate' "$OUT" 'logrotate'
has '说明日志会无限增长' "$OUT" '无限增长'

FAKE_LOGROTATE_BIN=1
FAKE_LOGROTATE_AGE=200000
run_health text
eq '轮转超 48h 只告警' "$RC" '0'
has '点名超时阈值' "$OUT" '>48h'

reset_env
run_health text
has '无托管规则时跳过' "$OUT" '[SKIP] 日志轮转'

echo '== 2) 告警：磁盘 90，退出码 0，写状态并按检查项通知 =='
reset_env
FAKE_DISK=90
NOTIFY_CHANNELS=webhook
run_health text
eq '磁盘告警退出码 0' "$RC" '0'
has '文本出现 [WARN]' "$OUT" '[WARN] 磁盘使用'
has '结论为告警但退出码 0' "$OUT" '结论：告警（退出码 0）'
has '状态文件记录告警' "$(cat "$STATE_DIR/state/health-last" 2>/dev/null)" 'HEALTH_LEVEL=warn'
has '状态文件记录退出码 0' "$(cat "$STATE_DIR/state/health-last" 2>/dev/null)" 'HEALTH_EXIT=0'
has '状态文件记录异常项' "$(cat "$STATE_DIR/state/health-last" 2>/dev/null)" 'CHECK=warn|disk|'
eq '发出 1 条告警' "${#NOTIFY_CALLS[@]}" '1'
has '告警级别 WARNING' "${NOTIFY_CALLS[0]:-}" 'WARNING|'
has '告警节流键 health-disk' "${NOTIFY_CALLS[0]:-}" '|health-disk'
run_health json
has 'JSON status=warning' "$OUT" '"status": "warning"'
has 'JSON exit_code=0' "$OUT" '"exit_code": 0'
has 'JSON severity=1' "$OUT" '"severity": 1'

echo '== 3) 严重：已安装服务停掉，退出码 2 =='
reset_env
FAKE_ACTIVE='php8.4-fpm mariadb'
NOTIFY_CHANNELS=webhook
run_health text
eq 'Nginx 停止退出码 2' "$RC" '2'
has '文本出现 Nginx FAIL' "$OUT" '[FAIL] Nginx 服务'
has '给出启动建议' "$OUT" 'systemctl start nginx'
has 'Nginx 未运行时不检查端口' "$OUT" '[SKIP] HTTP 端口 80'
has '结论为严重' "$OUT" '结论：严重（退出码 2）'
has '告警级别 CRITICAL' "${NOTIFY_CALLS[0]:-}" 'CRITICAL|'
has '告警节流键 health-service-nginx' "${NOTIFY_CALLS[0]:-}" '|health-service-nginx'
run_health json
has 'JSON status=critical' "$OUT" '"status": "critical"'

echo '== 4) 缺失服务只跳过，不误报 =='
reset_env
FAKE_DB_INSTALLED=0
FAKE_REDIS_INSTALLED=0
FAKE_PHP_UNITS=''
run_health text
eq '组件未安装时退出码 0' "$RC" '0'
has 'PHP-FPM 跳过' "$OUT" '[SKIP] PHP-FPM 服务：未安装'
has '数据库跳过' "$OUT" '[SKIP] 数据库服务：未安装'
has 'Redis 跳过' "$OUT" '[SKIP] Redis 服务：未安装'
run_health json
has 'JSON 保留 skip 状态' "$OUT" '"status": "skip"'
hasnt '跳过项不产生 critical' "$OUT" '"status": "critical"'

echo '== 5) 证书剩余天数边界 =='
reset_env
FAKE_CERT_DAYS=10
run_health text
eq '证书 10 天为告警' "$RC" '0'
has '证书告警文案' "$OUT" '剩余 10 天（告警阈值 14 天）'
FAKE_CERT_DAYS=5
run_health text
eq '证书 5 天为严重' "$RC" '2'
has '证书严重文案' "$OUT" '剩余 5 天（严重阈值 7 天）'
FAKE_CERT_DAYS=-2
run_health text
eq '证书已过期为严重' "$RC" '2'
has '过期天数如实展示' "$OUT" '剩余 -2 天'
FAKE_CERT_DAYS=''
run_health text
eq '证书不可读只告警' "$RC" '0'
has '证书不可读文案' "$OUT" '无法读取证书到期时间'

echo '== 6) 最近备份：过期 / 从未备份 / 未启用 =='
reset_env
FAKE_BACKUP_EPOCH=$(( $(date +%s) - 100 * 3600 ))
run_health text
eq '备份 100 小时前为严重' "$RC" '2'
has '备份严重文案' "$OUT" '最近一次完整备份在 100 小时前'
FAKE_BACKUP_EPOCH=$(( $(date +%s) - 40 * 3600 ))
run_health text
eq '备份 40 小时前为告警' "$RC" '0'
FAKE_BACKUP_EPOCH=''
run_health text
eq '从未备份只告警' "$RC" '0'
has '从未备份文案' "$OUT" '尚未生成任何完整备份'
BACKUP_SCHEDULE=no
FAKE_BACKUP_EPOCH=''
run_health text
eq '未启用定时备份时退出码 0' "$RC" '0'
has '未启用时跳过' "$OUT" '[SKIP] 最近备份：未启用定时备份'

echo '== 7) 端口 / 内存 / 待重启 =='
reset_env
FAKE_PORTS='80'
run_health text
eq '443 未监听为严重' "$RC" '2'
has '443 未监听文案' "$OUT" '[FAIL] HTTPS 端口 443'
reset_env
HEALTH_CHECK_PORTS=no
run_health text
eq '关闭端口检查时退出码 0' "$RC" '0'
has '80 跳过' "$OUT" '[SKIP] HTTP 端口 80'
reset_env
FAKE_MEM=99
run_health text
eq '内存 99% 为严重' "$RC" '2'
has '内存严重文案' "$OUT" '已用 99%（严重阈值 98%）'
reset_env
FAKE_REBOOT=0
run_health text
eq '待重启只告警' "$RC" '0'
has '待重启文案' "$OUT" '[WARN] 待重启'

echo '== 8) JSON 转义 / 真实备份时间解析 =='
eq 'JSON 转义引号与反斜杠' "$(_health_json_escape 'a"b\c')" 'a\"b\\c'
rm -rf "$BACKUP_ROOT"
mkdir -p "$BACKUP_ROOT/run-old" "$BACKUP_ROOT/run-new" "$BACKUP_ROOT/run-broken"
printf 'BACKUP_CREATED_AT="%s"\n' "$(date -d '2 days ago' -Iseconds)" >"$BACKUP_ROOT/run-old/.backup-meta"
printf 'BACKUP_CREATED_AT="%s"\n' "$(date -d '1 hour ago' -Iseconds)" >"$BACKUP_ROOT/run-new/.backup-meta"
printf 'no meta here\n' >"$BACKUP_ROOT/run-broken/.backup-meta"
# 重新加载模块拿回真实实现（前面的 stub 已覆盖同名函数），验证完再装回接缝。
# shellcheck disable=SC1091
. "$ROOT/lib/health.sh"
epoch=$(_health_backup_latest_epoch)
expected=$(( $(date +%s) - 3600 ))
diff=$(( epoch - expected ))
(( diff < 0 )) && diff=$((-diff))
if (( diff < 120 )); then ok '真实 .backup-meta 取最新一份'; else bad "真实 .backup-meta 取最新一份（差 ${diff}s）"; fi
install_stubs

echo '== 9) 只读：不创建日志 / 备份 / 状态目录 =='
reset_env
LOG_DIR=$TMP/ro-log
BACKUP_ROOT=$TMP/ro-backup
STATE_DIR=$TMP/ro-state
BACKUP_SCHEDULE=no
FAKE_BACKUP_EPOCH=''
NOTIFY_CHANNELS=none
rm -rf "$LOG_DIR" "$BACKUP_ROOT" "$STATE_DIR"
run_health text
eq '只读运行退出码 0' "$RC" '0'
[[ ! -e $LOG_DIR ]] && ok '未创建日志目录' || bad '创建了日志目录'
[[ ! -e $BACKUP_ROOT ]] && ok '未创建备份目录' || bad '创建了备份目录'
[[ ! -e $STATE_DIR ]] && ok '未创建状态目录' || bad '创建了状态目录'
STATE_DIR=$TMP/state
BACKUP_ROOT=$TMP/backups

echo '== 10) timer：渲染 / 启用 / 关闭 / 无 systemd =='
SAFE_DIR=$TMP/units
rm -rf "$SAFE_DIR" "$TMP/systemctl.log"
mkdir -p "$SAFE_DIR"
safe_install() {
    local src=$1 dst=$2
    mkdir -p "$(dirname "$dst")"
    cp -f -- "$src" "$dst"
    return 0
}
HEALTH_SCHEDULE=yes
health_install_schedule >/dev/null 2>&1
eq 'timer 安装返回 0' "$?" '0'
[[ -f $SAFE_DIR/oneghost-health.service ]] && ok '生成 health service' || bad '缺少 health service'
[[ -f $SAFE_DIR/oneghost-health.timer ]] && ok '生成 health timer' || bad '缺少 health timer'
SVC=$(cat "$SAFE_DIR/oneghost-health.service" 2>/dev/null || true)
TMR=$(cat "$SAFE_DIR/oneghost-health.timer" 2>/dev/null || true)
has 'service 调用 health 动作' "$SVC" 'health --config'
has 'service 声明 ONEGHOST_TRUST_UID（systemd 无 SUDO_UID）' "$SVC" 'Environment=ONEGHOST_TRUST_UID='
has 'ExecStart 对入口路径做 systemd 引用' "$SVC" 'ExecStart=/bin/bash "'
has 'service 固定配置路径' "$SVC" '--config '
has 'service 标记托管' "$SVC" 'Managed by oneghost'
has 'service 限制启动超时' "$SVC" 'TimeoutStartSec=300'
has 'service 降低优先级' "$SVC" 'Nice=10'
has 'service 使用 best-effort IO' "$SVC" 'IOSchedulingClass=best-effort'
has 'timer 按配置时间执行' "$TMR" 'OnCalendar=*-*-* 07:00:00'
has 'timer 指定 service' "$TMR" 'Unit=oneghost-health.service'
has '已启用 timer' "$(cat "$TMP/systemctl.log" 2>/dev/null || true)" 'enable --now oneghost-health.timer'

HEALTH_SCHEDULE=no
health_install_schedule >/dev/null 2>&1
eq '关闭定时任务返回 0' "$?" '0'
[[ ! -e $SAFE_DIR/oneghost-health.timer ]] && ok '关闭后删除 timer' || bad '关闭后仍保留 timer'
[[ ! -e $SAFE_DIR/oneghost-health.service ]] && ok '关闭后删除 service' || bad '关闭后仍保留 service'

has_systemd() { return 1; }
HEALTH_SCHEDULE=yes
health_install_schedule >/dev/null 2>&1
eq '无 systemd 时降级返回 0' "$?" '0'
[[ ! -e $SAFE_DIR/oneghost-health.timer ]] && ok '无 systemd 时不写 timer' || bad '无 systemd 时写了 timer'

echo '== 11) 接线检查 =='
SW=$(cat "$ROOT/oneghost" 2>/dev/null || true)
SU=$(cat "$ROOT/lib/selfupdate.sh" 2>/dev/null || true)
UN=$(cat "$ROOT/lib/uninstall.sh" 2>/dev/null || true)
CP=$(cat "$ROOT/tools/oneghost-completion.bash" 2>/dev/null || true)
VC=$(cat "$ROOT/config/versions.conf" 2>/dev/null || true)
has 'CLI 注册 health 动作' "$SW" 'status|health|doctor|slow|logs|top-sites|backup|'
has 'CLI 只读标记包含 health' "$SW" 'status|health|check|version-check|slow|logs|top-sites) OG_READONLY_RUN=1'
has 'CLI 允许普通用户运行 health' "$SW" 'status|health|doctor|check|preflight|config|version-check) return 0'
has 'CLI 分发 health 并传 JSON' "$SW" 'do_health json'
has '模块循环加载 health.sh' "$SW" 'backup health doctor sysbaseline app vhost'
has 'install 维护 health timer' "$SW" 'health_install_schedule'
has 'refresh 维护 health timer' "$SU" 'health_install_schedule'
has '卸载清理 health timer' "$UN" 'oneghost-health'
has '补全包含 health' "$CP" 'health) opts='
has '配置含 HEALTH_SCHEDULE' "$VC" 'HEALTH_SCHEDULE="yes"'
has '配置含证书阈值' "$VC" 'HEALTH_CERT_WARN_DAYS="14"'
has 'README 提及 health' "$(cat "$ROOT/README.md" 2>/dev/null || true)" 'oneghost health'

echo '== 状态一致性自检 =='
# 状态记录是「跳过已完成步骤」的依据；一旦与系统脱节，会出现两种隐蔽故障：
#   记录说装了、实际没有 → 重跑跳过，永远装不上（Debian 13 的 MariaDB 残留）
#   记录说没装、实际装了 → 误判，可能改写别人的配置
hs=$(cat "$ROOT/lib/health.sh")
has '扫描函数存在' "$hs" 'health_check_state_drift_scan()'
has '报告函数存在' "$hs" 'health_print_state_drift()'
has 'health 集成' "$hs" 'health_check_state_drift()'
has '只读、不自动修复' "$hs" '不自动修复'
has '给出处理建议' "$hs" '删除对应状态文件再重跑'
has 'status 里调用' "$(cat "$ROOT/oneghost")" 'health_print_state_drift'

# 行为验证：构造三类漂移，看能否全部检出
_sd=$(mktemp -d); mkdir -p "$_sd/state"
echo 12.3 >"$_sd/state/db-mariadb-12.3"
echo 1.30.7 >"$_sd/state/nginx-1.30.7"
echo /nonexistent/site >"$_sd/state/vhost-gone-root"
_saved=${STATE_DIR:-}
STATE_DIR=$_sd
db_server_present() { return 1; }
mkdir -p "$_sd/empty"
NGINX_PREFIX=$_sd/empty
# 「找不到 nginx 二进制」这条必须真的看不到 nginx：
# _health_nginx_present 先认 $NGINX_BIN（本测试上面把它指向了一个可执行桩），
# 再退到 `command -v nginx`。宿主机装了 nginx（真机几乎必然）就判为存在，
# 于是这条漂移永远检不出来。这里两处一起屏蔽。
NGINX_BIN=''
if [[ ${OG_HEALTH_HOST_NGINX:-0} != 1 ]]; then
    command() {
        if [[ $1 == -v && ${2:-} == nginx ]]; then
            return 1
        fi
        builtin command "$@"
    }
fi
# 真机 /usr/sbin/nginx 存在时，上面的 command 桩挡不住函数里的绝对路径检查；
# 这里直接模拟「找不到 nginx 二进制」，本节只验证状态漂移的检出，不测探测实现。
_health_nginx_present() { return 1; }
health_check_state_drift_scan
if (( HEALTH_STATE_DRIFT >= 3 )); then
    ok "检出 ${HEALTH_STATE_DRIFT} 项漂移（数据库/nginx/站点）"
else
    bad "只检出 ${HEALTH_STATE_DRIFT} 项，期望 >=3"
fi
has '报告含数据库项' "$HEALTH_STATE_DRIFT_TEXT" '找不到数据库服务端'
has '报告含 nginx 项' "$HEALTH_STATE_DRIFT_TEXT" '找不到 nginx 二进制'
has '报告含站点项' "$HEALTH_STATE_DRIFT_TEXT" '该目录已不存在'

# 反向：正常环境不应误报
_ok_sd=$(mktemp -d); mkdir -p "$_ok_sd/state"
STATE_DIR=$_ok_sd
health_check_state_drift_scan
if (( HEALTH_STATE_DRIFT == 0 )); then ok '空状态目录不误报'; else bad "误报 ${HEALTH_STATE_DRIFT} 项"; fi
STATE_DIR=$_saved
rm -rf "$_sd" "$_ok_sd"


echo '== SELinux 检查：数据库 socket 域与站点可写目录 =='
. "$ROOT/lib/syssec.sh"
_saved_wrb=${WEB_ROOT_BASE:-}; _saved_dbs=${DB_SOCKET:-}
WEB_ROOT_BASE=$TMP/wwwroot; mkdir -p "$WEB_ROOT_BASE/site1/wp-content/uploads"
DB_SOCKET=$TMP/mysql.sock; : >"$DB_SOCKET"
# socket 判定走接缝：[[ -S ]] 在测试容器里造不出真 socket（没有 python3 / socat），
# 用普通文件 + 桩函数替代，避免断言空转（实测踩过）。
_health_is_socket() { [[ -e ${1:-} ]]; }
syssec_selinux_state() { printf 'Enforcing'; }
_FAKE_SELINUX_DOM='unconfined_service_t'
ls() {
    local a last=''
    for a in "$@"; do last=$a; done
    case $last in
        *mysql.sock|*/wp-content/uploads) printf 'system_u:object_r:%s:s0 %s\n' "$_FAKE_SELINUX_DOM" "$last" ;;
        *) command ls "$@" ;;
    esac
}
health_reset; health_check_selinux
_sel_text=$(health_print_text 2>&1)
has '检出 unconfined_service_t' "$_sel_text" 'unconfined_service_t'
has '给出 127.0.0.1 建议' "$_sel_text" '127.0.0.1'
has '检出站点可写目录标签不对' "$_sel_text" '站点可写目录'
_FAKE_SELINUX_DOM='httpd_sys_rw_content_t'
health_reset; health_check_selinux
_sel_ok=$(health_print_text 2>&1)
hasnt '标签正确时不提 unconfined' "$_sel_ok" 'unconfined_service_t'
has '标签正确时报 ok' "$_sel_ok" '可写子目录标签正确'
syssec_selinux_state() { printf 'Permissive'; }
health_reset; health_check_selinux
_sel_skip=$(health_print_text 2>&1)
has 'Permissive 时跳过' "$_sel_skip" '未启用'

echo '== SELinux AVC 只统计近期，并按类型合并 =='
# 按「今天」统计会把已修好的历史拒绝一直报出来（真机实测 238 条），
# 用户无法判断问题是「还在发生」还是「早就修好」。改为 -ts recent 并按
# comm/tclass 合并，让同一原因一目了然。
_avc_src=$(sed -n '/^_health_selinux_avc_summary()/,/^}$/p' "$ROOT/lib/health.sh")
has '用 recent 窗口' "$_avc_src" '-ts recent'
hasnt '不再按 today 统计' "$_avc_src" '-ts today'
has '按 comm 合并' "$_avc_src" 'comm'
has '按 tclass 合并' "$_avc_src" 'tclass'

# 函数本身：喂一段假的 ausearch 输出，检查聚合结果
ausearch() {
    cat <<'AVC'
type=AVC msg=audit(1:1): avc:  denied  { connectto } for  pid=1 comm="php-fpm" path="/var/lib/mysql/mysql.sock" tclass=unix_stream_socket
type=AVC msg=audit(1:2): avc:  denied  { connectto } for  pid=2 comm="php-fpm" path="/var/lib/mysql/mysql.sock" tclass=unix_stream_socket
type=AVC msg=audit(1:3): avc:  denied  { write } for  pid=3 comm="nginx" path="/data/wwwroot/x" tclass=dir
AVC
}
_avc=$( _health_selinux_avc_summary )
eq 'AVC 总数' "$(printf '%s\n' "$_avc" | head -n1)" '3'
has 'php-fpm 合并为 2' "$_avc" 'php-fpm/unix_stream_socket:2'
has 'nginx 单独 1' "$_avc" 'nginx/dir:1'
unset -f ausearch

# 没有拒绝时应返回 0，且 health 报 ok
ausearch() { return 1; }
eq '无拒绝时总数为 0' "$( _health_selinux_avc_summary | head -n1 )" '0'
unset -f ausearch

echo '== SELinux AVC 修复建议 =='
# 真实场景：WordPress loopback 被 http_port_t 拦下，用户需要知道怎么修。
_avcbin=$TMP/avcbin; mkdir -p "$_avcbin"
cat >"$_avcbin/ausearch" <<'EOF'
#!/bin/sh
cat <<'AVC'
type=AVC msg=audit(1:1): avc:  denied  { name_connect } for  pid=1 comm="php-fpm" dest=80 scontext=system_u:system_r:httpd_t:s0 tcontext=system_u:object_r:http_port_t:s0 tclass=tcp_socket permissive=0
type=AVC msg=audit(1:2): avc:  denied  { name_connect } for  pid=2 comm="php-fpm" dest=80 scontext=system_u:system_r:httpd_t:s0 tcontext=system_u:object_r:http_port_t:s0 tclass=tcp_socket permissive=0
AVC
EOF
chmod +x "$_avcbin/ausearch"
_saved_path=$PATH; PATH=$_avcbin:$PATH
_avc_sum=$(_health_selinux_avc_summary)
eq 'AVC 计数为 2' "$(printf '%s\n' "$_avc_sum" | head -n1)" '2'
has '给出 cls 行' "$_avc_sum" 'cls	php-fpm/tcp_socket:2'
has '给出 sig 行（name_connect+http_port_t+80）' "$_avc_sum" 'sig	name_connect|http_port_t|80:2'

# 真机的 httpd_can_network_connect 可能已开启（之前 setsebool 过）：
# 这里要验的是「未开启时给 setsebool 建议」这一分支，显式把布尔值桩成 off。
getsebool() { printf '%s --> off\n' "${1:-}"; }
syssec_selinux_state() { printf 'Enforcing'; }
_health_is_socket() { [[ -e ${1:-} ]]; }
health_reset; health_check_selinux
_hint_text=$(health_print_text 2>&1)
has '给出 setsebool 建议' "$_hint_text" 'httpd_can_network_connect on'
has '说明是 loopback' "$_hint_text" 'loopback'

PATH=$_saved_path
rm -rf "$_avcbin"

echo '== SELinux 建议按当前状态切换 =='
# 真机踩到：用户已 setsebool，旧拒绝还在窗口里，告警继续教人 setsebool。
_avcbin2=$TMP/avcbin2; mkdir -p "$_avcbin2"
cat >"$_avcbin2/ausearch" <<'EOF'
#!/bin/sh
echo 'type=AVC msg=audit(1:1): avc:  denied  { name_connect } for  pid=1 comm="php-fpm" dest=80 scontext=system_u:system_r:httpd_t:s0 tcontext=system_u:object_r:http_port_t:s0 tclass=tcp_socket permissive=0'
EOF
chmod +x "$_avcbin2/ausearch"
_saved_path2=$PATH; PATH=$_avcbin2:$PATH
syssec_selinux_state() { printf 'Enforcing'; }
_health_is_socket() { [[ -e ${1:-} ]]; }

# 布尔值未开启：应建议 setsebool
getsebool() { printf '%s --> off\n' "${1:-}"; }
health_reset; health_check_selinux
_h_off=$(health_print_text 2>&1)
has '未开启时建议 setsebool' "$_h_off" 'setsebool -P httpd_can_network_connect on'
has '未开启时给 audit2allow 生产方案' "$_h_off" 'audit2allow'

# 布尔值已开启：不应再教用户 setsebool，而是说明旧记录会过期
getsebool() { printf '%s --> on\n' "${1:-}"; }
health_reset; health_check_selinux
_h_on=$(health_print_text 2>&1)
has '已开启时说明是旧记录' "$_h_on" '已开启'
has '已开启时提示自动消失' "$_h_on" '自动消失'
hasnt '已开启时不再教 setsebool' "$_h_on" 'sudo setsebool'

unset -f getsebool
PATH=$_saved_path2
rm -rf "$_avcbin2"
unset -f ls syssec_selinux_state
WEB_ROOT_BASE=$_saved_wrb; DB_SOCKET=$_saved_dbs
rm -rf "$TMP/wwwroot" 2>/dev/null || true

echo '== 大版本升级方式提示 =='
# 用户手动 dnf update 时，仓库若有下一个大版本会被直接跨过去；
# health 不查仓库（保持本地只读），只把规则说出来。
db_installed_version() { printf '12.3.4'; }
# PHP 版本走 php -v：用 PATH 上的桩，避免依赖宿主机是否装了 PHP
_phpfake=$TMP/phpfake; mkdir -p "$_phpfake"
printf '#!/bin/sh
echo "PHP 8.5.13 (cli) (built: x) (NTS)"
' >"$_phpfake/php"
chmod +x "$_phpfake/php"
_saved_path3=$PATH; PATH=$_phpfake:$PATH
health_reset; health_check_major_upgrade_policy
_mp=$(health_print_text 2>&1)
has '提示数据库已装版本' "$_mp" 'MariaDB/MySQL 12.3.4'
has '指向 db-upgrade' "$_mp" 'db-upgrade'
has '指向 install --with php' "$_mp" 'install --with php'
has '劝阻直接包管理器升级' "$_mp" '不要直接 dnf update'
has '给出按仓库判断的工具' "$_mp" 'check-versions.sh'
has '不提升告警级别' "$_mp" '[ OK ]'

# 没有数据库 / PHP 时跳过，不误报
# 没有组件时跳过：让探测返回空（unset 不够——health.sh 被 source 时可能已定义真实函数）
db_installed_version() { return 1; }; postgresql_installed_version() { return 1; }
_php2=$TMP/nophp; mkdir -p "$_php2"
# 宿主机 /usr/bin/php 真的存在时（PHP 8.6 已装），仅把 PATH 换成 /usr/bin 也还会找到它：
# 放一个失败桩顶在前面，让 `command -v php` 是它、`php -v` 拿不到版本 → 才能走到
# 「未检测到数据库 / PHP」的跳过分支。
printf '#!/bin/sh\nexit 1\n' >"$_php2/php"; chmod +x "$_php2/php"
PATH=$_php2:/usr/bin:/bin
health_reset; health_check_major_upgrade_policy
_mp2=$(health_print_text 2>&1)
has '无组件时跳过' "$_mp2" '未检测到数据库 / PHP'
printf '\nPASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
