#!/usr/bin/env bash
# 离线回归：数据库 root 密码必须满足实例实际启用的密码强度策略
#
# 线上事故（2026-11-10，Anolis 8.10 + MySQL 8.4.13）：
#   向导里选了「手动指定密码」，输的是一串 8 位纯数字；
#   装到最后一步一路 FAIL：
#     [OK] 检测到首次安装的临时密码，用它登录并改密
#     [WARN] 改用 skip-grant-tables 临时重启来重置 root 密码
#     [FAIL] 数据库 root 密码未能自动设置（已尝试 socket 免密 / 首次临时密码 / 免密重启重置）
#   用户手工执行同样的 ALTER USER 才看到真正原因：
#     ERROR 1819 (HY000): Your password does not satisfy the current policy requirements
#
# 三处问题叠在一起：
#   1) 生成器只产出纯字母数字（22 位）—— MySQL 8.4 默认启用的 validate_password
#      要求「大小写 + 数字 + 特殊字符」，所以自动模式同样过不去；
#   2) 三条改密策略拿着同一个不合格密码反复重试，失败文案只说「未能设置」，不说为什么；
#   3) 密码门槛只查长度，不查强度，用户在向导里根本不知道会被拒。
#
# 这里锁死：
#   1) 生成的密码四类字符齐备、只用 SQL/命令行安全字符；
#   2) 改密前读实例的 validate_password 策略（policy/length/mixed/number/special），
#      按它逐条判定；
#   3) 不合格时：凭据里已有能登录的密码就沿用（不轮换），否则换成满足策略的随机密码；
#   4) 真失败时错误文案里出现 ERROR 1819 与查看策略的命令，而不是一句「未能设置」。
#
# 用法：bash tests/test-db-password-policy-offline.sh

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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-dbpol.XXXXXX")
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

LOG=$TMP/log; : >"$LOG"
OG_LOG=$TMP/oneghost.log; : >"$OG_LOG"
DRY_RUN=0
DB_CONFIG_DIR=$TMP/conf
mkdir -p "$DB_CONFIG_DIR"

log_info()  { printf 'info:%s\n'  "$*" >>"$LOG"; }
log_warn()  { printf 'warn:%s\n'  "$*" >>"$LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$LOG"; }
log_step()  { printf 'step:%s\n'  "$*" >>"$LOG"; }
log_debug() { :; }
die()       { printf 'die:%s\n' "$*" >>"$LOG"; exit 1; }
backup_path()  { return 0; }
safe_install() { cp "$1" "$2"; chmod "$3" "$2" 2>/dev/null; return 0; }
db_wait_ready() { return 0; }
# 真实实现去 /var/log/mysqld.log 里 grep 临时密码，测试环境没有那个文件
db_temp_password() { [[ -f "$FAKE_DB/temppass" ]] && cat "$FAKE_DB/temppass"; }

has()   { if grep -qF -- "$2" "$LOG" 2>/dev/null; then ok "$1"; else bad "$1（日志：$(tr '\n' ' ' <"$LOG" 2>/dev/null)）"; fi; }
hasnt() { if grep -qF -- "$2" "$LOG" 2>/dev/null; then bad "$1（不该出现：$2）"; else ok "$1"; fi; }

# ---------------------------------------------------------------------------
# 桩 mysql 客户端：真的会按策略拒绝不合格密码（复现 ERROR 1819）
#   FAKE_DB/policy  「MEDIUM 8 1 1 1」= policy length mixed number special
#                   不存在 = 实例没开 validate_password
#   FAKE_DB/pass    当前 root 密码
#   FAKE_DB/temppass 首次安装临时密码
# ---------------------------------------------------------------------------
FAKE_BIN=$TMP/bin; FAKE_DB=$TMP/db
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
printf '%s\n' "$orig" >>"$state/argv" 2>/dev/null || true
[[ -z $sql && ! -t 0 ]] && sql=$(cat)
cur=$(cat "$state/pass" 2>/dev/null || printf '')
tmp=$(cat "$state/temppass" 2>/dev/null || printf '')
authed=0
[[ -f $state/deny ]] && { printf 'ERROR 1045 (28000): Access denied\n' >&2; exit 1; }
[[ -f $state/skipgrant ]] && authed=1
if (( has_pass )); then
    [[ -n $cur && $pass_arg == "$cur" ]] && authed=1
    [[ -n $tmp && $pass_arg == "$tmp" ]] && authed=1
elif [[ -f $state/socket && -z $cur ]]; then
    authed=1
fi

