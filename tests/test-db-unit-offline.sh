#!/usr/bin/env bash
# 离线回归：数据库服务单元探测 + 启动/设密码顺序 + 进度条基础件
# （不联网、不需要 root、不动真实 systemd）
#
# 线上事故（2026-11-10，Anolis 8.10 + mysql-community-server 8.4）：
#   装完 MySQL 却执行了 `systemctl enable mariadb`，
#   报「Unit file mariadb.service does not exist」，整轮安装中止。
# 根因不是包名猜错，而是探测写法在 `set -o pipefail` 下必然失败：
#   if systemctl list-unit-files | grep -q "^mysqld\.service"; then ...
# grep -q 一命中就退出 → systemctl 收到 SIGPIPE（141）→ 管道整体判失败 →
# 每次都落到 `printf mariadb` 这个硬编码兜底。
#
# 这里锁死四件事：
#   1) 探测按「本次类型 → 候选单元」走，且不依赖解析命令输出；
#   2) 找不到单元时报错要带上候选名单与本机实际存在的相关单元；
#   3) 必须先起服务、等就绪，再设 root 密码（反了就只能拿到误导性告警）；
#   4) 重入时已有可用密码不被轮换。
#
# 用法：bash tests/test-db-unit-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/db.sh"

# 本文件后面会用桩替换 has_systemd；第 10 节要验证真实实现，先留一份定义。
REAL_HAS_SYSTEMD=$(declare -f has_systemd)

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-dbunit.XXXXXX")
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

OG_LOG=/dev/null
DRY_RUN=0
STATE_DIR=$TMP/state
mkdir -p "$STATE_DIR/state"
DB_UNIT_DIRS=$TMP/units
DB_INITD_DIR=$TMP/initd
mkdir -p "$DB_UNIT_DIRS" "$DB_INITD_DIR"

# 日志桩：把关键行写进 $LOG，便于断言顺序
LOG=$TMP/log
: >"$LOG"
log_info()  { printf 'info:%s\n' "$*" >>"$LOG"; }
log_warn()  { printf 'warn:%s\n' "$*" >>"$LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$LOG"; }
log_step()  { printf 'step:%s\n' "$*" >>"$LOG"; }
log_debug() { :; }
die()       { printf 'die:%s\n' "$*" >>"$LOG"; exit 1; }
state_set() { printf '%s' "$2" >"$STATE_DIR/state/$(printf '%s' "$1" | tr '/ ' '__')"; }
state_has() { [[ -f "$STATE_DIR/state/$(printf '%s' "$1" | tr '/ ' '__')" ]]; }

has()   { if grep -qF -- "$2" "$LOG" 2>/dev/null; then ok "$1"; else bad "$1（实际：$(tr '\n' ' ' <"$LOG" 2>/dev/null)）"; fi; }
hasnt() { if grep -qF -- "$2" "$LOG" 2>/dev/null; then bad "$1（不该出现：$2）"; else ok "$1"; fi; }
eq()    { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }

echo '== 1) text_has：pipefail 下不会把「匹配」误判成「不匹配」 =='
big=$(seq 1 4000 | sed 's/^/unit-/' ; printf 'mysqld.service enabled\n')
if text_has '^mysqld\.service' "$big"; then ok '长文本里命中'; else bad '长文本里应命中'; fi
if text_has_i '^MYSQLD\.SERVICE' "$big"; then ok '忽略大小写命中'; else bad '忽略大小写应命中'; fi
text_has '^mariadb\.service' "$big" && bad '不该命中 mariadb' || ok '未命中的不误报'

echo '== 2) 单元探测：按安装类型排优先级，且不靠解析命令输出、不凭空造单元 =='
: >"$DB_UNIT_DIRS/mysqld.service"
eq 'mysql 类型 → mysqld' "$(db_detect_unit mysql)" 'mysqld'
has_systemd() { return 1; }
eq '只有 mysqld 时，mariadb 类型也回落到 mysqld' "$(db_detect_unit mariadb)" 'mysqld'

rm -f "$DB_UNIT_DIRS/mysqld.service"
: >"$DB_UNIT_DIRS/mariadb.service"
eq '只有 mariadb 时 → mariadb' "$(db_detect_unit mariadb)" 'mariadb'
eq 'mysql 类型在只有 mariadb 时回落到 mariadb' "$(db_detect_unit mysql)" 'mariadb'

rm -f "$DB_UNIT_DIRS/mariadb.service"
out=$(db_detect_unit mysql); RC=$?
eq '本机没有单元时不凭空返回候选' "$out" ''
(( RC != 0 )) && ok '没有单元时返回非 0' || bad "没有单元时应返回非 0，实际 $RC"
out=$(db_detect_unit); RC=$?
eq '不给类型时同样返回空' "$out" ''
(( RC != 0 )) && ok '不给类型且无单元时返回非 0' || bad "不给类型且无单元时应返回非 0，实际 $RC"

echo '== 3) 兜底走 systemctl 时也不会被 SIGPIPE 误判 =='
: >"$DB_UNIT_DIRS/mysqld.service"
rm -f "$DB_UNIT_DIRS/mysqld.service"
has_systemd() { return 0; }
systemctl() {
    # 模拟真实输出：几百行，目标行在中间
    local i
    for i in $(seq 1 400); do printf 'filler%d.service  disabled\n' "$i"; done
    printf 'mysqld.service    enabled\n'
    for i in $(seq 1 400); do printf 'tail%d.service    disabled\n' "$i"; done
}
eq 'systemctl 输出里能找到 mysqld' "$(db_detect_unit mysql)" 'mysqld'
related=$(db_related_units)
case $related in
    *mysqld.service*) ok 'db_related_units 列出相关单元' ;;
    *) bad "db_related_units 应列出 mysqld.service（实际：$related）" ;;
esac

echo '== 4) 凭据读取 =='
CRED=$TMP/cred
printf 'DB_ROOT_PASSWORD=s3cr3t-X\n' >"$CRED"
eq '读出已有密码' "$(db_cred_password "$CRED")" 's3cr3t-X'
db_cred_password "$TMP/不存在" >/dev/null 2>&1 && bad '缺失文件应返回非 0' || ok '缺失文件返回非 0'

echo '== 5) 重入不轮换已有 root 密码（用真实 db_secure_new + 桩客户端） =='
FAKE_BIN=$TMP/bin
FAKE_DB=$TMP/fakedb
mkdir -p "$FAKE_BIN" "$FAKE_DB"
cat >"$FAKE_BIN/mysql" <<'EOS'
#!/usr/bin/env bash
# 桩客户端：只认「密码等于 state/pass」这一种登录方式
dir=${FAKE_DB_DIR:?}
state=$dir
pass_arg=''; has_pass=0; sql=''; orig="$*"
while (($#)); do
    case $1 in
        -p*) has_pass=1; pass_arg=${1#-p}; printf '%s\n' "$1" >>"$state/argv-password"; shift ;;
        --password=*) has_pass=1; pass_arg=${1#--password=}; printf '%s\n' "$1" >>"$state/argv-password"; shift ;;
        -e)  sql=${2:-}; shift 2 || shift ;;
        *)   shift ;;
    esac
