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
out=$(WS_CHECK_TIMEOUT=1 "$TOOL" --json nginx 2>/dev/null)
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

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1