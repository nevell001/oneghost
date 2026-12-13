#!/usr/bin/env bash
# ===========================================================================
# tests/test-content-validation-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：下载内容必须验证「像不像它该有的样子」
#
# 背景（真实事故）：downloads.mariadb.com 在部分网络下对公钥地址返回
# HTTP 200 + HTML 门户页（实测 688KB 的 <!DOCTYPE html>）。curl -f 只认
# 状态码，200 即成功；代码只检查「文件非空」，于是网页被当成公钥交给 gpg，
# gpg 读不出指纹，最终报「指纹不符：期望 …, 实际 无法读取」——报错方向与
# 真实原因完全相反，排查时很容易误判为上游轮换了密钥。
#
# 断言：
#   1) HTML 检测识别常见变体（DOCTYPE / 小写 html / XML 声明 / 前导空白）
#   2) JSON 检测只认 { 或 [ 开头
#   3) PGP 公钥检测覆盖 ASCII-armored 与二进制两种格式
#   4) ws_reject_html 对 HTML 返回非 0，对正常内容返回 0
#   5) 真实下载点确实调用了这些判定（MariaDB 公钥、版本检查 JSON）
#
# 用法：bash tests/test-content-validation-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-content.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未找到：$2）" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
log_warn() { :; }
log_info() { :; }
log_error() { :; }
log_debug() { :; }

echo '== 1) HTML 检测 =='
mk() { printf '%s' "$2" >"$TMP/$1"; }
mk html_doctype '<!DOCTYPE html><html><body>portal</body></html>'
mk html_lower '<html><head><title>x</title></head></html>'
mk html_lead $'\n  \n<!doctype html><html></html>'
mk html_xml '<?xml version="1.0"?><error>not found</error>'
mk nothtml_json '{"ok":true}'
mk nothtml_text 'plain text content'
mk nothtml_sh '#!/bin/bash'
for f in html_doctype html_lower html_lead html_xml; do
    if ws_looks_like_html "$TMP/$f"; then ok "识别 HTML：$f"; else bad "未识别 HTML：$f"; fi
done
for f in nothtml_json nothtml_text nothtml_sh; do
    if ws_looks_like_html "$TMP/$f"; then bad "误判为 HTML：$f"; else ok "不误判：$f"; fi
done
: >"$TMP/empty"
if ws_looks_like_html "$TMP/empty"; then bad '空文件被当成 HTML'; else ok '空文件不误判'; fi

echo '== 2) JSON 检测 =='
mk j1 '{"cycles":[]}'
mk j2 '  [{"cycle":"8.4"}]'
mk j3 'garbage'
ws_looks_like_json "$TMP/j1" && ok '识别 { 开头的 JSON' || bad '未识别对象 JSON'
ws_looks_like_json "$TMP/j2" && ok '识别 [ 开头的 JSON（含前导空白）' || bad '未识别数组 JSON'
if ws_looks_like_json "$TMP/j3"; then bad '非 JSON 被误判'; else ok '非 JSON 不误判'; fi
if ws_looks_like_json "$TMP/html_doctype"; then bad 'HTML 被误判为 JSON'; else ok 'HTML 不算 JSON'; fi

echo '== 3) PGP 公钥检测 =='
mk key_armored '-----BEGIN PGP PUBLIC KEY BLOCK-----

mQINBF'
printf '\231\001\015\004' >"$TMP/key_binary"
mk key_not 'not a key at all'
ws_looks_like_pgp_key "$TMP/key_armored" && ok '识别 ASCII-armored 公钥' || bad '未识别 armored 公钥'
ws_looks_like_pgp_key "$TMP/key_binary" && ok '识别二进制公钥（首字节 0x99）' || bad '未识别二进制公钥'
if ws_looks_like_pgp_key "$TMP/key_not"; then bad '普通文本被误判为公钥'; else ok '普通文本不误判为公钥'; fi
if ws_looks_like_pgp_key "$TMP/html_doctype"; then bad 'HTML 被误判为公钥'; else ok 'HTML 不是公钥（核心场景）'; fi

echo '== 4) ws_reject_html 行为 =='
if ws_reject_html "$TMP/html_doctype" '测试公钥'; then
    bad 'HTML 未被拒绝'
else
    ok 'HTML 被拒绝（返回非 0）'
fi
ws_reject_html "$TMP/key_armored" '测试公钥' && ok '正常内容通过' || bad '正常内容被误拒'
ws_reject_html "$TMP/j1" '测试 JSON' && ok 'JSON 通过（不被 HTML 判定拦住）' || bad 'JSON 被误拒'

echo '== 5) 真实下载点确实做了校验 =='
# MariaDB apt 公钥：必须用统一判定，而不是只看非空
if grep -qF 'ws_looks_like_pgp_key' "$ROOT/lib/db.sh"; then
    ok 'MariaDB 公钥用统一 PGP 判定'
else
    bad 'MariaDB 公钥未用统一 PGP 判定'
fi
has "$(cat "$ROOT/lib/db.sh")" '公钥地址返回的不是 PGP 公钥' '内容不对时明确告警'
# 版本检查下载 JSON：不能把 HTML 当成 API 响应
if grep -qF 'ws_looks_like_html' "$ROOT/lib/version_check.sh"; then
    ok '版本检查拒绝 HTML 响应'
else
    bad '版本检查未拒绝 HTML 响应'
fi
# 公共库集中提供判定，避免各模块各写一份
has "$(cat "$ROOT/lib/common.sh")" 'ws_looks_like_pgp_key()' '公共库提供 PGP 判定'
has "$(cat "$ROOT/lib/common.sh")" 'ws_looks_like_json()' '公共库提供 JSON 判定'
has "$(cat "$ROOT/lib/common.sh")" 'ws_looks_like_html()' '公共库提供 HTML 判定'

echo '== 6) apt-get update 有超时保护 =='
c=$(cat "$ROOT/lib/common.sh")
has "$c" 'Acquire::https::Timeout' 'apt 配置了 https 超时'
has "$c" 'OG_APT_UPDATE_TIMEOUT' 'apt-get update 有外层超时变量'
has "$c" '未完成（网络慢？），先按现有索引继续' '超时后不阻塞流程'

# 生成的配置文件带 vim modeline：注释里的 "vim:" 会被 vim 当选项解析，
# 旧写法 `... in vim: LANG=C.UTF-8 vim <file>` 触发 E518 未知选项，
# 每次 vim 打开都报错。现在统一用合法 modeline 并实测 vim 不再报错。
_ml_bad=0
for _t in "$ROOT"/templates/*.tpl "$ROOT"/templates/*.conf; do
    [[ -f $_t ]] || continue
    # 任何包含 "vim:" 的行都必须是合法的 vim 选项形式
    while IFS= read -r _line; do
        case $_line in
            *'vim: '*': '*|*'vim: set '*|*'vim: ft='*|*'vim: syntax='*) ;;
            *'vim:'*) _ml_bad=$((_ml_bad + 1)); printf '  [FAIL] %s 含非法 modeline：%s\n' "${_t#$ROOT/}" "$_line" ;;
        esac
    done < <(grep -h 'vim:' "$_t" 2>/dev/null || true)
done
if (( _ml_bad == 0 )); then
    ok '模板里的 vim modeline 全部合法（打开不再报 E518）'
else
    bad "${_ml_bad} 处模板 modeline 会让 vim 报 E518"
fi
printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1