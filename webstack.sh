#!/usr/bin/env bash
# ===========================================================================
# webstack —— 类 oneinstack 的 LNMP 环境部署脚本（可单装 / 可组合 / 可重复执行）
# ---------------------------------------------------------------------------
# 快速开始：
#   sudo bash webstack.sh                          # 交互式向导（推荐第一次用）
#   sudo bash webstack.sh install --all --domain example.com --email a@b.com --https
#   sudo bash webstack.sh install --with nginx,php,mariadb \
#          --nginx-version 1.30.6 --php-version 8.4 --db-version 11.8 \
#          --php-cache opcache,apcu,redis --php-ext curl,gd,zip,intl
#   sudo bash webstack.sh vhost --domain example.com --php-version 8.4
#   sudo bash webstack.sh https --domain example.com --email a@b.com
#   sudo bash webstack.sh renew --domain example.com ; sudo bash webstack.sh status
# ---------------------------------------------------------------------------
# 安全约定（重复执行时）：
#   * 已安装且版本匹配的组件跳过安装；用户配置一律不覆盖，只备份 + 留 .dist 参考；
#   * nginx -t / php-fpm -t 校验通过才 reload，失败按阶段回滚本次写入；
#   * 已存在的数据库绝不重置 root 密码、绝不改写原有 my.cnf。
# 目标机自检（无需 root）：bash -n webstack.sh && for f in lib/*.sh tools/*.sh; do bash -n "$f"; done
# ===========================================================================

# ---------------------------------------------------------------------------
# 解释器守卫：这一段必须保持 POSIX sh 语法，且位于所有 bash 特性之前。
# 本脚本用到 [[ ]]、数组、进程替换 < <(...)、local 等 bash 特性；若用
# `sh webstack.sh` 调用会绕过 shebang，交给 /bin/sh（多数发行版是 dash）解析，
# 报出 "syntax error near unexpected token `<'" 这类与真实原因无关的错误。
# 被 sh 调用时自动用 bash 重新执行同一脚本与同一参数；切换失败才明确报错。
# ---------------------------------------------------------------------------
if [ -z "${BASH_VERSION:-}" ]; then
    if [ -r "$0" ] && command -v bash >/dev/null 2>&1 \
       && [ "${WEBSTACK_REEXEC:-}" != "$0" ]; then
        # 哨兵记录"已尝试切换的目标"，避免 bash 异常时无限 exec；
        # 用 $0 而非固定值，保证同一次会话里其它脚本仍可正常自动切换。
        export WEBSTACK_REEXEC="$0"
        exec bash "$0" "$@"
    fi
    printf '%s\n' \
        '[FAIL] 本脚本只能用 bash 运行：bash ./webstack.sh（不要用 sh）' \
        '[FAIL] 原因：脚本依赖 [[ ]]、数组、进程替换等 bash 特性，/bin/sh 不支持。' \
        '[FAIL] 自动切换失败，请确认 bash 已安装：command -v bash' >&2
    exit 1
fi

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<'EOF'
webstack —— Web 运行环境部署（Nginx + PHP-FPM + MySQL/MariaDB + 站点 + HTTPS）

用法: sudo bash webstack.sh [全局选项] <动作> [动作选项]
注意: 必须用 bash 执行，不要用 sh；误用 sh 时脚本会自动切换到 bash。
注意: 安装/修改类动作必须 root；普通用户运行时脚本立即中止并给出可直接复制的 sudo 命令
      （status / check / mirror --mirror-check / --list-versions 等只读动作无需 root）。

动作:
  (无参数|menu)   7 步交互向导：逐项选择 → 生成清单 → 确认 → 安装
  install         安装组件（默认动作），可单装或组合安装
  vhost           仅创建/更新站点与虚拟主机（不安装软件）
  https           仅给已有站点启用 HTTPS、申请并部署证书、装自动续期
  renew           手动续期证书（不传 --domain 则续期全部）
  status          查看组件版本、服务状态、站点与证书到期日（只读）
  backup          仅备份现有配置，不做任何变更
  check           仅做系统前提 / 权限 / 依赖检测
  mirror          镜像加速：状态 / 候选探测 / 切换档位 / 恢复系统源
  --list-versions 打印可选版本清单与支持周期提示（无需 root）
  --latest        尝试联网探测上游最新版本（尽力而为，不修改配置）

全局选项:
  --config FILE       指定自定义版本/通知配置副本（默认 config/versions.conf）
  --force             允许覆盖「非脚本托管」的用户配置（覆盖前仍备份，慎用）
  --dry-run           只打印将要执行的动作，不落盘
  -y, --yes           跳过所有交互确认
  --debug             输出 DEBUG 级日志并挂 ERR trap
  -h, --help          显示本帮助

网络环境 / 镜像加速（交互式向导在「第 1 步」直接询问国内 / 国际，与后续各步的组件选择完全分开）:
  --mirror PROFILE    off(默认) | cn | auto；设置后持久化，后续命令自动沿用
                       cn = 启用国内镜像候选；auto = 上游延迟 >1.5s 时自动启用
  --no-mirror         关闭镜像加速（等同 --mirror off，互动流程里的「国际」）
  说明：不带参数进入向导时第一步就问「1 国内 / 2 国际」；命令行模式用上面两个开关，
        已显式指定时向导不再重复询问。非交互 -y 且从未设置过档位时默认 off。
  --mirror-provider NAME   系统源镜像站：auto(阿里云) | aliyun | tuna | ustc |
                       huawei | tencent | custom（第三方仓库按可达性自动择优）
  --mirror-os-repos yes|no  是否替换系统软件源（默认 yes，只动白名单官方域名）
  --mirror-check      mirror 动作：只探测各候选可达性，不改任何配置
  --mirror-restore    mirror 动作：从 *.webstack-orig 恢复所有被改写的源文件
  安全约定：镜像只是加速候选，探活/下载失败自动回落官方上游；系统源改完立刻
            刷新索引，失败自动还原。用户自定义源、私有源一律不动。

交互式向导（不带参数运行，共 7 步；确认之前零变更）:
  第 1 步  网络环境    国内 / 国际（决定全部下载与仓库来源）
  第 2 步  Nginx       安装或不安装、版本
  第 3 步  PHP-FPM     安装或不安装、版本 / 缓存组件 / 常用扩展
  第 4 步  数据库      MariaDB / MySQL / 不安装；选定一种后另一种立即变灰且不可再选，
                      输入 c 解锁重选（两者共用 3306 端口与数据目录）
  第 5 步  站点        PHP 站点 / 纯静态站点 / 不创建；域名、根目录
  第 6 步  HTTPS 证书  不启用 / 启用；验证方式、DNS 插件、www、HSTS
  第 7 步  安装清单    统一汇总全部选择，确认后才开始安装；输入 N 则零变更取消
  依赖自动补齐：站点 / HTTPS 需要 Nginx、PHP 站点需要 PHP-FPM，清单里会标注「自动补齐」。

安装选项:
  --with, --components LIST   组件组合：nginx,php,mariadb,mysql（也可写 php8.4）
                              例：nginx,php,mariadb / nginx / php,mysql
  --nginx-version VER         Nginx 版本，默认取 versions.conf
  --php-version VER           PHP 版本，如 8.4 / 8.5 / 8.3
  --db TYPE                   mariadb | mysql | none
  --db-version VER            数据库分支版本，如 11.8 / 8.4
  --php-cache LIST            缓存组件：opcache,apcu,redis,memcached
  --php-ext LIST              常用扩展：curl,mbstring,gd,zip,bcmath,intl,xml,imagick...
  --all                       一键安装默认全套；给出 --domain 时顺带创建站点

