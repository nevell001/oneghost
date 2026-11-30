#!/usr/bin/env bash
# 离线回归：阶段 1「安装路径与全局配置项」的校验（不联网、不需要 root）
#
# 覆盖 2026-11-10 线上实测事故：
#   用户在「Nginx 主配置文件」里填了目录（/usr/local/nginx），单项校验一路通过，
#   主配置被写到错误路径、mime.types 也没跟着过去，直到 systemctl restart nginx
#   才失败，终端只剩一句「Job for nginx.service failed」。
#
# 因此这里锁死三条规则：
#   1) 「文件」项必须是 .conf 文件，不能是已存在的目录；
#   2) 主配置不能放在安装前缀根下，也不能和站点/片段/日志目录同目录（会自包含）；
#   3) 上级目录不存在、且与已有目录高度相似的路径（/usr/localcal）要报可疑。
#
# 用法：bash tests/test-cfg-validate-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/wizard.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

# --- 依赖桩 ---------------------------------------------------------------
log_info()  { :; }
log_warn()  { printf '[WARN] %s\n' "$*" >&2; }
log_error() { printf '[ERR] %s\n' "$*" >&2; }
log_step()  { :; }
log_debug() { :; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-cfg.XXXXXX")
# Git Bash / MSYS 下 mktemp 可能返回 C:\... 形式，路径校验按 POSIX 绝对路径判定，
# 这里统一成 /c/... 形式，保证测试在 Windows 与 Linux 上语义一致。
command -v cygpath >/dev/null 2>&1 && TMP=$(cygpath -u "$TMP")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

LAST_OUT=''
expect_rc() {
    local label=$1 want=$2; shift 2
    local rc=0
    LAST_OUT=$("$@" 2>&1) || rc=$?
    if [[ $rc -eq $want ]]; then ok "$label"; else bad "$label（期望 $want，实际 $rc；输出：$LAST_OUT）"; fi
}
has() { if grep -qF -- "$2" <<<"${LAST_OUT:-}"; then ok "$1"; else bad "$1（实际输出：$LAST_OUT）"; fi; }

NGINX_PREFIX=/usr/local/nginx

echo '== 1) 「文件」项：目录 / 非 .conf 一律拒绝 =='
mkdir -p "$TMP/nginxdir"
expect_rc 'file: 已存在的目录被拒' 1 cfg_validate file "$TMP/nginxdir"
has       'file: 提示里给出 .conf 正确示例' '.conf'
expect_rc 'file: 手误路径 /usr/localcal/nginx 被拒（无 .conf 后缀）' 1 cfg_validate file /usr/localcal/nginx
expect_rc 'file: 合法主配置路径通过' 0 cfg_validate file /usr/local/nginx/conf/nginx.conf
expect_rc 'file: 相对路径被拒' 1 cfg_validate file nginx.conf
mkdir -p "$TMP/etc"
expect_rc 'file: 已存在且以 .conf 结尾的文件通过' 0 cfg_validate file "$TMP/etc/nginx.conf"

echo '== 2) 「目录」项：不能填文件、不能带尾斜杠 =='
touch "$TMP/afile"
expect_rc 'path: 指向已存在的文件被拒' 1 cfg_validate path "$TMP/afile"
expect_rc 'path: 带尾斜杠被拒' 1 cfg_validate path "$TMP/www/"
expect_rc 'path: 正常目录路径通过' 0 cfg_validate path "$TMP/www"

echo '== 3) 交叉校验 =='
NGINX_PREFIX=$TMP/nginx
NGINX_CONF=$TMP/nginx/conf/nginx.conf
NGINX_VHOST_DIR=$TMP/nginx/conf.d
NGINX_SNIPPET_DIR=$TMP/nginx/snippets
NGINX_LOG_DIR=$TMP/log/nginx
WEB_ROOT_BASE=$TMP/www
ACME_WEBROOT=$TMP/www/_acme
SSL_DIR=$TMP/ssl
LOG_DIR=$TMP/log/oneghost
BACKUP_ROOT=$TMP/backup
STATE_DIR=$TMP/state
SRC_CACHE_DIR=$TMP/cache

expect_rc '默认组合无冲突' 0 cfg_crosscheck

NGINX_CONF=$TMP/nginx/nginx.conf
expect_rc '主配置放在安装前缀根下 → 冲突' 1 cfg_crosscheck
has       '冲突提示指向 conf 子目录' 'conf/nginx.conf'

NGINX_CONF=$TMP/nginx/conf.d/nginx.conf
expect_rc '主配置与站点配置目录同目录 → 冲突' 1 cfg_crosscheck

NGINX_CONF=$TMP/nginx/conf/nginx.conf
LOG_DIR=$TMP/state
expect_rc '两个配置项指向同一目录 → 冲突' 1 cfg_crosscheck
LOG_DIR=$TMP/log/oneghost

echo '== 4) 手误路径识别 =='
mkdir -p "$TMP/usr/local"
NGINX_CONF=$TMP/usr/localcal/nginx.conf
expect_rc 'cfg_suspect_path 命中 /usr/localcal → /usr/local' 0 cfg_suspect_path "$TMP/usr/localcal/nginx.conf"
has       '给出相似的已有路径' "$TMP/usr/local"

expect_rc '路径体检对可疑项返回 1' 1 cfg_path_audit
has       '体检表标注「疑似手误」' '疑似手误'

NGINX_CONF=$TMP/nginx/conf/nginx.conf
mkdir -p "$TMP/nginx/conf"
expect_rc '路径体检对正常配置返回 0' 0 cfg_path_audit

echo '== 5) 「文件」项填了目录时，报错要能指导修改 =='
LAST_OUT=$(cfg_validate file "$TMP/usr/local" 2>&1) || true
has '包含「已存在的目录」提示' '已存在的目录'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
