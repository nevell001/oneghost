#!/usr/bin/env bash
# ===========================================================================
# tests/test-status-perf-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：status 不得因 systemctl 逐单元调用而变慢
#
# 背景：实测 `oneghost status` 耗时 27.6 秒，但 CPU 时间只有 0.01s——完全卡在
# I/O 等待上。原因是展示服务状态时对每个单元各调一次 `systemctl is-active`
# 与 `is-enabled`，十几次调用在 D-Bus/socket 异常时每次都等超时。
#
# 本次断言（源码级，行为已在真机验证）：
#   1) 单元状态改为一次批量查询（is-active / is-enabled 各一次）
#   2) 批量查询带超时兜底
#   3) fail2ban 的单次查询也带超时
#   4) 输出仍按单元顺序对齐（mapfile 与参数同序）
#
# 用法：bash tests/test-status-perf-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未找到：$2）" ;; esac; }
hasnt(){ case ${1:-} in *"$2"*) bad "$3（不应出现：$2）" ;; *) ok "$3" ;; esac; }

SW=$(cat "$ROOT/oneghost")
FB=$(cat "$ROOT/lib/fail2ban.sh")

echo '== 1) 批量查询替换逐单元调用 =='
# 收集单元后应当只做一次 is-active / is-enabled
has "$SW" '_ws_service_states()' '提取共用的服务状态辅助函数'
has "$SW" 'done < <(_ws_service_states)' 'text 模式改用辅助函数'
has "$SW" 'show_units+=(' '辅助函数内收集待展示的单元列表'
has "$SW" 'is-active "${show_units[@]}"' '一次查询所有单元的 active 状态'
has "$SW" 'is-enabled "${show_units[@]}"' '一次查询所有单元的 enabled 状态'
has "$SW" 'mapfile -t act_arr' 'active 结果按行映射回数组'
has "$SW" 'mapfile -t en_arr' 'enabled 结果按行映射回数组'
# 旧写法：在循环里对单个单元各查两次
hasnt "$SW" 'systemctl is-active "$u"' '不再逐个查 active（固定名单）'
hasnt "$SW" 'systemctl is-active "$pu"' '不再逐个查 active（PHP-FPM）'
# text 与 json 都必须走同一条批量路径，否则只修一种模式等于没修
eq_json=$(printf '%s' "$SW" | grep -c 'while IFS=.*read -r _su _sa _se')
[[ $eq_json -ge 2 ]] && ok "text / json 共用辅助函数（${eq_json} 处）" || bad "只有 ${eq_json} 处使用辅助函数，两种模式应统一" 

echo '== 2) 超时兜底 =='
has "$SW" 'sc_cmd=(timeout 5 systemctl)' '批量查询带 5 秒超时'
has "$FB" 'ws_systemctl_probe is-active' 'fail2ban 状态查询走带超时的封装'
# timeout 不存在时要能回退，不能因为缺命令就报错
has "$SW" 'command -v timeout >/dev/null 2>&1 && sc_cmd=(timeout 5 systemctl)' '无 timeout 时回退到裸 systemctl'
# timeout(1) 看不到 shell 函数，所以封装内部对「systemctl 是函数」的情况
# 退回纯 shell 计时——否则单元测试的 systemctl 桩会被绕过
has "$(cat "$ROOT/lib/common.sh")" 'declare -F systemctl >/dev/null 2>&1' '封装兼容 shell 函数形式的 systemctl'
has "$(cat "$ROOT/lib/common.sh")" '_ws_systemctl_with_timeout' '带超时的统一封装函数'

echo '== 3) 输出顺序对齐 =='
# mapfile 按行读取，systemctl 多单元输出与参数同序，索引必须一一对应
has "$SW" '"${act_arr[i]:-unknown}"' 'active 状态按索引取值'
has "$SW" '"${en_arr[i]:-unknown}"' 'enabled 状态按索引取值'
has "$SW" 'for i in "${!show_units[@]}"' '按单元下标遍历输出'

echo '== 4) 保留原有展示范围 =='
# 固定名单与版本化 PHP-FPM 单元都要覆盖
for u in nginx mariadb mysql php-fpm redis-server memcached postgresql fail2ban; do
    has "$SW" "$u" "固定名单仍包含 $u"
done
has "$SW" 'php[0-9.]+-fpm' '仍扫描版本化 PHP-FPM 单元'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1