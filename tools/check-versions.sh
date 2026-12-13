#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] tools/check-versions.sh 只能在 bash 下执行，请改用 bash。' >&2
    exit 1
fi
# ===========================================================================
# 组件版本核查：比对「本项目固定的版本」与「上游当前最新」
# ---------------------------------------------------------------------------
# 为什么需要：`oneghost version-check` 查的是**产品生命周期**
# （PHP 8.4 何时 EOL），不查补丁号。而「8.4.27 出了 8.4.28」这种事只能靠
# 逐个上游核对——手工做一次要开七八个网页，容易漏。
#
# 设计约定：
#  1) **只读**：不写任何配置文件、不改仓库。要改版本时人工改 conf 后提交。
#  2) 每个组件独立查询、独立超时：某个上游挂了不影响其它组件出结果。
#  3) 输出「当前 → 上游最新」，并标注是否需要动（update / ok / unknown）。
#  4) 不判断「该不该升」——LTS 与 rolling 的区别、EOL 日期这类判断留给人，
#     脚本只负责把事实摆出来（MariaDB 13.x 是 rolling 而非 LTS，就是这种坑）。
#
# 用法：
#   bash tools/check-versions.sh              # 查全部
#   bash tools/check-versions.sh php nginx    # 只查指定组件
#   bash tools/check-versions.sh --json       # 机器可读输出
#   bash tools/check-versions.sh --timeout 10 # 单个查询超时（默认 25 秒）
# ===========================================================================

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TIMEOUT=${OG_CHECK_TIMEOUT:-25}
JOBS=()
JSON=0
ONLY=()

say()  { printf '%s\n' "$*"; }
row()  { printf '  %-12s %-22s %-22s %s\n' "$@"; }

usage() {
    say '用法: bash tools/check-versions.sh [--json] [--timeout N] [组件...]'
    say ''
    say '组件: nginx php mariadb mysql postgresql maven node jdk composer redis memcached acme'
    say '不带组件参数时检查全部。'
}

while (($#)); do
    case $1 in
        --json)    JSON=1; shift ;;
        --timeout) TIMEOUT=${2:-25}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) say "未知选项：$1"; usage; exit 2 ;;
        *)  ONLY+=("$1"); shift ;;
    esac
done