站点选项:
  --domain NAME       域名（vhost / https 必填）
  --root PATH         站点根目录，默认 ${WEB_ROOT_BASE}/${domain}
  --no-php            创建纯静态站点，不生成 PHP-FPM pool / fastcgi 配置
  --php-pool yes|no   是否为站点创建独立 PHP-FPM pool（默认 yes）

HTTPS 选项:
  --email ADDR        ACME 账户邮箱（强烈建议填写）
  --issue-mode MODE   webroot(默认) | standalone | dns
  --dns-plugin NAME   dns 模式必填，例如 dns_ali / dns_dp / dns_cf
  --wildcard          申请泛域名 *.domain（必须配合 --issue-mode dns）
  --no-www            不额外签发 www.domain
  --hsts              启用 HSTS（确认全站 HTTPS 稳定后再开，不易回退）
  --force-renew       忽略到期判断，强制续签
  --https             在 install 流程末尾顺带启用 HTTPS

选项逻辑关系（冲突会在动系统之前报错，依赖会在向导里自动补齐并在清单里标注）:
  互斥  mariadb 与 mysql 只能二选一（共用 3306 端口与数据目录；向导里选一个，另一个灰显）
  互斥  --no-php 与 --php-pool yes 不能同时给
  依赖  --db TYPE 必须与 --with 里的数据库一致；--all 会覆盖 --with
  依赖  建站 / HTTPS 需要 Nginx 与 --domain；向导会自动补齐 Nginx，命令行请自行加 --with nginx
  依赖  --https 隐含建站；--wildcard 必须配 --issue-mode dns + --dns-plugin
  依赖  --dns-plugin 只在 --issue-mode dns 下有效；DNS-01 需事先 export API 凭据
  提示  --php-cache / --php-ext 只在装 PHP 时生效；向导里选 PHP 站点会自动补齐 PHP-FPM，
        命令行未装 PHP 的站点按纯静态创建

示例:
  # 只装 Nginx（源码编译），不碰 PHP 和数据库
  sudo bash webstack.sh install --with nginx --nginx-version 1.30.6

  # 已有 Nginx，只补 PHP 8.5 + 缓存/扩展
  sudo bash webstack.sh install --with php --php-version 8.5 \
      --php-cache opcache,redis --php-ext gd,zip,intl,imagick

  # 单独给已有站点开 HTTPS，并配置每日自动续期 + 失败提醒
  sudo bash webstack.sh https --domain example.com --email admin@example.com

  # 泛域名证书（DNS-01，需事先 export 对应 DNS API 凭据）
  sudo bash webstack.sh https --domain example.com --issue-mode dns \
      --dns-plugin dns_ali --wildcard --email admin@example.com

  # 国内服务器：一键安装并全程走镜像（系统源 + Nginx/PHP/DB 仓库 + acme.sh）
  sudo bash webstack.sh --mirror cn install --all --domain example.com --email a@b.com

  # 只加速下载与第三方仓库，保持系统软件源原样
  sudo bash webstack.sh --mirror cn --mirror-os-repos no install --with nginx,php

  # 探测镜像可达性（只读） / 恢复被替换过的系统源
  sudo bash webstack.sh mirror --mirror-check
  sudo bash webstack.sh mirror --mirror-restore
EOF
}

# ---------------------------------------------------------------------------
# 参数解析
# ---------------------------------------------------------------------------
declare -A OPT=()
declare -a WS_ARGV=("$@")   # 保留原始参数：权限不足时拼出可直接复制的 sudo 命令
ACTION=""
CONFIG_FILE="$WS_CONFIG_DIR/versions.conf"
WANT_HELP=0
WANT_LIST=0
WANT_LATEST=0

opt()  { printf '%s' "${OPT[$1]-${2-}}"; }
flag() { [[ -n ${OPT[$1]-} ]]; }

while (($#)); do
    case $1 in
        -h|--help)        WANT_HELP=1; shift ;;
        --list-versions)  WANT_LIST=1; shift ;;
        --latest)         WANT_LATEST=1; shift ;;
        --config)         CONFIG_FILE=${2:-}; shift 2 ;;
        --force)          FORCE=1; shift ;;
        --dry-run)        DRY_RUN=1; shift ;;
        -y|--yes)         ASSUME_YES=1; shift ;;
        --debug)          LOG_LEVEL=DEBUG; shift ;;
        --mirror)         OPT[mirror]=${2:-}; shift 2 ;;
        --no-mirror)      OPT[mirror]=off; shift ;;
        --mirror-provider)  OPT[mirror_provider]=${2:-}; shift 2 ;;
        --mirror-os-repos)  OPT[mirror_os_repos]=${2:-yes}; shift 2 ;;
        --mirror-check)     OPT[mirror_check]=1; shift ;;
        --mirror-restore)   OPT[mirror_restore]=1; shift ;;
        install|vhost|https|renew|status|backup|check|mirror|menu)
                          ACTION=$1; shift ;;
        --with|--components) OPT[components]=${2:-}; shift 2 ;;
        --nginx-version)  OPT[nginx_version]=${2:-}; shift 2 ;;
        --php-version)    OPT[php_version]=${2:-}; shift 2 ;;
        --db)             OPT[db]=${2:-}; shift 2 ;;
        --db-version)     OPT[db_version]=${2:-}; shift 2 ;;
        --php-cache)      OPT[php_cache]=${2:-}; shift 2 ;;
        --php-ext)        OPT[php_ext]=${2:-}; shift 2 ;;
        --domain)         OPT[domain]=${2:-}; shift 2 ;;
        --root)           OPT[web_root]=${2:-}; shift 2 ;;
        --php-pool)       OPT[php_pool]=${2:-yes}; shift 2 ;;
        --email)          OPT[email]=${2:-}; shift 2 ;;
        --issue-mode)     OPT[issue_mode]=${2:-}; shift 2 ;;
        --dns-plugin)     OPT[dns_plugin]=${2:-}; shift 2 ;;
        --no-www)         OPT[no_www]=1; shift ;;
        --wildcard)       OPT[wildcard]=1; shift ;;
        --hsts)           OPT[hsts]=1; shift ;;
        --force-renew)    OPT[force_renew]=1; shift ;;
        --https)          OPT[https]=1; shift ;;
        --no-php)         OPT[no_php]=1; shift ;;
        --all)            OPT[all]=1; shift ;;
        --*)              printf '未知选项：%s\n' "$1" >&2; usage; exit 2 ;;
        *)                printf '未知参数：%s\n' "$1" >&2; usage; exit 2 ;;
    esac
done

(( WANT_HELP )) && { usage; exit 0; }

# --list-versions / --latest 不需要 root，在初始化日志目录之前完成
if (( WANT_LIST || WANT_LATEST )); then
    [[ -f $CONFIG_FILE ]] || { printf '配置文件不存在：%s\n' "$CONFIG_FILE" >&2; exit 1; }
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
fi

