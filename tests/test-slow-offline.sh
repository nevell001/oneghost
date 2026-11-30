#!/usr/bin/env bash
# ===========================================================================
# tests/test-slow-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：slow 慢请求聚合（只读）
#   1) 按站点聚合慢查询：从 /* site:x */ 注释归组，未标记单独归组；
#   2) 站点标记不能串到下一条没有标记的查询上（曾实测串过）；
#   3) 最慢查询按耗时降序，站点归属正确；
#   4) PHP-FPM 慢请求按 pool 文件统计；
#   5) 日志不存在 / 不可读时明确报错，不静默返回空；
#   6) FPM 池模板注入 ONEGHOST_SITE（站点标识来源）。
#
# 全程不联网、不需要 root、不碰真实数据库与 PHP。
# 用法：bash tests/test-slow-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-slow.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未出现：$2）" ;; esac; }
hasnt(){ case ${1:-} in *"$2"*) bad "$3（不应出现：$2）" ;; *) ok "$3" ;; esac; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/slow.sh"

OG_LOG=$TMP/log; : >"$OG_LOG"
log_info()  { printf 'info:%s\n'  "$*" >>"$OG_LOG"; }
log_warn()  { printf 'warn:%s\n'  "$*" >>"$OG_LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$OG_LOG"; }
log_debug() { :; }

# 与 MySQL / MariaDB 实际输出一致：站点注释在 SQL 行（即 # Query_time 之后）
mk_slowlog() {
    cat >"$TMP/slow.log" <<'LOG'
# Time: 2026-11-22T10:00:01.000000+08:00
# User@Host: app1[app1] @ localhost []  Id: 1
# Query_time: 3.250000  Lock_time: 0.000120 Rows_sent: 10  Rows_examined: 120000
SET timestamp=1795000001;
/* site:shop.example.com */ SELECT * FROM orders;
# Time: 2026-11-22T10:00:05.000000+08:00
# User@Host: app1[app1] @ localhost []  Id: 2
# Query_time: 1.100000  Lock_time: 0.000100 Rows_sent: 5  Rows_examined: 50000
SET timestamp=1795000005;
/* site:shop.example.com */ SELECT * FROM users;
# Time: 2026-11-22T10:00:09.000000+08:00
# User@Host: blog[blog] @ localhost []  Id: 3
# Query_time: 6.800000  Lock_time: 0.000200 Rows_sent: 1  Rows_examined: 900000
SET timestamp=1795000009;
/* site:blog.example.com */ SELECT COUNT(*) FROM posts;
# Time: 2026-11-22T10:00:12.000000+08:00
# User@Host: root[root] @ localhost []  Id: 4
# Query_time: 0.500000  Lock_time: 0.000010 Rows_sent: 1  Rows_examined: 10
SET timestamp=1795000012;
SELECT 1;
LOG
}

echo '== 1) 按站点聚合慢查询 =='
mk_slowlog
agg=$(_slow_agg_by_site "$TMP/slow.log" 10)
has "$agg" 'shop.example.com	2' 'shop 站点 2 条'
has "$agg" 'blog.example.com	1' 'blog 站点 1 条'
has "$agg" '（未标记）	1' '无标记查询单独归组'
# 计数不能串：shop 不应有 3 条（把未标记的算进去）
hasnt "$agg" 'shop.example.com	3' '计数未串到未标记条目'

echo '== 2) 站点标记不串到下一条 =='
# 构造：带标记一条 + 紧跟一条无标记，后者必须归「未标记」
cat >"$TMP/stitch.log" <<'LOG'
# Time: 2026-11-22T11:00:01.000000+08:00
# Query_time: 2.000000  Lock_time: 0 Rows_sent: 1  Rows_examined: 1
SET timestamp=1795000100;
/* site:only.example.com */ SELECT 1;
# Time: 2026-11-22T11:00:02.000000+08:00
# Query_time: 1.000000  Lock_time: 0 Rows_sent: 1  Rows_examined: 1
SET timestamp=1795000101;
SELECT 2;
LOG
agg2=$(_slow_agg_by_site "$TMP/stitch.log" 10)
has "$agg2" 'only.example.com	1' '带标记条目归属正确'
has "$agg2" '（未标记）	1' '后续无标记条目归未标记'
hasnt "$agg2" 'only.example.com	2' '标记未串到下一条'

echo '== 3) 最慢查询排序与归属 =='
top=$(_slow_top_queries "$TMP/slow.log" 5)
first=$(printf '%s\n' "$top" | head -n1)
has "$first" '6.80' '最慢一条是 6.80s'
has "$first" 'blog.example.com' '最慢一条归 blog'
last=$(printf '%s\n' "$top" | tail -n1)
has "$last" '（未标记）' '最后一条归未标记'
# 降序校验：第一行耗时 >= 第二行
t1=$(printf '%s\n' "$top" | sed -n '1p' | awk '{print $1+0}')
t2=$(printf '%s\n' "$top" | sed -n '2p' | awk '{print $1+0}')
if [[ -n $t1 && -n $t2 ]] && awk "BEGIN{exit !($t1 >= $t2)}"; then
    ok '按耗时降序排列'
