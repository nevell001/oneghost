#!/usr/bin/env bash
# ===========================================================================
# tests/test-security-hardening-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：P2 安全加固
#   1) 配置 source 前校验权限 / 属主；
#   2) 第三方仓库公钥指纹校验（含 override 开关）；
#   3) vhost 静态资源 location 不再屏蔽 server 级安全头；
#   4) fail2ban nginx jail 显式 logpath + 文件后端；
#   5) --php-pool no 时明确提示丢失 open_basedir；
#   6) 卸载路径守卫增加系统目录前缀拦截 + 托管白名单；
#   7) 日志 / 状态 / 备份目录与日志文件权限收紧；
#   8) install 互斥锁、HTTPS 站点 session.cookie_secure、FPM 日志不重复捕获；
#   9) overcommit 仅按需写入、PHP-FPM 池饱和检查。
#
# 全程不联网、不写系统目录；gpg 用函数桩替代。
# 用法：bash tests/test-security-hardening-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-sec.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }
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

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"

echo '== 1) 配置文件权限 / 属主校验 =='
CFG=$TMP/cfg
mkdir -p "$CFG"
printf 'X=1\n' >"$CFG/versions.conf"

run_guard() { # <file> [env...]
    local f=$1; shift
    env "$@" bash -c '
        . "$1/lib/common.sh"
        _ws_config_guard "$2" "测试配置"
        printf "loaded"
    ' _ "$ROOT" "$f" 2>&1
}

chmod 644 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -eq 0 && $out == *loaded* ]] && ok '644 正常加载' || bad "644 应放行（rc=$rc，$out）"

chmod 666 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -ne 0 ]] && ok '组/其他可写被拒绝' || bad "666 应拒绝（rc=$rc）"
has "$out" '拒绝加载' '拒绝提示明确'
has "$out" 'chmod go-w' '给出修复命令'
hasnt "$out" 'loaded' '被拒绝时没有继续 source'

out=$(run_guard "$CFG/versions.conf" OG_ALLOW_UNSAFE_CONFIG=1); rc=$?
[[ $rc -eq 0 ]] && ok 'OG_ALLOW_UNSAFE_CONFIG=1 可显式放行' || bad "override 应放行（rc=$rc，$out）"
has "$out" '已放行' 'override 有告警留痕'

chmod 664 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -ne 0 ]] && ok '组可写（664）同样拒绝' || bad "664 应拒绝（rc=$rc）"

# git 工作区里内容与 HEAD 一致时自动修正权限（全新 clone + umask 002 的常见情形）
if command -v git >/dev/null 2>&1; then
    GITCFG="$TMP/gitcfg"; mkdir -p "$GITCFG"
    printf 'Y=1\n' >"$GITCFG/versions.conf"
    ( cd "$GITCFG" && git init -q . && git add versions.conf \
        && git -c user.email=t@example.com -c user.name=t commit -qm init ) >/dev/null 2>&1
    chmod 664 "$GITCFG/versions.conf"
    out=$(run_guard "$GITCFG/versions.conf"); rc=$?
    [[ $rc -eq 0 && $out == *loaded* ]] && ok 'git 工作区权限过宽自动修正并加载' \
        || bad "content 未变应自动修正（rc=$rc，$out）"
    has "$out" '自动修正' '修正有留痕'
    eq_git=$(stat -L -c '%a' "$GITCFG/versions.conf" 2>/dev/null || stat -L -f '%Lp' "$GITCFG/versions.conf")
    [[ $eq_git == '644' || $eq_git == '664' ]] && { [[ $eq_git == '644' ]] && ok '修正后不再组可写' || bad "修正后仍是 $eq_git"; } \
        || ok '修正后权限为 go-w'
    # 内容被改过：不能自作主张改权限，仍拒绝
    chmod 664 "$GITCFG/versions.conf"
    printf 'Y=2\n' >"$GITCFG/versions.conf"
    out=$(run_guard "$GITCFG/versions.conf"); rc=$?
    [[ $rc -ne 0 ]] && ok '内容有改动时仍拒绝（不覆盖用户修改）' || bad "有改动时不该自动修正（rc=$rc）"
else
    ok '无 git，跳过自动修正用例'
fi

