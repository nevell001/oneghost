#!/usr/bin/env bash
# 离线回归：MySQL / MariaDB 安装时的 root 密码设置
# （不联网、不需要 root、不装任何软件、不动真实 /etc 与 systemd）
#
# 为什么要有这一套：
#   线上实测（Anolis 8.10 + mysql-community-server 8.4）装完之后，日志里只有一条
#   「无法自动设置 root 密码」，用户只能自己 grep 临时密码、手工 ALTER USER。
#   根因是多条策略串在一起又都不做结果校验：
#     * 装完包立刻 ALTER（服务还没起来）→ 必然失败；
#     * 只用一种认证方式（socket 免密），MySQL 首次安装其实要临时密码；
#     * 改完不验证，「执行过」被当成「设置成功」。
# 这里锁死的行为：
#   1) 密码来源三层优先：显式配置 > 已落盘凭据（不轮换）> 强随机；
#   2) 三条改密策略依次尝试：socket 免密 → 首次临时密码 → 免密重启兜底；
#   3) 兜底只对本脚本刚装的新实例开放，且临时配置必须删干净；
#   4) 成功与否一律用「拿新密码真登录一次」判定，并写进凭据文件的 STATUS；
#   5) 密码永远不进日志文件，只在终端显示一次。
#
# 用法：bash tests/test-db-root-password-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/db.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-dbpass.XXXXXX")
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
# 隔离真实机器的数据库状态，避免本机残留的 db-mysql-* 影响断言。
STATE_DIR=$TMP/state; mkdir -p "$STATE_DIR/state"

LOG=$TMP/log
: >"$LOG"
OG_LOG=$TMP/oneghost.log
: >"$OG_LOG"
DRY_RUN=0
DB_CONFIG_DIR=$TMP/conf
mkdir -p "$DB_CONFIG_DIR"
DB_UNIT_DIRS=$TMP/units
mkdir -p "$DB_UNIT_DIRS"

log_info()  { printf 'info:%s\n'  "$*" >>"$LOG"; }
log_warn()  { printf 'warn:%s\n'  "$*" >>"$LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$LOG"; }
log_step()  { printf 'step:%s\n'  "$*" >>"$LOG"; }
log_debug() { :; }
die()       { printf 'die:%s\n' "$*" >>"$LOG"; exit 1; }
backup_path() { printf 'backup:%s\n' "$1" >>"$LOG"; return 0; }
safe_install() { printf 'safe_install:%s\n' "$2" >>"$LOG"; cp "$1" "$2"; chmod "$3" "$2" 2>/dev/null; }
db_wait_ready() { return 0; }

has()   { if grep -qF -- "$2" "$LOG" 2>/dev/null; then ok "$1"; else bad "$1（日志：$(tr '\n' ' ' <"$LOG" 2>/dev/null)）"; fi; }
hasnt() { if grep -qF -- "$2" "$LOG" 2>/dev/null; then bad "$1（不该出现：$2）"; else ok "$1"; fi; }

# ---------------------------------------------------------------------------
# 桩 mysql / mariadb 客户端
#   FAKE_DB_DIR/pass       「数据库里」当前的 root 密码
#   FAKE_DB_DIR/socket     存在 = root 可 socket 免密登录
#   FAKE_DB_DIR/temppass   存在 = 首次安装临时密码可用
#   FAKE_DB_DIR/skipgrant  存在 = 处于 skip-grant-tables 免密模式
#   FAKE_DB_DIR/calls      ALTER USER 次数
#   FAKE_DB_DIR/deny       存在 = 任何登录都拒绝（模拟彻底改不动）
# ---------------------------------------------------------------------------
FAKE_BIN=$TMP/bin
FAKE_DB=$TMP/db
mkdir -p "$FAKE_BIN" "$FAKE_DB"
cat >"$FAKE_BIN/mysql" <<'EOS'
#!/usr/bin/env bash
state=${FAKE_DB_DIR:?}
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
tmp=$(cat "$state/temppass" 2>/dev/null || printf '')
authed=0
if [[ -f $state/deny ]]; then
    printf 'ERROR 1045 (28000): Access denied\n' >&2; exit 1
fi
[[ -f $state/skipgrant ]] && authed=1
if (( has_pass )); then
    [[ -n $cur && $pass_arg == "$cur" ]] && authed=1
    [[ -n $tmp && $pass_arg == "$tmp" ]] && authed=1
elif [[ -f $state/socket && -z $cur ]]; then
    authed=1
fi
if [[ $sql == *'ALTER USER'* ]]; then
    (( authed )) || { printf 'ERROR 1045 (28000): Access denied\n' >&2; exit 1; }
    new=$(printf '%s' "$sql" | sed -n "s/.*IDENTIFIED BY '\(.*\)'.*/\1/p" | head -n1)
    printf '%s' "$new" >"$state/pass"
    rm -f "$state/temppass"
    printf 'alter\n' >>"$state/calls"
    exit 0
