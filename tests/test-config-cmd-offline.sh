#!/usr/bin/env bash
# 离线回归：config 子命令（show / check / init / get / path）与 bash 补全
# ---------------------------------------------------------------------------
# 约束：不联网、不需要 root、不在仓库内创建任何文件（临时文件全部放 mktemp）。
#
# 覆盖：
#   1) source 仓库 config/*.conf 后，config show 文本包含关键默认值与来源列；
#   2) config show --json 形状合法、值正确转义、无裸控制字符；
#   3) config show --shell 可被 bash source 并还原变量（含单引号转义）；
#   4) config check 对仓库自带配置通过；语法错误 / 非法行 / 非法枚举 / 相对路径 /
#      宽松权限能被点名（权限只 WARN，不判失败）；
#   5) config init 到 mktemp 目录：文件 600、二次执行不带 --force 失败、带 --force 成功；
#      默认目标为 ./oneghost.local（在临时 cwd 里验证，不污染仓库）；
#   6) config get 已知键返回值、未知键 exit 1；
#   7) config path 列出默认配置路径；
#   8) 只读动作前后不写仓库；补全脚本可 source 且补全动作/组件/镜像档位生效。
#
# 用法：bash tests/test-config-cmd-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# 公共库提供 OG_ROOT / OG_CONFIG_DIR / log_*；模块本身不强依赖 common.sh，
# 这里按 Lead 的真实加载顺序（common.sh → 配置文件 → config_cmd.sh）验证。
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
CONFIG_FILE="$ROOT/config/versions.conf"
# shellcheck disable=SC1090
. "$ROOT/lib/config_cmd.sh"

# 手工 source 仓库默认配置（等价于 Lead 在 dispatch config 之前做的事）。
# shellcheck disable=SC1090
. "$CONFIG_FILE"
[[ -f $ROOT/config/notify.conf ]] && . "$ROOT/config/notify.conf"
[[ -f $ROOT/config/mirrors.conf ]] && . "$ROOT/config/mirrors.conf"
[[ -f $ROOT/config/runtimes.conf ]] && . "$ROOT/config/runtimes.conf"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-config.XXXXXX") || {
    printf '  [FAIL] mktemp 失败\n'
    exit 1
}
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
ERRF="$TMP/.stderr"
: > "$ERRF"

LAST_OUT=''
LAST_ERR=''
LAST_RC=0
# 直接调用函数并分离 stdout / stderr，同时记录退出码。
run() {
    LAST_OUT=$("$@" 2>"$ERRF")
    LAST_RC=$?
    LAST_ERR=$(cat "$ERRF" 2>/dev/null)
}
# 在指定 cwd 里执行（用于验证 config init 的默认目标 ./oneghost.local）。
run_in() {
    local dir=$1
    shift
    LAST_OUT=$( ( cd "$dir" && "$@" ) 2>"$ERRF")
    LAST_RC=$?
    LAST_ERR=$(cat "$ERRF" 2>/dev/null)
}
expect_rc() {
    local label=$1 want=$2
    if [[ $LAST_RC -eq $want ]]; then
        ok "$label"
    else
        bad "$label（期望退出码 $want，实际 $LAST_RC；输出：${LAST_OUT}；stderr：${LAST_ERR}）"
    fi
}
# 断言 stdout 含固定字符串
has() {
    if grep -qF -- "$2" <<<"${LAST_OUT:-}"; then
        ok "$1"
    else
        bad "$1（stdout 未包含：$2；实际：${LAST_OUT}）"
    fi
}
# 断言 stdout 不含固定字符串
hasnt() {
    if grep -qF -- "$2" <<<"${LAST_OUT:-}"; then
        bad "$1（stdout 不应包含：$2）"
    else
        ok "$1"
    fi
}
# 断言 stderr 含固定字符串
has_err() {
    if grep -qF -- "$2" <<<"${LAST_ERR:-}"; then
        ok "$1"
    else
        bad "$1（stderr 未包含：$2；实际：${LAST_ERR}）"
    fi
}
eq() {
    local label=$1 want=$2 got=$3
    if [[ $want == "$got" ]]; then
        ok "$label"
    else
        bad "$label（期望：$want；实际：$got）"
    fi
}
file_mode() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null || printf '?'
}