# 代码模块同样允许“git 内容未变 + 只是 umask 造成 664”自动修正；
# 子目录必须从仓库根做 diff，否则 pathspec 解析错会误放行本地改动。
if command -v git >/dev/null 2>&1 && (( EUID == 0 )); then
    GITCODE="$TMP/gitcode"; mkdir -p "$GITCODE/lib"
    printf 'M=1\n' >"$GITCODE/lib/module.sh"
    ( cd "$GITCODE" && git init -q . && git add lib/module.sh \
        && git -c user.email=t@example.com -c user.name=t commit -qm init ) >/dev/null 2>&1
    chmod 664 "$GITCODE/lib/module.sh"
    out=$( bash -c '. "$1/lib/common.sh"; _ws_source_guard "$2" "测试模块"; printf loaded' \
        _ "$ROOT" "$GITCODE/lib/module.sh" 2>&1 )
    [[ $out == *loaded* ]] && ok '代码模块权限过宽自动修正并加载' \
        || bad "代码模块应自动修正（$out）"
    has "$out" '自动修正' '代码模块修正有留痕'
    eq_code=$(stat -L -c '%a' "$GITCODE/lib/module.sh" 2>/dev/null || stat -L -f '%Lp' "$GITCODE/lib/module.sh")
    [[ $eq_code == '644' ]] && ok '代码模块修正后不再组可写' || bad "代码模块修正后仍是 $eq_code"
    printf '# local\n' >>"$GITCODE/lib/module.sh"; chmod 664 "$GITCODE/lib/module.sh"
    out=$( bash -c '. "$1/lib/common.sh"; _ws_source_guard "$2" "测试模块"; printf loaded' \
        _ "$ROOT" "$GITCODE/lib/module.sh" 2>&1 )
    [[ $out != *loaded* ]] && ok '代码模块内容有改动时仍拒绝' || bad '代码模块有改动时不该自动修正'
else
    ok '非 root 或无 git，跳过代码模块自动修正用例'
fi

chmod 600 "$CFG/versions.conf"
out=$(run_guard "$CFG/versions.conf"); rc=$?
[[ $rc -eq 0 ]] && ok '600 正常加载' || bad "600 应放行（rc=$rc，$out）"

echo '== 2) 第三方公钥指纹校验 =='
# gpg 未安装也要能测：用函数桩提供 show-keys 输出
cat >"$TMP/fake-fpr" <<'EOF'
pub:u:255:22:ABCDEF0123456789:1::::
fpr:::::::::177F4010FE56CA3336300305F1656F24C74CD1D8:
EOF
gpg() { cat "$TMP/fake-fpr"; }
export -f gpg 2>/dev/null || true

