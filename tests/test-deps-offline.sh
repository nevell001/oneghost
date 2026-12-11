#!/usr/bin/env bash
# ===========================================================================
# 离线回归：依赖安装层（不需要 root、不联网、不改本机）
# ---------------------------------------------------------------------------
# 用桩程序模拟一台 RHEL（dnf + rpm）主机，验证 6 条容易回归的行为：
#   1. pkgconfig 这类「虚拟提供」包名不会被误判为缺失
#   2. 包名按发行版多候选回落（pcre2-devel → pcre-devel 等）
#   3. 整批安装失败后能降级为逐个安装，不把全部依赖一起拖死
#   4. 必需依赖装不上 → 中止（exit 1），并回显真实报错
#   5. 可选依赖装不上 → 只告警（exit 0），主流程继续
#   6. 严格安装（数据库等）失败时回显报错
# 用法：bash tests/test-deps-offline.sh   （最后会打印 PASS/FAIL 汇总）
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

OG_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/common.sh"
[[ -f $OG_LIB ]] || { echo "找不到 $OG_LIB" >&2; exit 1; }

PKG_MGR=dnf
DRY_RUN=0
ASSUME_YES=1
LOG_LEVEL=INFO
MIRROR_PROFILE=off
MIRROR_OS_REPOS=yes

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
# 断言：命令输出里必须包含某串
has()  { case $3 in *"$2"*) ok "$1" ;; *) bad "$1（未出现：$2）" ;; esac; }
hasnt(){ case $3 in *"$2"*) bad "$1（不应出现：$2）" ;; *) ok "$1" ;; esac; }

# --- 桩：rpm（只认 --whatprovides，模拟 RHEL 的虚拟提供） -------------------
rpm() {
    case "$*" in
        '-q --whatprovides pkgconfig') return 0 ;;   # 由 pkgconf-pkg-config 提供
        *) return 1 ;;
    esac
}

# --- 桩：dnf ---------------------------------------------------------------
: "${FAKE_DNF_FAIL:=}"
dnf() {
    local mode=$1; shift
    [[ $mode == install ]] || return 0
    [[ ${1:-} == -y ]] && shift
    local p
    for p in "$@"; do
        if [[ " $FAKE_DNF_FAIL " == *" $p "* ]]; then
            printf 'Error: Unable to find a match: %s\n' "$p" >&2
            printf 'Last metadata expiration check: 0:12:31 ago.\n' >&2
            return 1
        fi
    done
    return 0
}

# shellcheck disable=SC1091
. "$OG_LIB"
OG_LOG=$(mktemp "${TMPDIR:-/tmp}/ws-test-log.XXXXXX")   # common.sh 顶部会重置它
# common.sh 还会把 PKG_MGR / OS_FAMILY 重置为空。桩模拟的是 RHEL，这两个值
# 必须在 source 之后再指定；否则测试机若是 Debian，ensure_os 会走 apt 分支，
# 断言结果取决于宿主发行版。
PKG_MGR=dnf
OS_FAMILY=rhel

# 末尾的 need_cmd 复核要求这些二进制存在；开发机可能没有，用桩顶上
STUB_BIN=$(mktemp -d "${TMPDIR:-/tmp}/ws-test-bin.XXXXXX")
for c in curl tar make gcc openssl wget; do
    printf '#!/bin/sh\nexit 0\n' > "$STUB_BIN/$c"; chmod +x "$STUB_BIN/$c"
done
PATH="$STUB_BIN:$PATH"

# Windows / 无 root 环境写不了 /usr/include，用状态文件替代「装上了什么」。
# 注意：必须在「虚拟提供」「包名映射」两组断言之后再覆盖，否则会把真实判定
# 替换掉，测不到 pkg_installed 的 --whatprovides 逻辑。
INSTALLED=$(mktemp "${TMPDIR:-/tmp}/ws-test-inst.XXXXXX")
use_state_stub() {
    dep_satisfied() { grep -qxF "$1" "$INSTALLED"; }
    pkg_install_one() {
        local logical=$1 cand rc
        for cand in $(pkg_candidates "$logical"); do
            rc=0
            _ws_run_capture pkg_install_raw "$cand" || rc=$?
            if (( rc == 0 )); then
                printf '%s\n' "$logical" >> "$INSTALLED"
                return 0
            fi
        done
        return 1
    }
}

