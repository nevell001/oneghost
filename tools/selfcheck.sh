#!/usr/bin/env bash
# ===========================================================================
# OneGhost 一键自检（上生产前在目标机或容器里跑这一条就够）
# ---------------------------------------------------------------------------
# 用法：
#   bash tools/selfcheck.sh                 # 全量：bash -n + 依次跑 tests/*.sh
#   bash tools/selfcheck.sh --list          # 只列出会执行的检查/测试，不执行
#   bash tools/selfcheck.sh --fast          # 跳过最耗时的脚本（见 SLOW_TESTS）
#   bash tools/selfcheck.sh --stop-on-fail  # 首个失败即停
#
# 行为约定：
#   * 顺序：先对 oneghost / lib/*.sh / tools/*.sh / tests/*.sh 做 bash -n，
#     再按文件名顺序执行 tests/*.sh（每个用当前 bash，工作目录固定为仓库根）。
#   * 汇总：每个脚本的 PASS/FAIL 行、解析出的断言数、耗时；全部通过 exit 0，
#     任一失败 exit 1。
#   * 环境隔离：执行每个测试前统一清掉 COLUMNS / OG_PROGRESS_WIDTH /
#     OG_ASCII_BAR / OG_TRACE / OG_NO_PROGRESS / NO_COLOR，理由见 run_test 注释。
#   * 不做 sudo、不联网、不写系统目录；只有 mktemp 临时目录，退出时自动清理。
#   * 非 Linux 或 bash < 4.2 仍会继续跑（测试本身要求 bash 4.2+），只给 WARN。
#   * 可用环境变量：
#       OG_SELFCHECK_TEST_TIMEOUT  单个测试超时秒数（默认 900，0 = 不超时）
#       TMPDIR                     临时目录位置（默认 /tmp）
# ===========================================================================
# 解释器守卫（POSIX 语法，位于所有 bash 特性之前）
if [ -z "${BASH_VERSION:-}" ]; then
    if [ -r "$0" ] && command -v bash >/dev/null 2>&1 \
       && [ "${ONEGHOST_REEXEC:-}" != "$0" ]; then
        export ONEGHOST_REEXEC="$0"
        exec bash "$0" "$@"
    fi
    printf '%s\n' '[FAIL] selfcheck 只能用 bash 运行：bash tools/selfcheck.sh' >&2
    exit 1
fi

set -uo pipefail
# 测试会创建临时配置 / 模块文件；目标机常是 umask 002（Debian 默认），
# 664 会触发 OneGhost 的组/其他可写安全守卫，造成“测试自身被守卫拦住”的假失败。
# 自检统一用 022，测试对权限有专门断言时会自行 chmod。
umask 022

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" 2>/dev/null || { printf '[FAIL] 无法进入仓库根目录：%s\n' "$ROOT" >&2; exit 1; }

LIST=0
FAST=0
STOP_ON_FAIL=0

# --fast 跳过的耗时脚本（名字含下列关键字即跳过；与 tests/ 实际文件对应）
SLOW_PATTERNS=(test-db-unit test-db-root-password test-preflight-db)

usage() {
    cat <<'EOF'
OneGhost 一键自检：bash -n 全量语法检查 + 依次运行 tests/*.sh + 汇总

用法: bash tools/selfcheck.sh [选项]

选项:
  --list            只列出会执行的语法检查与测试，不执行任何东西
  --fast            跳过最耗时的测试（test-db-unit / test-db-root-password /
                    test-preflight-db），输出里会明确列出跳过项
  --stop-on-fail    语法检查或测试首个失败即停止
  -h, --help        显示本帮助

说明:
  * 只读、不联网、不写系统目录；临时文件用 mktemp，退出时清理。
  * 目标机首次部署前建议至少跑一遍：bash tools/selfcheck.sh
  * 单个测试超时可用 OG_SELFCHECK_TEST_TIMEOUT=秒数 调整（默认 900，0=不超时）。
EOF
}

while (($#)); do
    case $1 in
        --list)         LIST=1; shift ;;
        --fast)         FAST=1; shift ;;
        --stop-on-fail) STOP_ON_FAIL=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        *)
            printf '[FAIL] 未知参数：%s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

BASH_VER="bash ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}.${BASH_VERSINFO[2]}（${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}）"
UNAME_S="$(uname -s 2>/dev/null || printf '?')"
UNAME_M="$(uname -m 2>/dev/null || printf '?')"

# ---------------------------------------------------------------------------
# 收集待检查文件
# ---------------------------------------------------------------------------
SYNTAX_FILES=()
[[ -f oneghost ]] && SYNTAX_FILES+=("oneghost")
for f in lib/*.sh tools/*.sh tests/*.sh; do
    [[ -f $f ]] && SYNTAX_FILES+=("$f")
done

TESTS=()
for f in tests/*.sh; do
    [[ -f $f ]] && TESTS+=("$f")
done

TEST_TIMEOUT="${OG_SELFCHECK_TEST_TIMEOUT:-900}"
[[ $TEST_TIMEOUT =~ ^[0-9]+$ ]] || TEST_TIMEOUT=900
HAS_TIMEOUT=0
command -v timeout >/dev/null 2>&1 && HAS_TIMEOUT=1

is_slow() {
    local base=${1##*/}
    base=${base%.sh}
    local p
    for p in "${SLOW_PATTERNS[@]}"; do
        case $base in *"$p"*) return 0 ;; esac
    done
    return 1
}