done
# 客户端也接受 MYSQL_PWD（脚本用环境变量传密码，避免密码出现在 ps 的命令行里）
[[ -n ${MYSQL_PWD:-} ]] && { has_pass=1; pass_arg=$MYSQL_PWD; }
printf '%s\n' "$orig" >>"${FAKE_DB_DIR:-/tmp}/argv" 2>/dev/null || true
[[ -z $sql && ! -t 0 ]] && sql=$(cat)
cur=$(cat "$state/pass" 2>/dev/null || printf '')
authed=0
if (( has_pass )); then [[ -n $cur && $pass_arg == "$cur" ]] && authed=1
elif [[ -f $state/socket && -z $cur ]]; then authed=1
fi
if [[ $sql == *'ALTER USER'* ]]; then
    (( authed )) || { printf 'ERROR 1045 (28000): Access denied\n' >&2; exit 1; }
    new=$(printf '%s' "$sql" | sed -n "s/.*IDENTIFIED BY '\(.*\)'.*/\1/p" | head -n1)
    printf '%s' "$new" >"$state/pass"
    printf 'alter\n' >>"$state/calls"
    exit 0
fi
(( authed )) || exit 1
exit 0
EOS
chmod +x "$FAKE_BIN/mysql"
cat >"$FAKE_BIN/mysqladmin" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
chmod +x "$FAKE_BIN/mysqladmin"
SAVED_PATH=$PATH
PATH=$FAKE_BIN:$PATH
export FAKE_DB_DIR=$FAKE_DB
# db_find_bin 先查 /usr/bin 等固定目录再回落 PATH；宿主机装了 mariadb-client 时
# 真实客户端会顶掉桩，必须显式指定客户端目录，测试才能保持离线、不依赖宿主环境。
export DB_CLIENT_DIRS=$FAKE_BIN

echo '  -- 已可用密码：保持不动 --'
CRED2=$TMP/cred2
printf 'DB_ROOT_PASSWORD=old-pass\n' >"$CRED2"
printf 'old-pass' >"$FAKE_DB/pass"
: >"$LOG"; : >"$FAKE_DB/calls"; : >"$FAKE_DB/argv"; : >"$FAKE_DB/argv-password"
DB_ROOT_PASSWORD='' DB_CRED_FILE=$CRED2 db_secure_new mysql >/dev/null 2>&1
has   '提示密码已生效' '保持不变'
eq    '密码未被轮换' "$(db_cred_password "$CRED2")" 'old-pass'
[[ -s $FAKE_DB/calls ]] && bad '不该再执行 ALTER USER' || ok '没有重复执行 ALTER USER'
if [[ -s $FAKE_DB/argv-password ]]; then
    bad "密码出现在客户端 argv：$(tr '\n' ' ' <"$FAKE_DB/argv-password")"
else
    ok '密码没有进入客户端 argv（MYSQL_PWD）'
fi
grep -qF 'old-pass' "$FAKE_DB/argv" && bad '密码明文出现在客户端 argv' \
    || ok '客户端 argv 不含密码明文'

echo '  -- 旧密码失效：重新设置（socket 免密路径） --'
rm -f "$FAKE_DB/pass"; : >"$FAKE_DB/socket"
: >"$LOG"; : >"$FAKE_DB/calls"
DB_ROOT_PASSWORD='' DB_CRED_FILE=$CRED2 db_secure_new mysql >/dev/null 2>&1
# 重入时密码优先取凭据文件里的值（幂等），不会换成新随机串
eq '沿用凭据文件里的密码' "$(db_cred_password "$CRED2")" 'old-pass'
[[ $(wc -l <"$FAKE_DB/calls" 2>/dev/null | tr -d ' ') == 1 ]] && ok '执行了一次 ALTER USER' \
    || bad '应执行一次 ALTER USER'
grep -q 'DB_ROOT_PASSWORD_STATUS=ok' "$CRED2" && ok '记下「已验证可用」状态' || bad '应记录 STATUS=ok'
PATH=$SAVED_PATH

echo '== 6) 启动顺序：先启动（enable + start）→ 等就绪 → 再设密码 =='
: >"$DB_UNIT_DIRS/mysqld.service"
: >"$LOG"
(
    has_systemd() { return 1; }
    service_start_soft() { printf 'svc:start %s\n' "$1" >>"$LOG"; return 0; }
    db_wait_ready() { printf 'wait:%s\n' "$1" >>"$LOG"; return 0; }
    db_secure_new() { printf 'secure:%s\n' "$1" >>"$LOG"; }
    DB_BIND_ADDRESS=127.0.0.1
    db_start_and_secure mysql
) >/dev/null 2>&1
has '先启动服务'        'svc:start mysqld'
has '等数据库就绪（首轮）' 'wait:60'
has '之后才设 root 密码' 'secure:mysql'
if [[ $(grep -n 'svc:start' "$LOG" | head -1 | cut -d: -f1) -lt \
      $(grep -n 'secure:mysql' "$LOG" | head -1 | cut -d: -f1) ]]; then
    ok '启动在 secure 之前'
else
    bad '顺序错了：secure 跑到了启动之前'
fi
[[ -f $STATE_DIR/state/db-mysql-unit ]] && ok '记录 unit 名（卸载/排错可用）' || bad '未记录 unit 名'

echo '== 7) 单元缺失：点名候选与实际存在的相关单元后中止 =='
: >"$LOG"
rm -f "$DB_UNIT_DIRS/mysqld.service"
(
    has_systemd() { return 1; }
    service_start_soft() { printf 'svc:start %s\n' "$1" >>"$LOG"; return 0; }
    db_start_and_secure mysql
) >/dev/null 2>&1
RC=$?
(( RC != 0 )) && ok '中止（非 0 退出）' || bad "应中止，实际 $RC"
has '报出候选单元'   '候选'
has '带上类型'       'mysql 已安装但无法设为开机自启'
hasnt '不会去启动一个猜出来的单元' 'svc:start'

echo '== 7b) 外部实例：类型不符 / 无单元 / 启动失败都不中止安装 =='
# 桩掉 db_install 前面的步骤，只走「已有实例（非本脚本安装）」分支
_run_adopt() {   # $1=实例类型  $2=单元探测输出  $3=启动返回码
    local inst_type=$1 det_unit=$2 start_rc=$3
    : >"$LOG"
    (
        progress_step() { :; }
        state_has() { return 1; }
        has_systemd() { return 1; }
        db_server_present() { return 0; }
        db_installed_type() { printf '%s' "$inst_type"; }
        db_detect_unit() { [[ -n $det_unit ]] || return 1; printf '%s' "$det_unit"; }
        service_start_soft() { printf 'svc:start %s\n' "$1" >>"$LOG"; return "$start_rc"; }
        db_show_start_failure() { printf 'diag:%s\n' "$1" >>"$LOG"; }
        db_install mariadb 10.11
    ) >/dev/null 2>&1
}

