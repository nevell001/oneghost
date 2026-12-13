#!/usr/bin/env bash
# 离线回归：PHP 用户自定义 ini 的生成位置、加载顺序与「不覆盖用户修改」
#
# 锁死的行为：
#   1) 安装 PHP 时在 conf.d 生成一个只含说明的 zz-oneghost-custom.ini；
#   2) 文件名排在 99-oneghost.ini 之后，用户写的值才能覆盖脚本默认值；
#   3) 文件已存在时重跑不覆盖、不合并，用户内容原样保留；
#   4) Debian 与 RHEL 两种 conf.d 路径都要落到正确目录；
#   5) 脚本自己的 99-oneghost.ini 仍照常生成。
#
# 用法：bash tests/test-php-ini-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-phpini.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/php.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == "$2" ]]; then ok "$3"; else bad "$3（实际：${1:-空}）"; fi; }

# php_configure 会 mkdir /var/log/php-fpm；测试只允许写 TMP，避免碰真实目录。
run_configure() {
    local family=$1 tz=${2-}
    (
        DRY_RUN=0
        RUN_USER=www
        RUN_GROUP=www
        OS_FAMILY=$family
        PHP_DATE_TIMEZONE=$tz
        OG_BACKUP_DIR=$TMP/backup
        php_conf_dir() { printf '%s' "$TMP/etc/$family/conf.d"; }
        php_pool_dir() { printf '%s' "$TMP/etc/$family/pool.d"; }
        mkdir() {
            local a
            for a in "$@"; do
                case $a in
                    -p) ;;
                    /var/log/*) continue ;;
                    *) command mkdir -p -- "$a" || return 1 ;;
                esac
            done
        }
        chown() { return 0; }
        php_configure 8.4 ''
    ) >"$TMP/out" 2>&1
}

echo '== 1) Debian：生成说明文件，且只含注释 =='
run_configure debian; rc=$?
eq "$rc" 0 'php_configure 返回 0'
CDIR=$TMP/etc/debian/conf.d
CUSTOM=$CDIR/zz-oneghost-custom.ini
[[ -f $CUSTOM ]] && ok '生成 zz-oneghost-custom.ini' || bad '未生成 zz-oneghost-custom.ini'
if [[ -f $CUSTOM ]]; then
    ACTIVE=$(grep -vE '^[[:space:]]*(;|$)' "$CUSTOM" 2>/dev/null | head -n1)
    [[ -z $ACTIVE ]] && ok '文件里只有说明与注释，没有生效指令' || bad "文件里有未注释指令：$ACTIVE"
    grep -qF '不会被脚本覆盖' "$CUSTOM" && ok '明确说明重跑不覆盖' || bad '缺少「不覆盖」说明'
    grep -qF 'vim: set fileencoding=utf-8' "$CUSTOM" && ok '带 ASCII 编码提示' || bad '缺少 vim 编码提示'
    grep -qF '99-oneghost.ini' "$CUSTOM" && ok '说明与脚本模板的加载顺序' || bad '缺少加载顺序说明'
    eq "$(stat -c %a "$CUSTOM" 2>/dev/null)" 644 '文件权限为 0644'
fi
[[ -f $CDIR/99-oneghost.ini ]] && ok '脚本自带的 99-oneghost.ini 仍照常生成' || bad '99-oneghost.ini 缺失'
OVR=$CDIR/99-oneghost.ini
grep -qxF 'allow_url_fopen = On' "$OVR" 2>/dev/null \
    && ok 'allow_url_fopen 默认保持 On（兼容优先）' || bad 'allow_url_fopen 默认值被改动'
grep -qF '生产建议：不需要 allow_url_fopen 时改为 Off' "$OVR" 2>/dev/null \
    && ok '注释给出生产建议' || bad '缺少 allow_url_fopen 生产建议'
grep -qF 'disable_functions = exec,passthru' "$OVR" 2>/dev/null \
    && ok '提供 disable_functions 建议清单（注释）' || bad '缺少 disable_functions 建议'
grep -qE '^[[:space:]]*disable_functions[[:space:]]*=' "$OVR" 2>/dev/null \
    && bad 'disable_functions 不应默认生效' || ok 'disable_functions 默认不生效'

echo '== 1b) 时区：默认不强制，显式配置才写入 =='
INI=$CDIR/99-oneghost.ini
grep -qE '^date\.timezone[[:space:]]*=' "$INI" 2>/dev/null \
    && bad '未配置时仍强制写入 date.timezone' \
    || ok '未配置时不写生效的 date.timezone'
run_configure debian 'Asia/Shanghai'; rc=$?
eq "$rc" 0 '显式时区下 php_configure 返回 0'
grep -qxF 'date.timezone = Asia/Shanghai' "$INI" \
    && ok '显式配置渲染到 99-oneghost.ini' || bad '显式时区未生效'
run_configure debian ''
grep -qE '^date\.timezone[[:space:]]*=' "$INI" 2>/dev/null \
    && bad '清空配置后仍残留 date.timezone' \
    || ok '清空时区配置后恢复为注释'

echo '== 2) 文件名必须排在发行版 10-opcache.ini 与 99-oneghost.ini 之后 =='
# PHP 用字节序（strcmp）扫描目录，这里也固定 C locale，避免测试受宿主 locale 影响
if ( LC_ALL=C; [[ zz-oneghost-custom.ini > 99-oneghost.ini ]] && \
                 [[ zz-oneghost-custom.ini > 99-oneghost-opcache.ini ]] && \
                 [[ 99-oneghost-opcache.ini > 10-opcache.ini ]] ); then
    ok '调优文件按字典序后于发行版 10-opcache.ini 加载'
else
    bad '文件名排序不正确，opcache 调优会被发行版默认覆盖'
fi

echo '== 3) 重跑不覆盖用户修改 =='
printf '\nmemory_limit = 384M\n' >>"$CUSTOM"
run_configure debian; rc=$?
eq "$rc" 0 '重跑 php_configure 返回 0'
grep -qxF 'memory_limit = 384M' "$CUSTOM" && ok '用户写入的指令仍在' || bad '用户写入的指令被覆盖/删除'
eq "$(grep -cxF 'memory_limit = 384M' "$CUSTOM")" 1 '用户指令未被重复追加'

echo '== 4) RHEL：落到 /etc/php.d 对应的 conf.d =='
run_configure rhel; rc=$?
eq "$rc" 0 'RHEL 下 php_configure 返回 0'
[[ -f $TMP/etc/rhel/conf.d/zz-oneghost-custom.ini ]] \
    && ok 'RHEL 生成 zz-oneghost-custom.ini' || bad 'RHEL 未生成 zz-oneghost-custom.ini'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