list_versions() {
    printf '版本清单（配置：%s，基线核对日 2026-11-10）\n' "$CONFIG_FILE"
    printf '%-10s %-10s %s\n' '组件' '默认' '可选版本'
    printf '%-10s %-10s %s\n' 'Nginx'   "${NGINX_VERSION_DEFAULT:-}"   "${NGINX_VERSION_CHOICES:-}"
    printf '%-10s %-10s %s\n' 'PHP'     "${PHP_VERSION_DEFAULT:-}"     "${PHP_VERSION_CHOICES:-}"
    printf '%-10s %-10s %s\n' 'MariaDB' "${MARIADB_VERSION_DEFAULT:-}"  "${MARIADB_VERSION_CHOICES:-}"
    printf '%-10s %-10s %s\n' 'MySQL'   "${MYSQL_VERSION_DEFAULT:-}"   "${MYSQL_VERSION_CHOICES:-}"
    printf '%-10s %-10s %s\n' 'DB类型'  "${DB_DEFAULT:-}"              "${DB_CHOICES:-}"
    printf '%-10s %-10s %s\n' 'PHP缓存' "${PHP_CACHE_DEFAULT:-}"       "${PHP_CACHE_CHOICES:-}"
    printf '%-10s %-10s %s\n' 'PHP扩展' '-'                            "${PHP_EXT_CHOICES:-}"
    cat <<'EOF'

风险提示（2026-11）：
  * PHP 8.5 / 8.4 为 Active 支持；8.3、8.2 仅安全修复；8.2 于 2026-12-31 EOL；8.1 已 EOL。
  * MariaDB 10.6 已于 2026-07 EOL；LTS 可选 12.3 / 11.8 / 11.4 / 10.11。
  * MySQL 8.0 已停止标准支持；生产建议 8.4 LTS。
  * Nginx 1.31.x 是 mainline（开发分支），生产建议 1.30.x stable。
EOF
    exit 0
}

probe_latest() {
    printf '尝试联网探测上游最新版本（只提示，不修改任何配置）...\n'
    if ! command -v curl >/dev/null 2>&1; then
        printf '  未找到 curl，跳过。\n'; exit 0
    fi
    local page v
    page=$(curl -fsSL --max-time 12 https://nginx.org/ 2>/dev/null || printf '')
    v=$(printf '%s' "$page" | grep -oE 'nginx-1\.[0-9]+\.[0-9]+ stable' | head -n1 | grep -oE '1\.[0-9]+\.[0-9]+')
    [[ -n $v ]] && printf '  Nginx stable（上游首页）：%s\n' "$v" || printf '  Nginx 上游不可达或页面结构变化，请手工核对 nginx.org。\n'
    page=$(curl -fsSL --max-time 12 https://www.php.net/supported-versions.php 2>/dev/null || printf '')
    if [[ -n $page ]]; then
        printf '  PHP 受支持分支：%s\n' \
            "$(printf '%s' "$page" | grep -oE '>8\.[0-9]<' | tr -d '<>' | sort -u | tr '\n' ' ')"
    else
        printf '  PHP 上游不可达，请手工核对 php.net/supported-versions.php。\n'
    fi
    printf '确认要升级时，修改 versions.conf 后重新执行 install（旧配置会先备份）。\n'
    exit 0
}

(( WANT_LIST ))   && list_versions
(( WANT_LATEST )) && probe_latest

# ---------------------------------------------------------------------------
# 权限前置检查：必须早于 ws_init
# ---------------------------------------------------------------------------
# 先推断动作，使权限判断不依赖后续初始化（--help / --list-versions 已在上面退出）。
if [[ -z $ACTION ]]; then
    # 带了参数但没写动作 → 直接按 install 处理；完全无参数 → 交互向导
    if flag mirror_check || flag mirror_restore; then ACTION=mirror
    elif flag components || flag all || flag domain; then ACTION=install
    else ACTION=menu; fi
fi

# 普通用户直接中止：不创建日志/备份目录、不打印启动横幅，也不输出
# 「排查日志 / 修复后可重复执行」这类在根本没开始安装时会误导排查方向的收尾话术。
require_root_or_exit() {
    (( EUID == 0 )) && return 0
    case $ACTION in
        status|check) return 0 ;;
        mirror)
            # mirror --mirror-check 是纯只读探测，允许普通用户执行
            if flag mirror_check && ! flag mirror_restore && [[ -z $(opt mirror) ]]; then
                return 0
            fi ;;
    esac
    local cmd="sudo bash ${SCRIPT_DIR}/webstack.sh"
    if (( ${#WS_ARGV[@]} )); then cmd="$cmd ${WS_ARGV[*]}"; fi
    printf '%s\n' \
        "[FAIL] 权限不足：当前是普通用户（uid=$EUID），动作 $ACTION 需要 root，脚本已中止，未对系统做任何变更。" \
        "       请改用 root 运行：$cmd" \
        '       只读动作无需 root：bash webstack.sh status | check | --list-versions' >&2
    exit 1
}
require_root_or_exit

# ---------------------------------------------------------------------------
# 初始化
# ---------------------------------------------------------------------------
ws_init "$CONFIG_FILE"

# 镜像 CLI 覆盖（ws_init 已加载 config/mirrors.conf 与 lib/mirror.sh）
if [[ -n $(opt mirror) ]]; then
    WS_MIRROR_CLI=$(opt mirror)
    MIRROR_PROFILE=$WS_MIRROR_CLI      # 让执行计划在 mirror_init 之前也显示正确档位
else
    # 未显式传 --mirror 时沿用上次持久化的档位（计划/状态显示与 mirror_init 一致）
    saved_mirror_profile=$(state_get mirror-profile)
    [[ -n $saved_mirror_profile ]] && MIRROR_PROFILE=$saved_mirror_profile
fi
[[ -n $(opt mirror_provider) ]] && MIRROR_PROVIDER=$(opt mirror_provider)
[[ -n $(opt mirror_os_repos) ]] && MIRROR_OS_REPOS=$(opt mirror_os_repos)

# 加载功能模块（顶层仅定义函数，无副作用）
for m in notify nginx php db vhost https; do
    [[ -f "$WS_LIB_DIR/$m.sh" ]] || die "缺少模块：$WS_LIB_DIR/$m.sh"
    # shellcheck disable=SC1091
    . "$WS_LIB_DIR/$m.sh" || die "加载模块失败：$m.sh"
done

# ---------------------------------------------------------------------------
# 交互式向导
# ---------------------------------------------------------------------------
ask() {
    local prompt=$1 default=${2:-} ans
    if (( ASSUME_YES )); then printf '%s' "$default"; return 0; fi
    read -r -p "$prompt [${default:-留空}] " ans || true
    printf '%s' "${ans:-$default}"
}

# 二次保险：正常流程已在 ws_init 之前由 require_root_or_exit 拦下非 root；
# 保留此处，防止将来新增调用路径绕过前置检查。
require_root_for_install() { require_root_or_exit; }

# ---------------------------------------------------------------------------
# 分步向导绘制助手
# 所有菜单绘制文字一律写 stderr：ask / menu_pick 的返回值会被 $(...) 捕获，
# 若菜单文字混进 stdout 会直接污染变量（例如把 "1) Nginx" 当成版本号）。
# 灰显只在交互终端使用 ANSI 亮黑；非 tty 降级成「[灰显·不可选]」纯文本，
# 避免日志文件里出现转义符。
# ---------------------------------------------------------------------------
MENU_TOTAL=7
WS_MENU_MODE=0
declare -a MENU_COMPS=() MENU_AUTO=()

menu_tty() { [[ -t 2 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; }

menu_head() {
    printf '\n===== 第 %s 步 / 共 %s 步：%s =====\n' "$1" "$MENU_TOTAL" "$2" >&2
}
menu_note() { printf '  %s\n' "$*" >&2; }

# menu_item <key> <label> <state: normal|active|locked> [说明]
menu_item() {
    local key=$1 label=$2 state=${3:-normal} note=${4:-}
    local line prefix='   '
    line=$(printf '%s) %s' "$key" "$label")
    [[ -n $note ]] && line="${line}  —— ${note}"
    case $state in
        active)
            prefix=' > '
            if menu_tty; then printf '%s\033[1;32m%s   [已选]\033[0m\n' "$prefix" "$line" >&2
            else printf '%s%s   [已选]\n' "$prefix" "$line" >&2; fi ;;
        locked)
            if menu_tty; then printf '%s\033[90m%s   [不可选]\033[0m\n' "$prefix" "$line" >&2
            else printf '%s%s   [灰显·不可选]\n' "$prefix" "$line" >&2; fi ;;
        *) printf '%s%s\n' "$prefix" "$line" >&2 ;;
    esac
}

# 清单里同样把「被互斥掉的数据库」画成灰色
menu_dim() {
    if menu_tty; then printf '  \033[90m%s\033[0m\n' "$*" >&2
    else printf '  %s   [灰显·不可选]\n' "$*" >&2; fi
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
        (( try >= 3 )) && die "输入无效：只能选 $valid"
        log_warn "无效输入 '$ans'，请选择：$valid"
    done
}

# menu_add <组件> [自动补齐原因]：登记组件并去重，带原因时记入清单标注
menu_add() {
    local c=$1 reason=${2:-}
    list_contains "${MENU_COMPS[*]-}" "$c" && return 0
    MENU_COMPS+=("$c")
    if [[ -n $reason ]]; then
        MENU_AUTO+=("$c（$reason）")
        log_warn "已自动补齐组件 $c：$reason"
    fi
}

menu_require_nginx() {
    local reason=$1
    if ! list_contains "${MENU_COMPS[*]-}" nginx \
       && ! command -v nginx >/dev/null 2>&1 \
       && [[ ! -x ${NGINX_BIN:-/usr/sbin/nginx} ]]; then
        menu_add nginx "$reason"
    fi
}

# ---------------------------------------------------------------------------
# 第 1 步：网络环境。镜像档位是全部下载/仓库的前提，独立于组件清单。
# 命令行已显式指定档位时不重复提问，避免覆盖用户意图。
# ---------------------------------------------------------------------------
choose_network_profile() {
    if [[ -n ${WS_MIRROR_CLI:-} ]]; then
        menu_head 1 '网络环境'
        menu_note "命令行已指定镜像档位 $WS_MIRROR_CLI，跳过选择"
        return 0
    fi
    local saved def ans
    saved=$(state_get mirror-profile)
    def=1
    case ${saved,,} in
        off|none|no|0|disable*) def=2 ;;
    esac
    # 非交互 -y 且从未设置过档位：保持「默认完全关闭」的既有约定，不擅自改系统源
    if (( ASSUME_YES )) && [[ -z $saved ]]; then def=2; fi

    menu_head 1 '网络环境'
    menu_item 1 '国内服务器' normal '启用国内镜像加速（下载 / 第三方仓库 / 系统源自动择优，失败回落官方）'
    menu_item 2 '国际 / 海外' normal '直连官方上游，不修改任何软件源'
    menu_note '这一步决定所有下载与仓库来源；命令行等价参数：--mirror cn / --no-mirror'
    ans=$(ask '请选择 1 或 2' "$def")
    case ${ans,,} in
        1|cn|china|国内)                    ans=1 ;;
        2|intl|int|global|off|no|国际|海外)  ans=2 ;;
        *) log_warn "无法识别 '$ans'，按默认值 $def 处理"; ans=$def ;;
    esac
    if [[ $ans == 1 ]]; then
        OPT[mirror]=cn; WS_MIRROR_CLI=cn; MIRROR_PROFILE=cn
        menu_item 1 '国内服务器' active '镜像档位将在安装时持久化'
        log_info '网络环境：国内（镜像加速已启用）'
    else
        OPT[mirror]=off; WS_MIRROR_CLI=off; MIRROR_PROFILE=off
        menu_item 2 '国际 / 海外' active '直连官方上游，不改系统源'
        log_info '网络环境：国际 / 海外（直连官方上游）'
    fi
}

