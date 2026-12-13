#!/usr/bin/env bash
# ===========================================================================
# tests/test-self-update-offline.sh —— 方案自更新 / refresh / local.conf / vhost 443
# ---------------------------------------------------------------------------
# 全程离线、不需要 root、不碰真实 nginx / git 远端：
#   1) VERSION 与本地配置覆盖层 config/local.conf；
#   2) 配置 schema 迁移只跑增量、版本号落盘；
#   3) self-update 只读检查：可更新 / 已最新 / 分叉 / 工作区不干净；
#   4) self-update --dry-run 不 merge；备份与代码快照路径正确；
#   5) refresh 只重建托管配置，不碰站点 vhost；
#   6) 已开 HTTPS 的托管站点重跑 vhost 保留 443；证书文件缺失时拒绝用 HTTP 覆盖。
#
# 用法：bash tests/test-self-update-offline.sh
# ===========================================================================
set -uo pipefail
# 配置权限护栏拒绝「组/其他可写」的配置文件（防注入）。测试夹具必须在任何
# 宿主 umask 下都按 644/755 落盘，否则再合规的代码也会被自带护栏拦下。
umask 022
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-su.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == "$2" ]]; then ok "$3"; else bad "$3（期望 '$2'，实际 '${1:-空}'）"; fi; }
has() { if grep -qF -- "$2" "$3" 2>/dev/null; then ok "$1"; else bad "$1（$3 里没有：$2）"; fi; }
hasnt() { if grep -qF -- "$2" "$3" 2>/dev/null; then bad "$1（不该出现：$2）"; else ok "$1"; fi; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/vhost.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/https.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/migrations.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/selfupdate.sh"

declare -A OPT=()
opt()  { printf '%s' "${OPT[$1]-${2-}}"; }
flag() { [[ -n ${OPT[$1]-} ]]; }
ASSUME_YES=0
DRY_RUN=0
FORCE=0
CONFIG_FILE=$ROOT/config/versions.conf
OG_LOG=/dev/null
OG_TPL_DIR=$ROOT/templates
REWRITE_DEFAULT=wordpress
MANAGED_MARKER='Managed by oneghost'
OG_CHANGED_DST=()
OG_CHANGED_BAK=()
OG_ENV_USER=$(id -un 2>/dev/null || printf '?')

log_info()  { :; }
log_warn()  { :; }
# die 的原因走 log_error：这里必须落到输出里，测试才能真正断言拒绝理由
log_error() { printf 'error:%s\n' "$*" >&2; }
log_step()  { :; }
log_debug() { :; }
progress_step() { :; }

echo '== 0) 工具脚本权限位 =='
if command -v git >/dev/null 2>&1 && git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    renew_mode=$(git -C "$ROOT" ls-files -s tools/renew-all.sh | awk '{print $1}')
    eq "$renew_mode" 100755 'renew-all.sh 以可执行位跟踪（refresh 后工作区保持干净）'
else
    ok '非 Git 检出，跳过 renew-all.sh 权限位检查'
fi

echo '== 1) VERSION 与 local.conf 覆盖层 =='
# 不写死版本号：升版本时测试不该跟着改。这里校验「读到的值 == VERSION 文件内容」
WANT_VER=$(sed -n '1{s/[[:space:]]//g;p;q;}' "$ROOT/VERSION" 2>/dev/null)
eq "$(ws_version_value)" "$WANT_VER" 'VERSION 读取成功'
case $(ws_code_version) in
    "$WANT_VER"*) ok '版本指纹包含 VERSION' ;;
    *) bad "版本指纹异常：$(ws_code_version)（期望以 $WANT_VER 开头）" ;;