# 统一执行一个测试脚本并做环境隔离：
#   progress 引擎会尊重导出的 COLUMNS / WS_* 等变量，而旧测试（如 test-db-unit）
#   假设「非终端宽度未知」。CI 里如果导出了 COLUMNS=40 之类的值，同一份代码
#   会多出 6 条假失败（已复现：COLUMNS=40 bash tests/test-db-unit-offline.sh）。
#   所以这里显式清掉这些变量，保证「本机 / CI / 容器」结果一致。
run_test() {
    local t=$1 out=$2
    local -a unset_env=(-u COLUMNS -u OG_PROGRESS_WIDTH -u OG_ASCII_BAR
                        -u OG_TRACE -u OG_NO_PROGRESS -u NO_COLOR)
    # stdin 接 /dev/null：测试脚本绝不能继承终端的 stdin。
    # 不重定向时，任何 read / confirm / [[ -t 0 ]] 判断都会命中真实终端，
    # 表现为「卡住等输入」（实测 openEuler 真机上自检跑 963s）。
    # OG_NONINTERACTIVE 只能挡住显式检查该变量的地方，
    # 根治办法是让测试根本没有可读的 stdin。
    if (( HAS_TIMEOUT )) && (( TEST_TIMEOUT > 0 )); then
        timeout "$TEST_TIMEOUT" env "${unset_env[@]}" bash "$t" </dev/null >"$out" 2>&1
    else
        env "${unset_env[@]}" bash "$t" </dev/null >"$out" 2>&1
    fi
}

# ---------------------------------------------------------------------------
# --list：只列计划
# ---------------------------------------------------------------------------
if (( LIST )); then
    printf '===== OneGhost 自检计划（只列不执行）=====\n'
    printf '  仓库目录 : %s\n' "$ROOT"
    printf '  解释器   : %s\n' "$BASH_VER"
    printf '  平台     : %s / %s\n' "$UNAME_S" "$UNAME_M"
    if [[ $UNAME_S != Linux ]]; then
        printf '  [WARN] 当前不是 Linux：测试本身要求 Linux + bash 4.2+，结果仅供参考\n'
    fi
    if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 2) )); then
        printf '  [WARN] %s 低于测试要求的 bash 4.2\n' "$BASH_VER"
    fi

    printf '\n  [语法检查] bash -n（%d 个文件）\n' "${#SYNTAX_FILES[@]}"
    for f in "${SYNTAX_FILES[@]}"; do printf '    - %s\n' "$f"; done

    printf '\n  [离线测试] 顺序执行 tests/*.sh（共 %d 个）\n' "${#TESTS[@]}"
    for f in "${TESTS[@]}"; do
        if (( FAST )) && is_slow "$f"; then
            printf '    - %s  [--fast 跳过]\n' "$f"
        else
            printf '    - %s\n' "$f"
        fi
    done
    if (( FAST )); then
        printf '\n  --fast 跳过的耗时脚本：%s\n' "${SLOW_PATTERNS[*]}"
    fi
    printf '\n  全部通过 exit 0，任一失败 exit 1。\n'
    exit 0
fi

