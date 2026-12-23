#!/usr/bin/env bash
# ===========================================================================
# tests/test-composer-offline.sh —— Composer 固定版本 / 哈希 / 幂等 / 归属
# ---------------------------------------------------------------------------
# 不联网、不需要 root、不写系统目录：
#   * 用本地可执行的假 phar 代替真实 Composer（输出版本号即可通过自检）；
#   * _composer_fetch 打桩：只复制本地文件并计数，真实 SHA256 校验逻辑保留；
#   * COMPOSER_BIN / SRC_CACHE_DIR / STATE_DIR 全部指向 mktemp 目录。
# 覆盖：
#   1) 配置与注册表：固定版本 + SHA256、依赖 php、注册顺序在 php 之后；
#   2) PHP 缺失：直接中止且不触发下载；
#   3) 哈希不符：中止、不落盘、坏缓存删除；
#   4) 未配置哈希：中止；
#   5) dry-run 零写入；
#   6) 安装成功 / 幂等不重复下载 / 缓存复用 / 版本探测；
#   7) 非托管同版本文件保留、不接管；托管文件卸载清单包含；
#   8) 卸载 / 升级 / CLI / 补全接线。
#
# 用法：bash tests/test-composer-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-composer.XXXXXX")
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
no()  { if [[ -e $2 ]]; then bad "$1（不应存在：$2）"; else ok "$1"; fi; }
yes_path() { if [[ -e $2 ]]; then ok "$1"; else bad "$1（不存在：$2）"; fi; }

# shellcheck source=/dev/null
. "$ROOT/lib/common.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/components.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/runtime.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/composer.sh"
# 卸载模块只 source 不执行：只测 un_plan_composer 的归属判定。
# shellcheck source=/dev/null
. "$ROOT/lib/uninstall.sh"
# shellcheck source=/dev/null
. "$ROOT/config/versions.conf"
# shellcheck source=/dev/null
. "$ROOT/config/runtimes.conf"

# ===========================================================================
# 0) 配置
# ===========================================================================
echo '== 0) config/versions.conf =='
eq "$COMPOSER_VERSION" '2.11.4' '固定 Composer 版本'
has "$COMPOSER_SHA256" '564e8ef1' '配置含固定 SHA256'
eq "$COMPOSER_BIN" '/usr/local/bin/composer' '默认安装路径'
eq "$COMPOSER_DOWNLOAD_BASE" 'https://getcomposer.org/download' '下载源为 HTTPS 官方地址'
has "$COMPOSER_VERSION_CHOICES" '2.11.4' '版本选项包含固定版本'
has "$COMPOSER_SHA256_2_11_3" '04f8b003' '旧版本哈希保留给回退'
[[ ! -v COMPOSER_VERSION_DEFAULT ]] && ok '不再存在第二个版本默认值（单一来源）' \
    || bad '仍存在 COMPOSER_VERSION_DEFAULT（双来源会互相覆盖）'

# ===========================================================================
# 隔离环境
# ===========================================================================
export COMPOSER_BIN="$TMP/bin/composer"
export SRC_CACHE_DIR="$TMP/cache"
export STATE_DIR="$TMP/state"
export OG_LOG="$TMP/oneghost.log"
: >"$OG_LOG"
COMPOSER_VERSION=2.11.2
COMPOSER_SHA256=$(printf '0%.0s' {1..64})
DRY_RUN=0
FORCE=0
OG_QUIET=0
LOG_LEVEL=INFO
OG_PLAN_COMPS='composer'
declare -A OPT=()
opt() { printf '%s' "${OPT[$1]-${2-}}"; }

# 假 phar：能被执行，并在 --version 时输出版本号。
FAKE_SRC="$TMP/fixture/composer.phar"
make_phar() {
    local ver=${1:-2.11.2}
    mkdir -p "$(dirname "$FAKE_SRC")"
    cat >"$FAKE_SRC" <<EOF
#!/usr/bin/env bash
printf 'Composer version $ver 2026-01-01 00:00:00\n'
EOF
    chmod +x "$FAKE_SRC"
}
make_phar 2.11.2
GOOD_SHA=$(sha256sum "$FAKE_SRC" | awk '{print $1}')

