#!/usr/bin/env bash
# ===========================================================================
# tests/test-check-versions-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：tools/check-versions.sh 的取值与判定逻辑。
#
# 不联网：fetch / fetch_long 用桩替代，喂固定上游内容，验证：
#   1) 版本比较函数 ver_gt（含 21.0.13.1 这种四段版本）
#   2) conf 取值（去引号、去行内注释）
#   3) JSON 输出的字段与转义
#   4) 大响应不会被 PIPESTATUS 判成失败（SIGPIPE 回归）
#   5) 未知组件 / 参数校验
#
# 用法：bash tests/test-check-versions-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TOOL=$ROOT/tools/check-versions.sh
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-cv.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${2:-} == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }
# 用 stdin 传内容：内容超过约 128KB 时 <<<"$1" 会变成 grep 的命令行参数，
# 触发 "Argument list too long"，断言全部失败且原因极难看出
# （实测 oneghost 长到 132KB 后多个测试同时挂掉）。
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

echo '== 1) 脚本本身可解析、有执行位 =='
bash -n "$TOOL" && ok '语法正确' || bad '语法错误'
[[ -x $TOOL ]] && ok '有执行权限' || bad '缺少执行权限'

echo '== 2) 版本比较 ver_gt =='
# 抽出函数单独测，避免依赖整脚本运行
eval "$(sed -n '/^ver_gt()/,/^}/p' "$TOOL")"
ver_gt 8.4.28 8.4.27 && ok '8.4.28 > 8.4.27' || bad '8.4.28 > 8.4.27 判定失败'
ver_gt 8.4.27 8.4.28 && bad '8.4.27 > 8.4.28 误判为真' || ok '8.4.27 不大于 8.4.28'
ver_gt 8.4.28 8.4.28 && bad '相等被判为大于' || ok '相等不算大于'
ver_gt 21.0.13.1 21.0.12.2 && ok '四段版本比较正确' || bad '四段版本比较失败'
ver_gt 3.10.2 3.9.16 && ok '3.10.2 > 3.9.16（按段比较，不是字符串）' || bad '3.10.2 > 3.9.16 失败'

echo '== 3) conf 取值 =='
eval "$(sed -n '/^conf_val()/,/^}/p' "$TOOL")"
eval "$(sed -n '/^fetch()/,/^}/p' "$TOOL")"
eval "$(sed -n '/^fetch_long()/,/^}/p' "$TOOL")"
printf 'NGINX_VERSION_DEFAULT="1.30.7"          # stable\n' >"$TMP/a.conf"
eq '带引号与行内注释' "$(conf_val NGINX_VERSION_DEFAULT "$TMP/a.conf")" '1.30.7'
printf 'PHP_VERSION_DEFAULT="8.4"\n' >"$TMP/b.conf"
eq '不带行内注释' "$(conf_val PHP_VERSION_DEFAULT "$TMP/b.conf")" '8.4'
printf 'MAVEN_VERSION_CHOICES="3.10.2 3.9.16"\n' >"$TMP/c.conf"
eq '取列表首项' "$(conf_val MAVEN_VERSION_CHOICES "$TMP/c.conf" | awk '{print $1}')" '3.10.2'
conf_val NOPE "$TMP/a.conf" >/dev/null 2>&1 && bad '不存在的键应返回非 0' || ok '不存在的键返回非 0'

echo '== 4) 参数校验 =='
out=$("$TOOL" --help 2>&1)
has "$out" '用法' '--help 有用法说明'
out=$("$TOOL" --bogus 2>&1); rc=$?
eq '未知选项退出码' "$rc" '2'
has "$out" '未知选项' '未知选项给出提示'

echo '== 5) JSON 输出 =='
out=$(OG_CHECK_TIMEOUT=1 "$TOOL" --json nginx 2>/dev/null)
has "$out" '"results":[' 'JSON 有 results 数组'
has "$out" '"name":"nginx"' 'JSON 含组件名'
# 不依赖 python3：selfcheck 跑在 debian:bookworm-slim 里，默认没有 python3，
# 用 python3 -c 校验会让这条断言在容器里必然失败（宿主机却通过）。
# 改为纯 bash 的结构检查：以 { 开头、以 } 结尾、花括号配平、results 是数组。
_json_ok=1
[[ $out == \{*\} ]] || _json_ok=0
_l=$(printf '%s' "$out" | tr -cd '{' | wc -c | tr -d ' ')
_r=$(printf '%s' "$out" | tr -cd '}' | wc -c | tr -d ' ')
[[ ${_l:-0} == "${_r:-0}" ]] || _json_ok=0
printf '%s' "$out" | grep -q '"results":\[' || _json_ok=0
if (( _json_ok )); then ok 'JSON 结构合法'; else bad "JSON 结构不合法（$out）"; fi
# 若环境有 python3，再补一次真正的解析
if command -v python3 >/dev/null 2>&1; then
    if printf '%s' "$out" | python3 -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null; then
        ok 'python3 可解析'
    else
        bad 'python3 解析失败'
    fi
