#!/usr/bin/env bash
# ===========================================================================
# 交互向导（阶段 1 / 2）
# ---------------------------------------------------------------------------
# 流程顺序（阶段 0 在 lib/preflight.sh，阶段 3 在 oneghost 的 show_plan）：
#   阶段 0  环境体检        自动采集 + 判定；不满足即终止，不进入后续（只读）
#   阶段 1  全局配置确认    逐项确认安装路径、运行身份、关键参数与网络环境
#   阶段 2  可选组件清单    展示全部候选 → 按序号选择 / 修改 / 移除 → 完成
#   阶段 3  清单复核确认    y 确认 / e 返回修改 / n·q 取消；确认后才落盘
#
# 全局取消：任何提示处输入 q，或按 Ctrl-C（主入口挂 trap → ws_cancel），
#           都立即退出且保证零变更；阶段 3 输入 e 可回到阶段 2 继续修改。
#
# 输出约定：所有向导文字一律写 stderr；ask / menu_pick 的返回值写 stdout，
#           $(...) 捕获时不会把向导文字混进变量值。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 向导模块只能在 bash 下加载。' >&2
    exit 1
fi

OG_MENU_MODE=0
declare -ga MENU_COMPS=() MENU_AUTO=()
MENU_LAST_KEY=''
# 撤销快照：每次进入修改动作前整份保存，u 恢复「这次修改之前」的状态，
# 而不是像旧实现那样无条件把组件删掉（改版本后撤销会连组件一起消失）。
# OPT 用「键数组 + 值数组」保存，避免 eval declare 在函数内创建局部变量。
declare -ga MENU_SNAP_COMPS=() MENU_SNAP_AUTO=()
declare -ga MENU_SNAP_OPT_KEYS=() MENU_SNAP_OPT_VALS=()
MENU_SNAP_LAST=''
MENU_SNAP_LABEL=''
MENU_SNAP_VALID=0
declare -ga OG_CFG_KEYS=() OG_CFG_LABELS=() OG_CFG_KINDS=()

# ---------------------------------------------------------------------------
# 绘制助手
# ---------------------------------------------------------------------------
menu_tty() { [[ -t 2 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; }

menu_phase() {
    if [[ ${1:-} == 0 ]]; then
        printf '\n===== 阶段 0：%s（自动执行，只读）=====\n' "$2" >&2
    else
        printf '\n===== 阶段 %s / 共 3 步交互：%s =====\n' "$1" "$2" >&2
    fi
}
menu_sub()  { printf '\n  --- %s ---\n' "$*" >&2; }
menu_note() { printf '  %s\n' "$*" >&2; }

# menu_item <key> <label> <normal|active|locked> [说明]
menu_item() {
    local key=$1 label=$2 state=${3:-normal} note=${4:-}
    local line prefix='   '
    line=$(printf '%s) %s' "$key" "$label")
    [[ -n $note ]] && line="${line}  —— ${note}"
    case $state in
        active)
            prefix=' > '
            # %b 而不是 %s：OG_CLR_* 存的是字面量 "\033[32m"，%s 不解释反斜杠转义，
            # 终端上会打出可见的 \033[32m（实测就显示成了这样）。
            if menu_tty; then printf '%s%b%s%b\n' "$prefix" "$OG_CLR_OK" "$line" "$OG_CLR_RST" >&2
            else printf '%s%s   [已选]\n' "$prefix" "$line" >&2; fi ;;
        locked)
            # 不可选用灰色（与其他模块统一），终端下才上色
            if menu_tty; then printf '%s%b%s   [不可选]%b\n' "$prefix" "$OG_CLR_DIM" "$line" "$OG_CLR_RST" >&2
            else printf '%s%s   [灰显·不可选]\n' "$prefix" "$line" >&2; fi ;;
        *) printf '%s%s\n' "$prefix" "$line" >&2 ;;
    esac
}

menu_dim() {
    if menu_tty; then printf '  %b%s%b\n' "$OG_CLR_DIM" "$*" "$OG_CLR_RST" >&2
    else printf '  %s   [灰显·不可选]\n' "$*" >&2; fi
}

# 向导内「输入反复无效」的出口：不与 die() 混用，避免打印
# 「修复后可重复执行 / 已完成步骤会自动跳过」这类安装期话术。
menu_abort() {
    printf '\n[FAIL] %s\n' "$*" >&2
    printf '[FAIL] 向导已终止：未安装组件、未修改配置、未创建运行时目录，系统保持原样。\n' >&2
    exit 2
}

# ask <提示> <默认值> [默认值展示文案]
# 第三项用于「空值本身不合法」的必填项：默认值仍为空，但不能显示成「留空」误导用户。
ask() {
    local prompt=$1 default=${2:-} hint=${3:-} ans
    if (( ASSUME_YES )); then printf '%s' "$default"; return 0; fi
    read -r -p "$prompt [${hint:-${default:-留空}}] " ans || true
    case ${ans,,} in
        q|quit|exit|cancel) ws_cancel ;;
    esac
    printf '%s' "${ans:-$default}"
}

# ask_secret <提示>：隐藏输入（不显示内容、不进日志），但每敲一位回显一个 *
#   —— 老的 `read -s` 全程一片空白，用户连自己输了几位、退格有没有生效都看不见，
#      只能盲打、再靠「两次输入不一致」反推。这里改成逐字符读 + 打印星号：
#      退格（Backspace/DEL）同步回删一个 *，Ctrl-U 清空重来，Ctrl-C 中止向导。
#   值只走 stdout，提示与星号走 stderr，不污染调用方的命令替换。
# 非 tty（管道 / CI）时退化为普通按行读取，保证脚本仍可自动化。
ask_secret() {
    local prompt=${1-} ans='' ch
    if (( ASSUME_YES )); then printf ''; return 0; fi
    printf '%s' "$prompt" >&2
    if [[ -t 0 ]]; then
        while IFS= read -rsn1 ch; do
            case $ch in
                ''|$'\n')                  # 回车：结束输入
                    break ;;
                $'\x7f'|$'\b')            # 退格：删一个星号
                    if [[ -n $ans ]]; then
                        ans=${ans%?}
                        printf '\b \b' >&2
                    fi ;;
                $'\x03')                  # Ctrl-C：整条流程取消
                    printf '\n' >&2
                    ws_cancel ;;
                $'\x15')                  # Ctrl-U：清空重来
                    while [[ -n $ans ]]; do ans=${ans%?}; done
                    printf '\r\033[K%s' "$prompt" >&2 ;;
                *)
                    ans+=$ch
                    printf '*' >&2 ;;
            esac
        done
        printf '\n' >&2
    else
        # 非 TTY（管道 / CI）也要保留首尾空白，否则密码会被静默截断
        IFS= read -r ans || true
    fi
    case ${ans,,} in
        q|quit|exit|cancel) ws_cancel ;;
    esac
    printf '%s' "$ans"
}

# menu_pick <提示> <默认值> <有效项(空格分隔)>：选中项写 stdout，无效原地重问
menu_pick() {
    local prompt=$1 def=$2 valid=$3 ans try=0
    if (( ASSUME_YES )); then printf '%s' "$def"; return 0; fi
    while :; do
        ans=$(ask "$prompt" "$def")
        ans=${ans,,}
        [[ -z $ans ]] && ans=$def
        if [[ " $valid " == *" $ans "* ]]; then printf '%s' "$ans"; return 0; fi
        (( try++ ))
        (( try >= 3 )) && menu_abort "输入无效：只能选 $valid"
        log_warn "无效输入 '$ans'，请选择：$valid"
    done
}

# 版本号输入：必须命中允许清单，否则原地重问（最多 3 次后回落到默认版本）。
# 以前向导不校验，用户填 1.31 也能“加入清单”，一路走到阶段 3 才被 validate_choice 拒绝，
# 白白丢掉前面几分钟的选择。第 5 个参数传 branch 时按 major.minor 归一化后再比较。
# 询问是否把裸域 301 到 www。
# 只对「裸域」有意义：www.example.com / *.example.com / 多级域名都不问，
# 因为对它们做 jumps 没有语义（或本来就该反过来）。
wizard_ask_www_redirect() {
    local d=${1:-} ans='' target=''
    [[ -n $d ]] || return 0
    case $d in
        www.*|\*.*) return 0 ;;
        *.*.*)      return 0 ;;   # 三级及以上：不做裸域跳转
        *.*)        ;;
        *)          return 0 ;;   # 没有点（本机名 / IP），跳过
    esac
    target="www.${d}"
    # 已经明确指定过就不重复问（例如命令行给了 --www-redirect）。
    # 但要区分「同一个域名」和「换了域名」：阶段 3 按 e 回阶段 2 改了域名后，
    # 旧的 www_redirect 是针对旧域名做的决定，直接沿用会让人以为新域名也被问过了。
    # set -u 下关联数组的不存在的键用 ${arr[k]:-} 仍会报 unbound，必须先判 -v
    if [[ -v OPT[www_redirect] ]]; then
        if [[ ${WIZARD_WWW_ASKED_FOR:-} == "$d" ]]; then
            case ${OPT[www_redirect]} in
                yes) menu_note "已启用裸域跳转：${d} → https?://${target}" ;;
                no)  menu_note "已跳过裸域跳转：${d}" ;;
            esac
            return 0
        fi
        # 域名变了：丢弃旧决定，重新询问
        unset 'OPT[www_redirect]'
    fi
    WIZARD_WWW_ASKED_FOR=$d
    # 默认推荐「跳转」：裸域与 www 同时可访问会被搜索引擎当成两个站点
    # （重复内容），业界惯例是把其一 301 到另一个。默认值取 yes，用户可直接回车采纳。
    menu_note "裸域跳转：访问 ${d} 时 301 到 ${target}（业务只挂在一个主机名上，避免重复收录）"
    menu_note "需要 ${target} 的 DNS 已指向本机；未解析时只影响跳转的可达性，不影响主站"
    ans=$(menu_pick "是否把 ${d} 301 跳转到 ${target}？（推荐）" yes 'yes y 1 no n 2')
    case $ans in
        no|n|2)
            OPT[www_redirect]=no
            menu_note "已跳过裸域跳转：${d} 与 ${target} 将各自独立可访问" ;;
        *)
            OPT[www_redirect]=yes
            menu_note "已启用：${d} → ${target}（301）"
            # -y / 非交互时菜单不显示，用户看不到上面那行；显式记一条日志，
            # 免得他事后发现「裸域自动跳走了」却不知道是谁改的。
            (( ASSUME_YES )) && log_info "裸域跳转已启用（默认值）：${d} → ${target}；不需要可加 --no-www-redirect"
            # www 解析不到时，建站本身没问题，但**下一步签证书必然中止**
            # （证书必须覆盖跳转目标）。与其让用户装到一半才被拦下，
            # 不如现在就说清楚——如果开了 HTTPS，这是硬性前置条件。
            if declare -F ws_domain_resolves >/dev/null 2>&1; then
                if ! ws_domain_resolves "$target"; then
                    if [[ ${OPT[https]:-0} == 1 ]]; then
                        menu_note "⚠ ${target} 当前无法解析，而 HTTPS 要求证书覆盖它——请先补 A/AAAA 记录，否则签发会中止"
                        log_warn "${target} 未解析：HTTPS 签证书时会要求它可以访问（裸域跳转的证书必须包含 www）"
                    else
                        menu_note "提示：${target} 当前无法解析；补好 A/AAAA 记录后裸域跳转才会真正生效"
                        log_warn "${target} 未解析：跳转块仍会生成，但 www 打不开时裸域会跳到不存在的地址"
                    fi
                else
                    menu_note "${target} 解析正常，裸域跳转可直接生效"
                fi
            fi
            ;;
    esac
    return 0
}

wizard_pick_version() {
    local prompt=$1 def=$2 choices=$3 label=$4 mode=${5:-} tries=0 ans
    while :; do
        ans=$(ask "$prompt" "$def")
        ans=$(printf '%s' "$ans" | tr -d '[:space:]')
        [[ -z $ans ]] && ans=$def
        if [[ $mode == branch ]]; then
            ans=$(version_branch "$ans")
        fi
        if list_contains "$choices" "$ans"; then printf '%s' "$ans"; return 0; fi
        log_warn "${label}版本 '$ans' 不在允许清单：$choices"
        (( tries++ ))
        if (( tries >= 3 )); then
            log_warn "连续 3 次无效，保留默认版本 $def"
            printf '%s' "$def"
            return 0
        fi
    done
}