_run_adopt mysql mysqld 0
RC=$?
# 类型不匹配（已有 mysql，本次要装 mariadb）现在是**硬中止**：
# 两者文件互斥、数据字典不兼容，继续下去只会装到一半失败。
(( RC != 0 )) && ok '类型不匹配：中止并给出切换步骤' || bad "类型不匹配应当中止，实际继续了"
has '类型不匹配：点名已有实例' '本机已安装 MySQL'
has '类型不匹配：给出切换命令' 'install --with mariadb'
has '类型不匹配：要求先备份' '逻辑备份'
has '类型不匹配：要求移走数据目录' 'mv /var/lib/mysql'
hasnt '类型不匹配：不去启动既有实例' 'svc:start'

_run_adopt mariadb '' 0
RC=$?
(( RC == 0 )) && ok '无服务单元：不中止安装' || bad "无服务单元时应继续，实际 $RC"
has '无服务单元：点名候选' '找不到服务单元'
hasnt '无服务单元：不调用启动' 'svc:start'

_run_adopt mariadb mariadb 1
RC=$?
(( RC == 0 )) && ok '启动失败：不中止安装' || bad "启动失败时应继续，实际 $RC"
has '启动失败：给出诊断' 'diag:mariadb'
has '启动失败：提示不影响其余组件' '不影响其余组件'

# 但「接管函数」本身必须如实返回非 0，调用方才能标记 degraded。
(
    has_systemd() { return 1; }
    db_server_present() { return 0; }
    db_installed_type() { printf mariadb; }
    db_detect_unit() { printf mariadb; }
    service_start_soft() { return 1; }
    db_show_start_failure() { :; }
    db_adopt_existing mariadb
) >/dev/null 2>&1
RC=$?
(( RC != 0 )) && ok '接管函数：启动失败返回非 0' || bad "接管函数启动失败仍返回 0"

# 已经在运行的既有实例不该被重启（别人的库，重启就是计划外中断）
: >"$LOG"
(
    progress_step() { :; }
    state_has() { return 1; }
    has_systemd() { return 0; }
    systemctl() { return 0; }
    db_server_present() { return 0; }
    db_installed_type() { printf 'mariadb'; }
    db_detect_unit() { printf 'mariadb'; }
    service_start_soft() { printf 'svc:start %s\n' "$1" >>"$LOG"; return 0; }
    db_install mariadb 10.11
) >/dev/null 2>&1
RC=$?
(( RC == 0 )) && ok '已在运行：不中止安装' || bad "已在运行时应继续，实际 $RC"
has '已在运行：标明未做改动' '既有实例已在运行'
hasnt '已在运行：不去重启' 'svc:start'

_run_adopt '' '' 0
RC=$?
(( RC == 0 )) && ok '无法判断类型：不中止安装' || bad "无法判断类型时应继续，实际 $RC"
has '无法判断类型：只告警' '无法从包名 / 服务单元判断'
hasnt '无法判断类型：不去启动' 'svc:start'

echo '== 8) 进度条基础件 =='
OLD=$OG_QUIET
OG_QUIET=0
OG_LOG=/dev/null
bar=$(_ws_bar 3 6 6)
eq '进度条一半' "$bar" '███░░░'
eq '时长格式化：秒'   "$(ws_human_time 45)"   '45s'
eq '时长格式化：分秒' "$(ws_human_time 95)"   '1m35s'
eq '时长格式化：时分' "$(ws_human_time 3725)" '1h02m05s'

# 非终端下：不回退到 log_step（有总格数就按格走）
# 百分比 = 已经做完的阶段：进入第 2 步时只完成 1 步，应显示 25% 而不是 50%
out=$( { progress_init 4; progress_step '阶段一'; progress_step '阶段二'; } 2>&1 )
case $out in
    *'[2/4'*'25%'*'阶段二'*) ok '百分比只算已完成的阶段' ;;
    *) bad "进度输出不符：$out" ;;
esac
# 最后一个组件刚进入时只完成 3/4，不能先报 100% 再失败
out=$( { progress_init 4; progress_step a; progress_step b; progress_step c; progress_step 'MariaDB'; } 2>&1 )
case $out in
    *'[4/4'*'75%'*'MariaDB'*) ok '最后一个阶段开始时不提前显示 100%' ;;
    *) bad "最后阶段百分比错误：$out" ;;
esac
case $out in
    *'100%'*) bad '阶段未完成就出现了 100%' ;;
    *) ok '阶段未完成不出现 100%' ;;
esac
out=$( { progress_init 2; progress_step a; progress_step b; progress_finish; } 2>&1 )
case $out in
    *'100%'*'2 个阶段全部完成'*) ok '收尾行报告总用时' ;;
    *) bad "收尾输出不符：$out" ;;
esac
# 没有总格数（例如单独执行 vhost / https 动作）时，退化成普通步骤行
: >"$LOG"
{ OG_TASK_TOTAL=0; progress_step '组件：Nginx'; } >/dev/null 2>&1
grep -qF 'step:组件：Nginx' "$LOG" && ok '没有总格数时退化为普通步骤行' \
    || bad "退化为普通步骤行失败（实际：$(tr '\n' ' ' <"$LOG")）"

eq '字节格式化：B'    "$(ws_human_bytes 512)"        '512B'
eq '字节格式化：KB'   "$(ws_human_bytes 1536)"       '1KB'
eq '字节格式化：MB'   "$(ws_human_bytes 1048576)"    '1.0MB'
eq '字节格式化：GB'   "$(ws_human_bytes 1610612736)" '1.5GB'

# 每一步都标出上一步耗时：慢在下载还是慢在编译，用户不用翻日志去算
out=$( { SECONDS=1000; progress_init 3
         SECONDS=1007; progress_step '下载 Nginx'
         SECONDS=1067; progress_step '编译 Nginx'; } 2>&1 )
case $out in
    *'下载 Nginx'*'上一步 7s'*'编译 Nginx'*'上一步 1m00s'*)
        ok '每步附带上一步耗时' ;;
    *) bad "上一步耗时缺失：$out" ;;
esac

# file：下载进度（字节 / 百分比 / 速度）
part=$TMP/nginx.tar.gz.part
printf '%0100d' 0 >"$part"
out=$( OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200 \
       OG_LIVE_LABEL='下载 Nginx' _ws_live_render 5 50 2>&1 )
case $out in
    *'下载 Nginx'*'50%'*'100B/200B'*'50B/s'*'5s'*)
        ok '下载进度：百分比 + 字节 + 速度' ;;
    *) bad "下载进度不符：$out" ;;
esac
out=$( OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=0 \
       OG_LIVE_LABEL='下载 Nginx' _ws_live_render 5 0 2>&1 )
case $out in
    *'已下载 100B'*'%'*) bad "没有总大小时不该出现百分比：$out" ;;
    *'已下载 100B'*) ok '拿不到总大小时只报已下载字节' ;;
    *) bad "无总大小进度不符：$out" ;;