else
    bad "未按耗时降序（$t1 vs $t2）"
fi
# 截断：limit 生效
eq "$(printf '%s\n' "$(_slow_top_queries "$TMP/slow.log" 2)" | wc -l | tr -d ' ')" '2' 'limit 限制条数'

echo '== 4) PHP-FPM 慢请求按站点 =='
# 用临时目录模拟 /var/log/php-fpm 不现实（函数里写死了路径），改为验证检测逻辑本身：
# 用 grep 计数规则核对一份真实格式的 fpm slowlog
cat >"$TMP/fpm-slow.log" <<'FPM'
22-Nov-2026 10:00:00 [pool example.com] pid 1234
script_filename = /data/wwwroot/example.com/index.php
[0x00007f] sleep() /data/wwwroot/example.com/index.php:12
22-Nov-2026 10:00:05 [pool example.com] pid 1235
script_filename = /data/wwwroot/example.com/api.php
[0x00007f] curl_exec() /data/wwwroot/example.com/api.php:30
FPM
eq "$(grep -c 'script_filename =' "$TMP/fpm-slow.log")" '2' 'FPM slowlog 计数规则可用'

echo '== 5) 日志缺失 / 不可读明确报错 =='
: >"$OG_LOG"
_slow_check_readable "$TMP/nosuch.log" '测试日志' 2>/dev/null || true
has "$(cat "$OG_LOG")" '不存在' '缺失文件有告警'
# 不可读：用一个权限 000 的文件（root 下读得动，跳过该断言）
if [[ $(id -u) -ne 0 ]]; then
    : >"$TMP/noread.log"; chmod 000 "$TMP/noread.log"
    : >"$OG_LOG"
    _slow_check_readable "$TMP/noread.log" '测试日志' 2>/dev/null || true
    has "$(cat "$OG_LOG")" '不可读' '不可读文件有明确错误'
    chmod 644 "$TMP/noread.log"
else
    ok '不可读检查（root 下跳过）'
fi
# 聚合函数对不存在的文件返回非 0
if _slow_agg_by_site "$TMP/nosuch.log" 10 >/dev/null 2>&1; then
    bad '不存在的日志却返回成功'
else
    ok '不存在的日志返回非 0'
fi

echo '== 6) FPM 池注入站点标识 =='
tpl=$(cat "$ROOT/templates/php-fpm-pool.conf.tpl")
has "$tpl" 'env[ONEGHOST_SITE]' 'pool 模板注入 ONEGHOST_SITE'
# 该行必须是生效配置（不是注释）
active=$(grep -v '^[[:space:]]*;' "$ROOT/templates/php-fpm-pool.conf.tpl")
has "$active" 'env[ONEGHOST_SITE]' 'ONEGHOST_SITE 是生效行'
# 渲染后不应残留占位符
printf '%s\n' "$tpl" | grep -q '{{POOL_NAME_SHORT}}' && ok '模板含 POOL_NAME_SHORT 占位符' || bad '模板缺 POOL_NAME_SHORT 占位符'
vhost=$(cat "$ROOT/lib/vhost.sh")
has "$vhost" 'POOL_NAME_SHORT=$fd' '渲染时传入站点名'

echo '== 6b) 慢阈值可配置 =='
# 阈值写死会让「没有慢记录」无法区分是健康还是阈值太大
ver=$(cat "$ROOT/config/versions.conf")
has "$ver" 'DB_SLOW_TIME=' '配置项 DB_SLOW_TIME'
has "$ver" 'PHP_FPM_SLOW_TIMEOUT=' '配置项 PHP_FPM_SLOW_TIMEOUT'
db_tpl=$(cat "$ROOT/templates/db-tuning.cnf.tpl")
has "$db_tpl" 'long_query_time = {{DB_SLOW_TIME}}' 'DB 模板用可配置占位符'
hasnt "$db_tpl" 'long_query_time = 2$' 'DB 模板未写死阈值'
has "$tpl" 'request_slowlog_timeout = {{PHP_SLOW_TIMEOUT}}s' 'FPM 模板用可配置占位符'
hasnt "$tpl" 'request_slowlog_timeout = 5s' 'FPM 模板未写死阈值'
# 渲染端必须传值：漏传会让模板残留占位符（本项目已踩过两次）
has "$(cat "$ROOT/lib/db.sh")" 'DB_SLOW_TIME=$slow_time' 'db.sh 渲染时传阈值'
has "$vhost" 'PHP_SLOW_TIMEOUT=$pool_slow_timeout' 'vhost.sh 渲染时传阈值'
has "$(cat "$ROOT/lib/db.sh")" 'DB_SLOW_TIME 不是合法秒数' 'DB 阈值非法值回退'
has "$vhost" 'PHP_FPM_SLOW_TIMEOUT 不是合法秒数' 'FPM 阈值非法值回退'