DOWNLOAD_LOG="$TMP/downloads.log"
: >"$DOWNLOAD_LOG"
dl_hits() { wc -l <"$DOWNLOAD_LOG" | tr -d ' '; }
_composer_fetch() {
    local url=${1:-} dest=${2:-}
    [[ -n $url && -n $dest ]] || return 1
    printf '%s\n' "$url" >>"$DOWNLOAD_LOG"
    mkdir -p -- "$(dirname "$dest")" || return 1
    cp -- "$FAKE_SRC" "$dest"
}

# ===========================================================================
# 1) 注册表：依赖 php、顺序在 php 之后
# ===========================================================================
echo '== 1) 组件注册表 =='
component_register_builtin
runtime_register_components
composer_register_components
composer_register_components   # 幂等
eq "$(component_ids | tr '\n' ' ' | sed 's/ $//')" \
    'nginx php mariadb mysql node jdk maven composer' 'Composer 注册在 PHP 之后'
eq "$(component_kind composer)" 'runtime' 'Composer kind=runtime'
eq "$(component_version_opt composer)" 'composer_version' 'Composer 版本参数'
eq "$(component_default_version composer)" "$COMPOSER_VERSION" '默认版本取 COMPOSER_VERSION'
eq "$(component_choices composer)" "$COMPOSER_VERSION_CHOICES" '版本选项间接展开'
eq "$(component_deps composer)" 'php' 'Composer 依赖 php'
eq "${COMP_INSTALL_FN[composer]}" 'composer_install' '安装函数登记'

# ===========================================================================
# 2) PHP 缺失：中止且不下载
# ===========================================================================
echo '== 2) PHP 依赖 =='
_composer_php_available() { return 1; }
out=$(composer_install composer 2.11.2 2>&1); rc=$?
eq "$rc" '1' 'PHP 缺失时安装失败'
has "$out" 'PHP CLI' '提示需要 PHP CLI'
eq "$(dl_hits)" '0' 'PHP 缺失时未触发下载'
no 'PHP 缺失时不创建目标文件' "$COMPOSER_BIN"
unset -f _composer_php_available
# 后续用假 phar 子进程验证自检，不再依赖本机是否装 PHP。
_composer_php_available() { return 0; }

# ===========================================================================
# 3) dry-run：零写入
# ===========================================================================
echo '== 3) dry-run =='
DRY_RUN=1
out=$(composer_install composer 2.11.2 2>&1); rc=$?
eq "$rc" '0' 'dry-run 返回 0'
has "$out" 'dry-run' 'dry-run 有明确提示'
eq "$(dl_hits)" '0' 'dry-run 不下载'
no 'dry-run 不创建目标文件' "$COMPOSER_BIN"
no 'dry-run 不创建缓存' "$(_composer_cache_file 2.11.2)"
DRY_RUN=0

# ===========================================================================
# 4) 哈希不符 / 未配置哈希：中止并清理
# ===========================================================================
echo '== 4) 固定哈希 =='
out=$(composer_install composer 2.11.2 2>&1); rc=$?
eq "$rc" '1' '哈希不符时安装失败'
# 现在会先报「来源哈希不符，换下一个」，全部来源都失败才终止
if [[ $out == *'哈希不符'* ]] || [[ $out == *'SHA256 校验失败'* ]]; then
    ok '哈希不符有明确报错'
else
    bad '哈希不符有明确报错（输出里没有：哈希不符 / SHA256 校验失败）'
fi
eq "$(dl_hits)" '1' '哈希不符前确实尝试了下载'
no '哈希不符不创建目标文件' "$COMPOSER_BIN"
no '哈希不符删除坏缓存' "$(_composer_cache_file 2.11.2)"

COMPOSER_SHA256=''
out=$(composer_install composer 2.11.2 2>&1); rc=$?
eq "$rc" '1' '未配置哈希时安装失败'
has "$out" '固定 SHA256' '未配置哈希有明确提示'
eq "$(dl_hits)" '1' '未配置哈希不触发下载'