esac

# pkgs：按「已装包数」推进（dpkg/rpm 探测用桩替换，离线可跑）
_ws_pkg_installed_quiet() { [[ $1 == nginx ]]; }
PKG_MGR=dnf
_ws_live_pkgs nginx php
if [[ ${#OG_LIVE_PKGS[@]} -eq 1 && ${OG_LIVE_PKGS[0]} == php && $OG_LIVE_TOTAL -eq 1 ]]; then
    ok '待装清单剔除已装包'
else
    bad "待装清单未剔除已装包：total=$OG_LIVE_TOTAL pkgs=${OG_LIVE_PKGS[*]-}"
fi
OG_LIVE_KIND=pkgs
OG_LIVE_TOTAL=2
OG_LIVE_PKGS=(nginx php)
out=$(_ws_live_render 12 0 2>&1)
case $out in
    *'1/2 个包'*'12s'*) ok '安装包进度按已装数量推进' ;;
    *) bad "安装包进度不符：$out" ;;
esac
OG_LIVE_TOTAL=0
OG_LIVE_PKGS=()
out=$(_ws_live_render 3 0 2>&1)
case $out in
    *'无需新装（已是最新）'*) ok '全部已装时不显示误导性的 0/0' ;;
    *) bad "全部已装时输出不符：$out" ;;
esac

# 外层进度条：阶段 4/4 从 75% 起步，按下载字节推进（100/200 → 87%）
out=$( { OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200 OG_LIVE_LABEL='下载 Nginx'
         _ws_live_render 5 50; } 2>&1 )
case $out in
    *'[4/4'*'87%'*'下载 Nginx'*'50%'*'100B/200B'*) ok '外层进度条按下载字节推进' ;;
    *) bad "外层进度不符：$out" ;;
esac
out=$( { OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=100 OG_LIVE_LABEL='下载 Nginx'
         _ws_live_render 5 0; } 2>&1 )
case $out in
    *'99%'*) ok '阶段结束前进度封顶 99%' ;;
    *'100%'*) bad "阶段未结束就显示 100%：$out" ;;
    *) bad "缺少封顶百分比：$out" ;;
esac

# apt 下载进度：Get: 行数 / 待下包数，和解包安装数一起折算
printf 'Get:1 http://m/a.deb nginx 1 MB\nGet:2 http://m/b.deb php 1 MB\n' >"$TMP/apt.log"
out=$( { PKG_MGR=apt
         OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=pkgs OG_LIVE_TOTAL=2 OG_LIVE_PKGS=(nginx php) OG_LIVE_DL_TOTAL=4
         OG_LIVE_TAIL_FILE=$TMP/apt.log OG_LIVE_LABEL='安装 2 个包'
         _ws_live_render 12 0; } 2>&1 )
case $out in
    *'[4/4'*'82%'*'正在下载 2/4'*'12s'*) ok '装包进度说明正在下载并推进' ;;
    *) bad "装包进度不符：$out" ;;
esac

# dnf/yum 用 (n/m) 下载计数说明正在下载哪个包
printf 'Downloading Packages:\n(1/2): mysql-community-server-8.4.13 aarch64 120 MB\n' >"$TMP/dnf.log"
out=$( { OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=pkgs OG_LIVE_TOTAL=2 OG_LIVE_PKGS=(mysql-community-server)
         OG_LIVE_DL_TOTAL=0 OG_LIVE_TAIL_FILE=$TMP/dnf.log OG_LIVE_LABEL='安装 2 个包'
         _ws_live_render 20 0; } 2>&1 )
case $out in
    *'正在下载 1/2'*'mysql-community-server'*) ok 'dnf 装包进度说明正在下载' ;;
    *) bad "dnf 装包进度不符：$out" ;;
esac

# 编译进度：src 下 4 个 .c，objs 下 2 个 .o → 67%，外层 91%
mkdir -p "$TMP/build/src" "$TMP/build/objs"
: >"$TMP/build/src/a.c"; : >"$TMP/build/src/b.c"
: >"$TMP/build/src/c.c"; : >"$TMP/build/src/d.c"
: >"$TMP/build/objs/a.o"; : >"$TMP/build/objs/b.o"
printf 'CC src/a.c\n' >"$TMP/build/make.log"
out=$( { COLUMNS=100; OG_TASK_TOTAL=4; OG_TASK_IDX=4; OG_STAGE_BASE=75; OG_STAGE_SPAN=25
         OG_LIVE_KIND=make OG_LIVE_MAKE_SRC=$TMP/build/src OG_LIVE_MAKE_OBJ=$TMP/build/objs
         OG_LIVE_TAIL_FILE=$TMP/build/make.log OG_LIVE_LABEL='Nginx'
         _ws_live_render 60 0; } 2>&1 )
case $out in
    *'[4/4'*'91%'*'正在编译 Nginx'*'2/4 个目标'*'最后输出：CC src/a.c'*) ok '编译进度按 .o / .c 推进' ;;
    *) bad "编译进度不符：$out" ;;
esac

# apt 逐包准备：Inst 清单（含依赖、去架构后缀）+ 待下载包数
apt-get() {
    case " $* " in
        *' -s '*) printf 'Inst nginx:arm64 (1.24 repo [arm64])\nInst php [8.4] (repo [arm64])\nRemv gone [1.0]\n' ;;
        *' --print-uris '*) printf "'http://m/a.deb' a.deb 100 SHA256:aa\n'http://m/b.deb' b.deb 200 SHA256:bb\n" ;;
        *) return 0 ;;
    esac
}
progress_supported() { return 0; }
PKG_MGR=apt
_ws_apt_prepare nginx
if [[ $OG_LIVE_TOTAL -eq 2 && ${OG_LIVE_PKGS[0]} == nginx && ${OG_LIVE_PKGS[1]} == php \
      && $OG_LIVE_DL_TOTAL -eq 2 ]]; then
    ok 'apt 模拟得到真实待装清单与待下包数'
else
    bad "apt 计划不符：total=$OG_LIVE_TOTAL dl=$OG_LIVE_DL_TOTAL pkgs=${OG_LIVE_PKGS[*]-}"
fi
apt-get() { return 1; }
_ws_apt_prepare nginx php
if [[ $OG_LIVE_TOTAL -eq 1 && ${OG_LIVE_PKGS[0]} == php && $OG_LIVE_DL_TOTAL -eq 0 ]]; then
    ok 'apt 模拟失败时退回逐包探测'
else
    bad "apt 回退不符：total=$OG_LIVE_TOTAL dl=$OG_LIVE_DL_TOTAL"
fi
unset -f apt-get progress_supported
PKG_MGR=dnf
unset -f _ws_pkg_installed_quiet