fi
(( authed )) || exit 1
exit 0
EOS
chmod +x "$FAKE_BIN/mysql"
printf '#!/usr/bin/env bash\nexit 0\n' >"$FAKE_BIN/mysqladmin"
chmod +x "$FAKE_BIN/mysqladmin"
SAVED_PATH=$PATH
PATH=$FAKE_BIN:$PATH
export FAKE_DB_DIR=$FAKE_DB
# db_find_bin 先查 /usr/bin 等固定目录再回落 PATH；宿主机装了 mariadb-client 时
# 真实客户端会顶掉桩，必须显式指定客户端目录，测试才能保持离线、不依赖宿主环境。
export DB_CLIENT_DIRS=$FAKE_BIN

reset_db() {
    rm -f "$FAKE_DB/pass" "$FAKE_DB/socket" "$FAKE_DB/temppass" "$FAKE_DB/skipgrant" "$FAKE_DB/deny" "$FAKE_DB/calls" \
          "$FAKE_DB/argv" "$FAKE_DB/argv-password"
    : >"$LOG"
    : >"$OG_LOG"
}

echo '== 1) SQL 转义：密码里的引号 / 反斜杠不许把语句拼坏 =='
eq '无特殊字符原样返回'   "$(db_sql_escape 'abc123')"        'abc123'
eq '单引号转义成两个'     "$(db_sql_escape "it's")"          "it''s"
eq '反斜杠转义成两个'     "$(db_sql_escape 'a\b')"           'a\\b'
eq '混合转义'             "$(db_sql_escape "a'b\\c")"        "a''b\\\\c"

echo '== 2) 随机密码：24 位 + 四类字符齐备（满足 MySQL 8 默认 validate_password） =='
p1=$(db_random_password)
p2=$(db_random_password)
eq '长度 24' "${#p1}" '24'
[[ $p1 =~ [a-z] ]] && ok '含小写' || bad "缺小写：$p1"
[[ $p1 =~ [A-Z] ]] && ok '含大写' || bad "缺大写：$p1"
[[ $p1 =~ [0-9] ]] && ok '含数字' || bad "缺数字：$p1"
[[ $p1 =~ [!@#%^+=~._-] ]] && ok '含特殊字符' || bad "缺特殊字符：$p1"
# 特殊字符只能来自安全集：不能出现 ' " \ $ ` ; 空格，否则 ALTER / 命令行会被拼坏
if [[ $p1 == *[\'\"\\\$\`\;\ ]* ]]; then bad "含需要转义的字符：$p1"; else ok '特殊字符只取安全集'; fi
[[ $p1 =~ ^[[:alnum:]] ]] && ok '首位是字母/数字（避免以 - 开头）' || bad "首位可疑：$p1"
[[ $p1 != "$p2" ]] && ok '两次生成不同' || bad '两次生成相同（随机源有问题）'

echo '== 3) 手动密码门槛：空 / 太短 / 含换行都要拦 =='
db_password_policy_check ''            && bad '空密码应拒绝' || ok '空密码拒绝'
db_password_policy_check '1234567'     && bad '7 位应拒绝'   || ok '7 位拒绝'
db_password_policy_check $'12345678\n' && bad '含换行应拒绝' || ok '含换行拒绝'
db_password_policy_check '12345678'    && bad '纯数字应拒绝' || ok '纯数字拒绝（MySQL 会 ERROR 1819）'
db_password_policy_check 'abcdefgh'    && bad '纯字母应拒绝' || ok '纯字母拒绝'
db_password_policy_check 'Abcdefg1'    && bad '缺特殊字符应拒绝' || ok '缺特殊字符拒绝'
db_password_policy_check 'Str0ng!Pass' && ok '四类齐全通过'  || bad '四类齐全应通过'
db_password_policy_check 'Abcdef1!'    && ok '刚好 8 位通过' || bad '8 位四类齐全应通过'
# 实例已关掉 validate_password 时允许放行
DB_PW_ALLOW_WEAK=1 db_password_policy_check '12345678' && ok '--allow-weak-db-password 放行弱密码' \
    || bad '放行开关无效'
unset DB_PW_ALLOW_WEAK

# MariaDB root 默认 unix_socket：改密 SQL 必须同时保留 socket 并设置密码认证，
# 否则“密码已设置”仍是假成功（线上 Mac / Rocky 都踩过）
eq 'MariaDB 多认证 SQL 保留 unix_socket' \
    "$(db_root_password_sql 'Passw0rd!' mariadb)" \
    $'ALTER USER \'root\'@\'localhost\' IDENTIFIED VIA unix_socket OR mysql_native_password USING PASSWORD(\'Passw0rd!\');\nCREATE USER IF NOT EXISTS \'root\'@\'127.0.0.1\' IDENTIFIED BY \'Passw0rd!\';\nALTER USER \'root\'@\'127.0.0.1\' IDENTIFIED BY \'Passw0rd!\';\nGRANT ALL PRIVILEGES ON *.* TO \'root\'@\'127.0.0.1\' WITH GRANT OPTION;'
eq 'MariaDB 多认证 SQL 转义密码' \
    "$(db_root_password_sql "a'b" mariadb)" \
    $'ALTER USER \'root\'@\'localhost\' IDENTIFIED VIA unix_socket OR mysql_native_password USING PASSWORD(\'a\'\'b\');\nCREATE USER IF NOT EXISTS \'root\'@\'127.0.0.1\' IDENTIFIED BY \'a\'\'b\';\nALTER USER \'root\'@\'127.0.0.1\' IDENTIFIED BY \'a\'\'b\';\nGRANT ALL PRIVILEGES ON *.* TO \'root\'@\'127.0.0.1\' WITH GRANT OPTION;'
eq 'MySQL 仍用标准 IDENTIFIED BY' \
    "$(db_root_password_sql 'Passw0rd!' mysql)" \
    $'ALTER USER \'root\'@\'localhost\' IDENTIFIED BY \'Passw0rd!\';\nCREATE USER IF NOT EXISTS \'root\'@\'127.0.0.1\' IDENTIFIED BY \'Passw0rd!\';\nALTER USER \'root\'@\'127.0.0.1\' IDENTIFIED BY \'Passw0rd!\';\nGRANT ALL PRIVILEGES ON *.* TO \'root\'@\'127.0.0.1\' WITH GRANT OPTION;'

echo '== 4) 策略选择：auto / manual / config 三种落法 =='
declare -A OPT=()
OG_DB_PASSWORD_CONF='conf-pass-1234'
DB_ROOT_PASSWORD=$OG_DB_PASSWORD_CONF
OPT[db_pw_mode]=auto;   db_password_apply_opt
eq 'auto → 清空（走随机）' "$DB_ROOT_PASSWORD" ''
OPT[db_pw_mode]=manual; OPT[db_root_password]='manual-pass-9'
db_password_apply_opt
eq 'manual → 用手输的值' "$DB_ROOT_PASSWORD" 'manual-pass-9'
OPT[db_pw_mode]=config; db_password_apply_opt
eq 'config → 回到配置文件的值' "$DB_ROOT_PASSWORD" "$OG_DB_PASSWORD_CONF"
unset 'OPT[db_pw_mode]'; DB_ROOT_PASSWORD=''
db_password_apply_opt
eq '未选 → 保持配置文件的值' "$DB_ROOT_PASSWORD" ''

echo '== 5) 清单文字：只显示策略与位数，绝不回显明文 =='
set_manual_label() { OPT[db_pw_mode]=manual; OPT[db_root_password]=$1; db_password_apply_opt; db_password_label; }
lab=$(set_manual_label 'SecretPass123')
case $lab in
    *'手动指定'*'13 位'*) ok "手动模式标注位数（$lab）" ;;
    *) bad "手动模式标注不正确：$lab" ;;
esac
case $lab in
    *SecretPass123*) bad '清单里泄露了明文密码' ;;
    *) ok '清单不含明文密码' ;;
esac
OPT[db_pw_mode]=auto; db_password_apply_opt
case $(db_password_label) in
    *'自动生成'*) ok '自动模式标注自动生成' ;;
    *) bad '自动模式标注不正确' ;;