# ---------------------------------------------------------------------------
# 运行准备
# ---------------------------------------------------------------------------
TMP="$(mktemp -d "${TMPDIR:-/tmp}/oneghost-selfcheck.XXXXXX" 2>/dev/null)" || {
    printf '[FAIL] 无法创建临时目录（TMPDIR=%s）\n' "${TMPDIR:-/tmp}" >&2
    exit 1
}
cleanup() { rm -rf -- "$TMP" 2>/dev/null || true; }
# 只在真正退出时清理；不要在 INT/TERM 里直接 rm 后继续跑。
# 否则 Ctrl-C 一次会把 $TMP 删掉，后面每个测试写日志都失败，
# 输出成片的「没有那个文件或目录」假失败（2026-12-12 实测）。
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

START=$SECONDS
SYN_PASS=0
SYN_FAIL=0
TEST_PASS=0
TEST_FAIL=0
TEST_SKIP=0
ASSERT_PASS=0
ASSERT_FAIL=0
FAILED_NAMES=()
SKIPPED_NAMES=()
WARN_N=0

warn() { WARN_N=$((WARN_N + 1)); printf '[WARN] %s\n' "$*"; }

# 从测试输出里解析断言数；输出 "通过数 失败数"（解析不到用 ?）
parse_counts() {
    local f=$1 p='' n=''
    p=$(grep -oE 'PASS=[0-9]+' "$f" 2>/dev/null | tail -n1 | cut -d= -f2) || true
    n=$(grep -oE 'FAIL=[0-9]+' "$f" 2>/dev/null | tail -n1 | cut -d= -f2) || true
    if [[ -z $p ]]; then
        p=$(grep -oE '[0-9]+ passed' "$f" 2>/dev/null | tail -n1 | grep -oE '^[0-9]+') || true
    fi
    if [[ -z $p ]]; then
        p=$(grep -oE '通过[[:space:]]*[0-9]+' "$f" 2>/dev/null | tail -n1 | grep -oE '[0-9]+') || true
    fi
    if [[ -z $p ]]; then
        p=$(grep -oE '[0-9]+[[:space:]]*通过' "$f" 2>/dev/null | tail -n1 | grep -oE '^[0-9]+') || true
    fi
    if [[ -z $n ]]; then
        n=$(grep -oE '[0-9]+ failed' "$f" 2>/dev/null | tail -n1 | grep -oE '^[0-9]+') || true
    fi
    if [[ -z $n ]]; then
        n=$(grep -oE '失败[[:space:]]*[0-9]+' "$f" 2>/dev/null | tail -n1 | grep -oE '[0-9]+') || true
    fi
    if [[ -z $n ]]; then
        n=$(grep -oE '[0-9]+[[:space:]]*失败' "$f" 2>/dev/null | tail -n1 | grep -oE '^[0-9]+') || true
    fi
    printf '%s %s' "${p:-?}" "${n:-?}"
}

# ---------------------------------------------------------------------------
# 1) 语法检查
# ---------------------------------------------------------------------------
printf '===== OneGhost 一键自检 =====\n'
printf '  仓库目录 : %s\n' "$ROOT"
printf '  解释器   : %s\n' "$BASH_VER"
printf '  平台     : %s / %s\n' "$UNAME_S" "$UNAME_M"
printf '  临时目录 : %s\n' "$TMP"
if [[ $UNAME_S != Linux ]]; then
    warn "当前不是 Linux（$UNAME_S）：测试本身要求 Linux，结果仅供参考"
fi
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 2) )); then
    warn "$BASH_VER 低于测试要求的 bash 4.2（关联数组 / declare -g 等会失败）"
fi

