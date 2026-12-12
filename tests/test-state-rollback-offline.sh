#!/usr/bin/env bash
# 离线回归：state_set 失败不再静默；回滚备份缺失时不能删当前文件。
set -uo pipefail
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-state.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == ${2:-} ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
OG_LOG=$TMP/ws.log
: >"$OG_LOG"
STATE_DIR=$TMP/state

state_set demo value
eq "$?" '0' 'state_set 成功返回 0'
eq "$(cat "$STATE_DIR/state/demo" 2>/dev/null)" 'value' '状态文件写入内容'

STATE_DIR=/dev/null
state_set demo value
eq "$?" '1' '状态目录不可写时返回非 0'
grep -q '无法创建状态目录' "$OG_LOG" && ok '状态目录失败有告警' || bad '状态目录失败无告警'

STATE_DIR=$TMP/state
printf 'keep\n' >"$TMP/target"
OG_CHANGED_DST=("$TMP/target")
OG_CHANGED_BAK=("$TMP/missing-backup")
rollback_since 0
[[ -f $TMP/target && $(cat "$TMP/target") == keep ]] \
    && ok '备份文件缺失时保留当前文件' || bad '备份文件缺失时删掉了当前文件'
grep -q '备份缺失，保留当前文件' "$OG_LOG" && ok '备份缺失有明确日志' || bad '备份缺失无日志'

printf 'new\n' >"$TMP/new-target"
OG_CHANGED_DST=("$TMP/new-target")
OG_CHANGED_BAK=("")
rollback_since 0
[[ ! -e $TMP/new-target ]] && ok '本次新建文件仍会被移除' || bad '新建文件未移除'

printf '\n合计：%d 通过 / %d 失败\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
