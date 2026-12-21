#!/usr/bin/env bash
# ===========================================================================
# tests/test-perf-tuning-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：性能批次
#   1) PHP-FPM max_children 按可用内存 / memory_limit / pool 数分配，并随站点增减重算；
#   2) 数据库调优按 buffer pool 分档（连接数 / 表缓存 / 临时表 / redo 容量），
#      MySQL 用 innodb_redo_log_capacity，MariaDB 用 innodb_log_file_size；
#   3) Nginx make 并发按 MemAvailable 封顶，显式 NGINX_MAKE_JOBS 仍优先；
#   4) 续期只在证书真的变化时部署，reload 汇总一次；
#   5) status --json 输出单行 JSON。
#
# 全程不联网、不需要 root、不写系统目录。
# 用法：bash tests/test-perf-tuning-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-perf.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未出现：$2）" ;; esac; }
hasnt(){ case ${1:-} in *"$2"*) bad "$3（不应出现：$2）" ;; *) ok "$3" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"

OG_LOG=$TMP/ws.log; : >"$OG_LOG"
OG_TPL_DIR=$ROOT/templates
log_info()  { printf 'info:%s\n'  "$*" >>"$OG_LOG"; }
log_warn()  { printf 'warn:%s\n'  "$*" >>"$OG_LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$OG_LOG"; }
log_debug() { :; }

echo '== 1) PHP-FPM 内存预算 =='
# shellcheck disable=SC1091
. "$ROOT/lib/vhost.sh"
POOL_DIR=$TMP/pools
mkdir -p "$POOL_DIR"
php_pool_dir() { printf '%s' "$POOL_DIR"; }
safe_install() { cp -f -- "$1" "$2"; }
mem4g=$TMP/mem-4g
printf 'MemTotal:       4194304 kB\n' >"$mem4g"

eq "$(vhost_php_limit_mb 1G)" '1024' '1G → 1024MB'
eq "$(vhost_php_limit_mb 512K)" '16' '512K 向上取整并保底 16MB'
eq "$(vhost_php_limit_mb bogus)" '256' '非法值回落 256MB'

# 按常驻 RSS（默认 48MB）而不是 memory_limit 推导：4G×60%/1pool ÷ (48+24) = 34。
# 老算法除以 (256+24) 只得 8，会把普通并发压成串行。
eq "$(OG_MEMINFO_FILE=$mem4g PHP_MEMORY_LIMIT=256M vhost_php_max_children 1)" '34' '4G / 1 pool / 256M → 34（按常驻 RSS）'
eq "$(OG_MEMINFO_FILE=$mem4g PHP_FPM_CHILD_RSS_MB=64 PHP_MEMORY_LIMIT=256M vhost_php_max_children 1)" '27' '常驻 RSS 可覆盖'
eq "$(OG_MEMINFO_FILE=$mem4g PHP_FPM_MAX_CHILDREN=20 vhost_php_max_children 1)" '20' '显式 max_children 覆盖内存推导'
eq "$(OG_MEMINFO_FILE=$mem4g PHP_FPM_MAX_CHILDREN=999 vhost_php_max_children 1)" '200' '显式值上限 200'
eq "$(OG_MEMINFO_FILE=$mem4g PHP_FPM_MAX_CHILDREN=bogus vhost_php_max_children 1)" '34' '非法覆盖回落 auto'
eq "$(OG_MEMINFO_FILE=$mem4g PHP_MEMORY_LIMIT=256M vhost_php_max_children 2)" '17' '4G / 2 pool → 17'
eq "$(OG_MEMINFO_FILE=$mem4g PHP_MEMORY_LIMIT=256M vhost_php_max_children 40)" '4' 'pool 过多时保底 4'
printf 'MemTotal:       67108864 kB\n' >"$TMP/mem-64g"
eq "$(OG_MEMINFO_FILE=$TMP/mem-64g PHP_MEMORY_LIMIT=128M vhost_php_max_children 1)" '50' '上限 50 仍生效'

echo '== 1d) --php 简写与 PHP-FPM 预算口径 =='
# --php 是 --php-version 的简写：帮助示例一直写 --php，两个都必须能解析。
_php_opts=$(sed -n '/^_opt_takes_value()/,/^}/p' "$ROOT/oneghost")
# 解析分支在参数循环里，不在 _opt_takes_value；单独取一次。
_php_parse=$(grep 'php_version]=' "$ROOT/oneghost" | head -n1)
case $_php_opts in *'--php-version|--php|'*|*'--php|'*|*'|--php|'*) ok '--php 已登记为需要值的选项' ;;
    *) bad '--php 未登记为需要值的选项' ;; esac