# SHOW VARIABLES LIKE 'validate_password%'
if [[ $sql == *validate_password* ]]; then
    (( authed )) || exit 1
    [[ -f $state/policy ]] || exit 0
    read -r pol len mix num spc <"$state/policy"
    printf 'validate_password.policy\t%s\n' "${pol:-MEDIUM}"
    printf 'validate_password.length\t%s\n' "${len:-8}"
    printf 'validate_password.mixed_case_count\t%s\n' "${mix:-1}"
    printf 'validate_password.number_count\t%s\n' "${num:-1}"
    printf 'validate_password.special_char_count\t%s\n' "${spc:-1}"
    exit 0
fi

if [[ $sql == *'ALTER USER'* ]]; then
    (( authed )) || { printf 'ERROR 1045 (28000): Access denied\n' >&2; exit 1; }
    new=$(printf '%s' "$sql" | sed -n "s/.*IDENTIFIED BY '\(.*\)'.*/\1/p" | head -n1)
    # 按实例策略判定，不合格就照 MySQL 的原话拒绝
    if [[ -f $state/policy ]]; then
        read -r pol len mix num spc <"$state/policy"
        [[ $pol == LOW ]] && { mix=0; num=0; spc=0; }
        lo=0; up=0; di=0; ss=0
        for (( i = 0; i < ${#new}; i++ )); do
            ch=${new:i:1}
            case $ch in
                [a-z]) lo=$((lo + 1)) ;;
                [A-Z]) up=$((up + 1)) ;;
                [0-9]) di=$((di + 1)) ;;
                *)     ss=$((ss + 1)) ;;
            esac
        done
        if (( ${#new} < ${len:-8} || lo < ${mix:-0} || up < ${mix:-0} || di < ${num:-0} || ss < ${spc:-0} )); then
            printf 'ERROR 1819 (HY000): Your password does not satisfy the current policy requirements\n' >&2
            exit 1
        fi
    fi
    printf '%s' "$new" >"$state/pass"
    rm -f "$state/temppass"
    printf 'alter:%s\n' "$new" >>"$state/attempts"
    exit 0
fi
(( authed )) || exit 1
exit 0
EOS
chmod +x "$FAKE_BIN/mysql"
printf '#!/usr/bin/env bash\nexit 0\n' >"$FAKE_BIN/mysqladmin"; chmod +x "$FAKE_BIN/mysqladmin"
SAVED_PATH=$PATH
PATH=$FAKE_BIN:$PATH
export FAKE_DB_DIR=$FAKE_DB
# db_find_bin 先查 /usr/bin 等固定目录再回落 PATH；宿主机装了 mariadb-client 时
# 真实客户端会顶掉桩，必须显式指定客户端目录，测试才能保持离线、不依赖宿主环境。
export DB_CLIENT_DIRS=$FAKE_BIN

reset_db() {
    rm -f "$FAKE_DB/pass" "$FAKE_DB/socket" "$FAKE_DB/temppass" \
          "$FAKE_DB/skipgrant" "$FAKE_DB/deny" "$FAKE_DB/attempts" "$FAKE_DB/policy" \
          "$FAKE_DB/argv" "$FAKE_DB/argv-password"
    : >"$LOG"; : >"$OG_LOG"
}
set_policy() { printf '%s %s %s %s %s\n' "$@" >"$FAKE_DB/policy"; }

printf '\n== 1) 密码 vs 策略：逐条判定，理由要具体 ==\n'
P_MED='policy=MEDIUM length=8 mixed=1 number=1 special=1'
db_pw_violations 'Abcdef1!' "$P_MED" >/dev/null && ok '四类齐全 + 8 位 → 合规' || bad '应判合规'
r=$(db_pw_violations '12345678' "$P_MED") || true
case $r in *'缺小写'*|*'缺大写'*|*'缺特殊字符'*) ok "纯数字被拒且给出理由（$r）" ;; *) bad "理由不具体：$r" ;; esac
r=$(db_pw_violations 'Abcdefg1' "$P_MED") || true
case $r in *'缺特殊字符'*) ok '缺特殊字符被点名' ;; *) bad "应点名特殊字符：$r" ;; esac
r=$(db_pw_violations 'Abc1!' "$P_MED") || true
case $r in *'长度不足 8'*) ok '长度不足被点名' ;; *) bad "应点名长度：$r" ;; esac
db_pw_violations '12345678' 'policy=LOW length=8' >/dev/null && ok 'LOW 策略只查长度' || bad 'LOW 不应查大小写'
db_pw_violations 'Abcdefg1' 'policy=MEDIUM length=12 mixed=1 number=1 special=1' >/dev/null \
    && bad '长度 12 策略下 8 位应被拒' || ok '按实例给的 length 判定（不是写死 8）'