# ---------------------------------------------------------------------------
# 组件清单状态维护
# ---------------------------------------------------------------------------
menu_add() {
    local c=$1 reason=${2:-}
    list_contains "${MENU_COMPS[*]-}" "$c" && return 0
    MENU_COMPS+=("$c")
    if [[ -n $reason ]]; then
        MENU_AUTO+=("$c（$reason）")
        log_warn "已自动补齐组件 $c：$reason"
    fi
}

menu_remove() {
    local c=$1 out=() x aout=() a x
    for x in "${MENU_COMPS[@]-}"; do
        [[ -n $x && $x != "$c" ]] && out+=("$x")
    done
    if ((${#out[@]})); then MENU_COMPS=("${out[@]}"); else MENU_COMPS=(); fi
    for a in "${MENU_AUTO[@]-}"; do
        [[ -z $a ]] && continue
        [[ $a == "$c（"* ]] || aout+=("$a")
    done
    if ((${#aout[@]})); then MENU_AUTO=("${aout[@]}"); else MENU_AUTO=(); fi
}

menu_require_nginx() {
    local reason=$1
    if ! list_contains "${MENU_COMPS[*]-}" nginx \
       && ! command -v nginx >/dev/null 2>&1 \
       && [[ ! -x ${NGINX_BIN:-/usr/sbin/nginx} ]]; then
        menu_add nginx "$reason"
    fi
}

ws_clear_https_opts() {
    unset 'OPT[https]' 'OPT[email]' 'OPT[issue_mode]' 'OPT[dns_plugin]' \
          'OPT[wildcard]' 'OPT[no_www]' 'OPT[hsts]'
}
ws_clear_site_opts() {
    unset 'OPT[need_vhost]' 'OPT[domain]' 'OPT[no_php]' 'OPT[php_pool]' 'OPT[web_root]' 'OPT[rewrite]' 'OPT[www_redirect]'
    ws_clear_https_opts
}

# 依赖关系在「完成选择」时统一重算：用户后来移除某个组件也不会留下悬空依赖
menu_reconcile_dependencies() {
    MENU_AUTO=()
    if flag https && ! flag need_vhost; then
        OPT[need_vhost]=1
        unset 'OPT[no_php]'
        OPT[php_pool]=yes
        log_warn '启用 HTTPS 隐含创建站点：已自动补齐「创建站点」'
    fi
    if flag need_vhost; then
        menu_require_nginx '站点 / HTTPS 需要 Nginx'
        if ! flag no_php && [[ $(opt php_pool yes) == yes ]] \
           && ! list_contains "${MENU_COMPS[*]-}" php \
           && ! php_fpm_present "$(opt php_version "$PHP_VERSION_DEFAULT")"; then
            menu_add php 'PHP 站点需要 PHP-FPM'
        fi
    fi
    # fail2ban 在发行版无此包时锁定不可选：即使通过默认组合 / 预设 / 撤销带进来，
    # 也在进入阶段 3 前移除，保证安装清单里不会出现一个注定装不上的组件。
    if declare -F fail2ban_distro_unavailable >/dev/null 2>&1 && fail2ban_distro_unavailable; then
        if list_contains "${MENU_COMPS[*]-}" fail2ban; then
            menu_remove fail2ban
            unset 'OPT[fail2ban_enable]'
            log_warn 'fail2ban 已锁定：本机发行版不提供该包，已从安装清单移除'
        fi
    fi
    # 注册表声明的组件依赖（当前是 Maven → JDK）：只在真正缺的时候补齐，并标注原因。
    if declare -F component_ids >/dev/null 2>&1; then
        local id dep dlabel
        for id in $(component_ids); do
            list_contains "${MENU_COMPS[*]-}" "$id" || continue
            for dep in $(component_deps "$id" 2>/dev/null); do
                list_contains "${MENU_COMPS[*]-}" "$dep" && continue
                case $dep in
                    jdk)
                        if declare -F runtime_present >/dev/null 2>&1 && runtime_present jdk 2>/dev/null; then continue; fi
                        command -v java >/dev/null 2>&1 && continue ;;
                    php)
                        command -v php >/dev/null 2>&1 && continue ;;
                esac
                dlabel=$(component_label "$dep" 2>/dev/null || printf '%s' "$dep")
                menu_add "$dep" "$(component_label "$id" 2>/dev/null || printf '%s' "$id") 依赖 $dlabel"
            done
        done
    fi
}

wizard_sync_components() {
    local c joined=''
    for c in "${MENU_COMPS[@]-}"; do
        [[ -z $c ]] && continue
        [[ -n $joined ]] && joined="$joined,"
        joined="$joined$c"
    done
    OPT[components]=$joined
}

menu_snapshot() {
    local k
    MENU_SNAP_LABEL=${1:-修改}
    MENU_SNAP_LAST=$MENU_LAST_KEY
    MENU_SNAP_OPT_KEYS=(); MENU_SNAP_OPT_VALS=()
    for k in "${!OPT[@]}"; do
        MENU_SNAP_OPT_KEYS+=("$k")
        MENU_SNAP_OPT_VALS+=("${OPT[$k]}")
    done
    if ((${#MENU_COMPS[@]})); then MENU_SNAP_COMPS=("${MENU_COMPS[@]}"); else MENU_SNAP_COMPS=(); fi
    if ((${#MENU_AUTO[@]}));  then MENU_SNAP_AUTO=("${MENU_AUTO[@]}");  else MENU_SNAP_AUTO=();  fi
    MENU_SNAP_VALID=1
}

menu_restore_snapshot() {
    (( MENU_SNAP_VALID == 1 )) || return 1
    if ((${#MENU_SNAP_COMPS[@]})); then MENU_COMPS=("${MENU_SNAP_COMPS[@]}"); else MENU_COMPS=(); fi
    if ((${#MENU_SNAP_AUTO[@]}));  then MENU_AUTO=("${MENU_SNAP_AUTO[@]}");  else MENU_AUTO=();  fi
    MENU_LAST_KEY=$MENU_SNAP_LAST
    # 先清空再恢复：撤销后不能残留快照里没有的 OPT 键
    local k i
    for k in "${!OPT[@]}"; do unset "OPT[$k]"; done
    for ((i=0; i<${#MENU_SNAP_OPT_KEYS[@]}; i++)); do
        OPT[${MENU_SNAP_OPT_KEYS[$i]}]=${MENU_SNAP_OPT_VALS[$i]}
    done
    MENU_SNAP_VALID=0
    return 0
}

# ---------------------------------------------------------------------------
# 阶段 1：安装路径与全局配置项
# ---------------------------------------------------------------------------
cfg_item() {
    OG_CFG_KEYS+=("$1"); OG_CFG_LABELS+=("$2"); OG_CFG_KINDS+=("$3")
}

build_cfg_items() {
    OG_CFG_KEYS=(); OG_CFG_LABELS=(); OG_CFG_KINDS=()
    cfg_item NGINX_PREFIX            'Nginx 安装前缀'        path
    cfg_item NGINX_CONF              'Nginx 主配置文件'      file
    cfg_item NGINX_VHOST_DIR         '站点配置目录'          path
    cfg_item NGINX_SNIPPET_DIR       'Nginx 片段目录'        path
    cfg_item NGINX_LOG_DIR           'Nginx 日志目录'        path
    cfg_item WEB_ROOT_BASE           '站点根目录基址'        path
    cfg_item ACME_WEBROOT            'HTTP-01 验证目录'      path
    cfg_item SSL_DIR                 '证书存放目录'          path
    cfg_item LOG_DIR                 '脚本日志目录'          path
    cfg_item BACKUP_ROOT             '配置备份根目录'        path
    cfg_item STATE_DIR               '状态目录'              path
    cfg_item SRC_CACHE_DIR           '源码缓存目录'          path
    cfg_item RUN_USER                '服务运行用户'          user
    cfg_item RUN_GROUP               '服务运行组'            user
    cfg_item NGINX_MAKE_JOBS         '编译并发数(空=CPU核数)' scalar
    cfg_item PHP_MEMORY_LIMIT        'PHP 内存上限'          scalar
    cfg_item PHP_UPLOAD_MAX_FILESIZE 'PHP 上传上限'          scalar
    cfg_item CLIENT_MAX_BODY_SIZE    'Nginx 请求体上限'      scalar
    cfg_item DB_BIND_ADDRESS         '数据库监听地址'        scalar
    cfg_item DB_INNODB_BUFFER_POOL   'InnoDB 缓冲池'         scalar
    cfg_item RENEW_CHECK_TIME        '每日续期检查时刻'      scalar
}

cfg_get() { local k=$1; printf '%s' "${!k-}"; }
cfg_set() { local k=$1 v=$2; printf -v "$k" '%s' "$v"; }

cfg_validate() {
    local kind=$1 v=$2 key=${3:-}
    case $kind in
        path|file)
            [[ $v == /* && $v != / && $v != */ ]] || {
                log_warn '路径不合法：必须是绝对路径，且不能以 / 结尾'; return 1; }
            [[ $v != *[[:space:]]* ]] || {
                log_warn '路径不合法：不能包含空格或制表符'; return 1; }
            case $v in
                /etc|/usr|/usr/local|/var|/bin|/sbin|/boot|/dev|/proc|/sys|/root)
                    log_warn '路径不合法：不能把系统根目录当作安装/备份目录'; return 1 ;;
            esac
            # ACME_WEBROOT 会被 chown 给 Web 用户，必须限制在明确的站点目录根下。
            if [[ $key == ACME_WEBROOT ]] && declare -F ws_guard_acme_webroot >/dev/null 2>&1; then
                ws_guard_acme_webroot "$v" || return 1
            fi
            # 「文件」项填了目录，是最容易犯也最难自查的错：值本身是合法绝对路径，
            # 校验一路通过，直到 systemctl restart 才报「control process exited」。
            # 实测事故：把 Nginx 主配置填成 /usr/local/nginx（目录）。
            if [[ $kind == file ]]; then
                if [[ -d $v ]]; then
                    log_warn "这里需要文件路径，但「$v」是一个已存在的目录"
                    log_warn "  正确示例：${NGINX_PREFIX}/conf/nginx.conf"
                    return 1
                fi
                if [[ $v != *.conf ]]; then
                    log_warn "主配置文件必须以 .conf 结尾：「$v」看起来是目录而不是文件"
                    log_warn "  正确示例：${NGINX_PREFIX}/conf/nginx.conf"
                    return 1
                fi
                if [[ -e $v && ! -f $v ]]; then
                    log_warn "「$v」已存在但不是普通文件"; return 1
                fi
            elif [[ -f $v ]]; then
                log_warn "这里需要目录路径，但「$v」是一个已存在的文件"; return 1
            fi
            ;;
        user)
            [[ $v =~ ^[a-z_][a-z0-9_-]*$ ]] || {
                log_warn '身份不合法：只允许小写字母、数字、下划线与连字符，且以字母/下划线开头'; return 1; }
            ;;
        scalar)
            [[ $v != *$'\n'* ]] || { log_warn '参数不能包含换行符'; return 1; }
            ;;
    esac
    return 0
}

# 在目录 d 下找与名字 b「只差几个字符」的兄弟目录：前缀互相包含且长度差 ≤ 4，
# 视为手误嫌疑（/usr/localcal ← /usr/local）。仅提示，不阻断。
cfg_similar_sibling() {
    local d=$1 b=$2 x la lb diff
    la=${#b}
    (( la >= 5 )) || return 1
    for x in "$d"/*/; do
        [[ -d $x ]] || continue
        x=${x%/}; x=${x##*/}
        [[ $x == "$b" ]] && continue
        [[ ${b,,} == "${x,,}"* || ${x,,} == "${b,,}"* ]] || continue
        # conf → conf.d / nginx → nginx-backup 这类是常见的有意命名，不算手误
        [[ ${b,,} == "${x,,}".* || ${b,,} == "${x,,}"[-_]* ]] && continue
        [[ ${x,,} == "${b,,}".* || ${x,,} == "${b,,}"[-_]* ]] && continue
        lb=${#x}
        (( lb >= 5 )) || continue
        diff=$(( la > lb ? la - lb : lb - la ))
        if (( diff > 0 && diff <= 4 )); then printf '%s' "$x"; return 0; fi
    done
    return 1
}

# 交叉校验：每一项单独看都合法、组合起来却装不起来的配置，必须在这里拦下。
# 返回 1 表示存在必须修改的冲突。
cfg_crosscheck() {
    local conf_dir p i j a b rc=0
    local -a names=(NGINX_PREFIX NGINX_VHOST_DIR NGINX_SNIPPET_DIR NGINX_LOG_DIR
                    WEB_ROOT_BASE ACME_WEBROOT SSL_DIR LOG_DIR BACKUP_ROOT STATE_DIR SRC_CACHE_DIR)
    conf_dir=$(dirname "$NGINX_CONF")

    if [[ $conf_dir == "$NGINX_PREFIX" ]]; then
        log_error "主配置文件不能直接放在 Nginx 安装前缀下（$conf_dir）"
        log_error "  请改成 $NGINX_PREFIX/conf/nginx.conf 之类的独立目录："
        log_error "  前缀目录里混入配置文件后，编译安装 / 升级时容易被覆盖，出问题也难以定位"
        rc=1
    fi
    case $conf_dir in
        "$NGINX_VHOST_DIR"|"$NGINX_SNIPPET_DIR"|"$NGINX_LOG_DIR")
            log_error "主配置文件所在目录不能与站点配置 / 片段 / 日志目录相同（$conf_dir）"
            log_error '  否则主配置会被自己 include，nginx -t 直接失败'
            rc=1 ;;
    esac

    for ((i=0; i<${#names[@]}; i++)); do
        for ((j=i+1; j<${#names[@]}; j++)); do
            a=${names[$i]}; b=${names[$j]}
            if [[ ${!a} == "${!b}" ]]; then
                log_error "配置冲突：${a} 与 ${b} 指向同一个目录（${!a}）"
                rc=1
            fi
        done
    done
    return $rc
}

# 可疑路径：找到「第一个不存在的路径分量」，把它与所在目录的兄弟比较。
# 只看最近一层不够——/usr/localcal/nginx.conf 里不存在的是 /usr/localcal 这一层。
cfg_suspect_path() {
    local cur=$1 base found
    while [[ -n $cur && $cur != / ]]; do
        base=${cur##*/}
        cur=$(dirname "$cur")
        if [[ -d $cur ]]; then
            found=$(cfg_similar_sibling "$cur" "$base") || return 1
            printf '%s/%s' "${cur%/}" "$found"
            return 0
        fi
    done
    return 1
}

# 路径体检：把「上级目录不存在、且与已有目录只差几个字母」的手误提前暴露。
# 实测事故：主配置填成 /usr/localcal/nginx —— 单项校验全过（合法绝对路径），
# 装到最后一步才以 systemd 报错收场。返回 1 表示有可疑项需要用户确认。
cfg_path_audit() {
    local items=(NGINX_CONF NGINX_PREFIX NGINX_VHOST_DIR NGINX_SNIPPET_DIR NGINX_LOG_DIR \
                 WEB_ROOT_BASE ACME_WEBROOT SSL_DIR LOG_DIR BACKUP_ROOT STATE_DIR SRC_CACHE_DIR)
    local p s hit=0
    printf '  %-24s %-42s %s\n' '路径项' '当前值' '状态' >&2
    printf '  %s\n' '----------------------------------------------------------------------------' >&2
    for p in "${items[@]}"; do
        if [[ -d ${!p} ]]; then
            printf '  %-24s %-42s %s\n' "$p" "${!p}" '已存在' >&2
        elif [[ -e ${!p} ]]; then
            printf '  %-24s %-42s %s\n' "$p" "${!p}" '已存在（非目录）' >&2
        elif s=$(cfg_suspect_path "${!p}"); then
            printf '  %-24s %-42s %s\n' "$p" "${!p}" "将创建（⚠ 与已有路径 $s 高度相似，疑似手误）" >&2
            hit=1
        else
            printf '  %-24s %-42s %s\n' "$p" "${!p}" '将创建' >&2
        fi
    done

    # 片段目录名手误（snippets → snipets / snippeds）：vhost 的 include 是按变量渲染的，
    # 写错照样能跑，但后面看一眼配置会以为漏了目录。归到「需要确认」这一类，
    # 让用户在自检这里就能说「不对，我去改」，而不是等到装完才发现。
    local snip=${NGINX_SNIPPET_DIR##*/}
    if [[ $snip != snippets && $snip == snip* ]]; then
        printf '  %-24s %-42s %s\n' '（片段目录名）' "$snip" \
            '⚠ 与默认名 snippets 高度相似，疑似手误' >&2
        hit=1
    fi
    return $hit
}

# 只确认一项：返修时不必把 21 项重按一遍（实测中用户为此连按了两次回车 21 遍）
cfg_walk_one() {
    local i=$1 n=${#OG_CFG_KEYS[@]} key label kind cur ans
    key=${OG_CFG_KEYS[$i]}; label=${OG_CFG_LABELS[$i]}; kind=${OG_CFG_KINDS[$i]}
    cur=$(cfg_get "$key")
    while :; do
        ans=$(ask "  [返修 $((i+1))/$n] $label" "$cur")
        case ${ans,,} in
            b|back) log_info '取消返修，回到自检'; return 0 ;;
        esac
        if [[ $ans == '-' && $kind == scalar ]]; then
            cfg_set "$key" ''; log_info "$label 已置空"; return 0
        fi
        if [[ $ans == "$cur" ]]; then log_info "$label 保持当前值：$cur"; return 0; fi
        if cfg_validate "$kind" "$ans" "$key"; then
            cfg_set "$key" "$ans"; log_info "$label：$cur → $ans"; return 0
        fi
        log_warn '输入未被采纳，请重新输入（b 取消返修 / 回车保持当前值）'
    done
}

# 让用户指定要返修的那一项：输入序号只改这一项，r 才重新逐项确认全部。
# 早先「回车=从第 1 项重新逐项确认」的默认会导致改一处要按 21 次回车，
# 连续两次回车还会把 21 项走两遍（while 里 cfg_walk 被调了两次）。
cfg_fix_hint() {
    local n=${#OG_CFG_KEYS[@]} pick
    pick=$(ask "  输入要修改的序号（1-$n；回车=回到自检；r=重新逐项确认全部；q=取消）" '')
    case ${pick,,} in
        r|all|reset) cfg_walk 0; return 0 ;;
        '')
            CFG_FIX_EMPTY=$(( ${CFG_FIX_EMPTY:-0} + 1 ))
            if (( CFG_FIX_EMPTY >= 3 )); then
                menu_abort '路径冲突连续 3 次未修改，已停止（未写入任何文件）'
            fi
            log_info '未做修改，重新自检（同样的冲突会再报一次；输入序号可直接改那一项）'
            return 0 ;;
    esac
    CFG_FIX_EMPTY=0
    if [[ $pick =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= n )); then
        cfg_walk_one "$((pick-1))"
    else
        log_warn "「$pick」不是有效序号（1-$n）；回车回到自检，r 重新逐项确认全部"
    fi
}

cfg_postcheck() {
    local conf_dir
    conf_dir=$(dirname "$NGINX_CONF")
    # vhost 模板里的 include 直接引用 $NGINX_SNIPPET_DIR，不再假定目录名叫 snippets；
    # 因此这里只做提示，不要求用户去同步模板。
    if [[ $NGINX_SNIPPET_DIR != "$conf_dir/snippets" ]]; then
        log_info "片段目录已自定义：$NGINX_SNIPPET_DIR（vhost 的 include 会按该路径生成，无需再同步模板）"
    fi
    case $NGINX_SNIPPET_DIR in
        */snippet|*/snippets) : ;;
        *) log_warn "片段目录名不是默认的 snippets（$NGINX_SNIPPET_DIR）：vhost 会按这个路径 include，功能不受影响" ;;
    esac
    return 0
}

# cfg_walk [起始下标]：默认从第 1 项开始；交叉校验失败时可直接跳到指定项返修
cfg_walk() {
    local i=${1:-0} n=${#OG_CFG_KEYS[@]} key label kind cur ans
    (( i < 0 )) && i=0
    (( i >= n )) && i=0
    while (( i < n )); do
        key=${OG_CFG_KEYS[$i]}; label=${OG_CFG_LABELS[$i]}; kind=${OG_CFG_KINDS[$i]}
        cur=$(cfg_get "$key")
        ans=$(ask "  [$((i+1))/$n] $label" "$cur")
        case ${ans,,} in
            a|all)
                log_info "剩余 $((n-i)) 项沿用默认值"
                break ;;
            b|back)
                if (( i > 0 )); then (( i-- )); continue; fi
                log_warn '已经是第一项，无法再返回'
                continue ;;
        esac
        if [[ $ans == '-' && $kind == scalar ]]; then
            cfg_set "$key" ''
            log_info "$label 已置空"
            (( i++ )); continue
        fi
        if [[ $ans == "$cur" ]]; then (( i++ )); continue; fi
        if cfg_validate "$kind" "$ans" "$key"; then
            cfg_set "$key" "$ans"
            log_info "$label：$cur → $ans"
            (( i++ ))
        else
            log_warn '输入未被采纳，请重新输入（b 返回上一项 / a 采用剩余默认值 / q 取消）'
        fi
    done
    return 0
}

cfg_summary() {
    local net='国际 / 海外（直连官方上游）'
    case ${MIRROR_PROFILE:-off} in
        cn|china|on|yes|custom) net='国内（镜像加速）' ;;
        auto)                   net='自动判断（按上游延迟）' ;;
    esac
    printf '  %-22s %s\n' '配置项' '本次采用值' >&2
    printf '  %s\n' '--------------------------------------------------------------' >&2
    printf '  %-22s %s\n' 'Nginx 安装前缀'  "$NGINX_PREFIX" >&2
    printf '  %-22s %s\n' 'Nginx 主配置'    "$NGINX_CONF" >&2
    printf '  %-22s %s\n' '站点根目录基址'  "$WEB_ROOT_BASE" >&2
    printf '  %-22s %s\n' '证书目录'        "$SSL_DIR" >&2
    printf '  %-22s %s\n' '日志 / 备份 / 状态' "$LOG_DIR | $BACKUP_ROOT | $STATE_DIR" >&2
    printf '  %-22s %s\n' '运行身份'        "$RUN_USER:$RUN_GROUP" >&2
    printf '  %-22s %s\n' '网络环境'        "$net（镜像档位 ${MIRROR_PROFILE:-off}）" >&2
    if declare -F runtime_ids >/dev/null 2>&1; then
        local rid rvopt rsel=''
        for rid in $(runtime_ids); do
            rvopt=$(runtime_arg_name "$rid" 2>/dev/null || printf '%s_version' "$rid")
            [[ -n $(opt "$rvopt") ]] || continue
            rsel="$rsel $(component_label "$rid" 2>/dev/null || printf '%s' "$rid") $(opt "$rvopt")"
        done
        [[ -n $rsel ]] && printf '  %-22s %s\n' '运行时' "${rsel# }" >&2
    fi
    if list_contains "${MENU_COMPS[*]-}" composer; then
        printf '  %-22s %s\n' 'Composer' \
            "$(opt composer_version "${COMPOSER_VERSION:-}")（固定 SHA256，PHP CLI 依赖）" >&2
    fi
    if list_contains "${MENU_COMPS[*]-}" redis; then
        local rv
        rv=$(opt redis_version "${REDIS_VERSION_DEFAULT:-auto}")
        if [[ $rv == auto ]]; then
            printf '  %-22s %s\n' 'Redis' "auto（发行版仓库，端口 ${REDIS_PORT:-6379}）" >&2
        else
            printf '  %-22s %s\n' 'Redis' "源码编译 ${rv} → $(redis_resolve_version "$rv")（独立服务 ${REDIS_SOURCE_SERVICE}）" >&2
        fi
    fi
    return 0
}

# 网络环境是阶段 1 的最后一项：它决定所有下载与仓库来源，但不能混进组件清单。
choose_network_profile() {
    menu_sub '网络环境（决定全部下载与仓库来源）'
    if [[ -n ${OG_MIRROR_CLI:-} ]]; then
        menu_note "命令行已指定镜像档位 $OG_MIRROR_CLI，跳过选择"
        return 0
    fi
    local saved def ans
    saved=$(state_get mirror-profile)
    def=1
    case ${saved,,} in
        off|none|no|0|disable*) def=2 ;;
    esac
    if (( ASSUME_YES )) && [[ -z $saved ]]; then def=2; fi
    menu_item 1 '国内服务器' normal '启用国内镜像加速（下载 / 第三方仓库 / 系统源自动择优，失败回落官方）'
    menu_item 2 '国际 / 海外' normal '直连官方上游，不修改任何软件源'
    menu_note '命令行等价参数：--mirror cn / --no-mirror；选择会在安装时持久化'
    ans=$(ask '请选择 1 或 2' "$def")
    case ${ans,,} in
        1|cn|china|国内)                     ans=1 ;;
        2|intl|int|global|off|no|国际|海外)   ans=2 ;;
        *) log_warn "无法识别 '$ans'，按默认值 $def 处理"; ans=$def ;;
    esac
    if [[ $ans == 1 ]]; then
        OPT[mirror]=cn; OG_MIRROR_CLI=cn; MIRROR_PROFILE=cn
        menu_item 1 '国内服务器' active '镜像档位将在安装时持久化'
        log_info '网络环境：国内（镜像加速已启用）'
    else
        OPT[mirror]=off; OG_MIRROR_CLI=off; MIRROR_PROFILE=off
        menu_item 2 '国际 / 海外' active '直连官方上游，不改系统源'
        log_info '网络环境：国际 / 海外（直连官方上游）'
    fi
}

choose_global_config() {
    menu_phase 1 '安装路径与全局配置项'
    menu_note "默认值取自 $CONFIG_FILE；本阶段只修改内存中的变量，不写入磁盘、不创建目录。"
    build_cfg_items
    local i n=${#OG_CFG_KEYS[@]} mode
    printf '  %-4s %-26s %-8s %s\n' '序号' '配置项' '类型' '默认值' >&2
    printf '  %s\n' '----------------------------------------------------------------------------' >&2
    for ((i=0; i<n; i++)); do
        printf '  %-4s %-26s %-8s %s\n' "$((i+1))" "${OG_CFG_LABELS[$i]}" \
            "${OG_CFG_KINDS[$i]}" "$(cfg_get "${OG_CFG_KEYS[$i]}")" >&2
    done
    menu_note '说明：片段目录可自定义，vhost 的 include 会按 NGINX_SNIPPET_DIR 渲染，不需要同步改模板。'
    menu_note '类型说明：file=单个配置文件（必须以 .conf 结尾，不能填目录）；path=目录路径。填错会在下面的自检里被拦下。'
    menu_note '逐项模式：回车=采用默认值；输入新值=修改；输入 - =置空；b=返回上一项；a=采用剩余全部默认值；q=取消。'
    mode=$(menu_pick '1 全部采用默认并继续 / 2 逐项确认或修改' 1 '1 2')
    if [[ $mode == 2 ]]; then
        cfg_walk                  # 首轮全量逐项确认；返修只改被点出的那一项
        while :; do
            menu_sub '阶段 1 自检：路径体检 + 交叉校验（写盘前的最后一道关）'
            if ! cfg_crosscheck; then
                log_warn '以上冲突必须修正后才能继续（本阶段仍未写入任何文件）'
                if (( ASSUME_YES )); then
                    menu_abort '阶段 1 的路径配置存在冲突，请检查 config/versions.conf'
                fi
                cfg_fix_hint
                continue
            fi
            if cfg_path_audit; then break; fi
            if (( ASSUME_YES )) || confirm '以上路径确认无误、继续安装？'; then break; fi
            log_warn '已取消继续：请返修可疑路径（输入序号只改那一项，r 重新逐项确认）'
            cfg_fix_hint
        done
    else
        menu_note '已全部采用默认值（如需修改可在阶段 3 输入 e 返回）。'
        cfg_crosscheck || menu_abort '默认路径配置存在冲突，请检查 config/versions.conf'
    fi
    cfg_postcheck
    choose_network_profile
    menu_sub '阶段 1 配置摘要'
    cfg_summary
    return 0
}

# ---------------------------------------------------------------------------
# 阶段 2：可选组件清单
# ---------------------------------------------------------------------------
draw_component_catalog() {
    menu_phase 2 '可选组件清单（选择 / 修改 / 确认）'
    menu_note '按序号进入该项配置；已选项可再次进入修改或移除。完成前系统零变更。'
    local db state note s1=normal s2=normal idx
    db=$(opt db none)
    [[ $db == mariadb ]] && s2=locked
    [[ $db == mysql   ]] && s1=locked

    if list_contains "${MENU_COMPS[*]-}" nginx; then
        if [[ $(opt nginx_method "${NGINX_METHOD:-source}") == repo ]]; then
            menu_item 1 'Nginx（Web 服务）' active \
                "官方仓库二进制（$(nginx_pkg)）；版本 $(opt nginx_version "$NGINX_VERSION_DEFAULT")"
        else
            menu_item 1 'Nginx（Web 服务）' active \
                "源码编译到 $NGINX_PREFIX；版本 $(opt nginx_version "$NGINX_VERSION_DEFAULT")"
        fi
    else
        menu_item 1 'Nginx（Web 服务）' normal "未选；可选版本 $NGINX_VERSION_CHOICES"
    fi

    if list_contains "${MENU_COMPS[*]-}" php; then
        menu_item 2 'PHP-FPM' active \
            "版本 $(opt php_version "$PHP_VERSION_DEFAULT")；缓存=$(opt php_cache "$PHP_CACHE_DEFAULT")；扩展=$(opt php_ext "$PHP_EXT_DEFAULT")"
    else
        menu_item 2 'PHP-FPM' normal "未选；可选版本 $PHP_VERSION_CHOICES"
    fi

    menu_item 3 'Composer（PHP 依赖管理器）' \
        "$(list_contains "${MENU_COMPS[*]-}" composer && printf active || printf normal)" \
        "固定版本 ${COMPOSER_VERSION:-?}；单文件 ${COMPOSER_BIN:-/usr/local/bin/composer}；依赖 PHP CLI"

    note="可选版本 $MARIADB_VERSION_CHOICES"
    [[ $s1 == locked ]] && note="已锁定：本次已选 MySQL $(opt db_version "$MYSQL_VERSION_DEFAULT")，输入 x 清除数据库选择后解锁"
    [[ $db == mariadb ]] && { state=active; note="已选版本 $(opt db_version "$MARIADB_VERSION_DEFAULT")；root 密码=$(db_pw_short)"; } || state=$s1
    menu_item 4 'MariaDB LTS' "$state" "$note"

    note="可选版本 $MYSQL_VERSION_CHOICES"
    [[ $s2 == locked ]] && note="已锁定：本次已选 MariaDB $(opt db_version "$MARIADB_VERSION_DEFAULT")，输入 x 清除数据库选择后解锁"
    [[ $db == mysql ]] && { state=active; note="已选版本 $(opt db_version "$MYSQL_VERSION_DEFAULT")；root 密码=$(db_pw_short)"; } || state=$s2
    # arm64 上 Debian/Ubuntu 的 MySQL 官方 apt 源没有包：直接在清单里标为不可选，
    # 而不是等用户选中后报错再退回清单——那种「选了没反应、只能自己猜」的体验很差
    # （实测用户会反复输入 5，因为看不出该改选哪个）。
    if [[ $state != active ]] && declare -F db_mysql_apt_arch_blocked >/dev/null 2>&1 \
       && db_mysql_apt_arch_blocked; then
        state=locked
        note="本机 Debian/Ubuntu arm64 无官方 MySQL apt 包；请选 4) MariaDB（官方源覆盖 arm64）"
    fi
    # 曾根据单次失败把 el10 的 MySQL 标成不可用，那是误判：
    # 实测 Rocky 10.3 aarch64 上 mysql-community-server 8.4.13 可以正常工作，
    # 失败的真实原因是「已装的 MariaDB 残留」+「appstream 的 mysql8.x 被当作
    # 弱依赖自动拉入」。后者加 --setopt=install_weak_deps=False 即可解决，
    # 前者在安装前预检并提示卸载。所以这里不再锁定，只在已选 MariaDB 时保持互斥。
    menu_item 5 'MySQL LTS' "$state" "$note"
    menu_item 6 'PostgreSQL（本地数据库）' \
        "$(list_contains "${MENU_COMPS[*]-}" postgresql && printf active || printf normal)" \
        "发行版包；仅回环 ${POSTGRESQL_BIND_ADDRESS:-127.0.0.1}:${POSTGRESQL_PORT:-5432}；不改 pg_hba.conf"
    menu_note 'MariaDB / MySQL 共用 3306 端口与数据目录；PostgreSQL 使用 5432，可与它们共存。'
    menu_item x '清除数据库选择 / 解锁互斥' normal '把 MariaDB / MySQL 恢复为都可选'

    # 缓存与运行时同级展示，不再藏在二级菜单里
    if declare -F redis_register_components >/dev/null 2>&1 || declare -F redis_present >/dev/null 2>&1; then
        if list_contains "${MENU_COMPS[*]-}" redis; then
            local rv rmode='发行版仓库，版本自动'
            rv=$(opt redis_version "${REDIS_VERSION_DEFAULT:-auto}")
            if [[ $rv != auto ]]; then
                rmode="源码编译 ${rv}（基线 $(redis_resolve_version "$rv")，独立服务 ${REDIS_SOURCE_SERVICE}）"
            fi
            menu_item 7 'Redis（缓存 / 消息队列）' active "$rmode"
        else
            menu_item 7 'Redis（缓存 / 消息队列）' normal \
                "未选；auto=发行版仓库；8/7=源码编译（需 ${REDIS_PORT:-6379} 端口空闲）"
        fi
    else
        menu_item 7 'Redis（缓存 / 消息队列）' normal 'Redis 模块未加载（检查 lib/redis.sh）'
    fi
    menu_item 8 'Memcached（本地缓存）' \
        "$(list_contains "${MENU_COMPS[*]-}" memcached && printf active || printf normal)" \
        "发行版包；托管 drop-in；只监听 ${MEMCACHED_BIND_ADDRESS:-127.0.0.1}:${MEMCACHED_PORT:-11211}"

    idx=9
    if declare -F runtime_ids >/dev/null 2>&1; then
        local rid rlabel rvopt rver rchoices
        for rid in $(runtime_ids); do
            rlabel=$(component_label "$rid" 2>/dev/null || printf '%s' "$rid")
            rvopt=$(runtime_arg_name "$rid" 2>/dev/null || printf '%s_version' "$rid")
            rver=$(opt "$rvopt" "$(component_default_version "$rid" 2>/dev/null || printf '')")
            rchoices=$(component_choices "$rid" 2>/dev/null || printf '')
            if list_contains "${MENU_COMPS[*]-}" "$rid"; then
                menu_item "$idx" "$rlabel" active "版本 $rver（已选）"
            else
                menu_item "$idx" "$rlabel" normal "未选；可选版本 ${rchoices:--}；预编译包"
            fi
            idx=$((idx + 1))
        done
    fi
    menu_note 'Maven 依赖 JDK：选 Maven 会自动补齐 JDK（本机已有 java 时跳过）。'
    # Maven 3.9 / 3.10 都只要求 Java 8+，本脚本的 JDK 17/21/25 都满足；
    # 但用户机器上可能已有更老的 java 被优先使用，这里把要求写出来便于对照。
    # 注意不能写 flag maven：OPT 里没有 maven 键（选组件记录在 MENU_COMPS），
    # flag 永远为假，这条提示从未显示过。
    if list_contains "${MENU_COMPS[*]-}" maven; then
        local _mv _need
        _mv=$(opt maven_version "$MAVEN_VERSION_DEFAULT")
        _need=$(maven_min_java_major "$_mv" 2>/dev/null || printf '8')
        menu_note "Maven ${_mv} 要求 Java ${_need}+；本脚本 JDK 选项目前为 $(opt jdk_version "$JDK_VERSION_DEFAULT")"
    fi

    if flag need_vhost; then
        if flag no_php; then
            menu_item 12 '站点 / 虚拟主机' active \
                "纯静态 $(opt domain '未填域名')；根目录 $(opt web_root "${WEB_ROOT_BASE}/$(opt domain)")"
        else
            menu_item 12 '站点 / 虚拟主机' active \
                "PHP 站点 $(opt domain '未填域名')；独立 pool=$(opt php_pool yes)"
        fi
    else
        menu_item 12 '站点 / 虚拟主机' normal '未创建；可选 PHP 站点 / 纯静态站点'
    fi

    if flag https; then
        menu_item 13 'HTTPS 证书与自动续期' active \
            "验证=$(opt issue_mode "$ACME_ISSUE_MODE")；邮箱=$(opt email '未填')；www=$(flag no_www && printf '否' || printf '是')；HSTS=$(flag hsts && printf '是' || printf '否')"
    else
        menu_item 13 'HTTPS 证书与自动续期' normal '未启用；acme.sh 签发 + 每日自动续期 + 失败告警'
    fi

    # fail2ban 的可用性前置判定：部分发行版（实测 openEuler 24.03 的基础仓库
    # 与 EPOL）根本不提供这个包。在清单里直接标出来，比让用户选好、确认、
    # 装到最后一步才失败要好得多 —— 那时用户已经等了几分钟。
    local _f2b_state _f2b_note _f2b_os
    _f2b_state=$(list_contains "${MENU_COMPS[*]-}" fail2ban && printf active || printf normal)
    _f2b_note="发行版包；默认只写托管 jail 不启用；启用前检查 SSH 登录方式"
    if declare -F fail2ban_distro_unavailable >/dev/null 2>&1 \
       && fail2ban_distro_unavailable; then
        _f2b_state=locked
        _f2b_os=${OS_ID:-}
        [[ -n $_f2b_os ]] || _f2b_os=$(fail2ban_os_id 2>/dev/null || printf '')
        _f2b_note="本机发行版不提供 fail2ban（${_f2b_os:-未知} 的基础仓库与 EPOL 均无此包）；请用 firewalld ipset 或 sshd 的 MaxAuthTries 做 SSH 防护，或从源码构建"
    fi
    menu_item 14 'fail2ban（SSH / Nginx 防护）' "$_f2b_state" "$_f2b_note"
    menu_item f '套用推荐预设' normal "组件恢复为默认组合 ${DEFAULT_COMPONENTS:-（未配置）}；站点 / 证书不变"
    menu_item u '撤销最近一次修改' normal '恢复到上一次修改前的状态（不是删除组件）'
    menu_item c '清空全部选择' normal '组件、站点、证书全部恢复未选（阶段 1 配置保留）'
    menu_item d '完成选择，生成安装清单' normal '进入阶段 3 复核'
    menu_item q '取消并退出' normal '零变更退出（也可随时按 Ctrl-C）'
    return 0
}

configure_nginx() {
    menu_sub 'Nginx（Web 服务）'
    if [[ $(opt nginx_method "${NGINX_METHOD:-source}") == repo ]]; then
        menu_note '当前安装方式：nginx.org 官方仓库二进制（NGINX_METHOD=repo）；版本需完整补丁号。'
    else
        menu_note '当前安装方式：源码编译（NGINX_METHOD=source）；自定义模块可继续用源码模式。'
    fi
    menu_item 1 '安装 / 修改版本' normal "可选版本 $NGINX_VERSION_CHOICES"
    menu_item 2 '不安装（从清单移除）' normal '沿用本机已有实例；若后面建站会自动补齐'
    menu_item 3 '返回组件清单' normal
    local ans ver
    ans=$(menu_pick '请选择 1 / 2 / 3' 1 '1 2 3')
    case $ans in
        1)
            ver=$(wizard_pick_version '  Nginx 版本' "$(opt nginx_version "$NGINX_VERSION_DEFAULT")" \
                "$NGINX_VERSION_CHOICES" 'Nginx')
            OPT[nginx_version]=$ver
            menu_add nginx
            MENU_LAST_KEY=nginx
            if [[ -n ${NGINX_MAINLINE:-} && $ver == "$NGINX_MAINLINE" ]]; then
                log_warn "Nginx $ver 是 mainline（开发分支），生产建议 ${NGINX_VERSION_DEFAULT:-stable}"
            fi
            log_info "Nginx $ver 已加入清单" ;;
        2)
            menu_remove nginx
            unset 'OPT[nginx_version]'
            MENU_LAST_KEY=nginx
            log_info 'Nginx 已从清单移除' ;;
    esac
    return 0
}

configure_php() {
    menu_sub 'PHP-FPM'
    menu_item 1 '安装 / 修改版本与扩展' normal "可选版本 $PHP_VERSION_CHOICES"
    menu_item 2 '不安装（从清单移除）' normal '纯静态站点无需 PHP'
    menu_item 3 '返回组件清单' normal
    local ans ver cache ext
    ans=$(menu_pick '请选择 1 / 2 / 3' 1 '1 2 3')
    case $ans in
        1)
            menu_note "可选 PHP 版本：$PHP_VERSION_CHOICES"
            ver=$(wizard_pick_version '  PHP 版本' "$(opt php_version "$PHP_VERSION_DEFAULT")" \
                "$PHP_VERSION_CHOICES" 'PHP' branch)
            menu_note "可选缓存组件：$PHP_CACHE_CHOICES"
            cache=$(ask '  缓存组件（逗号分隔，输入 - 置空）' "$(opt php_cache "$PHP_CACHE_DEFAULT")")
            menu_note "可选常用扩展：$PHP_EXT_CHOICES"
            ext=$(ask '  常用扩展（逗号分隔，输入 - 置空）' "$(opt php_ext "$PHP_EXT_DEFAULT")")
            [[ $cache == '-' ]] && cache=''
            [[ $ext == '-' ]] && ext=''
            OPT[php_version]=$ver; OPT[php_cache]=$cache; OPT[php_ext]=$ext
            menu_add php
            MENU_LAST_KEY=php
            case $ver in
                8.2|8.1) log_warn "PHP $ver 已接近或超过 EOL（2026-12-31 后 8.2 不再支持）：生产建议 8.4 / 8.5 / 8.6" ;;
                8.6) log_warn "PHP 8.6 为 2026-11-19 新发布的分支：语言与扩展兼容性需自行验证，保守场景建议 8.4 / 8.5" ;;
            esac
            log_info "PHP $ver 已加入清单（缓存=${cache:-无}，扩展=${ext:-无}）" ;;
        2)
            menu_remove php
            unset 'OPT[php_version]' 'OPT[php_cache]' 'OPT[php_ext]'
            MENU_LAST_KEY=php
            log_info 'PHP 已从清单移除' ;;
    esac
    return 0
}

configure_clear_db() {
    menu_remove mariadb
    menu_remove mysql
    OPT[db]=none
    unset 'OPT[db_version]' 'OPT[db_pw_mode]' 'OPT[db_root_password]'
    MENU_LAST_KEY=db
    log_info '已清除数据库选择，MariaDB / MySQL 重新变为可选'
}

# 数据库 root 密码策略：紧跟在「选类型 + 选版本」之后问，因为它属于安装产物的一部分，
# 而不是装完之后再说。默认自动生成，避免用户被逼着想密码。
db_pw_short() {
    local p=${OPT[db_root_password]-}
    case ${OPT[db_pw_mode]-} in
        auto)   printf '自动生成' ;;
        manual) printf '手动指定（%s 位）' "${#p}" ;;
        config)
            if [[ -n ${OG_DB_PASSWORD_CONF:-} ]]; then
                printf '配置文件指定（%s 位）' "${#OG_DB_PASSWORD_CONF}"
            else
                printf '自动生成'
            fi ;;
        *)
            if [[ -n ${OG_DB_PASSWORD_CONF:-} ]]; then
                printf '配置文件指定（%s 位）' "${#OG_DB_PASSWORD_CONF}"
            else
                printf '自动生成'
            fi ;;
    esac
}

db_prompt_password() {
    local type=$1 ans p1 p2 tries=0 def
    if (( ASSUME_YES )); then OPT[db_pw_mode]=auto; return 0; fi
    menu_sub "数据库 root 密码（$type）"
    menu_note '只设置本次新装实例的 root@localhost；本机已有的数据库实例，密码绝不动。'
    menu_note '密码最后会在终端显示一次，同时写入 0600 凭据文件，不会进日志。'
    menu_item 1 '自动生成 24 位随机密码（推荐）' normal '自带大小写/数字/特殊字符；装完显示一次并落盘 /root/.oneghost_db_credentials'
    menu_item 2 '手动指定密码' normal '≥8 位且含大小写+数字+特殊字符；不回显；需连输两次'
    # 默认项跟随「当前已选」：再次进来只是改版本时，不该悄悄把手动密码打回自动
    case ${OPT[db_pw_mode]-} in
        manual) def=2 ;;
        config) def=3 ;;
        auto)   def=1 ;;
        *)      [[ -n ${OG_DB_PASSWORD_CONF:-} ]] && def=3 || def=1 ;;
    esac
    if [[ -n ${OG_DB_PASSWORD_CONF:-} ]]; then
        menu_item 3 '沿用 versions.conf 里的 DB_ROOT_PASSWORD' normal "已配置 ${#OG_DB_PASSWORD_CONF} 位"
    else
        menu_item 3 '沿用 versions.conf 里的 DB_ROOT_PASSWORD' normal '当前为空 → 等同于自动生成'
    fi
    ans=$(menu_pick '请选择 1 / 2 / 3' "$def" '1 2 3')
    case $ans in
        1)
            OPT[db_pw_mode]=auto
            unset 'OPT[db_root_password]'
            log_info '数据库 root 密码：自动生成（安装结束时显示一次）' ;;
        2)
            while :; do
                if [[ ${OPT[db_pw_mode]-} == manual && -n ${OPT[db_root_password]-} ]]; then
                    p1=$(ask_secret '  输入数据库 root 密码（不回显，每敲一位显示一个 *；回车沿用已设的值）: ')
                    [[ -z $p1 ]] && { log_info "沿用已设定的 root 密码（${#OPT[db_root_password]} 位）"; return 0; }
                else
                    p1=$(ask_secret '  输入数据库 root 密码（不回显，每敲一位显示一个 *）: ')
                fi
                if ! db_password_policy_check "$p1"; then
                    (( tries++ ))
                    if (( tries >= 3 )); then
                        # 别因为一条密码把整套向导（几十分钟的选择）全部作废：
                        # 自动切换成满足策略的随机密码，并明确告知。
                        OPT[db_pw_mode]=auto
                        unset 'OPT[db_root_password]'
                        log_warn 'root 密码连续 3 次不符合策略：已自动改用 24 位随机密码（安装结束时显示一次并写入 0600 凭据文件）'
                        return 0
                    fi
                    continue
                fi
                p2=$(ask_secret '  再输入一次确认（同样显示 *）: ')
                if [[ $p1 != "$p2" ]]; then
                    (( tries++ ))
                    if (( tries >= 3 )); then
                        OPT[db_pw_mode]=auto
                        unset 'OPT[db_root_password]'
                        log_warn '两次输入连续 3 次不一致：已自动改用 24 位随机密码（安装结束时显示一次）'
                        return 0
                    fi
                    log_warn '两次输入不一致，请重新输入'
                    continue
                fi
                break
            done
            OPT[db_pw_mode]=manual
            OPT[db_root_password]=$p1
            log_info "数据库 root 密码：已手动指定（${#p1} 位，安装结束时显示一次）" ;;
        *)
            OPT[db_pw_mode]=config
            if [[ -n ${OG_DB_PASSWORD_CONF:-} ]]; then
                log_info "数据库 root 密码：沿用 versions.conf（${#OG_DB_PASSWORD_CONF} 位）"
                # 提前提示，别等到装完 MySQL 才因为 ERROR 1819 失败
                if ! db_password_policy_check "$OG_DB_PASSWORD_CONF" >/dev/null 2>&1; then
                    log_warn 'versions.conf 里的 DB_ROOT_PASSWORD 不满足密码强度要求（≥8 位且含大小写+数字+特殊字符）'
                    log_warn '  安装时会改用自动生成的密码；想固定密码请先改配置'
                fi
            else
                log_info '数据库 root 密码：versions.conf 未指定 → 安装时随机生成'
            fi ;;
    esac
}