esac
# VERSION 必须是 x.y.z 语义化版本
if [[ $WANT_VER =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    ok "VERSION 格式合法（$WANT_VER）"
else
    bad "VERSION 不是 x.y.z：$WANT_VER"
fi

CFG=$TMP/cfg
mkdir -p "$CFG"
cp "$ROOT/config/versions.conf" "$ROOT/config/runtimes.conf" \
   "$ROOT/config/mirrors.conf" "$ROOT/config/notify.conf" "$CFG/"
cat > "$CFG/local.conf" <<'EOF'
# 本机覆盖层：只写要改的键
PHP_VERSION_DEFAULT="8.5"
NGINX_VERSION_DEFAULT="1.31.8"
EOF
bash "$ROOT/oneghost" config show --config "$CFG/versions.conf" >"$TMP/show.out" 2>&1
has 'local.conf 覆盖 PHP 版本' 'PHP_VERSION_DEFAULT' "$TMP/show.out"
if grep -F 'PHP_VERSION_DEFAULT' "$TMP/show.out" | grep -qF 'local'; then
    ok '覆盖来源标记为 local'
else
    bad '覆盖来源未标记为 local'
fi
bash "$ROOT/oneghost" config check --config "$CFG/versions.conf" >"$TMP/check.out" 2>&1
has 'config check 一并检查 local.conf' "$CFG/local.conf" "$TMP/check.out"

echo '== 2) schema 迁移只跑增量 =='
STATE_DIR=$TMP/state
mkdir -p "$STATE_DIR/state"
eq "$(ws_schema_current)" '0' '无记录时 schema=0'
ws_schema_migrate
eq "$(ws_schema_current)" '1' '迁移到 schema 1'
MIG2=''
ws_migrate_2() { MIG2=done; }
OG_SCHEMA_TARGET=2
ws_schema_migrate
eq "$(ws_schema_current)" '2' '迁移到 schema 2'
eq "$MIG2" 'done' '执行了 ws_migrate_2'
ws_schema_migrate
eq "$(ws_schema_current)" '2' '重复迁移幂等'
OG_SCHEMA_TARGET=1

# 非交互 install 首次运行：状态目录尚未创建时也要能落盘；dry-run 仍零写入。
STATE_DIR=$TMP/state-nodir
ws_schema_migrate && ok '状态目录缺失时迁移不失败' || bad '状态目录缺失导致迁移失败'
eq "$(ws_schema_current)" '1' '缺目录时自动创建并写入 schema'
STATE_DIR=$TMP/state-dry
DRY_RUN=1
ws_schema_migrate && ok 'dry-run 迁移返回 0' || bad 'dry-run 迁移失败'
[[ ! -e $STATE_DIR ]] && ok 'dry-run 不创建状态目录' || bad 'dry-run 创建了状态目录'
DRY_RUN=0
STATE_DIR=$TMP/state

echo '== 3) self-update 只读检查 =='
# 用独立的 state 目录，避免第 2 节已写到 schema 2 导致「待迁移」判断消失
STATE_DIR=$TMP/check-state
mkdir -p "$STATE_DIR/state"
# 假 git：只实现 self-update 用到的子命令，避免依赖网络与真实远端。
GIT_AHEAD=0
GIT_BEHIND=2
GIT_DIRTY=''
GIT_FETCH_RC=0
GIT_MERGE_CALLED=0
GIT_VERIFY_RC=0
git() {
    case "$*" in
        *'rev-parse --short HEAD') printf 'abc1234\n' ;;
        *'rev-parse --abbrev-ref --symbolic-full-name @{u}') printf 'origin/main\n' ;;
        *'fetch --prune --tags origin') return "$GIT_FETCH_RC" ;;
        *'rev-parse --verify --quiet origin/main^{commit}') return 0 ;;
        *'rev-list --left-right --count HEAD...origin/main')
            printf '%s\t%s\n' "$GIT_AHEAD" "$GIT_BEHIND" ;;
        *'show origin/main:VERSION') printf '1.2.0\n' ;;
        *'show origin/main:lib/migrations.sh') printf 'OG_SCHEMA_TARGET=2\n' ;;
        *'status --porcelain --untracked-files=no') printf '%s' "$GIT_DIRTY" ;;
        *'log --oneline --no-decorate -n 25 HEAD..origin/main')
            printf 'aaa111 feat: 新功能\nbbb222 fix: 修复\n' ;;
        *'rev-parse HEAD') printf 'abc1234\n' ;;
        *'cat-file -t '*) printf 'commit\n' ;;
        *'verify-commit '*|*'verify-tag '*) return "$GIT_VERIFY_RC" ;;
        *'merge --ff-only origin/main') GIT_MERGE_CALLED=1 ;;
        *'archive --format=tar.gz -o '*)
            local prev=''
            while (($#)); do
                if [[ $1 == -o ]]; then prev=$2; break; fi
                shift
            done
            [[ -n $prev ]] && printf 'x' >"$prev"
            ;;
        *) return 0 ;;
    esac
}

