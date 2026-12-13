#!/usr/bin/env bash
# ===========================================================================
# version_check.sh —— 只读版本体检：配置基线 / 本机已装 / 上游最新 / EOL
# ---------------------------------------------------------------------------
# 数据来源：endoflife.date 公开 API（聚合官方发布/EOL 日期），逐个产品抓取 JSON
# 后用 bash 解析，不依赖 jq / python。网络不可达时只显示本机与配置信息，退出 0，
# 绝不做任何修改。
#
# 用途：补丁版本升级后，先跑 `oneghost version-check` 看哪些组件落后、哪些
# 分支已 EOL，再决定改 config 还是直接重装（详见 README「版本更新策略」）。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 版本检查模块只能在 bash 下加载。' >&2
    exit 1
fi

VC_DIR=''
VC_NET_OK=0

_vc_cleanup() {
    [[ -n ${VC_DIR:-} && -d ${VC_DIR:-} ]] && rm -rf -- "$VC_DIR" 2>/dev/null
    return 0
}

_vc_fetch() {
    local product=${1:-} file=''
    [[ -n $product ]] || return 1
    if [[ -z ${VC_DIR:-} ]]; then
        VC_DIR=$(mktemp -d "${TMPDIR:-/tmp}/oneghost-versions.XXXXXX" 2>/dev/null) || return 1
    fi
    file="$VC_DIR/${product}.json"
    [[ -s $file ]] && return 0
    command -v curl >/dev/null 2>&1 || return 1
    if curl -fsSL --connect-timeout 5 --max-time 20 \
        "https://endoflife.date/api/${product}.json" -o "$file" 2>/dev/null && [[ -s $file ]] \
       && { ! declare -F ws_looks_like_html >/dev/null 2>&1 || ! ws_looks_like_html "$file"; }; then
        VC_NET_OK=1
        return 0
    fi
    rm -f -- "$file" 2>/dev/null || true
    return 1
}

_vc_records() {
    local product=${1:-} f=''
    _vc_fetch "$product" || return 1
    f="$VC_DIR/${product}.json"
    # 每个对象以 } 结尾；换成行后逐条解析，避免依赖 JSON 解析器
    tr '}' '\n' < "$f" | grep -F '"cycle"' || true
}

# 从一条记录里取字符串字段
_vc_field() {
    local rec=${1:-} key=${2:-}
    printf '%s\n' "$rec" | grep -oE "\"${key}\":\"[^\"]*\"" 2>/dev/null \
        | head -n1 | sed -E 's/^"[^"]*":"([^"]*)"$/\1/' || true
}

# eol / support 可能是日期字符串，也可能是 false/true
_vc_eol() {
    local rec=${1:-}
    printf '%s\n' "$rec" | grep -oE '"eol":("[^"]*"|false|true)' 2>/dev/null \
        | head -n1 | sed -E 's/^"eol"://; s/^"//; s/"$//' || true
}

_vc_cycle_record() {
    local product=${1:-} cycle=${2:-} rec=''
    while IFS= read -r rec; do
        [[ $rec == *"\"cycle\":\"${cycle}\""* ]] && { printf '%s' "$rec"; return 0; }
    done < <(_vc_records "$product")
    return 1
}

# 某产品某分支的上游最新完整版本；查不到输出空
version_check_latest() {
    local rec=''
    rec=$(_vc_cycle_record "${1:-}" "${2:-}") || return 1
    _vc_field "$rec" latest
}

# 某分支的 EOL 日期（或 false/true/空）
version_check_eol() {
    local rec=''
    rec=$(_vc_cycle_record "${1:-}" "${2:-}") || return 1
    _vc_eol "$rec"
}

# 分支是否被标为 LTS（仅作展示，不参与判定）
version_check_lts() {
    local rec=''
    rec=$(_vc_cycle_record "${1:-}" "${2:-}") || return 1
    printf '%s' "$rec" | grep -qE '"lts":true' && printf 'LTS' || printf ''
}

