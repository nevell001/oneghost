#!/usr/bin/env bash
# 帮助输出测试：精简版一屏可读，完整版保留全部细节。
# 目的：防止「为了加功能，把 --help 又撑回 400 行」。
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1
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
    # 先取变量再匹配，避免 printf|grep -q 的 SIGPIPE（lib/mirror.sh 45KB）
    if [[ $MK == *"items+=(\"${c}|"* ]]; then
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

echo '== 统一配色 =='
CM=$(cat "$ROOT/lib/common.sh")
# 用 bash 内置的 [[ == *..* ]] 而不是 grep 管道：前一个测试跑过 oneghost
# 子进程，管道的退出码在 pipefail 下会受 SIGPIPE 干扰，导致 grep 明明命中
# 却报失败（实测：本地单跑通过、整套跑失败）。
for c in OG_CLR_OK OG_CLR_WARN OG_CLR_ERR OG_CLR_STEP OG_CLR_DEBUG OG_CLR_DIM; do
    if [[ $CM == *"$c="* ]]; then ok "定义 $c"; else bad "缺 $c"; fi
done
# 语义正确：绿(32)=成功 黄(33)=警告 红(31)=错误
_chk_clr() {  # $1=变量名 $2=期望的码 $3=描述
    local line=${CM#*"$1="}
    line=${line%%$'\n'*}
    if [[ $line == *"$2"* ]]; then ok "$3"; else bad "$3（$1=$line 不含 $2）"; fi
}
_chk_clr OG_CLR_OK   '32' '成功为绿色'
_chk_clr OG_CLR_WARN '33' '警告为黄色'
_chk_clr OG_CLR_ERR  '31' '错误为红色'
_chk_clr OG_CLR_DIM  '90' '禁用为灰色'
# log 级别必须用这些常量，不能自己写裸码
if [[ $CM == *"color=\$OG_CLR_ERR"* ]]; then
    ok 'log ERROR 用统一红色'
else
    bad 'log ERROR 未用 OG_CLR_ERR'
fi
if [[ $CM == *"color=\$OG_CLR_WARN"* ]]; then
    ok 'log WARN 用统一黄色'
else
    bad 'log WARN 未用 OG_CLR_WARN'
fi

# 全项目不该再有裸 ANSI 彩色码（定义处除外）
raw=0
for f in "$ROOT"/lib/*.sh "$ROOT/oneghost"; do
    [[ -f $f ]] || continue
    case $(basename "$f") in
        common.sh|progress.sh) continue ;;
    esac
    # 只看彩色码（3Xm / 9Xm / 1;Xm），不看 \033[K 这类光标控制；
    # 注释行里提到 \033[32m 是说明文字，不算违规。
    n=$(grep -vE '^[[:space:]]*#' "$f" 2>/dev/null \
        | grep -cE '\033\[(3[0-9]|9[0-9]|1;)' 2>/dev/null || true)
    [[ $n =~ ^[0-9]+$ ]] || n=0
    if (( n > 0 )); then raw=$((raw + n)); printf '        裸码 %d 处：%s\n' "$n" "$(basename "$f")"; fi
done
if (( raw == 0 )); then ok '其他模块无裸 ANSI 彩色码'; else bad "仍有 $raw 处裸码"; fi

# 非终端 / NO_COLOR 必须降级为无色
_nc=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; og_colorize ok "[ OK ]"' _ "$ROOT" 2>/dev/null)
if [[ $_nc == '[ OK ]' ]]; then ok '非终端自动降级无色'; else bad "降级失败（$_nc）"; fi

echo '== 源自检着色 =='
if [[ $MK == *"og_colorize err '[FAIL]'"* ]]; then
    ok '自检失败项标红'
else
    bad '自检失败项未标红'
fi

echo '== 配色规范文档与代码一致 =='
DOC="$ROOT/docs/color-style.md"
if [[ -f $DOC ]]; then ok '配色规范文档存在'; else bad '缺 docs/color-style.md'; fi
DC=$(cat "$DOC" 2>/dev/null)
# 文档里列出的每个常量都必须在代码里真实存在，反之亦然
for c in OG_CLR_OK OG_CLR_WARN OG_CLR_ERR OG_CLR_STEP OG_CLR_DEBUG OG_CLR_DIM; do
    if [[ $DC == *"$c"* ]] && [[ $CM == *"$c="* ]]; then
        ok "文档与代码都有 $c"
    elif [[ $DC == *"$c"* ]]; then
        bad "文档提到 $c 但代码没有"
    else
        bad "代码有 $c 但文档没写"
    fi
done
# 文档要覆盖关键约定
for k in NO_COLOR TERM=dumb og_colorize _ws_paint; do
    if [[ $DC == *"$k"* ]]; then ok "文档说明 $k"; else bad "文档缺 $k"; fi
done
# lib 里不能引用不存在的颜色常量
for f in "$ROOT"/lib/*.sh; do
    while IFS= read -r v; do
        [[ -n $v ]] || continue
        if [[ $CM != *"$v="* ]]; then bad "$(basename "$f") 引用了未定义的颜色 $v"; fi
    done < <(grep -oE 'OG_CLR_[A-Z]+' "$f" 2>/dev/null | sort -u)
done
ok '所有 OG_CLR_* 引用都有定义'

echo '== 颜色变量必须用 %b 而非 %s =='
# OG_CLR_* 存的是字面量 "\033[32m"（反斜杠 + 0 3 3）。printf 只在两处解释它：
# 格式串本身，或 %b 对应的参数。%s 参数会原样输出成可见文本。
# 这个错误已经出现过两次（og_colorize、menu_item），所以加自动检查。
_bad=0
for f in "$ROOT"/lib/*.sh; do
    # 找 printf 语句里同时出现 %s 与 OG_CLR_ 的行（格式串里的 \033 不算）
    while IFS= read -r ln; do
        [[ -n $ln ]] || continue
        # 格式串里已经写了 \033[ 的没问题（如 _ws_paint）
        [[ $ln == *'\033['* ]] && continue
        _bad=$((_bad + 1))
        printf '        可疑：%s\n' "$(basename "$f"): $ln"
    done < <(grep -n 'printf' "$f" 2>/dev/null | grep 'OG_CLR_' | grep '%s' | grep -v '%b' | sed 's/^[0-9]*://')
done
if (( _bad == 0 )); then
    ok '没有用 %s 传颜色变量的地方'
else
    bad "有 $_bad 处用 %s 传颜色（会打出可见转义码）"
fi

# 行为验证：%b 与 %s 的输出必须不同
_vb=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; printf "%bX%b" "$OG_CLR_OK" "$OG_CLR_RST"' _ "$ROOT" 2>/dev/null | cat -v)
_vs=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; printf "%sX%s" "$OG_CLR_OK" "$OG_CLR_RST"' _ "$ROOT" 2>/dev/null | cat -v)
if [[ $_vb == *$'\033'* ]] || [[ $_vb == *'^['* ]]; then ok '%b 输出真转义序列'; else bad '%b 未产生转义序列'; fi
if [[ $_vs == *'\033'* ]]; then ok '%s 确实输出字面量（反证）'; else bad '%s 行为异常'; fi

echo '== openEuler 文档与实际代码一致 =='
OE="$ROOT/docs/openeuler.md"
if [[ -f $OE ]]; then
    ok 'docs/openeuler.md 存在'
    OE_TXT=$(cat "$OE")
    # 文档描述的每个修复，代码里必须真的存在
    _doc_check() {  # $1=文档里的关键标识 $2=文件 $3=描述
        if [[ $OE_TXT == *"$1"* ]]; then
            if grep -qF -- "$1" "$ROOT/$2" 2>/dev/null; then
                ok "文档与代码一致：$3"
            else
                bad "文档提到 $3，但代码里没有：$1"
            fi
        fi
    }
    _doc_check 'os_el_major' lib/common.sh 'EL 版本映射'
    _doc_check '_db_el_major' lib/db.sh 'MySQL el 路径兜底'
    _doc_check 'db_clean_stale_dropin' lib/db.sh 'drop-in 清理'
    _doc_check 'PHP_INSTALLED_BRANCH' lib/php.sh 'PHP 实际版本传递'
    _doc_check 'php-installed-branch' lib/php.sh 'PHP 实际版本落盘'
    _doc_check 'oldpool != "$newpool"' lib/vhost.sh 'pool 路径比较'
    _doc_check 'COMP_OPTIONAL' lib/components.sh '可降级组件'
    _doc_check 'ws_unit_exists' lib/common.sh '单元探测（SIGPIPE 修复）'
    _doc_check 'mirror_status_key_applicable' lib/mirror.sh '镜像展示过滤'
    _doc_check 'OG_NONINTERACTIVE' lib/syssec.sh '非交互开关（tty 卡死）'
    _doc_check 'rc=$?' lib/doctor.sh '数据库判定用退出码'
    _doc_check '缺少 curl' lib/doctor.sh '缺 curl 时跳过而非报错'
    # fail2ban 必须被标为可降级
    if grep -qF 'fail2ban_install 1 1' "$ROOT/lib/fail2ban.sh"; then
        ok '文档称 fail2ban 可降级，代码一致'
    else
        bad '文档说 fail2ban 可降级，代码里没有'
    fi
    # 文档提到的 11 个问题编号必须连续
    _n=$(grep -cE '^### [0-9]+\.' "$OE")
    if [[ $_n == 16 ]]; then ok '记录了 16 个问题'; else bad "问题数为 $_n（预期 16）"; fi
else
    bad 'docs/openeuler.md 缺失'
fi

echo '== 单元探测不能走 cmd | grep -q（SIGPIPE） =='
if grep -qF 'ws_unit_exists()' "$ROOT/lib/common.sh"; then ok 'ws_unit_exists 存在'; else bad '缺 ws_unit_exists'; fi
# 全项目不该再有 `... | grep -q .` 这种探测写法
_bad_pipe=$(grep -rn '| grep -q \.' "$ROOT"/lib/*.sh "$ROOT"/oneghost 2>/dev/null | grep -v '^\S*:[0-9]*: *#' | grep -v '不要写成' | grep -v '存在的理由' | wc -l)
[[ $_bad_pipe =~ ^[0-9]+$ ]] || _bad_pipe=0
if (( _bad_pipe == 0 )); then
    ok '没有残留的 cmd|grep -q 探测'
else
    bad "仍有 $_bad_pipe 处 cmd|grep -q 探测（SIGPIPE 会误报）"
fi
# 行为：有输出判存在，无输出判不存在
_wu=$(bash -c 'set -uo pipefail; . "$1/lib/common.sh" 2>/dev/null
    ws_systemctl_probe(){ printf "x.service enabled\n"; }
    ws_unit_exists x && echo yes || echo no' _ "$ROOT" 2>/dev/null)
[[ $_wu == yes ]] && ok '有输出判存在' || bad '有输出误判不存在'
_wu=$(bash -c 'set -uo pipefail; . "$1/lib/common.sh" 2>/dev/null
    ws_systemctl_probe(){ printf ""; }
    ws_unit_exists y && echo yes || echo no' _ "$ROOT" 2>/dev/null)
[[ $_wu == no ]] && ok '无输出判不存在' || bad '无输出误判存在'

echo '== status 展示不能误导（来源标注 / 镜像过滤） =='
# 来源标注必须有「发行版」这个默认值，而不是一律写 remi
if grep -qF 'label=发行版' "$ROOT/lib/php.sh" || grep -qF "label='发行版'" "$ROOT/lib/php.sh"; then
    ok 'PHP-FPM 来源按实际情况标注'
else
    bad 'PHP-FPM 来源仍硬编码 remi'
fi
if grep -qF 'mirror_status_key_applicable' "$ROOT/lib/mirror.sh"; then
    ok '镜像展示按发行版过滤'
else
    bad '缺过滤逻辑'
fi
_rhel_sury=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/mirror.sh" 2>/dev/null
    OS_FAMILY=rhel; mirror_status_key_applicable sury_base && echo show || echo hide' _ "$ROOT" 2>/dev/null)
if [[ $_rhel_sury == hide ]]; then ok 'RHEL 系隐藏 sury_base'; else bad 'RHEL 系仍显示 sury_base'; fi
_deb_yum=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/mirror.sh" 2>/dev/null
    OS_FAMILY=debian; mirror_status_key_applicable mysql_yum && echo show || echo hide' _ "$ROOT" 2>/dev/null)
if [[ $_deb_yum == hide ]]; then ok 'Debian 系隐藏 yum 源'; else bad 'Debian 系仍显示 yum 源'; fi

echo '== 测试里不得用 printf|grep -q 匹配大内容 =='
# 背景：lib/*.sh 动辄 40-100KB，printf '%s' "$整份文件" | grep -q 时，
# grep 一命中就退出，上游收到 SIGPIPE，set -o pipefail 下整条管道判失败。
# 症状是「明明包含却报未包含」，且**间歇性**——容器里大概率过、真机稳定挂。
# 实测 Rocky 上 test-help / test-os-family 就这样误报了多个版本。
# 只查已知承载「整份文件内容」的变量名（小变量不会触发 SIGPIPE）。
_bigvars='BK MK PH2 PH3 PH4 PH5 PH6 PH7 CMP DBB FB2 FB3 SC SC2 VH OH OH3 CS DB2 DB3 RD2 TST DOC DBD'
_badpipe=0
for _v in $_bigvars; do
    # 用 -F 匹配字面量 "$VAR"，避免 $ 被当成正则锚点
    _n=$(grep -rnF "\"\$$_v\"" "$ROOT"/tests/*.sh 2>/dev/null | grep 'printf' | grep -c '| .*grep -q' || true)
    [[ $_n =~ ^[0-9]+$ ]] || _n=0
    _badpipe=$((_badpipe + _n))
done
if (( _badpipe == 0 )); then
    ok '没有 printf|grep -q 匹配整份文件的写法'
else
    bad "仍有 $_badpipe 处 printf|grep -q 匹配整份文件（SIGPIPE 会间歇性误报）"
fi

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
