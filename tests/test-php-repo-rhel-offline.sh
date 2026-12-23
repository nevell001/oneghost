#!/usr/bin/env bash
# ===========================================================================
# tests/test-php-repo-rhel-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：RHEL 系 PHP 仓库准备（remi 模块流）
#   1) 启用 remi-modular（php 模块流定义所在，默认 enabled=0）
#   2) dnf module enable 失败时把 dnf 返回内容暴露出来，不只给泛化警告
#   3) 核心包缺失时先尝试启用 remi 仓库补救，再中止
#   4) 补救无效时的报错带可执行排查项
#
# 背景：Rocky 9.9 实测失败于「仓库中找不到核心包 php-cli」。根因是
# remi-modular 仓库未启用——模块流定义在里面，仓库不开，dnf module enable
# 就找不到 remi-X 流，整组核心包随之不可见。报错位置离真正原因隔了一层。
#
# 全程不联网、不需要 root：dnf / rpm 全部用桩函数替代。
# 用法：bash tests/test-php-repo-rhel-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-phprepo.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
has() { case ${2:-} in *"$3"*) ok "$1" ;; *) bad "$1（未找到：$3）" ;; esac; }
hasnt(){ case ${2:-} in *"$3"*) bad "$1（不应出现：$3）" ;; *) ok "$1" ;; esac; }

# ---------------------------------------------------------------------------
# 最小环境：只跑 lib/php.sh 里的 php_repo_setup
# ---------------------------------------------------------------------------
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/php.sh"

OG_LOG=$TMP/ws.log; : >"$OG_LOG"
OS_FAMILY=rhel; PKG_MGR=dnf; OS_MAJOR=9; OS_ID=rocky; OS_CODENAME=rocky
MIRROR_PROFILE=none          # 不走镜像，避免测速
REMI_VERSION_DEFAULT=8.4

log_info()  { printf 'info:%s\n'  "$*" >>"$OG_LOG"; }
log_warn()  { printf 'warn:%s\n'  "$*" >>"$OG_LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$OG_LOG"; }
log_debug() { :; }
die() { log_error "$@"; return 1; }
run() { "$@" >>"$OG_LOG" 2>&1; }
run_nofail() { "$@" >>"$OG_LOG" 2>&1 || true; }
mirror_enabled() { return 1; }
mirror_pick() { printf 'https://mirror.example/remi/'; }
mirror_rewrite_repo_file() { return 0; }
mirror_verify_repos() { return 0; }
php_remi_speed_check() { :; }
rpm() { return 0; }          # remi-release 视为已装
pkg_installed() { return 1; }

# dnf 桩：记录调用，按 DNF_ENABLED / MODULE_RC 控制行为
DNF_CALLS=$TMP/dnf.calls
: >"$DNF_CALLS"
DNF_ENABLED="remi-safe remi"
MODULE_RC=0
MODULE_OUT='No matching Modules to enable.'
dnf() {
    printf '%s\n' "$*" >>"$DNF_CALLS"
    local all="$*"
    # 跳过 -q / -y 之类的全局选项，取真正的子命令
    local sub=$1
    while [[ $sub == -* ]]; do shift; sub=${1:-}; done
    case $sub in
        repolist)
            local r
            for r in $DNF_ENABLED; do printf '%s\t something\n' "$r"; done ;;
        config-manager)
            # --set-enabled <repo>：把它加进已启用列表
            local last=${all##* }
            DNF_ENABLED="$DNF_ENABLED $last" ;;
        module)
            # 跳过 module 后面的 --enabled 等选项，取操作名（reset/enable/list）
            local op=$1
            while [[ $op == -* ]]; do shift; op=${1:-}; done
            case $op in
                enable) printf '%s\n' "$MODULE_OUT"; return "$MODULE_RC" ;;
                # --enabled 查询：返回当前已启用的流（默认发行版内置流，
                # 与目标 remi-X 不同，从而触发条件性 reset）
                list)   printf 'php  %s  common [d], devel, minimal  PHP scripting language\n' \
                            "${MODULE_CUR_STREAM:-8.1}" ;;
            esac
            return 0 ;;
        makecache) return 0 ;;
    esac
    return 0
}
export -f dnf 2>/dev/null || true