esac
unset 'OPT[db_pw_mode]' 'OPT[db_root_password]'
DB_ROOT_PASSWORD=''

echo '== 6) 密码来源优先级：显式配置 > 已落盘凭据 > 随机 =='
CRED=$TMP/cred
printf '# x\nDB_ROOT_PASSWORD=from-file-123\n' >"$CRED"
eq '读凭据文件' "$(db_target_password "$CRED")" 'from-file-123'
DB_ROOT_PASSWORD='from-config-456'
eq '显式配置优先' "$(db_target_password "$CRED")" 'from-config-456'
DB_ROOT_PASSWORD=''
printf 'DB_ROOT_PASSWORD=\n' >"$CRED"
out=$(db_target_password "$CRED")
eq '凭据为空时随机生成 24 位' "${#out}" '24'

echo '== 7) 策略 1：socket 免密可用时直接改密并回读验证 =='
reset_db
: >"$FAKE_DB/socket"
DB_ROOT_PASSWORD='RootPass-aaa1' DB_CRED_FILE=$CRED db_secure_new mysql >/dev/null 2>&1
RC=$?
(( RC == 0 )) && ok '返回成功' || bad "应返回 0（实际 $RC）"
eq '数据库里的密码已变成目标值' "$(cat "$FAKE_DB/pass" 2>/dev/null)" 'RootPass-aaa1'
grep -q 'DB_ROOT_PASSWORD_STATUS=ok' "$CRED" && ok '凭据 STATUS=ok' || bad '凭据应记 STATUS=ok'
has '日志写明回读验证通过' '回读验证通过'
[[ $(grep -c . "$FAKE_DB/calls" 2>/dev/null || printf 0) -ge 1 ]] && ok '执行了 ALTER USER' || bad '未执行 ALTER USER'
grep -qF 'RootPass-aaa1' "$OG_LOG" && bad '密码被写进了日志文件' || ok '密码没有写进日志文件'