want() {
    ((${#ONLY[@]} == 0)) && return 0
    local x
    for x in "${ONLY[@]}"; do [[ $x == "$1" ]] && return 0; done
    return 1
}

# 带超时的 HTTP GET，只取前 max 字节（上游 JSON 可能很大）
# 带超时的 HTTP GET。
# 注意：不要用 `curl ... | head -c` 再取 PIPESTATUS[0] —— head 读够字节就关闭
# 管道，curl 收到 SIGPIPE 退出码 141，函数被判成「查询失败」。
# 响应体越大（GitHub releases API、acme 仓库页）越容易中招，小响应反而正常，
# 这种「有的能查有的查不了」极难排查。改为先落临时文件再截断。
fetch() {
    local url=$1 limit=${2:-400000} tmp rc=0
    tmp=$(mktemp "${TMPDIR:-/tmp}/wscv.XXXXXX") || return 1
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 8 --max-time "$TIMEOUT" -o "$tmp" "$url" 2>/dev/null || rc=$?
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T "$TIMEOUT" -O "$tmp" "$url" 2>/dev/null || rc=$?
    else
        rm -f "$tmp"; return 1
    fi
    if (( rc == 0 )) && [[ -s $tmp ]]; then
        head -c "$limit" "$tmp"
    fi
    rm -f "$tmp"
    return $rc
}

# 与 fetch 相同，但可单独指定该次请求的超时秒数（个别上游响应特别大/慢时用）
fetch_long() {
    local url=$1 limit=${2:-400000} tmo=${3:-60} tmp rc=0
    tmp=$(mktemp "${TMPDIR:-/tmp}/wscv.XXXXXX") || return 1
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 10 --max-time "$tmo" -o "$tmp" "$url" 2>/dev/null || rc=$?
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T "$tmo" -O "$tmp" "$url" 2>/dev/null || rc=$?
    else
        rm -f "$tmp"; return 1
    fi
    if (( rc == 0 )) && [[ -s $tmp ]]; then
        head -c "$limit" "$tmp"
    fi
    rm -f "$tmp"
    return $rc
}

# 版本比较：a 是否大于 b（都在同一分支内比较补丁号）
ver_gt() {
    local a=$1 b=$2
    [[ $a == "$b" ]] && return 1
    local -a A B
    IFS=. read -r -a A <<<"$a"
    IFS=. read -r -a B <<<"$b"
    local i n=${#A[@]}
    (( ${#B[@]} > n )) && n=${#B[@]}
    for ((i = 0; i < n; i++)); do
        local x=${A[i]:-0} y=${B[i]:-0}
        # 非数字段（如 21.0.13.1 里的构建号）按数字前缀比较
        x=${x%%[!0-9]*}; y=${y%%[!0-9]*}
        x=${x:-0}; y=${y:-0}
        (( 10#$x > 10#$y )) && return 0
        (( 10#$x < 10#$y )) && return 1
    done
    return 1
}

# 结果收集：每个组件一行 status|name|current|latest|note
declare -a RESULTS=()
add_result() { RESULTS+=("$1|$2|$3|$4|$5"); }

# ---------------------------------------------------------------------------
# 各组件探测
# ---------------------------------------------------------------------------
# 从 conf 里读某个变量的值（去掉注释与引号）
conf_val() {
    local key=$1 file=$2 v=''
    [[ -f $file ]] || return 1
    v=$(sed -n "s/^${key}=\"\{0,1\}\([^\"]*\)\"\{0,1\}.*/\1/p" "$file" | head -n1)
    # 键不存在时必须返回非 0：sed 没有匹配也是退出码 0，直接返回会让
    # 调用方把空字符串当成合法取值（进而显示成 "当前版本为空"）。
    [[ -n $v ]] || return 1
    printf '%s' "$v"
}

probe_nginx() {
    local cur body latest stable mainline
    cur=$(conf_val NGINX_VERSION_DEFAULT "$ROOT/config/versions.conf")
    body=$(fetch 'https://nginx.org/en/download.html') || { add_result unknown nginx "$cur" '?' '查询失败'; return; }
    # 下载页里有 stable 与 mainline 两个版本号
    mainline=$(printf '%s' "$body" | grep -oE 'nginx-1\.[0-9]+\.[0-9]+\.tar\.gz' | sed 's/nginx-//;s/\.tar\.gz//' | sort -uV | tail -n1)
    stable=$(printf '%s' "$body" | grep -oE 'nginx-1\.[0-9]+\.[0-9]+\.tar\.gz' | sed 's/nginx-//;s/\.tar\.gz//' | sort -uV | grep -E '^1\.[0-9]*[02468]\.' | tail -n1)
    latest=${stable:-$mainline}
    local st=ok note=''
    [[ -n $latest && $cur != "$latest" ]] && { st=update; note="stable=$stable mainline=$mainline"; }
    add_result "$st" nginx "$cur" "${latest:-?}" "$note"
}

probe_php() {
    local body b cur latest st note
    body=$(fetch 'https://www.php.net/releases/index.php?json&version=8&max=12') \
        || { add_result unknown php '各分支' '?' '查询失败'; return; }
    local -a branches=(8.2 8.3 8.4 8.5 8.6)
    local -a parts=()
    st=ok; note=''
    for b in "${branches[@]}"; do
        # 分支内最新补丁：JSON 的键就是版本号
        latest=$(printf '%s' "$body" | grep -oE "\"${b//./\\.}\.[0-9]+\"" | tr -d '"' | sort -uV | tail -n1)
        cur=$(conf_val "PHP_SECURITY_MIN_${b//./}" "$ROOT/config/security.conf")
        [[ -n $cur ]] || cur=$(conf_val PHP_VERSION_DEFAULT "$ROOT/config/versions.conf")
        if [[ -z $latest ]]; then
            parts+=("$b:?")
        elif [[ -n $cur && $cur != "$latest" ]] && ver_gt "$latest" "$cur"; then
            st=update
            parts+=("$b:$cur→$latest")
        else
            parts+=("$b:$latest")
        fi
    done
    add_result "$st" php "$(conf_val PHP_VERSION_DEFAULT "$ROOT/config/versions.conf")" "${parts[*]}" '格式 分支:当前→最新'
}

# MariaDB 走官方 REST API，不再抓 archive.mariadb.org 的目录页。
# 目录页是动态加载的（目录列表由前端脚本拉取），curl 拿到的 HTML 里没有
# `mariadb-<版本>/` 条目，grep 必然空手而归——这就是此前每一轮都报
# 「查询失败」的原因，不是网络问题。
#   /rest-api/mariadb/<分支>/  → {"releases":{"12.3.4":{...},"12.3.3":{...}}}
#   /rest-api/mariadb/         → {"major_releases":[{"release_id":"12.3",
#                                  "release_status":"Stable",
#                                  "release_support_type":"Long Term Support",...}]}
# 分支接口只含该分支的已发布补丁，键名就是完整版本号，直接可比。
MARIADB_REST_BASE='https://downloads.mariadb.org/rest-api/mariadb'

# 从分支接口的 releases 键里取该分支最新补丁号。输出到 stdout，取不到返回 1。
# 单独成函数便于离线测试：喂固定 JSON 即可验证，不依赖网络。
mariadb_latest_in_branch() {
    local branch=${1:-} body=${2:-} re ver
    # 分支名来自配置，可能是空串；这里静默返回失败，由调用方给出提示。
    [[ -n $branch ]] || return 1
    re="\"${branch//./\\.}\.([0-9]+)\"[[:space:]]*:"
    ver=$(printf '%s' "$body" | grep -oE "$re" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | sort -uV | tail -n1)
    [[ -n $ver ]] || return 1
    printf '%s' "$ver"
}

# 从顶层接口取某个大版本的 support_type（Long Term Support / Rolling）。
# 取不到返回 1（调用方据此不标注，而不是写错信息）。
mariadb_support_type() {
    local branch=${1:-} body=${2:-} seg
    [[ -n $branch && -n $body ]] || return 1
    # major_releases 里每个对象是 {...} 单行 JSON；截取包含该 release_id 的那一段
    seg=$(printf '%s' "$body" | grep -oE "\{[^{}]*\"release_id\"[[:space:]]*:[[:space:]]*\"${branch//./\\.}\"[^{}]*\}")
    [[ -n $seg ]] || return 1
    seg=$(printf '%s' "$seg" | grep -oE '"release_support_type"[[:space:]]*:[[:space:]]*"[^"]*"' | sed 's/.*:[[:space:]]*"//;s/"$//')
    [[ -n $seg ]] || return 1
    printf '%s' "$seg"
}

# 顶层接口里编号最大的大版本。返回「大版本 状态」，例如 "13.2 RC"。
# 带状态是必要的：13.2 目前是 RC，只写 "13.2" 会让人把它当成可升级目标。
# 是否 EOL、是否 LTS 一律原样列出，由人判断。
mariadb_newest_major() {
    local body=${1:-} newest seg status
    newest=$(printf '%s' "$body" | grep -oE '"release_id"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+"' \
        | sed 's/.*:[[:space:]]*"//;s/"$//' | sort -uV | tail -n1)
    [[ -n $newest ]] || return 1
    seg=$(printf '%s' "$body" | grep -oE "\{[^{}]*\"release_id\"[[:space:]]*:[[:space:]]*\"${newest//./\\.}\"[^{}]*\}")
    status=$(printf '%s' "$seg" | grep -oE '"release_status"[[:space:]]*:[[:space:]]*"[^"]*"' | sed 's/.*:[[:space:]]*"//;s/"$//')
    printf '%s %s' "$newest" "${status:-未知}"
}

probe_mariadb() {
    local cur body latest newest st=ok support=''
    local note
    cur=$(conf_val MARIADB_VERSION_DEFAULT "$ROOT/config/versions.conf")
    [[ -n $cur ]] || cur='12.3'
    body=$(fetch "${MARIADB_REST_BASE}/${cur}/") \
        || { add_result unknown mariadb "$cur" '?' '查询失败'; return; }
    latest=$(mariadb_latest_in_branch "$cur" "$body") \
        || { add_result unknown mariadb "$cur" '?' "该分支无已发布版本（${cur}）"; return; }

    # 一个大版本接口，顺带拿 LTS/Rolling 标记与最新大版本；失败不影响主结果。
    # 注意 `|| newest=''` 这种写法救不了：`newest=$(...)` 先完成赋值（命令失败
    # 时变量就是空串），随后在 set -u 下对未赋值变量做参数展开会直接报
    # "unbound variable" 并中止整个探测。所以统一先赋默认值再 try。
    local majors=''
    support=''
    newest=''
    if majors=$(fetch "${MARIADB_REST_BASE}/") && [[ -n $majors ]]; then
        support=$(mariadb_support_type "$cur" "$majors" 2>/dev/null) || support=''
        newest=$(mariadb_newest_major "$majors" 2>/dev/null) || newest=''
    fi

    # 当前列显示「默认分支（该分支最新已发布版）」：只写 12.3 看不出补丁进度，
    # 只写 12.3.4 又看不出默认分支是哪个。
    local -a notes=()
    case $support in
        'Long Term Support') notes+=("LTS") ;;
        'Rolling')           notes+=("rolling，非 LTS，慎用于生产") ;;
        'RC')                notes+=("RC，非正式版") ;;
    esac
    # 变量名后紧跟中文时要用 ${}：全角字符会被 bash 当成变量名的一部分
    if [[ -n $newest && $newest != "$cur" ]]; then
        notes+=("上游最新大版本=${newest}")
    fi
    notes+=("分支 ${cur}")
    note=$(printf '%s' "${notes[0]}")
    local n
    for n in "${notes[@]:1}"; do note+="；${n}"; done
    add_result "$st" mariadb "${cur}（${latest}）" "$latest" "$note"
}

probe_mysql() {
    local cur body latest
    cur=$(conf_val MYSQL_VERSION_DEFAULT "$ROOT/config/versions.conf")
    body=$(fetch 'https://dev.mysql.com/downloads/mysql/') || { add_result unknown mysql "$cur" '?' '查询失败'; return; }
    latest=$(printf '%s' "$body" | grep -oE 'MySQL Community Server [0-9]+\.[0-9]+\.[0-9]+' | sed 's/.* //' | sort -uV | tail -n1)
    local st=ok note='按大版本分支取最新补丁'
    if [[ -n $latest && $latest != "$cur"* ]]; then
        # 上游最新是别的大版本（如 26.x）：这不是「同分支补丁更新」，
        # 标成 info 并说明，避免让人以为 8.4 分支落后了。
        st=info
        note="本项目默认 ${cur}；上游最新大版本 ${latest%%.*} 为不同分支"
    fi
    add_result "$st" mysql "$cur" "${latest:-?}" "$note"
}

probe_postgresql() {
    local cur body latest
    cur=$(conf_val POSTGRESQL_VERSION "$ROOT/config/versions.conf")
    body=$(fetch 'https://www.postgresql.org/versions.json') || { add_result unknown postgresql "$cur" '?' '查询失败'; return; }
    # 取仍受支持的最大大版本
    latest=$(printf '%s' "$body" | tr ',' '\n' | grep -oE '"major": *"[0-9]+"' | grep -oE '[0-9]+' | sort -n | tail -n1)
    local st=ok real=$cur
    # POSTGRESQL_VERSION=auto 表示「跟随发行版仓库」，此时没有一个确定的版本号可比：
    # 当前列如实写 auto，并在说明里点明上游最新大版本，避免让人以为项目锁在 auto。
    [[ $cur =~ ^[0-9]+$ ]] || real="auto"
    [[ -n $latest && $cur =~ ^[0-9]+$ ]] && (( latest > cur )) && st=update
    add_result "$st" postgresql "$real" "${latest:-?}" '本项目 auto=跟随发行版仓库；此列为上游最新大版本'
}

probe_maven() {
    local cur body latest
    cur=$(conf_val MAVEN_VERSION_CHOICES "$ROOT/config/runtimes.conf" | awk '{print $1}')
    body=$(fetch 'https://dlcdn.apache.org/maven/maven-3/') \
        || { add_result unknown maven "$cur" '?' '查询失败'; return; }
    latest=$(printf '%s' "$body" | grep -oE '3\.[0-9]+\.[0-9]+/' | tr -d '/' | sort -uV | tail -n1)
    local st=ok
    [[ -n $latest && $latest != "$cur" ]] && st=update
    add_result "$st" maven "$cur" "${latest:-?}" ''
}

probe_node() {
    local body
    # index.json 会随历史版本增长（已 >1MB），head -c 截断会切坏 JSON；
    # 官方另有 dist/latest 指针，但那是单版本。这里取完整 index 前若干条，
    # 并按「每个大版本第一条即是该分支最新」来读。
    body=$(fetch 'https://nodejs.org/dist/index.json' 2000000) \
        || { add_result unknown node '22/24/26' '?' '查询失败'; return; }
    local -a parts=()
    local v missing=0
    for v in 22 24 26; do
        local m
        m=$(printf '%s' "$body" | grep -oE "\"version\": *\"v${v}\.[0-9]+\.[0-9]+\"" | head -n1 | grep -oE "${v}\.[0-9]+\.[0-9]+")
        [[ -n $m ]] || missing=1
        parts+=("$v:${m:-?}")
    done
    local st=auto
    (( missing )) && st=unknown
    add_result "$st" node '22/24/26' "${parts[*]}" 'branch 策略自动取最新补丁'
}

probe_jdk() {
    local body
    local -a parts=()
    local v
    local missing=0
    for v in 17 21 25; do
        # GitHub API 对未鉴权请求有频率限制（60 次/小时），连续查多个仓库
        # 容易在中途开始 403。查不到就记 ?，但不因此把整行判成失败。
        # Adoptium 的 releases/latest 响应有 500~600KB（内含全部平台的资产清单），
        # 实测单次 23~27 秒；沿用全局 25 秒超时会稳定超时（rc=28）。
        # 这三个请求单独给足时间，避免「有时能查有时不能」。
        body=$(fetch_long "https://api.github.com/repos/adoptium/temurin${v}-binaries/releases/latest" 60000 75) \
            || { parts+=("$v:?"); ((missing++)); continue; }
        local tag
        tag=$(printf '%s' "$body" | grep -oE '"tag_name": *"jdk-[^"]*"' | head -n1 | awk -F'"' '{print $4}' | sed 's/^jdk-//')
        local cur
        cur=$(conf_val "JDK_SECURITY_MIN_${v}" "$ROOT/config/security.conf")
        [[ -n $tag ]] || ((missing++))
        # 上游 tag 形如 21.0.13.1+2：主版本号与前三个数字段与安全基线一致即视为对齐
        local mark=''
        if [[ -n $tag && -n $cur && ${tag%%+*} == "${cur%.}" ]]; then mark='(=)'; fi
        parts+=("$v:${cur:-?}→${tag:-?}$mark")
    done
    local st=auto
    (( missing )) && st=unknown
    add_result "$st" jdk '17/21/25' "${parts[*]}" '格式 分支:安全基线→上游tag'
}

probe_composer() {
    local cur body latest
    cur=$(conf_val COMPOSER_VERSION "$ROOT/config/versions.conf")
    body=$(fetch 'https://getcomposer.org/versions') || { add_result unknown composer "$cur" '?' '查询失败'; return; }
    latest=$(printf '%s' "$body" | grep -oE '"version": *"[0-9]+\.[0-9]+\.[0-9]+"' | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')
    local st=ok
    [[ -n $latest && $latest != "$cur" ]] && st=update
    add_result "$st" composer "$cur" "${latest:-?}" ''
}

probe_redis() {
    local body latest
    body=$(fetch 'https://api.github.com/repos/redis/redis/releases/latest' 60000) || { add_result unknown redis 'auto(8)' '?' '查询失败'; return; }
    # 注意 JSON 里可能有多个同名键（嵌套对象），sed 's/.*"//' 这类「贪婪吃掉到最后一个引号」
    # 的写法会把值删空。统一用：取第一个匹配 → 按引号切出最后一段。
    latest=$(printf '%s' "$body" | grep -oE '"tag_name": *"[^"]*"' | head -n1 | awk -F'"' '{print $4}')
    local st=auto
    [[ -n $latest ]] || st=unknown
    add_result "$st" redis 'auto(8)' "${latest:-?}" 'auto=发行版仓库'
}

probe_memcached() {
    local body latest
    body=$(fetch 'https://memcached.org/' 80000) || { add_result unknown memcached '发行版包' '?' '查询失败'; return; }
    latest=$(printf '%s' "$body" | grep -oE 'memcached-[0-9]+\.[0-9]+\.[0-9]+' | sed 's/memcached-//' | sort -uV | tail -n1)
    add_result 'auto' memcached '发行版包' "${latest:-?}" ''
}

probe_acme() {
    local body latest cur
    cur=$(sed -n 's/^ACME_VENDOR_TAG="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$ROOT/vendor/acme.sh.version" 2>/dev/null | head -n1)
    body=$(fetch 'https://api.github.com/repos/acmesh-official/acme.sh/releases/latest' 60000) \
        || { add_result unknown acme "${cur:-?}" '?' '查询失败'; return; }
    latest=$(printf '%s' "$body" | grep -oE '"tag_name": *"[^"]*"' | head -n1 | awk -F'"' '{print $4}')
    # 本地存的是 v3.1.8，上游 tag 可能是 3.1.8（或反之）：比较前统一去掉 v 前缀，
    # 否则每次都会误报「需更新」。
    local lcur=${cur#v} llat=${latest#v}
    local st=ok
    if [[ -z $latest ]]; then
        st=unknown
    elif [[ -n $lcur && $llat != "$lcur" ]]; then
        st=update
    fi
    add_result "$st" acme "${cur:-?}" "${latest:-?}" '同步：bash tools/sync-acme.sh'
}

# ---------------------------------------------------------------------------
# 本机包仓库的大版本跳变（离线读元数据，不联网安装）
# ---------------------------------------------------------------------------
# 用户手动 `dnf update` / `apt upgrade` 时，如果仓库里已经有下一个大版本，
# 包管理器会直接跨过去——MariaDB 12.3 → 13.x 会让数据字典无法识别，
# mysqld 起不来；PHP 8.5 → 8.6 会让 FPM pool 与扩展路径整体变化。
# 这类升级必须走 oneghost db-upgrade / install，不能交给包管理器。
#
# 只读本地元数据缓存（dnf 不加 --refresh、apt 只读 cache），不联网更新；
# 缓存不存在或包管理器不可用时跳过，不给假结论。
# 取主版本号：先去 epoch（dnf 的 1:3.5.10）与 release（-1.el10），再取第一段数字。
# 只用 sed 的话 `1:3.5.10` 会得到 13（`:` 不属于 [^0-9]），主版本判定直接错位。
pkg_major() {
    local v=${1:-}
    v=${v%%-*}
    v=${v#*:}
    printf '%s' "${v%%.*}"
}

# 已装版本（去掉 epoch / release）
pkg_installed_ver() {
    local pkg=$1 out=''
    case ${PKG_MGR:-} in
        dnf)
            command -v rpm >/dev/null 2>&1 || return 1
            out=$(rpm -q --qf '%{VERSION}\n' "$pkg" 2>/dev/null | head -n1) ;;
        apt)
            command -v dpkg-query >/dev/null 2>&1 || return 1
            out=$(dpkg-query -W -f='${Version}\n' "$pkg" 2>/dev/null | head -n1 | sed 's/^[0-9]*://; s/-.*$//') ;;
        *) return 1 ;;
    esac
    # rpm 对未安装的包会把「未安装软件包 xxx」打到 stdout（不是 stderr），
    # 直接拿来做非空判断会误判成「已装」——真机踩到：mariadb-server 实际没装，
    # 探测却拿到一行中文提示，主版本提取失败后静默跳过整个组件。
    [[ $out =~ ^[0-9] ]] || return 1
    printf '%s' "$out"
}

# 仓库里可升级到的最高版本（只看本地缓存）
pkg_available_ver() {
    local pkg=$1
    case ${PKG_MGR:-} in
        dnf)
            command -v dnf >/dev/null 2>&1 || return 1
            # --showduplicates 必须加：不带它时 dnf 只列每个包的一个版本，
            # remi 里 MariaDB-server 有 12.3.3 / 12.3.4，只看一个会漏掉。
            # 末尾的 sed 去掉 release（-1.el10）与 epoch（3:）：一是显示干净，
            # 二是避免 sort -V 在带 epoch 时把 3:10.11 排在 12.3 之后。
            dnf -q --cacheonly list --available --showduplicates "$pkg" 2>/dev/null \
                | awk 'NR>1 && NF>=3 {print $2}' \
                | sed -E 's/^[0-9]+://; s/-[0-9][^-]*$//; s/-[0-9].*$//' \
                | sort -V | tail -n1 ;;
        apt)
            command -v apt-cache >/dev/null 2>&1 || return 1
            apt-cache policy "$pkg" 2>/dev/null \
                | awk '/Candidate:/ {print $2; exit}' | sed 's/^[0-9]*://; s/-.*$//' ;;
        *) return 1 ;;
    esac
}

probe_pkg_major_jump() {
    local spec name pkgs p inst avail im aj hits=''
    # 组件|包名候选|建议命令
    # 包名候选顺序很重要：remi 的 MariaDB-server（大写）与发行版 mariadb-server
    # 是两个不同的包，先后顺序反了会拿发行版的 10.11 去比已装的 12.3。
    local -a specs=(
        "MariaDB|MariaDB-server:mariadb-server|sudo bash oneghost db-upgrade"
        "MySQL|mysql-community-server:mysql-server|sudo bash oneghost db-upgrade"
        "PostgreSQL|postgresql-server:postgresql|sudo bash oneghost db-upgrade"
        "PHP|php-fpm:php|sudo bash oneghost install --with php"
    )
    for spec in "${specs[@]}"; do
        IFS='|' read -r name pkgs hint <<<"$spec"
        inst=''; avail=''
        IFS=':' read -ra _pc <<<"$pkgs"
        for p in "${_pc[@]}"; do
            inst=$(pkg_installed_ver "$p" 2>/dev/null || printf '')
            [[ -n $inst ]] && break
        done
        [[ -n $inst ]] || continue
        for p in "${_pc[@]}"; do
            avail=$(pkg_available_ver "$p" 2>/dev/null || printf '')
            [[ -n $avail ]] && break
        done
        [[ -n $avail ]] || continue
        im=$(pkg_major "$inst"); aj=$(pkg_major "$avail")
        [[ $im =~ ^[0-9]+$ && $aj =~ ^[0-9]+$ ]] || continue
        if (( aj > im )); then
            hits+="${name}|${inst}|${avail}|${hint}"$'\n'
        fi
    done
    MAJOR_JUMPS="$hits"
}

print_major_jumps() {
    [[ -n ${MAJOR_JUMPS:-} ]] || return 0
    say ''
    say '[WARN] 仓库里已有更高的主版本，直接升级系统包会跨大版本：'
    local name inst avail hint
    while IFS='|' read -r name inst avail hint; do
        [[ -n $name ]] || continue
        say "  ${name}：已装 ${inst}，仓库有 ${avail}"
        say "        不要直接 dnf update / apt upgrade；走：${hint}"
        if [[ $PKG_MGR == dnf ]]; then
            say "        或先锁定：sudo dnf versionlock add ${name,,}-server 2>/dev/null || sudo dnf versionlock add ${name,,}"
        fi
    done <<<"$MAJOR_JUMPS"
    say '  跨大版本会改数据字典 / 配置布局，包管理器不会迁移，服务可能直接起不来。'
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
ALL=(nginx php mariadb mysql postgresql maven node jdk composer redis memcached acme)

(( JSON )) || say '正在查询上游版本（每个组件独立超时，失败不影响其它）…'

for c in "${ALL[@]}"; do
    want "$c" || continue
    "probe_${c}"
done

# 本地仓库大版本跳变：先于结论区输出，避免用户看完「均已是最新」就放心升级
probe_pkg_major_jump || true

if (( JSON )); then
    printf '{"results":['
    first=1
    for r in "${RESULTS[@]}"; do
        IFS='|' read -r st name cur latest note <<<"$r"
        (( first )) || printf ','
        first=0
        printf '{"name":"%s","status":"%s","current":"%s","latest":"%s","note":"%s"}' \
            "$name" "$st" "$cur" "$latest" "${note//\"/\'}"
    done
    printf ']}\n'
    exit 0
fi

say ''
printf '  %-12s %-22s %-22s %s\n' '组件' '本项目' '上游最新' '说明'
printf '  %s\n' '--------------------------------------------------------------------------------------------'
updates=0
unknown=0
for r in "${RESULTS[@]}"; do
    IFS='|' read -r st name cur latest note <<<"$r"
    case $st in
        update)  mark='[需更新]'; ((updates++)) ;;
        unknown) mark='[查询失败]'; ((unknown++)) ;;
        auto)    mark='[自动]' ;;
        info)    mark='[参考]' ;;
        *)       mark='[OK]' ;;
    esac
    printf '  %-12s %-22s %-22s %s %s\n' "$name" "$cur" "$latest" "$mark" "$note"
done

say ''
# 统计「真正给出结果」的组件数：查询失败的不算「已是最新」。
# 曾经只要没有 updates 就打「所有组件均已是最新」，断网时 12 个组件全部查询失败
# 也照样这么说，并 exit 0——当成定时巡检工具用时就是一份虚假的「一切正常」。
checked=0
for r in "${RESULTS[@]}"; do
    IFS='|' read -r st _ <<<"$r"
    [[ $st == unknown ]] || checked=$((checked + 1))
done
if (( updates )); then
    say "有 ${updates} 个组件上游有更新。是否升级由人判断——"
    say '  注意 MariaDB 13.x 是 rolling（非 LTS），PostgreSQL 新大版本需评估扩展兼容性。'
    say '  改版本：编辑 config/versions.conf 或 config/runtimes.conf 后重跑 tools/selfcheck.sh。'
elif (( checked == 0 )); then
    say '所有组件查询失败，无法判断是否有更新（这不等于「已是最新」）。'
    say '  多半是网络不可达或上游限流：检查能否访问 nginx.org / php.net / github.com，或稍后重试。'
elif (( unknown )); then
    say "有结果的 ${checked} 个组件均是最新；其余 ${unknown} 个查询失败，结论不完整。"
else
    say '所有可核查的组件均已是最新。'
fi
if (( unknown )); then
    say "另外 ${unknown} 个组件查询失败（网络或上游限流），可稍后重试。"
fi
print_major_jumps
say '提示：本工具只查补丁号；产品生命周期（EOL 日期）请用 sudo bash oneghost version-check。'
# 退出码：全部查询失败时返回 1，便于脚本/巡检区分「真的没事」和「根本没查成」。
# 部分失败仍返回 0（网络抖动很常见，不该让整次巡检判红），但输出里会明说不完整。
(( checked == 0 )) && exit 1
exit 0