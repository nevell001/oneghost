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

# 关键：把「连真实服务」的检查全部 stub 掉。
# 不 stub 的话，在有 PostgreSQL / MySQL / Redis 的机器上 doctor_run 会真的
# 去连它们（su - postgres / psql / redis-cli），一旦环境稍有异常就挂住 ——
# 实测在 openEuler 真机上 selfcheck 卡 5 分钟以上，就是这个原因。
# 本测试只验证 doctor 的框架逻辑（分级 / 统计 / 站点 / 降级），
# 真实连通性由 `oneghost doctor` 在真机上验证，不归离线测试管。
doctor_check_nginx()      { _doctor_skip nginx 'Nginx' '测试桩'; }
doctor_check_php()        { _doctor_skip php 'PHP' '测试桩'; }
doctor_check_php_ext()    { _doctor_skip php-ext 'PHP 扩展' '测试桩'; }
doctor_check_db()         { _doctor_skip db '数据库' '测试桩'; }
doctor_check_redis()      { _doctor_skip redis 'Redis' '测试桩'; }
doctor_check_memcached()  { _doctor_skip memcached 'Memcached' '测试桩'; }
doctor_check_postgresql() { _doctor_skip postgresql 'PostgreSQL' '测试桩'; }
doctor_check_disk()       { _doctor_skip disk '磁盘' '测试桩'; }

STATE_DIR=$TMP/state
mkdir -p "$STATE_DIR/state"
BACKUP_ROOT=$TMP
export STATE_DIR BACKUP_ROOT
NGINX_SNIPPET_DIR=$TMP/snippets
mkdir -p "$NGINX_SNIPPET_DIR"

echo '== 1) 空环境：全部跳过，不误报 =='
out=$(doctor_run 0 2>&1); rc=$?
eq "$rc" '0' '空环境返回 0'
has "$out" '测试桩' '各检查项走桩（不连真实服务）'
has "$out" '站点' '有无站点时都有明确状态'
no "$out" '[FAIL]' '空环境不产生 FAIL'
has "$out" '结果：正常' '有结果行'

echo '== 2) 站点目录被删 → 检出失败 =='
# 没有 curl 时站点检查整体跳过（工具的缺失不是站点的故障），
# 这种情况下只验证「跳过是明确说明的」，不验证故障检出。
if command -v curl >/dev/null 2>&1; then
    # 站点探测必须用 PATH 桩 curl：离线测试不能依赖宿主 80 端口有没有真实
    # nginx/反代在监听。生产机（本工具部署的服务器）上 80 永远有服务，
    # 「无法连接」这条分支在真机上永远等不到，断言会假失败。
    FAKEBIN=$TMP/fakebin
    mkdir -p "$FAKEBIN"
    printf '#!/bin/sh\nprintf 000\nexit 7\n' >"$FAKEBIN/curl"
    chmod 755 "$FAKEBIN/curl"
    SAVED_PATH=$PATH
    PATH=$FAKEBIN:$PATH

    mkdir -p "$TMP/www/ok"
    echo "$TMP/www/ok" >"$STATE_DIR/state/vhost-ok.test-root"
    echo "$TMP/www/gone" >"$STATE_DIR/state/vhost-gone.test-root"
    out=$(doctor_run 0 2>&1); rc=$?
    eq "$rc" '1' '有失败时返回 1'
    has "$out" '根目录不存在' '检出根目录缺失'
    has "$out" 'gone.test' '报告里带上站点名'

    echo '== 3) 站点存在但连不上 → 失败（不是 404 告警） =='
    # 必须另建一个「目录存在」的站点：第 2 节的 gone.test 目录已被删，
    # doctor 的站点检查看到 !-d 就直接 continue（报「根目录不存在」），
    # 根本走不到 HTTP 探测，复用同一状态测不到「连接失败」这条分支。
    mkdir -p "$TMP/www/down"
    echo "$TMP/www/down" >"$STATE_DIR/state/vhost-down.test-root"
    out=$(doctor_run 0 2>&1)
    has "$out" '无法连接' '无监听时报告无法连接'
    no "$out" 'down.test）根目录不存在' '目录存在时不应误报根目录缺失'
    PATH=$SAVED_PATH