grep -q -- '--protocol=tcp' "$FAKE_DB/argv" && ok '密码回读走 TCP（不依赖 socket 免密）' \
    || bad '密码回读没有走 TCP，可能被 unix_socket 假成功'
if [[ -s $FAKE_DB/argv-password ]]; then
    bad "密码出现在客户端 argv：$(tr '\n' ' ' <"$FAKE_DB/argv-password")"
else
    ok '密码没有进入客户端 argv（MYSQL_PWD）'
fi
grep -qF 'RootPass-aaa1' "$FAKE_DB/argv" && bad '密码明文出现在客户端 argv' \
    || ok '客户端 argv 不含密码明文'

echo '== 8) 策略 2：socket 不可用，但错误日志里有首次临时密码 =='
reset_db
printf 'TmpPw-9876' >"$FAKE_DB/temppass"
db_temp_password() { printf 'TmpPw-9876'; }
DB_ROOT_PASSWORD='RootPass-bbb2' DB_CRED_FILE=$CRED db_secure_new mysql >/dev/null 2>&1
RC=$?
db_temp_password() { :; }
(( RC == 0 )) && ok '返回成功' || bad "应返回 0（实际 $RC）"
eq '用临时密码登录后改成了目标值' "$(cat "$FAKE_DB/pass" 2>/dev/null)" 'RootPass-bbb2'
has '提示用到了临时密码' '临时密码'

echo '== 9) 策略 3：兜底免密重启，仅限本脚本新装实例，且临时配置必须清干净 =='
reset_db
systemctl() { printf 'systemctl:%s\n' "$*" >>"$LOG"
    case $1 in
        restart)
            if [[ -f $DB_CONFIG_DIR/zz-oneghost-root-reset.cnf ]]; then
                : >"$FAKE_DB/skipgrant"; rm -f "$FAKE_DB/pass"
            else
                rm -f "$FAKE_DB/skipgrant"
            fi ;;
    esac
    return 0
}
has_systemd() { return 0; }
: >"$DB_UNIT_DIRS/mysqld.service"   # 严格探测：有单元才允许走重启兜底
DB_ALLOW_ROOT_RESET=1 DB_ROOT_PASSWORD='RootPass-ccc3' DB_CRED_FILE=$CRED \
    db_secure_new mysql >/dev/null 2>&1
RC=$?
(( RC == 0 )) && ok '返回成功' || bad "应返回 0（实际 $RC）"
eq '兜底后密码为目标值' "$(cat "$FAKE_DB/pass" 2>/dev/null)" 'RootPass-ccc3'
[[ -f $DB_CONFIG_DIR/zz-oneghost-root-reset.cnf ]] && bad '临时免密配置没删掉（严重安全隐患）' \
    || ok '临时免密配置已删除'
eq '重启两次（进免密 + 恢复）' "$(grep -c '^systemctl:restart' "$LOG")" '2'
[[ -z ${DB_RESET_CNF:-} ]] && ok '成功后解除 EXIT trap 的免密配置登记' \
    || bad "成功后仍登记着临时配置：${DB_RESET_CNF:-}"
rm -f "$DB_UNIT_DIRS/mysqld.service"

echo '== 10) 禁止兜底：非本脚本新装实例绝不动 skip-grant-tables =='
reset_db
: >"$FAKE_DB/deny"
DB_ALLOW_ROOT_RESET=0 DB_ROOT_PASSWORD='RootPass-ddd4' DB_CRED_FILE=$CRED \
    db_secure_new mysql >/dev/null 2>&1
RC=$?
(( RC != 0 )) && ok '返回失败' || bad '应返回非 0'
hasnt '没有写临时免密配置' 'zz-oneghost-root-reset.cnf'
has '说明跳过兜底的原因' '跳过 skip-grant-tables 兜底'
grep -q 'DB_ROOT_PASSWORD_STATUS=未生效' "$CRED" && ok '凭据记下未生效' || bad '凭据应记未生效'
grep -q 'ALTER USER' "$LOG" && ok '给出可复制的手工修复命令' || bad '应给出手工修复命令'
# 审计 P0：失败路径的手工 ALTER USER 命令含明文密码；日志文件（644）里绝不能出现，
# 只允许打到终端。这里同时检查「日志函数捕获」与真实 OG_LOG 文件。
if grep -qF 'RootPass-ddd4' "$LOG" 2>/dev/null; then bad '明文密码进了日志函数'; else ok '日志函数里没有明文密码'; fi
if grep -qF 'RootPass-ddd4' "$OG_LOG" 2>/dev/null; then bad '明文密码进了 OG_LOG'; else ok 'OG_LOG 里没有明文密码'; fi

echo '== 11) 全失败时不 die（已装好的 Nginx/PHP 不该被密码拖下水） =='
reset_db
: >"$FAKE_DB/deny"
( DB_ALLOW_ROOT_RESET=0 DB_ROOT_PASSWORD='RootPass-eee5' DB_CRED_FILE=$CRED db_secure_new mysql >/dev/null 2>&1 )
RC=$?
(( RC == 1 )) && ok '返回 1 而不是中止整轮安装' || bad "应返回 1（实际 $RC）"
hasnt '没有走 die' 'die:'