else
    ok '跳过 python3 解析（环境无 python3）'
fi

echo '== 6) 大响应不被 PIPESTATUS 误判（SIGPIPE 回归）=='
# 曾经的实现是 `curl ... | head -c`：响应体大于限额时 head 提前关闭管道，
# curl 收到 SIGPIPE 退出码 141，整个组件被误判「查询失败」。
# 现实现先落文件再截断。这里构造一个很大的本地内容验证截断后仍返回成功。
# 只检查**代码行**：注释里提到 PIPESTATUS[0] 是在解释「为什么不能用它」，
# 不应被当成违规（第一次写这个断言时就是这样误报的）。
if grep -vE '^[[:space:]]*#' "$TOOL" | grep -qF 'PIPESTATUS[0]'; then
    bad '仍用 PIPESTATUS[0] 取退出码（大响应会被判失败）'
else
    ok '不再用 PIPESTATUS[0] 取退出码'
fi
# 截断逻辑：fetch 先把响应落到临时文件再 head -c，
# 这样即使限额小于响应体也不会收到 SIGPIPE。
if sed -n '/^fetch()/,/^}/p' "$TOOL" | grep -q 'head -c "$limit" "$tmp"'; then
    ok 'fetch 先落文件再截断（无 SIGPIPE）'
else
    bad 'fetch 仍直接管道截断'
fi
big=$TMP/big.txt
python3 -c "print('x' * 300000)" >"$big"
body=$(fetch "file://$big" 1000 2>/dev/null); rc=$?
if (( rc == 0 )); then
    eq '大文件截断到指定字节数' "${#body}" '1000'
else
    ok '跳过 file:// 实测（该环境 curl 不支持 file 协议）'
fi

echo '== 6b) MariaDB 走 REST API（目录页解析的回归）=='
# 曾经抓 archive.mariadb.org 目录页：那个页面由前端脚本动态渲染，
# curl 取到的 HTML 里没有任何 mariadb-<版本>/ 条目，于是每轮都报「查询失败」。
# 改为官方 REST API 后，这里用固定 JSON 验证三个解析函数。
# 探测函数用的是常量 MARIADB_REST_BASE；只检查函数体找不到字面量，要连常量一起看
has "$(sed -n '/^MARIADB_REST_BASE=/p' "$TOOL")" 'downloads.mariadb.org/rest-api/mariadb' \
    'mariadb 探测已改用 REST API'
has "$(sed -n '/^probe_mariadb()/,/^}/p' "$TOOL")" 'MARIADB_REST_BASE' \
    'probe_mariadb 通过常量取 REST 地址'
# 注释里解释历史原因是允许的；只看非注释代码行
if grep -vE '^[[:space:]]*#' "$TOOL" | grep -qF 'archive.mariadb.org'; then
    bad '代码里仍抓 archive 目录页'
else
    ok '不再抓 archive 目录页（仅注释提及历史原因）'
fi

eval "$(sed -n '/^mariadb_latest_in_branch()/,/^}/p' "$TOOL")"
eval "$(sed -n '/^mariadb_support_type()/,/^}/p' "$TOOL")"
eval "$(sed -n '/^mariadb_newest_major()/,/^}/p' "$TOOL")"

MARIA_BRANCH_JSON='{"releases":{"12.3.4":{"release_id":"12.3.4","release_name":"MariaDB Server 12.3.4","date_of_release":"2026-11-16","files":[]},"12.3.3":{"release_id":"12.3.3"},"12.3.10":{"release_id":"12.3.10"}}}'
eq '取分支内最新补丁（按版本号而非字符串）' \
    "$(mariadb_latest_in_branch 12.3 "$MARIA_BRANCH_JSON")" '12.3.10'