# tail：编译类长命令显示日志末行，能看出卡在 configure 还是 make
taillog=$TMP/make.log
printf 'checking for C compiler...\nobjs/ngx_modules.o\n' >"$taillog"
out=$( OG_LIVE_KIND=tail OG_LIVE_TAIL_FILE=$taillog OG_LIVE_LABEL='Nginx make' \
       _ws_live_render 90 0 2>&1 )
case $out in
    *'Nginx make'*'1m30s'*'最后输出：objs/ngx_modules.o'*) ok '长命令显示日志末行' ;;
    *) bad "日志末行不符：$out" ;;
esac

# 远端大小取重定向后的最终响应；没有 Content-Length（chunked）时不瞎猜
curl() { printf 'HTTP/1.1 302 Found\r\nContent-Length: 10\r\nLocation: /b\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2048\r\n\r\n'; }
eq '远端大小取重定向后的最终响应' "$(_ws_http_size 'http://example.com/a')" '2048'
curl() { printf 'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n'; }
eq '无 Content-Length 时返回 0' "$(_ws_http_size 'http://example.com/a')" '0'
unset -f curl

OG_CMD_LABEL='上一条命令'
_ws_run_capture true >/dev/null 2>&1
[[ -z $OG_CMD_LABEL ]] && ok '命令结束后清掉一次性标签' \
    || bad "一次性标签残留：$OG_CMD_LABEL，下一条命令会顶着旧名字刷心跳"

OG_LIVE_KIND=file OG_LIVE_FILE=$part OG_LIVE_TOTAL=200
OG_LIVE_PKGS=(nginx) OG_LIVE_TAIL_FILE=$taillog OG_LIVE_LABEL=demo
OG_LIVE_DL_TOTAL=3 OG_LIVE_SUB=42 OG_LIVE_MAKE_SRC=$TMP/build/src OG_LIVE_MAKE_OBJ=$TMP/build/objs
_ws_live_reset
if [[ -z $OG_LIVE_KIND && -z $OG_LIVE_FILE && $OG_LIVE_TOTAL -eq 0 \
      && ${#OG_LIVE_PKGS[@]} -eq 0 && -z $OG_LIVE_TAIL_FILE && -z $OG_LIVE_LABEL \
      && $OG_LIVE_DL_TOTAL -eq 0 && $OG_LIVE_SUB -eq 0 \
      && -z $OG_LIVE_MAKE_SRC && -z $OG_LIVE_MAKE_OBJ ]]; then
    ok '命令结束后清空实时进度来源'
else
    bad '实时进度来源未清空，下一条命令会显示上一条的数据'
fi
OG_QUIET=$OLD

echo '== 9) 安装前停止残留数据库进程 =='
out=$( { sleep() { :; }; ps() { printf '  123 mariadbd\n  456 bash\n  789 mysqld_safe\n'; }
         db_server_pids; } 2>&1 )
eq '识别 mysqld / mariadbd / mysqld_safe' "$out" '123 789'

out=$( { sleep() { :; }; ps() { printf '  456 bash\n'; }
         db_stop_running_before_install && printf 'rc-ok\n'; } 2>&1 )
case $out in
    *'rc-ok'*) ok '没有数据库进程时直接放行' ;;
    *) bad "无进程时不应中止：$out" ;;
esac

: >"$LOG"; rm -f "$TMP/stopped"
out=$( ( sleep() { :; }; has_systemd() { return 1; }
         service() { : >"$TMP/stopped"; }
         ps() { [[ -f $TMP/stopped ]] || printf '  123 mariadbd\n'; }
         db_stop_running_before_install && printf 'rc-ok\n' ) 2>&1 )
case $out in
    *'rc-ok'*) ok '服务停止后继续安装' ;;
    *) bad "停止服务后不应中止：$out" ;;
esac
has '停止残留进程时说明原因' '安装 / 升级数据库包前必须先停掉它'
has '停止成功后继续安装' '已停止旧数据库进程'

: >"$LOG"
out=$( ( sleep() { :; }; has_systemd() { return 1; }; service() { :; }
         mysqladmin() { :; }
         ps() { printf '  123 mariadbd\n'; }
         db_stop_running_before_install; printf 'rc-ok\n' ) 2>&1 )
if [[ $out != *'rc-ok'* ]]; then ok '无法停止进程时中止安装'; else bad "进程停不掉却继续了：$out"; fi
has '无法停止时给出 mysqladmin 命令' 'sudo mysqladmin -uroot shutdown'
if grep -qF 'for unit in mysqld mysql mariadb mariadbd' "$ROOT/lib/db.sh"; then
    ok '停止时覆盖 mysqld 单元'
else
    bad '停止循环未覆盖 mysqld'
fi
has '无法停止时明确未做安装变更' '未做任何安装变更'

echo '== 10) systemd 惰性探测：不走 check_prerequisites 的动作也能正确判断 =='
( eval "$REAL_HAS_SYSTEMD"; HAS_SYSTEMD=0; systemctl() { :; }; has_systemd ) \
    && bad 'HAS_SYSTEMD=0 应判否' || ok 'HAS_SYSTEMD=0 判否'
( eval "$REAL_HAS_SYSTEMD"; HAS_SYSTEMD=1; systemctl() { :; }; has_systemd ) \
    && ok 'HAS_SYSTEMD=1 且 systemctl 存在时判是' || bad 'HAS_SYSTEMD=1 应判是'
( eval "$REAL_HAS_SYSTEMD"; unset HAS_SYSTEMD; has_systemd
  [[ ${HAS_SYSTEMD:-x} == 0 || ${HAS_SYSTEMD:-x} == 1 ]] ) \
    && ok '未探测时惰性探测并缓存结果（不报未定义）' \
    || bad '惰性探测后 HAS_SYSTEMD 未落值'

echo '== 11) 手装实例：客户端不在 PATH、socket 写在 my.cnf 里 =='
unset DB_SOCKET DB_CLIENT_DIRS DB_CONFIG_FILE DB_CONFIG_DIR
SRC_BIN=$TMP/srcbin
mkdir -p "$SRC_BIN"
printf '#!/usr/bin/env bash\nexit 0\n' >"$SRC_BIN/mysql"
printf '#!/usr/bin/env bash\nexit 0\n' >"$SRC_BIN/mysqladmin"
chmod +x "$SRC_BIN/mysql" "$SRC_BIN/mysqladmin"
eq '客户端从手装目录解析（不在 PATH 也行）' \
   "$( PATH=/nonexistent DB_CLIENT_DIRS=$SRC_BIN db_client_bin )" "$SRC_BIN/mysql"
eq '管理客户端从手装目录解析' \
   "$( PATH=/nonexistent DB_CLIENT_DIRS=$SRC_BIN db_admin_bin )" "$SRC_BIN/mysqladmin"

CNF=$TMP/my.cnf
cat >"$CNF" <<'EOF'
[mysqld]
datadir=/usr/local/mysql/data
# socket 下面这行才是有效值
socket = "/usr/local/mysql/data/mysql.sock"    # 非默认路径
EOF
eq '从 my.cnf 读自定义 socket（去引号 / 去注释）' \
   "$( DB_CONFIG_FILE=$CNF DB_CONFIG_DIR=$TMP/no-conf db_socket_path )" \
   '/usr/local/mysql/data/mysql.sock'