configure_db() {
    local type=$1 other ver ans choices
    [[ $type == mariadb ]] && other=mysql || other=mariadb
    [[ $type == mysql ]] && choices=$MYSQL_VERSION_CHOICES || choices=$MARIADB_VERSION_CHOICES
    menu_sub "数据库（$type；与 $other 互斥）"
    if [[ $type == mysql ]] && declare -F db_mysql_apt_arch_blocked >/dev/null 2>&1 \
       && db_mysql_apt_arch_blocked; then
        log_error "本机是 Debian/Ubuntu arm64：MySQL 官方 apt 源没有 arm64 包，脚本的 mysql 安装会失败。"
        log_info '请返回组件清单选择 4) MariaDB LTS（官方 apt 源覆盖 arm64）。'
        # 明确「本脚本不提供二进制安装」，避免用户以为可以自己丢个 tar 进去
        log_info '本脚本当前不支持 arm64 二进制安装 MySQL（评估结论见 docs/roadmap.md「待评估」一节）。'
        # 暂停一下再退回清单：否则用户只看到菜单重新打印，会以为「刚才那次输入丢了」，
        # 于是反复输入 5（实测连续 12 次）。这里让提示停留，并明确下一步按什么。
        if menu_tty && (( ! ASSUME_YES )); then
            printf '\n  按回车返回组件清单，然后输入 4 选 MariaDB > ' >&2
            read -r _ || true
        fi
        return 0
    fi
    if [[ $(opt db none) == "$other" ]]; then
        log_warn "本次已选 $other，$type 当前灰显不可选。"
        log_warn "请先输入 x 清除数据库选择（或输入 c 清空全部），再回来选 $type。"
        return 0
    fi
    menu_item 1 "安装 $type 并设定版本" normal "可选版本 $choices"
    menu_item 2 '不安装数据库（清除选择）' normal
    menu_item 3 '返回组件清单' normal
    ans=$(menu_pick '请选择 1 / 2 / 3' 1 '1 2 3')
    case $ans in
        1)
            local vlabel vchoices vdef vname
            if [[ $type == mysql ]]; then
                vname='MySQL'; vlabel='MySQL'; vchoices=$MYSQL_VERSION_CHOICES; vdef=$MYSQL_VERSION_DEFAULT
                menu_note "可选 MySQL LTS：$MYSQL_VERSION_CHOICES"
            else
                vname='MariaDB'; vlabel='MariaDB'; vchoices=$MARIADB_VERSION_CHOICES; vdef=$MARIADB_VERSION_DEFAULT
                menu_note "可选 MariaDB LTS：$MARIADB_VERSION_CHOICES"
            fi
            ver=$(wizard_pick_version "  $vname 版本" "$(opt db_version "$vdef")" \
                "$vchoices" "$vlabel" branch)
            OPT[db]=$type
            OPT[db_version]=$ver
            db_prompt_password "$type"
            menu_remove "$other"
            menu_add "$type"
            MENU_LAST_KEY=$type
            log_info "已选 $type $ver，$other 已锁定（灰显不可选）" ;;
        2) configure_clear_db ;;
    esac
    return 0
}