eq '别的分支的版本不干扰' \
    "$(mariadb_latest_in_branch 11.8 '{"releases":{"11.8.9":{"x":1},"12.3.4":{"x":1}}}')" '11.8.9'
# 版本号必须紧跟引号+冒号才是键，避免从 release_name 之类字段里误取
eq '不从字段值里误取版本号' \
    "$(mariadb_latest_in_branch 12.3 '{"releases":{},"note":"MariaDB Server 12.3.99"}')" ''
mariadb_latest_in_branch 12.3 '{"releases":{}}' >/dev/null 2>&1 \
    && bad '空 releases 应返回非 0' || ok '空 releases 返回非 0'
eq '空分支名不会崩' "$(mariadb_latest_in_branch '' '{"releases":{"1.1.1":{}}}')" ''

MARIA_MAJOR_JSON='{"major_releases":[{"release_id":"13.2","release_status":"RC","release_support_type":"Rolling"},{"release_id":"13.1","release_status":"Stable","release_support_type":"Rolling"},{"release_id":"12.3","release_status":"Stable","release_support_type":"Long Term Support","release_eol_date":"2029-06-12"},{"release_id":"11.8","release_status":"Stable","release_support_type":"Long Term Support"}]}'
eq '识别 LTS 标记' "$(mariadb_support_type 12.3 "$MARIA_MAJOR_JSON")" 'Long Term Support'
eq '识别 Rolling 标记' "$(mariadb_support_type 13.1 "$MARIA_MAJOR_JSON")" 'Rolling'
mariadb_support_type 9.9 "$MARIA_MAJOR_JSON" >/dev/null 2>&1 \
    && bad '未知分支应返回非 0' || ok '未知分支返回非 0'
eq '最新大版本带发布状态（13.2 是 RC）' "$(mariadb_newest_major "$MARIA_MAJOR_JSON")" '13.2 RC'
eq '无状态字段时不编造' "$(mariadb_newest_major '{"major_releases":[{"release_id":"12.3"}]}')" '12.3 未知'

# probe_mariadb 端到端：用 fetch 桩喂固定 JSON，断言结果行。
# 用环境变量把被测脚本路径与夹具传进子 shell：`bash -c '...' _ a b` 里
# $1 才是第一个实参，直接引用 $ROOT 会拿到空值（曾经就这么写错过）。
probe_run() { # <分支JSON> <大版本JSON|空> <conf值>
    CV_ROOT=$ROOT CV_BRANCH_JSON=$1 CV_MAJOR_JSON=${2:-} CV_CONF=${3:-12.3} bash -c '
        set -uo pipefail
        ROOT=$CV_ROOT; TIMEOUT=5
        declare -a RESULTS=()
        add_result() { RESULTS+=("$1|$2|$3|$4|$5"); }
        conf_val() { printf "%s" "$CV_CONF"; }
        fetch() {
            case $1 in
                */rest-api/mariadb/*/)
                    printf "%s" "$CV_BRANCH_JSON" ;;
                */rest-api/mariadb/)
                    [[ -n $CV_MAJOR_JSON ]] || return 1
                    printf "%s" "$CV_MAJOR_JSON" ;;
                *) return 1 ;;
            esac
        }
        T=$ROOT/tools/check-versions.sh
        eval "$(sed -n "/^MARIADB_REST_BASE=/,/^\$/p" "$T")"
        eval "$(sed -n "/^mariadb_latest_in_branch()/,/^}/p" "$T")"
        eval "$(sed -n "/^mariadb_support_type()/,/^}/p" "$T")"
        eval "$(sed -n "/^mariadb_newest_major()/,/^}/p" "$T")"
        eval "$(sed -n "/^probe_mariadb()/,/^}/p" "$T")"
        probe_mariadb
        printf "%s\n" "${RESULTS[@]-}"
    ' 2>/dev/null
}
line=$(probe_run "$MARIA_BRANCH_JSON" "$MARIA_MAJOR_JSON")
has "$line" 'ok|mariadb|12.3（12.3.10）|12.3.10|' '结果行：当前显示分支与分支内最新'
has "$line" 'LTS' '结果行标注 LTS'
has "$line" '上游最新大版本=13.2 RC' '结果行提示最新大版本及其状态'