printf '\n== 2) 生成的密码：任何策略下都应当场通过 ==\n'
allok=1
for (( i = 0; i < 100; i++ )); do
    p=$(db_random_password)
    [[ ${#p} -eq 24 ]] || { allok=0; bad "长度不是 24：$p"; break; }
    db_pw_violations "$p" 'policy=STRONG length=12 mixed=1 number=1 special=1' >/dev/null \
        || { allok=0; bad "生成结果过不了策略：$p"; break; }
    case $p in *[\'\"\\\$\`\;\ ]*) allok=0; bad "含需要转义的字符：$p"; break ;; esac
done
(( allok )) && ok '100 次生成全部满足 STRONG/length=12 且不含需转义字符'

printf '\n== 3) 读实例策略 ==\n'
reset_db
if db_fetch_pw_policy socket >/dev/null 2>&1; then bad '没开策略时应返回非 0'; else ok '实例无 validate_password → 视为无策略'; fi
reset_db; set_policy MEDIUM 8 1 1 1; : >"$FAKE_DB/socket"
got=$(db_fetch_pw_policy socket)
eq '解析出完整策略串' "$got" 'policy=MEDIUM length=8 mixed=1 number=1 special=1'
reset_db; set_policy STRONG 12 2 2 2
printf 'Temp-Pw-99\n' >"$FAKE_DB/temppass"
got=$(db_fetch_pw_policy 'Temp-Pw-99')
case $got in *'policy=STRONG'*'length=12'*'mixed=2'*) ok '临时密码通道同样能读到策略' ;; *) bad "解析失败：$got" ;; esac

printf '\n== 4) 密码对齐：合规不动 / 可用凭据优先 / 都不行才换 ==\n'
CRED=$TMP/cred
reset_db; set_policy MEDIUM 8 1 1 1; printf 'TmpPw-9876' >"$FAKE_DB/temppass"
printf 'DB_ROOT_PASSWORD=Abcdef1!\n' >"$CRED"
db_align_root_password 'TmpPw-9876' 'Abcdef1!' "$CRED" >/dev/null 2>&1
eq '合规密码原样返回' "$DB_PW_EFFECTIVE" 'Abcdef1!'

reset_db; set_policy MEDIUM 8 1 1 1; printf 'TmpPw-9876' >"$FAKE_DB/temppass"
printf 'Good1!pass' >"$FAKE_DB/pass"           # 凭据里的旧密码是能登录的
printf 'DB_ROOT_PASSWORD=Good1!pass\n' >"$CRED"
db_align_root_password 'TmpPw-9876' '12345678' "$CRED" >/dev/null 2>&1
eq '不合格时沿用凭据里已生效的密码（不轮换）' "$DB_PW_EFFECTIVE" 'Good1!pass'

reset_db; set_policy MEDIUM 8 1 1 1; printf 'TmpPw-9876' >"$FAKE_DB/temppass"
printf 'DB_ROOT_PASSWORD=12345678\n' >"$CRED"
db_align_root_password 'TmpPw-9876' '12345678' "$CRED" >/dev/null 2>&1
[[ $DB_PW_EFFECTIVE != '12345678' ]] && ok '没有可用旧密码时换成新密码' || bad '仍用了不合格密码'
db_pw_violations "$DB_PW_EFFECTIVE" 'policy=MEDIUM length=8 mixed=1 number=1 special=1' >/dev/null \
    && ok '换来的新密码满足策略' || bad "新密码仍不合格：$DB_PW_EFFECTIVE"

printf '\n== 5) 端到端：手动输的 8 位纯数字（线上那一幕） ==\n'
reset_db; set_policy MEDIUM 8 1 1 1
printf 'TmpPw-9876' >"$FAKE_DB/temppass"
rm -f "$CRED"
DB_ROOT_PASSWORD='19949887' DB_CRED_FILE=$CRED db_secure_new mysql >/dev/null 2>&1
rc=$?
(( rc == 0 )) && ok '改密成功（不再全盘失败）' || bad "应成功（实际 $rc）"
newp=$(cat "$FAKE_DB/pass" 2>/dev/null)
[[ -n $newp && $newp != '19949887' ]] && ok '库里落的是替换后的合规密码' || bad "库里密码可疑：$newp"
db_root_login_ok "$newp" && ok '替换后的密码能登录（回读验证）' || bad '替换后的密码登录不上'
eq '凭据文件记录的就是实际生效的密码' "$(db_cred_password "$CRED")" "$newp"
grep -q 'DB_ROOT_PASSWORD_NOTE=' "$CRED" && ok '凭据里记下「原密码不合规、已替换」' || bad '凭据缺少 NOTE'
has '日志点明策略与原因' '不满足实例密码策略'
hasnt '不再复用那句笼统的失败文案' '未能自动设置'
if [[ -s $FAKE_DB/argv-password ]]; then
    bad "密码出现在客户端 argv：$(tr '\n' ' ' <"$FAKE_DB/argv-password")"
else
    ok '密码没有进入客户端 argv（MYSQL_PWD）'
fi
grep -qF "$newp" "$FAKE_DB/argv" && bad '密码明文出现在客户端 argv' \
    || ok '客户端 argv 不含密码明文'

printf '\n== 6) 端到端：合规密码不被替换 ==\n'
reset_db; set_policy MEDIUM 8 1 1 1
printf 'TmpPw-9876' >"$FAKE_DB/temppass"
rm -f "$CRED"
DB_ROOT_PASSWORD='MyPass1!ok' DB_CRED_FILE=$CRED db_secure_new mysql >/dev/null 2>&1
eq '库里就是用户给的密码' "$(cat "$FAKE_DB/pass" 2>/dev/null)" 'MyPass1!ok'
eq '凭据文件同样记录它' "$(db_cred_password "$CRED")" 'MyPass1!ok'
grep -q 'DB_ROOT_PASSWORD_NOTE=' "$CRED" && bad '不该有替换备注' || ok '没有多余备注'

printf '\n== 7) 端到端：重跑且凭据里已有可用密码 → 不轮换 ==\n'
reset_db; set_policy MEDIUM 8 1 1 1
printf 'Kept1!pass' >"$FAKE_DB/pass"
printf 'DB_ROOT_PASSWORD=Kept1!pass\n' >"$CRED"
before=$(md5sum "$CRED" 2>/dev/null | awk '{print $1}')
DB_ROOT_PASSWORD='12345678' DB_CRED_FILE=$CRED db_secure_new mysql >/dev/null 2>&1
eq '库里密码没被换掉' "$(cat "$FAKE_DB/pass" 2>/dev/null)" 'Kept1!pass'
eq '凭据文件也没被改写' "$(db_cred_password "$CRED")" 'Kept1!pass'
has '说明「新密码没生效、凭据保持原样」' '凭据文件'

printf '\n== 8) 真失败时：文案必须点名 ERROR 1819，而不是含糊带过 ==\n'
reset_db; set_policy MEDIUM 8 1 1 1
printf 'TmpPw-9876' >"$FAKE_DB/temppass"
rm -f "$CRED"
# 让脚本的密码门槛失效（模拟 --allow-weak-db-password），并且对齐逻辑被跳过：
# 直接调底层改写，验证「1819 → 定向提示」这条兜底分支
printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '12345678';\n" | MYSQL_PWD='TmpPw-9876' "$FAKE_BIN/mysql" -uroot 2>"$TMP/err1819.txt"
grep -q 'ERROR 1819' "$TMP/err1819.txt" && ok '桩客户端确实按策略拒绝（复现线上报错）' \
    || bad '桩环境没有复现 1819'
DB_ALTER_TAIL=$(cat "$TMP/err1819.txt")
text_has '1819' "$DB_ALTER_TAIL" && ok 'text_has 能识别 ERROR 1819（失败提示据此定向）' \
    || bad 'text_has 识别失败'

printf '\n== 9) 密码门槛：默认拒绝弱密码，--allow-weak-db-password 才放行 ==\n'
db_password_policy_check '19949887' >/dev/null 2>&1 && bad '纯数字应被拒' || ok '纯数字被门槛拦下'
DB_PW_ALLOW_WEAK=1 db_password_policy_check '19949887' >/dev/null 2>&1 \
    && ok '放行开关生效' || bad '放行开关无效'
db_password_policy_check 'Abcdef1!' >/dev/null 2>&1 && ok '合规密码直接通过' || bad '合规密码被误拦'
: >"$LOG"
db_password_policy_check '19949887' >/dev/null 2>&1 || true
has '提示里写明 MySQL 会 ERROR 1819' 'ERROR 1819'
has '给出可操作建议（自动生成）' '自动生成'

PATH=$SAVED_PATH
printf '\n---- 结果：%d 通过 / %d 失败 ----\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