# 运行时组件（Node.js / JDK / Maven）：预编译包，装到 ${RUNTIME_PREFIX}/<id>/<ver>。
# 按序号进入即可添加 / 改版本；已选项再进入可改版本；r 移除全部。
# 单个运行时的配置子对话框（从主菜单第 5–7 项进入）
configure_runtime_one() {
    local id=$1 label='' vopt='' rchoices='' rdef='' ans='' ver=''
    label=$(component_label "$id" 2>/dev/null || printf '%s' "$id")
    vopt=$(runtime_arg_name "$id" 2>/dev/null || printf '%s_version' "$id")
    rchoices=$(component_choices "$id" 2>/dev/null || printf '')
    rdef=$(component_default_version "$id" 2>/dev/null || printf '')
    menu_sub "$label"
    if list_contains "${MENU_COMPS[*]-}" "$id"; then
        menu_note "当前已选：版本 $(opt "$vopt" "$rdef")"
    fi
    menu_item 1 '安装 / 修改版本' normal "可选版本 ${rchoices:--}；装到 ${RUNTIME_PREFIX:-/usr/local}/${id}/current"
    menu_item 2 '不安装（从清单移除）' normal '已安装的本机版本保持不动'
    menu_item 3 '返回组件清单' normal
    ans=$(menu_pick '请选择 1 / 2 / 3' 1 '1 2 3')
    case $ans in
        1)
            menu_note "可选版本：${rchoices:--}"
            if [[ -n $rchoices ]]; then
                ver=$(wizard_pick_version "  $label 版本" "$(opt "$vopt" "$rdef")" "$rchoices" "$label")
            else
                ver=$(ask "  $label 版本" "$(opt "$vopt" "$rdef")")
                ver=$(printf '%s' "$ver" | tr -d '[:space:]')
            fi
            [[ -n $ver ]] || { log_warn '版本不能为空'; return 0; }
            OPT[$vopt]=$ver
            menu_add "$id"
            MENU_LAST_KEY=$id
            if [[ $id == maven ]]; then
                log_info "已选 Maven $ver（若本机没有 JDK 会提示自动补齐）"
            else
                log_info "已选 $label $ver"
            fi ;;
        2)
            menu_remove "$id"
            unset "OPT[$vopt]"
            MENU_LAST_KEY=$id
            log_info "$label 已从清单移除" ;;
    esac
    return 0
}