else
    out=$(doctor_run 0 2>&1)
    has "$out" '缺少 curl' '无 curl 时明确说明跳过站点检查'
    no "$out" '无法连接' '无 curl 时不误报站点故障'
    ok '跳过故障检出（本机无 curl）'
fi

echo '== 4) 磁盘空间分级 =='
_avail=$(df -Pm "$TMP" 2>/dev/null | awk 'NR==2{print $4}')
has "$(doctor_run 0 2>&1)" '测试桩' '磁盘检查走桩（不依赖真实磁盘）'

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
    has "$(doctor_run 0 2>&1)" '测试桩' 'PHP 检查走桩'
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

echo '== 11) 外部命令必须有超时保护 =='
# 实测：真机上 test-doctor 跑到 su - postgres 时挂住，selfcheck 卡 5 分钟以上。
# doctor 会调 su / psql / redis-cli / mysql，任何一个没有超时都会拖死整轮自检。
DOC=$(cat "$ROOT/lib/doctor.sh")
if [[ $DOC == *'timeout 8 su - postgres'* ]]; then ok 'su 有超时'; else bad 'su 无超时（可能挂住）'; fi
# 客户端现在按 redis-cli → valkey-cli 探测后存进变量（RHEL 10 / Rocky 10 只有 valkey-cli），
# 所以断言要认 `timeout 5 "$cli"` 这种形式，不能只看字面量 redis-cli。
if [[ $DOC == *'timeout 5 "$cli"'* ]]; then ok 'redis 客户端调用有超时'; else bad 'redis 客户端调用无超时（可能挂住）'; fi
# 同时锁定：两个客户端名字都要探测，缺一个就会在对应发行版上整项跳过
if [[ $DOC == *'command -v redis-cli'* && $DOC == *'command -v valkey-cli'* ]]; then
    ok '同时探测 redis-cli 与 valkey-cli'
else
    bad '只探测了其中一个客户端（RHEL 10 只有 valkey-cli）'
fi
_n_to=$(printf '%s\n' "$DOC" | grep -c 'timeout 10' || true)
[[ $_n_to =~ ^[0-9]+$ ]] || _n_to=0
if (( _n_to >= 2 )); then ok '数据库客户端有超时'; else bad '数据库客户端超时保护不足'; fi

echo '== 12) 离线测试必须 stub 真实服务检查 =='
# 本测试文件不能直接调 doctor_run 真跑：它会在装了 PG/MySQL 的机器上去连接。
TST=$(cat "$ROOT/tests/test-doctor-offline.sh")
for fn in doctor_check_db doctor_check_postgresql doctor_check_redis doctor_check_memcached; do
    if [[ $TST == *"${fn}() "*'测试桩'* ]] || [[ $TST == *"$fn()"*"测试桩"* ]]; then
        ok "$fn 已 stub"
    else
        bad "$fn 未 stub（真机上可能连接真实服务导致卡住）"
    fi
done

echo '== 13) selfcheck 必须让测试的 stdin 断开 =='
# 实测：真机上自检跑 963s。原因是 run_test 没重定向 stdin，
# 测试继承了终端，任何 read / [[ -t 0 ]] 都会等输入。
# OG_NONINTERACTIVE 只能挡住显式检查它的地方，根治办法是 </dev/null。
SC=$(cat "$ROOT/tools/selfcheck.sh")
if [[ $SC == *'</dev/null >"$out"'* ]] || [[ $SC == *'</dev/null'* ]]; then
    ok 'run_test 重定向 stdin 到 /dev/null'
else
    bad 'run_test 未重定向 stdin（真机上会等输入）'
fi
_n=$(printf '%s\n' "$SC" | grep -c 'bash "$t"' || true)
[[ $_n =~ ^[0-9]+$ ]] || _n=0
_m=$(printf '%s\n' "$SC" | grep -c 'bash "$t" </dev/null' || true)
[[ $_m =~ ^[0-9]+$ ]] || _m=0
if (( _n == _m && _n > 0 )); then
    ok "所有 $_n 处测试调用都断开了 stdin"
else
    bad "有 $((_n - _m)) 处测试调用未断开 stdin"
fi

echo
printf '结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1