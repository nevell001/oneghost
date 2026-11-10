#!/usr/bin/env bash
# ===========================================================================
# webstack —— 类 oneinstack 的 LNMP 环境部署脚本（可单装 / 可组合 / 可重复执行）
# ---------------------------------------------------------------------------
# 快速开始：
#   sudo bash webstack.sh                          # 交互式菜单（推荐第一次用）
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
  (无参数|menu)   交互式菜单，逐项选择组件与版本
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

网络环境 / 镜像加速（交互式菜单在「第 1 步」直接询问国内 / 国际，无需单独选组件）:
  --mirror PROFILE    off(默认) | cn | auto；设置后持久化，后续命令自动沿用
                       cn = 启用国内镜像候选；auto = 上游延迟 >1.5s 时自动启用
  --no-mirror         关闭镜像加速（等同 --mirror off，互动流程里的「国际」）
  说明：不带参数进入菜单时第一步就问「1 国内 / 2 国际」；命令行模式用上面两个开关，
        已显式指定时菜单不再重复询问。非交互 -y 且从未设置过档位时默认 off。
  --mirror-provider NAME   系统源镜像站：auto(阿里云) | aliyun | tuna | ustc |
                       huawei | tencent | custom（第三方仓库按可达性自动择优）
  --mirror-os-repos yes|no  是否替换系统软件源（默认 yes，只动白名单官方域名）
  --mirror-check      mirror 动作：只探测各候选可达性，不改任何配置
  --mirror-restore    mirror 动作：从 *.webstack-orig 恢复所有被改写的源文件
  安全约定：镜像只是加速候选，探活/下载失败自动回落官方上游；系统源改完立刻
            刷新索引，失败自动还原。用户自定义源、私有源一律不动。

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

选项逻辑关系（冲突会在动系统之前报错，依赖会在菜单里自动补齐）:
  互斥  mariadb 与 mysql 只能二选一（共用 3306 端口与数据目录）
  互斥  --no-php 与 --php-pool yes 不能同时给
  依赖  --db TYPE 必须与 --with 里的数据库一致；--all 会覆盖 --with
  依赖  建站 / HTTPS 需要 Nginx 与 --domain；菜单会自动补 Nginx，命令行请自行加 --with nginx
  依赖  --https 隐含建站；--wildcard 必须配 --issue-mode dns + --dns-plugin
  依赖  --dns-plugin 只在 --issue-mode dns 下有效；DNS-01 需事先 export API 凭据
  提示  --php-cache / --php-ext 只在装 PHP 时生效；未选 PHP 的站点按纯静态创建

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
    # 带了参数但没写动作 → 直接按 install 处理；完全无参数 → 交互菜单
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
# 交互式菜单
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

# 第 1 步：网络环境。镜像档位是全部下载/仓库的前提，不该混在组件清单里当「第 7 项」。
# 命令行已显式指定档位时不重复提问，避免覆盖用户意图。
choose_network_profile() {
    if [[ -n ${WS_MIRROR_CLI:-} ]]; then
        printf '  网络环境：命令行已指定镜像档位 %s，跳过选择\n' "$WS_MIRROR_CLI"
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

    printf '\n===== 第 1 步 / 共 2 步：网络环境 =====\n'
    printf '  1) 国内服务器   —— 启用国内镜像加速（下载 / 第三方仓库 / 系统源自动择优，失败回落官方）\n'
    printf '  2) 国际 / 海外  —— 直连官方上游，不修改任何软件源\n'
    printf '  说明：这一步决定所有下载与仓库来源；命令行等价参数是 --mirror cn / --no-mirror。\n'
    ans=$(ask '请选择 1 或 2' "$def")
    case ${ans,,} in
        1|cn|china|国内)                    ans=1 ;;
        2|intl|int|global|off|no|国际|海外)  ans=2 ;;
        *) log_warn "无法识别 '$ans'，按默认值 $def 处理"; ans=$def ;;
    esac
    if [[ $ans == 1 ]]; then
        OPT[mirror]=cn; WS_MIRROR_CLI=cn; MIRROR_PROFILE=cn
        log_info '网络环境：国内（镜像加速已启用，档位将在安装时持久化）'
    else
        OPT[mirror]=off; WS_MIRROR_CLI=off; MIRROR_PROFILE=off
        log_info '网络环境：国际 / 海外（直连官方上游，不改系统源）'
    fi
}