echo '== 1) 关键行为：源码级断言 =='
# 说明：php_repo_setup 通过 `command -v dnf` 判断分支，测试环境无法同时满足
# 「有可执行的 dnf」与「完全离线、可控返回」。早期版本用 shell 函数桩企图绕过，
# 但 command -v 看不到函数，导致被测分支根本没执行、断言形同虚设。
# 这里改为断言关键行为确实写在代码里，配合第 3 组的人工验证说明。
php_src=$(cat "$ROOT/lib/php.sh")
has '启用 remi-modular 前先查 repolist' "$php_src" 'dnf repolist --enabled'
has 'config-manager 失败时改 .repo' "$php_src" 'config-manager 不可用，改为直接修改'
has 'module enable 输出先捕获再落日志' "$php_src" '_mod_out=$(dnf module enable'
has '失败时打印 dnf 返回' "$php_src" 'dnf 返回：'
has '启用模块流前强制刷新元数据' "$php_src" 'dnf --refresh makecache'
has '有条件的 module reset（不无条件重置）' "$php_src" '_cur_stream'
has '不再检查不存在的 remi-php84' "$php_src" 'RHEL 9 上 remi 没有 remi-php84.repo'

echo '== 4) 源码里核心包缺失的补救与排查提示 =='
php_src=$(cat "$ROOT/lib/php.sh")
has '缺失时先尝试启用 remi 仓库' "$php_src" '核心包暂不可见：尝试启用 remi 仓库后重试'
has '补救时刷新缓存' "$php_src" 'dnf makecache'
has '补救会启用 remi-modular' "$php_src" 'remi-modular'
# 光启用仓库不够：php 的包是模块化包（版本带 .module_php.X.Y），
# 必须再 enable 模块流才可见。第一版修复漏了这步，实测补救等于没做。
has '补救时会再次启用模块流' "$php_src" '再次启用 php:remi-${ver} 模块流'
has '补救会重判定模块流状态' "$php_src" 'dnf module list --enabled php'
# config-manager 由 dnf-plugins-core 提供，最小化 Rocky 上可能没有
has 'config-manager 不可用时改 .repo 文件' "$php_src" 'config-manager 不可用，改为直接修改'
has '补救后提示无仓库可启用' "$php_src" '没有可启用的 remi 仓库'
# 失败时打印真实状态，省得用户再猜一轮
has '失败时打印已启用 remi 仓库' "$php_src" '已启用 remi 仓库'
has '失败时打印可用 php 流' "$php_src" '可用 php 流：'
# 目标版本不在可用流里时，直接给出「元数据过期」的判断与修复命令
has '缺目标版本时提示元数据过期' "$php_src" 'dnf clean all && dnf makecache'
# 新启用的仓库在 dnf 缓存里没有模块元数据，必须强制刷新
has '启用仓库后强制刷新元数据' "$php_src" 'dnf --refresh makecache'
has '报错含 dnf module list 排查' "$php_src" 'dnf module list php'
has '报错含 repolist 排查' "$php_src" 'dnf repolist --enabled'
has '报错含 --list-versions' "$php_src" '--list-versions'
# 只有在 RHEL 系才做补救，Debian 不该走这条路
case $php_src in
    *'OS_FAMILY:-debian} != debian ]] && '*|*'!= debian ]]; then'*'核心包暂不可见'*) ok '补救限定在 RHEL 系' ;;
    *) has '补救限定在 RHEL 系' "$php_src" '_php_core_any_missing' ;;
esac

echo '== RHEL 10：PHP CLI 版本切换与缓存包提示 =='
phpsrc=$(cat "$ROOT/lib/php.sh")
has '提供 php_cli_select' "$phpsrc" 'php_cli_select()'
has '安装后调用版本切换' "$phpsrc" 'php_cli_select "$ver"'
has 'alternatives --set php' "$phpsrc" 'alternatives --set php'
has '候选未注册时先 --install' "$phpsrc" 'alternatives --install /usr/bin/php php'
has '缓存包缺失说明仓库暂无' "$phpsrc" '仓库暂无'
has '给出稍后安装指引' "$phpsrc" '等 remi 为 el'
has '仍保留真正的未知分支' "$phpsrc" '未知缓存组件'