# Composer：固定版本 + SHA256 的单文件组件；依赖 PHP CLI
configure_composer() {
    local ans='' ver='' rchoices='' rdef=''
    rchoices=$(component_choices composer 2>/dev/null || printf '')
    rdef=$(component_default_version composer 2>/dev/null || printf '')
    menu_sub 'Composer（PHP 依赖管理器）'
    if list_contains "${MENU_COMPS[*]-}" composer; then
        menu_note "当前已选：版本 $(opt composer_version "$rdef")"
    fi
    menu_note "安装到 ${COMPOSER_BIN:-/usr/local/bin/composer}；固定 SHA256 校验；不自动 self-update"
    menu_item 1 '安装 / 修改版本' normal "固定版本 ${rdef:-?}；升级 = 修改配置后 upgrade --with composer"
    menu_item 2 '不安装（从清单移除）' normal '保留本机已有 Composer（不接管）'
    menu_item 3 '返回组件清单' normal
    ans=$(menu_pick '请选择 1 / 2 / 3' 1 '1 2 3')
    case $ans in
        1)
            if [[ -n $rchoices ]]; then
                ver=$(wizard_pick_version '  Composer 版本' "$(opt composer_version "$rdef")" "$rchoices" 'Composer')
            else
                ver=$(ask '  Composer 版本' "$(opt composer_version "$rdef")")
                ver=$(printf '%s' "$ver" | tr -d '[:space:]')
            fi
            [[ -n $ver ]] || { log_warn '版本不能为空'; return 0; }
            OPT[composer_version]=$ver
            menu_add composer
            MENU_LAST_KEY=composer
            log_info "已选 Composer $ver（依赖 PHP CLI，缺失会自动补齐）" ;;
        2)
            menu_remove composer
            unset 'OPT[composer_version]'
            MENU_LAST_KEY=composer
            log_info 'Composer 已从清单移除' ;;
    esac
    return 0
}

