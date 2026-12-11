#!/usr/bin/env bash
# ===========================================================================
# 离线回归：Nginx ./configure / make 失败时必须回显真实报错
# ---------------------------------------------------------------------------
# 线上实跑（2026-11-10，Debian 13 arm64）只打印：
#   [FAIL] Nginx ./configure 失败，详见 /var/log/oneghost/... 末尾
# 用户拿不到任何可操作信息（缺哪个库、编译器是否可用都看不到）。
# 这里锁死：失败时终端必须出现日志末尾的真实输出与常见原因提示。
# 用法：bash tests/test-nginx-configure-fail-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/nginx.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
has()  { case $3 in *"$2"*) ok "$1" ;; *) bad "$1（未出现：$2）" ;; esac; }
hasnt(){ case $3 in *"$2"*) bad "$1（不应出现：$2）" ;; *) ok "$1" ;; esac; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-ngx-cfg.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# 真实流程会先装 make；测试机（如 debian:slim）可能没有，用桩保证可复现
STUB_BIN=$TMP/stub-bin
mkdir -p "$STUB_BIN"
printf '%s\n' '#!/bin/sh' 'echo "cc: fatal error: no input files" >&2' 'exit 1' > "$STUB_BIN/make"
chmod +x "$STUB_BIN/make"
PATH="$STUB_BIN:$PATH"

DRY_RUN=0
OG_TICKER_ON=0
OG_QUIET=0
OG_LOG=$TMP/oneghost.log
NGINX_PREFIX=$TMP/nginx
NGINX_BIN=$NGINX_PREFIX/sbin/nginx
NGINX_CONF=$TMP/etc/nginx.conf
NGINX_LOG_DIR=$TMP/log/nginx
NGINX_VHOST_DIR=$TMP/etc/conf.d
NGINX_SNIPPET_DIR=$TMP/etc/snippets
ACME_WEBROOT=$TMP/www/_acme
SRC_CACHE_DIR=$TMP/src
RUN_USER=www
RUN_GROUP=www
NGINX_MAKE_JOBS=1
NGINX_EXTRA_CONFIGURE_OPTS=''
NGINX_SHA256=''
mkdir -p "$SRC_CACHE_DIR"

nginx_create_user() { :; }
mirror_download() { :; }

make_tarball() {
    local mode=$1 tarroot=$TMP/tar dir=$TMP/tar/nginx-1.28.3
    rm -rf "$tarroot"
    mkdir -p "$dir"
    if [[ $mode == configure ]]; then
        cat > "$dir/configure" <<'EOS'
#!/bin/sh
mkdir -p objs
{
    printf '%s\n' 'checking for PCRE2 library'
    printf '%s\n' 'ld: cannot find -lpcre2-8'
} > objs/autoconf.err
echo "checking for C compiler ... not found"
echo "./configure: error: C compiler cc is not found" >&2
exit 1
EOS
    else
        printf '%s\n' '#!/bin/sh' 'echo "configure ok"' 'exit 0' > "$dir/configure"
        printf '%s\n' 'all:' '	@echo "cc: fatal error: no input files" >&2' '	@exit 1' \
            > "$dir/Makefile"
    fi
    chmod +x "$dir/configure"
    tar czf "$SRC_CACHE_DIR/nginx-1.28.3.tar.gz" -C "$tarroot" nginx-1.28.3
}

echo '== 1) configure 失败：回显真实报错 + 常见原因 =='
make_tarball configure
: >"$OG_LOG"
out=$( (nginx_compile 1.28.3) 2>&1 ); rc=$?
(( rc != 0 )) && ok '中止（非 0 退出）' || bad "应中止，实际退出码 $rc"
has '标明 configure 失败' 'Nginx ./configure 失败（退出码 1）' "$out"
has '回显真实报错' 'C compiler cc is not found' "$out"
has '带「真实输出」标题' '真实输出（末尾' "$out"
has '给出开发库建议' 'zlib1g-dev' "$out"
has '给出 noexec 提示' 'noexec' "$out"
hasnt '不再只说「详见日志」' '详见' "$out"
has '回显 autoconf.err 里的链接报错' 'ld: cannot find -lpcre2-8' "$out"
has '标明探测报错来源' 'objs/autoconf.err' "$out"
has '完整输出仍写入日志' 'C compiler cc is not found' "$(cat "$OG_LOG" 2>/dev/null)"

