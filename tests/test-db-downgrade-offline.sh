#!/usr/bin/env bash
# ===========================================================================
# tests/test-db-downgrade-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：db-downgrade 的判定逻辑与破坏性防护
#
# 跨大版本降级是不可逆操作，代码正确性比功能多少更重要。这里验证的是
# 「什么情况下必须拒绝」以及「哪些动作绝不能做」，而不是真的跑一遍降级。
#
# 关键保护（少任何一条都会造成数据事故）：
#   1) 目标高于当前 → 必须拒绝（那是升级，走 db-upgrade）
#   2) 目标等于当前分支 → 必须拒绝（补丁降级用包管理器，不需要重建数据目录）
#   3) 目标不在允许清单 → 必须拒绝
#   4) MariaDB / MySQL 之间切换 → 不支持
#   5) 卸载软件包时不能带 --purge（会把数据目录一起删）
#   6) 数据目录只「改名移走」，绝不 rm -rf
#   7) 备份失败必须中止，不能继续往下做破坏性操作
#   8) 无 -y/--force 时必须二次确认
#
# 用法：bash tests/test-db-downgrade-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-dbd.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${2:-} == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '${2:-}'）"; fi; }
# 用 stdin 传内容而不是 <<<"$1"：内容超过约 128KB 时，<<< 会把它变成 grep 的
# 命令行参数，触发 "Argument list too long"，断言全部失败且原因极难看出
# （实测 oneghost 长到 132KB 后，9 个测试文件同时挂掉）。
# 两个坑叠在一起，必须同时避开：
#  1) <<<"$1" 在内容 >128KB 时变成 grep 命令行参数 → "Argument list too long"
#  2) `printf | grep -q` 在 pipefail 下：grep 命中即退出，printf 收到 SIGPIPE(141)，
#     管道整体判为失败 → 断言反向失败（看起来像「内容里没有」，实际是有的）
# 因此用 here-string 换成变量 + grep 直接读文件/stdin，不参与管道状态。
has() {
    local _content=${1:-} _pat=$2 _name=$3
    local _tmp
    _tmp=$(mktemp "${TMPDIR:-/tmp}/ws-assert.XXXXXX") || { bad "$_name（临时文件创建失败）"; return; }
    printf '%s' "$_content" >"$_tmp"
    if grep -qF -- "$_pat" "$_tmp"; then ok "$_name"; else bad "$_name（输出里没有：$_pat）"; fi
    rm -f "$_tmp"
}
hasnt() { if grep -qF -- "$2" <<<"${1:-}"; then bad "$3（不应出现：$2）"; else ok "$3"; fi; }

SRC=$(cat "$ROOT/lib/db.sh")

echo '== 1) 动作已接入主入口 =='
ENTRY=$(cat "$ROOT/oneghost")
has "$ENTRY" 'db-downgrade)' '主入口有 db-downgrade 分支'
has "$ENTRY" 'db-downgrade' '动作白名单含 db-downgrade'
has "$ENTRY" '数据库跨大版本降级（db-downgrade）' '帮助里有降级说明'

echo '== 2) 方向校验：高/同/非法 都必须拒绝 =='
has "$SRC" '这是升级，请用 db-upgrade' '目标更高时引导到 db-upgrade'
has "$SRC" '补丁降级请直接用包管理器' '同分支时引导到包管理器'
has "$SRC" '不在允许清单内' '清单外版本拒绝'
has "$SRC" '_dbu_choice_valid' '用统一的清单校验'

echo '== 3) 破坏性动作的边界 =='
# 卸载必须用 remove，不能 purge（purge 会删配置文件与数据目录）
if sed -n '/^_dbd_remove_packages()/,/^}/p' "$ROOT/lib/db.sh" | grep -qE 'apt-get (purge|remove)'; then
    if sed -n '/^_dbd_remove_packages()/,/^}/p' "$ROOT/lib/db.sh" | grep -q 'apt-get purge'; then
        bad '卸载使用了 apt-get purge（会删数据目录）'
    else
        ok '卸载使用 apt-get remove（不删数据目录）'
    fi
else
    bad '未找到卸载命令'
fi
# 移走数据目录只能用 mv
has "$SRC" 'mv -- "$d" "$moved"' '数据目录用 mv 移走'
if sed -n '/^_dbd_move_datadir()/,/^}/p' "$ROOT/lib/db.sh" | grep -qE 'rm -rf'; then
    bad '移动数据目录的函数里出现 rm -rf'
else
    ok '移动数据目录未使用 rm -rf'
fi
has "$SRC" 'pre-downgrade-' '移走的目录带可识别后缀'