interactive_menu() {
    require_root_for_install
    choose_network_profile

    printf '\n===== 第 2 步 / 共 2 步：组件选择（可多选，逗号分隔）=====\n'
    printf '  1) Nginx（源码编译，可选版本）\n'
    printf '  2) PHP-FPM（可选版本 / 缓存组件 / 扩展）\n'
    printf '  3) MariaDB（LTS）              ← 与 4 互斥，只能二选一\n'
    printf '  4) MySQL（LTS）                ← 与 3 互斥，只能二选一\n'
    printf '  5) 创建站点 / 虚拟主机        ← 依赖 1；选了会自动补齐 Nginx\n'
    printf '  6) 启用 HTTPS + 自动续期      ← 含 5、依赖 1，必须填域名或输入 q 跳过\n'
    printf '  0) 什么都不做，退出（不能与其它序号混用）\n'
    printf '  提示：未选 2 时站点按纯静态创建；3/4 二选一；6 会自动补齐 1 和 5。\n'

    local raw_sel x try=0 sel_tokens=() comps=()
    local IFS=', '                     # 序号允许逗号或空格分隔
    while :; do
        raw_sel=$(ask '请输入序号（例：1,2,3,5）' '1,2,3')
        sel_tokens=()
        for x in $raw_sel; do
            x=$(printf '%s' "$x" | tr -d '[:space:]')
            [[ -n $x ]] && sel_tokens+=("$x")
        done
        if list_contains "${sel_tokens[*]-}" 0; then
            log_info '已取消'; exit 0
        fi
        # 互斥：两种数据库共用 3306 端口与数据目录，原地重问而不是直接退出
        if list_contains "${sel_tokens[*]-}" 3 && list_contains "${sel_tokens[*]-}" 4; then
            (( try++ ))
            if (( ASSUME_YES )) || (( try >= 3 )); then
                die 'MariaDB(3) 与 MySQL(4) 不能同时选择：请二选一后重新运行'
            fi
            log_warn '3 与 4 互斥（只能装一种数据库），请重新输入序号'
            continue
        fi
        break
    done
    IFS=$' \t\n'                       # 恢复默认，避免污染后续分词

    # 依赖：6 隐含 5；5/6 都依赖 Nginx(1)，缺失时自动补齐并明确告知
    local want_site=0 has_nginx=0
    for x in "${sel_tokens[@]}"; do
        [[ $x == 5 || $x == 6 ]] && want_site=1
        [[ $x == 1 ]] && has_nginx=1
    done
    if (( want_site )) && (( ! has_nginx )); then
        sel_tokens+=(1)
        log_warn '站点 / HTTPS 依赖 Nginx，已自动补齐组件 Nginx(1)（本机已装同版本时会自动跳过编译）'
    fi

    for x in "${sel_tokens[@]}"; do
        case $x in
            1) comps+=(nginx) ;;
            2) comps+=(php) ;;
            3) comps+=(mariadb); OPT[db]=mariadb ;;
            4) comps+=(mysql);   OPT[db]=mysql ;;
            5) OPT[need_vhost]=1 ;;
            6) OPT[https]=1; OPT[need_vhost]=1 ;;
            *) log_warn "忽略无效序号：$x" ;;
        esac
    done
    OPT[components]=$(printf '%s,' "${comps[@]-}" | sed 's/,$//')

    if list_contains "$(opt components)" nginx; then
        printf '\n可选 Nginx 版本：%s\n' "$NGINX_VERSION_CHOICES"
        OPT[nginx_version]=$(ask '  Nginx 版本' "$NGINX_VERSION_DEFAULT")
    fi
    if list_contains "$(opt components)" php; then
        printf '\n可选 PHP 版本：%s\n' "$PHP_VERSION_CHOICES"
        OPT[php_version]=$(ask '  PHP 版本' "$PHP_VERSION_DEFAULT")
        printf '可选缓存组件：%s\n' "$PHP_CACHE_CHOICES"
        OPT[php_cache]=$(ask '  缓存组件（逗号分隔）' "$PHP_CACHE_DEFAULT")
        printf '可选常用扩展：%s\n' "$PHP_EXT_CHOICES"
        OPT[php_ext]=$(ask '  常用扩展（逗号分隔）' "$PHP_EXT_DEFAULT")
    fi
    if list_contains "$(opt components)" mariadb; then
        printf '\n可选 MariaDB LTS：%s\n' "$MARIADB_VERSION_CHOICES"
        OPT[db_version]=$(ask '  MariaDB 版本' "$MARIADB_VERSION_DEFAULT")
    elif list_contains "$(opt components)" mysql; then
        printf '\n可选 MySQL LTS：%s\n' "$MYSQL_VERSION_CHOICES"
        OPT[db_version]=$(ask '  MySQL 版本' "$MYSQL_VERSION_DEFAULT")
    fi
    if flag need_vhost || flag https; then
        # 域名是站点/HTTPS 的前置条件：原地重问，别让用户填完整套菜单才失败。
        # 注意 flag() 是「非空即真」，取消时必须 unset；写成 0 仍会被判定为启用。
        printf '\n'
        local domain_try=0
        while :; do
            OPT[domain]=$(ask '站点域名（例 example.com；输入 q 跳过站点/HTTPS）' "$(opt domain "$DEFAULT_DOMAIN")")
            [[ -n $(opt domain) && $(opt domain) != q ]] && break
            if [[ $(opt domain) == q ]]; then
                OPT[domain]=''
                unset 'OPT[https]' 'OPT[need_vhost]'
                log_warn '已跳过创建站点与 HTTPS，本次只安装所选组件；之后可用 vhost / https 动作单独补上'
                break
            fi
            (( domain_try++ ))
            if (( ASSUME_YES )) || (( domain_try >= 3 )); then
                die '创建站点/HTTPS 必须提供域名：请在菜单里填写，或用 --domain example.com 重新运行'
            fi
            log_warn '域名不能为空，请重新输入（或输入 q 跳过站点/HTTPS）'
        done
    fi
    if flag https; then
        OPT[email]=$(ask 'ACME 账户邮箱' "$(opt email "$ACME_EMAIL")")
        OPT[issue_mode]=$(ask '验证方式 webroot|standalone|dns' "$ACME_ISSUE_MODE")
        if [[ $(opt issue_mode) == dns ]]; then
            # DNS-01 必须带插件，缺了会一路到签发阶段才失败；这里原地重问
            local dns_try=0
            while :; do
                OPT[dns_plugin]=$(ask 'acme.sh DNS 插件名（必填，如 dns_ali）' "$(opt dns_plugin "$ACME_DNS_PLUGIN")")
                [[ -n $(opt dns_plugin) ]] && break
                (( dns_try++ ))
                if (( ASSUME_YES )) || (( dns_try >= 3 )); then
                    die 'DNS-01 必须提供插件名（dns_ali / dns_dp / dns_cf 等），或改用 webroot 模式'
                fi
                log_warn 'DNS 插件名不能为空，请重新输入'
            done
        fi
    fi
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
#       才在证书签发阶段被拦下。菜单层另有一层即时重问（见 interactive_menu）。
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
        die 'MySQL 与 MariaDB 不能同时安装（共用 3306 端口与数据目录）：--with / 菜单里只能保留一个'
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
        die '启用 HTTPS 必须提供 --domain（或在交互菜单里填写域名）'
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
    printf '\n===== 执行计划 =====\n'
    printf '  组件      : %s\n' "${comps:-（无，仅配置/检查）}"
    printf '  Nginx     : %s（源码编译 → %s）\n' "$(opt nginx_version "$NGINX_VERSION_DEFAULT")" "$NGINX_PREFIX"
    printf '  PHP       : %s  缓存=%s  扩展=%s\n' \
        "$(opt php_version "$PHP_VERSION_DEFAULT")" "$(opt php_cache "$PHP_CACHE_DEFAULT")" "$(opt php_ext "$PHP_EXT_DEFAULT")"
    printf '  数据库    : %s\n' "$db_label"
    printf '  站点      : %s\n' "$(opt domain '（不创建）')"
    printf '  HTTPS     : %s\n' "$(flag https && printf '是' || printf '否')"
    printf '  强制覆盖  : %s   dry-run: %s\n' \
        "$([[ $FORCE -eq 1 ]] && printf '是' || printf '否')" \
        "$([[ $DRY_RUN -eq 1 ]] && printf '是' || printf '否')"
    printf '  网络环境  : %s（镜像档位 %s / 供应商 %s / 改系统源 %s）\n' \
        "$net_label" "${MIRROR_PROFILE:-off}" "${MIRROR_PROVIDER:-auto}" "${MIRROR_OS_REPOS:-yes}"
    printf '====================\n\n'
    return 0
}

do_install() {
    require_root_for_install        # 命令行 install 走这里；menu 已在交互前检查过
    validate_option_relations      # 菜单已填完 / 命令行已解析完，此刻校验选项关系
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
    confirm '确认开始执行？' || { log_info '已取消'; exit 0; }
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