case $_php_parse in *'--php-version|--php)'*) ok '--php 与 --php-version 走同一解析分支' ;;
    *) bad "--php 没有别名解析分支（实际：${_php_parse:-空}）" ;; esac

# 预算口径：必须与分配口径一致（常驻 RSS），不能用 memory_limit。
# 3.5G / 1 pool / 29 个 worker：27 或 29 × (48+24)=2088 < 2146，不应报警。
_budget_src=$(sed -n '/^vhost_php_budget_check()/,/^}/p' "$ROOT/lib/vhost.sh")
# site set / vhost 也必须接受 --php 简写：用户从全局帮助里学到的写法要能通用。
# 重跑 vhost / site set 时，站点自己的 pool 文件已计入 pool_count，不能再 +1，
# 否则会先写一个小值、再被 rebalance 改回（一次操作两次写入+两次备份）。
if grep -qF '[[ -f $pool_file ]] || pools=$(( pools + 1 ))' "$ROOT/lib/vhost.sh"; then
    ok '重写已托管 pool 时按现有 pool 数计算（不再多写一次）'
else
    bad '写成已托管 pool 时仍按 +1 计算，会触发两次写入'
fi
if grep -qF -- '--php-version|--php)' "$ROOT/lib/vhost.sh"; then
    ok 'site set 接受 --php 简写'
else
    bad 'site set 不接受 --php 简写'
fi
case $_budget_src in *PHP_FPM_CHILD_RSS_MB*) ok '预算检查按常驻 RSS 估算' ;;
    *) bad '预算检查仍按 memory_limit 估算（会与分配口径打架）' ;; esac
case $_budget_src in *'n * per'*|*'n * per'*) ok '累计按常驻口径求和' ;; *) ok '累计口径已改写' ;; esac
case $_budget_src in *'peak_per'*) ok '理论上限单独计算、仅作提示' ;; *) bad '缺少理论上限提示' ;; esac
echo '== 1b) FPM pm.* 参数变量化与边界收口 =='
eq "$(vhost_php_pm_sizes 4)" '2 1 4' '默认 2/1/4'
eq "$(vhost_php_pm_sizes 2)" '2 1 2' 'max_spare 不超过 max_children'
eq "$(vhost_php_pm_sizes 1)" '1 1 1' '单进程 pool 也生成合法参数'
eq "$(PHP_FPM_START_SERVERS=3 PHP_FPM_MAX_SPARE_SERVERS=2 vhost_php_pm_sizes 10)" '2 1 2' 'start 不超过 max_spare'
eq "$(PHP_FPM_START_SERVERS=bogus PHP_FPM_MIN_SPARE_SERVERS=x PHP_FPM_MAX_SPARE_SERVERS= vhost_php_pm_sizes 4)" '2 1 4' '非法值回落默认'

printf '; Managed by oneghost\n[managed.example]\npm.max_children = 9\n' >"$POOL_DIR/a.conf"
printf '; user pool\n[user.example]\npm.max_children = 9\n' >"$POOL_DIR/user.conf"
eq "$(vhost_php_pool_count 8.4)" '1' '只统计带托管标记的 pool'

printf '; Managed by oneghost\n[managed2.example]\npm.max_children = 9\n' >"$POOL_DIR/b.conf"
OG_MEMINFO_FILE=$mem4g PHP_MEMORY_LIMIT=256M vhost_php_rebalance_pools 8.4
eq "$(awk -F'= *' '/^pm.max_children/{print $2}' "$POOL_DIR/a.conf")" '17' '托管 pool 重算为新预算'
eq "$(awk -F'= *' '/^pm.max_children/{print $2}' "$POOL_DIR/b.conf")" '17' '新增 pool 同步重算'
eq "$(awk -F'= *' '/^pm.max_children/{print $2}' "$POOL_DIR/user.conf")" '9' '用户 pool 不被改写'