keyf=$TMP/key.asc
printf 'dummy\n' >"$keyf"
out=$(ALLOW_UNVERIFIED_REPO_KEYS=no verify_key_fingerprint "$keyf" '177F4010FE56CA3336300305F1656F24C74CD1D8' '测试公钥' 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok '指纹一致通过' || bad "一致应通过（rc=$rc，$out）"
has "$out" '指纹校验通过' '通过时有留痕'

out=$(ALLOW_UNVERIFIED_REPO_KEYS=no verify_key_fingerprint "$keyf" '0000000000000000000000000000000000000000' '测试公钥' 2>&1); rc=$?
[[ $rc -ne 0 ]] && ok '指纹不符默认拒绝' || bad "不符应拒绝（rc=$rc）"
has "$out" '指纹不符' '错误信息说明原因'
has "$out" 'ALLOW_UNVERIFIED_REPO_KEYS=yes' '给出 override 方式'

out=$(ALLOW_UNVERIFIED_REPO_KEYS=yes verify_key_fingerprint "$keyf" '0000000000000000000000000000000000000000' '测试公钥' 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok 'override 可放行' || bad "override 应放行（rc=$rc）"
has "$out" '已放行' 'override 有告警'

out=$(ALLOW_UNVERIFIED_REPO_KEYS=no verify_key_fingerprint "$keyf" '' '测试公钥' 2>&1); rc=$?
[[ $rc -ne 0 ]] && ok '期望值为空时默认拒绝' || bad "空期望应拒绝（rc=$rc）"
has "$out" '未配置' '空期望说明需要配置指纹'

out=$(ALLOW_UNVERIFIED_REPO_KEYS=yes verify_key_fingerprint "$keyf" '' '测试公钥' 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok '显式 override 时允许空期望' || bad "override 时不应拒绝（rc=$rc）"
unset -f gpg

echo '== 3) 静态资源 location 安全头 =='
https_tpl=$ROOT/templates/vhost-https.tpl
http_tpl=$ROOT/templates/vhost-http.tpl
# 通用静态 location（文件名无哈希）不能 add_header：子级 location 里的 add_header
# 会切断 server 级安全头（nosniff / X-Frame-Options / HSTS）的继承。
static_block() { # <模板文件>：通用静态 location 段落，去掉注释行
    awk '/^    location ~\* \\.\(\?:css\|js/{f=1} f{print} f&&/^    }$/{exit}' "$1" \
        | grep -v '^[[:space:]]*#'
}
hasnt "$(static_block "$https_tpl")" 'add_header' 'https 通用静态 location 不覆盖 add_header'
hasnt "$(static_block "$http_tpl")" 'add_header' 'http 通用静态 location 不覆盖 add_header'
has "$(cat "$https_tpl")" 'expires 30d;' '仍保留 30 天缓存'
hasnt "$(static_block "$https_tpl")" 'immutable' '通用静态不标 immutable'
hasnt "$(static_block "$http_tpl")" 'immutable' 'http 通用静态同样不标 immutable'
# 带内容哈希的构建产物可以长缓存：只允许出现在 /assets 这类哈希路径上。
has "$(cat "$https_tpl")" 'expires 1y;' '哈希资源目录有 1 年缓存'
grep -qE 'location ~\* \^/\(\?:assets\|static' "$https_tpl" \
    && ok '哈希缓存仅限构建产物目录' || bad '哈希缓存未限制路径'

echo '== 4) fail2ban nginx jail =='
JAIL=$TMP/jail.conf
export NGINX_LOG_DIR=/srv/www/logs
# shellcheck disable=SC1091
. "$ROOT/lib/fail2ban.sh"
FAIL2BAN_JAILS='sshd nginx-http-auth nginx-limit-req'
fail2ban_active_jails() { printf '%s\n' sshd nginx-http-auth nginx-limit-req; }
fail2ban_render_jail "$JAIL"
jailtext=$(cat "$JAIL")
has "$jailtext" 'logpath = /srv/www/logs/*error.log' 'nginx jail 使用显式 logpath'
eq "$(grep -c '^backend = polling$' "$JAIL")" '2' '两个 nginx jail 都指定文件后端'
has "$jailtext" '表单登录' '文件里说明 http-auth 不覆盖表单登录'
has "$jailtext" '[sshd]' 'sshd jail 仍启用'
hasnt "$jailtext" '/var/log/nginx' '不再依赖发行版默认路径'

echo '== 5) --php-pool no 隔离告警 =='
out=$(DRY_RUN=0 bash -c '
    . "$1/lib/common.sh"
    . "$1/lib/vhost.sh"
    STATE_DIR=$2/state; mkdir -p "$STATE_DIR/state"
    NGINX_CONF=$2/nginx/nginx.conf
    NGINX_SNIPPET_DIR=$2/nginx/snippets; mkdir -p "$NGINX_SNIPPET_DIR"
    OG_TPL_DIR=$1/templates
    OG_LOG=$2/vhost.log; : >"$OG_LOG"
    log_info()  { printf "info:%s\n"  "$*" >>"$OG_LOG"; }
    log_warn()  { printf "warn:%s\n"  "$*" >>"$OG_LOG"; }
    log_error() { printf "error:%s\n" "$*" >>"$OG_LOG"; }
    log_debug() { :; }
    php_fpm_present() { return 0; }
    command() {
        if [[ $1 == -v && $2 == php-fpm* ]]; then return 1; fi
        builtin command "$@"
    }
    vhost_php_setup no-pool.example.com "$2/www" 8.4 no >/dev/null 2>&1
    cat "$OG_LOG"
' _ "$ROOT" "$TMP" 2>&1)
has "$out" '复用发行版默认 pool' '保留原有提示'
has "$out" 'open_basedir' '明确说明丢失 open_basedir'
has "$out" '进程级隔离' '明确说明丢失隔离'
has "$out" '--php-pool yes' '给出生产建议'

echo '== 6) 卸载路径前缀守卫 =='
# shellcheck disable=SC1091
. "$ROOT/lib/uninstall.sh"
NGINX_BIN=/usr/sbin/nginx
ACME_HOME=/root/.acme.sh
guard_ok() { if un_path_guard "$1" "${3:-dir}" >/dev/null 2>&1; then ok "$2"; else bad "$2（$UN_GUARD_MSG）"; fi; }
guard_no() { if un_path_guard "$1" "${3:-dir}" >/dev/null 2>&1; then bad "$2"; else ok "$2"; fi; }

guard_no /etc/nginx '精确系统目录仍拒绝'
guard_no /etc/nginx/../ '含 .. 拒绝'
guard_no /etc/ssh '系统目录下非托管子树拒绝'
guard_no /etc/foo '二级未知配置目录拒绝' dir
guard_no /root dir '根用户目录本身拒绝'
guard_no /root/other '非 acme 的 root 子目录拒绝'
guard_no /usr/sbin '系统二进制目录本身拒绝'
guard_no /usr/sbin/sshd '非托管系统二进制拒绝' file
guard_ok /etc/nginx/sites-enabled 'nginx 托管子树放行'
guard_ok /etc/php/8.4/fpm/pool.d 'PHP 托管子树放行'
guard_ok /root/.acme.sh 'acme.sh 目录放行'
guard_ok /usr/sbin/nginx '脚本编译的 nginx 二进制放行' file
guard_ok /usr/local/node/24.11.0 '运行时托管目录放行'
guard_no /etc/cron.d/evil/.. '路径穿越仍拒绝' file

echo '== 7) 日志 / 状态 / 备份权限 =='
out=$(LOG_DIR=$TMP/run/log BACKUP_ROOT=$TMP/run/backup STATE_DIR=$TMP/run/state \
      SRC_CACHE_DIR=$TMP/run/src OG_ROOT=$TMP/run/ws OG_TIMESTAMP=test DRY_RUN=0 \
      bash -c '
        . "$1/lib/common.sh"
        LOG_DIR=$2/run/log BACKUP_ROOT=$2/run/backup
        STATE_DIR=$2/run/state SRC_CACHE_DIR=$2/run/src
        OG_ROOT=$2/run/ws OG_TIMESTAMP=test
        log_info() { :; }; log_warn() { printf "warn:%s\n" "$*" >&2; }
        ws_prepare_runtime_dirs
        stat -c "%a %n" "$LOG_DIR" "$STATE_DIR" "$BACKUP_ROOT" "$OG_BACKUP_DIR" "$OG_LOG"
' _ "$ROOT" "$TMP" 2>&1)
# 权限按「内容是否敏感」区分，不再一刀切：
#   日志 / 状态 → 常规权限（不含凭据；--set 的敏感键已脱敏），运维与日志
#                 转发代理能直接读，不必 sudo
#   备份        → 700（会打包 dump、证书私钥、配置原文）
# 早期把所有目录都收紧到 750/640：日志内容并不敏感，代价却是用户看不到
# 失败原因——真正会泄露的是 --set 明文密码，已改为脱敏输出。
has "$out" '755 ' '日志 / 状态目录常规权限'
eq "$(grep -c '^755 ' <<<"$out")" '2' '日志与状态目录各一条 755'
has "$out" '700 ' '备份根目录与本次目录 700'
eq "$(grep -c '^700 ' <<<"$out")" '2' '备份根与 run 目录各一条 700'
has "$out" '644 ' '日志文件 644'
eq "$(grep -c '^750 ' <<<"$out")" '0' '不再创建 750 目录'
eq "$(grep -c '^640 ' <<<"$out")" '0' '不再创建 640 日志'

echo '== 8) install 互斥锁 =='
# 直接测 flock 语义：同一进程内两次打开不会被自己拦住，用子进程模拟真正的并发
ws_acquire_lock hardening_lock FD1 && ok '首次获取锁成功' || bad '首次获取锁失败'
# 锁路径跟着实现走：/run/lock 不可写（非 root）时会退到 TMPDIR。
# 写死 /run/lock 的测试在普通用户下必然失败，且掩盖「锁到底建没建」这件事。
lock_file=/run/lock/oneghost-hardening_lock.lock
[[ -w /run/lock ]] || lock_file=${TMPDIR:-/tmp}/oneghost-hardening_lock.lock
[[ -f $lock_file ]] && ok '锁文件已创建' || bad '锁文件未创建'
eq "$(cat "$lock_file" 2>/dev/null | wc -l | tr -d ' ')" '1' '锁文件只保留一行 PID'
sub_rc=0
bash -c ". '$ROOT/lib/common.sh'; log_info(){ :; }; log_warn(){ :; }; log_error(){ :; }
        ws_acquire_lock hardening_lock FD9" >/dev/null 2>&1 || sub_rc=$?
eq "$sub_rc" '1' '并发进程被拒绝（退出码 1）'
# 提示里应能定位到占锁进程
out=$(bash -c ". '$ROOT/lib/common.sh'
        log_info(){ :; }; log_warn(){ :; }
        log_error(){ printf '%s\n' \"\$*\"; }
        ws_acquire_lock hardening_lock FD9" 2>&1)
case $out in *"PID $$"*) ok '提示里带占锁进程 PID' ;; *) bad "提示里缺少 PID（${out:-空}）" ;; esac
case $out in *"锁文件"*) ok '提示里给出锁文件路径' ;; *) bad '提示里缺少锁文件路径' ;; esac
ws_release_lock "$FD1"
ws_acquire_lock hardening_lock FD2 && ok '释放后可再次获取' || bad '释放后无法获取'
ws_release_lock "$FD2"
out=$(bash -c ". '$ROOT/lib/common.sh';
        ws_acquire_lock hardening_release FD9 >/dev/null 2>&1;
        ws_release_lock \"\$FD9\";
        printf 'STDERR-ALIVE' >&2" 2>&1)
case $out in *STDERR-ALIVE*) ok '释放锁后 stderr 仍然打开' ;; *) bad '释放锁把 stderr 重定向到了 /dev/null' ;; esac

echo '== 9) HTTPS 站点识别 =='
# shellcheck disable=SC1091
. "$ROOT/lib/vhost.sh"
NGINX_VHOST_DIR=$TMP/nginx/conf.d
mkdir -p "$NGINX_VHOST_DIR"
mkvhost() {
    local fd=$1 body=$2
    printf 'server {\n%s\n}\n' "$body" >"$NGINX_VHOST_DIR/$fd.conf"
}
check_https() { if vhost_site_https_enabled "$1"; then printf 'yes'; else printf 'no'; fi; }

mkvhost t-443   '    listen 80;
    listen 443 ssl;'
eq "$(check_https t-443)" 'yes' '识别 listen 443 ssl'
mkvhost t-ipv6  '    listen [::]:443 ssl;'
eq "$(check_https t-ipv6)" 'yes' '识别 IPv6 的 [::]:443'
mkvhost t-bare  '    listen 443;'
eq "$(check_https t-bare)" 'yes' '识别不带参数的 443'
mkvhost t-addr  '    listen 127.0.0.1:443 ssl;'
eq "$(check_https t-addr)" 'yes' '识别指定地址的 443'
mkvhost t-8080  '    listen 8080 ssl;'
eq "$(check_https t-8080)" 'no' '8080 不算 HTTPS'
mkvhost t-8443  '    listen 8443 ssl;'
eq "$(check_https t-8443)" 'no' '8443 不算 443'
mkvhost t-4430  '    listen 4430 ssl;'
eq "$(check_https t-4430)" 'no' '4430 不算 443'
eq "$(check_https t-missing)" 'no' '不存在的站点不算 HTTPS'

echo '== 10) 独立 FPM pool 注入 session.cookie_secure =='
render_pool() {
    local out=$1 secure_line=$2
    render_tpl "$OG_TPL_DIR/php-fpm-pool.conf.tpl" "$out" \
        "POOL_NAME=example.com" \
        "RUN_USER=www" "RUN_GROUP=www" \
        "PHP_SOCKET=/run/php/example.sock" \
        "WEB_ROOT=/data/wwwroot/example.com" \
        "PM_MAX_CHILDREN=4" \
        "PM_START_SERVERS=2" \
        "PM_MIN_SPARE_SERVERS=1" \
        "PM_MAX_SPARE_SERVERS=4" \
        "SESSION_SECURE_LINE=$secure_line" \
        "POOL_NAME_SHORT=example.com" \
        "PHP_SLOW_TIMEOUT=5"
}
render_pool "$TMP/pool-https.conf" 'php_admin_flag[session.cookie_secure] = on'
grep -qF 'php_admin_flag[session.cookie_secure] = on' "$TMP/pool-https.conf" \
    && ok 'HTTPS 站点写入 session.cookie_secure' || bad 'HTTPS 站点缺少 session.cookie_secure'
render_pool "$TMP/pool-http.conf" ''
grep -q 'session.cookie_secure' "$TMP/pool-http.conf" \
    && bad '纯 HTTP 站点不应写入 session.cookie_secure（会导致登录态失效）' \
    || ok '纯 HTTP 站点不写 session.cookie_secure'
grep -q '{{' "$TMP/pool-http.conf" \
    && bad 'pool 模板残留未替换占位符' || ok 'pool 模板占位符全部替换'

echo '== 11) FPM 日志不重复捕获 =='
pool_tpl=$(cat "$OG_TPL_DIR/php-fpm-pool.conf.tpl")
# 只看生效的配置行（去掉 ; 注释）：注释里说明「为什么关掉它」是允许的
pool_active=$(grep -v '^[[:space:]]*;' "$OG_TPL_DIR/php-fpm-pool.conf.tpl")
case $pool_active in
    *catch_workers_output*) bad '仍启用 catch_workers_output（与独立 error_log 重复，日志分裂）' ;;
    *) ok '未启用 catch_workers_output' ;;
