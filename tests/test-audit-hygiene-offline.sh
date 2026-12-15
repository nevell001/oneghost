#!/usr/bin/env bash
# ===========================================================================
# tests/test-audit-hygiene-offline.sh —— 静态卫生回归（只读、离线、无需 root）
# ---------------------------------------------------------------------------
# 目的：把 2026-11 审计里「以后别再犯」的规则固化下来。本测试是【指南】而不是
# 对现状的判决书，所以约定如下（很重要）：
#
#   * [PASS] 规则满足；
#   * [WARN] 当前存在、但不至于立刻破坏项目根基的问题 —— 打印「当前违例清单」，
#            不阻断流程，整体仍 exit 0；Lead 修完后 WARN 会减少，绿不会变红；
#   * [FAIL] 只有直接破坏项目规则的问题才 FAIL 并 exit 1：
#             - `set -e`（项目约定显式检查退出码）
#             - `curl ... | sh/bash` 管道执行（下载即执行）
#             - bash 4.3+ 特性（`declare -n` / `local -n` / `wait -n` 等，目标机
#               最低 bash 4.2）
#             - tools/*.sh 缺少 BASH_VERSION 解释器守卫（可独立执行的入口）
#             - tests/*.sh 缺少 PASS/FAIL 汇总或退出码判定（测试有效性底线）
#
# 检查项（对应审计报告 docs/audit-2026-11-11.md 的清单）：
#   1) lib/*.sh、tools/*.sh 的 bash 解释器守卫；oneghost 的 re-exec 守卫
#   2) 禁止 curl/wget 管道执行
#   3) 禁止把密码/secret 拼进命令行参数（取证 ps 泄漏；白名单已注释）
#   4) rm -rf 必须走护栏/变量目标，禁止裸 / 与 $HOME 展开；打印豁免清单
#   5) 禁止 set -e / set -o errexit
#   6) 禁止 bash 4.3+ 特性（mapfile 本身可用）
#   7) oneghost 的 usage() 覆盖全部 ACTION，且每个 ACTION 都有分发分支
#   8) README 目录结构列出的文件都存在；lib/config/templates 数量与声明一致
#   9) config/*.conf 只含变量赋值/注释（会被 source，不能有副作用）
#  10) tests/*.sh 都带 PASS/FAIL 汇总或退出码判定
#  附加：凭据/私钥 600 权限位、un_archive 收紧 tar 权限、密码不得进 log_*、
#        webhook URL 不得进日志、禁止 set -x、renew-all.sh 必须带锁。
#
# 用法：bash tests/test-audit-hygiene-offline.sh   （末尾打印 PASS/WARN/FAIL 汇总）
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" 2>/dev/null || { printf '[FAIL] 无法进入仓库根目录：%s\n' "$ROOT" >&2; exit 1; }
SELF="tests/test-audit-hygiene-offline.sh"

PASS=0
WARN=0
FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
warn() { WARN=$((WARN + 1)); printf '  [WARN] %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

section() { printf '\n== %s ==\n' "$*"; }

# ---------------------------------------------------------------------------
# 通用：在文件里找「非注释行」匹配，输出 file:lineno:content
# 注释判定：内容行（file:line 之后）以可选空白 + # 开头即视为注释
# 本测试脚本自身不参与扫描（里面大量规则字符串会自我误报）
# ---------------------------------------------------------------------------
SCAN_FILES=()
for f in oneghost lib/*.sh tools/*.sh; do
    [[ -f $f ]] && SCAN_FILES+=("$f")
done

scan_noncomment() {
    local re=$1
    shift
    local f
    for f in "$@"; do
        [[ -f $f && $f != "$SELF" ]] || continue
        grep -HnE -- "$re" "$f" 2>/dev/null \
            | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' \
            || true
    done
}

# 去掉单/双引号字符串：用来区分「真的管道执行」和「日志文案里提到 curl|sh」
strip_quotes() {
    local s=$1
    s=$(printf '%s' "$s" | sed -E "s/'[^']*'//g; s/\"[^\"]*\"//g")
    printf '%s' "$s"
}

# ===========================================================================
# 1) 解释器守卫
# ===========================================================================
section '1) bash 解释器守卫'
for f in tools/*.sh; do
    [[ -f $f ]] || continue
    if head -n 60 "$f" 2>/dev/null | grep -q 'BASH_VERSION'; then
        ok "tools/${f##*/} 有 BASH_VERSION 解释器守卫"
    else
        bad "tools/${f##*/} 缺少 BASH_VERSION 解释器守卫（可独立执行，被 sh 调用会语法炸）"
    fi
done
if grep -q 'BASH_VERSION' oneghost 2>/dev/null && grep -q 'ONEGHOST_REEXEC' oneghost 2>/dev/null; then
    ok 'oneghost 有 sh→bash re-exec 守卫'
else
    bad 'oneghost 缺少 re-exec 守卫（BASH_VERSION / ONEGHOST_REEXEC）'