echo '== 2) make 失败：同样回显真实报错 =='
make_tarball make
: >"$OG_LOG"
out=$( (nginx_compile 1.28.3) 2>&1 ); rc=$?
(( rc != 0 )) && ok '中止（非 0 退出）' || bad "应中止，实际退出码 $rc"
has '标明编译失败' 'Nginx 编译失败（退出码' "$out"
has '回显 make 真实报错' 'no input files' "$out"
has '仍给出常见原因' 'build-essential' "$out"

echo '== 2b) make install 独立成段：编译成功、安装失败时精确报错 =='
make_tarball make
# 让 make 只在 install 目标失败：验证 make 与 make install 是两段独立心跳
printf '%s\n' '#!/bin/sh' \
    'for a in "$@"; do' \
    '  if [ "$a" = install ]; then echo "install failed" >&2; exit 1; fi' \
    'done' \
    'echo "build ok"' \
    'exit 0' > "$STUB_BIN/make"
chmod +x "$STUB_BIN/make"
: >"$OG_LOG"
out=$( (nginx_compile 1.28.3) 2>&1 ); rc=$?
(( rc != 0 )) && ok '安装失败时中止' || bad "安装失败应中止，实际退出码 $rc"
has '标明安装失败（不是编译失败）' 'Nginx 安装失败' "$out"
has '回显 make install 真实报错' 'install failed' "$out"
case $(declare -f nginx_compile) in
    *nginx_run_install*) ok '编译与复制安装分开执行' ;;
    *) bad 'nginx_compile 未调用独立的安装步骤' ;;
esac

echo '== 3) configure 丢失可执行位：用 sh 显式执行仍可运行 =='
mkdir -p "$TMP/noexec/nginx-1.28.3"
printf '%s\n' '#!/bin/sh' 'exit 0' > "$TMP/noexec/nginx-1.28.3/configure"
chmod 0644 "$TMP/noexec/nginx-1.28.3/configure"
if nginx_run_configure "$TMP/noexec/nginx-1.28.3" --prefix=/nonexistent >/dev/null 2>&1; then
    ok '无执行位也能运行（不报 Permission denied）'
else
    bad '无执行位的 configure 执行失败'
fi

echo '== 4) 编译链接探测：头文件在但链接不到时必须判为不可用 =='
STUB_CC=$TMP/ccbin
mkdir -p "$STUB_CC"
cat > "$STUB_CC/cc" <<'EOS'
#!/bin/sh
case " $* " in *' -lws_no_such_lib '*) echo 'ld: cannot find -lws_no_such_lib' >&2; exit 1 ;; esac
exit 0
EOS
chmod +x "$STUB_CC/cc"
OLD_PATH=$PATH
CC=cc PATH="$STUB_CC:$PATH" dep_cc_probe 'int main(void){return 0;}' '-lws_no_such_lib'; rc=$?
(( rc == 1 )) && ok '链接失败的库判为不可用' || bad "应返回 1，实为 $rc"
has '保留编译器真实报错' 'cannot find -lws_no_such_lib' "${DEP_CC_PROBE_ERR:-}"
CC=cc PATH="$STUB_CC:$PATH" dep_cc_probe 'int main(void){return 0;}'; rc=$?
(( rc == 0 )) && ok '可编译的程序判为可用' || bad "应返回 0，实为 $rc"
mkdir -p "$TMP/nocc"
hash -r   # 清掉 command -v 的命令缓存，否则仍会命中之前的 cc
CC=cc PATH="$TMP/nocc" dep_cc_probe 'int main(void){return 0;}'; rc=$?
(( rc == 2 )) && ok '无编译器时返回 2（调用方退回看头文件）' || bad "应返回 2，实为 $rc"
PATH=$OLD_PATH
hash -r