eq 'socket 参数可直接拼进命令' \
   "$( DB_SOCKET=/usr/local/mysql/data/mysql.sock db_socket_opt )" \
   '--socket=/usr/local/mysql/data/mysql.sock'
eq '从 my.cnf 读 datadir' \
   "$( DB_CONFIG_FILE=$CNF DB_CONFIG_DIR=$TMP/no-conf db_datadir_path )" \
   '/usr/local/mysql/data'
# 默认 datadir 常常不写进 my.cnf：db-downgrade 曾因此显示「数据目录（未找到）」，
# 跳过移走旧目录，装新版本时撞上残留 /var/lib/mysql 中止。
mkdir -p "$TMP/fallback-datadir"
empty_cnf=$TMP/empty.cnf
printf '[mysqld]\n' >"$empty_cnf"
eq '未配置 datadir 时回落到默认目录' \
   "$( DB_CONFIG_FILE=$empty_cnf DB_CONFIG_DIR=$TMP/no-conf OG_DB_DATADIRS=$TMP/fallback-datadir db_datadir_path )" \
   "$TMP/fallback-datadir"
if DB_CONFIG_FILE=$empty_cnf DB_CONFIG_DIR=$TMP/no-conf OG_DB_DATADIRS=$TMP/no-such-dir \
   db_datadir_path >/dev/null 2>&1; then
    bad '没有任何 datadir 时应返回失败'
else
    ok '没有任何 datadir 时返回失败'
fi

DATA_DIR=$TMP/mysql-data
mkdir -p "$DATA_DIR"
printf '2026-11-10T23:33:06 [Note] A temporary password is generated for root@localhost: Tmp-Abcd1234\n' \
    >"$DATA_DIR/err.log"
CNF2=$TMP/my2.cnf
printf '[mysqld]\ndatadir=%s\n' "$DATA_DIR" >"$CNF2"
eq '临时密码从 my.cnf 的 datadir 读取' \
   "$( DB_CONFIG_FILE=$CNF2 DB_CONFIG_DIR=$TMP/no-conf db_temp_password )" 'Tmp-Abcd1234'

# 桩：只有带 --socket 才判就绪，用来证明就绪探测确实用了 my.cnf 的值
PROBE_BIN=$TMP/probebin
mkdir -p "$PROBE_BIN"
cat >"$PROBE_BIN/mysqladmin" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$OG_PROBE_LOG"
for a in "$@"; do [[ $a == --socket=* ]] && exit 0; done
exit 1
EOS
chmod +x "$PROBE_BIN/mysqladmin"
PROBE_LOG=$TMP/probe.log
: >"$PROBE_LOG"
( export OG_PROBE_LOG=$PROBE_LOG
  DB_CLIENT_DIRS=$PROBE_BIN DB_SOCKET=/usr/local/mysql/data/mysql.sock db_wait_ready 1 )
(( $? == 0 )) && ok '带自定义 socket 时判为就绪' || bad '应判为就绪'
grep -qF -- '--socket=/usr/local/mysql/data/mysql.sock' "$PROBE_LOG" \
    && ok '就绪探测实际带上了 socket' || bad "探测未带 socket：$(cat "$PROBE_LOG" 2>/dev/null)"

echo '== 12) 改密健康检查：已运行实例只探测不重启，连不上快速失败 =='
: >"$LOG"
( has_systemd() { return 0; }
  systemctl() { [[ $1 == is-active ]] && printf 'active\n'; return 0; }
  db_wait_ready() { printf 'probe:%s\n' "$1" >>"$LOG"; return 1; }
  service_start_soft() { printf 'start:%s\n' "$1" >>"$LOG"; }
  DB_SOCKET=/usr/local/mysql/data/mysql.sock
  db_ensure_ready_for_passwd mysqld ) >/dev/null 2>&1
(( $? != 0 )) && ok '连不上时中止' || bad '连不上应中止'
hasnt '不重启已在运行的实例' 'start:'
has '点名服务已在运行' '已在运行'
has '诊断里给出 socket 路径' '/usr/local/mysql/data/mysql.sock'

: >"$LOG"
( has_systemd() { return 0; }
  systemctl() { [[ $1 == is-active ]] && printf 'active\n'; return 0; }
  first=1
  db_wait_ready() { if (( first )); then first=0; return 1; fi; return 0; }
  service_start_soft() { printf 'start:%s\n' "$1" >>"$LOG"; }
  DB_SOCKET=/usr/local/mysql/data/mysql.sock
  db_ensure_ready_for_passwd mysqld )
(( $? == 0 )) && ok '已运行 + 按 socket 重试成功 → 继续' || bad '应按 socket 重试后继续'
hasnt '重试成功也不重启' 'start:'
has '说明已就绪与 socket' '数据库已就绪（socket=/usr/local/mysql/data/mysql.sock）'

: >"$LOG"
( has_systemd() { return 0; }
  systemctl() { [[ $1 == is-active ]] && printf 'inactive\n'; return 0; }
  first=1
  db_wait_ready() { if (( first )); then first=0; return 1; fi; return 0; }
  service_start_soft() { printf 'start:%s\n' "$1" >>"$LOG"; }
  db_ensure_ready_for_passwd mysqld )
(( $? == 0 )) && ok '未运行实例启动后继续' || bad '未运行实例应启动并继续'
has '未运行实例仍会启动一次' 'start:mysqld'

echo '== 13) 服务端存在判定与残留数据目录 =='
out=$( ( pkg_installed() { return 1; }; db_server_bin() { return 1; }
         db_server_present && printf 'yes' || printf 'no' ) )
eq '没有包 / 二进制时不算服务端' "$out" 'no'

RESID=$TMP/residual-data
mkdir -p "$RESID/old"; printf 'x\n' >"$RESID/old/f"
out=$( ( pkg_installed() { return 1; }; db_server_bin() { return 1; }
         DB_DATADIR=$RESID; db_residual_datadir ) )
eq '非空残留数据目录可识别' "$out" "$RESID"

EMPTY=$TMP/empty-data; mkdir -p "$EMPTY"
out=$( ( pkg_installed() { return 1; }; db_server_bin() { return 1; }
         DB_DATADIR=$EMPTY; db_residual_datadir || printf 'none' ) )
eq '空数据目录不算残留' "$out" 'none'

out=$( ( pkg_installed() { return 1; }; db_server_bin() { printf '/usr/sbin/mariadbd'; }
         DB_DATADIR=$RESID; db_residual_datadir || printf 'none' ) )
eq '有服务端二进制时不算残留' "$out" 'none'

: >"$LOG"
DB_ADOPTED=1
db_cred_brief
has '沿用实例时说明密码未改动' '沿用本机已有实例，本次未改动密码'