# ===========================================================================
# 5) 安装成功 / 幂等 / 缓存复用
# ===========================================================================
echo '== 5) 安装与幂等 =='
COMPOSER_SHA256=$GOOD_SHA
: >"$DOWNLOAD_LOG"
out=$(composer_install composer 2.11.2 2>&1); rc=$?
eq "$rc" '0' '哈希吻合时安装成功'
yes_path '目标文件已安装' "$COMPOSER_BIN"
yes_path '缓存文件已保留' "$(_composer_cache_file 2.11.2)"
eq "$(composer_installed_version)" '2.11.2' '版本探测正确'
composer_managed && ok 'state 记录后可判定为脚本托管' || bad '安装后未记录归属'
eq "$(cat "$STATE_DIR/state/composer-version" 2>/dev/null)" '2.11.2' '记录版本状态'
eq "$(cat "$STATE_DIR/state/composer-sha256" 2>/dev/null)" "$GOOD_SHA" '记录哈希状态'
eq "$(cat "$STATE_DIR/state/composer-bin" 2>/dev/null)" "$COMPOSER_BIN" '记录路径状态'
has "$(composer_status_line)" "$COMPOSER_BIN" '状态行包含路径'
case $(composer_status_line) in 'Composer '*) bad '状态行重复组件名' ;; *) ok '状态行不重复组件名' ;; esac

: >"$DOWNLOAD_LOG"
out=$(composer_install composer 2.11.2 2>&1); rc=$?
eq "$rc" '0' '重复安装返回 0'
has "$out" '跳过' '重复安装明确提示跳过'
eq "$(dl_hits)" '0' '幂等时不重复下载'

rm -f "$COMPOSER_BIN"
: >"$DOWNLOAD_LOG"
out=$(composer_install composer 2.11.2 2>&1); rc=$?
eq "$rc" '0' '缓存存在时可重新安装'
eq "$(dl_hits)" '0' '命中缓存不重新下载'

# ===========================================================================
# 6) 归属：非托管同版本不接管，托管才登记卸载
# ===========================================================================
echo '== 6) 卸载归属 =='
rm -rf "$STATE_DIR/state"
cat >"$COMPOSER_BIN" <<'EOF'
#!/usr/bin/env bash
printf 'Composer version 2.11.2 2026-01-01 00:00:00\n'
EOF
chmod +x "$COMPOSER_BIN"
BEFORE=$(sha256sum "$COMPOSER_BIN" | awk '{print $1}')
: >"$DOWNLOAD_LOG"
out=$(composer_install composer 2.11.2 2>&1); rc=$?
eq "$rc" '0' '非托管同版本视为就绪'
has "$out" '不接管' '明确提示不接管'
eq "$(sha256sum "$COMPOSER_BIN" | awk '{print $1}')" "$BEFORE" '保留用户原文件'
eq "$(dl_hits)" '0' '非托管同版本不下载'
no '非托管时不写归属状态' "$STATE_DIR/state/composer-bin"
eq "$(composer_uninstall_items)" '' '非托管文件不进入卸载清单'

UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_SCOPES=(composer)
un_plan_build >/dev/null 2>&1
eq "${#UN_ITEMS[@]}" '0' '非托管时卸载计划不含删除项'
has "${UN_KEEP[*]-}" '非本脚本托管' '非托管时明确保留'

rm -f "$COMPOSER_BIN"
composer_install composer 2.11.2 >/dev/null 2>&1
composer_managed && ok '重新安装后恢复托管' || bad '重新安装后仍非托管'
eq "$(composer_uninstall_items)" "file|$COMPOSER_BIN|Composer（脚本托管，单文件）" \
    '托管文件进入卸载清单'
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_SCOPES=(composer)
un_plan_build >/dev/null 2>&1
eq "${#UN_ITEMS[@]}" '1' '托管时卸载计划恰好一项'
eq "${UN_ITEMS[0]-}" "file|composer|$COMPOSER_BIN|Composer（脚本托管，单文件；缓存保留）" \
    '卸载计划指向脚本托管的单文件'
has "${UN_STATES[*]-}" 'composer-bin' '卸载计划清理状态键'

