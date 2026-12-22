#!/usr/bin/env bash
# ===========================================================================
# tests/test-merge-blockers-offline.sh —— 合并前阻塞项的回归（离线、不需要 root）
# ---------------------------------------------------------------------------
# 锁定 fix/audit-20261125 审查中发现、并在合并前修掉的四类问题：
#   1) root 下的代码信任判定不能一律要求「属主是 root」——那会把
#      「clone 到家目录再 sudo」挡死；只拒绝「本机其他账户可改写」的代码。
#   2) 恢复白名单必须覆盖脚本自己会备份的路径，且单条记录被拒时不能中断
#      整轮恢复（否则配置停在一半新一半旧）。
#   3) ACME_WEBROOT 不合法必须在执行层中止，不能只告警后照常渲染 /etc。
#   4) 行为变更写进 README，避免升级后无声踩坑。
#
# 用法：bash tests/test-merge-blockers-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-blockers.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == "$2" ]]; then ok "$3"; else bad "$3（期望 '$2'，实际 '${1:-空}'）"; fi; }
is_ok()  { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
has()   { if grep -qF -- "$2" "$3" 2>/dev/null; then ok "$1"; else bad "$1（$3 里没有：$2）"; fi; }
refuses() { if "$@" >/dev/null 2>&1; then bad "$1（应拒绝却放行）"; else ok "$1"; fi; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"

# ---------------------------------------------------------------------------
echo '== 1) root 下的代码信任判定（属主 / 写位 / 符号链接）=='
# 直接测真实实现。函数里「只在 root 下判定」靠 (( EUID == 0 )) 短路，测试以
# 普通用户跑，所以只把这一句替换成可注入的开关，其余逻辑一律用真实代码，
# 避免测到一份手抄的副本。
trust_src=$(sed -n '/^_ws_trust_caller_uid()/,/^}/p;/^_ws_source_trust_check()/,/^}/p' \
    "$ROOT/lib/common.sh")
[[ -n $trust_src ]] && ok '信任判定函数可提取（未改名）' || bad '找不到 _ws_source_trust_check'
printf '%s\n' "$trust_src" >"$TMP/trust.sh"
sed -i 's/(( EUID == 0 ))/(( _FAKE_EUID == 0 ))/' "$TMP/trust.sh"
grep -q '_FAKE_EUID' "$TMP/trust.sh" \
    && ok '已注入假 EUID（其余逻辑未改动）' \
    || bad '未能注入假 EUID'

# trust_eval <属主UID> <权限> <SUDO_UID> <文件>
# 用桩替换 stat 读取结果，其余（符号链接检查、判定顺序）走真实代码。
trust_eval() { # <属主UID> <权限> <SUDO_UID> <文件> [ONEGHOST_TRUST_UID]
    _TE_UID=$1 _TE_MODE=$2 SUDO_UID=$3 ONEGHOST_TRUST_UID=${5:-} bash -c '
        . "$1"
        _FAKE_EUID=0
        _ws_config_uid() { printf "%s" "$_TE_UID"; }
        _ws_config_mode() { printf "%s" "$_TE_MODE"; }
        [[ -e $2 ]] || exit 2
        _ws_source_trust_check "$2"
    ' _ "$TMP/trust.sh" "$4" 2>/dev/null
}
: >"$TMP/plain.conf"

is_ok '校验 clone 到家目录 + sudo（属主=调用者）' trust_eval 1000 644 1000 "$TMP/plain.conf"
is_ok 'root 属主可运行' trust_eval 0 644 1000 "$TMP/plain.conf"
is_ok 'root 直接登录（SUDO_UID 未设）可运行' trust_eval 0 644 '' "$TMP/plain.conf"
is_ok 'systemd timer：无 SUDO_UID，用 ONEGHOST_TRUST_UID 声明部署用户' \
    trust_eval 1000 644 '' "$TMP/plain.conf" 1000
if trust_eval 2000 644 '' "$TMP/plain.conf" 1000; then
    bad 'systemd timer：ONEGHOST_TRUST_UID 与属主不符仍应拒绝'
else
    ok 'systemd timer：ONEGHOST_TRUST_UID 与属主不符被拒绝'
fi
if trust_eval 2000 644 1000 "$TMP/plain.conf"; then bad '他人属主的代码应被拒绝'; else ok '他人属主的代码被拒绝'; fi
if trust_eval 2000 644 '' "$TMP/plain.conf"; then bad 'root 登录时他人属主应被拒绝'; else ok 'root 登录时他人属主被拒绝'; fi
if trust_eval 1000 664 1000 "$TMP/plain.conf"; then bad '组可写代码应被拒绝'; else ok '组可写代码被拒绝（不静默 chmod）'; fi
if trust_eval 0 777 1000 "$TMP/plain.conf"; then bad '777 代码应被拒绝'; else ok '777 代码被拒绝'; fi

ln -sfn "$TMP/plain.conf" "$TMP/link.conf"
if trust_eval 0 644 1000 "$TMP/link.conf"; then bad '符号链接代码应被拒绝'; else ok '符号链接代码被拒绝'; fi

# 入口内联守卫不能再写死「属主必须是 root」
if grep -q '属主不是 root' "$ROOT/oneghost"; then
    bad '入口守卫仍写死「属主必须是 root」（会挡死 clone 到家目录 + sudo）'
else
    ok '入口守卫不再写死「属主必须是 root」'
fi
has '入口守卫说明调用者判定' 'SUDO_UID' "$ROOT/oneghost"
has '入口守卫提供放行开关' 'OG_ALLOW_UNSAFE_CODE' "$ROOT/oneghost"
has '函数版守卫同一套判据' '_ws_trust_caller_uid' "$ROOT/lib/common.sh"
# 放行开关只针对属主/权限，符号链接始终拒绝
if bash -c '
    . "$1/lib/common.sh"
    ln -sfn /etc/hostname "$2/esc.conf"
    OG_ALLOW_UNSAFE_CODE=1 bash -c "
        . \"\$1/lib/common.sh\"
        die(){ exit 9; }
        log_warn(){ :; }
        EUID_UNUSED=1
        _ws_source_guard \"\$2\" 测试
    " _ "$1" "$2/esc.conf" >/dev/null 2>&1
' _ "$ROOT" "$TMP" 2>/dev/null; then
    : # 非 root 时守卫直接放行，无法断言；下面用静态检查兜底
fi
if sed -n '/^_ws_source_guard()/,/^}/p' "$ROOT/lib/common.sh" | grep -q '是符号链接'; then
    ok '符号链接即使开着 OG_ALLOW_UNSAFE_CODE 也不放行'
else
    bad 'OG_ALLOW_UNSAFE_CODE 会连符号链接一起放行'
fi

# ---------------------------------------------------------------------------
echo '== 2) 恢复白名单覆盖脚本自己会备份的路径 =='
eval "$(sed -n '/^_restore_path_allowed()/,/^}/p' "$ROOT/lib/backup.sh")"
NGINX_VHOST_DIR=$TMP/nginx/conf.d
NGINX_SNIPPET_DIR=$TMP/nginx/snippets
STATE_DIR=$TMP/state
ACME_HOME=$TMP/acme
SSL_DIR=$TMP/ssl
APP_ENV_DIR=$TMP/apps
NGINX_CONF=$TMP/nginx/nginx.conf
REDIS_SOURCE_CONF=/etc/redis/oneghost.conf

allowed()  { if _restore_path_allowed "$1"; then ok "允许恢复 $1"; else bad "应允许恢复 $1"; fi; }
denied()   { if _restore_path_allowed "$1"; then bad "应拒绝 $1"; else ok "拒绝 $1"; fi; }

# _backup_config_targets 会登记的默认路径
allowed /etc/redis/oneghost.conf
allowed /etc/mysql/my.cnf
allowed /etc/php/8.4/fpm/php.ini
allowed /etc/nginx/nginx.conf
# 脚本 backup_path / safe_install 过的系统路径
allowed /etc/pki/rpm-gpg/RPM-GPG-KEY-mysql-current
allowed /etc/pki/rpm-gpg/MariaDB-Server-GPG-KEY
allowed /etc/yum.repos.d/oneghost-nginx.repo
allowed /etc/apt/sources.list.d/oneghost-php.list
allowed /etc/apt/sources.list.d/mariadb.list
allowed /etc/systemd/system/oneghost-health.timer
allowed /etc/valkey/valkey.conf
allowed /etc/memcached.conf
allowed /etc/sysctl.d/99-oneghost.conf
allowed /etc/fail2ban/jail.d/99-oneghost.local
# 配置里显式指定的目录
allowed "$TMP/ssl/example.com/privkey.pem"
allowed "$TMP/nginx/conf.d/example.com.conf"
# 危险路径无论如何都要拒绝
denied /etc/shadow
denied /etc/passwd
denied /etc/sudoers
denied /etc/sudoers.d/oneghost
denied /etc/ssh/sshd_config
denied /var/lib/mysql/ibdata1
denied /etc/foo
denied ../etc/passwd

echo '== 2b) 单条记录被拒时不中断整轮恢复 =='
RB=$TMP/rb
mkdir -p "$RB/etc/nginx" "$RB/etc/sysconfig" "$RB/bk/run-1" "$RB/safety"
printf 'old-a\n' >"$RB/etc/nginx/a.conf"
printf 'old-c\n' >"$RB/etc/nginx/c.conf"
printf 'bak-a\n' >"$RB/bk/run-1/a.conf"
printf 'bak-b\n' >"$RB/bk/run-1/b.conf"
printf 'bak-c\n' >"$RB/bk/run-1/c.conf"
printf '%s\t->\t%s\n%s\t->\t%s\n%s\t->\t%s\n' \
    "$RB/etc/nginx/a.conf"   "$RB/bk/run-1/a.conf" \
    "$RB/etc/sysconfig/b.conf" "$RB/bk/run-1/b.conf" \
    "$RB/etc/nginx/c.conf"   "$RB/bk/run-1/c.conf" \
    >"$RB/bk/run-1/MANIFEST.txt"

# 用测试专用白名单前缀复跑：只放行 $RB/etc/nginx/*，$RB/etc/sysconfig/* 被拒
log_info()  { :; }
log_warn()  { printf 'warn:%s\n' "$*" >&2; }
log_error() { printf 'err:%s\n' "$*" >&2; }
_restore_path_allowed() {
    case ${1:-} in
        "$RB"/etc/nginx/*) return 0 ;;
        *) return 1 ;;
    esac
}
eval "$(sed -n '/^_restore_copy_path()/,/^}/p' "$ROOT/lib/backup.sh")"
eval "$(sed -n '/^_restore_manifest_entry()/,/^}/p' "$ROOT/lib/backup.sh")"
eval "$(sed -n '/^_restore_config_apply()/,/^}/p' "$ROOT/lib/backup.sh")"

_restore_config_apply "$RB/bk/run-1" "$RB/safety" >/dev/null 2>&1; rc=$?
# 跳过项只告警不失败：在这里返回 1 会让调用方直接 die，nginx -t / 回滚 /
# reload 全部不执行，系统停在「一半新一半旧」且 reload 缺失的状态。
eq "$rc" '0' '有跳过项时告警但不中断（交给 nginx -t 与回滚兜底）'
eq "$(cat "$RB/etc/nginx/a.conf")" 'bak-a' '被拒项之前的记录已恢复'
eq "$(cat "$RB/etc/nginx/c.conf")" 'bak-c' '被拒项之后的记录也已恢复（不中断）'
[[ -e $RB/etc/sysconfig/b.conf ]] && bad '被拒项不应写入' || ok '被拒项未写入'

# 全部合法时返回 0
printf '%s\t->\t%s\n' "$RB/etc/nginx/a.conf" "$RB/bk/run-1/a.conf" >"$RB/bk/run-1/MANIFEST.txt"
_restore_config_apply "$RB/bk/run-1" "$RB/safety" >/dev/null 2>&1
eq "$?" '0' '全部合法时返回 0'

# ---------------------------------------------------------------------------
echo '== 3) ACME_WEBROOT 非法值在执行层中止 =='
eval "$(sed -n '/^ws_guard_acme_webroot()/,/^}/p' "$ROOT/lib/common.sh")"
log_error() { :; }
acme_ok()     { if ws_guard_acme_webroot "$1"; then ok "$2"; else bad "$2"; fi; }
acme_refuse() { if ws_guard_acme_webroot "$1"; then bad "$2"; else ok "$2"; fi; }

acme_ok /data/wwwroot/_acme '默认 ACME_WEBROOT 放行'
acme_ok /var/www/site1 '站点目录子路径放行'
acme_ok /srv/www '白名单根目录放行'
acme_refuse /etc '拒绝 /etc'
acme_refuse /var '/var 被拒绝'
acme_refuse /usr/local '/usr/local 被拒绝'
acme_refuse /root '/root 被拒绝'
acme_refuse '' '空值被拒绝'
acme_refuse 'relative/path' '相对路径被拒绝'
acme_refuse '/data/wwwroot/../etc' '含 .. 被拒绝'
acme_refuse '/var/www/ /x' '含空白被拒绝'
# 符号链接绕过：/var/www/link -> /etc 必须被拦
mkdir -p "$TMP/acmelink/real"
ln -sfn /etc "$TMP/acmelink/www"
if bash -c '
    . "$1/lib/common.sh"
    log_error(){ :; }
    realpath(){ printf "/etc"; }
    ws_guard_acme_webroot /var/www/link >/dev/null 2>&1
' _ "$ROOT"; then
    bad '符号链接解析到 /etc 应被拒绝'
else
    ok '符号链接解析到白名单外被拒绝'
fi

# 三个调用点都必须 die，不能只 log_warn 后继续
for f in lib/nginx.sh lib/vhost.sh lib/https.sh; do
    if grep -A2 'ws_guard_acme_webroot "\$ACME_WEBROOT"' "$ROOT/$f" | grep -q 'die '; then
        ok "$f 校验失败即中止"
    else
        bad "$f 校验失败仍继续（应 die）"
    fi
done
# 非法的 ACME_WEBROOT 不能再被渲染进 acme-challenge.conf
if grep -q 'root {{ACME_WEBROOT}}' "$ROOT/templates/acme-challenge.conf"; then
    ok '模板仍由执行层校验兜底（渲染处已先 die）'
else
    bad 'acme-challenge.conf 模板的 root 未使用 ACME_WEBROOT'
fi

# ---------------------------------------------------------------------------
echo '== 4) 行为变更写进 README =='
for kw in 'OG_ALLOW_UNSAFE_CODE' 'DB_BIND_FORCE' 'REDIS_MAXMEMORY' \
          'REDIS_REQUIREPASS' 'BACKUP_INCLUDE_CREDS' 'NGINX_WORKER_CONNECTIONS' \
          'NGINX_LIMIT_ENABLE'; do
    has "README 记录了 $kw" "$kw" "$ROOT/README.md"
done
has 'README 说明 health 退出码变化' '不再返回 `1`' "$ROOT/README.md"
has 'README 说明 chmod go-w' 'chmod -R go-w' "$ROOT/README.md"

echo '== 配置守卫与代码守卫同一口径 =='
# 之前 _ws_config_guard 只认「属主必须是 root」，把
# 「git clone 到家目录 → sudo bash oneghost」整条路径挡死：
# 那样 config/*.conf 的属主就是普通用户。代码守卫早已修过，配置这边漏改。
# 只测「属主判定」这一段：把 _ws_config_uid / _ws_config_mode 换成桩，
# 其余逻辑（顺序、放行开关、错误信息）都走真实代码。
# 不能真的 chown：普通用户改不了属主，chown 会静默失败，于是所有用例的
# 属主都变成自己，连「他人属主」也放行——断言看起来通过，实际什么都没测到。
# 属主判定整段被 (( EUID == 0 )) 门控，普通用户跑测试时根本进不去——
# 早先的写法因此是「假通过」：怎么改都放行。这里只把这一行门控换成可注入的
# 开关，其余判定逻辑一律用真实代码，等价于「以 root 身份运行」。
CFG_GUARD_SRC=$TMP/cfgguard.sh
sed -n '/^_ws_config_guard()/,/^}/p' "$ROOT/lib/common.sh" >"$CFG_GUARD_SRC"
sed -i 's/(( EUID == 0 ))/(( _FAKE_EUID == 0 ))/' "$CFG_GUARD_SRC"
grep -q '_FAKE_EUID' "$CFG_GUARD_SRC" \
    && ok '配置守卫已注入假 EUID（其余逻辑未改动）' \
    || bad '未能注入假 EUID'
cfg_eval() { # <属主UID> <权限> <SUDO_UID> <文件> [ONEGHOST_TRUST_UID]
    _CFG_SRC=$CFG_GUARD_SRC _TE_UID=$1 _TE_MODE=$2 SUDO_UID=$3 ONEGHOST_TRUST_UID=${5:-} bash -c '
        . "$_CFG_SRC"
        _FAKE_EUID=0
        _ws_config_uid() { printf "%s" "$_TE_UID"; }
        _ws_config_mode() { printf "%s" "$_TE_MODE"; }
        _ws_config_try_fix_mode() { return 1; }
        log_debug() { :; }
        log_info()  { :; }
        log_warn()  { :; }
        log_error() { :; }
        # 片段里没有 die 本体（它在 common.sh 别处）：必须自己定义，
        # 否则 `die: command not found` 之后函数继续往下走到 return 0。
        die() { exit 1; }
        die_finish() { exit 1; }
        [[ -e $1 ]] || exit 2
        _ws_config_guard "$1" "测试配置" >/dev/null 2>&1
    ' _ "$4"
}
is_ok() { local n=$1; shift; if "$@" 2>/dev/null; then ok "$n"; else bad "$n（应放行却拒绝了）"; fi; }
is_no() { local n=$1; shift; if "$@" 2>/dev/null; then bad "$n（应拒绝却放行了）"; else ok "$n"; fi; }

_cfg=$TMP/cfgtest.conf
: >"$_cfg"
is_ok '配置：sudo 用户拥有的文件可加载' cfg_eval 1000 644 1000 "$_cfg"
is_ok '配置：root 拥有的文件可加载' cfg_eval 0 644 1000 "$_cfg"
is_ok '配置：root 直接登录可加载 root 文件' cfg_eval 0 644 '' "$_cfg"
is_ok '配置：systemd timer 声明部署用户 UID 可加载' cfg_eval 1000 644 '' "$_cfg" 1000
is_no '配置：systemd timer 声明 UID 与属主不符仍拒绝' cfg_eval 2000 644 '' "$_cfg" 1000
is_no '配置：他人属主被拒绝' cfg_eval 2000 644 1000 "$_cfg"
is_no '配置：root 登录时他人属主被拒绝' cfg_eval 2000 644 '' "$_cfg"
is_no '配置：组可写被拒绝' cfg_eval 1000 664 1000 "$_cfg"

# 源码层面：不能再出现「属主不是 root」这种一刀切措辞
if grep -q '属主不是 root（UID' "$ROOT/lib/common.sh"; then
    bad '配置守卫仍写死「属主不是 root」（会挡死 clone 到家目录 + sudo）'
else
    ok '配置守卫不再写死「属主必须是 root」'
fi
has '配置守卫读取 SUDO_UID' 'SUDO_UID' "$ROOT/lib/common.sh"
has '配置守卫提供放行开关' 'OG_ALLOW_UNSAFE_CONFIG' "$ROOT/lib/common.sh"

echo
printf 'merge-blockers: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))