echo '== 0) 三个交付文件语法 + 补全脚本可 source =='
for f in lib/config_cmd.sh tools/oneghost-completion.bash tests/test-config-cmd-offline.sh; do
    if bash -n "$ROOT/$f" 2>"$ERRF"; then
        ok "bash -n $f"
    else
        bad "bash -n $f：$(cat "$ERRF")"
    fi
done
if ( . "$ROOT/tools/oneghost-completion.bash" ) 2>"$ERRF"; then
    ok 'source tools/oneghost-completion.bash 不报错'
else
    bad "source tools/oneghost-completion.bash 报错：$(cat "$ERRF")"
fi
# shellcheck disable=SC1091
. "$ROOT/tools/oneghost-completion.bash"
if [[ $(type -t _oneghost_complete) == function ]]; then
    ok '补全函数 _oneghost_complete 已定义'
else
    bad '补全函数 _oneghost_complete 未定义'
fi

# 补全结果断言：避免在空数组上展开 ${arr[@]}（bash 4.2 + set -u 的兼容写法）
comp_has() {
    local want=$1 c
    ((${#COMPREPLY[@]})) || return 1
    for c in "${COMPREPLY[@]}"; do
        [[ $c == "$want" ]] && return 0
    done
    return 1
}
comp_dump() {
    local c
    if ((${#COMPREPLY[@]} == 0)); then
        printf '(空)'
        return 0
    fi
    printf '%s ' "${COMPREPLY[@]}"
}

# 一级动作补全
COMP_WORDS=(oneghost '')
COMP_CWORD=1
COMPREPLY=()
_oneghost_complete
if comp_has install && comp_has config; then
    ok '动作补全包含 install / config'
else
    bad "动作补全结果异常：$(comp_dump)"
fi
# config 子命令补全
COMP_WORDS=(oneghost config '')
COMP_CWORD=2
COMPREPLY=()
_oneghost_complete
if comp_has show && comp_has check && comp_has get; then
    ok 'config 子命令补全包含 show / check / get'
else
    bad "config 子命令补全结果异常：$(comp_dump)"
fi
# --with 组件补全
COMP_WORDS=(oneghost install --with '')
COMP_CWORD=3
COMPREPLY=()
_oneghost_complete
if comp_has nginx && comp_has mariadb; then
    ok '--with 补全包含默认组件（nginx / mariadb）'
else
    bad "--with 补全结果异常：$(comp_dump)"
fi
# --mirror 档位补全
COMP_WORDS=(oneghost --mirror '')
COMP_CWORD=2
COMPREPLY=()
_oneghost_complete
if comp_has off && comp_has cn && comp_has auto; then
    ok '--mirror 补全包含 off / cn / auto'
else
    bad "--mirror 补全结果异常：$(comp_dump)"
fi
# config get <TAB>：从 config/*.conf 提取键名
COMP_WORDS=(oneghost config get 'NGINX')
COMP_CWORD=3
COMPREPLY=()
_oneghost_complete
if comp_has NGINX_VERSION_DEFAULT; then
    ok 'config get 补全配置文件里的键名'
else
    bad "config get 补全结果异常：$(comp_dump)"
fi

echo '== 1) config show：文本表格与关键默认值 =='
run config_cmd_main show
expect_rc 'show 退出码 0' 0
has '包含表头「有效值」' '有效值'
has '包含表头「来源」' '来源'
has '包含分组「网络与镜像」' '网络与镜像'
has '包含分组「版本」' '版本'
has '包含分组「目录」' '目录'
has '包含分组「运行身份与参数」' '运行身份与参数'
has '包含分组「HTTPS」' 'HTTPS'
has '包含分组「通知」' '通知'
has '显示 NGINX_VERSION_DEFAULT 键' 'NGINX_VERSION_DEFAULT'
if [[ -n ${NGINX_VERSION_DEFAULT:-} ]]; then
    has "显示 Nginx 默认版本 $NGINX_VERSION_DEFAULT" "$NGINX_VERSION_DEFAULT"
else
    bad 'NGINX_VERSION_DEFAULT 为空（config/versions.conf 未提供默认值？）'
fi
has '显示 MIRROR_PROFILE 键' 'MIRROR_PROFILE'
if [[ -n ${MIRROR_PROFILE:-} ]]; then
    has "显示镜像档位 $MIRROR_PROFILE" "$MIRROR_PROFILE"
else
    bad 'MIRROR_PROFILE 为空（config/mirrors.conf 未提供默认值？）'
fi
has '显示 RUNTIME_PREFIX 键（可为空值）' 'RUNTIME_PREFIX'
has '仓库默认来源标为 default' 'default'
has '显示主配置路径' "$CONFIG_FILE"

echo '== 2) config show --json：形状 / 转义 / 无裸控制字符 =='
# 构造含双引号、反斜杠、换行、制表符的值，验证 JSON 转义。
ACME_EMAIL=$'a"b\\c\nd\te'
run config_cmd_main show --json
expect_rc 'show --json 退出码 0' 0
case ${LAST_OUT:-} in
    \{*) ok 'JSON 以 { 开头' ;;
    *) bad "JSON 未以 { 开头：${LAST_OUT:0:80}" ;;
esac
case ${LAST_OUT:-} in
    *\}) ok 'JSON 以 } 结尾' ;;
    *) bad "JSON 未以 } 结尾：${LAST_OUT: -80}" ;;
esac
has 'JSON 含 config_file 字段' '"config_file"'
has 'JSON 含 items 数组' '"items":['
has 'JSON 含键值对 key' '"key":"NGINX_VERSION_DEFAULT"'
has 'JSON 含正确版本值' "\"value\":\"$NGINX_VERSION_DEFAULT\""
has 'JSON 含来源字段' '"source":'
has 'JSON 含分组字段' '"group":"网络与镜像"'
has 'JSON 值中的双引号已转义' 'a\"b'
has 'JSON 值中的反斜杠已转义' 'a\"b\\c'
has 'JSON 值中的换行已转义' '\n'
has 'JSON 值中的制表符已转义' '\t'
# 结构化：key / value / source / group 数量一致，且等于已知配置项总数
n_key=$(grep -o '"key":' <<<"${LAST_OUT:-}" | wc -l)
n_val=$(grep -o '"value":' <<<"${LAST_OUT:-}" | wc -l)
n_src=$(grep -o '"source":' <<<"${LAST_OUT:-}" | wc -l)
n_grp=$(grep -o '"group":' <<<"${LAST_OUT:-}" | wc -l)
if [[ $n_key -eq $n_val && $n_key -eq $n_src && $n_key -eq $n_grp && $n_key -eq 143 ]]; then
    ok "JSON 键值成对且共 143 项（key/value/source/group 各 $n_key）"
else
    bad "JSON 结构数量不一致：key=$n_key value=$n_val source=$n_src group=$n_grp（期望各 143）"
fi
# 单行输出：命令替换会去掉末尾换行，因此内部不应再有换行/制表符裸字符。
if [[ ${LAST_OUT:-} != *$'\n'* && ${LAST_OUT:-} != *$'\t'* && ${LAST_OUT:-} != *$'\r'* ]]; then
    ok 'JSON 不出现裸控制字符（换行 / 制表符 / 回车）'
else
    bad 'JSON 出现裸控制字符'
fi
ACME_EMAIL=''

echo '== 3) config show --shell：可 source 并还原变量 =='
ACME_EMAIL="o'brien"
run config_cmd_main show --shell
expect_rc 'show --shell 退出码 0' 0
has '包含 NGINX_VERSION_DEFAULT 赋值' "NGINX_VERSION_DEFAULT='$NGINX_VERSION_DEFAULT'"
has '包含 MIRROR_PROFILE 赋值' "MIRROR_PROFILE='$MIRROR_PROFILE'"
has '单引号已正确转义' "ACME_EMAIL='o'\\''brien'"
restored=$(
    # shellcheck disable=SC1090
    eval "${LAST_OUT:-}"
    printf '%s|%s|%s' "${NGINX_VERSION_DEFAULT:-}" "${ACME_EMAIL:-}" "${MIRROR_PROFILE:-}"
) || restored='EVAL-FAILED'
eq 'source 后变量还原正确（含单引号）' "${NGINX_VERSION_DEFAULT}|o'brien|${MIRROR_PROFILE}" "$restored"
ACME_EMAIL=''

echo '== 4) 来源判定：--config 副本 / WEBSTACK_<KEY> 环境覆盖 =='
mkdir -p "$TMP/custom"
cp "$ROOT/config/versions.conf" "$TMP/custom/versions.conf"
run config_cmd_main show --config "$TMP/custom/versions.conf"
expect_rc 'show --config 退出码 0' 0
has '自定义副本来源标为 file:' 'file:'
run config_cmd_main show --json --config "$TMP/custom/versions.conf"
expect_rc 'show --json --config 退出码 0' 0
has 'JSON 来源点名自定义副本路径' "\"source\":\"file:$TMP/custom/versions.conf\""
run config_cmd_main show --sources --config "$TMP/custom/versions.conf"
expect_rc 'show --sources 退出码 0' 0
has '--sources 同样显示来源列' '来源'
LAST_OUT=$(ONEGHOST_NGINX_VERSION_DEFAULT='9.9.9' config_cmd_main show 2>"$ERRF")
LAST_RC=$?
expect_rc 'WEBSTACK_<KEY> 覆盖时 show 退出码 0' 0
has '环境覆盖值参与展示' '9.9.9'
has '环境覆盖来源标为 env' 'env'
# common.sh 的 --set 覆盖记录（OG_SET_KEYS）：来源应标 cli
OG_SET_KEYS=(NGINX_VERSION_DEFAULT)
run config_cmd_main show
expect_rc '存在 --set 覆盖时 show 退出码 0' 0
has '--set 覆盖来源标为 cli' 'cli'
run config_cmd_main show --json
has 'JSON 中 --set 覆盖来源标为 cli' '"source":"cli"'
OG_SET_KEYS=()

echo '== 5) config check：仓库自带配置通过 =='
run config_cmd_main check "$ROOT/config/versions.conf" "$ROOT/config/mirrors.conf" "$ROOT/config/notify.conf"
expect_rc '仓库 3 个默认配置校验通过' 0
has '逐文件输出检查结果' '检查配置文件：'"$ROOT/config/versions.conf"
has '输出 bash -n 语法项' 'bash -n'
has '汇总行包含「通过」' '通过'
has '汇总行失败数为 0' '失败 0'
run config_cmd_main check
expect_rc '无参数 check 默认校验 CONFIG_FILE' 0
run config_cmd_main check --config "$TMP/custom/versions.conf"
expect_rc 'check --config 校验指定副本' 0
has 'check --config 点名指定文件' "$TMP/custom/versions.conf"
mkdir -p "$TMP/bad"
printf '%s\n' 'export FOO="bar"' >"$TMP/bad/export-ok.conf"
run config_cmd_main check "$TMP/bad/export-ok.conf"
expect_rc 'export 前缀的变量赋值视为合法' 0
: >"$TMP/bad/empty.conf"
run config_cmd_main check "$TMP/bad/empty.conf"
expect_rc '空配置文件校验通过' 0

echo '== 6) config check：坏文件能被点名（语法 / 非法行 / 枚举 / 路径） =='
mkdir -p "$TMP/bad"
printf '%s\n' 'FOO="unterminated' >"$TMP/bad/bad-syntax.conf"
run config_cmd_main check "$TMP/bad/bad-syntax.conf"
expect_rc '语法错误 → 退出码 1' 1
has '语法错误点名文件' 'bad-syntax.conf'
has '报出语法检查失败' '语法检查'

printf '%s\n' 'GOOD_VAR="ok"' 'echo 这一行不是赋值' >"$TMP/bad/bad-line.conf"
run config_cmd_main check "$TMP/bad/bad-line.conf"
expect_rc '非法行 → 退出码 1' 1
has '非法行点名文件' 'bad-line.conf'
has '非法行报出行号' '第 2 行'
has '非法行给出规则说明' '只允许变量赋值'

printf '%s\n' 'MIRROR_PROFILE="turbo"' 'DB_DEFAULT="postgres"' >"$TMP/bad/bad-enum.conf"
run config_cmd_main check "$TMP/bad/bad-enum.conf"
expect_rc '非法枚举 → 退出码 1' 1
has '枚举失败点名 MIRROR_PROFILE' 'MIRROR_PROFILE'
has '枚举失败点名非法值 turbo' 'turbo'
has '枚举失败点名 DB_DEFAULT' 'DB_DEFAULT'
has '枚举失败点名非法值 postgres' 'postgres'

printf '%s\n' 'NGINX_PREFIX="usr/local/nginx"' 'LOG_DIR="/var/log/my dir"' >"$TMP/bad/bad-path.conf"
run config_cmd_main check "$TMP/bad/bad-path.conf"
expect_rc '非法路径 → 退出码 1' 1
has '相对路径点名 NGINX_PREFIX' 'NGINX_PREFIX'
has '相对路径提示必须绝对路径' '绝对路径'
has '含空格路径点名 LOG_DIR' 'LOG_DIR'
has '含空格路径给出提示' '空格'

printf '%s\n' 'MIRROR_PROFILE="turbo"' >"$TMP/bad/one.conf"
printf '%s\n' 'DB_DEFAULT="postgres"' >"$TMP/bad/two.conf"
run config_cmd_main check "$TMP/bad/one.conf" "$TMP/bad/two.conf"
expect_rc '一次校验多个坏文件 → 退出码 1' 1
has '多文件检查点名第一个文件' 'one.conf'
has '多文件检查点名第二个文件' 'two.conf'

echo '== 6b) config check：Redis 源码版只允许回环监听 =='
printf '%s\n' 'REDIS_BIND_ADDRESS="0.0.0.0"' 'REDIS_PORT="70000"' >"$TMP/bad/bad-redis.conf"
run config_cmd_main check "$TMP/bad/bad-redis.conf"
expect_rc 'Redis 监听公网 / 端口越界 → 退出码 1' 1
has '点名 REDIS_BIND_ADDRESS' 'REDIS_BIND_ADDRESS'
has '解释源码版不能监听公网' '非回环'
has '点名 REDIS_PORT' 'REDIS_PORT'

printf '%s\n' 'REDIS_BIND_ADDRESS="127.0.0.1 ::1"' 'REDIS_PORT="6380"' >"$TMP/bad/ok-redis.conf"
run config_cmd_main check "$TMP/bad/ok-redis.conf"
expect_rc '回环地址 + 合法端口通过' 0

echo '== 6c) config check：仓库公钥指纹格式 =='
printf '%s\n' 'MARIADB_KEY_FINGERPRINT="not-a-fingerprint"' >"$TMP/bad/bad-fpr.conf"
run config_cmd_main check "$TMP/bad/bad-fpr.conf"
expect_rc '非法指纹 → 退出码 1' 1
has '点名 MARIADB_KEY_FINGERPRINT' 'MARIADB_KEY_FINGERPRINT'
has '提示 40 位十六进制' '40 位十六进制'

printf '%s\n' 'MARIADB_KEY_FINGERPRINT="177F4010FE56CA3336300305F1656F24C74CD1D8"' \
    'MYSQL_KEY_FINGERPRINT=""' 'ALLOW_UNVERIFIED_REPO_KEYS="no"' >"$TMP/bad/ok-fpr.conf"
run config_cmd_main check "$TMP/bad/ok-fpr.conf"
expect_rc '合法指纹 + 空 MySQL 指纹 + no 只 WARN，不失败' 0
has '空 MySQL 指纹被点名' 'MYSQL_KEY_FINGERPRINT'
has '提示导入时会被拒绝' '导入仓库公钥时会被拒绝'

printf '%s\n' 'MARIADB_KEY_FINGERPRINT="177F4010FE56CA3336300305F1656F24C74CD1D8"' \
    'MYSQL_KEY_FINGERPRINT="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"' \
    'ALLOW_UNVERIFIED_REPO_KEYS="no"' >"$TMP/bad/good-fpr.conf"
run config_cmd_main check "$TMP/bad/good-fpr.conf"
expect_rc '合法指纹 + 合法 MySQL 指纹 + no 通过' 0

printf '%s\n' 'MYSQL_KEY_FINGERPRINT=""' 'ALLOW_UNVERIFIED_REPO_KEYS="yes"' >"$TMP/bad/empty-fpr-override.conf"
run config_cmd_main check "$TMP/bad/empty-fpr-override.conf"
expect_rc '空指纹 + override=yes 只 WARN，不失败' 0
has '空指纹 override 有告警' '[WARN]'

printf '%s\n' 'ALLOW_UNVERIFIED_REPO_KEYS="maybe"' >"$TMP/bad/bad-override.conf"
run config_cmd_main check "$TMP/bad/bad-override.conf"
expect_rc 'override 非 yes/no → 退出码 1' 1
has '点名 ALLOW_UNVERIFIED_REPO_KEYS' 'ALLOW_UNVERIFIED_REPO_KEYS'

printf '%s\n' 'ALLOW_UNVERIFIED_REPO_KEYS="yes"' >"$TMP/bad/warn-override.conf"
run config_cmd_main check "$TMP/bad/warn-override.conf"
expect_rc 'override=yes 只 WARN，不失败' 0
has 'override=yes 有告警' '[WARN]'

echo '== 6d) config check：日志保留天数 =='
printf '%s\n' 'LOG_KEEP_DAYS="90"' 'NGINX_LOG_KEEP_DAYS="30"' >"$TMP/bad/ok-logkeep.conf"
run config_cmd_main check "$TMP/bad/ok-logkeep.conf"
expect_rc '合法天数通过' 0
has '校验输出覆盖日志保留项' 'LOG_KEEP_DAYS'

printf '%s\n' 'LOG_KEEP_DAYS="ninety"' >"$TMP/bad/bad-logkeep.conf"
run config_cmd_main check "$TMP/bad/bad-logkeep.conf"
expect_rc '非法天数 → 退出码 1' 1
has '点名 LOG_KEEP_DAYS' 'LOG_KEEP_DAYS'
has '提示 auto 或整数' 'auto'

printf '%s\n' 'NGINX_LOG_KEEP_DAYS="0"' >"$TMP/bad/bad-nginxkeep.conf"
run config_cmd_main check "$TMP/bad/bad-nginxkeep.conf"
expect_rc '0 天判非法' 1
has '点名 NGINX_LOG_KEEP_DAYS' 'NGINX_LOG_KEEP_DAYS'

printf '%s\n' 'JOURNAL_MAX_USE="500M"' 'LOG_KEEP_DAYS="auto"' >"$TMP/bad/ok-journal.conf"
run config_cmd_main check "$TMP/bad/ok-journal.conf"
expect_rc 'journald 合法上限通过' 0
has '校验输出覆盖 JOURNAL_MAX_USE' 'JOURNAL_MAX_USE'

printf '%s\n' 'JOURNAL_MAX_USE="none"' >"$TMP/bad/ok-journal-none.conf"
run config_cmd_main check "$TMP/bad/ok-journal-none.conf"
expect_rc 'none 表示不启用脚本上限，通过' 0

printf '%s\n' 'JOURNAL_MAX_USE="500MB"' >"$TMP/bad/bad-journal.conf"
run config_cmd_main check "$TMP/bad/bad-journal.conf"
expect_rc '非法单位 → 退出码 1' 1
has '点名 JOURNAL_MAX_USE' 'JOURNAL_MAX_USE'

echo '== 7) config check：notify.conf 权限宽松只 WARN，不判失败 =='
mkdir -p "$TMP/perm"
cp "$ROOT/config/notify.conf" "$TMP/perm/notify.conf"
chmod 644 "$TMP/perm/notify.conf"
run config_cmd_main check "$TMP/perm/notify.conf"
expect_rc '宽松权限文件仍可校验通过（WARN 不计失败）' 0
has '输出权限 WARN' '[WARN]'
has '提示建议 600' '600'
has '汇总失败数为 0' '失败 0'

echo '== 8) config init：复制 / 600 权限 / 防覆盖 / --force =='
INIT_DIR="$TMP/init-out"
run config_cmd_main init "$INIT_DIR"
expect_rc 'init 首次执行成功' 0
for f in versions.conf mirrors.conf notify.conf; do
    if [[ -f $INIT_DIR/$f ]]; then
        ok "init 生成 $f"
    else
        bad "init 未生成 $f"
    fi
    if [[ -f $INIT_DIR/$f ]]; then
        eq "init 后 $f 权限为 600" '600' "$(file_mode "$INIT_DIR/$f")"
    fi
done
has 'init 输出下一步命令' 'sudo bash oneghost --config'
has 'init 输出 --config 目标' "$INIT_DIR/versions.conf"
run config_cmd_main init "$INIT_DIR"
expect_rc 'init 二次执行不带 --force 失败' 1
has '重复执行提示已存在' '已存在'
has '重复执行提示 --force' '--force'
run config_cmd_main init "$INIT_DIR" --force
expect_rc 'init 带 --force 覆盖成功' 0
eq '覆盖后权限仍为 600' '600' "$(file_mode "$INIT_DIR/versions.conf")"
run config_cmd_main init --config "$TMP/init-cfg/versions.conf"
expect_rc 'init --config 以该文件所在目录为目标' 0
if [[ -f "$TMP/init-cfg/versions.conf" ]]; then
    ok 'init --config 生成目标文件'
else
    bad 'init --config 未生成目标文件'
fi

echo '== 9) config init：默认目标 ./oneghost.local（在临时 cwd 验证，不写仓库） =='
mkdir -p "$TMP/sandbox"
run_in "$TMP/sandbox" config_cmd_main init
expect_rc '默认目标 init 成功' 0
if [[ -f "$TMP/sandbox/oneghost.local/versions.conf" ]]; then
    ok '默认目标为 ./oneghost.local'
else
    bad '默认目标不是 ./oneghost.local'
fi

echo '== 10) config get：已知键 / 未知键 / 敏感值脱敏 =='
run config_cmd_main get NGINX_VERSION_DEFAULT
expect_rc 'get 已知键退出码 0' 0
eq 'get 返回默认版本' "${NGINX_VERSION_DEFAULT}" "${LAST_OUT:-}"
run config_cmd_main get MIRROR_PROFILE
expect_rc 'get MIRROR_PROFILE 退出码 0' 0
eq 'get 返回镜像档位' "${MIRROR_PROFILE}" "${LAST_OUT:-}"
run config_cmd_main get NO_SUCH_KEY_XYZ
expect_rc 'get 未知键退出码 1' 1
eq 'get 未知键 stdout 为空' '' "${LAST_OUT:-}"
has_err 'get 未知键 stderr 给出提示' '未知'
NOTIFY_WEBHOOK_SECRET='whsec_topsecret'
run config_cmd_main get NOTIFY_WEBHOOK_SECRET
expect_rc 'get 敏感键退出码 0' 0
eq 'get 敏感值脱敏为 ********' '********' "${LAST_OUT:-}"
hasnt 'get 不泄露 webhook secret 原文' 'whsec_topsecret'
NOTIFY_WEBHOOK_SECRET=''

echo '== 11) config path：解析顺序与存在性 =='
run config_cmd_main path
expect_rc 'path 退出码 0' 0
has 'path 提到 versions.conf' 'versions.conf'
has 'path 提到 mirrors.conf' 'mirrors.conf'
has 'path 提到 notify.conf' 'notify.conf'
has 'path 提到 runtimes.conf' 'runtimes.conf'
has 'path 说明解析顺序' '解析顺序'

echo '== 12) 只读动作与 init 不写仓库 =='
HAD_RUN=0
[[ -e $ROOT/.run ]] && HAD_RUN=1
MARKER="$TMP/marker"
: >"$MARKER"
sleep 1 # 让 marker 的 mtime 严格早于可能被写入的文件（秒级文件系统兜底）
run config_cmd_main show
run config_cmd_main show --json
run config_cmd_main check
run config_cmd_main path
run config_cmd_main get NGINX_VERSION_DEFAULT
run config_cmd_main init "$TMP/init-out2"
NEW_IN_CONFIG=$(find "$ROOT/config" -newer "$MARKER" -print 2>/dev/null || true)
if [[ -z $NEW_IN_CONFIG ]]; then
    ok 'config 只读动作与 init 未在仓库 config/ 下新建或改动文件'
else
    bad "仓库 config/ 出现新文件：$NEW_IN_CONFIG"
fi
[[ $HAD_RUN -eq 0 ]] && {
    if [[ ! -e $ROOT/.run ]]; then
        ok '未在仓库创建 .run/ 运行目录'
    else
        bad '仓库出现 .run/ 运行目录'
    fi
}
if [[ ! -e $ROOT/oneghost.local ]]; then
    ok '未在仓库根目录创建 oneghost.local'
else
    bad '仓库根目录出现 oneghost.local'
fi

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