echo '== 12) 计划阶段校验：手动模式却没给值，动手之前就报错 =='
: >"$LOG"
( declare -A OPT=(); OPT[db_pw_mode]=manual; OG_DB_PASSWORD_CONF=''
  db_password_plan_check ) >/dev/null 2>&1
RC=$?
(( RC != 0 )) && ok '空值被拦下' || bad '空值应在计划阶段被拦下'
has '提示怎么改' '--db-root-password'
: >"$LOG"
( declare -A OPT=(); OPT[db_pw_mode]=manual; OPT[db_root_password]='123'
  db_password_plan_check ) >/dev/null 2>&1
(( $? != 0 )) && ok '过短的密码被拦下' || bad '过短密码应被拦下'
: >"$LOG"
( declare -A OPT=(); OPT[db_pw_mode]=auto; db_password_plan_check ) >/dev/null 2>&1
(( $? == 0 )) && ok '自动生成不拦' || bad '自动生成不该拦'

echo '== 13) 收尾结论：ok 与未生效两种状态都要说清楚 =='
: >"$LOG"
printf 'DB_ROOT_PASSWORD=x\nDB_ROOT_PASSWORD_STATUS=ok（已回读验证）\n' >"$CRED"
DB_CRED_FILE=$CRED db_cred_brief >/dev/null 2>&1
has '成功时说明已验证' '已用新密码回读验证'
: >"$LOG"
printf 'DB_ROOT_PASSWORD=x\nDB_ROOT_PASSWORD_STATUS=未生效（自动改密全部失败）\n' >"$CRED"
DB_CRED_FILE=$CRED db_cred_brief >/dev/null 2>&1
has '失败时给出明确红灯' '未生效'

echo '== 14) dry-run 不碰数据库、不写凭据 =='
reset_db
rm -f "$CRED"
( DRY_RUN=1 DB_ROOT_PASSWORD='RootPass-fff6' DB_CRED_FILE=$CRED db_secure_new mysql ) >/dev/null 2>&1
(( $? == 0 )) && ok 'dry-run 返回成功' || bad 'dry-run 应返回成功'
[[ -f $CRED ]] && bad 'dry-run 不该写凭据文件' || ok 'dry-run 未写凭据文件'
[[ -f $FAKE_DB/calls ]] && bad 'dry-run 不该执行 ALTER' || ok 'dry-run 未执行 ALTER'

echo '== 15) 重置动作的密码来源：显式参数 > 交互输入 > 非交互随机 =='
STATE_DIR=$TMP/state
mkdir -p "$STATE_DIR/state"
unset 'OPT[db_pw_mode]' 'OPT[db_root_password]'
DB_CRED_FILE=$CRED
printf 'DB_ROOT_PASSWORD=from-cred-old\n' >"$CRED"
ASSUME_YES=1
db_reset_target_password
eq '非交互 + 未给密码 → 随机 24 位' "${#DB_RESET_TARGET}" '24'
[[ $DB_RESET_TARGET == 'from-cred-old' ]] && bad '重置动作不该沿用凭据文件里的旧密码' \
    || ok '不沿用凭据文件里的旧密码'
ASSUME_YES=0
OPT[db_pw_mode]=manual; OPT[db_root_password]='Str0ng!Pass9'
db_reset_target_password
eq '显式密码原样采用' "$DB_RESET_TARGET" 'Str0ng!Pass9'
unset 'OPT[db_pw_mode]' 'OPT[db_root_password]'
ASK_QUEUE=$TMP/askq
ask_secret() {
    local first
    first=$(head -n1 "$ASK_QUEUE" 2>/dev/null)
    tail -n +2 "$ASK_QUEUE" >"$ASK_QUEUE.new" 2>/dev/null
    mv "$ASK_QUEUE.new" "$ASK_QUEUE" 2>/dev/null
    printf '%s' "$first"
}
printf 'AskPass-1!\nAskPass-1!\n' >"$ASK_QUEUE"
db_reset_target_password
eq '交互输入两次一致时采用' "$DB_RESET_TARGET" 'AskPass-1!'
: >"$LOG"
printf 'WeakPass\nAskPass-2!\nAskPass-2!\n' >"$ASK_QUEUE"
db_reset_target_password
eq '弱密码后重输合格密码即采用' "$DB_RESET_TARGET" 'AskPass-2!'
has '弱密码提示重新输入而不是退出' '请重新输入新的 root 密码'
: >"$LOG"
printf 'AskPass-3!\nAskPass-4!\nAskPass-4!\nAskPass-4!\n' >"$ASK_QUEUE"
db_reset_target_password
eq '两次不一致后重输一致即采用' "$DB_RESET_TARGET" 'AskPass-4!'
has '不一致时提示重新输入' '两次输入的密码不一致，请重新输入'
: >"$LOG"
printf 'WeakPass\nWeakPass\nWeakPass\n' >"$ASK_QUEUE"
( db_reset_target_password ) </dev/null >/dev/null 2>&1
(( $? != 0 )) && ok '连续 3 次不合格才中止' || bad '连续 3 次不合格应中止'
has '中止说明连续失败次数' '连续 3 次不符合要求'
: >"$LOG"
printf 'AskPass-5!\nAskPass-6!\nAskPass-7!\nAskPass-8!\nAskPass-9!\nAskPass-10!\n' >"$ASK_QUEUE"
( db_reset_target_password ) </dev/null >/dev/null 2>&1
(( $? != 0 )) && ok '连续 3 次不一致也中止' || bad '连续不一致应中止'
has '不一致中止说明次数' '连续 3 次不一致'
OPT[db_pw_mode]=manual; OPT[db_root_password]='-'
printf 'DashPass-9!\nDashPass-9!\n' >"$ASK_QUEUE"
db_reset_target_password
eq '--db-root-password - 走交互输入' "$DB_RESET_TARGET" 'DashPass-9!'
unset 'OPT[db_pw_mode]' 'OPT[db_root_password]'
ASSUME_YES=0