# ---------------------------------------------------------------------------
# 第 2 步：Nginx
# ---------------------------------------------------------------------------
choose_nginx_step() {
    local ans ver
    menu_head 2 'Nginx（Web 服务）'
    menu_item 1 '安装 / 升级 Nginx' normal "源码编译到 $NGINX_PREFIX；可选版本 $NGINX_VERSION_CHOICES"
    menu_item 2 '不安装 Nginx' normal '沿用本机已有实例；若后面要建站 / 开证书会自动补齐'
    ans=$(menu_pick '请选择 1 或 2' 1 '1 2')
    if [[ $ans == 1 ]]; then
        menu_note "可选 Nginx 版本：$NGINX_VERSION_CHOICES"
        ver=$(ask '  Nginx 版本' "$NGINX_VERSION_DEFAULT")
        OPT[nginx_version]=$ver
        menu_add nginx
        menu_item 1 "Nginx $ver" active '将源码编译安装'
    else
        menu_note '本次不安装 Nginx'
    fi
}

# ---------------------------------------------------------------------------
# 第 3 步：PHP-FPM
# ---------------------------------------------------------------------------
choose_php_step() {
    local ans ver cache ext
    menu_head 3 'PHP-FPM'
    menu_item 1 '安装 PHP-FPM' normal "可选版本 $PHP_VERSION_CHOICES；可挑缓存组件与扩展"
    menu_item 2 '不安装 PHP' normal '纯静态站点无需 PHP；若选了 PHP 站点会自动补齐'
    ans=$(menu_pick '请选择 1 或 2' 1 '1 2')
    if [[ $ans == 1 ]]; then
        menu_note "可选 PHP 版本：$PHP_VERSION_CHOICES"
        ver=$(ask '  PHP 版本' "$PHP_VERSION_DEFAULT")
        menu_note "可选缓存组件：$PHP_CACHE_CHOICES"
        cache=$(ask '  缓存组件（逗号分隔，留空=不装）' "$PHP_CACHE_DEFAULT")
        menu_note "可选常用扩展：$PHP_EXT_CHOICES"
        ext=$(ask '  常用扩展（逗号分隔，留空=不装）' "$PHP_EXT_DEFAULT")
        OPT[php_version]=$ver
        OPT[php_cache]=$cache
        OPT[php_ext]=$ext
        menu_add php
        menu_item 1 "PHP $ver" active "缓存=${cache:-无}  扩展=${ext:-无}"
    else
        menu_note '本次不安装 PHP'
    fi
}

# ---------------------------------------------------------------------------
# 第 4 步：数据库二选一
# 选定一种后，另一种立刻变灰（locked），此时输入它的序号会被明确拒绝；
# 输入 c 清除选择并解锁，n（或直接回车）进入下一步。这样「变灰」不只是
# 显示效果，而是真的选不中。
# ---------------------------------------------------------------------------
menu_db_draw() {
    local choice=$1 ver=$2 s1=normal s2=normal s3=normal n1 n2
    n1="可选版本 $MARIADB_VERSION_CHOICES"
    n2="可选版本 $MYSQL_VERSION_CHOICES"
    case $choice in
        mariadb) s1=active; s2=locked; n2="已锁定：本次已选 MariaDB $ver，输入 c 解锁" ;;
        mysql)   s2=active; s1=locked; n1="已锁定：本次已选 MySQL $ver，输入 c 解锁" ;;
        none)    s3=active ;;
    esac
    menu_item 1 'MariaDB LTS' "$s1" "$n1"
    menu_item 2 'MySQL LTS'   "$s2" "$n2"
    menu_item 3 '不安装数据库' "$s3" '只装 Web 服务'
    menu_item c '清除选择 / 解锁' normal '把两种数据库恢复为都可选'
    menu_item n '下一步' normal '继续配置站点'
}