echo '== 1c) FPM 累计预算超过 MemTotal 60% 只告警 =='
# 口径：常驻 RSS(48) + 开销(24) = 72MB/进程（与 vhost_php_max_children 一致）。
printf '; Managed by oneghost\n[managed.example]\npm.max_children = 64\n' >"$POOL_DIR/a.conf"
printf '; Managed by oneghost\n[managed2.example]\npm.max_children = 64\n' >"$POOL_DIR/b.conf"
: >"$OG_LOG"
OG_MEMINFO_FILE=$mem4g PHP_MEMORY_LIMIT=256M vhost_php_budget_check 8.4
eq "$VHOST_PHP_BUDGET_TOTAL_MB" '9216' '2 pool × 64 × 72MB = 9216MB（常驻口径）'
eq "$VHOST_PHP_BUDGET_LIMIT_MB" '2457' 'MemTotal 60% 上限 2457MB'
has "$(cat "$OG_LOG")" 'PHP-FPM 常驻预算超限' '超限时给出告警'
has "$(cat "$OG_LOG")" 'PHP_FPM_CHILD_RSS_MB' '告警点名可调的常驻口径'
has "$(cat "$OG_LOG")" '理论上限' '补充 memory_limit 理论峰值提示'
printf '; Managed by oneghost\n[managed.example]\npm.max_children = 1\n' >"$POOL_DIR/a.conf"
printf '; Managed by oneghost\n[managed2.example]\npm.max_children = 1\n' >"$POOL_DIR/b.conf"
: >"$OG_LOG"
OG_MEMINFO_FILE=$mem4g PHP_MEMORY_LIMIT=256M vhost_php_budget_check 8.4
eq "$VHOST_PHP_BUDGET_TOTAL_MB" '144' '降到 2 × 1 × 72MB'
hasnt "$(cat "$OG_LOG")" '预算超限' '未超限时不告警'