echo '== 16) 改密前先查数据库健康：已就绪不动，没起来先启动，起不来就不改密 =='
: >"$LOG"
( db_wait_ready() { return 0; }
  service_start_soft() { printf 'start:%s\n' "$1" >>"$LOG"; }
  db_ensure_ready_for_passwd mysqld )
(( $? == 0 )) && ok '已就绪时直接继续' || bad '已就绪应直接继续'
hasnt '已就绪时不重复启动' 'start:'

: >"$LOG"
( db_wait_ready() { return 1; }
  db_ensure_ready_for_passwd '' ) >/dev/null 2>&1
(( $? != 0 )) && ok '未就绪且找不到服务单元 → 中止' || bad '找不到单元应中止'
has '说明找不到服务单元' '找不到服务单元'
has '说明本次未改密码' '未修改 root 密码'

: >"$LOG"
( db_wait_ready() { return 1; }
  service_start_soft() { return 1; }
  db_show_start_failure() { printf 'diag:%s\n' "$1" >>"$LOG"; }
  db_ensure_ready_for_passwd mysqld ) >/dev/null 2>&1
(( $? != 0 )) && ok '启动失败 → 中止' || bad '启动失败应中止'
has '启动失败时打印诊断' 'diag:mysqld'
has '启动失败时说明未改密码' '未修改 root 密码'

: >"$LOG"
( db_wait_ready() { return 1; }
  service_start_soft() { return 0; }
  db_show_start_failure() { printf 'diag:%s\n' "$1" >>"$LOG"; }
  db_ensure_ready_for_passwd mysqld ) >/dev/null 2>&1
(( $? != 0 )) && ok '启动成功但始终连不上 → 中止' || bad '仍连不上应中止'
has '连不上时打印诊断' 'diag:mysqld'

: >"$LOG"
( first=1
  db_wait_ready() { if (( first )); then first=0; return 1; fi; return 0; }
  service_start_soft() { printf 'start:%s\n' "$1" >>"$LOG"; return 0; }
  db_ensure_ready_for_passwd mysqld )
(( $? == 0 )) && ok '启动后等待到就绪即继续' || bad '启动后应继续'
has '启动过一次' 'start:mysqld'
has '说明数据库已可连接' '数据库已启动并可以连接'

echo '== 17) 实例类型 / 版本识别：状态记录优先，其次包名，最后服务单元 =='
mkdir -p "$TMP/units"
out=$( ( pkg_installed() { [[ $1 == mariadb-server ]]; }; db_installed_type ) )
eq '按包名识别 MariaDB' "$out" 'mariadb'
out=$( ( pkg_installed() { [[ $1 == mysql-community-server ]]; }; db_installed_type ) )
eq '按包名识别 MySQL' "$out" 'mysql'
rm -f "$STATE_DIR/state/db-mariadb-11.8"
: >"$STATE_DIR/state/db-mariadb-11.8"
out=$( ( pkg_installed() { return 1; }; db_server_present() { return 0; }; db_installed_type ) )
eq '服务端存在时用状态记录补充类型' "$out" 'mariadb'
out=$( ( pkg_installed() { return 1; }; db_server_present() { return 1; }; db_server_bin() { return 1; }; db_installed_type ) )
eq '只有状态记录不算已安装' "$out" ''
out=$( ( db_server_present() { return 0; }; db_installed_version ) )
eq '服务端存在时从状态记录读版本' "$out" '11.8'
rm -f "$STATE_DIR/state/db-mariadb-11.8"
# db_server_bin 会先扫 /usr/sbin/mysqld 这类绝对路径，再退到 command -v。
# 宿主机装了数据库服务端时（真机很常见），改 PATH 也挡不住绝对路径，
# 这条断言就必然失败。这里直接把服务端二进制探测打桩为「没有」，
# 才真正对应「只有客户端」的场景。
( DB_UNIT_DIRS=$TMP/units; pkg_installed() { return 1; }; has_systemd() { return 1; }
  db_server_bin() { return 1; }
  db_server_present ) && bad '只有客户端时不应判为服务端已安装' || ok '没有服务端时判为未安装'
