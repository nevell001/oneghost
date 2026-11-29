#!/usr/bin/env bash
# ===========================================================================
# 通用组件注册表 + 安装分发
# ---------------------------------------------------------------------------
# 设计要点：
#  1) 本文件只做「登记 / 查询 / 分发」，不关心组件具体怎么装：nginx / php /
#     db 的安装函数仍在各自模块里，Node.js / JDK / Maven 由 lib/runtime.sh 注册；
#  2) 注册表全部是全局关联数组（declare -gA/-ga）。本文件常常被 ws_init() 这种
#     函数体内部 source，bash 的 declare 在函数内会隐式变成局部变量，出函数即丢；
#  3) 顶层只定义默认值与函数：无输出、不建目录、不调用任何外部命令；
#  4) bash 4.2 兼容：只用关联数组 + 间接展开，不用 nameref / local -n。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] lib/components.sh 只能在 bash 下加载，请用 bash 执行主入口。' >&2
    exit 1
fi

# 按注册顺序保存组件 id；其余字段按 id 存进关联数组。
# 显式 -g：即使本文件在函数体里被 source，也强制落在全局作用域。
declare -ga COMPONENT_IDS=()
declare -gA COMP_LABEL=()
declare -gA COMP_KIND=()
declare -gA COMP_VERSION_OPT=()
declare -gA COMP_CHOICES_VAR=()
declare -gA COMP_DEFAULT_VAR=()
declare -gA COMP_INSTALL_FN=()
declare -gA COMP_WEIGHT=()
declare -gA COMP_DEPS=()
# 可降级组件：装不上只告警、不中止整个安装。
# 只用于「安全加固 / 辅助」类（fail2ban），核心组件（nginx/php/db/runtime）
# 一律必须成功 —— 它们失败后整条链路都是坏的，继续装没有意义。
declare -gA COMP_OPTIONAL=()

# ---------------------------------------------------------------------------
# 内部小工具：公共库未加载时也能安全降级（测试可只 source 必需文件）
# ---------------------------------------------------------------------------
_comp_debug() { declare -F log_debug >/dev/null 2>&1 && log_debug "$*"; return 0; }
_comp_warn() {
    if declare -F log_warn >/dev/null 2>&1; then
        log_warn "$*"
    else
        printf '[WARN] %s\n' "$*" >&2
    fi
    return 0
}
# 与主入口的 die 对齐；die 不存在时只报错并返回非 0，不 exit（便于离线测试）
_comp_die() {
    if declare -F die >/dev/null 2>&1; then
        die "$*"
        return 1
    fi
    printf '[FAIL] %s\n' "$*" >&2
    return 1
}
# 读主入口的 opt（命令行参数表）；没有 opt 时退回调用方给的默认值
_comp_opt() {
    local key=$1 def=${2-}
    if declare -F opt >/dev/null 2>&1; then
        opt "$key" "$def"
    else
        printf '%s' "$def"
    fi
}