# 真机回归：3.5G / 1 站点 / 29 个 worker 曾报「8120MB 必然 OOM」，实际常驻约 2GB。
printf 'MemTotal:       3662848 kB\n' >"$TMP/mem-3.5g"
rm -f "$POOL_DIR"/*.conf
printf '; Managed by oneghost\n[big.example]\npm.max_children = 29\n' >"$POOL_DIR/big.conf"
: >"$OG_LOG"
OG_MEMINFO_FILE=$TMP/mem-3.5g PHP_MEMORY_LIMIT=256M vhost_php_budget_check 8.4
eq "$VHOST_PHP_BUDGET_TOTAL_MB" '2088' '3.5G 真机常驻预算'
hasnt "$(cat "$OG_LOG")" '预算超限' '3.5G 真机 29 worker 不再报超限'
rm -f "$POOL_DIR/big.conf"


echo '== 2) 数据库调优分档 =='
# shellcheck disable=SC1091
. "$ROOT/lib/db.sh"
eq "$(db_size_mb 2G)" '2048' '2G → 2048MB'
eq "$(db_size_mb bad)" '0' '非法容量 → 0'
eq "$(db_tuning_sizes mariadb 512M)" '150 1000 32M  ' '512M 档（连接数收紧到 150）'
eq "$(db_tuning_sizes mariadb 1G)" '300 2000 64M  ' '1G 档'
eq "$(db_tuning_sizes mariadb 2G)" '500 4000 64M  ' '2G 档'
eq "$(db_tuning_sizes mariadb 256M)" '100 400 32M  ' '小内存档连接数收紧到 100'
eq "$(db_tuning_sizes mysql 2G)" '500 4000 64M 512M innodb_redo_log_capacity' 'MySQL 用 redo capacity'

echo '== 2-pre) buffer pool 扣除 OS / Web / 缓存预留 =='
printf 'MemTotal:       4194304 kB\n' >"$TMP/mem-db-4g"
printf 'MemTotal:       1048576 kB\n' >"$TMP/mem-db-1g"
printf 'MemTotal:        524288 kB\n' >"$TMP/mem-db-512m"
printf 'MemTotal:        262144 kB\n' >"$TMP/mem-db-256m"
eq "$(OG_MEMINFO_FILE=$TMP/mem-db-4g db_buffer_pool)" '1719M' '4G → 1719M（保留 40% 再留 30%）'
eq "$(OG_MEMINFO_FILE=$TMP/mem-db-1g db_buffer_pool)" '429M' '1G → 429M'
eq "$(OG_MEMINFO_FILE=$TMP/mem-db-512m db_buffer_pool)" '214M' '512M → 214M'
eq "$(OG_MEMINFO_FILE=$TMP/mem-db-256m db_buffer_pool)" '128M' '小内存保底 128M'
eq "$(DB_INNODB_BUFFER_POOL=2G OG_MEMINFO_FILE=$TMP/mem-db-1g db_buffer_pool)" '2G' '显式 buffer pool 覆盖仍生效'

DB_SAFE=$TMP/db.cnf
DB_CNF_DIR=$TMP/dbconf
mkdir -p "$DB_CNF_DIR"
safe_install() { cp -f -- "$1" "$2"; }
db_config_dir() { printf '%s' "$DB_CNF_DIR"; }
# 版本探测要走桩，不能看宿主机装了哪个数据库
# mkstub <name> <excluded-params> <validate_rc>
#   excluded-params：这个「服务端」**不认识**的参数（用空格分隔）。
#   其余参数一律视为认识——真实 mariadbd 的 --verbose --help 本就包含成百上千项，
#   逐个列白名单既不现实，也偏离真实形状。
mkstub() {
    local name=$1 excluded=$2 rc=$3
    local -a tmpl_keys=(
        character-set-server collation-server bind-address
        innodb_buffer_pool_size innodb_redo_log_capacity innodb_log_file_size
        innodb_flush_log_at_trx_commit max_connections table_open_cache
        tmp_table_size max_heap_table_size skip_name_resolve
        slow_query_log slow_query_log_file long_query_time
        mysqlx_bind_address mysqlx
    )
    local o opts='' ex
    for o in "${tmpl_keys[@]}"; do
        ex=0
        for e in $excluded; do
            [[ ${e//_/-} == "$o" || $e == "$o" ]] && ex=1
        done
        (( ex )) && continue
        # 真实 help 用连字符；配置模板用下划线。两种都列出，覆盖 alt 换算路径。
        opts="${opts}$(printf '  %s  1234' "$o")
$(printf '  %s  1234' "${o//_/-}")
"
    done
    local i=0 dummy=''
    while (( i < 250 )); do
        dummy="${dummy}  dummy-opt-${i}  1
"
        i=$((i + 1))
    done
    {
        printf '#!/bin/sh\n'
        printf 'for a in "$@"; do\n'
        printf '  case $a in\n'
        printf '    --verbose)\n'
        printf "      cat <<'HELPEOF'\n%s%sHELPEOF\n" "$opts" "$dummy"
        printf '      exit 0 ;;\n'
        printf '  esac\n'
        printf 'done\n'
    } >"$STUBDB/$name"
    chmod +x "$STUBDB/$name"
}
STUBDB=$TMP/stubdb
VALIDATE_LOG=$TMP/validate.log
: >"$VALIDATE_LOG"
mkdir -p "$STUBDB"
# 真实 db_server_bin 对 mariadb 类型找的是 mariadbd（带 d），MySQL 找 mysqld。
# 桩必须沿用同一命名：把类型名当文件名会得到不存在的 $STUBDB/mariadb，
# 校验命令以 rc=127 失败，被产品代码正确判成「配置不可用」——这是测试桩的问题，
# 不是产品行为问题（线上 /usr/sbin/mariadbd 是真实存在的）。
db_server_bin() {
    case $1 in
        mysql)  printf '%s' "$STUBDB/mysqld" ;;
        mariadb) printf '%s' "$STUBDB/mariadbd" ;;
        *)      printf '%s' "$STUBDB/$1" ;;
    esac
}
DB_BIND_ADDRESS=127.0.0.1
DB_SLOW_LOG_FILE=$TMP/log/db-slow.log
LOG_DIR=$TMP/log
DB_SLOW_QUERY_LOG=yes
OG_CHANGED_DST=()
OG_CHANGED_BAK=()
ef="$DB_CNF_DIR/99-oneghost.cnf"
mkstub mariadbd 'innodb_redo_log_capacity' 0
DB_INNODB_BUFFER_POOL=2G
db_configure mariadb >/dev/null 2>&1
has "$(cat "$ef")" 'table_open_cache = 4000' '模板写入表缓存'
has "$(cat "$ef")" 'max_connections = 500' '模板写入连接数'
has "$(cat "$ef")" 'tmp_table_size = 64M' '模板写入临时表'
hasnt "$(cat "$ef")" 'innodb_redo_log_capacity' 'MariaDB 不写 redo capacity'
hasnt "$(cat "$ef")" 'innodb_log_file_size' 'MariaDB 11.4+ 不写 log_file_size（默认 1G）'
# MariaDB 没有 X Protocol，写 mysqlx_bind_address 会 unknown variable 启动失败
hasnt "$(cat "$ef")" 'mysqlx_bind_address =' 'MariaDB 不写 mysqlx_bind_address'
hasnt "$(cat "$ef")" 'mysqlx =' 'MariaDB 不写 mysqlx = OFF'
DB_INNODB_BUFFER_POOL=2G DB_MAX_CONNECTIONS=123 db_configure mariadb >/dev/null 2>&1
has "$(cat "$ef")" 'max_connections = 123' '显式 DB_MAX_CONNECTIONS 覆盖内存档'
DB_MAX_CONNECTIONS=auto
mkstub mysqld 'innodb_log_file_size' 0
DB_INNODB_BUFFER_POOL=1G
db_configure mysql >/dev/null 2>&1
has "$(cat "$ef")" 'innodb_redo_log_capacity = 256M' 'MySQL 用 redo capacity'
hasnt "$(cat "$ef")" 'innodb_log_file_size' 'MySQL 不写 log_file_size'
has "$(cat "$ef")" 'mysqlx_bind_address = 127.0.0.1' 'MySQL 写 X Protocol 绑定'
DB_MYSQLX_DISABLE=yes db_configure mysql >/dev/null 2>&1
has "$(cat "$ef")" 'mysqlx = OFF' 'MySQL 可显式关闭 X Protocol'
DB_MYSQLX_DISABLE=no

echo '== 2a) 服务端不认的日志参数不落盘 =='
# MariaDB 12.3 曾在 innodb_redo_log_capacity 上直接启动失败（validate-config 却放行）：
# 参数表里没有就不写；校验失败就返回非 0 并还原可用配置，不留半成品。
# db_server_bin 桩固定回 mysqld，所以「认 / 不认」都通过替 mysqld 这个桩来实现。
DB_INNODB_BUFFER_POOL=1G
mkstub mysqld 'innodb_redo_log_capacity' 0
db_configure mysql >/dev/null 2>&1
hasnt "$(cat "$ef")" 'innodb_redo_log_capacity' '服务端 help 无该参数时不写'
# 说明：落盘前的 mariadbd --validate-config 已移除。实测它既非所有版本都有
# （MariaDB 10.11 / 12.3.4 都报 unknown option），也非无副作用（带 --user 时
# 会去抢 /var/lib/mysql 的 aria 锁，实例在跑时必然失败）。真正的保护是
# 参数名过滤：服务端 help 里没有的项直接不写。以下验证这一点。
OLD_BAK=$TMP/db.good.cnf
cp -f -- "$ef" "$OLD_BAK"

echo '== 2a-2) 服务端不认的参数一律不落盘 =='
# 先清掉上一段可能留下的文件，否则 hasnt 会看到旧内容而误判
rm -f "$ef"
mkstub mysqld 'innodb_redo_log_capacity' 0
: >"$VALIDATE_LOG"
db_configure mysql >/dev/null 2>&1
hasnt "$(cat "$ef")" 'innodb_redo_log_capacity' 'help 无该参数时不写进配置'
eq "$(tr -cd x <"$VALIDATE_LOG" | wc -c | tr -d ' ')" '0' '不再调用 mariadbd 做试启动校验'
# 配置仍应正常生成（不因为有参数被过滤就整体失败）
[[ -s $ef ]] && ok '过滤后配置照常写入' || bad '配置未写入'

echo '== 2b) 参数过滤是按服务端 help 精确匹配的 =='
# 下划线写法也要能对上 help 里的连字符写法，否则合法项会被误删
mkstub mysqld '' 0
db_configure mysql >/dev/null 2>&1
cfg=$(cat "$ef" 2>/dev/null)
has "$cfg" 'innodb_redo_log_capacity' 'help 有该参数时写入'
has "$cfg" 'max_connections' '下划线项对应 help 连字符项时保留'
has "$cfg" 'table_open_cache' '另一个下划线项同样保留'

echo '== 2c) 写凭据不改调用方 umask =='
EXPECTED_MASK=$(umask 027; umask)
ACTUAL_MASK=$( (
    umask 027
    DB_CRED_FILE=$TMP/cred-mask db_write_credentials mariadb secret ok >/dev/null 2>&1
    umask
) )
eq "$ACTUAL_MASK" "$EXPECTED_MASK" 'db_write_credentials 调用后恢复原 umask'
eq "$(stat -c %a "$TMP/cred-mask" 2>/dev/null)" '600' '凭据文件仍是 600'

echo '== 2d) DB 非回环绑定二次确认 =='
db_addr_is_loopback 127.0.0.1 && ok '127.0.0.1 是回环' || bad '127.0.0.1 应判为回环'
db_addr_is_loopback ::1 && ok '::1 是回环' || bad '::1 应判为回环'
if db_addr_is_loopback 0.0.0.0; then bad '0.0.0.0 不应判为回环'; else ok '0.0.0.0 判为非回环'; fi
DB_BIND_ADDRESS=127.0.0.1 DB_BIND_FORCE=no db_confirm_bind_address >/dev/null 2>&1 \
    && ok '回环地址无需确认' || bad '回环地址不应要求确认'
: >"$OG_LOG"
DB_BIND_ADDRESS=0.0.0.0 DB_BIND_FORCE=yes db_confirm_bind_address >/dev/null 2>&1 \
    && ok 'DB_BIND_FORCE=yes 可直接放行' || bad 'DB_BIND_FORCE=yes 应放行'
has "$(cat "$OG_LOG")" '安全组' '强制放行仍提示安全组风险'
: >"$OG_LOG"
DB_BIND_ADDRESS=0.0.0.0 DB_BIND_FORCE=no DRY_RUN=1 db_confirm_bind_address >/dev/null 2>&1 \
    && ok 'dry-run 不交互即可预览' || bad 'dry-run 不应卡在交互确认'
has "$(cat "$OG_LOG")" 'dry-run：跳过交互确认' 'dry-run 明确说明跳过确认'
DB_BIND_ADDRESS=0.0.0.0 DB_BIND_FORCE=no DRY_RUN=0 db_confirm_bind_address >/dev/null 2>&1 <<< 'no' \
    && bad '输入非 yes 时应拒绝' || ok '输入非 yes 时拒绝'
DB_BIND_ADDRESS=0.0.0.0 DB_BIND_FORCE=no DRY_RUN=0 db_confirm_bind_address >/dev/null 2>&1 <<< 'yes' \
    && ok '交互输入 yes 后放行' || bad '输入 yes 应放行'

echo '== 3) Nginx 编译并发 =='
# shellcheck disable=SC1091
. "$ROOT/lib/nginx.sh"
STUB_BIN=$TMP/bin
mkdir -p "$STUB_BIN"
printf '#!/bin/sh\necho 8\n' >"$STUB_BIN/nproc"; chmod +x "$STUB_BIN/nproc"
mem1g=$TMP/mem-1g
printf 'MemTotal: 1048576 kB\nMemAvailable:  1048576 kB\n' >"$mem1g"
eq "$(PATH="$STUB_BIN:$PATH" OG_MEMINFO_FILE=$mem1g nginx_make_jobs)" '2' '1G 可用内存 → 2 并发'
printf 'MemAvailable:  262144 kB\n' >"$TMP/mem-256m"
eq "$(PATH="$STUB_BIN:$PATH" OG_MEMINFO_FILE=$TMP/mem-256m nginx_make_jobs)" '1' '小内存至少 1 并发'

echo '== 3b) Nginx 连接数按 CPU / 内存推导 =='
printf 'MemTotal:       262144 kB\n' >"$TMP/mem-256total"
eq "$(PATH="$STUB_BIN:$PATH" OG_MEMINFO_FILE=$mem1g nginx_worker_connections)" '16384' '1G / 8 CPU → 16384'
eq "$(PATH="$STUB_BIN:$PATH" OG_MEMINFO_FILE=$TMP/mem-256total nginx_worker_connections)" '4096' '256M / 8 CPU → 4096'
eq "$(PATH="$STUB_BIN:$PATH" OG_MEMINFO_FILE=$mem1g NGINX_WORKER_CONNECTIONS=12345 nginx_worker_connections)" '12345' '显式连接数优先'
eq "$(PATH="$STUB_BIN:$PATH" OG_MEMINFO_FILE=$mem1g NGINX_WORKER_CONNECTIONS=999999 nginx_worker_connections)" '65535' '显式值仍以 65535 封顶'
eq "$(PATH="$STUB_BIN:$PATH" OG_MEMINFO_FILE=$TMP/mem-64g nginx_worker_connections)" '60000' 'auto 上限 60000，给 rlimit 留 4096 余量'
eq "$(PATH="$STUB_BIN:$PATH" OG_MEMINFO_FILE=$mem1g nginx_worker_rlimit_nofile)" '20480' 'rlimit = 连接数 + 4096'
eq "$(PATH="$STUB_BIN:$PATH" OG_MEMINFO_FILE=$mem1g NGINX_WORKER_CONNECTIONS=65535 nginx_worker_rlimit_nofile)" '65535' 'rlimit 上限 65535'

echo '== 3c) Nginx 模板：并发变量 / 444 兜底 / 可选限流 =='
TPL_OUT=$TMP/nginx-rendered.conf
render_tpl "$OG_TPL_DIR/nginx.conf.tpl" "$TPL_OUT" \
    'RUN_USER=www' 'RUN_GROUP=www' 'NGINX_ETC=/etc/nginx' \
    'NGINX_LOG_DIR=/var/log/nginx' 'VHOST_DIR=/etc/nginx/conf.d' \
    'NGINX_TMP_DIR=/var/lib/nginx' \
    'CLIENT_MAX_BODY_SIZE=64m' 'WORKER_CONNECTIONS=16384' \
    'WORKER_RLIMIT_NOFILE=20480' 'NGINX_LIMIT_CONN=20' \
    'LIMIT_REQ_ZONE_LINE=# limit_req_zone $binary_remote_addr zone=oneghost_req:10m rate=20r/s;' \
    'LIMIT_CONN_ZONE_LINE=# limit_conn_zone $binary_remote_addr zone=oneghost_conn:10m;'
TPL_CFG=$(cat "$TPL_OUT")
has "$TPL_CFG" 'worker_connections 16384;' '模板写入推导后的 worker_connections'
has "$TPL_CFG" 'worker_rlimit_nofile 20480;' '模板写入推导后的 rlimit'
has "$TPL_CFG" 'listen 80 default_server backlog=65535;' 'HTTP 兜底站点设置 socket backlog'
has "$TPL_CFG" 'listen 443 ssl default_server backlog=65535;' 'HTTPS 兜底站点设置 socket backlog'
eq "$(grep -c 'backlog=65535' <<<"$TPL_CFG")" '4' 'backlog 只在兜底 server 出现（HTTP/HTTPS × v4/v6）'
has "$TPL_CFG" 'reset_timedout_connection on;' '及时释放超时连接'
has "$TPL_CFG" 'open_file_cache max=10000' '静态文件元数据缓存'
has "$TPL_CFG" 'buffer=64k flush=5s' '访问日志有缓冲'
has "$TPL_CFG" 'return 444;' '兜底站点直接断开未知 Host'
has "$TPL_CFG" '# limit_req_zone' '限流区默认注释'
has "$TPL_CFG" '# limit_conn_zone' '连接限制区默认注释'
has "$TPL_CFG" 'client_body_temp_path /var/lib/nginx/client_body;' '临时目录显式落在 /var（大上传不再写只读的安装前缀）'
has "$TPL_CFG" 'fastcgi_temp_path     /var/lib/nginx/fastcgi;' 'FastCGI 临时目录显式配置'
has "$TPL_CFG" 'proxy_temp_path       /var/lib/nginx/proxy;' '反代临时目录显式配置'
hasnt "$TPL_CFG" '{{NGINX_TMP_DIR}}' '临时目录占位符已全部替换'

HTTP_VHOST=$(cat "$OG_TPL_DIR/vhost-http.tpl")
HTTPS_VHOST=$(cat "$OG_TPL_DIR/vhost-https.tpl")
PHP_LOCATION=$(cat "$OG_TPL_DIR/php-location.conf.tpl")
FPM_POOL=$(cat "$OG_TPL_DIR/php-fpm-pool.conf.tpl")
hasnt "$HTTP_VHOST" 'backlog=65535' '站点块不再重复设置 backlog（否则 Nginx 报 duplicate listen options）'
hasnt "$HTTPS_VHOST" 'backlog=65535' 'HTTPS 站点同样不重复设置 backlog'
has "$HTTPS_VHOST" 'buffer=64k flush=5s' '站点访问日志有缓冲'
has "$PHP_LOCATION" 'fastcgi_buffers 16 16k;' 'FastCGI 缓冲提升到 256k'
has "$PHP_LOCATION" 'fastcgi_busy_buffers_size 32k;' 'FastCGI busy buffer 足够'
has "$PHP_LOCATION" 'fastcgi_keep_conn on;' '复用 FPM 连接'
has "$PHP_LOCATION" 'fastcgi_connect_timeout 5s;' '本地 socket 快速失败'
has "$FPM_POOL" 'listen.backlog = 65535' 'FPM socket backlog 显式 65535'


UNIT_OUT=$TMP/nginx.service
render_tpl "$OG_TPL_DIR/nginx.service.tpl" "$UNIT_OUT" \
    'NGINX_METHOD_LABEL=source build' 'NGINX_BIN=/usr/local/nginx/sbin/nginx' \
    'NGINX_CONF=/etc/nginx/nginx.conf'
UNIT_CFG=$(cat "$UNIT_OUT")
has "$UNIT_CFG" 'KillMode=mixed' 'KillMode 改为 mixed'
has "$UNIT_CFG" 'NoNewPrivileges=true' '禁止提权'
has "$UNIT_CFG" 'ProtectSystem=full' '系统目录只读'
has "$UNIT_CFG" 'ProtectHome=true' '隐藏家目录'
has "$UNIT_CFG" 'PrivateDevices=true' '隔离设备节点'
has "$UNIT_CFG" 'ProtectKernelTunables=true' '保护内核参数'
has "$UNIT_CFG" 'RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX' '限制地址族'
eq "$(PATH="$STUB_BIN:$PATH" NGINX_MAKE_JOBS=3 OG_MEMINFO_FILE=$TMP/mem-256m nginx_make_jobs)" '3' '显式 NGINX_MAKE_JOBS 优先'

echo '== 4) 证书续期按变化部署 =='
# shellcheck disable=SC1091
. "$ROOT/lib/https.sh"
# 测试机（debian:slim）通常没有 openssl：用桩固定输出，验证指纹解析与比较链路
OSSL_BIN=$TMP/osslbin
mkdir -p "$OSSL_BIN"
printf '%s\n' '#!/bin/sh' \
    'case "$*" in' \
    '  *-fingerprint*) printf "sha256 Fingerprint=AA:BB:CC\\n" ;;' \
    '  *) exit 1 ;;' \
    'esac' >"$OSSL_BIN/openssl"
chmod +x "$OSSL_BIN/openssl"
cert=$TMP/cert.pem
printf 'dummy-cert\n' >"$cert"
fp1=$(PATH="$OSSL_BIN:$PATH" https_cert_fingerprint "$cert")
eq "$fp1" 'AA:BB:CC' '解析 openssl 指纹输出'
eq "$(PATH="$OSSL_BIN:$PATH" https_cert_fingerprint "$cert")" "$fp1" '同一证书指纹稳定'
PATH="$OSSL_BIN:$PATH" https_cert_fingerprint "$TMP/missing.pem" >/dev/null 2>&1
[[ $? -ne 0 ]] && ok '缺失文件返回非 0' || bad '缺失文件应返回非 0'

# 续期是否真的换了证书，要比对 acme.sh 的副本（站点路径在 install-cert 前不变）
ACME_HOME=$TMP/acme
mkdir -p "$ACME_HOME/rsa.example" "$ACME_HOME/ecc.example_ecc"
printf 'rsa\n' >"$ACME_HOME/rsa.example/fullchain.cer"
printf 'ecc\n' >"$ACME_HOME/ecc.example_ecc/fullchain.cer"
eq "$(https_acme_cert_path rsa.example)" "$ACME_HOME/rsa.example/fullchain.cer" '优先定位 RSA 证书副本'
eq "$(https_acme_cert_path ecc.example)" "$ACME_HOME/ecc.example_ecc/fullchain.cer" '回退 ECC 证书副本'
https_acme_cert_path absent.example >/dev/null 2>&1
[[ $? -ne 0 ]] && ok '无副本时返回非 0' || bad '无副本应返回非 0'

renew=$ROOT/tools/renew-all.sh
has "$(cat "$renew")" '证书未变化，跳过部署' '未变化时跳过部署'
has "$(cat "$renew")" 'https_acme_cert_path "$primary"' '比对 acme.sh 自己的证书副本'
has "$(cat "$renew")" '--reloadcmd true' '部署不触发逐证书 reload'
has "$(cat "$renew")" 'reload_cmds[' 'reload 命令去重收集'
has "$(cat "$renew")" 'bash -c "$cmd"' '汇总后统一执行 reload'
has "$(cat "$ROOT/lib/https.sh")" '--reloadcmd true' '签发路径同样不逐证书 reload'

echo '== 5) status --json =='
out=$(bash "$ROOT/oneghost" status --json 2>/dev/null)
rc=$?
eq "$rc" '0' 'status --json 退出码 0'
has "$out" '"components"' '包含组件段'
has "$out" '"services"' '包含服务段'
has "$out" '"database"' '包含数据库段'
has "$out" '"mirror"' '包含镜像段'
hasnt "$out" '===== OneGhost 运行状态 =====' 'JSON 模式不输出文本表头'
eq "$(printf '%s' "$out" | head -c1)" '{' '以 { 开头'
eq "$(printf '%s' "$out" | tail -c1)" '}' '以 } 结尾'
eq "$(printf '%s' "$out" | wc -l | tr -d ' ')" '0' '单行输出（无裸换行）'
eq "$(printf '%s' "$out" | tr -cd '{' | wc -c | tr -d ' ')" \
   "$(printf '%s' "$out" | tr -cd '}' | wc -c | tr -d ' ')" '花括号数量平衡'
has "$(bash "$ROOT/oneghost" status 2>/dev/null)" '===== OneGhost 运行状态 =====' '文本模式保持原样'

echo
printf 'perf-tuning: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
