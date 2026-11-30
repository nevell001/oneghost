#!/usr/bin/env bash
# ===========================================================================
# tests/test-option-relations-offline.sh —— 选项关系校验的行为测试
# ---------------------------------------------------------------------------
# 审计 P2-11：validate_option_relations 此前没有任何测试引用。
# 该函数定义在 oneghost 内、入口需要 root，这里把函数原文抽出来，
# 用最小的 opt/flag/die 桩直接驱动，锁死互斥与依赖关系：
#   * --wildcard 必须配 DNS-01；
#   * --dns-plugin 只在 DNS-01 下有效，DNS-01 又必须给插件；
#   * --no-php 与 --php-pool yes / --rewrite 冲突；
#   * 未知伪静态规则报错，合法值归一化后写回；
#   * 未启用 HTTPS 时相关选项只告警、不阻断。
#
# 用法：bash tests/test-option-relations-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }

# 抽取真实实现：从函数头到顶格的 }，避免复制一份容易漂移的副本。
FUNC=$(sed -n '/^validate_option_relations()/,/^}/p' "$ROOT/oneghost")
if [[ -z $FUNC ]]; then
    bad 'oneghost 里找不到 validate_option_relations()'
    printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
    exit 1
fi
eval "$FUNC"

declare -A OPT=()
flag() { [[ -n ${OPT[$1]-} ]]; }
opt()  { printf '%s' "${OPT[$1]-${2-}}"; }
die()  { printf 'DIE:%s\n' "$*" >&2; exit 99; }
log_warn() { printf 'WARN:%s\n' "$*" >&2; }
vhost_rewrite_normalize() {
    case ${1,,} in
        wordpress|laravel|none) printf '%s' "${1,,}" ;;
        *) return 1 ;;
    esac
}
vhost_rewrite_choices() { printf 'wordpress laravel none'; }

reset() {
    OPT=()
    ACTION=install
    ACME_ISSUE_MODE=webroot
    ACME_DNS_PLUGIN=''
}

run() {
    out=$( ( reset; eval "$*" ) 2>&1 ); rc=$?
}

echo '== 1) wildcard / DNS 插件依赖 =='
run 'OPT[wildcard]=1; validate_option_relations'
[[ $rc == 99 ]] && ok '--wildcard 缺少 DNS-01 时中止' || bad "--wildcard 未中止（rc=$rc）"
has() { case $2 in *"$3"*) ok "$1" ;; *) bad "$1（未出现：$3）" ;; esac; }
has '说明泛域名必须走 DNS-01' "$out" '泛域名证书必须走 DNS-01'
run 'OPT[dns_plugin]=dns_cf; validate_option_relations'
[[ $rc == 99 ]] && ok '--dns-plugin 缺少 --issue-mode dns 时中止' || bad "--dns-plugin 未中止（rc=$rc）"
has '说明 dns-plugin 的前提' "$out" '只在 --issue-mode dns 下有效'
run 'ACME_ISSUE_MODE=dns; ACTION=https; validate_option_relations'
[[ $rc == 99 ]] && ok 'DNS-01 缺少插件时中止' || bad "DNS-01 缺少插件未中止（rc=$rc）"
has '说明 DNS-01 必须给插件' "$out" '必须提供 --dns-plugin'
run 'ACME_ISSUE_MODE=dns; ACTION=https; OPT[dns_plugin]=dns_cf; validate_option_relations'
[[ $rc == 0 ]] && ok 'DNS-01 + 插件通过校验' || bad "合法 DNS-01 被拒绝（rc=$rc）"

echo '== 2) --no-php 与 pool / 伪静态互斥 =='
run 'OPT[no_php]=1; OPT[php_pool]=yes; validate_option_relations'
[[ $rc == 99 ]] && ok '--no-php 与 --php-pool yes 冲突时中止' || bad "冲突未中止（rc=$rc）"
has '说明 no-php 与 pool 冲突' "$out" '与 --php-pool yes 冲突'
run 'OPT[rewrite]=Nope; validate_option_relations'
[[ $rc == 99 ]] && ok '未知伪静态规则中止' || bad "未知伪静态未中止（rc=$rc）"
has '点名未知伪静态' "$out" '未知伪静态规则'
run 'OPT[no_php]=1; OPT[rewrite]=wordpress; validate_option_relations'
[[ $rc == 99 ]] && ok '--no-php 配非 none 的伪静态时中止' || bad "no-php 伪静态冲突未中止（rc=$rc）"
has '说明静态站点只能用 rewrite none' "$out" '不能配合 --rewrite'
run 'OPT[no_php]=1; OPT[rewrite]=none; validate_option_relations'
[[ $rc == 0 ]] && ok '--no-php + --rewrite none 通过校验' || bad "合法静态站点被拒绝（rc=$rc）"

echo '== 3) 合法值归一化与不阻断的告警 =='
out=$( ( reset; OPT[domain]=example.com; OPT[rewrite]=WordPress; validate_option_relations; printf 'RW:%s' "${OPT[rewrite]}" ) 2>&1 ); rc=$?
[[ $rc == 0 && $out == *'RW:wordpress'* ]] && ok '伪静态值归一化后写回 OPT' \
    || bad "伪静态未归一化（rc=$rc，out=$out）"
run 'ACTION=status; OPT[hsts]=1; OPT[email]=a@example.com; validate_option_relations'
[[ $rc == 0 ]] && ok '未启用 HTTPS 时不阻断' || bad "无关动作被阻断（rc=$rc）"
has '提示 HTTPS 选项本次不生效' "$out" '本次不会生效'
has '点名 --hsts' "$out" '--hsts'
run 'OPT[all]=1; OPT[components]=nginx; validate_option_relations'
[[ $rc == 0 ]] && ok '--all 与 --with 同时出现不阻断' || bad "--all/--with 被阻断（rc=$rc）"
has '提示 --all 会覆盖 --with' "$out" '--all 会覆盖 --with'
run 'OPT[web_root]=/srv/site; validate_option_relations'
[[ $rc == 0 ]] && ok '--root 无域名不阻断' || bad "--root 无域名被阻断（rc=$rc）"
has '提示 --root 不会生效' "$out" '该选项本次不会生效'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