echo '== 1) 虚拟提供包名 =='
out=$(pkg_candidates pkgconfig)
has 'pkgconfig 优先映射到 pkgconf-pkg-config' 'pkgconf-pkg-config' "$out"
if dep_satisfied pkgconfig; then ok 'pkgconfig 判为已装（不再重复安装）'; else bad 'pkgconfig 仍被判缺失'; fi

echo '== 2) 包名多候选 =='
has 'pcre-devel 有 pcre2-devel 候选' 'pcre2-devel' "$(pkg_candidates pcre-devel)"
has 'pcre-devel 回落 pcre-devel'     'pcre-devel'   "$(pkg_candidates pcre-devel)"
has 'ssl-devel → openssl-devel'      'openssl-devel' "$(pkg_candidates ssl-devel)"
has 'cron → cronie'                  'cronie'       "$(pkg_candidates cron)"

echo '== 3) 整批失败 → 逐个降级 =='
use_state_stub
: > "$INSTALLED"
FAKE_DNF_FAIL='pcre2-devel'
out=$( (ensure_base_deps nginx) 2>&1 ); rc=$?
[[ $rc -eq 0 ]] && ok '降级后可继续（exit 0）' || bad "降级后仍失败（exit $rc）"
if grep -qxF pcre-devel "$INSTALLED"; then ok 'pcre2-devel 缺失时回落到 pcre-devel'; else bad '未回落到 pcre-devel'; fi

echo '== 4) 必需依赖失败 → 中止并回显报错 =='
: > "$INSTALLED"
FAKE_DNF_FAIL='pcre2-devel make gcc'
out=$( (ensure_base_deps nginx) 2>&1 ); rc=$?
[[ $rc -eq 1 ]] && ok '中止（exit 1）' || bad "退出码应为 1，实为 $rc"
has '回显真实报错' 'Unable to find a match: make' "$out"
has '给出处理建议' 'dnf repolist' "$out"

echo '== 5) 可选依赖失败 → 只告警 =='
: > "$INSTALLED"
FAKE_DNF_FAIL='socat logrotate'
out=$( (ensure_base_deps nginx) 2>&1 ); rc=$?
[[ $rc -eq 0 ]] && ok '不中止（exit 0）' || bad "不应中止，实为 exit $rc"
has '明确说明是可选项' '可选依赖未装上' "$out"
has 'logrotate 属于可选依赖（装不上只告警）' 'logrotate' "$out"

echo '== 6) 严格安装失败 → 回显报错 =='
FAKE_DNF_FAIL='mysql-community-server'
out=$( (pkg_install mysql-community-server) 2>&1 ); rc=$?
[[ $rc -eq 1 ]] && ok '中止（exit 1）' || bad "退出码应为 1，实为 $rc"
has '先报命令再报输出' '软件包安装失败' "$out"
has '包含真实输出' 'Unable to find a match: mysql-community-server' "$out"

# 组件清单在向导 / --with 里是逗号分隔（nginx,php），这里按空格匹配 nginx。
# 曾经漏了归一化，导致「需要编译 Nginx」被判否，libpcre2-dev 等编译依赖整档
# 被跳过，最后在 ./configure 才报 the HTTP rewrite module requires the PCRE library。
echo '== 7) 逗号分隔的组件清单不能漏装编译依赖 =='
: > "$INSTALLED"
FAKE_DNF_FAIL=''
out=$( (ensure_base_deps 'nginx,php') 2>&1 ); rc=$?
[[ $rc -eq 0 ]] && ok '显式逗号清单：安装过程不中止' || bad "退出码应为 0，实为 $rc"
for dep in pcre-devel zlib-devel ssl-devel; do
    if grep -qxF "$dep" "$INSTALLED"; then ok "逗号清单也装了 $dep"; else bad "逗号清单漏装 $dep（编译依赖整档被跳过）"; fi
done

echo '== 8) 向导写入的 OPT[components] 同样是逗号 =='
: > "$INSTALLED"
out=$( (declare -A OPT=(); OPT[components]='nginx,php'
         opt() { printf '%s' "${OPT[$1]-}"; }
         ensure_base_deps) 2>&1 ); rc=$?
[[ $rc -eq 0 ]] && ok '从 OPT 读取时不中止' || bad "退出码应为 0，实为 $rc"
if grep -qxF zlib-devel "$INSTALLED"; then ok 'OPT 逗号清单也装上 zlib-devel'; else bad 'OPT 逗号清单漏装 zlib-devel'; fi

rm -f "$OG_LOG" "$INSTALLED" 2>/dev/null
rm -rf "$STUB_BIN" 2>/dev/null

printf '\n===== 汇总：%d passed, %d failed =====\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
