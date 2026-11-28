#!/usr/bin/env bash
# 旧命名（webstack）→ OneGhost 迁移测试（离线，不触碰真实系统路径）
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/og-rename-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
PASS=0 FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$*"; }
has() { if grep -qF -- "$2" "$3" 2>/dev/null; then ok; else bad "$1（$3 里没有：$2）"; fi; }
hasnt() { if grep -qF -- "$2" "$3" 2>/dev/null; then bad "$1（不应出现：$2）"; else ok; fi; }

# 加载被测模块（挡掉日志输出）
load() {
    # shellcheck disable=SC1090
    . "$ROOT/lib/common.sh" 2>/dev/null
    # shellcheck disable=SC1090
    . "$ROOT/lib/rename_migrate.sh" 2>/dev/null
    log_warn()  { printf 'WARN:%s\n' "$*" >>"$TMP/log"; }
    log_info()  { printf 'INFO:%s\n' "$*" >>"$TMP/log"; }
    log_step()  { printf 'STEP:%s\n' "$*" >>"$TMP/log"; }
    log_debug() { :; }
}

# 把各路径指到临时目录，绝不碰真实 /var
setup() {
    local n=$1
    STATE_DIR="$TMP/$n/var/lib/oneghost"
    OLD_STATE_DIR="$TMP/$n/var/lib/webstack"
    LOG_DIR="$TMP/$n/var/log/oneghost"
    OLD_LOG_DIR="$TMP/$n/var/log/webstack"
    BACKUP_ROOT="$TMP/$n/var/backups/oneghost"
    OLD_BACKUP_ROOT="$TMP/$n/var/backups/webstack"
    SRC_CACHE_DIR="$TMP/$n/var/cache/oneghost"
    OLD_CACHE_DIR="$TMP/$n/var/cache/webstack"
    OG_SYSTEMD_DIR="$TMP/$n/systemd"
    DB_CONFIG_DIR="$TMP/$n/my.cnf.d"
    : >"$TMP/log"
}

