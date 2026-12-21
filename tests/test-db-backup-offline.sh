#!/usr/bin/env bash
# ===========================================================================
# tests/test-db-backup-offline.sh —— 全库逻辑备份 / 升级前自动备份
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-dbbak.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望 '${2:-}'，实际 '${1:-}'）"; fi; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未出现：$2）" ;; esac; }
not_has() { case ${1:-} in *"$2"*) bad "$3（不应出现：$2）" ;; *) ok "$3" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/db.sh"
# shellcheck disable=SC1091
. "$ROOT/config/versions.conf"

STATE_DIR=$TMP/state; mkdir -p "$STATE_DIR/state"
BACKUP_ROOT=$TMP/backups
OG_BACKUP_DIR=$TMP/backups/20261115-120000
OG_LOG=$TMP/log; : >"$OG_LOG"
DB_CRED_FILE=$TMP/cred
DB_PORT=3306
LOG_LEVEL=ERROR
DRY_RUN=0
DB_CLIENT_DIRS=$TMP/bin
mkdir -p "$TMP/bin" "$OG_BACKUP_DIR"

DUMP_ARGS=$TMP/dump-args
DUMP_ENV=$TMP/dump-env
cat >"$TMP/bin/mariadb-dump" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DUMP_ARGS"
printf 'MYSQL_PWD=%s\n' "${MYSQL_PWD:-}" >>"$DUMP_ENV"
[[ ${DUMP_MODE:-ok} == fail ]] && exit 1
printf 'CREATE DATABASE demo;\nUSE demo;\nCREATE TABLE t (id int);\n'
EOF
chmod +x "$TMP/bin/mariadb-dump"
export DUMP_ARGS DUMP_ENV DUMP_MODE=ok

db_server_present() { return 0; }
db_installed_type() { printf 'mariadb'; }
# 连接预检：测试环境没有真实数据库，直接放行。
# （真实场景里连不上会跳过备份并说明原因，见 db.sh 的「无法登录本机数据库」）
db_root_login_ok() { return 0; }
db_root_socket_ok() { return 0; }

echo '== 1) 有凭据：TCP + 一致性参数 + 600/700 + 内容可解压 =='
printf 'DB_ROOT_PASSWORD=s3cret\nDB_ROOT_PASSWORD_STATUS=ok\n' >"$DB_CRED_FILE"
chmod 600 "$DB_CRED_FILE"
out=$(db_backup_dump "$TMP/db" '测试备份' 2>&1); rc=$?
eq "$rc" '0' '备份返回 0'
has "$out" '测试备份已生成' '输出备份路径'
file=$(find "$TMP/db" -name 'db-mariadb-*.sql.gz' -type f 2>/dev/null | head -n1)
[[ -n $file && -f $file ]] && ok '生成 .sql.gz' || bad '没有生成 .sql.gz'
eq "$(stat -c %a "$TMP/db" 2>/dev/null)" '700' '备份目录 700'
eq "$(stat -c %a "$file" 2>/dev/null)" '600' '备份文件 600'
gzip -t "$file" 2>/dev/null && ok 'gzip 完整' || bad 'gzip 损坏'
has "$(gzip -dc "$file" 2>/dev/null)" 'CREATE DATABASE demo;' '备份内容是真实 dump'
args=$(cat "$DUMP_ARGS")
for a in --single-transaction --quick --routines --events --triggers --all-databases --default-character-set=utf8mb4; do
    has "$args" "$a" "dump 参数 $a"
done
has "$args" '--protocol=tcp -h127.0.0.1 -P 3306 -uroot' '有凭据走 TCP 127.0.0.1'
eq "$(cat "$DUMP_ENV")" 'MYSQL_PWD=s3cret' '密码走 MYSQL_PWD 环境变量'
stdout=$(db_backup_dump "$TMP/db2" '静默测试' 2>/dev/null)
eq "$stdout" '' 'stdout 不输出日志（不污染命令替换）'