# 内容被替换后（如 self-update）不再视为托管：只保留、不删除。
printf '#!/usr/bin/env bash\nprintf "Composer version 2.11.4 2026-01-01 00:00:00\\n"\n' >"$COMPOSER_BIN"
chmod +x "$COMPOSER_BIN"
composer_managed && bad '版本变化后仍判定为托管' || ok '版本变化后不再视为托管'
UN_ITEMS=(); UN_KEEP=(); UN_STATES=(); UN_SEEN='|'; UN_SCOPES=(composer)
un_plan_build >/dev/null 2>&1
eq "${#UN_ITEMS[@]}" '0' 'self-update 后卸载不删除文件'

# ===========================================================================
# 7) 接线检查
# ===========================================================================
echo '== 7) 接线检查 =='
SW=$(cat "$ROOT/oneghost" 2>/dev/null || true)
CFG=$(cat "$ROOT/config/versions.conf" 2>/dev/null || true)
UN=$(cat "$ROOT/lib/uninstall.sh" 2>/dev/null || true)
UP=$(cat "$ROOT/lib/upgrade.sh" 2>/dev/null || true)
CP=$(cat "$ROOT/tools/oneghost-completion.bash" 2>/dev/null || true)
WZ=$(cat "$ROOT/lib/wizard.sh" 2>/dev/null || true)
CM=$(cat "$ROOT/lib/common.sh" 2>/dev/null || true)
# 只验证模块在加载列表里，不锁定相邻顺序：顺序会随模块增删变化，
# 原来的断言写死了「四个相邻模块名」，列表一变就误报（实测踩过）。
has "$(grep -E '^for m in ' "$ROOT/oneghost" | head -1)" ' composer ' '模块循环加载 composer.sh'
has "$SW" 'composer_register_components' 'CLI 注册 Composer 组件'
has "$SW" '--composer-version)' 'CLI 支持 --composer-version'
has "$SW" 'composer_status_line' '状态输出包含 Composer'
has "$CM" 'Composer %s（%s）' '安装汇总包含 Composer'
has "$CFG" 'COMPOSER_VERSION="2.11.4"' '配置固定版本'
has "$CFG" 'COMPOSER_SHA256="564e8ef1' '配置固定哈希'
# 实际是两行（case 分支 `composer)` 与随后的调用），单行子串不存在
has "$UP" 'composer_install composer "$f3"' '升级分发 composer 安装'
has "$UN" 'composer redis memcached postgresql fail2ban' '卸载 all 包含 composer'
has "$UN" 'list_contains "${UN_SCOPES[*]-}" composer' '卸载识别 composer 范围'
has "$UN" 'un_toggle_scope composer' '卸载向导包含 Composer'
has "$CP" 'composer' '补全包含 composer'
has "$WZ" 'configure_composer' '安装向导包含 Composer'
has "$SW" 'command -v php >/dev/null 2>&1 && continue' '依赖补齐时跳过已有 php CLI'

echo '== 8) root 下自检：stderr 警告不得干扰版本判定 =='
# 以 root 运行时 Composer 先往 stderr 打「Do not run Composer as root/super user!」。
# 若用 2>&1 | head -n1 取首行，拿到的是这句警告而不是版本号，自检必然失败
# （实测 Debian 13 root 安装被卡在 Composer 这一步）。
TESTCR=$TMP/croot; mkdir -p "$TESTCR"
cat >"$TESTCR/composer" <<'CROOT'
#!/bin/sh
echo "Do not run Composer as root/super user! See https://getcomposer.org/root for details" >&2
echo "Composer version 2.11.2 2026-01-01 12:00:00"
CROOT
chmod +x "$TESTCR/composer"
if _composer_verify_file "$TESTCR/composer" 2.11.2; then
    ok 'root 警告不影响版本自检'
else
    bad 'root 警告导致自检失败'
fi
# 版本不符仍必须拒绝，否则上面的修复会变成「怎么都通过」
if _composer_verify_file "$TESTCR/composer" 9.9.9; then
    bad '版本不符却没被拒绝'
else
    ok '版本不符仍被拒绝'
fi