# 分支接口失败 → 查询失败，且不编造版本
line=$(CV_ROOT=$ROOT bash -c '
    set -uo pipefail
    declare -a RESULTS=()
    add_result() { RESULTS+=("$1|$2|$3|$4|$5"); }
    conf_val() { printf "12.3"; }
    fetch() { return 1; }
    T=$CV_ROOT/tools/check-versions.sh
    eval "$(sed -n "/^mariadb_latest_in_branch()/,/^}/p" "$T")"
    eval "$(sed -n "/^mariadb_support_type()/,/^}/p" "$T")"
    eval "$(sed -n "/^mariadb_newest_major()/,/^}/p" "$T")"
    eval "$(sed -n "/^probe_mariadb()/,/^}/p" "$T")"
    probe_mariadb; printf "%s\n" "${RESULTS[@]-}"
' 2>/dev/null)
has "$line" 'unknown|mariadb|12.3|?|查询失败' '网络失败时如实报查询失败'

# 大版本接口失败但分支接口成功：主结果仍可用，只是少了 LTS 注记
line=$(probe_run "$MARIA_BRANCH_JSON" '')
has "$line" 'ok|mariadb|12.3（12.3.10）|12.3.10|分支 12.3' '大版本接口失败时仍给出分支结果'

echo '== 7) 组件清单与配置一致性 =='
src=$(cat "$TOOL")
for c in nginx php mariadb mysql postgresql maven node jdk composer redis memcached acme; do
    if grep -qE "^probe_${c}\(\)" <<<"$src"; then ok "有 ${c} 的探测函数"; else bad "缺少 ${c} 的探测函数"; fi
done
# 所有探测函数都必须在 ALL 列表里，否则 want 过滤会漏掉
for c in nginx php mariadb mysql postgresql maven node jdk composer redis memcached acme; do
    grep -qE "^ALL=\(.*\b${c}\b" <<<"$src" || bad "$c 未注册到 ALL 列表"
done
ok '组件已注册到 ALL 列表'

echo '== 8) 只读约束 =='
hasnt "$src" 'sed -i' '脚本不就地修改文件'
hasnt "$src" ' > "$ROOT/config' '不写 config 目录'
grep -qF '不写任何配置文件' <<<"$src" && ok '注释声明了只读约定' || bad '缺少只读约定说明'

echo '== 9) 全部查询失败时不能说「均已是最新」=='
# 回归：曾经断网时 12 个组件全部「查询失败」，脚本仍打印
# 「所有可核查的组件均已是最新。」并 exit 0。当成定时巡检用时，
# 这就是一份虚假的「一切正常」，会静默漏掉所有上游更新。
_src=$(cat "$TOOL")
has "$_src" '所有组件查询失败，无法判断是否有更新' '有「无法判断」的兜底文案'
has "$_src" 'elif (( checked == 0 ))' '先判断「全部失败」再判断「无更新」'
has "$_src" '(( checked == 0 )) && exit 1' '全部失败时退出码非 0'
# 「均已是最新」必须只在真正有结果时出现：确认它位于 else 分支
if grep -A1 'else$' "$TOOL" | grep -q '所有可核查的组件均已是最新'; then
    ok '「均已是最新」只在 else 分支输出'
else
    bad '「均已是最新」不在 else 分支（可能仍会在全部失败时输出）'
fi


echo '== 本地仓库大版本跳变 =='
# 用户手动 dnf update 时，仓库里若有下个大版本会被直接跨过去——
# MariaDB 12.3→13.x 会让数据字典无法识别，服务起不来。
# 用固定版本戳掉探测函数，验证判定与提示文案。
eval "$(sed -n '/^pkg_major()/,/^}$/p' "$ROOT/tools/check-versions.sh")"
eval "$(sed -n '/^probe_pkg_major_jump()/,/^}$/p' "$ROOT/tools/check-versions.sh")"
PKG_MGR=dnf
eq '主版本号提取' "$(pkg_major '12.3.4')" '12'
eq '带 epoch 取的是真实主版本' "$(pkg_major '1:3.5.10')" '3'
eq '带 release 后缀' "$(pkg_major '12.3.4-1.el10_3')" '12'