echo '== 1b) 跨版本降级备份只导业务库 =='
# 12.3 的 mysql 系统库（mysql.proc 22 列）导入 11.8（21 列）会直接失败，
# 所以降级备份不能落回 --all-databases。
_db_list_user_databases() { printf 'app\nshop\n'; }
: >"$DUMP_ARGS"
out=$(db_backup_dump "$TMP/db-nosys" '降级备份' no-system 2>&1); rc=$?
eq "$rc" '0' '降级备份返回 0'
args=$(cat "$DUMP_ARGS")
has "$args" '--databases app shop' '只导出业务库'
not_has "$args" '--all-databases' '不导出 mysql 系统库'
out=$(db_backup_dump "$TMP/db-nosys" '降级备份' no-system 2>&1)
has "$out" '业务库' '日志说明只导业务库'
# 没有业务库时也不能退回全库导出
_db_list_user_databases() { :; }
: >"$DUMP_ARGS"
out=$(db_backup_dump "$TMP/db-empty" '空业务库备份' no-system 2>&1); rc=$?
eq "$rc" '0' '没有业务库时仍生成可校验文件'
eq "$(wc -c <"$DUMP_ARGS" | tr -d ' ')" '0' '没有业务库时不调用 dump'
file=$(find "$TMP/db-empty" -name '*.sql.gz' -type f 2>/dev/null | head -n1)
gzip -t "$file" 2>/dev/null && ok '空备份是合法 gzip' || bad '空备份不是合法 gzip'

echo '== 1c) 跨版本账号与授权单独导出/回放 =='
_db_root_query() {
    case $1 in
        *'FROM mysql.user'*) printf 'appuser\tlocalhost\nmanual\t%%\n' ;;
        *'SHOW CREATE USER'*appuser*) printf "CREATE USER 'appuser'@'localhost' IDENTIFIED BY PASSWORD '*abc'" ;;
        *'SHOW CREATE USER'*manual*) printf "CREATE USER 'manual'@'%%' IDENTIFIED BY PASSWORD '*def'" ;;
        *'SHOW GRANTS FOR'*appuser*) printf "GRANT USAGE ON *.* TO 'appuser'@'localhost'\nGRANT ALL PRIVILEGES ON \`app\`.* TO 'appuser'@'localhost'\n" ;;
        *'SHOW GRANTS FOR'*manual*) printf "GRANT SELECT ON \`app\`.* TO 'manual'@'%%'\n" ;;
    esac
}
out=$(db_accounts_dump "$TMP/accounts.sql" 2>&1); rc=$?
eq "$rc" '0' '账号导出返回 0'
eq "$(stat -c %a "$TMP/accounts.sql" 2>/dev/null)" '600' '账号文件 600'
acc=$(cat "$TMP/accounts.sql")
has "$acc" "CREATE USER IF NOT EXISTS 'appuser'@'localhost'" '包含用户定义（幂等）'
has "$acc" 'GRANT ALL PRIVILEGES ON' '包含授权'
has "$acc" 'FLUSH PRIVILEGES;' '结尾刷新权限'
not_has "$acc" "'root'@" '不导出 root（目标安装会重建）'
has "$acc" ';' '每条语句有分号'

cat >"$TMP/fake-client" <<'CLIENT'
#!/usr/bin/env bash
cat >"$RESTORE_OUT"
CLIENT
chmod +x "$TMP/fake-client"
out=$( (
    db_client_bin() { printf '%s' "$TMP/fake-client"; }
    db_root_socket_ok() { return 0; }
    db_cred_password() { :; }
    db_socket_opt() { :; }
    export RESTORE_OUT=$TMP/restore.sql
    db_accounts_restore "$TMP/accounts.sql"
) 2>&1 )
rc=$?
eq "$rc" '0' '账号回放返回 0'
cmp -s "$TMP/accounts.sql" "$TMP/restore.sql" && ok '回放内容与导出文件一致' || bad '回放内容不一致'

echo '== 2) 无凭据：回落本地 socket =='
rm -f "$DB_CRED_FILE"
: >"$DUMP_ARGS"; : >"$DUMP_ENV"
out=$(db_backup_dump "$TMP/db-socket" 'socket 备份' 2>&1); rc=$?
eq "$rc" '0' '无凭据也能备份（socket）'
has "$(cat "$DUMP_ARGS")" '--protocol=socket' '无凭据走 socket'
eq "$(cat "$DUMP_ENV")" 'MYSQL_PWD=' '无凭据不传 MYSQL_PWD'

echo '== 3) dump 失败：删除半成品并返回 1 =='
printf 'DB_ROOT_PASSWORD=s3cret\n' >"$DB_CRED_FILE"
export DUMP_MODE=fail
db_backup_dump "$TMP/db-fail" '失败备份' >/dev/null 2>&1; rc=$?
eq "$rc" '1' 'dump 失败返回 1'
left=$(find "$TMP/db-fail" -name '*.sql.gz' 2>/dev/null | wc -l)
eq "$left" '0' '失败后不残留半成品'
export DUMP_MODE=ok