esac
case $pool_tpl in
    *'php_admin_value[error_log]'*) ok '保留每站点独立 error_log' ;;
    *) bad '缺少每站点独立 error_log' ;;
esac

echo '== 12) overcommit 只在需要 Redis 时写入 =='
# shellcheck disable=SC1091
. "$ROOT/lib/sysbaseline.sh"
declare -A OPT=()
redis_present() { return 1; }
wants_overcommit() { _sysbase_wants_overcommit && printf 'yes' || printf 'no'; }
SYSCTL_OVERCOMMIT_FOR_REDIS=auto
OG_PLAN_COMPS="nginx php mariadb"
eq "$(wants_overcommit)" 'no' '无 Redis 时不写 overcommit'
OG_PLAN_COMPS="nginx php redis"
eq "$(wants_overcommit)" 'yes' '计划含 Redis 时写入'
OG_PLAN_COMPS="nginx php"
redis_present() { return 0; }
eq "$(wants_overcommit)" 'yes' '本机已装 Redis 时写入'
SYSCTL_OVERCOMMIT_FOR_REDIS=yes; redis_present() { return 1; }
eq "$(wants_overcommit)" 'yes' '显式 yes 时无条件写入'
SYSCTL_OVERCOMMIT_FOR_REDIS=no; redis_present() { return 0; }
eq "$(wants_overcommit)" 'no' '显式 no 时永不写入'
SYSCTL_OVERCOMMIT_FOR_REDIS=auto; OG_PLAN_COMPS=""
grep -q 'net.core.somaxconn = 65535' < <(_sysbase_sysctl_content) \
    && ok '其它基线项不受影响' || bad '其它基线项丢失'