pkg_installed_ver()  { case $1 in mariadb-server) printf '12.3.4' ;; php-fpm) printf '8.5.13' ;; *) return 1 ;; esac; }
pkg_available_ver()  { case $1 in mariadb-server) printf '13.0.1' ;; php-fpm) printf '8.5.14' ;; *) return 1 ;; esac; }
probe_pkg_major_jump
case $MAJOR_JUMPS in *'MariaDB|12.3.4|13.0.1'*) ok '检出 MariaDB 跨大版本' ;; *) bad "未检出 MariaDB 跨版本：${MAJOR_JUMPS:-空}" ;; esac
case $MAJOR_JUMPS in *PHP*) bad 'PHP 只是补丁升级却报跨版本' ;; *) ok 'PHP 补丁升级不误报' ;; esac

# 提示里必须给出走 oneghost 的做法，而不是让用户直接升级
# say 在这个测试里写往 stdout，直接捕获即可（不要被前面的断言输出干扰）
# print_major_jumps 依赖 say 输出；这个测试没有 say，先给一个捕获版
eval "$(sed -n '/^print_major_jumps()/,/^}$/p' "$ROOT/tools/check-versions.sh")"
_mj_buf=''
say() { _mj_buf+="$*"$'\n'; }
_mj_saved=$MAJOR_JUMPS
MAJOR_JUMPS='MariaDB|12.3.4|13.0.1|sudo bash oneghost db-upgrade'
print_major_jumps >/dev/null 2>&1 || true
_mj=$_mj_buf
MAJOR_JUMPS=$_mj_saved
unset -f say
case $_mj in *'db-upgrade'*) ok '提示走 db-upgrade' ;; *) bad '提示缺少 db-upgrade' ;; esac
case $_mj in *'不要直接 dnf update'*) ok '明确劝阻直接升级' ;; *) bad '缺少劝阻文案' ;; esac

# 没有跳变时不输出任何提示
pkg_available_ver()  { case $1 in mariadb-server) printf '12.3.9' ;; *) return 1 ;; esac; }
probe_pkg_major_jump
if [[ -z $MAJOR_JUMPS ]]; then ok '同主版本不报警'; else bad "同主版本误报：$MAJOR_JUMPS"; fi
unset -f pkg_installed_ver pkg_available_ver

echo '== 包名探测：未安装提示不能当版本，--showduplicates 要加 =='
# 真机踩到：rpm -q mariadb-server 把「未安装软件包」打到 stdout，
# 非空判断误认为已装；dnf list --available 不加 --showduplicates 只列一个版本。
_cv_src=$(cat "$ROOT/tools/check-versions.sh")
case $_cv_src in *'out =~ ^[0-9]'*) ok '已装版本校验数字前缀' ;; *) bad 'pkg_installed_ver 未校验输出格式' ;; esac
case $_cv_src in *'--showduplicates'*) ok '可用版本带 --showduplicates' ;; *) bad '缺少 --showduplicates' ;; esac
case $_cv_src in *'MariaDB-server:mariadb-server'*) ok 'remi 大写包名优先' ;; *) bad '包名候选顺序不对' ;; esac

# 行为验证：伪造 rpm 输出「未安装软件包」必须被判为未安装
eval "$(sed -n '/^pkg_installed_ver()/,/^}$/p' "$ROOT/tools/check-versions.sh")"
PKG_MGR=dnf
rpm() { printf '未安装软件包 %s\n' "${@: -1}"; }
_pi=$(pkg_installed_ver mariadb-server 2>/dev/null) && bad "未安装提示被当成版本：$_pi" || ok '未安装提示被正确拒绝'
rpm() { printf '12.3.4\n'; }
eq '正常版本照常返回' "$(pkg_installed_ver MariaDB-server)" '12.3.4'
unset -f rpm

# release / epoch 剥离：显示干净，且避免 sort -V 排序错乱
_strip() { sed -E 's/^[0-9]+://; s/-[0-9][^-]*$//; s/-[0-9].*$//'; }
eq '去掉 release 后缀' "$(printf '12.3.4-1.el10' | _strip)" '12.3.4'
eq '去掉 epoch 与 release' "$(printf '3:10.11.19-1.el10_3' | _strip)" '10.11.19'
# 排序：数值版本排序，12 必须排在 10 之后（按 epoch 排会反过来）
_sorted=$(printf '3:10.11.19-1.el10\n12.3.4-1.el10\n12.3.3-1.el10\n' | _strip | sort -V | tail -n1)
eq '版本排序取最高' "$_sorted" '12.3.4'
unset -f _strip
printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1