#!/usr/bin/env bash
# 离线回归：证书签发失败时不得生成 443 配置 + die 不得被命令替换吞掉
# （不联网、不需要 root、不碰真实证书与 nginx）
#
# 线上事故（2026-11-10，Anolis 8.10，本站 bdzppc.com）：
#   [FAIL] acme.sh --issue 失败
#   [FAIL] 证书部署失败：acme.sh --install-cert -d      <- 域名是空的
#   [ OK ] 已生成 80 跳转 + 443 站点
#   [FAIL] nginx: [emerg] invalid number of arguments in "ssl_certificate"
#
# 根因：`primary=$(https_issue ...)` —— 命令替换开子 shell，die 里的 exit 只退出子 shell，
# 主流程拿到空字符串继续跑；于是空证书路径被渲进模板变成 `ssl_certificate ;`，
# 真正的失败原因（签发失败）反而被 nginx 的语法错盖住。
#
# 这里锁死四件事：
#   1) 结果走全局变量（HTTPS_PRIMARY / HTTPS_CERT），失败时 die 能真正终止主流程；
#   2) 证书/私钥为空或文件不存在时，渲染前就拒绝，绝不写 443 配置；
#   3) www 子域解析不到时只签主域名（这是签发失败的头号原因）；
#   4) 进度条步骤超预算不再让总数往上爬（曾出现 [7/7] [8/8]）。
#
# 用法：bash tests/test-https-fail-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-https.XXXXXX")
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

LOG=$TMP/log; : >"$LOG"
OG_LOG=$TMP/ws.log; : >"$OG_LOG"
DRY_RUN=0
MANAGED_MARKER='Managed by oneghost'
declare -A OPT=()
declare -a OG_CHANGED_DST=()
SSL_DIR=$TMP/ssl
ACME_WEBROOT=$TMP/acme
ACME_HOME=$TMP/acmehome
NGINX_CONF=$TMP/etc/nginx/nginx.conf
NGINX_SNIPPET_DIR=$TMP/etc/nginx/snippets
NGINX_VHOST_DIR=$TMP/etc/nginx/vhost
NGINX_LOG_DIR=$TMP/var/log/nginx
NGINX_BIN=$TMP/nginx
WEB_ROOT_BASE=$TMP/www
STATE_DIR=$TMP/state
mkdir -p "$(dirname "$NGINX_CONF")" "$NGINX_SNIPPET_DIR" "$NGINX_VHOST_DIR" \
         "$SSL_DIR" "$ACME_WEBROOT" "$STATE_DIR/state" "$WEB_ROOT_BASE"
: >"$NGINX_BIN"
OG_TPL_DIR=$ROOT/templates

log_info()  { printf 'info:%s\n' "$*" >>"$LOG"; }
log_warn()  { printf 'warn:%s\n' "$*" >>"$LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$LOG"; }
log_step()  { printf 'step:%s\n' "$*" >>"$LOG"; }
log_debug() { :; }
die()       { printf 'die:%s\n' "$*" >>"$LOG"; exit 1; }
state_get() { printf '%s' ''; }