fi
MISS_LIB=()
for f in lib/*.sh; do
    [[ -f $f ]] || continue
    head -n 60 "$f" 2>/dev/null | grep -q 'BASH_VERSION' || MISS_LIB+=("$f")
done
if ((${#MISS_LIB[@]} == 0)); then
    ok '所有 lib/*.sh 都有独立 BASH_VERSION 守卫'
else
    warn "以下 lib 模块没有独立守卫（由主入口统一守卫；新增模块建议照抄 common.sh 头）：${MISS_LIB[*]}"
fi

# ===========================================================================
# 2) 禁止 curl/wget 管道执行
# ===========================================================================
section '2) 禁止 curl|sh / curl|bash'
CURL_HITS=()
while IFS= read -r rec; do
    [[ -n $rec ]] || continue
    content=$(printf '%s' "$rec" | sed -E 's/^[^:]+:[0-9]+://')
    stripped=$(strip_quotes "$content")
    case $stripped in
        *'| sh'*|*'|sh'*|*'| bash'*|*'|bash'*|*'| sudo sh'*|*'|sudo sh'*|*'| sudo bash'*|*'|sudo bash'*)
            CURL_HITS+=("$rec") ;;
    esac
done < <(scan_noncomment '\b(curl|wget)\b' "${SCAN_FILES[@]}")
# 进程替换形式 bash <(curl ...) 等价于下载即执行，也查
while IFS= read -r rec; do
    [[ -n $rec ]] || continue
    CURL_HITS+=("$rec")
done < <(scan_noncomment '<\((curl|wget)[[:space:]]' "${SCAN_FILES[@]}")
if ((${#CURL_HITS[@]} == 0)); then
    ok '未发现 curl/wget 管道执行或 bash <(curl …)（日志文案中的同名字样已排除）'
else
    bad "发现 ${#CURL_HITS[@]} 处「下载即执行」管道（必须改为下载到本地再校验/执行）"
    printf '         违例：%s\n' "${CURL_HITS[@]}"
fi

# ===========================================================================
# 3) 密码 / secret 不得拼进命令行参数
# ===========================================================================
section '3) 密码不得出现在命令行参数（ps 可见）'
PASS_HITS=$(scan_noncomment '\-\-password=|-p"\$|-p\$[A-Za-z_]' "${SCAN_FILES[@]}")
# 白名单：用 printf 打印给用户看的「连接示例」字符串，本身不执行（mysql -p"$(sed …)"）
PASS_WHITELIST_N=$(printf '%s\n' "$PASS_HITS" | grep -cF 'mysql -uroot -p"$(sed' || true)
if [[ -n $PASS_HITS ]]; then
    PASS_HITS=$(printf '%s\n' "$PASS_HITS" | grep -vF 'mysql -uroot -p"$(sed' || true)
fi
if ((${PASS_WHITELIST_N:-0} > 0)); then
    printf '         （豁免 %s 处：db.sh 里 printf 输出的连接示例，只是给人看的文案，不执行）\n' "$PASS_WHITELIST_N"
fi
if [[ -z ${PASS_HITS//[[:space:]]/} ]]; then
    ok '未发现把密码拼进命令行参数'
else
    warn '以下位置把密码拼进了 mysql 命令行参数，进程列表（ps）可见（审计 P1-6，建议改用 600 的 defaults-extra-file 或 MYSQL_PWD）：'
    printf '%s\n' "$PASS_HITS" | head -n 25 | sed -e 's/^/         /'
fi

# ===========================================================================
# 4) rm -rf 路径安全
# ===========================================================================
section '4) rm -rf 必须走护栏或变量目标'
RM_LINES=$(scan_noncomment 'rm[[:space:]]+-[a-zA-Z]*r[a-zA-Z]*f' "${SCAN_FILES[@]}" tests/*.sh)
RM_EXEMPT=()
RM_WARN=()
RM_FAIL=()
while IFS= read -r rec; do
    [[ -n $rec ]] || continue
    f=${rec%%:*}
    content=$(printf '%s' "$rec" | sed -E 's/^[^:]+:[0-9]+://')
    # 危险展开：裸 /、/*、$HOME、~/ 一律 FAIL
    case $content in
        *'$HOME'*|*'${HOME}'*|*'~/'*)
            RM_FAIL+=("$rec")
            continue ;;
    esac
    # trap 'rm -rf "$TMP" …' EXIT：清理自己创建的临时变量，单列豁免
    if printf '%s' "$content" | grep -qE "^[[:space:]]*trap[[:space:]]"; then
        RM_EXEMPT+=("$(printf '%s  ←  %s' "$rec" 'trap 清理自己创建的临时目录（变量目标）')")
        continue
    fi
    # 先去掉引号字符串再判断：只是文案里提到 "rm -rf"（如 un_keep 的提示）不算调用
    stripped=$(strip_quotes "$content")
    if ! printf '%s' "$stripped" | grep -qE 'rm[[:space:]]+-[a-zA-Z]*r[a-zA-Z]*f'; then
        continue
    fi
    tgt=${stripped#*rm -rf}
    tgt=${tgt# --}
    tgt=${tgt# }
    tgt0=${tgt%%[[:space:]]*}
    tgt_orig=${content#*rm -rf}
    tgt_orig=${tgt_orig# --}
    tgt_orig=${tgt_orig# }
    tgt0=${tgt0%\"}
    tgt0=${tgt0#\"}
    tgt0=${tgt0%\'}
    tgt0=${tgt0#\'}
    if [[ $tgt0 == '/' || $tgt0 == '/*' ]]; then
        RM_FAIL+=("$rec")
        continue
    fi
    # 已明确审查过的豁免（目标含变量、且不含裸 / 或 $HOME）
    case $content in
        *'rm -rf -- "$p"'*)
            RM_EXEMPT+=("$(printf '%s  ←  %s' "$rec" 'lib/uninstall.sh un_rm_dir 内部删除，调用前已过 un_path_guard（绝对路径 / .. / 空白 / 层级校验）')")
            continue ;;
        *'rm -rf "$src"'*)
            RM_EXEMPT+=("$(printf '%s  ←  %s' "$rec" 'lib/nginx.sh 编译目录 SRC_CACHE_DIR/nginx-<ver>，版本号已过 NGINX_VERSION_CHOICES 白名单')")
            continue ;;
        *'rm -rf -- "$d"'*)
            RM_EXEMPT+=("$(printf '%s  ←  %s' "$rec" 'lib/https.sh 只清理 SRC_CACHE_DIR 下 acme.sh 解压目录')")
            continue ;;
    esac
    case $f in
        tests/*)
            if [[ $tgt_orig == *'$'* ]]; then
                RM_EXEMPT+=("$(printf '%s  ←  %s' "$rec" '测试脚本清理自己创建的临时目录（$TMP / $STUB_BIN 等）')")
            else
                RM_WARN+=("$rec")
            fi
            continue ;;
    esac
    if [[ $tgt_orig == *'$'* ]]; then
        RM_EXEMPT+=("$(printf '%s  ←  %s' "$rec" "目标含变量，未出现裸 / 与 \$HOME 危险展开")")
    else
        RM_WARN+=("$rec")
    fi
done <<<"$RM_LINES"

if ((${#RM_FAIL[@]} == 0)); then
    ok "rm -rf 均走护栏或变量目标（危险归档数 0，豁免 ${#RM_EXEMPT[@]} 处）"
else
    bad "发现 ${#RM_FAIL[@]} 处危险 rm -rf（裸 /、/* 或 \$HOME 展开）"
fi
if ((${#RM_EXEMPT[@]})); then
    printf '         豁免清单（已人工确认原因）：\n'
    for rec in "${RM_EXEMPT[@]}"; do
        printf '           - %s\n' "$rec"
    done
fi
if ((${#RM_WARN[@]})); then
    warn "以下 rm -rf 目标不含变量，未走护栏，请人工确认：${RM_WARN[*]}"
fi

# ===========================================================================
# 5) 禁止 set -e
# ===========================================================================
section '5) 禁止 set -e（项目约定显式检查退出码）'
SET_E=$(scan_noncomment '^[[:space:]]*set[[:space:]]+.*(-[A-Za-z]*e[A-Za-z]*([[:space:]]|$)|-o[[:space:]]+errexit)' "${SCAN_FILES[@]}")
if [[ -z ${SET_E//[[:space:]]/} ]]; then
    ok '未发现 set -e / set -o errexit（注释中的说明不算）'
else
    bad '发现 set -e / set -o errexit，违反「显式检查退出码」约定：'
    printf '%s\n' "$SET_E" | sed -e 's/^/         /'
fi

# ===========================================================================
# 6) 禁止 bash 4.3+ 特性（目标机最低 bash 4.2）
# ===========================================================================
section '6) 禁止 bash 4.3+ 特性'
FOUR3=$(scan_noncomment 'declare[[:space:]]+-[A-Za-z]*n([[:space:]]|$)|local[[:space:]]+-[A-Za-z]*n([[:space:]]|$)|wait[[:space:]]+-n([[:space:]]|$)|mapfile[[:space:]]+-d|readarray[[:space:]]+-d' "${SCAN_FILES[@]}")
if [[ -z ${FOUR3//[[:space:]]/} ]]; then
    ok '未发现 declare -n / local -n / wait -n / mapfile -d 等 4.3+ 特性（mapfile 本身可用）'
else
    bad '发现 bash 4.3+ 特性，目标机最低 bash 4.2 会失败：'
    printf '%s\n' "$FOUR3" | sed -e 's/^/         /'
fi

# ===========================================================================
# 7) usage() 覆盖全部 ACTION
# ===========================================================================
section '7) usage() 覆盖全部 ACTION'
ACTION_LINE=$(grep -nE '^[[:space:]]*install\|vhost\|' oneghost 2>/dev/null | head -n1)
if [[ -z $ACTION_LINE ]]; then
    bad '无法从 oneghost 解析 ACTION 列表（参数解析 case 分支结构变了？）'
else
    ACTIONS=$(printf '%s' "$ACTION_LINE" | sed -E 's/^[^:]+:[[:space:]]*//; s/[][()|[:space:]]+$//; s/\|/ /g')
    # 帮助文案分散在 usage_short / usage / usage_full 三个函数里：只看 usage()
    # 会把「帮助里列出全部动作」误报成缺失（--help 实际能找到）。
    USAGE_TXT=$(sed -n '/^usage_short()/,/^}$/p; /^usage()/,/^}$/p; /^usage_full()/,/^}$/p' oneghost)
    MISS_USAGE=()
    MISS_DISPATCH=()
    for a in $ACTIONS; do
        [[ -n $a ]] || continue
        printf '%s' "$USAGE_TXT" | grep -qE "(^|[^A-Za-z-])${a}([^A-Za-z-]|$)" || MISS_USAGE+=("$a")
        grep -qE "^[[:space:]]*${a}\)" oneghost || MISS_DISPATCH+=("$a")
    done
    if ((${#MISS_USAGE[@]} == 0)); then
        ACT_N=0
        for _a in $ACTIONS; do ACT_N=$((ACT_N + 1)); done
        ok "usage() 覆盖全部 ${ACT_N} 个 ACTION：${ACTIONS}"
    else
        warn "usage() 未覆盖的 ACTION（用户无法从 --help 发现）：${MISS_USAGE[*]}"
    fi
    if ((${#MISS_DISPATCH[@]} == 0)); then
        ok '每个 ACTION 都有对应的分发分支'
    else
        warn "以下 ACTION 在 usage 里出现但没有分发分支（会走 die 未知动作）：${MISS_DISPATCH[*]}"
    fi
fi

# ===========================================================================
# 8) README 目录结构与文件数量
# ===========================================================================
section '8) README 目录结构与文件数量'
if [[ ! -f README.md ]]; then
    warn 'README.md 不存在，跳过目录结构检查'
else
    TREE=$(awk '
        function emit(tok) {
            # 只认「像文件/目录名」的 token（可带一级目录前缀），
            # 过滤中文说明列与 "14" 之类纯数字
            if (tok !~ /^([A-Za-z0-9_.-]+\/)?[A-Za-z0-9_][A-Za-z0-9_.-]*\/?$/) return
            if (tok !~ /\./ && tok !~ /\/$/) return
            print tok
        }
        /^## 目录结构/ { insec = 1; next }
        insec && /^```/ { fence++; if (fence >= 2) exit; next }
        insec && fence == 1 {
            line = $0
            if (match(line, /^[[:space:]]+/)) { indent = RLENGTH; sub(/^[[:space:]]+/, "", line) } else indent = 0
            if (match(line, /[ \t][ \t]+/)) line = substr(line, 1, RSTART - 1)   # 去掉对齐说明列（避开 mawk 对 {2,} 的解析差异）
            if (line == "") next
            if (indent == 0 && line ~ /\/$/) { curdir = line; emit(line); next }
            if (indent > 0) { n = split(line, tok, /[[:space:]]+/); for (i = 1; i <= n; i++) emit(curdir tok[i]); next }
            n = split(line, tok, /[[:space:]]+/); for (i = 1; i <= n; i++) emit(tok[i])
        }' README.md 2>/dev/null)
    if [[ -z $TREE ]]; then
        warn 'README.md 里没解析到「## 目录结构」代码块（格式变了？）'
    else
        MISS_FILES=()
        while IFS= read -r p; do
            [[ -n $p ]] || continue
            [[ -e $p ]] || MISS_FILES+=("$p")
        done <<<"$TREE"
        if ((${#MISS_FILES[@]} == 0)); then
            ok 'README 目录结构列出的文件/目录都存在'
        else
            warn "README 目录结构列出但实际不存在的路径：${MISS_FILES[*]}"
        fi

        # lib / config / docs：README 提及的文件 vs 实际文件
        # docs 之前没比过：新增 flow-*.md 六份文档后 README 目录树只列了三份，
        # 检查抓不到（真实踩到：startup-flow.md（入口索引）flow-install.md 粘在一行，
        # token 解析把这两份整个丢了）。
        for dir in lib config docs; do
            MENTIONED=$(printf '%s\n' "$TREE" | grep -E "^${dir}/[^/]+$" | sed "s#^${dir}/##" | sort)
            ACTUAL=$(for f in "$dir"/*; do [[ -f $f ]] && basename "$f"; done | sort)
            NOT_DOC=$(comm -13 <(printf '%s\n' "$MENTIONED") <(printf '%s\n' "$ACTUAL") | grep -v '^$' || true)
            if [[ -z $NOT_DOC ]]; then
                ok "README 目录结构与 ${dir}/ 实际文件一致（$(printf '%s\n' "$ACTUAL" | grep -c . ) 个）"
            else
                warn "README 目录结构未列出的 ${dir}/ 新文件：$(printf '%s' "$NOT_DOC" | tr '\n' ' ')"
            fi
        done

        # templates 数量声明
        TPL_CLAIM=$(grep -oE '[0-9]+[[:space:]]*个配置模板' README.md 2>/dev/null | grep -oE '^[0-9]+' | head -n1)
        TPL_ACTUAL=$(ls -1 templates 2>/dev/null | grep -c . || true)
        # 数量由目录决定：README 不再写死数字（写死必然漂移，本轮就是 24 vs 26）。
        # 只有真写了数字时才核对；不写数字（以目录为准）视为正确。
        if [[ -z $TPL_CLAIM ]]; then
            ok "README 不写死 templates 数量（以目录为准，实际 ${TPL_ACTUAL} 个）"
        elif [[ $TPL_CLAIM == "$TPL_ACTUAL" ]]; then
            ok "templates 数量声明一致（${TPL_CLAIM} 个）"
        else
            bad "README 声明 ${TPL_CLAIM} 个配置模板，实际 ${TPL_ACTUAL} 个：请删掉数字改为「以目录为准」"
        fi
        # lib+tools 脚本数量声明（known drift：README 写 12，实际 13）
        SCRIPT_CLAIM=$(grep -oE '[0-9]+[[:space:]]*个[[:space:]]*lib/tools[[:space:]]*脚本' README.md 2>/dev/null | grep -oE '^[0-9]+' | head -n1)
        SCRIPT_ACTUAL=$(( $(for f in lib/*.sh; do [[ -f $f ]] && printf 'x'; done | wc -c) + $(for f in tools/*.sh; do [[ -f $f ]] && printf 'x'; done | wc -c) ))
        if [[ -n $SCRIPT_CLAIM ]]; then
            if [[ $SCRIPT_CLAIM == "$SCRIPT_ACTUAL" ]]; then
                ok "lib/tools 脚本数量声明一致（${SCRIPT_CLAIM} 个）"
            else
                warn "README 声明 ${SCRIPT_CLAIM} 个 lib/tools 脚本，实际 ${SCRIPT_ACTUAL} 个（lib+tools）"
            fi
        fi
    fi
fi

# ===========================================================================
# 9) config/*.conf 只含变量赋值/注释
# ===========================================================================
section '9) config/*.conf 只含变量赋值与注释'
CFG_BAD=()
CFG_N=0
for f in config/*.conf; do
    [[ -f $f ]] || continue
    CFG_N=$((CFG_N + 1))
    lineno=0
    while IFS= read -r line; do
        lineno=$((lineno + 1))
        [[ $line =~ ^[[:space:]]*$ ]] && continue
        [[ $line =~ ^[[:space:]]*# ]] && continue
        if ! [[ $line =~ ^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*= ]]; then
            CFG_BAD+=("$f:${lineno}:${line}")
        fi
    done <"$f"
done
if ((CFG_N == 0)); then
    warn 'config/ 下没有 *.conf'
elif ((${#CFG_BAD[@]} == 0)); then
    ok "config/*.conf 全部只含变量赋值/注释（${CFG_N} 个文件，会被 source 执行）"
else
    warn "config/*.conf 出现非赋值行（会被 source 执行，风险）："
    printf '%s\n' "${CFG_BAD[@]}" | head -n 10 | sed -e 's/^/         /'
fi

# ===========================================================================
# 10) tests/*.sh 自带 PASS/FAIL 汇总或退出码判定
# ===========================================================================
section '10) tests/*.sh 有自己的结果判定'
BAD_TESTS=()
for f in tests/*.sh; do
    [[ -f $f ]] || continue
    tail_n=$(tail -n 14 "$f" 2>/dev/null)
    if ! printf '%s' "$tail_n" | grep -qE 'FAIL'; then
        BAD_TESTS+=("$f（末尾没有 FAIL 汇总）")
        continue
    fi
    if ! printf '%s' "$tail_n" | grep -qE 'exit 1|FAIL[[:space:]]*(==|-eq)[[:space:]]*0|FAIL[[:space:]]*-ne[[:space:]]*0'; then
        BAD_TESTS+=("$f（末尾没有退出码判定）")
    fi
done
if ((${#BAD_TESTS[@]} == 0)); then
    ok "全部 tests/*.sh 都带 PASS/FAIL 汇总或退出码判定（$(ls -1 tests/*.sh 2>/dev/null | grep -c . ) 个）"
else
    bad "以下测试没有可靠的结果判定，CI 里会假绿："
    printf '         %s\n' "${BAD_TESTS[@]}"
fi

# ===========================================================================
# 附加卫生：凭据权限位 / tar 收紧 / 密码进日志 / set -x / 续期锁
# ===========================================================================
section '附加：凭据权限、日志泄漏、续期锁'

# 11) 凭据与私钥 600
if grep -q 'chmod 600' lib/db.sh 2>/dev/null && grep -qE 'chmod 600 "\$key"' lib/https.sh 2>/dev/null; then
    ok '凭据文件与 TLS 私钥权限位代码存在（600；SSL 目录 700）'
else
    warn '未找到 db 凭据 600 / TLS 私钥 600 的权限设置（可能被改坏了）'
fi

# 12) un_archive 打包含私钥目录时必须收紧 tar 权限
UN_ARCH=$(sed -n '/^un_archive()/,/^}/p' lib/uninstall.sh 2>/dev/null || true)
if [[ -z $UN_ARCH ]]; then
    warn 'lib/uninstall.sh 里找不到 un_archive()，跳过 tar 权限检查'
elif printf '%s' "$UN_ARCH" | grep -qE 'umask[[:space:]]+077|chmod[[:space:]]+600'; then
    ok 'un_archive 打包时会收紧 tar.gz 权限'
else
    warn 'un_archive 用当前 umask 打包（默认 644）：SSH/SSL 私钥、acme.sh 账户密钥会进全局可读 tar.gz（审计 P1-1）'
fi

# 13) 明文密码不得进 log_*（会写进 644 日志）
PW_LOG=$(scan_noncomment 'log_(info|warn|error|debug|step|raw)[^\n]*IDENTIFIED BY' "${SCAN_FILES[@]}")
if [[ -z ${PW_LOG//[[:space:]]/} ]]; then
    ok '未发现把明文密码拼进 log_* 的写法'
else
    warn '以下位置会把明文密码写进日志文件（审计 P0：失败路径的 ALTER USER 手工命令）：'
    printf '%s\n' "$PW_LOG" | sed -e 's/^/         /'
fi

# 14) webhook URL 不得进日志
URL_LOG=$(scan_noncomment 'log_(info|warn|error|debug|step|raw).*\$\{?NOTIFY_WEBHOOK_URL' "${SCAN_FILES[@]}")
if [[ -z ${URL_LOG//[[:space:]]/} ]]; then
    ok '日志调用没有直接输出 NOTIFY_WEBHOOK_URL'
else
    warn '日志里出现 NOTIFY_WEBHOOK_URL（webhook 地址即凭据）：'
    printf '%s\n' "$URL_LOG" | sed -e 's/^/         /'
fi

# 15) set -x 会把命令参数（含密码）打进日志
SET_X=$(scan_noncomment '^[[:space:]]*set[[:space:]]+-[A-Za-z]*x' "${SCAN_FILES[@]}")
if [[ -z ${SET_X//[[:space:]]/} ]]; then
    ok '未发现 set -x'
else
    warn '发现 set -x（会把命令参数含密码写进日志）：'
    printf '%s\n' "$SET_X" | sed -e 's/^/         /'
fi

# 16) renew-all.sh 必须带并发锁与 pipefail
if grep -q 'flock' tools/renew-all.sh 2>/dev/null \
   && grep -qE '^set -uo pipefail' tools/renew-all.sh 2>/dev/null; then
    ok 'tools/renew-all.sh 有 flock 单实例锁 + set -uo pipefail'
else
    warn 'tools/renew-all.sh 缺少 flock 锁或 set -uo pipefail（定时任务可能并发/吞错）'
fi

# ===========================================================================
# ---------------------------------------------------------------------------
# 8) 入口命名：主命令 oneghost，旧名 webstack.sh 仅作转发
# ---------------------------------------------------------------------------
section '8) 入口命名与兼容转发'
ROOTDIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
if [[ -f $ROOTDIR/oneghost ]]; then
    ok '主入口为 oneghost'
else
    bad '缺少主入口 oneghost'
fi
# 旧名是 webstack.sh（不是 oneghost.sh）：兼容入口只允许薄转发，
# 不允许复制一份实现进来，否则两份代码必然走偏。
if [[ -f $ROOTDIR/webstack.sh ]]; then
    compat=$(cat "$ROOTDIR/webstack.sh")
    case $compat in
        *'exec bash'*'oneghost'*) ok 'webstack.sh 转发到 oneghost' ;;
        *) bad 'webstack.sh 没有转发到 oneghost' ;;
    esac
    # 实现只应在 oneghost 里出现一次
    if grep -q '^usage()' "$ROOTDIR/webstack.sh" 2>/dev/null; then
        bad 'webstack.sh 内含实现（应为纯转发）'
    else
        ok 'webstack.sh 不含实现'
    fi
    # 提示写往 stderr，就应当用 -t 2 判断；用 -t 1 会把「stdout 重定向、
    # stderr 仍是终端」场景下的提示吞掉（本项目已踩过）。
    case $compat in
        *'[[ -t 2 ]]'*) ok '兼容入口用 -t 2 判断，提示只走终端 stderr' ;;
        *'[[ -t 1 ]]'*) bad '兼容入口用 -t 1 判断，与写入 stderr 的目标不一致' ;;
        *) warn '兼容入口未做终端判断，提示可能进入管道' ;;
    esac
    # 体量约束：正常薄转发 23 行；实现若被复制进来会立刻超过上限。
    # macOS 的 wc -l 输出带前导空格，必须去空白，否则正则判定在开发机上假失败。
    n=$(wc -l <"$ROOTDIR/webstack.sh" 2>/dev/null | tr -d '[:space:]')
    n=${n:-0}
    if [[ $n =~ ^[0-9]+$ ]] && (( 10#$n <= 60 )); then
        ok "兼容入口保持薄转发（${n} 行）"
    else
        bad "兼容入口行数异常（${n} 行，疑似复制实现）"
    fi
else
    warn '已移除兼容入口 webstack.sh（确认无旧脚本调用后可接受）'
fi
# 补全要同时登记新旧名字
compf="$ROOTDIR/tools/oneghost-completion.bash"
if [[ -f $compf ]]; then
    c=$(cat "$compf")
    case $c in *'default oneghost'*) ok '补全注册 oneghost' ;; *) bad '补全未注册 oneghost' ;; esac
    case $c in *'default webstack.sh'*) ok '补全保留旧命令 webstack.sh' ;; *) warn '补全未保留旧命令 webstack.sh' ;; esac
fi

# ===========================================================================
# 16) 文档陈述的默认值必须与配置一致
# ---------------------------------------------------------------------------
# 「PHP 默认版本」「Nginx 默认版本」这类事实在 README / docs 里被复述了很多遍，
# 配置一改（本轮 PHP 8.4→8.5）它们就会静默过期。这里只核对最容易被复述的两条：
# 文档里的「推荐组合」必须与 versions.conf 的 *_VERSION_DEFAULT 一致。
# ===========================================================================
# ===========================================================================
# 17) 文档拆分后的入口体量（防止 startup-flow.md 再次长成单体）
# ---------------------------------------------------------------------------
# startup-flow.md 一度涨到 172KB / 1246 行，agent 每次查流程都要整篇读。
# 现在它是入口索引，正文按动作分到 flow-*.md；这里设上限，防止慢慢长回去。
# ===========================================================================
section '17) 文档入口体量'
_idx=docs/startup-flow.md
if [[ ! -f $_idx ]]; then
    warn "缺少文档入口 ${_idx}"
else
    _idx_bytes=$(wc -c <"$_idx" | tr -d '[:space:]')
    if [[ $_idx_bytes =~ ^[0-9]+$ ]] && (( _idx_bytes <= 8192 )); then
        ok "${_idx} 保持为入口索引（${_idx_bytes} 字节 ≤ 8KB）"
    else
        bad "${_idx} 已 ${_idx_bytes} 字节（上限 8KB）：正文请移到 docs/flow-*.md，这里只留索引"
    fi
    # 索引里的每个相对链接都必须真实存在，否则拆分后读者会点进 404。
    _dead=()
    while IFS= read -r _l; do
        [[ -n $_l ]] || continue
        [[ -e "docs/$_l" ]] || _dead+=("$_l")
    done < <(grep -oE '\]\([A-Za-z0-9._-]+\.md\)' "$_idx" | sed -E 's/^\]\(//; s/\)$//' | sort -u)
    if ((${#_dead[@]} == 0)); then
        ok '入口索引的全部相对链接都存在'
    else
        bad "入口索引里有断链：${_dead[*]}"
    fi
fi
# 所有文档（不只入口索引）的相对链接都要能打开。
_dead_all=()
for _f in README.md docs/*.md; do
    [[ -f $_f ]] || continue
    _dir=$(dirname "$_f")
    while IFS= read -r _t; do
        [[ -n $_t ]] || continue
        _t=${_t%%#*}
        [[ -n $_t ]] || continue
        case $_t in http://*|https://*|mailto:*) continue ;; esac
        case $_t in /*) _p=$_t ;; *) _p="$_dir/$_t" ;; esac
        [[ -e $_p ]] || _dead_all+=("$_f → $_t")
    done < <(grep -oE '\]\([^)]+\)' "$_f" 2>/dev/null | sed -E 's/^\]\(//; s/\)$//' | grep -E '\.md(#.*)?$' || true)
done
if ((${#_dead_all[@]} == 0)); then
    ok '全部文档的相对链接都存在'
else
    bad "文档里有断链：${_dead_all[*]}"
fi
# README 写的「N 个实测踩坑」必须与 openEuler 文档的编号条数一致。
_oe_claim=$(grep -oE '[0-9]+ 个实测踩坑' README.md 2>/dev/null | head -n1 | grep -oE '^[0-9]+')
_oe_actual=$(grep -cE '^### [0-9]+\. ' docs/openeuler.md 2>/dev/null || printf 0)
if [[ -n $_oe_claim ]]; then
    if [[ $_oe_claim == "$_oe_actual" ]]; then
        ok "openEuler 踩坑数声明一致（${_oe_claim} 条）"
    else
        bad "README 说 ${_oe_claim} 个 openEuler 实测踩坑，实际 ${_oe_actual} 条"
    fi
else
    warn 'README 未找到「N 个实测踩坑」声明，跳过计数核对'
fi
# 拆分出来的正文每份也设上限：单份超过 96KB 说明又该按动作再切一刀。
for _f in docs/flow-*.md docs/verification-log.md; do
    [[ -f $_f ]] || continue
    _b=$(wc -c <"$_f" | tr -d '[:space:]')
    if [[ $_b =~ ^[0-9]+$ ]] && (( _b <= 98304 )); then
        ok "${_f} 体量正常（${_b} 字节）"
    else
        bad "${_f} 已 ${_b} 字节（上限 96KB）：请按动作继续拆分"
    fi
done
section '16) 文档默认值与配置一致'
_cfg=config/versions.conf
_php_def=$(sed -n 's/^PHP_VERSION_DEFAULT="\([^"]*\)".*/\1/p' "$_cfg" | head -n1)
_ngx_def=$(sed -n 's/^NGINX_VERSION_DEFAULT="\([^"]*\)".*/\1/p' "$_cfg" | head -n1)
_readme_combo=$(grep -oE 'Nginx [0-9.]+ \+ PHP [0-9.]+ \+ MariaDB [0-9.]+' README.md 2>/dev/null | head -n1)
if [[ -z $_readme_combo ]]; then
    warn 'README 未找到「Nginx X + PHP Y + MariaDB Z」推荐组合，跳过默认值核对'
elif [[ $_readme_combo == "Nginx ${_ngx_def} + PHP ${_php_def} + MariaDB"* ]]; then
    ok "README 推荐组合与配置默认值一致（${_readme_combo}）"
else
    bad "README 推荐组合已过期：写着「${_readme_combo}」，配置是 Nginx ${_ngx_def} + PHP ${_php_def}"
fi

# 状态与测试：
# 汇总
# ===========================================================================
section '敏感落盘：数据库 dump 必须用 umask 077 创建'
# dump 含全库数据（含 mysql 系统库的用户表）。默认 umask 022 下会先以 0644
# 写入、写完才 chmod 600，这段时间同机任何用户都能读走整个库。
# 检查 db_backup_dump 里的写文件调用是否被 ( umask 077 ... ) 包住。
if grep -qE '^\s*\(\s*umask 077' lib/db.sh; then
    ok 'db.sh 用 umask 077 包裹敏感写入'
else
    warn 'db.sh 未见 ( umask 077 ... ) 包裹：dump 可能存在 644 窗口'
fi
# 逐处核对：每个 `gzip -c >"$file"` 所在的 if 分支里，前面 8 行内必须有 umask 077
_dump_n=0 _dump_uncovered=0
while IFS=: read -r _ln _rest; do
    _dump_n=$((_dump_n + 1))
    # 只看非注释行：注释里提到 umask 077 不算数（否则去掉真实代码也能蒙混过关）
    if ! sed -n "$((_ln > 8 ? _ln - 8 : 1)),${_ln}p" lib/db.sh \
            | grep -v '^[[:space:]]*#' | grep -q 'umask 077'; then
        _dump_uncovered=$((_dump_uncovered + 1))
    fi
done < <(grep -nE 'gzip -c >"\$file"' lib/db.sh)
if (( _dump_n == 0 )); then
    warn '未找到 db.sh 的 dump 写入点（函数可能改名，请更新本检查）'
elif (( _dump_uncovered > 0 )); then
    warn "${_dump_n} 处 dump 写入中有 ${_dump_uncovered} 处未用 umask 077 包裹"
else
    ok "全部 ${_dump_n} 处 dump 写入都在 umask 077 子 shell 内"
fi

section '敏感文件：不接受「先宽后收」的创建方式'
# 反例：>file 之后 chmod 600。本项目对凭据已用 mktemp+install 原子写，
# 新增的敏感文件也应沿用（见 lib/db.sh 的 db_atomic_write_600）。
if grep -nE 'db_atomic_write_600' lib/db.sh >/dev/null 2>&1; then
    ok '凭据写入使用原子写函数（mktemp + install -m 600）'
else
    warn '未见 db_atomic_write_600：确认凭据写入没有 644 窗口'
fi

printf '\n===== 卫生回归汇总：PASS=%d  WARN=%d  FAIL=%d =====\n' "$PASS" "$WARN" "$FAIL"
printf '说明：[WARN] 是「以后别再犯」的提醒清单，不阻断（本测试仍 exit 0）；\n'
printf '      只有 set -e / curl|sh / bash 4.3+ 特性 / 入口缺守卫 / 测试缺判定才 [FAIL]。\n'
if (( FAIL > 0 )); then
    printf '结论：[FAIL] 有 %d 项破坏项目规则的违例，请按上面清单修复\n' "$FAIL"
    exit 1
fi
if (( WARN > 0 )); then
    printf '结论：[PASS] 无阻断项；%d 项 WARN 已列出，修复后 WARN 会逐步减少\n' "$WARN"
else
    printf '结论：[PASS] 全部卫生规则满足\n'
fi
exit 0
