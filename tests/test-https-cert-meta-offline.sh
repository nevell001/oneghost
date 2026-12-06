#!/usr/bin/env bash
# 离线回归：证书元数据必须完整落盘（reloadcmd 不能是 heredoc 里的未定义变量）
#
# 事故（commit f071495 引入）：
#   lib/https.sh 的 https_record_cert 把
#       reloadcmd=$(printf '%q ' ...)
#       reloadcmd=${reloadcmd% }
#   缩进写进了未加引号的 heredoc。heredoc 体只做展开、不执行命令，而
#   `${reloadcmd% }` 在 set -u 下当场报「未定义变量」，整个展开中断；
#   重定向早已把文件截断，于是元数据变成 0 字节。函数既没检查 cat 的退出码，
#   也没有 set -e，仍然打印 [ OK ] 并返回 0。
#
# 后果：
#   * tools/renew-all.sh 读不到 domain / primary → 打印「跳过无效元数据」，
#     所有新签证书静默停止自动续期；
#   * https_list 输出空白行；
#   * vhost 对已开 HTTPS 的站点报「证书元数据/证书文件不可用」并拒绝更新。
#
# 这里锁死：元数据非空、关键字段齐全、reloadcmd 可被 meta_get 解析、
# 且没有任何一行以空白开头（heredoc 缩进会把键变成文本）。
#
# 用法：bash tests/test-https-cert-meta-offline.sh

set -uo pipefail
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/https.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/og-certmeta.XXXXXX")
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

STATE_DIR=$TMP/state
ACME_WEBROOT=$TMP/acme
NGINX_BIN=$TMP/nginx
NGINX_CONF=$TMP/etc/nginx/nginx.conf
mkdir -p "$STATE_DIR/state" "$ACME_WEBROOT" "$(dirname "$NGINX_CONF")"

CERT=$TMP/fullchain.pem
KEY=$TMP/privkey.pem
printf 'cert' >"$CERT"
printf 'key' >"$KEY"

META=$STATE_DIR/certs/example.com

echo '== 1) https_record_cert：元数据完整落盘 =='
https_record_cert example.com www.example.com example.com "$CERT" "$KEY" webroot >/dev/null 2>&1
rc=$?
[[ $rc -eq 0 ]] && ok '函数返回 0' || bad "函数返回 $rc"
[[ -s $META ]] && ok '元数据文件非空' || bad "元数据文件为空（$(wc -c <"$META" 2>/dev/null || printf 0) 字节）"

for kv in \
    "domain=example.com" \
    "primary=www.example.com" \
    "file_domain=example.com" \
    "fullchain=$CERT" \
    "privkey=$KEY" \
    "issue_mode=webroot" \
    "webroot=$ACME_WEBROOT"; do
    if grep -qxF "$kv" "$META" 2>/dev/null; then
        ok "字段正确：${kv%%=*}"
    else
        bad "字段缺失或不正确：$kv"
    fi
done

if grep -qE '^[[:space:]]+[a-zA-Z_][a-zA-Z0-9_]*=' "$META" 2>/dev/null; then
    bad '元数据里出现了带前导空白的键（heredoc 缩进会破坏 meta_get）'
else
    ok '没有带前导空白的键'
fi

echo '== 2) reloadcmd：可被 renew-all.sh 的 meta_get 解析 =='
reloadcmd=$(grep -m1 '^reloadcmd=' "$META" 2>/dev/null | cut -d= -f2-)
[[ -n $reloadcmd ]] && ok 'reloadcmd 非空' || bad 'reloadcmd 为空'
[[ $reloadcmd == *'-s reload' ]] && ok 'reloadcmd 带 -s reload' || bad "reloadcmd 异常：$reloadcmd"
[[ $reloadcmd == *"$NGINX_BIN"* && $reloadcmd == *"$NGINX_CONF"* ]] \
    && ok 'reloadcmd 使用当前 NGINX_BIN / NGINX_CONF' \
    || bad "reloadcmd 未包含 nginx 路径：$reloadcmd"

echo '== 3) 消费方：https_site_cert_paths 能读回证书路径 =='
if https_site_cert_paths example.com >/dev/null 2>&1; then
    ok 'https_site_cert_paths 返回 0'
    [[ $HTTPS_SITE_CERT == "$CERT" ]] && ok 'HTTPS_SITE_CERT 正确' || bad "HTTPS_SITE_CERT=$HTTPS_SITE_CERT"
    [[ $HTTPS_SITE_KEY == "$KEY" ]] && ok 'HTTPS_SITE_KEY 正确' || bad "HTTPS_SITE_KEY=$HTTPS_SITE_KEY"
else
    bad 'https_site_cert_paths 无法读取刚写入的元数据'
fi

printf '\n合计：%d 通过 / %d 失败\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