echo '== 13) PHP-FPM 池饱和检查 =='
# shellcheck disable=SC1091
. "$ROOT/lib/health.sh"
POOL_DIR=$TMP/pool.d
mkdir -p "$POOL_DIR"
printf '[example.com]\npm.max_children = 10\n' >"$POOL_DIR/example.conf"
_health_fpm_pool_dirs() { printf '%s\n' "$POOL_DIR"; }
eq "$(_health_fpm_pools | tr '\t' ' ')" 'example.com 10' '解析 pool 名与 pm.max_children'
HEALTH_FPM_CNT=0
_health_fpm_workers() { printf '%s' "$HEALTH_FPM_CNT"; }
HEALTH_FPM_POOL_WARN_PCT=90
for case_kv in "3:ok" "9:warn" "10:crit"; do
    HEALTH_FPM_CNT=${case_kv%%:*}
    health_reset
    health_check_fpm_pools
    eq "${HEALTH_STATUS[0]:-}" "${case_kv##*:}" "worker ${case_kv%%:*}/10 → ${case_kv##*:}"
done
HEALTH_FPM_CNT=10
health_reset
health_check_fpm_pools
case ${HEALTH_DETAILS[0]:-} in
    *502*|*504*) ok '用满时说明表现（502/504）' ;;
    *) bad '用满时缺少影响说明' ;;