echo '== 4) 没有数据库服务端：跳过且返回 0 =='
db_server_present() { return 1; }
out=$(db_backup_dump "$TMP/db-none" '空备份' 2>&1); rc=$?
eq "$rc" '0' '无服务端不视为失败'
has "$out" '跳过数据库备份' '明确提示跳过'
[[ ! -e $TMP/db-none ]] && ok '不创建空备份目录' || bad '无服务端仍创建目录'
db_server_present() { return 0; }

echo '== 5) dry-run：不执行 dump、不写文件 =='
DRY_RUN=1
: >"$DUMP_ARGS"
out=$(db_backup_dump "$TMP/db-dry" '预演备份' 2>&1); rc=$?
eq "$rc" '0' 'dry-run 返回 0'
has "$out" '[dry-run]' 'dry-run 提示'
[[ ! -s $DUMP_ARGS ]] && ok 'dry-run 未调用 dump' || bad 'dry-run 调用了 dump'
[[ ! -e $TMP/db-dry ]] && ok 'dry-run 不创建目录' || bad 'dry-run 创建了目录'
DRY_RUN=0

echo '== 6) 升级计划含数据库：确认后先备份再执行 =='
# shellcheck disable=SC1091
. "$ROOT/lib/upgrade.sh"
declare -A OPT=()
ASSUME_YES=1
PKG_MGR=apt
OG_BACKUP_DIR=$TMP/up
: >"$TMP/backup-calls"; : >"$TMP/up-actions"
upgrade_plan() { UP_ACTIONS=('db|mariadb|12.3|12.4|mariadb-server'); }
upgrade_apply() { printf 'apply\n' >>"$TMP/up-actions"; }
apt_update_once() { :; }
db_backup_dump() { printf '%s\n' "$1" >>"$TMP/backup-calls"; return "${BACKUP_RC:-0}"; }
out=$(do_upgrade 2>&1); rc=$?
eq "$rc" '0' '带数据库升级返回 0'
has "$(cat "$TMP/backup-calls")" "$TMP/up/db-pre-upgrade" '升级前备份到 db-pre-upgrade'
has "$(cat "$TMP/up-actions")" 'apply' '备份后执行升级'

: >"$TMP/backup-calls"; : >"$TMP/up-actions"
BACKUP_RC=1
out=$(do_upgrade 2>&1); rc=$?
eq "$rc" '1' '备份失败则升级返回 1'
has "$out" '已中止升级' '明确告知已中止'
[[ ! -s $TMP/up-actions ]] && ok '备份失败不执行升级' || bad '备份失败仍执行了升级'
BACKUP_RC=0

: >"$TMP/backup-calls"; : >"$TMP/up-actions"
DB_BACKUP_BEFORE_UPGRADE=no
out=$(do_upgrade 2>&1); rc=$?
eq "$rc" '0' '关闭自动备份后仍可升级'
[[ ! -s $TMP/backup-calls ]] && ok '关闭开关后不备份' || bad '关闭开关仍备份'
has "$out" '跳过升级前数据库备份' '明确提示跳过备份'
DB_BACKUP_BEFORE_UPGRADE=yes

echo '== 连不上数据库时跳过备份而不是失败 =='
DBB=$(cat "$ROOT/lib/db.sh")
if [[ $DBB == *'无法登录本机数据库'* ]]; then ok '有连接预检'; else bad '缺连接预检'; fi
if [[ $DBB == *'跳过数据库备份'* ]]; then ok '连不上时跳过'; else bad '连不上时仍会失败'; fi
# 跳过时必须返回 0，否则备 Overall 仍判失败
_dbb_seg=$(printf '%s\n' "$DBB" | awk '/无法登录本机数据库/,/^    fi$/')
if [[ $_dbb_seg == *'return 0'* ]]; then
    ok '跳过时返回成功'
else
    bad '跳过时仍返回非 0（备份整体会判失败）'
fi
# 行为验证：连不上 → 不产生文件、返回 0
_out=$(bash -c '
    . "$1/lib/common.sh" 2>/dev/null; . "$1/lib/db.sh" 2>/dev/null
    db_server_present(){ return 0; }
    db_dump_bin(){ echo /bin/true; }
    db_installed_type(){ echo mysql; }
    db_cred_password(){ return 1; }
    db_root_socket_ok(){ return 1; }
    log_warn(){ echo "WARN: $*"; }; log_info(){ :; }; log_error(){ :; }
    db_backup_dump "$2/db" T; echo "rc=$?"' _ "$ROOT" "$TMP" 2>/dev/null)
if [[ $_out == *'跳过数据库备份'* && $_out == *'rc=0'* ]]; then
    ok '连不上时跳过且返回 0'
else
    bad "连不上时行为异常：$_out"
fi

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