choose_database_step() {
    local choice='' ver='' ans try=0
    menu_head 4 '数据库（MySQL / MariaDB 二选一）'
    menu_note '两者共用 3306 端口与数据目录：选定一种后，另一种立即变灰且不可再选。'
    if (( ASSUME_YES )); then
        choice=mariadb
        ver=$MARIADB_VERSION_DEFAULT
        menu_db_draw "$choice" "$ver"
        menu_note "非交互模式：采用默认 MariaDB $ver"
    else
        while :; do
            menu_db_draw "$choice" "$ver"
            ans=$(ask '选 1/2/3 设置数据库；c 解锁重选；n 或回车进入下一步' 'n')
            ans=${ans,,}
            case $ans in
                n|next|'') break ;;
                c|clear|reset|解锁)
                    choice=''; ver=''
                    log_info '已清除数据库选择，MariaDB / MySQL 重新变为可选'
                    ;;
                1|mariadb)
                    if [[ $choice == mysql ]]; then
                        log_warn 'MySQL 已选中，MariaDB 当前灰显不可选；请先输入 c 解锁再改选'
                        continue
                    fi
                    choice=mariadb
                    menu_note "可选 MariaDB LTS：$MARIADB_VERSION_CHOICES"
                    ver=$(ask '  MariaDB 版本' "$MARIADB_VERSION_DEFAULT")
                    log_info "已选 MariaDB $ver，MySQL LTS 已锁定（灰显）"
                    ;;
                2|mysql)
                    if [[ $choice == mariadb ]]; then
                        log_warn 'MariaDB 已选中，MySQL 当前灰显不可选；请先输入 c 解锁再改选'
                        continue
                    fi
                    choice=mysql
                    menu_note "可选 MySQL LTS：$MYSQL_VERSION_CHOICES"
                    ver=$(ask '  MySQL 版本' "$MYSQL_VERSION_DEFAULT")
                    log_info "已选 MySQL $ver，MariaDB LTS 已锁定（灰显）"
                    ;;
                3|none|no|不装)
                    choice=none; ver=''
                    log_info '本次不安装数据库'
                    ;;
                *)
                    (( try++ ))
                    (( try >= 3 )) && die '数据库选择无效：可输入 1 / 2 / 3 / c / n'
                    log_warn "无法识别 '$ans'，可输入 1 / 2 / 3 / c / n"
                    ;;
            esac
        done
    fi

    # 一步都没选就直接回车时，沿用 versions.conf 的默认组合，避免生成空清单
    if [[ -z $choice ]]; then
        choice=mariadb
        ver=$MARIADB_VERSION_DEFAULT
        menu_note "未做选择，采用默认：MariaDB $ver"
    fi
    case $choice in
        mariadb|mysql)
            OPT[db]=$choice; OPT[db_version]=$ver; menu_add "$choice" ;;
        none)
            OPT[db]=none; unset 'OPT[db_version]' ;;
    esac
}

# ---------------------------------------------------------------------------
# 第 5 步：站点 / 虚拟主机
# 域名是站点与 HTTPS 的前置条件：原地重问，输入 q 则整组跳过。
# 注意 flag() 是「非空即真」，取消时必须 unset；写成 0 仍会被判定为启用。
# ---------------------------------------------------------------------------
menu_ask_domain() {
    local try=0 d
    while :; do
        d=$(ask '站点域名（例 example.com；输入 q 跳过站点/HTTPS）' "$(opt domain "$DEFAULT_DOMAIN")")
        if [[ $d == q || $d == Q ]]; then
            OPT[domain]=''
            unset 'OPT[https]' 'OPT[need_vhost]' 'OPT[no_php]' 'OPT[php_pool]' \
                  'OPT[web_root]' 'OPT[email]' 'OPT[issue_mode]' 'OPT[dns_plugin]' \
                  'OPT[wildcard]' 'OPT[no_www]' 'OPT[hsts]'
            log_warn '已跳过创建站点与 HTTPS，本次只安装所选组件；之后可用 vhost / https 动作单独补上'
            return 1
        fi
        [[ -n $d ]] && { OPT[domain]=$d; return 0; }
        (( try++ ))
        if (( ASSUME_YES )) || (( try >= 3 )); then
            die '创建站点/HTTPS 必须提供域名：请在向导里填写，或用 --domain example.com 重新运行'
        fi
        log_warn '域名不能为空，请重新输入（或输入 q 跳过站点/HTTPS）'
    done
}

choose_site_step() {
    local ans root d site_root
    menu_head 5 '站点 / 虚拟主机'
    menu_item 1 '创建 PHP 站点' normal '独立 PHP-FPM pool + fastcgi；未装 PHP 时自动补齐'
    menu_item 2 '创建纯静态站点' normal '不生成 PHP-FPM pool，适合纯 HTML / 反向代理'
    menu_item 3 '不创建站点' normal '只装组件，之后可用 vhost 动作单独创建'
    ans=$(menu_pick '请选择 1 / 2 / 3' 3 '1 2 3')
    case $ans in
        1|2)
            OPT[need_vhost]=1
            if [[ $ans == 1 ]]; then
                unset 'OPT[no_php]'
                OPT[php_pool]=yes
            else
                OPT[no_php]=1
                unset 'OPT[php_pool]'
            fi
            menu_ask_domain || return 0
            d=$(opt domain)
            menu_note "站点根目录默认：${WEB_ROOT_BASE}/$d"
            root=$(ask '  站点根目录（直接回车用默认）' "$(opt web_root "$DEFAULT_WEB_ROOT")")
            if [[ -n $root ]]; then OPT[web_root]=$root; else unset 'OPT[web_root]'; fi
            site_root=$(opt web_root "${WEB_ROOT_BASE}/$d")
            if [[ $ans == 1 ]]; then
                menu_item 1 "PHP 站点  $d" active "独立 pool=yes  根目录=$site_root"
                if ! list_contains "${MENU_COMPS[*]-}" php && ! php_fpm_present "$(opt php_version "$PHP_VERSION_DEFAULT")"; then
                    menu_add php '第 5 步选择了 PHP 站点，需要 PHP-FPM'
                fi
            else
                menu_item 2 "纯静态站点  $d" active "不生成 pool  根目录=$site_root"
            fi
            menu_require_nginx '第 5 步选择了创建站点，需要 Nginx'
            ;;
        3)
            unset 'OPT[need_vhost]' 'OPT[domain]' 'OPT[no_php]' 'OPT[php_pool]' 'OPT[web_root]'
            menu_note '本次不创建站点'
            ;;
    esac
}