# fail2ban：发行版包 + 托管 jail；默认只写配置不启用，避免误封锁死 SSH
configure_fail2ban() {
    local ans='' enable='' pw='' _f2b_os=''
    # 发行版没有 fail2ban 源时清单里已锁定：即使仍输入 14 也不能进入子菜单选择。
    if declare -F fail2ban_distro_unavailable >/dev/null 2>&1 && fail2ban_distro_unavailable; then
        _f2b_os=${OS_ID:-}
        [[ -n $_f2b_os ]] || _f2b_os=$(fail2ban_os_id 2>/dev/null || printf '')
        log_warn "fail2ban 已锁定：本机发行版（${_f2b_os:-未知}）的基础仓库与 EPOL 均不提供该包，不能选择"
        log_info '可选 SSH 防护：firewalld ipset 方案，或 sshd 的 MaxAuthTries / 公钥登录'
        return 0
    fi
    enable=${FAIL2BAN_ENABLE:-no}
    [[ -n $(opt fail2ban_enable) ]] && enable=$(opt fail2ban_enable)
    menu_sub 'fail2ban（SSH / Nginx 防护）'
    if list_contains "${MENU_COMPS[*]-}" fail2ban; then
        menu_note "当前已选：服务启用=${enable}"
    fi
    menu_note "托管 jail：$(fail2ban_jail_file)；ignoreip=${FAIL2BAN_IGNOREIP:-127.0.0.1/8 ::1}"
    if declare -F fail2ban_ssh_login_summary >/dev/null 2>&1; then
        menu_note "SSH 登录方式：$(fail2ban_ssh_login_summary)"
    fi
    menu_item 1 '安装 / 更新托管 jail，保持服务不启用（推荐）' normal 'FAIL2BAN_ENABLE=no：只写配置，不启动服务'
    menu_item 2 '安装并启用 fail2ban' normal '会先确认 SSH 登录方式；误封可能同时锁死密码登录'
    menu_item 3 '不安装（从清单移除）' normal
    menu_item 4 '返回组件清单' normal
    ans=$(menu_pick '请选择 1 / 2 / 3 / 4' 1 '1 2 3 4')
    case $ans in
        1)
            OPT[fail2ban_enable]=no
            menu_add fail2ban
            MENU_LAST_KEY=fail2ban
            log_info 'fail2ban 已加入清单：写入托管 jail，不启用服务' ;;
        2)
            pw='unknown'
            declare -F _fail2ban_ssh_password_state >/dev/null 2>&1 && \
                pw=$(_fail2ban_ssh_password_state)
            if [[ $pw != no && $pw != unknown && ${FORCE:-0} -ne 1 ]]; then
                menu_note '检测到 SSH 密码登录仍可能可用：fail2ban 误封会同时锁死密码登录。'
                ans=$(ask '  确认已有可用的密钥登录会话，仍要启用 fail2ban？输入 yes 继续' 'no')
                if [[ ${ans,,} != yes ]]; then
                    log_warn '未确认安全登录方式：改为只写托管 jail，不启用服务'
                    OPT[fail2ban_enable]=no
                    menu_add fail2ban
                    MENU_LAST_KEY=fail2ban
                    return 0
                fi
                FAIL2BAN_SSH_CONFIRM=yes
            fi
            OPT[fail2ban_enable]=yes
            menu_add fail2ban
            MENU_LAST_KEY=fail2ban
            log_info 'fail2ban 已加入清单：安装后启用服务（已确认 SSH 登录方式）' ;;
        3)
            menu_remove fail2ban
            unset 'OPT[fail2ban_enable]'
            MENU_LAST_KEY=fail2ban
            log_info 'fail2ban 已从清单移除' ;;
    esac
    return 0
}

# Memcached：发行版包 + 托管 drop-in；只允许回环监听
configure_memcached() {
    local ans=''
    menu_sub 'Memcached（本地缓存）'
    if memcached_present 2>/dev/null; then
        if memcached_managed 2>/dev/null; then
            menu_note "当前：$(memcached_installed_version 2>/dev/null || printf '已安装')（脚本托管 drop-in）"
        else
            menu_note "当前：$(memcached_installed_version 2>/dev/null || printf '已安装')（本机已有，安装时保留配置不接管）"
        fi
    fi
    menu_note "监听 ${MEMCACHED_BIND_ADDRESS:-127.0.0.1}:${MEMCACHED_PORT:-11211}，内存 ${MEMCACHED_MEMORY_MB:-64} MB，最大连接 ${MEMCACHED_MAX_CONNECTIONS:-1024}；禁用 UDP"
    menu_item 1 '安装 / 更新托管配置' normal '写 systemd drop-in；已有用户安装只确保服务运行'
    menu_item 2 '不安装（从清单移除）' normal
    menu_item 3 '返回组件清单' normal
    ans=$(menu_pick '请选择 1 / 2 / 3' 1 '1 2 3')
    case $ans in
        1)
            menu_add memcached
            MENU_LAST_KEY=memcached
            log_info "Memcached 已加入清单：监听 ${MEMCACHED_BIND_ADDRESS:-127.0.0.1}:${MEMCACHED_PORT:-11211}" ;;
        2)
            menu_remove memcached
            MENU_LAST_KEY=memcached
            log_info 'Memcached 已从清单移除' ;;
    esac
    return 0
}

# PostgreSQL：发行版包 + ALTER SYSTEM 回环监听；不改发行版配置、不接管既有安装
configure_postgresql() {
    local ans='' ver=''
    menu_sub 'PostgreSQL（本地数据库）'
    if postgresql_present 2>/dev/null; then
        if postgresql_managed 2>/dev/null; then
            menu_note "当前：$(postgresql_installed_version 2>/dev/null || printf '已安装')（脚本托管）"
        else
            menu_note "当前：$(postgresql_installed_version 2>/dev/null || printf '已安装')（本机已有，安装时只确保服务运行）"
        fi
    fi
    menu_note "监听 ${POSTGRESQL_BIND_ADDRESS:-127.0.0.1}:${POSTGRESQL_PORT:-5432}；不改 postgresql.conf / pg_hba.conf；跨大版本只用 dump/restore"
    menu_note "auto = 发行版默认；18 / 17 / 16 = 版本化包，发行版仓库没有时启用 PGDG（公钥按指纹校验）"
    menu_item 1 '安装 / 更新托管配置' normal "可选版本：${POSTGRESQL_VERSION_CHOICES:-auto 19 18 17 16}；ALTER SYSTEM 写 auto.conf"
    menu_item 2 '不安装（从清单移除）' normal
    menu_item 3 '返回组件清单' normal
    ans=$(menu_pick '请选择 1 / 2 / 3' 1 '1 2 3')
    case $ans in
        1)
            ver=$(wizard_pick_version '  PostgreSQL 版本' "$(opt postgresql_version "${POSTGRESQL_VERSION:-auto}")" \
                "${POSTGRESQL_VERSION_CHOICES:-auto 19 18 17 16}" 'PostgreSQL')
            OPT[postgresql_version]=$ver
            menu_add postgresql
            MENU_LAST_KEY=postgresql
            log_info "PostgreSQL 已加入清单：${ver}，监听 ${POSTGRESQL_BIND_ADDRESS:-127.0.0.1}:${POSTGRESQL_PORT:-5432}" ;;
        2)
            menu_remove postgresql
            unset 'OPT[postgresql_version]'
            MENU_LAST_KEY=postgresql
            log_info 'PostgreSQL 已从清单移除' ;;
    esac
    return 0
}