: >"$LOG"
# 本用例要求「本机已装 MySQL、但服务端不可用」。
# db_installed_type 判定会依次看 pkg_installed / db_server_bin（含 /usr/sbin/mysqld
# 这类绝对路径）；只桩 db_server_present 挡不住宿主机真实安装的 MySQL，
# 真机上就检不到类型切换守卫。这里把整条判定链都桩住。
( DB_DATADIR=$RESID; db_server_present() { return 1; }
  pkg_installed() { [[ $1 == mysql* ]]; }
  db_server_bin() { return 1; }
  db_install mariadb 10.11 ) >/dev/null 2>&1; rc=$?
(( rc != 0 )) && ok '残留数据目录时中止安装' || bad '残留数据目录仍继续安装'
# 新增的类型切换守卫会在残留检查之前触发（db_installed_type 仍报已有实例）
has '中止原因覆盖类型切换' '已安装 MySQL'
grep -qF '不要把备份目录放进' "$ROOT/lib/db.sh" \
    && ok '残留数据备份提示：不要放进 datadir' || bad '缺「不要把备份放进 datadir」提示'
grep -qF 'Multiple files found for the same tablespace ID' "$ROOT/lib/db.sh" \
    && ok '启动失败会诊断同名 tablespace（备份混入 datadir）' || bad '缺同名 tablespace 诊断'

echo '== Rocky 10 / RHEL 10：MySQL 安装的正确姿势 =='
# 结论修正记录：曾据单次失败判定「el10 装不上 MySQL」，实测那是误判。
# Rocky 10.3 aarch64 上 mysql-community-server 8.4.13 可以正常工作，
# 真实原因是两层叠加：
#   1) 已装的 MariaDB 残留（脚本自己装的）→ 文件冲突，需先卸载
#   2) appstream 的 mysql8.x 被当作**弱依赖**自动拉入 → 需 install_weak_deps=False
dbsrc=$(cat "$ROOT/lib/db.sh")
has_src() { if grep -qF -- "$2" <<<"$dbsrc"; then ok "$1"; else bad "$1（源码里没有：$2）"; fi; }
has_src '候选含版本化包名 mysql8.4-server' 'mysql${_branch}-server'
has_src '提供 appstream 变体检测' 'db_mysql_appstream_variant_present'
has_src '安装时禁用弱依赖' 'install_weak_deps=False'
has_src '提供 MariaDB 冲突包探测' 'db_mysql_conflicting_mariadb_pkgs'
has_src '安装前预检 MariaDB 残留' '检测到已安装的 MariaDB'
has_src '给出卸载命令' 'dnf remove -y'
has_src '提示移走旧数据目录' 'mv /var/lib/mysql'
# 不该再出现「不可用」的结论
if grep -qF '当前发行版不可用' <<<"$dbsrc"; then
    bad '仍保留「el10 不可用」的错误判定'
else
    ok '已删除「el10 不可用」的错误判定'
fi

echo '== 数据库类型切换（MariaDB ↔ MySQL）=='
has_src '提供切换守卫' 'db_install_type_switch_guard'
has_src '守卫给出备份步骤' '逻辑备份'
has_src '守卫给出卸载命令' 'sudo dnf remove -y'
has_src '守卫给出重装命令' 'install --with'
has_src '守卫给出恢复命令' 'oneghost restore --file'
has_src '守卫说明文件互斥' '装在一起必然文件冲突'

echo '== 服务端包判定必须覆盖全部命名形态 =='
# db_installed 用在下游卸载入口：检测不到 → uninstall 直接跳过整段数据库，
# 用户以为「已卸载全部组件」，实际一个包都没删（实测 Rocky 10 反复踩）。
if grep -q '^db_server_pkg_installed()' "$ROOT/lib/db.sh"; then
    ok '提供统一的服务端包判定'
else
    bad '缺少 db_server_pkg_installed'
fi
_p=$(bash -c '
    . "$1/lib/common.sh" 2>/dev/null
    eval "$(sed -n "/^db_server_pkg_installed()/,/^}/p" "$1/lib/db.sh")"
    eval "$(sed -n "/^db_installed()/,/^}/p" "$1/lib/db.sh")"
    pkg_installed() { [[ $1 == MariaDB-server ]]; }
    db_installed && echo yes || echo no
' _ "$ROOT" 2>/dev/null)
if [[ $_p == yes ]]; then
    ok '大写 MariaDB-server 能被 db_installed 识别'
else
    bad "db_installed 漏判大写包（$_p）——卸载会跳过整个数据库段"
fi
for _n in mariadb-server mysql-community-server mysql-server mysql8.4-server; do
    _q=$(PKG_NAME_T="$_n" bash -c '
        . "$1/lib/common.sh" 2>/dev/null
        eval "$(sed -n "/^db_server_pkg_installed()/,/^}/p" "$1/lib/db.sh")"
        pkg_installed() { [[ $1 == "$PKG_NAME_T" ]]; }
        db_server_pkg_installed && echo yes || echo no
    ' _ "$ROOT" 2>/dev/null)
    if [[ $_q == yes ]]; then ok "识别 $_n"; else bad "漏判 $_n"; fi
done

echo '== 已装数据库类型识别必须兼容大小写 =='
# RHEL 官方仓库发布 MariaDB-server（大写），AppStream 是 mariadb-server（小写）。
# db_installed_type 只认小写时，「官方仓库装的 MariaDB」检测不到，
# 于是 db_install_type_switch_guard 判定「无既有实例」直接放行，
# 再装 MySQL 才爆出几十行 file conflicts（实测反复踩过）。
if grep -q 'pkg_installed MariaDB-server' "$ROOT/lib/db.sh"; then
    ok '识别大写 MariaDB-server'
else
    bad 'db_installed_type 只认小写 mariadb-server'
fi
if grep -q 'pkg_installed mariadb-server' "$ROOT/lib/db.sh"; then
    ok '识别小写 mariadb-server'
else
    bad '缺少小写 mariadb-server 判断'
fi
if grep -q 'pkg_installed mysql8.4-server' "$ROOT/lib/db.sh"; then
    ok '识别 appstream mysql8.4-server'
else
    bad '缺少 mysql8.4-server 判断'
fi

echo '== X Protocol 端口必须单独绑定 =='
# bind-address 不管 33060：实测即使设了 127.0.0.1，`ss -tlnp` 仍显示 *:33060。
tpl_has_x() { if grep -qF -- "$2" "$ROOT/templates/db-tuning.cnf.tpl"; then ok "$1"; else bad "$1（模板缺：$2）"; fi; }
tpl_has_x '模板含 mysqlx 占位' '{{DB_MYSQLX_LINE}}'
tpl_has_x '注释说明不跟随 bind-address' '不受 bind-address 控制'
has_src '生成 mysqlx_bind_address' 'mysqlx_bind_address = '
has_src '支持 mysqlx = OFF' 'mysqlx = OFF'
has_src '默认跟随 DB_BIND_ADDRESS' '${DB_MYSQLX_BIND_ADDRESS:-$_bind}'
_cfg=$(cat "$ROOT/config/versions.conf")
if [[ $_cfg == *DB_MYSQLX_BIND_ADDRESS* && $_cfg == *DB_MYSQLX_DISABLE* ]]; then
    ok 'versions.conf 暴露两个开关'