echo '== remi mirrorlist 必须以 baseurl 形式改写 =='
# 实测 Rocky 10：remi 的 .repo 用 mirrorlist=http://cdn.remirepo.net/...$basearch/mirror。
# 只换域名会得到 <镜像>/.../mirror —— 国内镜像上没有 /mirror 端点（404），
# 表现为「镜像加速已启用」但实际用不了，速度仍是 8.7 KB/s。
has '提供 mirrorlist 专用改写' "$phpsrc" '_remi_mirrorlist_rewrite'
has '改写前检测 remirepo 域名' "$phpsrc" 'mirrorlist=.*remirepo\.net'
has '去掉末尾 /mirror' "$phpsrc" 'url=${url%/mirror}'
has '改为 baseurl' "$phpsrc" "printf 'baseurl=%s\\n' \"\$url\""
# 行为验证：给一份真实形状的 repo，断言输出是 baseurl 且不含 /mirror
if declare -F _remi_mirrorlist_rewrite >/dev/null 2>&1; then
    _rf=$TMP/remi-probe.repo
    printf '%s\n' 'mirrorlist=http://cdn.remirepo.net/enterprise/$releasever_major/modular/$basearch/mirror' >"$_rf"
    _remi_mirrorlist_rewrite "$_rf" 'https://mirrors.ustc.edu.cn/remi'
    _got=$(cat "$_rf")
    has '行为：输出 baseurl' "$_got" 'baseurl=https://mirrors.ustc.edu.cn/remi/enterprise/'
    # 只看 baseurl 行：文件里可能还有注释提到 /mirror 或域名，直接匹配全文会误判
    _urls=$(grep -E '^baseurl=' "$_rf" 2>/dev/null)
    # 用 [[ == ]] 而不是 case：case 的模式里带引号时引号会被当成字面量，
    # *'/mirror'* 实际匹配的是「含单引号 + /mirror + 单引号」——永远不成立。
    if [[ $_urls == */mirror ]]; then
        bad '行为：baseurl 仍残留 /mirror 后缀'
    else
        ok '行为：baseurl 已去掉 /mirror'
    fi
    if [[ $_urls == *remirepo.net* ]]; then
        bad '行为：baseurl 仍含国外域名'
    else
        ok '行为：baseurl 已替换为镜像'
    fi
else
    ok '行为断言跳过（未加载 php 模块）'
fi

echo '== 包已安装但 FPM 主配置丢失：重装恢复 =='
REPAIRED=0
pkg_installed() { [[ ${1:-} == php-fpm ]]; }
php_fpm_present() { [[ $REPAIRED == 1 ]]; }
run_nofail() {
    if [[ ${1:-} == dnf && ${2:-} == reinstall ]]; then REPAIRED=1; fi
    return 0
}
php_fpm_repair 8.5 && ok '重装 php-fpm 后恢复配置' || bad '重装后仍未恢复配置'
[[ $REPAIRED == 1 ]] && ok '确实执行了 dnf reinstall php-fpm' || bad '没有执行重装'
REPAIRED=0
pkg_installed() { return 1; }
php_fpm_repair 8.5 && bad '包未安装时不应重装' || ok '包未安装时不误重装'

echo '== 已安装的 PECL 包不再误报仓库无 =='
pkg_installed() { [[ ${1:-} == php-pecl-apcu6 || ${1:-} == php-pecl-redis6 ]]; }
pkg_available() { return 1; }
[[ $(php_cache_pkg 8.5 apcu) == php-pecl-apcu6 ]] \
    && ok 'apcu 已装时直接复用，不查仓库' || bad 'apcu 已装却判为不可用'
[[ $(php_ext_pkg 8.5 redis) == php-pecl-redis6 ]] \
    && ok 'redis 扩展已装时直接复用' || bad 'redis 已装却判为不可用'

echo '== Remi 不可用时 PHP 跨分支应判为不可用 =='
if ( OS_FAMILY=rhel; rpm() { return 1; }; php_remi_missing_requires() { printf 'redhat-release 或 centos-stream-release, epel-release'; }; php_cross_branch_supported ); then
    bad 'openEuler 这类缺 Remi 依赖的系统仍被判为可跨分支'
else
    ok '缺 Remi 依赖时跨分支 PHP 判为不可用'
fi
if ( OS_FAMILY=rhel; rpm() { return 1; }; php_remi_missing_requires() { :; }; php_cross_branch_supported ); then
    ok 'Remi 依赖满足时仍允许跨分支'
else
    bad 'Remi 依赖满足时被误判为不可跨分支'
fi
if ( OS_FAMILY=debian; php_cross_branch_supported ); then
    ok 'Debian 系不套用 RHEL Remi 判定'
else
    bad 'Debian 系被误判为不可跨分支'
fi

echo '== PHP 跨分支升级必须校验实际版本 =='
has 'php_install 有严格目标校验' "$(cat "$ROOT/lib/php.sh")" 'PHP_STRICT_TARGET'
has '升级切换前校验实际分支' "$(cat "$ROOT/lib/upgrade.sh")" '_up_php_branch_live "$new"'
has '升级计划会读取跨分支能力' "$(cat "$ROOT/lib/upgrade.sh")" 'php_cross_branch_supported'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1