# Redis：发行版仓库安装，版本自动；不改写 /etc/redis/redis.conf
configure_redis() {
    menu_sub 'Redis（缓存 / 消息队列）'
    local ans='' ver=''
    if redis_source_mode 2>/dev/null; then
        menu_note "当前：源码版 Redis $(redis_source_version)（独立服务 $(redis_source_service)）"
    elif redis_present 2>/dev/null; then
        menu_note "当前：本机已有 Redis $(redis_version_installed)（选 auto 时只沿用，不改发行版配置）"
    fi
    menu_note 'auto = 发行版仓库（推荐，随系统安全更新）；8 / 7 = 源码编译该大版本最新补丁'
    menu_note "源码版需要独占 ${REDIS_BIND_ADDRESS:-127.0.0.1}:${REDIS_PORT:-6379}；如发行版 Redis 在跑会拒绝并提示先停用"
    menu_item 1 '安装 / 修改版本' normal "可选：${REDIS_VERSION_CHOICES:-auto 8 7}；8 → ${REDIS_PATCH_8:-?}，7 → ${REDIS_PATCH_7:-?}"
    menu_item 2 '不安装（从清单移除）' normal
    menu_item 3 '返回组件清单' normal
    ans=$(menu_pick '请选择 1 / 2 / 3' 1 '1 2 3')
    case $ans in
        1)
            ver=$(wizard_pick_version '  Redis 版本' "$(opt redis_version "${REDIS_VERSION_DEFAULT:-auto}")" \
                "${REDIS_VERSION_CHOICES:-auto 8 7}" 'Redis')
            OPT[redis_version]=$ver
            menu_add redis
            MENU_LAST_KEY=redis
            if [[ $ver == auto ]]; then
                log_info 'Redis 已加入清单：发行版仓库（auto）'
            else
                log_info "Redis 已加入清单：源码编译 ${ver}（实际 $(redis_resolve_version "$ver")，需 ${REDIS_PORT:-6379} 端口空闲）"
            fi ;;
        2)
            menu_remove redis
            unset 'OPT[redis_version]'
            MENU_LAST_KEY=redis
            log_info 'Redis 已从清单移除' ;;
    esac
    return 0
}

menu_ask_domain() {
    local try=0 d
    while :; do
        d=$(ask '站点域名（例 example.com；输入 s 跳过站点与 HTTPS，q 取消向导）' "$(opt domain "$DEFAULT_DOMAIN")" '必填')
        case ${d,,} in
            s|skip|跳过)
                ws_clear_site_opts
                log_warn '已跳过创建站点与 HTTPS，本次只安装所选组件；之后可用 vhost / https 动作单独补上'
                return 1 ;;
        esac
        if [[ -n $d ]]; then
            OPT[domain]=$d
            wizard_ask_www_redirect "$d"
            return 0
        fi
        (( try++ ))
        if (( ASSUME_YES )) || (( try >= 3 )); then
            menu_abort '创建站点 / HTTPS 必须提供域名：请重新选择并填写，或用 --domain example.com 以命令行方式运行'
        fi
        log_warn '域名不能为空（必填）；输入 s 跳过站点 / HTTPS，或输入 q 取消向导'
    done
}