: >"$TMP/units/mariadb.service"
( DB_UNIT_DIRS=$TMP/units; pkg_installed() { return 1; }; has_systemd() { return 1; }
  db_server_bin() { return 1; }
  db_server_present ) && bad '只有残留单元时不应判为服务端已安装' || ok '只有残留单元时判为未安装'
( DB_UNIT_DIRS=$TMP/units; pkg_installed() { return 1; }; has_systemd() { return 1; }
  db_server_bin() { printf '/usr/sbin/mariadbd'; }
  db_server_present ) && ok '有服务端二进制时判为已安装' || bad '有服务端二进制应判为已安装'

echo '== 18) 重置只换密码：不清理匿名用户 / test 库 =='
reset_db
: >"$FAKE_DB/socket"
: >"$LOG"
( db_post_secure() { printf 'post-secure\n' >>"$LOG"; }
  DB_SECURE_SKIP_POST=1 DB_ROOT_PASSWORD='RootPass-ggg7' DB_CRED_FILE=$CRED \
      db_secure_new mysql ) >/dev/null 2>&1
(( $? == 0 )) && ok '重置成功' || bad '重置应成功'
grep -q 'post-secure' "$LOG" && bad '重置动作不该清理匿名用户 / test 库' \
    || ok '重置动作未做额外清理'
reset_db
: >"$FAKE_DB/socket"
: >"$LOG"
( db_post_secure() { printf 'post-secure\n' >>"$LOG"; }
  DB_ROOT_PASSWORD='RootPass-hhh8' DB_CRED_FILE=$CRED db_secure_new mysql ) >/dev/null 2>&1
grep -q 'post-secure' "$LOG" && ok '安装流程仍会做安全清理' \
    || bad '安装流程不该被跳过清理'

echo '== 19) 入口接线：动作、帮助、独立脚本都能到达 db-passwd，且先健康检查再问密码 =='
grep -q 'db-passwd)' "$ROOT/oneghost" && ok '解析器接受 db-passwd 动作' \
    || bad '解析器缺少 db-passwd 动作'
grep -q 'do_db_passwd' "$ROOT/oneghost" && ok '分发到 do_db_passwd' \
    || bad '缺少 do_db_passwd 分发'
ln_health=$(awk '/^do_db_passwd\(\) \{/{f=1} f && /db_ensure_ready_for_passwd/{print NR; exit}' "$ROOT/oneghost")
ln_prompt=$(awk '/^do_db_passwd\(\) \{/{f=1} f && /db_reset_target_password/{print NR; exit}' "$ROOT/oneghost")
[[ -n $ln_health ]] && ok 'db-passwd 调用了健康检查' || bad 'db-passwd 缺少健康检查'
[[ -n $ln_health && -n $ln_prompt && $ln_health -lt $ln_prompt ]] \
    && ok '健康检查在输入密码之前' || bad '应先检查数据库健康再问密码'
grep -q -- '--force-reset' "$ROOT/oneghost" && ok '帮助里说明 --force-reset' \
    || bad '帮助缺少 --force-reset'
grep -q 'db-passwd' "$ROOT/oneghost" && ok '用法里列出 db-passwd' \
    || bad '用法未列出 db-passwd'
RESET_TOOL=$ROOT/tools/reset-db-password.sh
[[ -f $RESET_TOOL ]] && ok '独立重置脚本存在' || bad '缺少 tools/reset-db-password.sh'
grep -q 'oneghost" db-passwd' "$RESET_TOOL" 2>/dev/null && ok '独立脚本复用主入口的实现' \
    || bad '独立脚本没有转发到 db-passwd'
grep -qF '"$@"' "$RESET_TOOL" 2>/dev/null && ok '独立脚本透传全部参数' \
    || bad '独立脚本没有透传参数'

echo '== 20) skip-grant 残留：写操作清理并重启，只读只告警，不动别人的配置 =='
reset_db
: >"$DB_UNIT_DIRS/mysqld.service"
# 没有本脚本标记的同名文件是用户自己写的：绝不能删
printf '[mysqld]\nskip-grant-tables\n' >"$DB_CONFIG_DIR/zz-oneghost-root-reset.cnf"
db_skip_grant_residual_sweep >/dev/null 2>&1
(( $? == 0 )) && ok '无标记文件不报错' || bad '无标记文件不该报错'
[[ -f $DB_CONFIG_DIR/zz-oneghost-root-reset.cnf ]] && ok '非本脚本的免密配置保留' \
    || bad '误删了非本脚本的免密配置'

printf '# Managed by oneghost — 临时\n[mysqld]\nskip-grant-tables\nskip-networking\n' \
    >"$DB_CONFIG_DIR/zz-oneghost-root-reset.cnf"