esac
health_reset
_health_fpm_workers() { return 1; }
health_check_fpm_pools
eq "${HEALTH_STATUS[0]:-}" 'skip' '读不到进程数时记 skip'

echo '== 14) 接线：HTTPS 流程会刷新 pool =='
if grep -q 'vhost_refresh_site_pool' "$ROOT/lib/https.sh"; then
    ok 'https.sh 调用 vhost_refresh_site_pool'
else
    bad 'https.sh 未在启用 HTTPS 后刷新 pool'
fi
if grep -q 'ws_acquire_lock install' "$ROOT/oneghost"; then
    ok 'do_install 获取安装锁'
else
    bad 'do_install 未获取安装锁'
fi
if sed -n '/# 所有写系统配置的动作共用 install 的锁文件/,/^esac/p' "$ROOT/oneghost" \
        | grep -q 'db-passwd|db-upgrade|db-downgrade|vhost|https|renew'; then
    ok '写操作共用安装互斥锁'
else
    bad '写操作未接入全局互斥锁'
fi
grep -q 'upgrade)' "$ROOT/oneghost" && grep -q 'ws_acquire_lock install OG_MUTATION_LOCK_FD' "$ROOT/oneghost" \
    && ok 'upgrade 接入安装锁' || bad 'upgrade 未接入安装锁'