configure_site() {
    menu_sub '站点 / 虚拟主机'
    menu_item 1 '创建 PHP 站点' normal '独立 PHP-FPM pool + fastcgi；未装 PHP 时自动补齐'
    menu_item 2 '创建纯静态站点' normal '不生成 PHP-FPM pool'
    menu_item 3 '不创建站点' normal '同时取消 HTTPS（证书必须挂在站点上）'
    menu_item 4 '返回组件清单' normal
    local ans root d site_root def=3 rw rw_def allow_outside=${OG_ALLOW_OUTSIDE_WEBROOT:-0}
    if flag need_vhost; then flag no_php && def=2 || def=1; fi
    ans=$(menu_pick '请选择 1 / 2 / 3 / 4' "$def" '1 2 3 4')
    case $ans in
        1|2)
            OPT[need_vhost]=1
            if [[ $ans == 1 ]]; then
                unset 'OPT[no_php]'
                OPT[php_pool]=yes
                rw_def=$(vhost_rewrite_normalize "$(opt rewrite "$(vhost_rewrite_default)")") \
                    || rw_def=$(vhost_rewrite_default)
                menu_note '可选伪静态：1 WordPress / 2 ThinkPHP / 3 Laravel / 4 自定义（自写规则）/ 5 不启用'
                rw=$(menu_pick '  伪静态规则' "$rw_def" '1 2 3 4 5 wordpress thinkphp laravel other none wp tp self')
                case $rw in
                    1|wp)            rw=wordpress ;;
                    2|tp)            rw=thinkphp ;;
                    3)               rw=laravel ;;
                    4|other|self)    rw=other ;;
                    5|none)          rw=none ;;
                esac
                OPT[rewrite]=$rw
                log_info "伪静态规则：$rw"
                if [[ $rw == other ]]; then
                    # 选「自定义」时，生成的文件路径要当场告诉用户——
                    # 否则他装完不知道去哪改，只会以为是配置没生效。
                    _other_path=$(vhost_rewrite_snippet_path "$(vhost_file_domain "$(opt domain '')")" other 2>/dev/null || printf '')
                    menu_note "将生成规则模板：${_other_path}"
                    menu_note '模板内有 8 类常用示例（跳转/重写/屏蔽/反代/缓存等），去掉行首 # 即可生效'
                    menu_note '装完编辑该文件，再执行 nginx -t && systemctl reload nginx'
                fi
            else
                OPT[no_php]=1
                unset 'OPT[php_pool]' 'OPT[rewrite]'
            fi
            menu_ask_domain || return 0
            d=$(opt domain)
            menu_note "站点根目录默认：${WEB_ROOT_BASE}/$d"
            root=$(ask '  站点根目录（直接回车用默认）' "$(opt web_root "${WEB_ROOT_BASE}/$d")")
            if [[ -n $root && $root == "${WEB_ROOT_BASE}/$d" ]]; then
                # 采用派生默认值时不写死：之后改域名，根目录会跟着变
                unset 'OPT[web_root]'
            elif [[ -n $root ]]; then
                if [[ $root != "${WEB_ROOT_BASE%/}"/* ]] && (( allow_outside == 0 )); then
                    # 确认通过必须写回全局 OG_ALLOW_OUTSIDE_WEBROOT：后续
                    # plan_compute → validate_install_relation 用的是全局值，
                    # 只改局部变量会让用户确认过的目录在确认后又被拒绝。
                    confirm "站点根目录不在 ${WEB_ROOT_BASE} 下（$root），仍要使用？" \
                        && { allow_outside=1; OG_ALLOW_OUTSIDE_WEBROOT=1; } || root=''
                fi
                if [[ -n $root ]] && cfg_validate path "$root" \
                   && { ! declare -F ws_guard_site_root >/dev/null 2>&1 \
                        || ws_guard_site_root "$root" "${WEB_ROOT_BASE:-}" "$allow_outside"; }; then
                    OPT[web_root]=$root
                else
                    unset 'OPT[web_root]'
                fi
            else
                unset 'OPT[web_root]'
            fi
            site_root=$(opt web_root "${WEB_ROOT_BASE}/$d")
            MENU_LAST_KEY=site
            if [[ $ans == 1 ]]; then
                menu_item 1 "PHP 站点  $d" active \
                    "独立 pool=yes  伪静态=$(opt rewrite "$(vhost_rewrite_default)")  根目录=$site_root"
            else
                menu_item 2 "纯静态站点  $d" active "不生成 pool  根目录=$site_root"
            fi ;;
        3)
            ws_clear_site_opts
            MENU_LAST_KEY=site
            log_info '本次不创建站点；已同时取消 HTTPS' ;;
    esac
    return 0
}

configure_https() {
    menu_sub 'HTTPS 证书与自动续期'
    menu_item 1 '不启用证书（取消 HTTPS）' normal '站点保持 HTTP'
    menu_item 2 '启用 HTTPS + 自动续期' normal 'acme.sh 签发并部署、每日自动续期、失败告警'
    menu_item 3 '返回组件清单' normal
    local ans mode email dns wild www hsts dns_try=0 def=1
    flag https && def=2
    ans=$(menu_pick '请选择 1 / 2 / 3' "$def" '1 2 3')
    if [[ $ans == 1 ]]; then
        ws_clear_https_opts
        MENU_LAST_KEY=https
        log_info '本次不启用 HTTPS'
        return 0
    fi
    [[ $ans == 3 ]] && return 0

    OPT[https]=1
    if ! flag need_vhost; then
        OPT[need_vhost]=1
        unset 'OPT[no_php]'
        OPT[php_pool]=yes
        log_warn '启用 HTTPS 隐含创建站点：已自动补齐「创建站点」'
    fi
    # 域名确认失败（s 跳过）时不能遗留「只为证书补的组件」，依赖统一在
    # menu_reconcile_dependencies 里重算。
    [[ -z $(opt domain) ]] && { menu_ask_domain || return 0; }

    email=$(ask 'ACME 账户邮箱（CA 到期通知用，输入 - 留空）' "$(opt email "$ACME_EMAIL")")
    if [[ $email == '-' || -z $email ]]; then unset 'OPT[email]'; else OPT[email]=$email; fi

    mode=$(menu_pick '验证方式：1 webroot / 2 standalone / 3 dns' "$(opt issue_mode "$ACME_ISSUE_MODE")" 'webroot standalone dns 1 2 3')
    case $mode in 1) mode=webroot ;; 2) mode=standalone ;; 3) mode=dns ;; esac
    OPT[issue_mode]=$mode

    if [[ $mode == dns ]]; then
        while :; do
            dns=$(ask 'acme.sh DNS 插件名（必填，如 dns_ali / dns_dp / dns_cf）' "$(opt dns_plugin "$ACME_DNS_PLUGIN")")
            [[ -n $dns ]] && break
            (( dns_try++ ))
            if (( ASSUME_YES )) || (( dns_try >= 3 )); then
                menu_abort 'DNS-01 必须提供插件名（dns_ali / dns_dp / dns_cf 等），或改用 webroot 模式'
            fi
            log_warn 'DNS 插件名不能为空，请重新输入'
        done
        OPT[dns_plugin]=$dns
        menu_note 'DNS-01 需事先 export 对应 API 凭据（例如阿里云 Ali_Key / Ali_Secret）'
        wild=$(menu_pick '申请泛域名 *.domain？' no 'yes y 1 no n 2')
        case $wild in yes|y|1) OPT[wildcard]=1 ;; *) unset 'OPT[wildcard]' ;; esac
    else
        unset 'OPT[dns_plugin]' 'OPT[wildcard]'
    fi

    www=$(menu_pick '同时签发 www.domain？' yes 'yes y 1 no n 2')
    case $www in no|n|2) OPT[no_www]=1 ;; *) unset 'OPT[no_www]' ;; esac

    hsts=$(menu_pick '启用 HSTS？（确认全站 HTTPS 稳定后再开，不易回退）' no 'yes y 1 no n 2')
    case $hsts in yes|y|1) OPT[hsts]=1 ;; *) unset 'OPT[hsts]' ;; esac
    MENU_LAST_KEY=https
    menu_item 2 "HTTPS  $(opt domain)" active \
        "验证=$mode  ${OPT[dns_plugin]:+DNS插件=${OPT[dns_plugin]}  }邮箱=$(opt email '未填')"
    return 0
}

menu_undo_last() {
    if ! menu_restore_snapshot; then
        log_warn '还没有可撤销的修改'
        return 0
    fi
    log_info "已撤销最近一次修改：${MENU_SNAP_LABEL:-修改}（恢复到修改前的状态）"
}

menu_clear_all() {
    MENU_COMPS=()
    MENU_AUTO=()
    MENU_LAST_KEY=''
    ws_clear_site_opts
    OPT[db]=none
    unset 'OPT[db_version]' 'OPT[nginx_version]' 'OPT[php_version]' \
          'OPT[php_cache]' 'OPT[php_ext]' 'OPT[db_pw_mode]' 'OPT[db_root_password]' \
          'OPT[node_version]' 'OPT[jdk_version]' 'OPT[maven_version]' 'OPT[redis_version]'
    log_info '已清空全部组件 / 站点 / 证书选择；阶段 1 的路径与网络配置保留'
}

# 非交互 -y：跳过清单循环，直接采用 versions.conf 的默认组合。
# 不这么做的话 catalog 的默认动作是「d 完成」，会生成一个空清单。
menu_load_default_components() {
    local IFS=', ' c
    for c in $DEFAULT_COMPONENTS; do
        [[ -z $c ]] && continue
        case $c in
            nginx|php)        menu_add "$c" ;;
            mariadb|mysql)    OPT[db]=$c; menu_add "$c" ;;
            *)
                # 注册表里的其它组件（例如将来把 Node.js 放进 DEFAULT_COMPONENTS）
                if declare -F component_exists >/dev/null 2>&1 && component_exists "$c"; then
                    menu_add "$c"
                fi ;;
        esac
    done
}

menu_apply_defaults() {
    menu_load_default_components
    log_info "采用默认组件组合 $DEFAULT_COMPONENTS"
}

# 阶段 2 的「推荐预设」：把组件恢复成 versions.conf 的默认组合。
# 站点 / 证书 / 手动设定的 root 密码保留 —— 用户改的是「装什么」，不是「站怎么建」。
menu_apply_preset() {
    local olddb newdb
    olddb=$(opt db none)
    MENU_COMPS=(); MENU_AUTO=(); MENU_LAST_KEY=''
    OPT[db]=none
    menu_load_default_components
    newdb=$(opt db none)
    # 数据库类型变了就清掉旧版本号，否则 mysql 8.4 会被当成 MariaDB 的版本去校验
    [[ $olddb != "$newdb" ]] && unset 'OPT[db_version]'
    log_info "已套用推荐预设：${DEFAULT_COMPONENTS:-（空）}（站点 / 证书 / 密码策略保持不变）"
}

# 主菜单动作完成后的去向：安装成功是终态，直接退出；其它动作（升级 / 卸载 /
# 备份 / 恢复 / 状态等）仍回到主菜单。失败也回菜单，方便修复后重试。
menu_should_exit_after_action() {
    local action=${1:-} rc=${2:-1}
    [[ $rc == 0 && ( $action == menu || $action == install ) ]]
}

# 阶段 2 的默认动作：什么都没选时回车应得到「推荐预设」，否则才是「完成」。
# 单独成函数便于离线测试锁定这条交互契约。
catalog_default_action() {
    if ((${#MENU_COMPS[@]} == 0)) && ! flag need_vhost && ! flag https; then
        printf 'f'
    else
        printf 'd'
    fi
}

component_catalog() {
    local ans def
    if (( ASSUME_YES )); then
        menu_apply_defaults
        menu_reconcile_dependencies
        wizard_sync_components
        return 0
    fi
    while :; do
        draw_component_catalog
        # 什么都没选时，回车/直接结束会得到一个空清单；此时默认套用推荐预设，
        # 已经是「至少选了 Nginx + 数据库」时按回车才表示完成。
        def=$(catalog_default_action)
        ans=$(ask '输入序号配置；f 推荐预设；x 解锁数据库；u 撤销；c 清空；d 完成；q 取消' "$def")
        case ${ans,,} in
            d|done|'') break ;;
            1) menu_snapshot 'Nginx';            configure_nginx ;;
            2) menu_snapshot 'PHP-FPM';          configure_php ;;
            3) menu_snapshot 'Composer';         configure_composer ;;
            4) menu_snapshot 'MariaDB';          configure_db mariadb ;;
            5) menu_snapshot 'MySQL';            configure_db mysql ;;
            6) menu_snapshot 'PostgreSQL';       configure_postgresql ;;
            x|unlock) menu_snapshot '数据库选择'; configure_clear_db ;;
            7) menu_snapshot 'Redis';            configure_redis ;;
            8) menu_snapshot 'Memcached';        configure_memcached ;;
            9) menu_snapshot 'Node.js';          configure_runtime_one node ;;
            10) menu_snapshot 'JDK';             configure_runtime_one jdk ;;
            11) menu_snapshot 'Maven';           configure_runtime_one maven ;;
            12) menu_snapshot '站点 / 虚拟主机'; configure_site ;;
            13) menu_snapshot 'HTTPS 证书';      configure_https ;;
            14)
                if declare -F fail2ban_distro_unavailable >/dev/null 2>&1 && fail2ban_distro_unavailable; then
                    log_warn 'fail2ban 已锁定：本机发行版的基础仓库与 EPOL 均不提供该包，不可选择'
                else
                    menu_snapshot 'fail2ban'; configure_fail2ban
                fi ;;
            f|preset|默认|推荐)
                menu_snapshot '套用推荐预设'; menu_apply_preset ;;
            u|undo)
                menu_undo_last ;;
            c|clear)
                menu_snapshot '清空全部选择'; menu_clear_all ;;
            *) log_warn "无法识别 '$ans'：可选 1-14 / x / f / u / c / d / q" ;;
        esac
    done
    menu_reconcile_dependencies
    wizard_sync_components
    return 0
}

# ---------------------------------------------------------------------------
# 向导入口（阶段 0 已在主入口完成；阶段 3 在 do_install 中完成）
# ---------------------------------------------------------------------------
# 快速部署：跳过阶段 1 的 21 项路径确认，直接采用 versions.conf 的默认值，
# 只问「网络环境 / 域名 / 是否 HTTPS」三个问题，然后进入阶段 3 复核。
quick_deploy() {
    menu_sub '快速部署（默认路径，跳过阶段 1 逐项确认）'
    menu_note "组件：${DEFAULT_COMPONENTS:-（未配置）}；路径取自 config/versions.conf。"
    menu_note '需要改路径 / 版本 / 扩展时，先取消再选「自定义安装」；阶段 3 输入 e 也能返回阶段 2。'

    choose_network_profile
    menu_apply_defaults

    local d try=0
    while :; do
        d=$(ask '站点域名（可留空：只装组件不建站）' "$DEFAULT_DOMAIN")
        case ${d,,} in
            ''|s|skip|跳过) d=''; break ;;
        esac
        if [[ $d =~ ^[A-Za-z0-9*]([A-Za-z0-9.*-]*[A-Za-z0-9])?$ ]] \
           && [[ $d != *..* && $d != */* && ${#d} -le 253 ]]; then
            break
        fi
        (( try++ ))
        (( try >= 3 )) && menu_abort '域名格式不正确：请输入 example.com 这类域名（或留空跳过建站）'
        log_warn "域名格式不正确：$d（留空跳过建站）"
    done

    if [[ -n $d ]]; then
        OPT[domain]=$d
        OPT[need_vhost]=1
        unset 'OPT[no_php]'
        OPT[php_pool]=yes
        menu_note "将创建 PHP 站点：$d  根目录 ${WEB_ROOT_BASE}/$d"
        wizard_ask_www_redirect "$d"
        local https_ans mail
        https_ans=$(menu_pick '同时启用 HTTPS（acme.sh 自动签发 / 续期）？' no 'yes y 1 no n 2')
        case $https_ans in
            yes|y|1)
                OPT[https]=1
                OPT[issue_mode]=${ACME_ISSUE_MODE:-webroot}
                mail=$(ask 'ACME 邮箱（可留空）' "$ACME_EMAIL")
                if [[ -n $mail ]]; then OPT[email]=$mail; else unset 'OPT[email]'; fi ;;
        esac
    else
        log_info '未填写域名：本次只安装组件，不创建站点 / 证书（之后可用 vhost / https 动作补上）'
    fi

    menu_reconcile_dependencies
    wizard_sync_components
    menu_sub '快速部署配置摘要'
    cfg_summary
}

# 顶层动作菜单：在阶段 0 体检之前运行。
# 卸载 / 升级是独立的执行路径，不能被安装向导体检里的「端口 / 磁盘 / 组件现状」
# 检查挡住；选安装时保持 ACTION=menu，后面的体检与部署向导原样执行。
menu_choose_action() {
    local choice
    while :; do
        printf '\n===== OneGhost 主菜单 =====\n' >&2
        menu_item 1 '安装 / 修改组件' normal '进入部署向导（阶段 0 体检 → 快速部署 / 自定义安装 → 清单复核）'
        menu_item 2 '卸载组件' normal '进入二级菜单：可卸全部组件，也可只卸已安装的单个组件；数据默认保留'
        menu_item 3 '升级已安装组件' normal '只升级已安装且由本脚本托管的组件（默认同分支补丁；也可跨分支升级）'
        menu_item 4 '数据库跨大版本升级' normal '显式选择目标分支：先全库备份，再停服、切换仓库、升级并校验（不可逆）'
        # 降级紧跟升级：数据字典不可逆，用户升完发现需要回退时这里是唯一入口，
        # 藏在命令行里容易被忽略。编号必须顺延——菜单是给人按序号输入的，
        # 出现 1 2 3 4 6 5 这种顺序会让人以为漏了一项或按错（上一版就是这样）。
        menu_item 5 '数据库跨大版本降级' normal '显式选择更低分支：备份 → 停服 → 卸包 → 移走数据目录（保留）→ 装旧版 → 导入'
        menu_item 6 '更新 OneGhost 方案' normal '先只读检查代码更新；确认后更新并重建托管系统配置（不装组件）'
        menu_item 7 '帮助' normal '查看主菜单动作说明与完整帮助入口（不执行任何变更）'
        menu_item 0 '退出' normal '不执行任何动作，直接退出'
        menu_note '输入 7 / h / ? 查看帮助；安装成功后退出；其它动作完成后回到此菜单；输入 0 或 q 可退出。'
        choice=$(menu_pick '请选择要执行的动作' 1 '0 1 2 3 4 5 6 7 h help ?')
        case $choice in
            0)
                log_info '已退出 OneGhost'
                exit 0 ;;
            7|h|help|\?)
                usage_short
                menu_note '帮助已显示；输入 1-6 继续，输入 0 或 q 退出。'
                continue ;;
            2)
                ACTION=uninstall
                # 不预置 all：进入卸载向导，先清点已安装内容，再由二级菜单选择
                # 「全部组件」或单个组件；数据默认保留。
                unset 'OPT[components]'
                log_info '已选择卸载组件：先清点已安装内容，再在二级菜单选择全部或单个组件；数据默认保留' ;;
            3)
                ACTION=upgrade
                log_info '已选择升级已安装组件：先打印升级计划，确认后才执行' ;;
            4)
                ACTION=db-upgrade
                log_info '已选择数据库跨大版本升级：先选择目标分支并打印计划，输入 yes 才会执行' ;;
            5)
                ACTION=db-downgrade
                log_info '已选择数据库跨大版本降级：先选择目标分支并打印计划，输入 yes 才会执行' ;;
            6)
                ACTION=self-update
                OPT[self_update_apply]=1
                log_info '已选择更新 OneGhost 方案：先打印检查结果，确认后才更新' ;;
            *)
                ACTION=menu ;;
        esac
        return 0
    done
}

interactive_menu() {
    require_root_for_install
    OG_MENU_MODE=1
    MENU_COMPS=()
    MENU_AUTO=()
    MENU_LAST_KEY=''
    MENU_SNAP_VALID=0
    printf '\n===== OneGhost 交互式安装向导 =====\n' >&2
    menu_note '流程：阶段 0 环境体检（已完成）→ 阶段 3 清单复核；确认之前零变更。'
    menu_note '任意提示处输入 q 或按 Ctrl-C 均可取消。'
    menu_note '卸载全部组件 / 升级已安装组件可在启动时的主菜单里选择。'
    menu_item 1 '快速部署（推荐）' normal "默认 ${DEFAULT_COMPONENTS:-（未配置）}；只问网络 / 域名，直接生成清单"
    menu_item 2 '自定义安装' normal '逐项确认 21 项路径，再按需挑选组件（含 Node.js / JDK / Maven / Redis）'
    local mode
    mode=$(menu_pick '请选择部署方式' 1 '1 2')
    if [[ $mode == 1 ]]; then
        quick_deploy
    else
        choose_global_config          # 阶段 1
        component_catalog             # 阶段 2
    fi
    if [[ -z $(opt components) ]] && ! flag need_vhost; then
        log_warn '没有选择任何组件：本次只做站点 / 证书配置（需本机已装对应服务）'
    fi
    ACTION=install                # 阶段 3 由 do_install → show_plan → 确认完成
}