echo '== 5) 出厂主配置备份失败时必须拒绝覆盖 =='
STOCK=$TMP/stock
mkdir -p "$STOCK/etc" "$STOCK/prefix/conf" "$STOCK/etc/conf.d" "$STOCK/etc/snippets" \
         "$STOCK/log" "$STOCK/www"
NGINX_CONF=$STOCK/etc/nginx.conf
printf 'worker_processes 1;\n' > "$NGINX_CONF"
cp "$NGINX_CONF" "$NGINX_CONF.default"
: > "$STOCK/etc/mime.types"
NGINX_PREFIX=$STOCK/prefix
NGINX_VHOST_DIR=$STOCK/etc/conf.d
NGINX_SNIPPET_DIR=$STOCK/etc/snippets
NGINX_LOG_DIR=$STOCK/log
ACME_WEBROOT=$STOCK/www/_acme
nginx_stage_support_files() { :; }
# ACME_WEBROOT 的白名单校验在临时目录下必然失败（$STOCK 不在 /data/wwwroot 等
# 真实站点根下）。本用例只验证「备份失败必须拒绝覆盖」，所以把该守卫打桩放行，
# 避免因为更早的 die 而测不到本意。ACME 白名单本身由
# tests/test-merge-blockers-offline.sh 第 3 节单独锁定。
ws_guard_acme_webroot() { return 0; }
backup_path() { return 1; }
# 临时目录固定写 /var/lib/nginx；离线测试必须改到临时目录，否则会写到宿主机。
NGINX_TMP_DIR=$STOCK/tmp
out=$( (nginx_configure) 2>&1 ); rc=$?
(( rc != 0 )) && ok '备份失败时中止' || bad '备份失败仍继续覆盖'
has '点名备份失败' '备份失败，拒绝覆盖' "$out"
cmp -s "$NGINX_CONF" "$NGINX_CONF.default" \
    && ok '原主配置未被覆盖' || bad '原主配置被覆盖了'
[[ -d $NGINX_TMP_DIR/fastcgi ]] && ok '临时目录已预创建' || bad '临时目录未预创建'
[[ $(stat -c %a "$NGINX_TMP_DIR/fastcgi" 2>/dev/null || printf '') == 700 ]] \
    && ok '临时目录权限 0700' || bad '临时目录权限不是 0700'
# 兼容旧 drop-in：ReadWritePaths 可能还指向安装前缀下的 *_temp，路径不存在会
# 让 systemd 启动时报 226/NAMESPACE；安装时必须把这些旧目录一起建出来。
[[ -d $NGINX_PREFIX/client_body_temp ]] && ok '兼容旧布局的前缀临时目录已创建' \
    || bad '未创建前缀下的兼容临时目录'
grep -qF 'Failed to set up mount namespacing' "$ROOT/lib/nginx.sh" \
    && ok '启动诊断覆盖 mount namespacing' || bad '启动诊断未覆盖 mount namespacing'
unset -f nginx_stage_support_files backup_path ws_guard_acme_webroot 2>/dev/null || true

echo '== 6) 临时目录建不出来：中止，不写出一份起不来的配置 =='
printf 'not a dir\n' >"$TMP/blocked"
NGINX_TMP_DIR=$TMP/blocked/nginx
out=$( (nginx_configure) 2>&1 ); rc=$?
(( rc != 0 )) && ok '目录不可创建时中止' || bad "应中止，实际退出码 $rc"
has '点名临时目录准备失败' '临时目录准备失败' "$out"
cmp -s "$NGINX_CONF" "$NGINX_CONF.default" \
    && ok '中止前未改写主配置' || bad '中止前已经改写了主配置'

echo '== 6b) 临时目录指向 /usr：直接拒绝（ProtectSystem=full 下只读） =='
NGINX_TMP_DIR=/usr/local/nginx/tmp
out=$( (nginx_configure) 2>&1 ); rc=$?
(( rc != 0 )) && ok '拒绝 /usr 下的临时目录' || bad "应拒绝，实际退出码 $rc"
has '点名只读系统目录' '只读系统目录' "$out"
cmp -s "$NGINX_CONF" "$NGINX_CONF.default" \
    && ok '拒绝时未改写主配置' || bad '拒绝时已经改写了主配置'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
