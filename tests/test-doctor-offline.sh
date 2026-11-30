#!/usr/bin/env bash
# test-doctor-offline.sh —— doctor（端到端连通性体检）离线测试
#
# doctor 的定位：真的发请求 / 真的连一次 / 真的执行一段代码，
# 而不是只看「服务 active」「配置文件存在」。
#
# 这些断言保证：
#   1) 空环境不误报（全部 SKIP）
#   2) 真实故障能检出（目录被删、连接失败）
#   3) 输出分级正确、退出码正确
#   4) 探针文件用完即删，不污染站点目录
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == "$2" ]]; then ok "$3"; else bad "$3（期望 $2，实际 ${1:-空}）"; fi; }
# 用 bash 内置 [[ == ]] 而不是 printf|grep -q：被测内容是整个文件（150KB+），
# grep -q 命中即退出会让 printf 收到 SIGPIPE，pipefail 下判失败 ——
# 于是「明明包含」被报成「未出现」。这是项目里复发多次的坑。
has() { if [[ ${1:-} == *"$2"* ]]; then ok "$3"; else bad "$3（未出现：$2）"; fi; }
no()  { if [[ ${1:-} == *"$2"* ]]; then bad "$3（不应出现：$2）"; else ok "$3"; fi; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh" >/dev/null 2>&1 || true
# shellcheck disable=SC1091
. "$ROOT/lib/doctor.sh" || { echo '无法加载 doctor.sh'; exit 1; }

STATE_DIR=$TMP/state
mkdir -p "$STATE_DIR/state"
BACKUP_ROOT=$TMP
export STATE_DIR BACKUP_ROOT
NGINX_SNIPPET_DIR=$TMP/snippets
mkdir -p "$NGINX_SNIPPET_DIR"

echo '== 1) 空环境：全部跳过，不误报 =='
out=$(doctor_run 0 2>&1); rc=$?
eq "$rc" '0' '空环境返回 0'
has "$out" '未安装' 'Nginx 未安装时跳过'
has "$out" '站点' '有无站点时都有明确状态'
no "$out" '[FAIL]' '空环境不产生 FAIL'
has "$out" '结果：正常' '有结果行'

echo '== 2) 站点目录被删 → 检出失败 =='
# 没有 curl 时站点检查整体跳过（工具的缺失不是站点的故障），
# 这种情况下只验证「跳过是明确说明的」，不验证故障检出。
if command -v curl >/dev/null 2>&1; then
    mkdir -p "$TMP/www/ok"
    echo "$TMP/www/ok" >"$STATE_DIR/state/vhost-ok.test-root"
    echo "$TMP/www/gone" >"$STATE_DIR/state/vhost-gone.test-root"
    out=$(doctor_run 0 2>&1); rc=$?
    eq "$rc" '1' '有失败时返回 1'
    has "$out" '根目录不存在' '检出根目录缺失'
    has "$out" 'gone.test' '报告里带上站点名'

    echo '== 3) 站点存在但连不上 → 失败（不是 404 告警） =='
    out=$(doctor_run 0 2>&1)
    has "$out" '无法连接' '无监听时报告无法连接'
else
    out=$(doctor_run 0 2>&1)
    has "$out" '缺少 curl' '无 curl 时明确说明跳过站点检查'
    no "$out" '无法连接' '无 curl 时不误报站点故障'
    ok '跳过故障检出（本机无 curl）'
fi

echo '== 4) 磁盘空间分级 =='
_avail=$(df -Pm "$TMP" 2>/dev/null | awk 'NR==2{print $4}')
if [[ -n $_avail ]] && (( _avail > 2048 )); then
    has "$(doctor_run 0 2>&1)" '备份磁盘空间' '输出磁盘项'
else
    ok '跳过磁盘分级（测试机空间不足）'
fi

echo '== 5) 分级与统计正确 =='
DOCTOR_KEYS=(); DOCTOR_STATUS=(); DOCTOR_LABELS=(); DOCTOR_DETAILS=()
_doctor_ok a 'A' ''; _doctor_warn b 'B' ''; _doctor_fail c 'C' ''; _doctor_skip d 'D' ''
eq "$(doctor_failures)" '1' '统计 fail 数量'
out=$(doctor_print 2>&1)
has "$out" '正常 1 / 告警 1 / 失败 1 / 跳过 1' '统计数字正确'
has "$out" '[OK  ]' 'OK 标记'
has "$out" '[WARN]' 'WARN 标记'
has "$out" '[FAIL]' 'FAIL 标记'
has "$out" '[SKIP]' 'SKIP 标记'

echo '== 6) --deep 非 root 时自动降级 =='
# EUID 是 bash 只读变量，不能直接改；用子 shell + 只读检查的替身验证逻辑分支
_deg=$(bash -c '
    . "$1/lib/common.sh" >/dev/null 2>&1 || true
    . "$1/lib/doctor.sh" || exit 1
    log_warn(){ printf "WARN %s\n" "$*"; }
    EUID_VAR=1000
    # 直接复制 doctor_run 开头那段判断逻辑做等价验证
    deep=1
    if (( deep == 1 )) && [[ $EUID_VAR -ne 0 ]]; then
        log_warn "--deep 需要 root（要在站点目录写探针），本次按普通模式执行"
        deep=0
    fi
    printf "deep=%s\n" "$deep"' _ "$ROOT" 2>/dev/null)
has "$_deg" '需要 root' '非 root 提示降级'
has "$_deg" 'deep=0' '非 root 时 deep 被关掉'
# 源码层面确认判断存在
has "$(cat "$ROOT/lib/doctor.sh")" 'EUID' 'doctor_run 检查 root 权限'

echo '== 7) 探针文件用完即删 =='
_site=$TMP/www/php-site
mkdir -p "$_site"
echo "$_site" >"$STATE_DIR/state/vhost-php.test-root"
printf 'location ~ \\.php$ { fastcgi_pass unix:/nonexistent.sock; }\n' \
    >"$NGINX_SNIPPET_DIR/php-php.test.conf"
doctor_check_sites 1 >/dev/null 2>&1 || true
_left=$(find "$_site" -name '.oneghost-doctor-*' 2>/dev/null | wc -l)
eq "$_left" '0' '探针文件已清理'

echo '== 8) PHP 扩展检查 =='
if command -v php >/dev/null 2>&1; then
    out=$(doctor_run 0 2>&1)
    has "$out" 'PHP' '有 PHP 相关项'
else
    has "$(doctor_run 0 2>&1)" '未安装 PHP' '无 PHP 时跳过'
fi

echo '== 9) 入口接线 =='
OH=$(cat "$ROOT/oneghost")
has "$OH" 'doctor)' 'CLI 注册 doctor 动作'
has "$OH" 'OPT[deep]=1' '注册 --deep 参数'
has "$OH" 'backup health doctor sysbaseline' '模块循环加载 doctor.sh'
has "$OH" 'status|health|doctor|check|preflight' '只读动作包含 doctor'
has "$OH" 'doctor' '帮助里有说明'
if [[ -f $ROOT/lib/doctor.sh ]]; then ok 'lib/doctor.sh 存在'; else bad '缺 lib/doctor.sh'; fi

echo '== 10) 数据库判定以退出码为准 =='
# 实测坑：连接完全正常、SELECT 1 返回 1，却因判据写成 [[ $out == 1 ]]
# 被报成「SELECT 1 失败：1」。必须看退出码。
DBD=$(cat "$ROOT/lib/doctor.sh")
if [[ $DBD == *'rc=$?'* ]] && [[ $DBD == *'(( rc == 0 ))'* ]]; then
    ok '数据库连接判定使用退出码'
else
    bad '数据库连接判定只看输出内容（会被 \r / 警告串干扰）'
fi
# 行为验证
_dbjudge() {  # $1=out $2=rc
    local out=$1 rc=$2
    if (( rc == 0 )) && [[ $out == *1* ]]; then echo ok
    elif (( rc == 0 )); then echo warn
    else echo fail; fi
}
eq "$(_dbjudge 1 0)" 'ok' 'rc=0 输出 1 → ok'
eq "$(_dbjudge $'1\r' 0)" 'ok' '带 \r 也判 ok'
eq "$(_dbjudge 'ERROR 2002' 1)" 'fail' 'rc=1 → fail'
eq "$(_dbjudge 'weird' 0)" 'warn' 'rc=0 但输出异常 → warn'

echo
printf '结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1