echo '== 4) 备份失败必须中止 =='
body=$(sed -n '/^db_downgrade_execute()/,/^}/p' "$ROOT/lib/db.sh")
has "$body" '降级前数据库备份失败，已中止' '备份失败明确中止'
has "$body" 'gzip -t' '备份做完整性校验'
has "$body" '未生成有效的数据库备份文件' '空备份拒绝继续'
# 备份必须在停服/卸载之前
_ln_backup=$(grep -n 'db_backup_dump' "$ROOT/lib/db.sh" | grep -A0 '' | tail -1 | cut -d: -f1)
_parts=$(sed -n '/^db_downgrade_execute()/,/^}/p' "$ROOT/lib/db.sh")
_b=$(printf '%s\n' "$_parts" | grep -n 'db_backup_dump' | head -1 | cut -d: -f1)
_s=$(printf '%s\n' "$_parts" | grep -n '_dbd_stop_service' | head -1 | cut -d: -f1)
_u=$(printf '%s\n' "$_parts" | grep -n '_dbd_remove_packages' | head -1 | cut -d: -f1)
_m=$(printf '%s\n' "$_parts" | grep -n '_dbd_move_datadir' | head -1 | cut -d: -f1)
if [[ -n $_b && -n $_s && -n $_u && -n $_m ]] && (( _b < _s && _s < _u && _u < _m )); then
    ok '步骤顺序：备份 → 停服 → 卸包 → 移目录'
else
    bad "步骤顺序异常（backup=${_b:-?} stop=${_s:-?} uninstall=${_u:-?} move=${_m:-?}）"
fi
# 账号必须在导入业务库之前回放：库里的视图 / 存储过程带 DEFINER，账号不存在会失败
_a=$(printf '%s\n' "$_parts" | grep -n 'db_accounts_restore' | head -1 | cut -d: -f1)
_i=$(printf '%s\n' "$_parts" | grep -n '_restore_db_apply' | head -1 | cut -d: -f1)
if [[ -n $_a && -n $_i ]] && (( _a < _i )); then
    ok '账号回放早于业务库导入（DEFINER 可用）'
else
    bad "账号回放顺序异常（accounts=${_a:-?} import=${_i:-?}）"
fi

echo '== 5) 导入失败时不丢数据，并给出手工路径 =='
has "$body" '数据库当前是**空实例**，数据未丢失' '导入失败说明数据未丢失'
has "$body" '原数据目录' '导入失败时指出原数据目录位置'
has "$body" 'oneghost restore --file' '给出重试命令'

echo '== 6) 二次确认 =='
main_body=$(sed -n '/^db_downgrade_main()/,/^}/p' "$ROOT/lib/db.sh")
has "$main_body" '请再次输入 yes 确认' '有二次确认提示'
has "$main_body" 'yes' '要求输入 yes'
has "$main_body" 'DRY_RUN' '支持 dry-run'
has "$main_body" '已取消，未做任何变更' '取消时明确说明零变更'

echo '== 7) 复用而不是重造 =='
has "$SRC" '_dbu_choice_valid' '复用版本清单校验'
has "$SRC" '_restore_db_apply' '复用备份恢复函数'
has "$SRC" 'db_backup_dump' '复用备份函数'
has "$SRC" "'降级前数据库备份' no-system" '降级备份排除 mysql 系统库'
has "$SRC" 'db_accounts_dump' '降级前导出数据库账号'
has "$SRC" 'db_accounts_restore' '目标实例恢复数据库账号'
has "$SRC" '恢复数据库账号失败' '账号恢复失败有明确处理'
has "$SRC" 'ws_systemctl_mutate stop' '停服用带超时的封装'

echo '== 8) 关键函数存在且不调用不存在的助手 =='
for f in db_downgrade_plan db_downgrade_show_plan db_downgrade_execute db_downgrade_main \
         _dbd_stop_service _dbd_remove_packages _dbd_move_datadir _dbd_verify_restore; do
    if grep -qE "^${f}\(\)" "$ROOT/lib/db.sh"; then ok "定义 ${f}"; else bad "缺少 ${f}"; fi
done
# 曾经误用两个不存在的函数名
dbd_body=$(sed -n '/^db_downgrade_plan()/,/^# 降级入口/p' "$ROOT/lib/db.sh")
hasnt "$dbd_body" 'db_restore_from_file' '未调用不存在的 db_restore_from_file'
hasnt "$dbd_body" 'db_cli_root_exec' '未调用不存在的 db_cli_root_exec'

echo '== 9) 同分支降级给出可直接执行的命令 =='
has "$SRC" '--allow-downgrades' 'apt 降级命令含 --allow-downgrades'
has "$SRC" 'dnf -y downgrade' 'dnf 降级命令正确'

echo '== 10) 失败自动回滚 =='
has "$SRC" 'DBD_OLD_PKGS=' '记录旧版软件包清单'
has "$SRC" 'DBD_OLD_SERVICE_ACTIVE=1' '记录旧服务运行状态'
has "$SRC" '_dbd_restore_env' '回滚时恢复版本变量'
has "$SRC" '装回旧包' '回滚会装回旧包'
has "$SRC" '旧数据目录已恢复' '回滚会恢复旧数据目录'
has "$SRC" '旧服务已启动' '回滚会启动旧服务'
has "$body" "_dbd_rollback '卸载目标版本软件包失败'" '卸载失败触发回滚'
has "$body" "_dbd_rollback '移动原数据目录失败'" '移动目录失败触发回滚'
has "$body" "_dbd_rollback '导入降级前备份失败'" '导入失败触发回滚'
has "$SRC" '.failed-downgrade-' '目标数据目录改名保留而不是删除'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