_vc_installed_nginx() {
    local out=''
    if [[ -n ${NGINX_BIN:-} && -x ${NGINX_BIN:-} ]]; then
        out=$("$NGINX_BIN" -v 2>&1 | head -n1 || true)
    elif command -v nginx >/dev/null 2>&1; then
        out=$(nginx -v 2>&1 | head -n1 || true)
    fi
    out=$(printf '%s' "$out" | grep -oE 'nginx/[0-9]+\.[0-9]+\.[0-9]+' | head -n1 | cut -d/ -f2 || true)
    printf '%s' "$out"
}

_vc_installed_php() {
    command -v php >/dev/null 2>&1 || { printf ''; return 0; }
    php -r 'echo PHP_VERSION;' 2>/dev/null || true
}

# 表格行：组件、配置值、已装值、上游最新、备注
_vc_row() {
    printf '  %-14s %-12s %-14s %-14s %s\n' "$1" "$2" "${3:--}" "${4:--}" "$5"
}

# 版本比较只看到补丁号：JDK 的 +8 / -1 构建后缀不参与「是否落后」判断。
_vc_norm_ver() {
    local v=${1:-}
    v=${v#v}
    printf '%s' "${v%%[+-]*}"
}

# 打印一个分支的补丁/EOL 状态。$1 产品 $2 分支 $3 展示名
_vc_branch_line() {
    local product=$1 cycle=$2 label=$3 latest='' eol='' note=''
    latest=$(version_check_latest "$product" "$cycle" 2>/dev/null || printf '')
    eol=$(version_check_eol "$product" "$cycle" 2>/dev/null || printf '')
    if [[ -z $latest ]]; then
        note='上游数据不可达/无此分支'
    elif [[ $eol == false || -z $eol ]]; then
        note='受支持'
    elif [[ $eol =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        note="EOL $eol"
    else
        note="EOL=$eol"
    fi
    local lts=''
    lts=$(version_check_lts "$product" "$cycle" 2>/dev/null || printf '')
    [[ -n $lts ]] && note="$lts / $note"
    _vc_row "$label" "$cycle" '-' "$latest" "$note"
}

version_check_report() {
    local nginx_installed='' php_installed='' db_desc='' redis_installed=''
    local stable='' mainline=''
    local php_latest='' mariadb_latest='' mysql_latest=''
    local node_installed='' node_latest='' jdk_installed='' jdk_latest=''
    local maven_installed='' maven_latest='' redis_latest=''
    local drift=''
    printf '\n===== OneGhost 版本检查（只读，不修改配置 / 不安装任何东西） =====\n'
    printf '  配置基线：%s\n' "${CONFIG_FILE:-config/versions.conf}"
    printf '  上游数据：endoflife.date（聚合官方发布 / EOL；网络不可达时只显示本机信息）\n\n'
    _vc_fetch nginx >/dev/null 2>&1 || true
    _vc_fetch php >/dev/null 2>&1 || true
    _vc_fetch mariadb >/dev/null 2>&1 || true
    _vc_fetch mysql >/dev/null 2>&1 || true
    _vc_fetch nodejs >/dev/null 2>&1 || true
    _vc_fetch temurin >/dev/null 2>&1 || true
    _vc_fetch maven >/dev/null 2>&1 || true
    _vc_fetch redis >/dev/null 2>&1 || true

    nginx_installed=$(_vc_installed_nginx)
    php_installed=$(_vc_installed_php)
    if declare -F db_server_present >/dev/null 2>&1 && db_server_present 2>/dev/null; then
        db_desc="$(db_installed_type 2>/dev/null || printf '数据库') $(db_installed_version 2>/dev/null || printf '未知版本')"
    fi
    # 优先复用 redis 模块的探测：它同时认 redis-server 与 valkey-server。
    # 只认 redis-server 时，RHEL 10 / Rocky 10（发行版用 Valkey 取代 Redis）
    # 会被报成「未安装」，而实际服务是好的。
    if declare -F redis_version_installed >/dev/null 2>&1; then
        redis_installed=$(redis_version_installed 2>/dev/null || printf '')
    fi
    if [[ -z $redis_installed ]]; then
        # 模块未加载时退回直接探测，两个二进制都要试。
        # 顺序跟 redis_pkg_candidates 一致：本机装的是 redis 先问 redis。
        local _rb
        local -a _rbs=(redis-server valkey-server)
        declare -F redis_installed_pkg >/dev/null 2>&1 && \
            case "$(redis_installed_pkg 2>/dev/null || printf '')" in valkey*) _rbs=(valkey-server redis-server) ;; esac
        for _rb in "${_rbs[@]}"; do
            command -v "$_rb" >/dev/null 2>&1 || continue
            redis_installed=$("$_rb" --version 2>/dev/null | grep -oE 'v=[0-9]+\.[0-9]+\.[0-9]+' | head -n1 | cut -d= -f2 || printf '')
            [[ -n $redis_installed ]] && break
        done
    fi

    stable=$(version_check_latest nginx 1.30 2>/dev/null || printf '')
    mainline=$(version_check_latest nginx 1.31 2>/dev/null || printf '')
    php_latest=$(version_check_latest php "${PHP_VERSION_DEFAULT:-0}" 2>/dev/null || printf '')
    mariadb_latest=$(version_check_latest mariadb "${MARIADB_VERSION_DEFAULT:-0}" 2>/dev/null || printf '')
    mysql_latest=$(version_check_latest mysql "${MYSQL_VERSION_DEFAULT:-0}" 2>/dev/null || printf '')
    node_installed=$(runtime_detect node 2>/dev/null || printf '')
    node_latest=$(version_check_latest nodejs "${NODE_VERSION_DEFAULT:-0}" 2>/dev/null || printf '')
    jdk_installed=$(runtime_detect jdk 2>/dev/null || printf '')
    jdk_latest=$(version_check_latest temurin "${JDK_VERSION_DEFAULT:-0}" 2>/dev/null || printf '')
    maven_installed=$(runtime_detect maven 2>/dev/null || printf '')
    maven_latest=$(version_check_latest maven 3.10 2>/dev/null || printf '')
    redis_latest=$(version_check_latest redis 8.10 2>/dev/null || printf '')
    _vc_row '组件' '配置/分支' '本机已装' '上游最新' '备注'
    _vc_row 'Nginx stable' "${NGINX_VERSION_DEFAULT:-?}" "${nginx_installed:-未安装}" "$stable" '生产建议 stable'
    _vc_row 'Nginx mainline' '1.31' '-' "$mainline" '开发分支，尝鲜用'
    _vc_row 'PHP' "${PHP_VERSION_DEFAULT:-?}" "${php_installed:-未安装}" \
        "$php_latest" 'branch：跟随上游、重跑可能漂移'
    _vc_row 'MariaDB' "${MARIADB_VERSION_DEFAULT:-?}" "${db_desc:-未安装}" \
        "$mariadb_latest" 'LTS 分支；补丁随仓库漂移'
    _vc_row 'MySQL' "${MYSQL_VERSION_DEFAULT:-?}" "${db_desc:-未安装}" \
        "$mysql_latest" 'LTS 分支；补丁随仓库漂移'
    _vc_row 'Node.js' "${NODE_VERSION_DEFAULT:-?}" \
        "${node_installed:-未安装}" "$node_latest" 'branch：跟随上游、重跑可能漂移'
    _vc_row 'JDK' "${JDK_VERSION_DEFAULT:-?}" \
        "${jdk_installed:-未安装}" "$jdk_latest" 'branch：跟随上游、重跑可能漂移'
    _vc_row 'Maven' "${MAVEN_VERSION_DEFAULT:-?}" \
        "${maven_installed:-未安装}" "$maven_latest" '完整版本；配置值即锁定值'
    _vc_row 'Redis' '发行版稳定版' "${redis_installed:-未安装}" \
        "$redis_latest" '上游最新；发行版包可能滞后'

    # 已装版本落后上游最新即视为漂移；只比较能拿到两端的组件。
    if [[ -n $nginx_installed && -n $stable \
          && $(_vc_norm_ver "$nginx_installed") != "$(_vc_norm_ver "$stable")" ]]; then
        drift+="Nginx ${nginx_installed}→${stable} "
    fi
    if [[ -n $php_installed && -n $php_latest \
          && $(_vc_norm_ver "$php_installed") != "$(_vc_norm_ver "$php_latest")" ]]; then
        drift+="PHP ${php_installed}→${php_latest} "
    fi
    if [[ -n $node_installed && -n $node_latest \
          && $(_vc_norm_ver "$node_installed") != "$(_vc_norm_ver "$node_latest")" ]]; then
        drift+="Node.js ${node_installed}→${node_latest} "
    fi
    if [[ -n $jdk_installed && -n $jdk_latest \
          && $(_vc_norm_ver "$jdk_installed") != "$(_vc_norm_ver "$jdk_latest")" ]]; then
        drift+="JDK ${jdk_installed}→${jdk_latest} "
    fi
    if [[ -n $maven_installed && -n $maven_latest \
          && $(_vc_norm_ver "$maven_installed") != "$(_vc_norm_ver "$maven_latest")" ]]; then
        drift+="Maven ${maven_installed}→${maven_latest} "
    fi

    printf '\n  分支 / EOL 明细：\n'
    local b
    for b in ${NGINX_VERSION_CHOICES:-}; do _vc_branch_line nginx "${b%.*}" "Nginx $b"; done
    for b in ${PHP_VERSION_CHOICES:-}; do _vc_branch_line php "$b" "PHP $b"; done
    for b in ${MARIADB_VERSION_CHOICES:-}; do _vc_branch_line mariadb "$b" "MariaDB $b"; done
    for b in ${MYSQL_VERSION_CHOICES:-}; do _vc_branch_line mysql "$b" "MySQL $b"; done
    for b in ${NODE_VERSION_CHOICES:-}; do _vc_branch_line nodejs "$b" "Node.js $b"; done
    for b in ${JDK_VERSION_CHOICES:-}; do _vc_branch_line temurin "$b" "JDK $b"; done
    for b in ${MAVEN_VERSION_CHOICES:-}; do
        _vc_branch_line maven "${b%.*}" "Maven $b"
    done

    printf '\n  补丁升级怎么处理：\n'
    printf '    * Node.js / JDK：同一 LTS 主版本的补丁由脚本在安装时解析最新版；\n'
    printf '      重跑 install 时若本机补丁落后，会按 RUNTIME_PATCH_POLICY 决定是否自动升级。\n'
    printf '    * Nginx / Maven：完整版本号固定在配置里；上游发布新补丁后改 versions.conf /\n'
    printf '      runtimes.conf（或 --nginx-version / --maven-version）再重跑 install。\n'
    printf '    * PHP / MariaDB / MySQL / Redis：走发行版仓库分支，补丁随系统包更新；\n'
    printf '      执行 apt-get --only-upgrade 或系统常规升级后重启对应服务。\n'
    printf '    * branch / latest 项都跟随上游：重跑 install 可能拿到更新的补丁（版本漂移）；\n'
    printf '      生产要可复现请把对应 *_VERSION_POLICY 改为 pin，或在 runtimes.conf 设\n'
    printf '      RUNTIME_PATCH_POLICY=keep。VERSION_POLICY_STRICT=yes 可让本检查在落后时返回非 0。\n'
    printf '  详细策略见 README「版本更新策略」。\n'
    if [[ ${VERSION_POLICY_STRICT:-no} == yes ]]; then
        if [[ -n $drift ]]; then
            printf '\n  严格模式（VERSION_POLICY_STRICT=yes）：检测到已装版本落后上游：%s\n' "${drift% }"
            printf '  请按上面的升级指引处理；本次检查退出码为 1。\n'
            _vc_cleanup
            return 1
        fi
        printf '\n  严格模式：已装版本与上游最新一致（上游不可达的组件无法判定）。\n'
    fi
    _vc_cleanup
    return 0
}