# ---------------------------------------------------------------------------
# 注册
# ---------------------------------------------------------------------------
# component_register id label kind version_opt choices_var default_var install_fn [weight] [deps...]
#   kind        service | runtime | db（未知值按 service 记录并告警）
#   version_opt 主入口 --xxx-version 对应的 OPT 键（如 nginx_version）
#   choices_var/default_var 保存可选版本 / 默认版本的配置变量名（间接展开）
#   weight      进度权重，缺省 1
#   deps        依赖的组件 id（可写多个，空格分隔）
# 同一个 id 重复注册 = 覆盖原定义并记一条 debug；注册顺序保持不变。
component_register() {
    local id=${1:-} label=${2:-} kind=${3:-} vopt=${4:-}
    local cvar=${5:-} dvar=${6:-} fn=${7:-}
    if [[ -z $id ]]; then
        _comp_warn '组件注册缺少 id，已忽略'
        return 1
    fi
    if (( $# < 7 )); then
        _comp_warn "组件 $id 注册参数不足（至少 7 个：id label kind version_opt choices_var default_var install_fn），已忽略"
        return 1
    fi
    shift 7
    local weight=${1:-1} optional=0 deps=''
    if (( $# > 0 )); then
        weight=$1
        shift
    fi
    # 可选的第 9 个位置参数：optional（1 = 可降级）
    if (( $# > 0 )) && [[ ${1:-} =~ ^[01]$ ]]; then
        optional=$1
        shift
    fi
    local IFS=$' \t\n'
    local d out=''
    for d in "$@"; do
        [[ -n $d ]] || continue
        out="$out${out:+ }$d"
    done
    deps=$out

    [[ $weight =~ ^[0-9]+$ ]] || weight=1
    (( weight < 1 )) && weight=1
    case $kind in
        service|runtime|db) ;;
        *) _comp_warn "组件 $id 的 kind 未知（$kind），按 service 记录"; kind=service ;;
    esac

    if component_exists "$id"; then
        _comp_debug "组件重复注册，覆盖原定义：$id"
    else
        COMPONENT_IDS+=("$id")
    fi
    COMP_LABEL[$id]="$label"
    COMP_KIND[$id]="$kind"
    COMP_VERSION_OPT[$id]="$vopt"
    COMP_CHOICES_VAR[$id]="$cvar"
    COMP_DEFAULT_VAR[$id]="$dvar"
    COMP_INSTALL_FN[$id]="$fn"
    COMP_WEIGHT[$id]="$weight"
    COMP_DEPS[$id]="$deps"
    COMP_OPTIONAL[$id]="$optional"
    return 0
}

# 内置组件（nginx / php / mariadb / mysql）。幂等：重复调用不会产生重复 id。
component_register_builtin() {
    component_register nginx 'Nginx（源码编译）' service \
        nginx_version NGINX_VERSION_CHOICES NGINX_VERSION_DEFAULT nginx_install
    component_register php 'PHP-FPM' service \
        php_version PHP_VERSION_CHOICES PHP_VERSION_DEFAULT php_install
    component_register mariadb 'MariaDB' db \
        db_version MARIADB_VERSION_CHOICES MARIADB_VERSION_DEFAULT db_install
    component_register mysql 'MySQL' db \
        db_version MYSQL_VERSION_CHOICES MYSQL_VERSION_DEFAULT db_install
    return 0
}

# ---------------------------------------------------------------------------
# 查询
# ---------------------------------------------------------------------------
component_ids() {
    local id
    for id in "${COMPONENT_IDS[@]-}"; do
        [[ -n $id ]] || continue
        printf '%s\n' "$id"
    done
    return 0
}

component_exists() {
    local id=${1:-}
    [[ -n $id ]] || return 1
    [[ -n ${COMP_LABEL[$id]+x} ]]
}

component_label() {
    local id=${1:-}
    [[ -n $id ]] || return 0
    printf '%s' "${COMP_LABEL[$id]-}"
}
component_kind() {
    local id=${1:-}
    [[ -n $id ]] || return 0
    printf '%s' "${COMP_KIND[$id]-}"
}
component_version_opt() {
    local id=${1:-}
    [[ -n $id ]] || return 0
    printf '%s' "${COMP_VERSION_OPT[$id]-}"
}
component_weight() {
    local id=${1:-} w
    [[ -n $id ]] || return 0
    w=${COMP_WEIGHT[$id]-}
    [[ $w =~ ^[0-9]+$ ]] || w=1
    printf '%s' "$w"
}
component_deps() {
    local id=${1:-}
    [[ -n $id ]] || return 0
    printf '%s' "${COMP_DEPS[$id]-}"
}

# 读 CHOICES_VAR / DEFAULT_VAR 指向的配置变量：变量未定义时输出空，绝不触发 unbound。
component_choices() {
    local id=${1:-} var='' val=''
    [[ -n $id ]] || return 0
    var=${COMP_CHOICES_VAR[$id]-}
    [[ -n $var ]] || return 0
    if [[ -v $var ]]; then val=${!var}; fi
    printf '%s' "$val"
    return 0
}
component_default_version() {
    local id=${1:-} var='' val=''
    [[ -n $id ]] || return 0
    var=${COMP_DEFAULT_VAR[$id]-}
    [[ -n $var ]] || return 0
    if [[ -v $var ]]; then val=${!var}; fi
    printf '%s' "$val"
    return 0
}

# ---------------------------------------------------------------------------
# 组件清单过滤
# ---------------------------------------------------------------------------
# comps 允许逗号 / 空格混写（如 "nginx,php" 或 "nginx php"），内部归一化；
# 输出按「注册顺序」排列、每行一个；忽略 none / 空 token，未知 token 直接忽略
# （合法性由调用方校验，这里不报错，避免在 help / 文档生成场景刷告警）。
component_selected_ids() {
    local raw=${1//,/ }
    local IFS=$' \t\n'
    local tok id
    local toks=() seen=' '
    for tok in $raw; do
        tok=$(printf '%s' "$tok" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
        [[ -z $tok || $tok == none ]] && continue
        [[ $seen == *" $tok "* ]] && continue
        seen="$seen$tok "
        toks+=("$tok")
    done
    for id in "${COMPONENT_IDS[@]-}"; do
        [[ -n $id ]] || continue
        [[ " ${toks[*]-} " == *" $id "* ]] && printf '%s\n' "$id"
    done
    return 0
}

component_selected_count() {
    local n=0 id
    while IFS= read -r id; do
        [[ -n $id ]] && n=$(( n + 1 ))
    done < <(component_selected_ids "${1:-}")
    printf '%s' "$n"
}

# ---------------------------------------------------------------------------
# 版本解析
# ---------------------------------------------------------------------------
# 优先走主入口的 opt <version_opt> <default>；模块内没有 opt 时回退读同名配置变量。
# php / mariadb / mysql 的包名与状态键只认 major.minor，因此存在 version_branch
# 时再做一次归一化（nginx 源码包需要完整补丁号，不归一化）。
component_version_of() {
    local id=${1:-} key='' def='' ver=''
    [[ -n $id ]] || return 0
    key=$(component_version_opt "$id")
    def=$(component_default_version "$id")
    if [[ -n $key ]] && declare -F opt >/dev/null 2>&1; then
        ver=$(opt "$key" "$def")
    fi
    # opt 未定义（或返回空）时回退读同名配置变量，再兜底到默认版本
    if [[ -z $ver && -n $key && -v $key ]]; then
        ver=${!key}
    fi
    [[ -n $ver ]] || ver=$def
    case $id in
        php|mariadb|mysql)
            if [[ -n $ver ]] && declare -F version_branch >/dev/null 2>&1; then
                ver=$(version_branch "$ver")
            fi ;;
    esac
    printf '%s' "$ver"
    return 0
}

# ---------------------------------------------------------------------------
# 安装分发
# ---------------------------------------------------------------------------
# 按组件登记表把「组件 id」翻译成对应模块的安装函数调用，签名固定：
#   nginx_install <ver>
#   php_install   <ver> <cache_list> <ext_list>
#   db_install    <id> <ver>        （id 即 mariadb / mysql）
#   runtime_install <id> <ver>      （Node.js / JDK / Maven）
#   其他 fn        <id> <ver>
component_install_one() {
    local id=${1:-} ver='' fn=''
    if [[ -z $id ]]; then
        _comp_die '未指定要安装的组件 id'
        return 1
    fi
    if ! component_exists "$id"; then
        _comp_die "组件未注册：$id"
        return 1
    fi
    ver=$(component_version_of "$id")
    fn=${COMP_INSTALL_FN[$id]-}
    if [[ -z $fn ]]; then
        _comp_die "组件未登记安装函数：$id"
        return 1
    fi
    if ! declare -F "$fn" >/dev/null 2>&1; then
        _comp_die "组件安装函数缺失：$fn"
        return 1
    fi
    case $fn in
        nginx_install)
            nginx_install "$ver" ;;
        php_install)
            php_install "$ver" \
                "$(_comp_opt php_cache "${PHP_CACHE_DEFAULT:-}")" \
                "$(_comp_opt php_ext "${PHP_EXT_DEFAULT:-}")" ;;
        db_install)
            db_install "$id" "$ver" ;;
        runtime_install)
            runtime_install "$id" "$ver" ;;
        *)
            "$fn" "$id" "$ver" ;;
    esac
}

# 依次安装 comps 里出现的组件；遇到失败立即返回非 0（die 场景由 die 收尾）。
# 可选：帮助 / 文档生成用的行，每行 "id|label|choices|default"
component_help_rows() {
    local id
    for id in "${COMPONENT_IDS[@]-}"; do
        [[ -n $id ]] || continue
        printf '%s|%s|%s|%s\n' \
            "$id" "$(component_label "$id")" \
            "$(component_choices "$id")" "$(component_default_version "$id")"
    done
    return 0
}