grep -q 'ws_acquire_lock install' "$ROOT/lib/uninstall.sh" \
    && ok 'uninstall 接入安装锁' || bad 'uninstall 未接入安装锁'
grep -q 'ws_acquire_lock install' "$ROOT/lib/backup.sh" \
    && ok 'restore 接入安装锁' || bad 'restore 未接入安装锁'
grep -q 'ws_acquire_lock install' "$ROOT/lib/selfupdate.sh" \
    && ok 'self-update 接入安装锁' || bad 'self-update 未接入安装锁'
grep -q 'OG_REFRESH_LOCK_HELD=1' "$ROOT/lib/selfupdate.sh" \
    && ok 'refresh 子进程跳过二次加锁' || bad 'refresh 子进程会重复加锁'
grep -q 'rollback_since "$mark"' "$ROOT/lib/selfupdate.sh" \
    && ok 'refresh 失败会回滚本次托管配置' || bad 'refresh 失败无回滚'
grep -q 'refresh_vhosts' "$ROOT/oneghost" \
    && ok 'refresh 支持 --vhosts' || bad 'refresh 缺少 --vhosts'
grep -q 'ws_refresh_managed_vhosts' "$ROOT/lib/selfupdate.sh" \
    && ok 'refresh 可重建托管 vhost' || bad '缺少托管 vhost 重建函数'

echo '== 15) OCSP resolver 可配置 / stapling 可关闭 =='
SSL_OUT=$TMP/ssl-params.conf
render_tpl "$ROOT/templates/ssl-params.conf" "$SSL_OUT" \
    'SSL_STAPLING=on' 'SSL_OCSP_RESOLVER=10.0.0.53 10.0.0.54' 'HSTS_LINE=# HSTS off'
SSL_CFG=$(cat "$SSL_OUT")
has "$SSL_CFG" 'ssl_stapling on;' '默认开启 stapling'
has "$SSL_CFG" 'resolver 10.0.0.53 10.0.0.54 valid=300s;' 'resolver 来自配置'
render_tpl "$ROOT/templates/ssl-params.conf" "$SSL_OUT" \
    'SSL_STAPLING=off' 'SSL_OCSP_RESOLVER=1.1.1.1 8.8.8.8' 'HSTS_LINE=# HSTS off'
SSL_CFG=$(cat "$SSL_OUT")
has "$SSL_CFG" 'ssl_stapling off;' '可显式关闭 stapling'

echo
printf 'security-hardening: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