printf '\n----- [1/2] 语法检查：bash -n（%d 个文件）-----\n' "${#SYNTAX_FILES[@]}"
if ((${#SYNTAX_FILES[@]} == 0)); then
    printf '[FAIL] 没有找到任何 .sh 文件（工作目录：%s）\n' "$ROOT"
    exit 1
fi
for f in "${SYNTAX_FILES[@]}"; do
    err="$TMP/syntax.err"
    if bash -n "$f" 2>"$err"; then
        SYN_PASS=$((SYN_PASS + 1))
        printf '  [PASS] %s\n' "$f"
    else
        SYN_FAIL=$((SYN_FAIL + 1))
        FAILED_NAMES+=("$f")
        printf '  [FAIL] %s\n' "$f"
        sed -e 's/^/         /' "$err" | head -n 5
        (( STOP_ON_FAIL )) && break
    fi
done

# ---------------------------------------------------------------------------
# 2) 离线测试
# ---------------------------------------------------------------------------
printf '\n----- [2/2] 离线测试：tests/*.sh（%d 个）-----\n' "${#TESTS[@]}"
if ((${#TESTS[@]} == 0)); then
    printf '  [WARN] tests/ 下没有可执行测试脚本\n'
else
    idx=0
    for t in "${TESTS[@]}"; do
        idx=$((idx + 1))
        base=${t##*/}
        if (( FAST )) && is_slow "$t"; then
            TEST_SKIP=$((TEST_SKIP + 1))
            SKIPPED_NAMES+=("$t")
            printf '  [SKIP] %s（--fast 跳过耗时脚本）\n' "$t"
            continue
        fi
        out="$TMP/${idx}-${base}.log"
        rc=0
        t0=$SECONDS
        run_test "$t" "$out" || rc=$?
        dt=$((SECONDS - t0))
        read -r a_pass a_fail <<<"$(parse_counts "$out")"
        # 测试自己报 FAIL>0 但退出码却是 0，也按失败处理（测试本身写坏了）
        if (( rc == 0 )) && [[ $a_fail =~ ^[0-9]+$ ]] && (( a_fail > 0 )); then
            rc=1
            printf '  [WARN] %s 报告 %s 项失败却以 0 退出，按失败处理\n' "$t" "$a_fail" >&2
        fi
        if (( rc == 0 )); then
            TEST_PASS=$((TEST_PASS + 1))
            printf '  [PASS] %-44s 断言 %s/%s  用时 %ss\n' "$t" "$a_pass" "$a_fail" "$dt"
        else
            TEST_FAIL=$((TEST_FAIL + 1))
            FAILED_NAMES+=("$t")
            printf '  [FAIL] %-44s 退出码 %s  断言 %s/%s  用时 %ss\n' "$t" "$rc" "$a_pass" "$a_fail" "$dt"
            if (( rc == 124 )); then
                printf '         超时（>%ss）：可用 OG_SELFCHECK_TEST_TIMEOUT=0 关闭超时后重试\n' "$TEST_TIMEOUT"
            fi
            printf '         最近失败行：\n'
            grep -aE 'FAIL|失败|错误|Error|error' "$out" 2>/dev/null | tail -n 10 | sed -e 's/^/           /' || true
            printf '         输出末尾 10 行（完整输出可单独运行该脚本查看）：\n'
            tail -n 10 "$out" 2>/dev/null | sed -e 's/^/           /' || true
            if (( STOP_ON_FAIL )); then
                printf '  [--stop-on-fail] 首个失败即停\n'
                break
            fi
        fi
        [[ $a_pass =~ ^[0-9]+$ ]] && ASSERT_PASS=$((ASSERT_PASS + a_pass))
        [[ $a_fail =~ ^[0-9]+$ ]] && ASSERT_FAIL=$((ASSERT_FAIL + a_fail))
    done
fi

# ---------------------------------------------------------------------------
# 汇总
# ---------------------------------------------------------------------------
SPENT=$((SECONDS - START))
printf '\n===== 自检汇总 =====\n'
printf '  bash        : %s\n' "$BASH_VER"
printf '  工作目录    : %s\n' "$ROOT"
printf '  平台        : %s / %s\n' "$UNAME_S" "$UNAME_M"
printf '  语法检查    : 通过 %d / 失败 %d（共 %d 个文件）\n' \
    "$SYN_PASS" "$SYN_FAIL" "${#SYNTAX_FILES[@]}"
printf '  离线测试    : 通过 %d / 失败 %d / 跳过 %d（共 %d 个脚本）\n' \
    "$TEST_PASS" "$TEST_FAIL" "$TEST_SKIP" "${#TESTS[@]}"
if (( ASSERT_PASS + ASSERT_FAIL > 0 )); then
    printf '  断言        : 通过 %d / 失败 %d\n' "$ASSERT_PASS" "$ASSERT_FAIL"
fi
printf '  提醒        : %d 项\n' "$WARN_N"
(( TEST_SKIP > 0 )) && printf '  跳过项      : %s\n' "${SKIPPED_NAMES[*]}"
printf '  总耗时      : %ss\n' "$SPENT"

if (( SYN_FAIL + TEST_FAIL > 0 )); then
    printf '\n  失败项       : %s\n' "${FAILED_NAMES[*]}"
    printf '  结论         : [FAIL] 存在失败，修好后再上生产（单跑上面的脚本可看完整输出）\n'
    exit 1
fi
printf '\n  结论         : [PASS] 语法检查与全部离线测试通过\n'
exit 0