# ---------------------------------------------------------------------------
# 第 6 步：HTTPS 证书（隐含建站）
# ---------------------------------------------------------------------------
choose_https_step() {
    local ans mode email dns wild www hsts dns_try=0
    menu_head 6 'HTTPS 证书与自动续期'
    menu_item 1 '不启用证书' normal '站点保持 HTTP；之后可用 https 动作单独开启'
    menu_item 2 '启用 HTTPS + 自动续期' normal 'acme.sh 签发并部署、每日自动续期、失败告警'
    ans=$(menu_pick '请选择 1 或 2' 1 '1 2')
    if [[ $ans != 2 ]]; then
        unset 'OPT[https]' 'OPT[email]' 'OPT[issue_mode]' 'OPT[dns_plugin]' \
              'OPT[wildcard]' 'OPT[no_www]' 'OPT[hsts]'
        menu_note '本次不启用 HTTPS'
        return 0
    fi
    OPT[https]=1
    # 隐含建站：第 5 步没选站点时自动补上，并在这里收齐域名
    if ! flag need_vhost; then
        OPT[need_vhost]=1
        unset 'OPT[no_php]'
        OPT[php_pool]=yes
        log_warn '启用 HTTPS 隐含创建站点：已自动补齐「创建站点」'
    fi
    # 依赖组件在域名确认之后才补齐：用户在域名处输入 q 跳过时，
    # 不会把「只为 HTTPS 补的 PHP / Nginx」遗留在安装清单里。
    [[ -z $(opt domain) ]] && { menu_ask_domain || return 0; }
    if [[ $(opt php_pool yes) == yes ]] && ! flag no_php \
       && ! list_contains "${MENU_COMPS[*]-}" php \
       && ! php_fpm_present "$(opt php_version "$PHP_VERSION_DEFAULT")"; then
        menu_add php 'PHP 站点 / HTTPS 需要 PHP-FPM'
    fi
    menu_require_nginx '启用 HTTPS 需要 Nginx'

    email=$(ask 'ACME 账户邮箱（CA 到期通知用，可留空）' "$(opt email "$ACME_EMAIL")")
    if [[ -n $email ]]; then OPT[email]=$email; else unset 'OPT[email]'; fi

    mode=$(menu_pick '验证方式：1 webroot / 2 standalone / 3 dns' "$(opt issue_mode "$ACME_ISSUE_MODE")" 'webroot standalone dns 1 2 3')
    case $mode in 1) mode=webroot ;; 2) mode=standalone ;; 3) mode=dns ;; esac
    OPT[issue_mode]=$mode

    if [[ $mode == dns ]]; then
        while :; do
            dns=$(ask 'acme.sh DNS 插件名（必填，如 dns_ali / dns_dp / dns_cf）' "$(opt dns_plugin "$ACME_DNS_PLUGIN")")
            [[ -n $dns ]] && break
            (( dns_try++ ))
            if (( ASSUME_YES )) || (( dns_try >= 3 )); then
                die 'DNS-01 必须提供插件名（dns_ali / dns_dp / dns_cf 等），或改用 webroot 模式'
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

    menu_item 2 "HTTPS  $(opt domain)" active \
        "验证=$mode  ${OPT[dns_plugin]:+DNS插件=$OPT[dns_plugin]  }邮箱=$(opt email '未填')"
}

interactive_menu() {
    require_root_for_install
    WS_MENU_MODE=1
    MENU_COMPS=()
    MENU_AUTO=()
    printf '\n===== webstack 交互式安装向导 =====\n' >&2
    menu_note '逐项选择 → 生成清单 → 确认 → 安装；确认之前不会安装组件或修改系统配置。'
    menu_note '最后一步可输入 N 取消，全过程零变更。'

    choose_network_profile      # 第 1 步：国内 / 国际
    choose_nginx_step           # 第 2 步：Nginx + 版本
    choose_php_step             # 第 3 步：PHP + 缓存 / 扩展
    choose_database_step        # 第 4 步：MySQL / MariaDB 二选一（互斥灰显）
    choose_site_step            # 第 5 步：站点 + 域名
    choose_https_step           # 第 6 步：证书 + 自动续期
    # 第 7 步（统一清单 + 确认）由 do_install → show_plan → confirm 完成

    local c joined=''
    for c in "${MENU_COMPS[@]-}"; do
        [[ -z $c ]] && continue
        [[ -n $joined ]] && joined="$joined,"
        joined="$joined$c"
    done
    OPT[components]=$joined
    [[ -z $joined ]] && log_warn '没有选择任何组件：本次只做站点 / 证书配置（需本机已装对应服务）'
    ACTION=install
}

# ---------------------------------------------------------------------------
# 计划与执行
# ---------------------------------------------------------------------------
validate_choice() {
    # 版本清单按空格分隔；显式固定 IFS，防止调用方的 local IFS=',' 沿动态作用域
    # 传进来，把 "1.30.6 1.28.3 1.31.8" 当成一个词而误报「不在允许清单内」。
    local IFS=$' \t\n'
    local label=$1 value=$2 list=$3
    [[ -z $value ]] && return 0
    list_contains "$list" "$value" || \
        die "$label '$value' 不在允许清单内：$list（可在 versions.conf 里扩展 *_VERSION_CHOICES）"
    return 0
}

# ---------------------------------------------------------------------------
# 选项逻辑关系：互斥、依赖、冗余提示
# 目标：任何「选了 A 就不能选 B」的冲突都在动系统之前报错，而不是装完三个组件
#       才在证书签发阶段被拦下。向导层另有一层即时重问（见 interactive_menu）。
# ---------------------------------------------------------------------------
validate_option_relations() {
    local mode https_intent=0 idle='' k
    mode=$(opt issue_mode "$ACME_ISSUE_MODE")
    case $ACTION in
        https|renew) https_intent=1 ;;
    esac
    flag https && https_intent=1

    # 互斥 / 依赖：证书验证类
    if flag wildcard && [[ $mode != dns ]]; then
        die '--wildcard 只能配合 --issue-mode dns（泛域名证书必须走 DNS-01）'
    fi
    if [[ -n $(opt dns_plugin) && $mode != dns ]]; then
        die "--dns-plugin $(opt dns_plugin) 只在 --issue-mode dns 下有效：请同时加 --issue-mode dns"
    fi
    if [[ $mode == dns && -z $(opt dns_plugin "$ACME_DNS_PLUGIN") && $https_intent -eq 1 ]]; then
        die 'DNS-01 模式必须提供 --dns-plugin（如 dns_ali / dns_dp / dns_cf），并事先 export 对应 API 凭据'
    fi
    # 互斥：纯静态站点 vs 独立 PHP-FPM pool
    if flag no_php && flag php_pool && [[ $(opt php_pool) == yes ]]; then
        die '--no-php（纯静态站点）与 --php-pool yes 冲突：请去掉其中一个'
    fi
    # 冗余 / 覆盖提示（不阻断执行）
    if flag all && [[ -n $(opt components) ]]; then
        log_warn '同时给出 --all 与 --with：--all 会覆盖 --with 的组件清单'
    fi
    if [[ -n $(opt web_root) && -z $(opt domain) ]]; then
        log_warn '指定了 --root 但没有 --domain，该选项本次不会生效'
    fi
    if flag force_renew && [[ $ACTION != renew ]]; then
        log_warn '--force-renew 只在 renew 动作下有效，本次忽略'
    fi
    if (( https_intent == 0 )); then
        for k in hsts no_www force_renew wildcard dns_plugin email issue_mode; do
            flag "$k" && idle="$idle --${k//_/-}"
        done
        [[ -n $idle ]] && log_warn "以下 HTTPS 选项本次不会生效（未启用 HTTPS / 非 renew 动作）：$idle"
    fi
    return 0
}