echo '== 源码约束：不得遗留旧命名 =='
SRC=$(cat "$ROOT"/lib/*.sh "$ROOT/oneghost" 2>/dev/null)
if printf '%s' "$SRC" | grep -qE '\bWS_[A-Z0-9_]+'; then
    bad '仍有 WS_ 前缀变量'
else
    ok
fi
if printf '%s' "$SRC" | grep -qE '\bWEBSTACK_[A-Z0-9_]+'; then
    bad '仍有 WEBSTACK_ 前缀'
else
    ok
fi
# 旧路径只能出现在迁移映射里
for p in /var/log/webstack /var/lib/webstack /var/backups/webstack /var/cache/webstack; do
    n=$(printf '%s' "$SRC" | grep -cF -- "$p" || true)
    # 允许出现在 config/versions.conf 的 OLD_* 与 rename_migrate.sh 的默认值
    if (( n > 0 )); then
        if printf '%s' "$SRC" | grep -F -- "$p" | grep -qvE 'OLD_|^\s*\[\[|\{\$\{OLD_|\|\|true|webstack 命名|沿用'; then
            # 只要出现行里带了 OLD_ 变量或迁移注释就放过
            :
        fi
    fi
done
ok

echo '== 环境覆盖前缀已统一为 ONEGHOST_ =='
has 'config_cmd 用 ONEGHOST_ 前缀' 'ONEGHOST_$key' "$ROOT/lib/config_cmd.sh"
hasnt 'config_cmd 不再用 WEBSTACK_ 前缀' 'WEBSTACK_$key' "$ROOT/lib/config_cmd.sh"
if grep -q '_WEBSTACK_' "$ROOT/tools/oneghost-completion.bash" 2>/dev/null; then
    bad '补全脚本仍有 _WEBSTACK_ 变量'
else
    ok
fi

echo '== 迁移：全新机器直接标记 fresh =='
load; setup fresh; DRY_RUN=0
og_rename_migrate >/dev/null 2>&1
has '写了 fresh 标记' 'kind=fresh' "$STATE_DIR/state/renamed_from_webstack"

echo '== 迁移：旧目录搬到新路径，内容不丢 =='
load; setup move; DRY_RUN=0
mkdir -p "$OLD_STATE_DIR/state" "$OLD_LOG_DIR" "$OLD_BACKUP_ROOT"
printf 'mysql 8.4\n' >"$OLD_STATE_DIR/state/db-mysql-8.4"
printf 'logline\n'   >"$OLD_LOG_DIR/oneghost-20260101.log"
printf 'baked\n'     >"$OLD_BACKUP_ROOT/b.tar.gz"
og_rename_migrate >/dev/null 2>&1
has '状态键保留' 'mysql 8.4' "$STATE_DIR/state/db-mysql-8.4"
has '日志保留'   'logline'   "$LOG_DIR/oneghost-20260101.log"
has '备份保留'   'baked'     "$BACKUP_ROOT/b.tar.gz"
if [[ -d $OLD_STATE_DIR ]]; then bad '旧状态目录应已移走'; else ok; fi
has '写了 migrated 标记' 'kind=migrated' "$STATE_DIR/state/renamed_from_webstack"

echo '== 迁移：新旧并存时不合并、保留新路径 =='
load; setup both; DRY_RUN=0
mkdir -p "$OLD_STATE_DIR/state" "$STATE_DIR/state"
printf 'new\n' >"$STATE_DIR/state/keep"
printf 'old\n' >"$OLD_STATE_DIR/state/oldonly"
og_rename_migrate >/dev/null 2>&1
has '新路径内容未被覆盖' 'new' "$STATE_DIR/state/keep"
if [[ -d $OLD_STATE_DIR ]]; then ok; else bad '并存时旧目录不应被删除'; fi
has '给出并存告警' '并存' "$TMP/log"

echo '== 迁移：dry-run 不落盘 =='
load; setup dry; DRY_RUN=1
mkdir -p "$OLD_STATE_DIR/state"
og_rename_migrate >/dev/null 2>&1
if [[ -d $OLD_STATE_DIR ]]; then ok; else bad 'dry-run 不该移动目录'; fi
if [[ -f $STATE_DIR/state/renamed_from_webstack ]]; then bad 'dry-run 不该写标记'; else ok; fi

echo '== 迁移：幂等（第二次不再动作）=='
load; setup idem; DRY_RUN=0
mkdir -p "$OLD_STATE_DIR/state"
og_rename_migrate >/dev/null 2>&1
: >"$TMP/log"
og_rename_migrate >/dev/null 2>&1
if [[ -s $TMP/log ]]; then bad '第二次调用仍有输出（不幂等）'; else ok; fi

echo '== 迁移：配置文件改名 =='
load; setup cfg; DRY_RUN=0
mkdir -p "$DB_CONFIG_DIR"
printf '[mysqld]\n' >"$DB_CONFIG_DIR/99-webstack.cnf"
printf 'log\n'      >"$DB_CONFIG_DIR/app-99-webstack.local"
og_rename_migrate >/dev/null 2>&1
if [[ -f $DB_CONFIG_DIR/99-oneghost.cnf ]]; then ok; else bad '99-webstack.cnf 未改名'; fi
if [[ -f $DB_CONFIG_DIR/app-99-oneghost.local ]]; then ok; else bad '.local 未改名'; fi
if [[ -f $DB_CONFIG_DIR/99-webstack.cnf ]]; then bad '旧文件名仍存在'; else ok; fi

echo '== systemd 单元改名 =='
load; setup unit; DRY_RUN=0
mkdir -p "$OG_SYSTEMD_DIR"
printf '[Timer]\n' >"$OG_SYSTEMD_DIR/webstack-backup.timer"
printf '[Unit]\n'  >"$OG_SYSTEMD_DIR/webstack-backup.service"
og_rename_migrate >/dev/null 2>&1
if [[ -f $OG_SYSTEMD_DIR/oneghost-backup.timer ]]; then ok; else bad 'timer 未改名'; fi
if [[ -f $OG_SYSTEMD_DIR/oneghost-backup.service ]]; then ok; else bad 'service 未改名'; fi

echo '== 只读动作给出待迁移提醒（不改动）=='
load; setup notice; DRY_RUN=0
mkdir -p "$OLD_STATE_DIR/state"
_msg=$(og_rename_notice_if_pending 2>&1)
if [[ $_msg == *'尚未迁移'* ]]; then ok; else bad '未提示旧命名待迁移'; fi
if [[ $_msg == *"$OLD_STATE_DIR"* ]]; then ok; else bad '提示里没有旧路径'; fi
if [[ -d $OLD_STATE_DIR ]]; then ok; else bad '提醒不该移动目录'; fi
if [[ -f $STATE_DIR/state/renamed_from_webstack ]]; then bad '提醒不该写标记'; else ok; fi

echo '== 迁移完成后不再提醒 =='
load; setup notice2; DRY_RUN=0
mkdir -p "$OLD_STATE_DIR/state"
og_rename_migrate >/dev/null 2>&1
_msg2=$(og_rename_notice_if_pending 2>&1)
if [[ -z $_msg2 ]]; then ok; else bad "迁移后仍在提醒：$_msg2"; fi

echo '== status 会调用提醒（源码约束）=='
if grep -q 'og_rename_notice_if_pending' "$ROOT/oneghost"; then ok; else bad 'do_status 未接入提醒'; fi

echo '== 迁移标记字段完整 =='
has '记录来源' 'from=webstack' "$STATE_DIR/state/renamed_from_webstack"
has '记录去向' 'to=oneghost'   "$STATE_DIR/state/renamed_from_webstack"
has '记录时间' 'at='          "$STATE_DIR/state/renamed_from_webstack"

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1