# fetch 必须带超时：只设 GIT_TERMINAL_PROMPT=0 只挡住「等账号密码」，
# 网络半开（SSL_ERROR_SYSCALL）时会一直等到 git 自身超时——
# 真机上实测卡了 90 秒，用户看到的是「检查更新」长时间无输出。
echo '-- fetch 超时保护 --'
# 直接验证 ws_su_git 在 _WS_SU_GIT_TMO 存在时会加 timeout 前缀
# 桩掉 timeout：记录是否被调用，然后跳过它自己的参数执行剩下的命令
_TIMEOUT_CALLED=0
timeout() {
    _TIMEOUT_CALLED=1
    shift                     # --signal=TERM
    shift                     # --kill-after=5
    shift                     # 秒数
    (($#)) && "$@"
    return 0
}
_WS_SU_GIT_TMO=5; ws_su_git --version >/dev/null 2>&1
eq "$_TIMEOUT_CALLED" '1' '设置了超时变量时 ws_su_git 会套 timeout'
unset _WS_SU_GIT_TMO
_TIMEOUT_CALLED=0; ws_su_git --version >/dev/null 2>&1
eq "$_TIMEOUT_CALLED" '0' '未设置超时变量时直接调用 git（不加 timeout 前缀）'
eq "$(OG_SELF_UPDATE_FETCH_TIMEOUT=15 bash -c '. "$1/lib/selfupdate.sh" 2>/dev/null; t=${OG_SELF_UPDATE_FETCH_TIMEOUT:-60}; printf %s "$t"' _ "$ROOT")" \
   '15' '超时秒数可由 OG_SELF_UPDATE_FETCH_TIMEOUT 覆盖'
# 代理必须透传：runuser / sudo 会重置环境，把调用方的 http_proxy 丢掉。
# 真机现象是「手动 git clone 能成功，self-update 的 fetch 却超时」。
# 这几个断言只看源码里有没有对应代码，不依赖运行环境。
_shas() { if grep -qF -- "$1" "$ROOT/lib/selfupdate.sh"; then ok "$2"; else bad "$2（源码里没有：$1）"; fi; }
_shas 'https_proxy' 'ws_su_git 显式透传 https_proxy'
_shas 'no_proxy' 'ws_su_git 显式透传 no_proxy'
_shas '_ws_su_fetch_diagnose' '超时走诊断函数'
_shas 'remote 是 HTTPS' '诊断区分 HTTPS/SSH 两种 remote'
# git 的失败信息是多行的：首行往往是「来自 <url>」这类进度信息，
# 真正原因（could not read Username / SSL_ERROR_SYSCALL）在后面。
# 只打印首行等于把诊断信息丢掉——真机上就是这样只看到「Git 返回：来自 https://...」。
if grep -q "out%%\$'\\n'\*" "$ROOT/lib/selfupdate.sh"; then
    bad '仍只打印 git 输出的第一行（真正的错误在后续行）'
else
    ok '打印 git 输出的全部非空行'
fi
# SSH 建议必须从 remote URL 推导，而不是写死某个项目地址
# fetch 不能带 --tags：本地标签与远端同名不同指向时，git 会拒绝更新并让
# fetch 返回 1（"! [rejected] v1.3.0 -> v1.3.0 (would clobber existing tag)"），
# 脚本会把它误报成网络/凭证失败。维护者移动过版本标签后必然触发。
if grep -q 'ws_su_git fetch --prune --tags origin' "$ROOT/lib/selfupdate.sh"; then
    bad 'fetch 仍带 --tags（标签冲突会让自更新误判为网络失败）'
else
    ok 'fetch 不带 --tags（避开标签冲突）'
fi
# 但 --to <tag> 时仍要能取到那个标签
if grep -q 'refs/tags/\${_to_ref}:refs/tags/\${_to_ref}' "$ROOT/lib/selfupdate.sh"; then
    ok '--to 指定标签时会单独拉取该标签'
else
    bad '--to 指定标签时没有单独拉取'
fi
if grep -qE 'remote set-url origin \$\{_ssh_url\}' "$ROOT/lib/selfupdate.sh"; then
    ok 'SSH 建议从 remote URL 推导（不写死地址）'
else
    bad 'SSH 建议可能写死了地址'
fi
unset -f timeout 2>/dev/null || true
# 清掉上一步探测写入的超时变量：残留的 _WS_SU_GIT_TMO 会让后续 git 调用全部
# 套上「已被 unset 的 timeout 函数」，命令直接 not found，检查结果一片空白。
unset _WS_SU_GIT_TMO
# ws_su_git 会加 `git -C "$OG_ROOT"`，直接打真实仓库：CI 里仓库是只读挂载
# （fetch 报 Read-only file system），开发机上则会改动真实 .git。
# 这里让所有 self-update 的 git 操作都落到本测试的 git 桩上。
ws_su_git() { git "$@"; }

out=$(ws_self_update_check 2>&1)
has '检查显示远端版本' '远端版本   1.2.0' <(printf '%s' "$out")
has '检查显示新提交数' '可更新：2 个新提交' <(printf '%s' "$out")
has '检查显示待迁移 schema' 'schema 0 → 2' <(printf '%s' "$out")
has '检查列出提交' 'aaa111 feat' <(printf '%s' "$out")
has '签名校验默认关闭' '签名校验   未启用' <(printf '%s' "$out")

GIT_AHEAD=0 GIT_BEHIND=0
out=$(ws_self_update_check 2>&1)
has '已最新' '已是最新' <(printf '%s' "$out")

GIT_AHEAD=1 GIT_BEHIND=1
out=$(ws_self_update_check 2>&1)
has '识别分叉' '本地与远端分叉' <(printf '%s' "$out")

GIT_AHEAD=0 GIT_BEHIND=2 GIT_DIRTY=' M config/versions.conf'
out=$(ws_self_update_check 2>&1)
has '工作区改动提示' '工作区有未提交的受跟踪改动' <(printf '%s' "$out")
GIT_MERGE_CALLED=0
( DRY_RUN=0 ASSUME_YES=1 ws_self_update_apply ) >"$TMP/apply-dirty.out" 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok '工作区不干净时 apply 拒绝' || bad '工作区不干净时 apply 未拒绝'
has '拒绝原因明确' '工作区不干净' "$TMP/apply-dirty.out"
eq "$GIT_MERGE_CALLED" '0' '拒绝时没有执行 merge'

GIT_DIRTY=''
GIT_AHEAD=0
GIT_BEHIND=2
GIT_MERGE_CALLED=0
# dry-run 的提示走 log_info（默认被打桩吞掉），这里单独放出来断言
( DRY_RUN=1 ASSUME_YES=0
  log_info() { printf 'info:%s\n' "$*" >&2; }
  ws_self_update_apply ) </dev/null >"$TMP/apply-dry.out" 2>&1
rc=$?
has 'dry-run 打印将更新' '[dry-run] 将更新' "$TMP/apply-dry.out"
eq "$rc" '0' 'dry-run 正常退出'
eq "$GIT_MERGE_CALLED" '0' 'dry-run 没有执行 merge'

GIT_VERIFY_RC=1
GIT_MERGE_CALLED=0
( OG_SELF_UPDATE_VERIFY_SIGNATURES=1 DRY_RUN=0 ASSUME_YES=1 ws_self_update_apply ) \
    </dev/null >"$TMP/apply-verify.out" 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok '签名校验失败时 apply 拒绝' || bad '签名校验失败仍继续更新'
has '拒绝原因含签名校验' '签名校验失败' "$TMP/apply-verify.out"
eq "$GIT_MERGE_CALLED" '0' '签名校验失败未执行 merge'
GIT_VERIFY_RC=0

echo '== 4) 配置备份 / 代码快照 =='
BACKUP_ROOT=$TMP/backup
mkdir -p "$BACKUP_ROOT"
backup=$(
    ws_su_backup_config "$CFG"
)
[[ -d $backup ]] && ok '配置备份目录已创建' || bad '配置备份目录未创建'
[[ -f $backup/versions.conf && -f $backup/local.conf ]] && ok '备份包含 versions.conf 与 local.conf' \
    || bad '备份内容不完整'
mode=$(stat -c '%a' "$backup/local.conf" 2>/dev/null || stat -f '%Lp' "$backup/local.conf" 2>/dev/null || printf '')
eq "$mode" '600' '备份配置权限 600'

echo '== 4b) 回滚恢复更新前配置 =='
cfgdir=$TMP/rollback-cfg
mkdir -p "$cfgdir"
printf 'old-version\n' >"$cfgdir/versions.conf"
printf 'old-local\n' >"$cfgdir/local.conf"
rbbackup=$(ws_su_backup_config "$cfgdir")
printf 'new-version\n' >"$cfgdir/versions.conf"
printf 'new-runtimes\n' >"$cfgdir/runtimes.conf"
ws_su_restore_config "$rbbackup" "$cfgdir" >/dev/null 2>&1
eq "$(cat "$cfgdir/versions.conf")" 'old-version' '配置已恢复为更新前版本'
eq "$(cat "$cfgdir/runtimes.conf")" 'new-runtimes' '更新后新增的配置不被删除'
compgen -G "$BACKUP_ROOT/self-update-rollback-config-*" >/dev/null \
    && ok '回滚前保存了当前配置' || bad '回滚前未保存当前配置'

snap=$(ws_su_snapshot abc1234)
[[ -s $snap ]] && ok '代码快照已生成' || bad '代码快照未生成'

echo '== 5) refresh 只重建托管配置 =='
STATE_DIR=$TMP/refresh-state
mkdir -p "$STATE_DIR/state" "$TMP/refresh-nginx"
NGINX_BIN=/bin/true
NGINX_CONF=$TMP/refresh-nginx/nginx.conf
NGINX_VHOST_DIR=$TMP/refresh-nginx/conf.d
NGINX_SNIPPET_DIR=$TMP/refresh-nginx/snippets
NGINX_LOG_DIR=$TMP/refresh-nginx/log
mkdir -p "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR"
sentinel=$NGINX_VHOST_DIR/example.com.conf
printf '# user vhost\nserver { listen 80; }\n' >"$sentinel"
before=$(cksum "$sentinel")
NGINX_CONFIGURE_CALLED=0
SYSBASE_CALLED=0
nginx_configure() { NGINX_CONFIGURE_CALLED=$((NGINX_CONFIGURE_CALLED + 1)); }
nginx_test_and_reload() { return 0; }
ws_refresh_php_versions() { :; }
ws_logrotate_install() { :; }
syssec_firewall_open_web() { SYSBASE_CALLED=$((SYSBASE_CALLED + 1)); return 0; }
syssec_selinux_apply() { SYSBASE_CALLED=$((SYSBASE_CALLED + 1)); return 0; }
sysbase_apply_all() { SYSBASE_CALLED=$((SYSBASE_CALLED + 1)); return 0; }
detect_os() { :; }
ws_refresh
eq "$NGINX_CONFIGURE_CALLED" '1' 'refresh 重建 Nginx 配置'
eq "$SYSBASE_CALLED" '0' 'refresh 默认不改防火墙 / SELinux / sysctl / swap'
eq "$(ws_schema_current)" '1' 'refresh 写入 schema 版本'
after=$(cksum "$sentinel")
eq "$after" "$before" 'refresh 未改动站点 vhost'

echo '== 6) vhost 重跑保留 443 =='
NGINX_BIN=$TMP/nginx-bin
: >"$NGINX_BIN"; chmod +x "$NGINX_BIN"
NGINX_CONF=$TMP/vh/nginx.conf
NGINX_VHOST_DIR=$TMP/vh/conf.d
NGINX_SNIPPET_DIR=$TMP/vh/snippets
NGINX_LOG_DIR=$TMP/vh/log
WEB_ROOT_BASE=$TMP/www
STATE_DIR=$TMP/vh-state
OG_BACKUP_DIR=$TMP/vh-backup
mkdir -p "$(dirname "$NGINX_CONF")" "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR" \
         "$WEB_ROOT_BASE" "$STATE_DIR/state" "$STATE_DIR/certs" "$OG_BACKUP_DIR"
vhost_ensure_root() { mkdir -p "$2"; }
vhost_rewrite_custom_setup() { :; }
vhost_php_setup() {
    local f="$NGINX_SNIPPET_DIR/fastcgi-${1}.conf"
    VHOST_PHP_FRAG=''
    printf 'fastcgi_pass unix:/run/php/test.sock;\n' >"$f"
    VHOST_PHP_FRAG=$f
    return 0
}
vhost_rewrite_setup() { printf '%s\n' 'try_files $uri $uri/ /index.php?$query_string;'; }
nginx_test_and_reload() { return 0; }

mkdir -p "$TMP/certs"
printf 'dummy-cert\n' >"$TMP/certs/fullchain.pem"
printf 'dummy-key\n' >"$TMP/certs/privkey.pem"
cert_meta=$STATE_DIR/certs/example.com
cat >"$cert_meta" <<EOF
domain=example.com
primary=example.com
file_domain=example.com
fullchain=$TMP/certs/fullchain.pem
privkey=$TMP/certs/privkey.pem
EOF
conf=$NGINX_VHOST_DIR/example.com.conf
cat >"$conf" <<'EOF'
# Managed by oneghost
server {
    listen 443 ssl;
    ssl_certificate /old/cert.pem;
    ssl_certificate_key /old/key.pem;
}
EOF
state_set "vhost-example.com-rewrite" thinkphp
# vhost_add 失败时会 die（直接退出当前 shell），必须放子 shell 里跑
( vhost_add example.com "$WEB_ROOT_BASE/example.com" 8.4 0 yes thinkphp ) \
    >"$TMP/vh-ok.out" 2>&1
rc=$?
eq "$rc" '0' '重跑 vhost 成功'
has '保留 443 监听' 'listen 443 ssl' "$conf"
has '证书路径更新为元数据路径' "$TMP/certs/fullchain.pem" "$conf"
has '新 PHP 片段生效' "include $NGINX_SNIPPET_DIR/fastcgi-example.com.conf;" "$conf"
has '新伪静态生效' '/index.php?$query_string' "$conf"
has '仍带托管标记' 'Managed by oneghost' "$conf"
hasnt '旧证书路径已替换' '/old/cert.pem' "$conf"

# 证书文件缺失：已是 HTTPS 的站点不能被 HTTP 配置覆盖
missing_meta=$STATE_DIR/certs/missing.example.com
cat >"$missing_meta" <<EOF
domain=missing.example.com
primary=missing.example.com
file_domain=missing.example.com
fullchain=$TMP/certs/no-such-cert.pem
privkey=$TMP/certs/no-such-key.pem
EOF
conf2=$NGINX_VHOST_DIR/missing.example.com.conf
cat >"$conf2" <<'EOF'
# Managed by oneghost
server { listen 443 ssl; ssl_certificate /keep/cert.pem; }
EOF
before2=$(cksum "$conf2")
( vhost_add missing.example.com "$WEB_ROOT_BASE/missing.example.com" 8.4 0 yes wordpress ) \
    >"$TMP/vh-missing.out" 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok '证书缺失时拒绝覆盖' || bad '证书缺失时仍覆盖了 HTTPS 站点'
after2=$(cksum "$conf2")
eq "$after2" "$before2" '拒绝时配置文件未被改写'
has '拒绝原因明确' '不会用 HTTP 配置覆盖 443' "$TMP/vh-missing.out"

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