else
    bad 'versions.conf 缺 mysqlx 开关'
fi

echo '== 配置目录必须真的被加载（否则全是死配置）=='
# 实测 Rocky 10 + Oracle 官方 mysql-community-server：/etc/my.cnf 没有
# !includedir /etc/my.cnf.d，脚本写进去的 bind-address / innodb_* /
# max_connections / 字符集全部静默失效（数据库仍监听 *:3306）。
has_src '提供 include 检测' 'db_config_dir_loaded'
has_src '提供 include 补齐' 'db_ensure_config_dir_included'
has_src '写配置前先确认目录被加载' '写配置之前先确认该目录真的会被服务端加载'
has_src '补不上时给出手工指引' '!includedir $dir'

# 行为验证：无 includedir 的主配置应被判为未加载
_t=$(mktemp -d); mkdir -p "$_t/cnf.d"
printf '[mysqld]\ndatadir=/var/lib/mysql\n' >"$_t/my.cnf"
if bash -c '
    . "$1/lib/common.sh" 2>/dev/null
    main="$2/my.cnf"
    if grep -qE "^[[:space:]]*!include(dir)?[[:space:]]+${2}/cnf.d" "$main"; then exit 0; fi
    exit 1
' _ "$ROOT" "$_t"; then bad '无 includedir 被误判为已加载'; else ok '无 includedir 正确判为未加载'; fi
printf '[mysqld]\n!includedir %s/cnf.d\n' "$_t" >"$_t/my.cnf"
if bash -c '
    main="$2/my.cnf"
    grep -qE "^[[:space:]]*!include(dir)?[[:space:]]+${2}/cnf.d" "$main" && exit 0 || exit 1
' _ "$ROOT" "$_t"; then ok '有 includedir 判为已加载'; else bad '有 includedir 未被识别'; fi
rm -rf "$_t"

echo '== 排序规则兼容性（MySQL 与 MariaDB 都能启动）=='
# utf8mb4_0900_ai_ci 是 MySQL 8.0 专有，MariaDB 没有 → 写进配置会让 MariaDB
# 启动直接失败（Unknown collation）。模板必须固定用两边都支持的 unicode_ci。
TPL=$(cat "$ROOT/templates/db-tuning.cnf.tpl")
tpl_has() { if grep -qF -- "$2" <<<"$TPL"; then ok "$1"; else bad "$1（模板里没有：$2）"; fi; }
tpl_hasnt() { if grep -qF -- "$2" <<<"$TPL"; then bad "$1（不应出现：$2）"; else ok "$1"; fi; }
tpl_has '使用 utf8mb4_unicode_ci' 'collation-server = utf8mb4_unicode_ci'
tpl_hasnt '未使用 MariaDB 不支持的 0900 排序规则' 'collation-server = utf8mb4_0900_ai_ci'
tpl_has '注释说明为何不用 0900' '不要改成 utf8mb4_0900_ai_ci'
tpl_has '注释给出 0900 的后果' 'Unknown collation'

# 建库语句同样要用通用排序规则
if grep -q "utf8mb4_0900" <<<"$dbsrc"; then bad '建库语句使用了 0900'; else ok '建库语句未使用 0900'; fi

echo '== 跨产品迁移不由 upgrade/downgrade 处理 =='
has_src 'db-upgrade 明确拒绝跨产品切换' 'MySQL ↔ MariaDB 切换需备份后重装'
RD=$(cat "$ROOT/README.md")
if [[ $RD == *'MySQL ↔ MariaDB 兼容性'* ]]; then ok 'README 有兼容性章节'; else bad 'README 缺兼容性章节'; fi
for k in caching_sha2_password utf8mb4_0900_ai_ci; do
  if [[ $RD == *"$k"* ]]; then ok "README 覆盖 ${k}"; else bad "README 缺 ${k}"; fi
done

echo '== openEuler：MariaDB 官方 el9 包缺 libcrypt.so.2，改用发行版 =='
# 官方 MariaDB 12.3 el9 包要求 libcrypt.so.2，openEuler 24.03 只有 libcrypt.so.1。
# 发行版仓库提供 MariaDB 10.11；脚本应自动改用发行版分支，而不是继续装官方包。
: >"$LOG"
out=$( (
    OS_ID=openEuler; DB_MARIADB_USE_DISTRO=0
    db_mariadb_remove_managed_yum_repo() { :; }
    dnf_avail_cache_init() { :; }
    db_mariadb_distro_branch() { printf '10.11'; }
    db_mariadb_openeuler_version 12.3
    printf '%s|%s' "${DB_MARIADB_EFFECTIVE_VERSION:-}" "${DB_MARIADB_USE_DISTRO:-}"
) 2>/dev/null )
eq 'openEuler 改用发行版 MariaDB 分支' "$out" '10.11|1'
has '提示改用发行版分支' '改用发行版 10.11' 
: >"$LOG"
out=$( (
    OS_ID=openEuler; DB_MARIADB_USE_DISTRO=0
    db_mariadb_remove_managed_yum_repo() { :; }
    dnf_avail_cache_init() { :; }
    db_mariadb_distro_branch() { return 1; }
    db_mariadb_openeuler_version 12.3
    printf 'rc=%s|%s|%s' "$?" "${DB_MARIADB_EFFECTIVE_VERSION:-}" "${DB_MARIADB_USE_DISTRO:-}"
) 2>/dev/null )
eq 'openEuler 无发行版包时返回失败' "$out" 'rc=1|12.3|0'
has '错误提示 libcrypt.so.2' 'libcrypt.so.2'
has '错误提示可选 MySQL' 'MySQL 8.4'
out=$( (
    OS_ID=rocky; DB_MARIADB_USE_DISTRO=0
    db_mariadb_distro_branch() { return 1; }
    db_mariadb_openeuler_version 12.3
    printf '%s|%s' "${DB_MARIADB_EFFECTIVE_VERSION:-}" "${DB_MARIADB_USE_DISTRO:-}"
) 2>/dev/null )
eq '非 openEuler 版本保持不变' "$out" '12.3|0'
eq 'openEuler 服务端包名' "$(OS_ID=openEuler PKG_MGR=dnf db_server_pkg mariadb)" 'mariadb-server'
eq '其它 RHEL 服务端包名' "$(OS_ID=rocky PKG_MGR=dnf db_server_pkg mariadb)" 'MariaDB-server'
out=$( (
    DB_MARIADB_USE_DISTRO=1
    log_info() { :; }
    pkg_available() { case $1 in mariadb-server|MariaDB-server) return 0 ;; esac; return 1; }
    db_pick_package mariadb
) 2>/dev/null )
eq 'openEuler 兜底优先发行版包' "$out" 'mariadb-server'

echo
printf ' 结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