validate_install_relations() {
    local comps=$1 comp_db='' explicit_db=0 idle=''
    flag db && explicit_db=1

    # 互斥：两种数据库共用端口与数据目录
    if list_contains "$comps" mysql && list_contains "$comps" mariadb; then
        die 'MySQL 与 MariaDB 不能同时安装（共用 3306 端口与数据目录）：--with / 向导里只能保留一个'
    fi

    # 依赖：--db 必须与组件清单一致；未显式给 --db 时按组件自动推断，
    # 否则 `--with mysql` 会沿用默认 mariadb 的版本清单而误判版本非法。
    list_contains "$comps" mysql   && comp_db=mysql
    list_contains "$comps" mariadb && comp_db=mariadb
    if [[ -n $comp_db ]]; then
        if (( explicit_db )) && [[ $(opt db) != "$comp_db" ]]; then
            die "--db $(opt db) 与组件清单里的 $comp_db 不一致：请去掉 --db，或改成 --db $comp_db"
        fi
        OPT[db]=$comp_db
    elif (( explicit_db )) && [[ $(opt db) != none ]]; then
        log_warn "组件清单里没有数据库，--db $(opt db) 本次不会触发安装"
    fi

    # 依赖：站点 / HTTPS
    if flag https && [[ -z $(opt domain) ]]; then
        die '启用 HTTPS 必须提供 --domain（或在交互向导里填写域名）'
    fi
    if [[ -n $(opt domain) ]] && ! list_contains "$comps" nginx \
       && ! command -v nginx >/dev/null 2>&1 \
       && [[ ! -x ${NGINX_BIN:-/usr/sbin/nginx} ]]; then
        log_warn '站点 / HTTPS 依赖 Nginx，但组件清单里没有 nginx 且本机未检测到：建议在 --with 里加上 nginx'
    fi
    if flag https && [[ -z $(opt email "$ACME_EMAIL") ]]; then
        log_warn '未填 ACME 账户邮箱：CA 的重要通知（到期 / 吊销）将收不到，建议加 --email'
    fi

    # 提示：只在装 PHP 时生效的选项
    if ! list_contains "$comps" php; then
        flag php_cache && idle="$idle --php-cache"
        flag php_ext   && idle="$idle --php-ext"
        flag php_pool  && idle="$idle --php-pool"
        [[ -n $idle ]] && log_warn "组件清单里没有 php，以下选项本次不会生效：$idle"
    fi
    return 0
}

show_plan() {
    local comps=$1 dbtype=${2:-} dbver=${3:-} net_label='国际 / 海外' db_label
    local site_label cert_label domain a nginx_label php_label
    case ${MIRROR_PROFILE:-off} in
        cn|china|on|yes|custom) net_label='国内' ;;
        auto)                   net_label='自动判断（安装时按上游延迟决定）' ;;
    esac
    db_label="${dbtype:-$(opt db "$DB_DEFAULT")} ${dbver:-$(opt db_version)}"
    # 组件清单里没有数据库时，不要把默认版本显示成「将要安装」
    if [[ ${dbtype:-$(opt db "$DB_DEFAULT")} == none ]] || \
       { ! list_contains "$comps" mysql && ! list_contains "$comps" mariadb && ! flag all; }; then
        db_label='不安装'
    fi
    nginx_label="$(opt nginx_version "$NGINX_VERSION_DEFAULT")（源码编译 → $NGINX_PREFIX）"
    php_label="$(opt php_version "$PHP_VERSION_DEFAULT")  缓存=$(opt php_cache "$PHP_CACHE_DEFAULT")  扩展=$(opt php_ext "$PHP_EXT_DEFAULT")"
    if ! list_contains "$comps" nginx && ! flag all; then nginx_label='不安装（沿用本机已有实例）'; fi
    if ! list_contains "$comps" php   && ! flag all; then php_label='不安装（站点按纯静态创建）'; fi

    domain=$(opt domain)
    site_label='（不创建）'
    if [[ -n $domain ]]; then
        if flag no_php; then
            site_label="$domain  纯静态站点（不生成 PHP-FPM pool）  根目录=$(opt web_root "${WEB_ROOT_BASE}/$domain")"
        else
            site_label="$domain  PHP 站点（独立 pool=$(opt php_pool yes)）  根目录=$(opt web_root "${WEB_ROOT_BASE}/$domain")"
        fi
    fi

    cert_label='否'
    if flag https; then
        cert_label="是  验证=$(opt issue_mode "$ACME_ISSUE_MODE")  邮箱=$(opt email '未填')"
        [[ -n $(opt dns_plugin) ]] && cert_label="$cert_label  DNS 插件=$(opt dns_plugin)"
        cert_label="$cert_label  www=$(flag no_www && printf '否' || printf '是')  HSTS=$(flag hsts && printf '是' || printf '否')"
        flag wildcard && cert_label="$cert_label  泛域名=是"
    fi

    # 向导模式：清单本身就是第 7 步，确认前明确告知「零变更」
    if [[ ${WS_MENU_MODE:-0} -eq 1 ]]; then
        menu_head 7 '安装清单（确认后才会开始安装）'
        menu_note '以下是本次全部选择；确认之前未安装任何组件、未修改任何系统配置。'
    fi
    # 清单是给人看的提示信息，统一写 stderr（stdout 只留给函数返回值）
    printf '\n========== 安装清单 ==========\n' >&2
    printf '  网络环境  : %s\n' "$net_label（镜像档位 ${MIRROR_PROFILE:-off} / 供应商 ${MIRROR_PROVIDER:-auto} / 改系统源 ${MIRROR_OS_REPOS:-yes}）" >&2
    printf '  安装组件  : %s\n' "${comps:-（无，仅配置/检查）}" >&2
    if [[ ${WS_MENU_MODE:-0} -eq 1 ]]; then
        for a in "${MENU_AUTO[@]-}"; do
            [[ -z $a ]] && continue
            printf '               → 自动补齐 %s\n' "$a" >&2
        done
    fi
    printf '  Nginx     : %s\n' "$nginx_label" >&2
    printf '  PHP       : %s\n' "$php_label" >&2
    printf '  数据库    : %s\n' "$db_label" >&2
    if [[ ${WS_MENU_MODE:-0} -eq 1 ]]; then
        case ${dbtype:-} in
            mariadb) menu_dim '               MySQL LTS  —— 与 MariaDB 互斥，本次未选' ;;
            mysql)   menu_dim '               MariaDB LTS  —— 与 MySQL 互斥，本次未选' ;;
        esac
    fi
    printf '  站点      : %s\n' "$site_label" >&2
    printf '  HTTPS     : %s\n' "$cert_label" >&2
    printf '  高级      : %s\n' "强制覆盖=$([[ $FORCE -eq 1 ]] && printf '是' || printf '否')  dry-run=$([[ $DRY_RUN -eq 1 ]] && printf '是' || printf '否')" >&2
    printf '==============================\n\n' >&2
    return 0
}

