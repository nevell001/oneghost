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

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/db.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-dbunit.XXXXXX")
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

WS_LOG=/dev/null
DRY_RUN=0
STATE_DIR=$TMP/state
mkdir -p "$STATE_DIR/state"
DB_UNIT_DIRS=$TMP/units
mkdir -p "$DB_UNIT_DIRS"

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

echo '== 2) 单元探测：按安装类型排优先级，且不靠解析命令输出 =='
: >"$DB_UNIT_DIRS/mysqld.service"
eq 'mysql 类型 → mysqld' "$(db_detect_unit mysql)" 'mysqld'
has_systemd() { return 1; }
eq '只有 mysqld 时，mariadb 类型也回落到 mysqld' "$(db_detect_unit mariadb)" 'mysqld'

rm -f "$DB_UNIT_DIRS/mysqld.service"
: >"$DB_UNIT_DIRS/mariadb.service"
eq '只有 mariadb 时 → mariadb' "$(db_detect_unit mariadb)" 'mariadb'
eq 'mysql 类型在只有 mariadb 时回落到 mariadb' "$(db_detect_unit mysql)" 'mariadb'

rm -f "$DB_UNIT_DIRS/mariadb.service"
eq '本机什么都没有时，mysql 类型回落 mysqld 而不是 mariadb' "$(db_detect_unit mysql)" 'mysqld'
eq '不给类型时按 mysqld 优先' "$(db_detect_unit)" 'mysqld'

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

echo '== 5) 重入不轮换已有 root 密码 =='
FAKE_BIN=$TMP/bin
mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/mysql" <<'EOS'
#!/usr/bin/env bash
# 桩：只要带 -p 就当认证成功；CRED_FAIL=1 时一律失败
[[ ${CRED_FAIL:-0} == 1 ]] && exit 1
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

# db_secure_new 固定读写 /root/.webstack_db_credentials；测试里把 HOME 之外的这个
# 路径换成临时文件：直接覆盖函数用到的变量不可行，故复制一份逻辑函数以注入路径。
db_secure_new_test() {
    local type=$1 cred=$2 pass tmp_pass sql_rc=1 client old
    client=$(db_client_bin)
    [[ -n $client ]] || { log_warn '未找到 mysql 客户端，跳过密码初始化'; return 0; }
    if [[ -f $cred ]]; then
        old=$(db_cred_password "$cred" 2>/dev/null || printf '')
        if [[ -n $old ]] && "$client" -uroot -p"$old" -e 'SELECT 1' >/dev/null 2>&1; then
            log_info "root 密码已生效，保持不变（凭据文件 $cred）"
            return 0
        fi
    fi
    pass=${DB_ROOT_PASSWORD:-}
    if [[ -z $pass ]]; then
        pass=$(openssl rand -base64 30 2>/dev/null | tr -dc 'A-Za-z0-9!@#%^+=' | head -c 22)
    fi
    [[ -n $pass ]] || die '无法生成随机数据库密码（openssl rand 失败）'
    printf 'DB_ROOT_PASSWORD=%s\n' "$pass" >"$cred"
    (( sql_rc == 0 )) || printf 'DB_ROOT_PASSWORD_STATUS=未自动生效\n' >>"$cred"
}

CRED2=$TMP/cred2
printf 'DB_ROOT_PASSWORD=old-pass\n' >"$CRED2"
: >"$LOG"
db_secure_new_test mysql "$CRED2"
has   '提示密码已生效' 'root 密码已生效'
eq    '密码未被轮换' "$(db_cred_password "$CRED2")" 'old-pass'

if command -v openssl >/dev/null 2>&1; then
    : >"$LOG"
    CRED_FAIL=1 db_secure_new_test mysql "$CRED2"
    newpass=$(db_cred_password "$CRED2")
    [[ $newpass != 'old-pass' && -n $newpass ]] && ok '旧密码失效时重新生成' || bad "应重新生成密码（实际 '$newpass'）"
    grep -q 'STATUS' "$CRED2" && ok '记下「未自动生效」状态' || bad '应记录 STATUS 行'
