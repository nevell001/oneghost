#!/usr/bin/env bash
# 帮助输出测试：精简版一屏可读，完整版保留全部细节。
# 目的：防止「为了加功能，把 --help 又撑回 400 行」。
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0 FAIL=0
ok(){ PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }

_h(){ bash "$ROOT/oneghost" "$@" 2>&1; }

SHORT=$(_h --help)
FULL=$(_h --help all)

echo '== 精简帮助 =='
n=$(printf '%s\n' "$SHORT" | wc -l | tr -d ' ')
# 一屏以 60 行为界；再长就要滚动，失去「一目了然」的意义
if (( n <= 60 )); then ok "精简版不超过 60 行（实际 $n）"; else bad "精简版过长（$n 行）"; fi
[[ $SHORT == *'用法'* ]] && ok '含用法' || bad '缺用法'
[[ $SHORT == *'常用动作'* ]] && ok '含常用动作' || bad '缺常用动作'
[[ $SHORT == *'示例'* ]] && ok '含示例' || bad '缺示例'
[[ $SHORT == *'--help all'* ]] && ok '提示有完整版入口' || bad '未提示 --help all'

# 最常用的几个动作必须在精简版里出现，否则用户还得翻完整版
for a in install status health vhost https backup restore; do
    if [[ $SHORT == *"$a"* ]]; then ok "精简版含 $a"; else bad "精简版缺 $a"; fi
done

# 精简版不该出现冗长的阶段说明（那是完整版的内容）
if [[ $SHORT == *'阶段 0 环境体检 → 阶段 1 配置确认'* ]]; then
    bad '精简版仍含冗长阶段说明'
else
    ok '精简版不含冗长阶段说明'
fi

echo '== 完整帮助 =='
n=$(printf '%s\n' "$FULL" | wc -l | tr -d ' ')
if (( n > 60 )); then ok "完整版保留全部细节（$n 行）"; else bad "完整版被误精简（$n 行）"; fi
for s in '动作:' '全局选项:' 'db-upgrade' 'db-downgrade' 'self-update' 'tasks'; do
    if [[ $FULL == *"$s"* ]]; then ok "完整版含 $s"; else bad "完整版缺 $s"; fi
done

echo '== 别名 =='
[[ $(_h -h all) == "$FULL" ]] && ok '-h all 等价' || bad '-h all 不等价'
[[ $(_h --help --all) == "$FULL" ]] && ok '--help --all 等价' || bad '--help --all 不等价'
[[ $(_h -h) == "$SHORT" ]] && ok '-h 等价于精简版' || bad '-h 行为不一致'

echo '== 源自检与离线提示 =='
MK=$(cat "$ROOT/lib/mirror.sh")
if [[ $MK == *'mirror_source_check'* ]]; then ok '提供源自检函数'; else bad '缺 mirror_source_check'; fi
if [[ $MK == *'所有源都不可达'* ]]; then ok '有断网判定'; else bad '缺断网判定'; fi
if [[ $MK == *'DNS 解析失败'* ]]; then ok '区分 DNS 故障'; else bad '未区分 DNS'; fi
if [[ $MK == *'https_proxy'* ]]; then ok '提示代理配置'; else bad '未提代理'; fi
if [[ $MK == *'离线安装'* ]]; then ok '给出离线安装路径'; else bad '缺离线方案'; fi
# 覆盖全部组件源
for c in Nginx Composer Node.js Maven JDK acme.sh; do
    # 用 grep -F 避免 |=() 这些字符被 [[ ]] 当成模式
    if printf '%s\n' "$MK" | grep -qF "items+=(\"${c}|"; then
        ok "自检覆盖 $c"
    else
        bad "自检缺 $c"
    fi
done
# CLI 支持
OH=$(cat "$ROOT/oneghost")
if [[ $OH == *'--source-check'* ]]; then ok 'CLI 支持 --source-check'; else bad 'CLI 缺 --source-check'; fi
# 只读动作，不该要求 root
if [[ $OH == *'flag mirror_source_check'* ]]; then ok '源自检按只读动作处理'; else bad '源自检未按只读处理'; fi

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