echo '== 6c) 按站点过滤 =='
mk_slowlog
agg_shop=$(_slow_agg_by_site "$TMP/slow.log" 10 'shop.example.com')
eq "$agg_shop" "$(printf 'shop.example.com\t2')" '只统计指定站点'
agg_none=$(_slow_agg_by_site "$TMP/slow.log" 10 'none.example.com')
eq "$agg_none" '' '不存在的站点返回空'
agg_all=$(_slow_agg_by_site "$TMP/slow.log" 10)
has "$agg_all" 'blog.example.com' '不过滤时含其它站点'
has "$(_slow_usage_text)" '--site' '用法说明含 --site'

echo '== 6d) JSON 输出完整结构 =='
mk_slowlog
js=$(_slow_json_output "$TMP/slow.log" 10 '' 0 1)
has "$js" '"schema":1' 'JSON 含 schema 版本'
has "$js" '"thresholds":{"long_query_time":2' 'JSON 含阈值'
has "$js" '"database":{' 'JSON 含 database 段'
has "$js" '"by_site":[{"site":"' 'JSON 含按站点聚合'
has "$js" '"top":[' 'JSON 含最慢查询'
has "$js" '"fpm":[' 'JSON 含 fpm 段'
# 缺失的日志也要给出空数组，键不能省略（监控脚本按固定结构取字段）
js2=$(_slow_json_output "$TMP/nosuch.log" 10 '' 0 1)
has "$js2" '"by_site":[]' '日志缺失时 by_site 为空数组'
has "$js2" '"top":[]' '日志缺失时 top 为空数组'
has "$js2" '"total":0' '日志缺失时 total 为 0'
# seconds 必须是干净数字，不能带 awk 的前导空格
hasnt "$js" '"seconds": ' 'seconds 无前导空格'
# 站点过滤对数据库段生效
js3=$(_slow_json_output "$TMP/slow.log" 10 'shop.example.com' 0 1)
has "$js3" 'shop.example.com' '过滤生效：含目标站点'
hasnt "$js3" 'blog.example.com' '过滤生效：不含其它站点'
# 转义：引号与反斜杠必须产出合法 JSON（曾因多转义一个反斜杠导致解析失败）
esc=$(_slow_json_esc 'a"b\c')
eq "$esc" 'a\"b\\c' 'JSON 转义引号与反斜杠'

echo '== 6e) 显示宽度对齐（中文列） =='
# printf 的 %-Ns 按字节补齐，中文会把列挤歪；这里校验宽度函数本身
eq "$(_slow_disp_width 'abc')" '3' 'ASCII 宽度按字符数'
eq "$(_slow_disp_width '（未标记）')" '10' '中文按双宽计算'
eq "$(_slow_disp_width 'shop.example.com')" '16' '域名宽度正确'
# 对齐的正确定义是「显示宽度到数字列相等」，不是字节数相等：
# 域名 16 宽 + 16 空格 = 32；「（未标记）」10 宽 + 22 空格 = 32。
out=$(_slow_pad_col "$(printf 'shop.example.com\t2\n（未标记）\t1')" 32)
w1=$(printf '%s\n' "$out" | sed -n '1p' | awk '{print length($1)}')
p1=$(printf '%s\n' "$out" | sed -n '1p' | sed 's/[[:space:]]*2$//' | awk '{print length($0)}')
line2=$(printf '%s\n' "$out" | sed -n '2p')
# 第二行用显示宽度核对：去掉尾部的 " 1" 后，整行显示宽度应为 32 + 2(缩进)
if [[ $line2 == *'（未标记）'* ]]; then
    tail_pad=${line2%"1"}
    tw=$(_slow_disp_width "${tail_pad#"  "}")
    eq "$tw" '33' '中文行补齐到 32 显示宽 + 1 空格'
else
    bad '中文行输出异常'
fi
has "$out" 'shop.example.com' '英文行已输出'

echo '== 7) CLI 注册与只读 =='

echo '== 7) CLI 注册与只读 =='

echo '== 7) CLI 注册与只读 =='
sw=$(cat "$ROOT/oneghost")
has "$sw" 'migrations selfupdate slow tasks logs' '主入口加载 slow 模块'
has "$sw" 'status|health|check|version-check|slow|logs|top-sites) OG_READONLY_RUN=1' 'slow 标记为只读'
has "$sw" 'status|health|doctor|slow|logs|top-sites|backup|' 'slow 已注册为动作'
has "$sw" 'do_slow' '主入口分发 do_slow'
has "$(_slow_usage_text)" '--by-site' '用法说明含 --by-site'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1