has()   { if grep -qF -- "$2" "$LOG" 2>/dev/null; then ok "$1"; else bad "$1（实际：$(tr '\n' ' ' <"$LOG" 2>/dev/null)）"; fi; }
hasnt() { if grep -qF -- "$2" "$LOG" 2>/dev/null; then bad "$1（不该出现：$2）"; else ok "$1"; fi; }
eq()    { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '$2'）"; fi; }

ACME_ARGS=$TMP/acme.args; : >"$ACME_ARGS"
ACME_RC=0
# acme 桩：记录参数，按 $ACME_RC 返回
acme() { printf '%s\n' "$*" >>"$ACME_ARGS"; return "$ACME_RC"; }
# 解析探测桩：默认「能解析」
RESOLVE_RC=0
https_resolves() { return "$RESOLVE_RC"; }

echo '== 1) 签发成功：结果通过 HTTPS_PRIMARY 返回 =='
HTTPS_PRIMARY='旧值'
https_issue example.com '' webroot '' 2>/dev/null >/dev/null
eq '签发成功时设置主域名' "$HTTPS_PRIMARY" 'example.com'
if grep -qF -- '--issue' "$ACME_ARGS"; then ok '调用了 --issue'; else bad '应调用 --issue'; fi
if grep -qF -- '-d www.example.com' "$ACME_ARGS"; then ok 'www 可解析时一并签发'; else bad 'www 可解析时应一并签发'; fi

echo '== 2) www 解析不到：只签主域名，不拖累整单 =='
: >"$ACME_ARGS"; : >"$LOG"
RESOLVE_RC=1
https_issue example.com '' webroot '' 2>/dev/null >/dev/null
if grep -qF -- '-d www.example.com' "$ACME_ARGS"; then bad 'www 不可解析时不该带上 www'; else ok 'www 不可解析时剔除 www'; fi
if grep -qF -- '-d example.com' "$ACME_ARGS"; then ok '主域名仍然签发'; else bad '主域名应签发'; fi
has '给出可操作的提示' 'www.example.com 当前无法解析'
RESOLVE_RC=0

echo '== 3b) acme exit 2 且本地证书仍有效：视为成功，继续部署 =='
: >"$ACME_ARGS"; : >"$LOG"
mkdir -p "$ACME_HOME/example.com"
printf 'cert\n' >"$ACME_HOME/example.com/fullchain.cer"
ACME_RC=2
https_issue example.com '' webroot '' >/dev/null 2>&1; rc=$?
eq 'exit 2 + 证书存在 → 成功' "$rc" '0'
eq '主域名仍然返回' "$HTTPS_PRIMARY" 'example.com'
has '说明跳过原因' '证书仍在有效期内'
rm -rf "$ACME_HOME/example.com"
ACME_RC=2
( https_issue example.com '' webroot '' >/dev/null 2>&1 ) ; rc=$?
eq 'exit 2 但证书不存在 → 仍失败' "$rc" '1'
ACME_RC=0

echo '== 3) 签发失败：die 真的终止（退出码 1），不再被命令替换吞掉 =='
: >"$ACME_ARGS"; : >"$LOG"
ACME_RC=1
( https_issue example.com '' webroot '' >/dev/null 2>&1 ) ; rc=$?
eq '签发失败退出码为 1' "$rc" '1'
hasnt '失败时不再返回主域名' 'issue:'
ACME_RC=0

echo '== 4) 部署失败同样终止，且主域名为空时提前拦截 =='
: >"$ACME_ARGS"
ACME_RC=1
( https_deploy_cert example.com example.com >/dev/null 2>&1 ) ; rc=$?
eq '部署失败退出码为 1' "$rc" '1'
: >"$ACME_ARGS"
ACME_RC=0
( https_deploy_cert '' example.com >/dev/null 2>&1 ) ; rc=$?
eq '主域名为空时提前拦截' "$rc" '1'
if grep -qF -- '--install-cert' "$ACME_ARGS"; then bad '主域名为空时不该调用 install-cert'; else ok '主域名为空时没有调用 install-cert'; fi

echo '== 5) 渲染前的兜底：证书为空 / 文件不存在一律拒绝 =='
CONF=$NGINX_VHOST_DIR/example.com.conf
( https_render_vhost example.com example.com '' '' "$CONF" >/dev/null 2>&1 ) ; rc=$?
eq '证书路径为空 → 拒绝生成' "$rc" '1'
[[ -f $CONF ]] && bad '拒绝时不该写出配置文件' || ok '拒绝时没有写出配置文件'

( https_render_vhost example.com example.com "$SSL_DIR/example.com/fullchain.pem" \
      "$SSL_DIR/example.com/privkey.pem" "$CONF" >/dev/null 2>&1 ) ; rc=$?
eq '证书文件不存在 → 拒绝生成' "$rc" '1'
[[ -f $CONF ]] && bad '证书缺失时不该写出配置文件' || ok '证书缺失时没有写出配置文件'

echo '== 6) 源码层护栏：能 die 的函数不得用 $( ) 取返回值 =='
# 只查「赋值语境」$( ... )：注释里提到这种写法不算
if grep -qE '=\$\(https_issue' "$ROOT/lib/https.sh"; then
    bad 'https.sh 里仍有 $(https_issue ...)：die 会被子 shell 吞掉'
else
    ok 'https.sh 里没有 $(https_issue ...)'
fi
if grep -qE '=\$\(https_deploy_cert' "$ROOT/lib/https.sh"; then
    bad 'https.sh 里仍有 $(https_deploy_cert ...)'
else
    ok 'https.sh 里没有 $(https_deploy_cert ...)'
fi

echo '== 7) 进度条：步骤超预算时钉死总数，不往上爬 =='
out=$( { progress_init 2; progress_step 'A'; progress_step 'B'; progress_step 'C'; } 2>&1 )
if [[ $out == *'[2/2'* ]]; then ok '第三格仍显示 2/2'; else bad "总数被撑大了：$out"; fi
if [[ $out == *'[3/3'* || $out == *'[3/2'* ]]; then bad '不应出现 3/3 或 3/2'; else ok '没有出现超预算的格数'; fi
if grep -qF '步骤数超出预估总数' "$OG_LOG"; then ok '日志里留下超预算痕迹'; else bad '日志应记录超预算'; fi

echo '== 8) 全链路：签发失败时 HTTP 站点必须原样保留 =='
# 复现线上那一步：站点已建好（HTTP 可用），接着开 HTTPS 但 CA 不给证书
VHOST=$NGINX_VHOST_DIR/example.com.conf
printf '%s\nserver { listen 80; server_name example.com; }\n' "$MANAGED_MARKER" > "$VHOST"
cp "$VHOST" "$TMP/vhost.before"
: >"$NGINX_SNIPPET_DIR/acme-challenge.conf"
chmod +x "$NGINX_BIN" 2>/dev/null || true
mkdir -p "$ACME_HOME" && printf '#!/bin/sh\nexit 0\n' >"$ACME_HOME/acme.sh" && chmod +x "$ACME_HOME/acme.sh"
vhost_validate_domain() { return 0; }
vhost_file_domain() { printf 'example.com'; }
vhost_conf_path() { printf '%s' "$VHOST"; }
: >"$ACME_ARGS"
ACME_RC=1
( https_enable example.com '' webroot '' >/dev/null 2>&1 ) ; rc=$?
eq '签发失败时整条 HTTPS 流程中止' "$rc" '1'
if diff -q "$TMP/vhost.before" "$VHOST" >/dev/null 2>&1; then
    ok '原 HTTP 站点配置未被改写（仍可访问）'
else
    bad '原 HTTP 站点配置被改写了'
fi
[[ -f $NGINX_VHOST_DIR/example.com-ssl.conf ]] && bad '不该生成独立的 443 配置' || ok '没有生成任何 443 配置'
ACME_RC=0

printf '\n合计：%d 通过 / %d 失败\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