: >"$LOG"
db_skip_grant_residual_sweep >/dev/null 2>&1
(( $? == 0 )) && ok '清理残留返回成功' || bad '清理残留应返回成功'
[[ -f $DB_CONFIG_DIR/zz-oneghost-root-reset.cnf ]] && bad '残留的免密配置没删掉' \
    || ok '残留的免密配置已删除'
has '日志说明正在清理' '正在清理'
has '日志说明重启后恢复校验' '密码校验恢复'
grep -q '^systemctl:restart' "$LOG" && ok '清理后重启了数据库' || bad '清理后没有重启数据库'

printf '# Managed by oneghost — 临时\n[mysqld]\nskip-grant-tables\n' \
    >"$DB_CONFIG_DIR/zz-oneghost-root-reset.cnf"
: >"$LOG"
db_skip_grant_residual_sweep --warn-only >/dev/null 2>&1
(( $? == 0 )) && ok '只读模式返回成功' || bad '只读模式应返回成功'
[[ -f $DB_CONFIG_DIR/zz-oneghost-root-reset.cnf ]] && ok '只读模式不删文件' \
    || bad '只读模式不该改动文件'
has '只读模式告警风险' '不校验密码'
grep -q '^systemctl:restart' "$LOG" && bad '只读模式不该重启数据库' || ok '只读模式不重启数据库'

: >"$LOG"
DB_RESET_CNF=$DB_CONFIG_DIR/zz-oneghost-root-reset.cnf
DB_RESET_UNIT=mysqld
db_reset_emergency_cleanup >/dev/null 2>&1
(( $? == 0 )) && ok 'EXIT 兜底返回成功' || bad 'EXIT 兜底应返回成功'
[[ -f $DB_CONFIG_DIR/zz-oneghost-root-reset.cnf ]] && bad 'EXIT 兜底没删掉临时配置' \
    || ok 'EXIT 兜底删掉了临时配置'
[[ -z ${DB_RESET_CNF:-} && -z ${DB_RESET_UNIT:-} ]] && ok 'EXIT 兜底后解除登记' \
    || bad 'EXIT 兜底后登记未清空'
rm -f "$DB_UNIT_DIRS/mysqld.service"

echo '== 21) 改密前先清残留：免密模式不会让 socket 策略「假成功」 =='
reset_db
: >"$FAKE_DB/skipgrant"     # 实例当前处于免密模式
: >"$FAKE_DB/socket"        # 免密模式下 socket 看起来也能登录
: >"$DB_UNIT_DIRS/mysqld.service"
printf '# Managed by oneghost — 临时\n[mysqld]\nskip-grant-tables\n' \
    >"$DB_CONFIG_DIR/zz-oneghost-root-reset.cnf"
: >"$LOG"
DB_ROOT_PASSWORD='RootPass-sg01' DB_CRED_FILE=$CRED db_secure_new mysql >/dev/null 2>&1
RC=$?
(( RC == 0 )) && ok '改密成功' || bad "应成功（实际 $RC）"
if (( EUID == 0 )); then
    [[ -f $DB_CONFIG_DIR/zz-oneghost-root-reset.cnf ]] && bad '残留免密配置仍在' \
        || ok '改密前已清掉残留'
    eq '密码已写入数据库' "$(cat "$FAKE_DB/pass" 2>/dev/null)" 'RootPass-sg01'
    has '日志记录了残留清理' '正在清理'
else
    # 非 root 不能删 /etc 下的系统配置：此时只应告警，绝不假装已清理。
    [[ -f $DB_CONFIG_DIR/zz-oneghost-root-reset.cnf ]] && ok '非 root：不擅自删除系统配置' \
        || bad '非 root 却删了系统配置'
    has '非 root：告警仍在不校验密码地运行' '不校验密码'
fi
rm -f "$DB_UNIT_DIRS/mysqld.service"

echo '== 22) 入口接线：模块加载后扫描残留，EXIT trap 兜底删除 =='
awk '/加载功能模块/{f=1} f && /db_skip_grant_residual_sweep/{print; exit}' "$ROOT/oneghost" \
    | grep -q 'db_skip_grant_residual_sweep' && ok '主入口在模块加载后调用了残留扫描' \
    || bad '主入口缺少残留扫描'
grep -q 'trap ._ws_on_exit. EXIT' "$ROOT/oneghost" && ok 'EXIT trap 指向统一出口' \
    || bad 'EXIT trap 未统一'
awk '/^_ws_on_exit\(\) \{/{f=1} f && /db_reset_emergency_cleanup/{print; exit}' "$ROOT/oneghost" \
    | grep -q 'db_reset_emergency_cleanup' && ok 'EXIT 出口调用应急清理' \
    || bad 'EXIT 出口缺少应急清理'
grep -q 'DB_RESET_CNF=\$cnf' "$ROOT/lib/db.sh" && ok '写临时配置前登记路径' \
    || bad '没有登记临时配置路径'
grep -q 'DS_RESET_CNF' "$ROOT/lib/db.sh" && bad '存在拼写错误的变量名' || ok '变量名一致'

PATH=$SAVED_PATH

echo
printf ' 结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