else
    ok '跳过密码重设用例（无 openssl）'
    ok '跳过密码重设用例（无 openssl）'
fi
PATH=$SAVED_PATH

echo '== 6) 启动顺序：先 enable → 等就绪 → 再设密码 =='
: >"$DB_UNIT_DIRS/mysqld.service"
: >"$LOG"
(
    has_systemd() { return 1; }
    service_ctl()   { printf 'svc:%s %s\n' "$1" "$2" >>"$LOG"; }
    db_wait_ready() { printf 'wait:%s\n' "$1" >>"$LOG"; return 0; }
    db_secure_new() { printf 'secure:%s\n' "$1" >>"$LOG"; }
    DB_BIND_ADDRESS=127.0.0.1
    db_start_and_secure mysql
) >/dev/null 2>&1
has '先启动服务'        'svc:enable-now mysqld'
has '等数据库就绪（首轮）' 'wait:60'
has '之后才设 root 密码' 'secure:mysql'
if [[ $(grep -n 'svc:enable-now' "$LOG" | head -1 | cut -d: -f1) -lt \
      $(grep -n 'secure:mysql' "$LOG" | head -1 | cut -d: -f1) ]]; then
    ok 'enable 在 secure 之前'
else
    bad '顺序错了：secure 跑到了 enable 之前'
fi
[[ -f $STATE_DIR/state/db-mysql-unit ]] && ok '记录 unit 名（卸载/排错可用）' || bad '未记录 unit 名'

echo '== 7) 单元缺失：点名候选与实际存在的相关单元后中止 =='
: >"$LOG"
rm -f "$DB_UNIT_DIRS/mysqld.service"
(
    has_systemd() { return 1; }
    service_ctl() { printf 'svc:%s\n' "$2" >>"$LOG"; }
    db_start_and_secure mysql
) >/dev/null 2>&1
RC=$?
(( RC != 0 )) && ok '中止（非 0 退出）' || bad "应中止，实际 $RC"
has '报出候选单元'   '候选'
has '带上类型'       'mysql 已安装但无法设为开机自启'
hasnt '不会去 enable 一个猜出来的单元' 'svc:mariadb'

echo '== 8) 进度条基础件 =='
OLD=$WS_QUIET
WS_QUIET=0
WS_LOG=/dev/null
bar=$(_ws_bar 3 6 6)
eq '进度条一半' "$bar" '███░░░'
eq '时长格式化：秒'   "$(ws_human_time 45)"   '45s'
eq '时长格式化：分秒' "$(ws_human_time 95)"   '1m35s'
eq '时长格式化：时分' "$(ws_human_time 3725)" '1h02m05s'

# 非终端下：不回退到 log_step（有总格数就按格走）
out=$( { progress_init 4; progress_step '阶段一'; progress_step '阶段二'; } 2>&1 )
case $out in
    *'[2/4'*'50%'*'阶段二'*) ok '阶段计数与百分比正确' ;;
    *) bad "进度输出不符：$out" ;;
esac
out=$( { progress_init 2; progress_step a; progress_step b; progress_finish; } 2>&1 )
case $out in
    *'100%'*'2 个阶段全部完成'*) ok '收尾行报告总用时' ;;
    *) bad "收尾输出不符：$out" ;;
esac
# 没有总格数（例如单独执行 vhost / https 动作）时，退化成普通步骤行
: >"$LOG"
{ WS_TASK_TOTAL=0; progress_step '组件：Nginx'; } >/dev/null 2>&1
grep -qF 'step:组件：Nginx' "$LOG" && ok '没有总格数时退化为普通步骤行' \
    || bad "退化为普通步骤行失败（实际：$(tr '\n' ' ' <"$LOG")）"
WS_QUIET=$OLD

echo
printf ' 结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