echo '== 9) 卸载必须清干净 deb 系数据库残留 =='
# 用户实测：卸载后 mariadb-server 变 rc，但 mariadb-server-core 仍是 ii
# （含 /usr/sbin/mariadbd），且状态记录 db-mariadb-12.3-pkg 还在，
# 导致下次安装被误判成「已有实例」。三处都要堵住。
un_src=$(cat "$ROOT/lib/uninstall.sh")
has "$un_src" 'mariadb-server-core' 'deb 包列表含 mariadb-server-core'
has "$un_src" 'mariadb-client-core' 'deb 包列表含 mariadb-client-core'
has "$un_src" 'mariadb-common' 'deb 包列表含 mariadb-common'
has "$un_src" 'mysql-server-core' 'deb 包列表含 mysql-server-core'
has "$un_src" 'apt-get autoremove' 'purge 后自动清理依赖'
has "$un_src" 'db-${type}-${ver}-pkg' '清理 db-*-pkg 状态记录'
has "$un_src" 'db-mariadb-keyring' '清理 keyring 状态记录'
# MariaDB 官方仓库在 el10 会装 -compat 兼容层包，它们提供 /usr/bin/mysql
# 等文件；漏掉的话卸载后文件仍在，之后装 MySQL 报几十行 conflicts
has "$un_src" 'MariaDB-server-compat' 'RHEL 含 MariaDB-server-compat'
has "$un_src" 'MariaDB-client-compat' 'RHEL 含 MariaDB-client-compat'
has "$un_src" 'mysql8.4-server' 'RHEL 含 appstream 的 mysql8.4-*'
has "$un_src" 'mysql-community-client-plugins' 'Debian 含 mysql-community 全家族'
# 数据库卸载也要清依赖（mysql-selinux / perl-DBI 这类）
has "$un_src" '_un_db_cleanup' '数据库卸载触发依赖清理'
# 卸载必须「记录值 ∪ 实测已装包」：状态里只记服务端包名，
# 而 MariaDB 官方仓库的 -compat 是依赖包，只按记录卸会残留。
has "$un_src" '按记录与实际安装情况卸载' '记录值与实测包取并集'
has "$un_src" 'sort -u' '并集去重'
# RHEL 侧：官方仓库的包名是大写 MariaDB-server，与发行版 mariadb-server
# 是**两个不同的包**，只列小写会在官方仓库装的机器上什么都匹配不到。
has "$un_src" 'MariaDB-server' 'RHEL 包列表含大写 MariaDB-server'
has "$un_src" 'MariaDB-client' 'RHEL 包列表含大写 MariaDB-client'
has "$un_src" 'MariaDB-common' 'RHEL 包列表含大写 MariaDB-common'
# dnf 没有 autoremove 子命令，走 --unneeded / repoquery 两条路径
has "$un_src" 'remove -y --unneeded' 'RHEL 用 dnf remove --unneeded 清依赖'
has "$un_src" 'repoquery --unneeded' '兼容 dnf5 的 repoquery 路径'

echo '== 下载超时与镜像回退 =='
CMP=$(cat "$ROOT/lib/composer.sh")
if [[ $CMP == *'COMPOSER_FETCH_MAX_TIME'* ]]; then ok '超时可配置'; else bad '超时硬编码'; fi
# 只看非注释行（注释里说明历史原因时提到 600 是正常的）
if [[ $(printf '%s\n' "$CMP" | grep -v '^[[:space:]]*#') == *'--max-time 600'* ]]; then
    bad '仍用 600 秒超时（实测导致 34 分钟静默等待）'
else
    ok '不再用 600 秒超时'
fi
if [[ $CMP == *'MIRROR_PROFILE'* ]]; then ok '镜像档位参与候选'; else bad '未接镜像档位'; fi
if [[ $CMP == *'mirrors.aliyun.com/composer'* ]]; then ok '含阿里云候选'; else bad '缺阿里云候选'; fi
# 镜像候选必须仍然校验哈希，否则可能装上错版本
if [[ $CMP == *'来源哈希不符，换下一个'* ]]; then ok '镜像来源也校验哈希'; else bad '镜像来源未校验'; fi
_cfg=$(cat "$ROOT/config/versions.conf")
if [[ $_cfg == *COMPOSER_FETCH_MAX_TIME* ]]; then ok '配置项已暴露'; else bad '缺少 COMPOSER_FETCH_MAX_TIME'; fi

printf '\nPASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