do_install() {
    require_root_for_install        # 命令行 install 走这里；menu 已在交互前检查过
    validate_option_relations      # 向导已填完 / 命令行已解析完，此刻校验选项关系
    local comps raw phpver ngver dbtype dbver normalized="" token
    raw=$(opt components)
    flag all && raw="$DEFAULT_COMPONENTS"

    # 支持 --with php8.4 这类把版本写在组件名里的写法
    local IFS=', '
    for token in $raw; do
        token=$(printf '%s' "$token" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
        [[ -z $token ]] && continue
        case $token in
            php[0-9]*)
                OPT[php_version]=${token#php}
                normalized="$normalized php" ;;
            nginx|php|mysql|mariadb|none)
                normalized="$normalized $token" ;;
            *) die "未知组件：$token（可用：nginx php mysql mariadb）" ;;
        esac
    done
    IFS=$' \t\n'                   # 恢复默认，后续 list_contains 按空格分词
    comps=$(normalize_list "$normalized")
    validate_install_relations "$comps"

    ngver=$(opt nginx_version "$NGINX_VERSION_DEFAULT")
    phpver=$(opt php_version "$PHP_VERSION_DEFAULT")
    dbtype=$(opt db "$DB_DEFAULT")
    dbver=$(opt db_version)
    if [[ -z $dbver ]]; then
        [[ $dbtype == mysql ]] && dbver=$MYSQL_VERSION_DEFAULT || dbver=$MARIADB_VERSION_DEFAULT
    fi

    validate_choice 'Nginx 版本'   "$ngver"  "$NGINX_VERSION_CHOICES"
    validate_choice 'PHP 版本'     "$phpver" "$PHP_VERSION_CHOICES"
    validate_choice '数据库类型'   "$dbtype" "$DB_CHOICES"
    if [[ $dbtype == mysql ]]; then
        validate_choice 'MySQL 版本' "$dbver" "$MYSQL_VERSION_CHOICES"
    elif [[ $dbtype == mariadb ]]; then
        validate_choice 'MariaDB 版本' "$dbver" "$MARIADB_VERSION_CHOICES"
    fi
    [[ $phpver == 8.2 || $phpver == 8.1 ]] && \
        log_warn "PHP $phpver 已接近或超过 EOL，生产建议 8.4 / 8.5"

    show_plan "$comps" "$dbtype" "$dbver"
    if [[ ${WS_MENU_MODE:-0} -eq 1 ]]; then
        confirm '以上清单无误，确认开始安装？' || { log_info '已取消，未对系统做任何变更'; exit 0; }
        log_step '清单已确认，开始安装（此后的每一步才会真正写入系统）'
    else
        confirm '确认开始执行？' || { log_info '已取消'; exit 0; }
    fi
    # 仅安装流程允许改写系统软件源；vhost/https/check/status 均保持只读
    WS_APPLY_MIRROR=1
    check_prerequisites

    # 组件彼此独立：前一步失败不会重复安装已完成的组件
    list_contains "$comps" nginx && nginx_install "$ngver"
    list_contains "$comps" php   && php_install "$phpver" \
        "$(opt php_cache "$PHP_CACHE_DEFAULT")" "$(opt php_ext "$PHP_EXT_DEFAULT")"
    if [[ $dbtype != none ]] && \
       { list_contains "$comps" mysql || list_contains "$comps" mariadb || flag all; }; then
        db_install "$dbtype" "$dbver"
    fi

    if [[ -n $(opt domain) ]]; then
        local domain root no_php=0
        domain=$(opt domain)
        root=$(opt web_root "${WEB_ROOT_BASE}/${domain}")
        flag no_php && no_php=1
        if ! list_contains "$comps" php && ! php_fpm_present "$phpver"; then no_php=1; fi
        vhost_add "$domain" "$root" "$phpver" "$no_php" "$(opt php_pool yes)"
    fi

    if flag https; then
        [[ -n $(opt domain) ]] || die '启用 HTTPS 需要 --domain'
        https_enable "$(opt domain)" "$(opt email "$ACME_EMAIL")" \
            "$(opt issue_mode "$ACME_ISSUE_MODE")" "$(opt dns_plugin "$ACME_DNS_PLUGIN")"
    fi

    ws_summary
    [[ $DRY_RUN -eq 1 ]] && log_warn '本次为 dry-run，未做任何实际变更'
    return 0                       # 避免最后一条 [[ ]] 返回 1 让脚本整体退出码变成失败
}

do_status() {
    mirror_init
    printf '\n===== webstack 运行状态 =====\n'
    printf '%-12s %s\n' '系统' "$(. /etc/os-release 2>/dev/null; printf '%s %s' "${ID:-?}" "${VERSION_ID:-?}")"
    if [[ -x $NGINX_BIN ]]; then
        printf '%-12s %s\n' 'Nginx' "$("$NGINX_BIN" -v 2>&1 | head -n1)"
    else
        printf '%-12s %s\n' 'Nginx' '未安装'
    fi
    if command -v php >/dev/null 2>&1; then
        printf '%-12s %s\n' 'PHP CLI' "$(php -v 2>/dev/null | head -n1)"
    else
        printf '%-12s %s\n' 'PHP CLI' '未安装'
    fi
    local u
    for u in nginx mariadb mysql mysqld php-fpm; do
        if command -v systemctl >/dev/null 2>&1 && \
           systemctl list-unit-files 2>/dev/null | grep -q "^${u}\.service"; then
            printf '%-12s %s / %s\n' "$u" \
                "$(systemctl is-active "$u" 2>/dev/null)" "$(systemctl is-enabled "$u" 2>/dev/null)"
        fi
    done
    printf '\n-- 已安装 PHP-FPM --\n'; php_fpm_list 2>/dev/null || printf '  （无）\n'
    printf '\n-- 站点 --\n';           vhost_list 2>/dev/null  || printf '  （无）\n'
    printf '\n-- 证书 --\n';           https_list 2>/dev/null  || printf '  （无）\n'
    mirror_status
    printf '\n日志：%s   备份：%s\n' "${LOG_DIR:-}" "${BACKUP_ROOT:-}"
}

# ---------------------------------------------------------------------------
# dispatch（顶层不要用 local，bash 会直接报语法错误）
# ---------------------------------------------------------------------------
# 非安装动作先校验参数关系；menu 的选项此时还没填完，留到 do_install 再校验
case $ACTION in
    vhost|https|renew) validate_option_relations ;;
esac

case $ACTION in
    status)
        do_status ;;
    mirror)
        # 镜像管理：状态 / 只读探测 / 切换档位 / 恢复源文件
        detect_os
        mirror_init
        if flag mirror_restore; then
            mirror_restore_all
            state_set mirror-profile off
            log_info '镜像档位已重置为 off'
        elif flag mirror_check; then
            mirror_check
        elif [[ -n $(opt mirror) ]]; then
            if mirror_enabled && is_true "${MIRROR_OS_REPOS}"; then
                mirror_setup_os_repos || true
            else
                mirror_restore_all
            fi
            mirror_status
        else
            mirror_status
        fi
        ws_summary ;;
    check)
        check_prerequisites; log_info '前提检查通过' ;;
    backup)
        check_prerequisites
        log_step '仅备份现有配置（不做任何安装/修改）'
        backup_targets=("$NGINX_CONF" "$NGINX_VHOST_DIR" "/etc/mysql" "/etc/my.cnf" "/etc/php")
        for p in "${backup_targets[@]}"; do
            [[ -e $p ]] && backup_path "$p" >/dev/null || true
        done
        log_info "备份清单：$WS_BACKUP_DIR/MANIFEST.txt" ;;
    renew)
        check_prerequisites
        renew_args=(--config "$CONFIG_FILE")
        flag force_renew && renew_args+=(--force)
        [[ -n $(opt domain) ]] && renew_args+=(--domain "$(opt domain)")
        bash "$WS_TOOLS_DIR/renew-all.sh" "${renew_args[@]}" || die '证书续期失败，详见日志' ;;
    vhost)
        check_prerequisites
        [[ -n $(opt domain) ]] || die 'vhost 需要 --domain'
        vhost_phpver=$(opt php_version "$PHP_VERSION_DEFAULT")
        vhost_no_php=0
        flag no_php && vhost_no_php=1
        vhost_add "$(opt domain)" "$(opt web_root "${WEB_ROOT_BASE}/$(opt domain)")" \
            "$vhost_phpver" "$vhost_no_php" "$(opt php_pool yes)"
        ws_summary ;;
    https)
        check_prerequisites
        [[ -n $(opt domain) ]] || die 'https 需要 --domain'
        https_enable "$(opt domain)" "$(opt email "$ACME_EMAIL")" \
            "$(opt issue_mode "$ACME_ISSUE_MODE")" "$(opt dns_plugin "$ACME_DNS_PLUGIN")"
        ws_summary ;;
    menu)
        interactive_menu
        do_install ;;
    install)
        do_install ;;
    *)
        die "未知动作：$ACTION" ;;
esac
