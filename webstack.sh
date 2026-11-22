#!/usr/bin/env bash
# ===========================================================================
# OneGhost —— 类 oneinstack 的 LNMP 环境部署脚本（可单装 / 可组合 / 可重复执行）
# ---------------------------------------------------------------------------
# 快速开始：
#   sudo bash webstack.sh                          # 交互式向导（推荐第一次用）
#   sudo bash webstack.sh install --all --domain example.com --email a@b.com --https
#   sudo bash webstack.sh install --with nginx,php,mariadb \
#          --nginx-version 1.30.7 --php-version 8.4 --db-version 12.3 \
#          --php-cache opcache,apcu,redis --php-ext curl,gd,zip,intl
#   sudo bash webstack.sh vhost --domain example.com [--db auto] --php-version 8.4 --rewrite thinkphp
#   sudo bash webstack.sh https --domain example.com --email a@b.com
#   sudo bash webstack.sh renew --domain example.com ; sudo bash webstack.sh status
#   sudo bash webstack.sh uninstall --with all --dry-run     # 卸载预演（零变更）
#   sudo bash webstack.sh uninstall --purge-all --dry-run    # 一键清空的预演
#   sudo bash webstack.sh uninstall --with nginx,php         # 只拆组件，数据与站点目录保留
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
# 防火墙 / SELinux 适配：阶段 0 只读报告与安装期写入都要用；顶层只定义函数。
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/syssec.sh"
# 启动阶段模块：阶段 0 只读体检 + 阶段 1/2 交互向导。两者顶层只定义函数，
# 必须在 ws_init 之前加载，才能在任何目录创建动作之前完成前置校验。
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/preflight.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/wizard.sh"

# 全局取消：任何提示处按 Ctrl-C / 收到 TERM，都走统一出口，绝不落到安装动作。
trap 'ws_cancel' INT TERM
# 退出时收掉长命令的心跳子 shell，并兜底删除 skip-grant-tables 临时配置
# （db.sh 尚未加载时函数不存在，declare -F 守卫保证安全）。
_ws_on_exit() {
    _ws_ticker_stop 2>/dev/null || true
    if declare -F db_reset_emergency_cleanup >/dev/null 2>&1; then
        db_reset_emergency_cleanup >/dev/null || true
    fi
}
trap '_ws_on_exit' EXIT

usage() {
    cat <<'EOF'
OneGhost —— Web 运行环境部署（Nginx + PHP-FPM + MySQL/MariaDB + Node.js / JDK / Maven + 站点 + HTTPS）

用法: sudo bash webstack.sh [全局选项] <动作> [动作选项]
注意: 必须用 bash 执行，不要用 sh；误用 sh 时脚本会自动切换到 bash。
注意: 安装/修改类动作必须 root；普通用户运行时脚本立即中止并给出可直接复制的 sudo 命令
      （status / health / check / preflight / config / app list / mirror --mirror-check /
      self-update 只读检查 / --list-versions 等只读动作无需 root）。
注意: 交互向导先在主菜单选动作（安装 / 卸载全部组件 / 升级 / 更新方案）；安装路径按
      「阶段 0 环境体检 → 阶段 1 配置确认 → 阶段 2 组件清单 → 阶段 3 清单复核」执行；
      任何提示处输入 q 或按 Ctrl-C 均可取消，确认清单之前零变更。

动作:
  (无参数|menu)   主菜单：1 安装/修改组件（阶段 0 体检后进入部署向导）、
                  2 卸载全部组件（数据默认保留）、3 升级已安装组件、
                  4 数据库跨大版本升级、5 更新 OneGhost 方案、0 退出；
                  安装成功后退出；其它动作完成后自动回到主菜单
  preflight       只读环境体检：打印阶段 0 报告，不创建目录、不改任何配置（无需 root）
  install         安装组件（默认动作），可单装或组合安装
  vhost           仅创建/更新站点与虚拟主机（不安装软件）
  site            站点管理：list 列表、show 详情、set 调整（PHP 版本 / 静态 / 伪静态 /
                  pool）、remove 删除（站点目录默认保留，--purge-dir 才删）
  app             Node / Java 应用服务：add 生成 systemd unit + 环境文件、
                  list 查看、remove 只删脚本托管的 unit / 环境文件（不删应用目录）
  https           仅给已有站点启用 HTTPS、申请并部署证书、装自动续期
  renew           手动续期证书（不传 --domain 则续期全部）
  uninstall       卸载：不带参数进入卸载向导；带 --with 直接指定范围（默认不删任何数据）
  db-passwd       重置已安装数据库的 root 密码（默认交互输入；-y 时自动生成）
  db-upgrade      数据库跨大版本升级（显式 --db-version）：备份 → 停服 → 切仓库 → 升级包
                  → 启动校验；不可逆，需输入 yes（-y 需配合 --force）
  status          查看组件版本、服务状态、站点与证书到期日（只读）；
                  --json 输出机器可读结果（退出码 0 正常 / 1 内部错误）
  slow            只读慢请求聚合：数据库慢查询与 PHP-FPM 慢请求按站点统计
                  --by-site 按站点聚合；--site 只看某站点；--fpm 只看 PHP-FPM；
                  --json 机器可读；输出首行显示当前慢阈值
  health          只读健康检查：服务 / 80·443 / 磁盘 / 内存 / 证书 / 最近备份 / 待重启；
                  含托管 JDK 的安全基线告警；
                  --json 输出机器可读结果；退出码 0 正常 / 1 告警 / 2 严重
  version-check   只读版本体检：配置基线 / 本机已装 / 上游最新 / EOL（无需 root）
  upgrade         同分支补丁升级：Nginx/PHP/DB/Node/JDK/Maven/Redis（先打印计划）
                  --rollback 退回上一次升级前的版本（按升级前快照降级软件包）
  self-update     更新 OneGhost 方案本身：默认只读检查；--apply 执行、-y 免确认
                  （更新代码/模板后自动 refresh；不装组件、不改站点 vhost）
  refresh         只重建脚本托管的系统级配置（Nginx/PHP/systemd/证书续期），不装组件
  backup          备份配置、数据库与（可选）站点，按保留策略清理旧备份；不做任何变更
  restore         从备份恢复数据库 / 配置 / 站点；默认全部，需输入 yes（-y 需配合 --force）
  check           仅做系统前提 / 权限 / 依赖检测
  mirror          镜像加速：状态 / 候选探测 / 切换档位 / 恢复系统源
  config          配置工具：show 查看有效配置与来源 / check 校验 / init 生成副本 /
                  get 取单项 / path 查加载顺序（只读，无需 root）
  --list-versions 打印可选版本清单与支持周期提示（无需 root）
  --latest        尝试联网探测上游最新版本（尽力而为，不修改配置）

全局选项:
  --config FILE       指定自定义配置副本（默认 config/versions.conf；同目录的
                      runtimes.conf / mirrors.conf / notify.conf 会一并优先读取）
  --set KEY=VALUE     临时覆盖任一已定义配置键（可多次；仅本次生效、不写回文件）
                      例：--set PHP_MEMORY_LIMIT=512M --set RUN_USER=nginx
  --force             允许覆盖「非脚本托管」的用户配置（覆盖前仍备份，慎用）
  --dry-run           只打印将要执行的动作，不落盘（日志写临时文件，不建系统目录）
  -y, --yes           跳过所有交互确认
  --no-progress       关闭安装/卸载的进度条与长命令心跳（重定向到文件时自动关闭）
  --trace             透明模式：把长命令的 stdout/stderr 实时镜像到终端（同时仍写日志）
  --debug             输出 DEBUG 级日志并挂 ERR trap
  -V, --version       打印代码版本、配置路径与 bash 版本（无需 root）
  -h, --help          显示本帮助

方案自更新（self-update / refresh）:
  sudo bash webstack.sh self-update              只读检查：当前版本 / 远端版本 / 新提交 / 待迁移 schema
  sudo bash webstack.sh self-update -y           执行更新：git merge --ff-only + 用新代码 refresh
  sudo bash webstack.sh self-update --apply      同上，但逐项确认（适合交互终端）
  sudo bash webstack.sh self-update --to REF     指定目标分支 / 标签 / 提交（默认跟踪上游）
  sudo bash webstack.sh upgrade --rollback       回退上一次 upgrade 升级的组件版本（按升级前快照降级包）
  sudo bash webstack.sh self-update --rollback   回退到上一次自动更新前的提交并 refresh
                  （两者作用对象不同：upgrade 回退组件版本，self-update 回退脚本自身）
  sudo bash webstack.sh refresh                  只重建托管系统配置（不装组件、不改站点 vhost）
  说明：更新前会备份配置文件并生成当前代码快照；工作区有未提交改动时拒绝执行。
        config/local.conf 是本机覆盖层，不随代码更新（只写要改的键即可）。
  --backup-db          self-update 应用前额外做一次数据库逻辑备份

网络环境 / 镜像加速（交互式向导在「阶段 1」的最后一项询问国内 / 国际，与组件清单完全分开）:
  --mirror PROFILE    off(默认) | cn | auto；设置后持久化，后续命令自动沿用
                       cn = 启用国内镜像候选；auto = 上游延迟 >1.5s 时自动启用
  --no-mirror         关闭镜像加速（等同 --mirror off，互动流程里的「国际」）
  说明：不带参数进入向导时，阶段 0 体检通过后会在阶段 1 最后问「1 国内 / 2 国际」；
        命令行模式用上面两个开关，已显式指定时向导不再重复询问。
        非交互 -y 且从未设置过档位时默认 off。
  --mirror-provider NAME   系统源镜像站：auto(阿里云) | aliyun | tuna | ustc |
                       huawei | tencent | custom（第三方仓库按可达性自动择优）
  --mirror-os-repos yes|no  是否替换系统软件源（默认 yes，只动白名单官方域名）
  --mirror-check      mirror 动作：只探测各候选可达性，不改任何配置
  --mirror-restore    mirror 动作：从 *.webstack-orig 恢复所有被改写的源文件
  安全约定：镜像只是加速候选，探活/下载失败自动回落官方上游；系统源改完立刻
            刷新索引，失败自动还原。用户自定义源、私有源一律不动。

交互式向导（不带参数运行；阶段 0 自动执行，之后共 3 步交互）:
  阶段 0  环境体检   自动采集并核对发行版 / 架构 / 用户身份与权限 / 内核 / 包管理器 /
                     init / 目录写权限 / 磁盘 / 内存 / 端口 / 已有软件 / 时钟 / 必需命令；
                     硬性不满足时打印「实测值 + 原因 + 影响 + 建议」并终止（退出码 3），
                     不创建目录、不写入任何配置、不进入配置确认或组件选择。
                     提醒项不阻断但需显式确认；按回车继续，输入 q 取消。
  阶段 1  全局配置   逐项确认安装路径、运行身份、关键参数与网络环境（国内 / 国际）。
                     1 全部采用默认 / 2 逐项确认；逐项模式：回车=默认，输入新值=修改，
                     输入 - =置空，b=返回上一项，a=采用剩余默认值，q=取消。
  阶段 2  组件清单   展示全部可选组件及当前状态，按序号进入选择 / 修改 / 移除；
                     MariaDB 与 MySQL 二选一，选定后另一种立即灰显且输入被拒绝；
                     5/6/7 = Node.js / JDK / Maven，8 = Redis，9 = 站点，10 = HTTPS，
                     11 解锁数据库，
                     f 推荐预设，u 撤销，c 清空，d 完成，q 取消。
  阶段 3  清单复核   统一汇总全部选择；y 确认安装 / e 返回阶段 2 修改 / n 或 q 零变更取消。
  取消约定：任意提示处输入 q、在确认处输入 n/N、或按 Ctrl-C，均立即退出（退出码 130）。
  依赖自动补齐：站点 / HTTPS 需要 Nginx、PHP 站点需要 PHP-FPM、Maven 需要 JDK，
               清单里会标注「自动补齐」。

安装选项:
  --with, --components LIST   组件组合：nginx,php,mariadb,mysql,node,jdk,maven,composer,redis,memcached,postgresql,fail2ban
                              （也可写 php8.4）例：nginx,php,mariadb / nginx,node,jdk / php,composer
  --preset NAME               套用预设组合（优先级低于 --with，高于默认值）：
                              web = nginx,php,mariadb
                              node = nginx,node,mariadb
                              java = nginx,jdk,maven,mariadb
                              full = nginx,php,mariadb,node,jdk,maven,redis
  --nginx-version VER         Nginx 版本，默认取 versions.conf
  --nginx-method MODE         source（默认，源码编译）| repo（nginx.org 官方仓库二进制）
  --php-version VER           PHP 版本，如 8.5 / 8.4 / 8.3 / 8.2（补丁号自动忽略）
  --node-version VER          Node.js LTS 主版本，如 26 / 24 / 22（不含 EOL 的 20）
  --jdk-version VER           JDK LTS 主版本，如 25 / 21 / 17（Adoptium Temurin）
  --maven-version VER         Maven 版本，如 3.9.16 / 3.9.11 / 3.9.10 / 3.9.9
  --composer-version VER      Composer 版本（默认 2.11.2；需在 COMPOSER_VERSION_CHOICES 内
                              且配置固定 SHA256；安装到 /usr/local/bin/composer）
  --redis-version VER         Redis 版本：auto（发行版仓库）/ 8（源码 8.10.3）/ 7（源码 7.4.12）
  --postgresql-version VER    PostgreSQL 大版本：auto（发行版默认）/ 18 / 17 / 16；
                              发行版无版本化包时启用 PGDG 官方仓库
  --set FAIL2BAN_ENABLE=yes   fail2ban 默认只写托管 jail 不启用；yes 前会检查 SSH 登录方式
                              检测到密码登录仍可能可用时需加 --force（避免误封锁死）
  --db TYPE                   mariadb | mysql | none
  --db-version VER            数据库分支版本，如 12.3 / 11.8 / 8.4（补丁号自动忽略）
  --db-root-password PASS     安装时设置 root@localhost 密码；传 - 则交互式隐藏输入
                              要求 ≥8 位且含小写/大写/数字/特殊字符（MySQL 8.4 默认的
                              validate_password 策略，纯数字会被 ERROR 1819 拒绝）
                              不传 = 自动生成 24 位随机密码（自带四类字符）。密码只在结束时
                              显示一次，同时写入 /root/.webstack_db_credentials（600）
  --db-root-password-auto     强制随机生成（覆盖 versions.conf 里的 DB_ROOT_PASSWORD）
  --allow-weak-db-password    跳过上面的强度校验（实例已关闭 validate_password 时才用）
                              注：命令行传密码会出现在 ps / shell 历史里，多机部署建议写进
                              versions.conf（权限 600）或用交互向导
  --php-cache LIST            缓存组件：opcache,apcu,redis,memcached
  --php-ext LIST              常用扩展：curl,mbstring,gd,zip,bcmath,intl,xml,imagick...
  --all                       一键安装默认全套；给出 --domain 时顺带创建站点

数据库密码重置（db-passwd）:
  --db-root-password PASS     新的 root@localhost 密码；传 - 则交互式隐藏输入
  --db-root-password-auto     直接生成 24 位随机密码（配合 -y 可全自动）
  --allow-weak-db-password    跳过默认强度校验（实例已关闭 validate_password 时才用）
  --force-reset               当前密码未知、socket / 临时密码都登录不了时，允许用
                              skip-grant-tables 临时重启重置。会短暂中断数据库连接，
                              期间正在执行的写入可能失败；完成后立即恢复配置，默认不做
  说明：常规方式按「现有凭据 → socket 免密 → 首次临时密码」依次尝试，成功后用新密码
        真登录一次才认，并更新 /root/.webstack_db_credentials（600）；旧密码立即失效

数据库跨大版本升级（db-upgrade）:
  --db-version VER            目标分支（必须在 MYSQL/MARIADB_VERSION_CHOICES 内且高于当前）
  --db TYPE                   可选：与现有实例类型做一致性校验；MySQL ↔ MariaDB 切换不支持
  说明：先备份配置与全库逻辑数据（gzip 校验），备份失败立即中止；随后停服 → 切换脚本托管
        的官方仓库 → 升级服务端包 → 启动 → MariaDB 自动执行 mariadb-upgrade → 登录回读校验
        → 更新状态。数据字典升级不可逆，失败不会自动降级，按日志用备份恢复到新实例。
        MariaDB 默认要求逐个大版本升级（如 10.11 → 11.4），跳过中间版本需 --force。
        交互模式必须输入 yes；-y 不足以跳过确认，非交互自动化请同时加 --force。

备份与恢复（backup / restore）:
  backup                      备份配置、数据库；BACKUP_INCLUDE_SITES=yes 时打包站点目录
  restore --list              列出 BACKUP_ROOT 下的可用备份
  restore --from DIR          从指定备份恢复（必须在 BACKUP_ROOT/run-* 下）
  restore --latest-backup     使用最新一份完整备份
  --only all|db|config|sites  恢复范围（默认 all）
  说明：恢复前会先做一份安全备份并校验 SHA256SUMS；交互模式输入 yes，-y 需配合 --force。
        BACKUP_SCHEDULE=yes 时 install / refresh 会维护每日定时备份（systemd timer / cron）。

站点选项:
  --domain NAME       域名（vhost / https 必填）
  --root PATH         站点根目录，默认 ${WEB_ROOT_BASE}/${domain}
                      必须位于 WEB_ROOT_BASE 下；使用其他目录需同时加 --allow-outside-webroot
  --allow-outside-webroot 显式允许 --root 指向 WEB_ROOT_BASE 之外（默认拒绝）
  --rewrite RULE      PHP 站点伪静态：wordpress（默认）/ thinkphp / laravel / none
                      none 表示不做前端控制器回退，只返回真实存在的文件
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

扩展组件（Node.js / JDK / Maven / Composer / Redis，独立于 LNMP，可单选也可组合）:
  --with node,jdk,maven       装到 ${RUNTIME_PREFIX}/<id>/<ver>，并维护 <id>/current 软链与
                              /etc/profile.d 环境脚本（PATH / JAVA_HOME）；新登录 shell 生效
  说明：下载的是官方预编译包（Node.js 官方 / Adoptium Temurin / Apache Maven），
        不做本地编译，因此不需要 gcc；Maven 会自动补齐 JDK。
        运行时的下载候选（Node 官方/npmmirror、Adoptium、Apache/清华）始终生效，
        与 --mirror 档位无关；校验和拉不到只告警、哈希不符则中止。
        版本、下载源、安装前缀与环境脚本目录都在 config/runtimes.conf。
  Composer：--with composer 安装固定版本到 /usr/local/bin/composer，下载后强制校验
         COMPOSER_SHA256（不符立即中止）；依赖 PHP CLI（缺失会自动补齐 php）。
         不自动 self-update；升级请修改 versions.conf 的版本与哈希后执行
         upgrade --with composer；卸载只删除脚本托管的那一个文件。
  Redis：--with redis 从发行版仓库安装（不改写 /etc/redis/redis.conf，默认仅监听 127.0.0.1），
         端口 / 绑定可在 versions.conf 里改 REDIS_PORT / REDIS_BIND_ADDRESS（用于报表与校验）
  Memcached：--with memcached 安装发行版包并写托管 systemd drop-in；只允许回环监听，
         默认 127.0.0.1:11211、64 MB、1024 连接并禁用 UDP（MEMCACHED_* 可调）
  PostgreSQL：--with postgresql 安装发行版包，默认只监听 127.0.0.1:5432；不改发行版
         postgresql.conf / pg_hba.conf，监听配置通过 ALTER SYSTEM 写入 auto.conf；
         --postgresql-version 18/17/16 可指定大版本（auto=发行版默认；发行版仓库没有
         对应版本化包时启用 PGDG 官方仓库，公钥按指纹校验）；本机已有其它大版本时拒绝；
         已存在的用户安装只确保服务运行，不接管；跨大版本只支持 pg_dumpall / restore
         （POSTGRESQL_* 可调；检测到 PHP-FPM 时自动补 pdo_pgsql）
  fail2ban：--with fail2ban 安装发行版包并写托管 jail.d/99-webstack.local；
         默认 FAIL2BAN_ENABLE=no（只写配置不启用）。开启前检查 SSH 登录方式，
         检测到密码登录仍可能可用时会中止（需密钥验证或加 --force）。
         托管 jail 默认启用 sshd / nginx-http-auth / nginx-limit-req（缺服务自动跳过）
  查看：bash webstack.sh status（版本 / 路径）；卸载：uninstall --with node,jdk,maven,composer,redis,memcached,postgresql,fail2ban

应用服务（app，Node / Java）:
  sudo bash webstack.sh app add --type jar --name demo --jar /opt/demo/app.jar --port 8080
  sudo bash webstack.sh app add --type node --name api --node /opt/api/server.js --port 3000 \
       --dir /opt/api
                     生成 /etc/systemd/system/webstack-<name>.service 与
                     /etc/webstack/apps/<name>.env；WorkingDirectory / EnvironmentFile /
                     ExecStart / Restart=always，stdout/stderr 写 journald
  bash webstack.sh app list                     查看脚本托管的应用服务（无需 root）
  sudo bash webstack.sh app remove --name demo [--dry-run]
                     只停止/禁用并删除带托管标记的 unit 与环境文件；应用目录、数据、
                     日志一律保留。非本脚本托管的 unit / 环境文件拒绝删除或保留。
  说明：端口在写盘前检查；本应用自己的旧服务占着同一端口时允许更新并重启；
        查看状态 systemctl status webstack-<name>，日志 journalctl -u webstack-<name> -f。

站点管理（site，只接管脚本生成的 vhost）:
  bash webstack.sh site list                    列出托管站点（类型 / 伪静态 / HTTPS / 根目录）
  bash webstack.sh site show --domain example.com
  sudo bash webstack.sh site set --domain example.com --php-version 8.3
  sudo bash webstack.sh site set --domain example.com --db wordpress_db
  sudo bash webstack.sh site set --domain example.com --static
  sudo bash webstack.sh site set --domain example.com --rewrite laravel --php-pool no
  sudo bash webstack.sh site remove --domain example.com [--purge-dir] [--dry-run]
  sudo bash webstack.sh site export --domain example.com [--out DIR] [--with-db [DB]] [--dry-run]
  sudo bash webstack.sh site import --from FILE [--domain NEW] [--root PATH]
                                    [--with-cert] [--force] [--dry-run]
                      set 只改给出的项，其余沿用现有记录，内部仍走 vhost 的
                      PHP 降级 / HTTPS 重建校验；remove 删除 vhost / PHP 片段 /
                      FPM pool / 伪静态片段 / 证书目录与状态，站点根目录默认保留；
                      --purge-dir 先打包备份再删目录（要求输入 yes，-y 不够，
                      自动化可用 --force）；已填写规则的自定义伪静态会保留。
                      export 导出一个站点用于迁移：站点文件（排除缓存 / 日志 /
                      依赖目录）+ vhost / PHP / 伪静态 / pool 配置 + 证书 +
                      SITE-META 元数据，打成 tar.gz 写到 --out 或 BACKUP_ROOT；
                      --with-db 把数据库一并导出：给库名则导出指定库，不给则用
                      vhost/site set --db 登记的库名；库不存在时整体中止不生成残缺包。
                      import 复原：站点根默认落到 WEB_ROOT_BASE/<域名>，已有站点 /
                      非空目录须加 --force；证书默认不恢复（--with-cert 显式要）。
  说明：非脚本托管的 vhost 不会被 list / show / set / remove 接管。

配置工具（config，无需 root）:
  bash webstack.sh config show [--sources]   有效配置 + 每一项的来源（default / file / cli）
  bash webstack.sh config show --json        机器可读 JSON（适合脚本 / 审计）
  bash webstack.sh config show --shell       输出可 source 的 KEY='value'
  bash webstack.sh config check [FILE...]    语法 / 只允许变量赋值 / 枚举 / 路径 / 权限校验，
                                             并拦截 ; & | < > 反引号 $() 命令注入
  bash webstack.sh config init [DIR]         生成一份 600 权限的本地配置副本
  bash webstack.sh config get KEY            取单个配置值
  bash webstack.sh config path               打印配置加载顺序
  Tab 补全：source tools/webstack-completion.bash（或放入 /etc/bash_completion.d/）

卸载选项（只能删「脚本托管」的东西；数据默认一律保留）:
  uninstall --with nginx,php,db,site,https,runtime,composer,redis,memcached,postgresql,fail2ban,all,webstack
                     要卸载的范围。db 自动识别 MariaDB / MySQL；all = 全选；
                     runtime = 全部运行时，也可写 node / jdk / maven 单独卸载；redis = Redis；
                     memcached = 只停脚本托管的服务、卸脚本安装的包、删托管 drop-in；
                     postgresql = 只停脚本托管的服务、卸脚本安装的包；数据默认保留；
                     fail2ban = 只停脚本安装的服务、卸脚本安装的包、删托管 jail；
                     webstack = 脚本自身的日志/备份/状态目录（一般放最后）
                     `uninstall --all` 是 `--with all` 的别名
  --domain NAME      只卸这个站点（可逗号分隔多个）；站点对应的证书会一并移除，
                     否则 vhost 里引用的证书文件消失会导致 nginx -t 失败
  --purge-sites      连站点根目录一起删（含站点程序与上传文件，不可恢复）
  --purge-data       连数据库数据目录一起删（datadir，不可恢复）
  --keep-packages    只停服务、删托管配置，不卸载软件包
  --purge-acme       连 acme.sh 本体与全部账户/续期配置一起删
  --purge-backup     连脚本日志目录与备份目录一起删（备份里有本次卸载前的配置）
  --purge-all        一键清除本脚本安装的全部内容：组件与软件包、托管配置、站点、
                     证书、数据库数据、acme.sh、日志/备份/状态、源码缓存、数据库凭据；
                     执行前会先还原被镜像加速改写的系统软件源
                     （不可恢复；需现场输入 yes，-y 不足以跳过，要静默需再加 --force）
  安全约定：
    * 只删首行含 "Managed by webstack.sh" 的配置；没有标记的文件视为你的资产，保留并在清单里点名；
    * 站点目录 / 数据库数据 / 日志 / 备份 / 源码缓存 默认全部保留，需上面的开关显式要求；
    * 删配置与编译产物前先打包到备份目录，清单里会显示体积与还原路径；
    * 含数据删除时即使加了 -y 也要再输入 yes（要跳过需同时给 --force）；
    * 先 --dry-run 看清单是零风险的：sudo bash webstack.sh uninstall --with all --dry-run

选项逻辑关系（冲突会在动系统之前报错，依赖会在向导里自动补齐并在清单里标注）:
  互斥  mariadb 与 mysql 只能二选一（共用 3306 端口与数据目录；向导里选一个，另一个灰显）
  互斥  --no-php 与 --php-pool yes 不能同时给
  依赖  --db TYPE 必须与 --with 里的数据库一致；--all 会覆盖 --with / --preset
  依赖  建站 / HTTPS 需要 Nginx 与 --domain；向导会自动补齐 Nginx，命令行请自行加 --with nginx
  依赖  maven 需要 jdk：命令行会自动补齐（本机已有 java 时跳过）并在清单里标注
  依赖  --https 隐含建站；--wildcard 必须配 --issue-mode dns + --dns-plugin
  依赖  --dns-plugin 只在 --issue-mode dns 下有效；DNS-01 需事先 export API 凭据
  提示  --php-cache / --php-ext 只在装 PHP 时生效；向导里选 PHP 站点会自动补齐 PHP-FPM，
        命令行未装 PHP 的站点按纯静态创建
  提示  --node-version / --jdk-version / --maven-version 只在对应组件入选时生效

示例:
  # 只装 Nginx（源码编译或 nginx.org 仓库二进制），不碰 PHP 和数据库
  sudo bash webstack.sh install --with nginx --nginx-version 1.30.7
  sudo bash webstack.sh install --with nginx --nginx-method repo --nginx-version 1.30.7

  # 已有 Nginx，只补 PHP 8.5 + 缓存/扩展
  sudo bash webstack.sh install --with php --php-version 8.5 \
      --php-cache opcache,redis --php-ext gd,zip,intl,imagick

  # 预编译运行时：Node.js 24 + JDK 21 + Maven（Maven 会自动补齐 JDK）
  sudo bash webstack.sh install --preset java --jdk-version 21 --maven-version 3.9.16
  sudo bash webstack.sh install --with node --node-version 24
  bash webstack.sh status          # 查看运行时版本与安装位置

  # 临时改配置而不动文件；查看有效配置与来源
  sudo bash webstack.sh --set PHP_MEMORY_LIMIT=512M --set RUN_USER=nginx install --preset web
  bash webstack.sh config show --sources
  bash webstack.sh config check

  # 透明模式：实时看长命令输出（同时仍写日志）；免 TTY 环境建议配合 --no-progress
  sudo bash webstack.sh --trace install --with nginx

  # 更新 OneGhost 方案本身：先只读检查，再执行（自动备份配置 + 代码快照）
  sudo bash webstack.sh self-update
  sudo bash webstack.sh self-update -y

  # 只重建脚本托管的系统配置（不装组件、不改站点 vhost）
  sudo bash webstack.sh refresh

  # 单独给已有站点开 HTTPS，并配置每日自动续期 + 失败提醒
  sudo bash webstack.sh https --domain example.com --email admin@example.com

  # 已有 PHP 站点追加伪静态（默认 wordpress；可选 thinkphp / laravel / none）
  sudo bash webstack.sh vhost --domain example.com --php-version 8.4 --rewrite thinkphp

  # 站点管理：看清单 / 换 PHP 或框架 / 删除站点（目录默认保留）
  bash webstack.sh site list
  sudo bash webstack.sh site set --domain example.com --php-version 8.3 --rewrite laravel
  sudo bash webstack.sh site remove --domain example.com --dry-run
  sudo bash webstack.sh site remove --domain example.com

  # Node / Java 应用服务：生成托管 systemd unit，日志走 journald
  sudo bash webstack.sh app add --type jar --name demo --jar /opt/demo/app.jar --port 8080
  sudo bash webstack.sh app add --type node --name api --node /opt/api/server.js --port 3000
  bash webstack.sh app list
  sudo bash webstack.sh app remove --name demo --dry-run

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

  # 重置数据库 root 密码：常规方式优先用 socket / 临时密码
  sudo bash webstack.sh db-passwd
  # 忘记密码、常规方式连不上时，显式允许 skip-grant-tables 临时重启重置
  sudo bash webstack.sh db-passwd --force-reset

  # 数据库跨大版本升级：先预演计划，再执行（自动备份 + 停服 + 切仓库 + 启动校验）
  sudo bash webstack.sh db-upgrade --db-version 9.7 --dry-run
  sudo bash webstack.sh db-upgrade --db-version 9.7

  # 备份 / 恢复：默认备份配置与数据库；站点目录由 BACKUP_INCLUDE_SITES 控制
  sudo bash webstack.sh backup
  sudo bash webstack.sh restore --list
  sudo bash webstack.sh restore --latest-backup --only db --dry-run
  sudo bash webstack.sh restore --from /var/backups/webstack/run-20261116-024000 --only db

  # 卸载：先预演（只打印清单，不删任何东西）
  sudo bash webstack.sh uninstall --with all --dry-run

  # 只卸某个站点（含其证书、独立 pool），站点目录保留
  sudo bash webstack.sh uninstall --with site --domain old.example.com

  # 整个 LNMP 拆掉，但保留数据库数据与站点目录（可原地重装）
  sudo bash webstack.sh uninstall --with nginx,php,db

  # 连数据一起清空（要求现场输入 yes）
  sudo bash webstack.sh uninstall --with all --purge-sites --purge-data

  # 一键清空本脚本安装的全部内容（先 dry-run 看清单）
  sudo bash webstack.sh uninstall --purge-all --dry-run
  sudo bash webstack.sh uninstall --purge-all
EOF
}

# ---------------------------------------------------------------------------
# 参数解析
# ---------------------------------------------------------------------------
declare -A OPT=()
declare -a WS_ARGV=("$@")   # 保留原始参数：权限不足时拼出可直接复制的 sudo 命令
declare -a WS_SET_KVS=()    # --set KEY=VALUE（在 ws_init 加载配置后应用，仅本次生效）
declare -a CONFIG_ARGS=()   # config 子命令的原始参数（由 lib/config_cmd.sh 解析）
declare -a APP_ARGS=()      # app 子命令的原始参数（由 lib/app.sh 解析）
declare -a SITE_ARGS=()     # site 子命令的原始参数（由 lib/vhost.sh 解析）
ACTION=""
CONFIG_FILE="$WS_CONFIG_DIR/versions.conf"
WANT_HELP=0
WANT_LIST=0
WANT_LATEST=0
WANT_VERSION=0
WS_ALLOW_OUTSIDE_WEBROOT=${WS_ALLOW_OUTSIDE_WEBROOT:-0}

opt()  { printf '%s' "${OPT[$1]-${2-}}"; }
flag() { [[ -n ${OPT[$1]-} ]]; }

# app list / app [add|remove] --help 都是只读，不需要 root。
_ws_app_readonly() {
    case ${APP_ARGS[0]:-list} in
        list|-h|--help|help) return 0 ;;
    esac
    case ${APP_ARGS[1]:-} in
        -h|--help|help) return 0 ;;
    esac
    return 1
}

# site list / site show / site --help 只读，不需要 root。
_ws_site_readonly() {
    case ${SITE_ARGS[0]:-list} in
        list|show|-h|--help|help) return 0 ;;
    esac
    case ${SITE_ARGS[1]:-} in
        -h|--help|help) return 0 ;;
    esac
    return 1
}

# 需要取一个值的选项：漏写参数时立刻报错退出。
# 否则 `shift 2` 在只剩 1 个参数时不会移动，while 会拿同一个参数无限打转（已复现 timeout rc=124）。
_opt_takes_value() {
    case $1 in
        --config|--set|--preset|--mirror|--mirror-provider|--mirror-os-repos|\
        --with|--components|--nginx-version|--nginx-method|--php-version|--node-version|--jdk-version|\
        --maven-version|--composer-version|--redis-version|--postgresql-version|--db|--db-version|--db-root-password|--php-cache|--php-ext|\
        --domain|--root|--rewrite|--php-pool|--email|--issue-mode|--dns-plugin|--to|--from|--only) return 0 ;;
    esac
    return 1
}

while (($#)); do
    if _opt_takes_value "$1" && { (($# < 2)) || [[ -z ${2:-} ]]; }; then
        printf '[FAIL] 选项 %s 缺少参数值（完整用法见 --help）\n' "$1" >&2
        exit 2
    fi
    case $1 in
        -h|--help)        WANT_HELP=1; shift ;;
        -V|--version)     WANT_VERSION=1; shift ;;
        --list-versions)  WANT_LIST=1; shift ;;
        --latest)         WANT_LATEST=1; shift ;;
        --config)         CONFIG_FILE=${2:-}; shift 2 ;;
        --force)          FORCE=1; shift ;;
        --dry-run)        DRY_RUN=1; shift ;;
        --allow-outside-webroot) WS_ALLOW_OUTSIDE_WEBROOT=1; shift ;;
        -y|--yes)         ASSUME_YES=1; shift ;;
        --debug)          LOG_LEVEL=DEBUG; shift ;;
        --trace)          WS_TRACE=1; shift ;;
        --no-progress)    WS_NO_PROGRESS=1; shift ;;
        --json)           OPT[json]=1; shift ;;
        --set)            WS_SET_KVS+=("${2:-}"); shift 2 ;;
        --preset)         OPT[preset]=${2:-}; shift 2 ;;
        --mirror)         OPT[mirror]=${2:-}; shift 2 ;;
        --no-mirror)      OPT[mirror]=off; shift ;;
        --mirror-provider)  OPT[mirror_provider]=${2:-}; shift 2 ;;
        --mirror-os-repos)  OPT[mirror_os_repos]=${2:-yes}; shift 2 ;;
        --mirror-check)     OPT[mirror_check]=1; shift ;;
        --by-site)          OPT[slow_by_site]=1; shift ;;
        --limit)            OPT[slow_limit]=${2:-}; shift 2 ;;
        --site)             OPT[slow_site]=${2:-}; shift 2 ;;
        --fpm)              OPT[slow_fpm]=1; shift ;;
        --mirror-restore)   OPT[mirror_restore]=1; shift ;;
        install|vhost|https|renew|status|health|slow|backup|restore|check|mirror|menu|preflight|uninstall|db-passwd|db-upgrade|version-check|upgrade|refresh|self-update)
                          ACTION=$1; shift ;;
        --from)           OPT[restore_from]=${2:-}; shift 2 ;;
        --only)           OPT[restore_only]=${2:-}; shift 2 ;;
        --latest-backup)  OPT[restore_latest]=1; shift ;;
        --list)           OPT[restore_list]=1; shift ;;
        --to)             OPT[self_update_to]=${2:-}; shift 2 ;;
        --apply)          OPT[self_update_apply]=1; shift ;;
        --rollback)       OPT[rollback]=1; shift ;;
        --backup-db)      OPT[backup_db]=1; shift ;;
        config)
                          # 配置子命令自成一个参数空间：`config show --json` 里的开关
                          # 由 lib/config_cmd.sh 解析，主入口不再把它们当未知选项。
                          ACTION=config; shift
                          CONFIG_ARGS=("$@")
                          set -- ;;
        app)
                          # app 子命令同样自带参数空间：app add --type ... --port ...
                          ACTION=app; shift
                          APP_ARGS=("$@")
                          set -- ;;
        site)
                          # site 子命令自带参数空间：site set --domain ... --php-version ...
                          ACTION=site; shift
                          SITE_ARGS=("$@")
                          set -- ;;
        --with|--components) OPT[components]=${2:-}; shift 2 ;;
        --nginx-version)  OPT[nginx_version]=${2:-}; shift 2 ;;
        --nginx-method)   OPT[nginx_method]=${2:-}; shift 2 ;;
        --php-version)    OPT[php_version]=$(version_branch "${2:-}"); shift 2 ;;
        --node-version)   OPT[node_version]=${2:-}; shift 2 ;;
        --jdk-version)    OPT[jdk_version]=${2:-}; shift 2 ;;
        --maven-version)  OPT[maven_version]=${2:-}; shift 2 ;;
        --composer-version) OPT[composer_version]=${2:-}; shift 2 ;;
        --redis-version)  OPT[redis_version]=${2:-}; shift 2 ;;
        --postgresql-version)
                          _pgv=$(version_branch "${2:-}"); _pgv=${_pgv,,}
                          _pgv=${_pgv#postgresql}; _pgv=${_pgv#-}; _pgv=${_pgv%%.*}
                          OPT[postgresql_version]=$_pgv; shift 2 ;;
        --db)             OPT[db]=${2:-}; shift 2 ;;
        --db-version)     OPT[db_version]=$(version_branch "${2:-}"); shift 2 ;;
        --db-root-password) OPT[db_root_password]=${2:-}; OPT[db_pw_mode]=manual; shift 2 ;;
        --db-root-password-auto) OPT[db_pw_mode]=auto; unset 'OPT[db_root_password]'; shift ;;
        --allow-weak-db-password) DB_PW_ALLOW_WEAK=1; shift ;;
        --force-reset)    OPT[force_reset]=1; shift ;;
        --php-cache)      OPT[php_cache]=${2:-}; shift 2 ;;
        --php-ext)        OPT[php_ext]=${2:-}; shift 2 ;;
        --domain)         OPT[domain]=${2:-}; shift 2 ;;
        --root)           OPT[web_root]=${2:-}; shift 2 ;;
        --rewrite)        OPT[rewrite]=${2:-}; shift 2 ;;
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
        --purge-sites)    OPT[purge_sites]=1; shift ;;
        --purge-data)     OPT[purge_data]=1; shift ;;
        --keep-packages)  OPT[keep_packages]=1; shift ;;
        --purge-acme)     OPT[purge_acme]=1; shift ;;
        --purge-backup)   OPT[purge_backup]=1; shift ;;
        --purge-all)      OPT[purge_all]=1; shift ;;
        --*)              printf '未知选项：%s\n' "$1" >&2; usage; exit 2 ;;
        *)                printf '未知参数：%s\n' "$1" >&2; usage; exit 2 ;;
    esac
done

(( WANT_HELP )) && { usage; exit 0; }

# --version：不需要 root、不读配置，直接给出可复制的版本指纹（服务器上最常见的问题
# 是「其实在跑旧代码」，这里和启动横幅使用同一套 git 指纹）。
if (( WANT_VERSION )); then
    printf 'OneGhost  %s\n' "$(ws_code_version)"
    printf '代码目录  %s\n' "$WS_ROOT"
    printf '默认配置  %s\n' "$WS_CONFIG_DIR/versions.conf"
    printf '运行时配置 %s\n' "$WS_CONFIG_DIR/runtimes.conf"
    printf '解释器    bash %s\n' "${BASH_VERSION}"
    exit 0
fi

# --list-versions / --latest 不需要 root，在初始化日志目录之前完成
if (( WANT_LIST || WANT_LATEST )); then
    [[ -f $CONFIG_FILE ]] || { printf '配置文件不存在：%s\n' "$CONFIG_FILE" >&2; exit 1; }
    _ws_config_guard "$CONFIG_FILE" '版本配置'
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
    # 运行时版本（Node.js / JDK / Maven）独立配置：与 versions.conf 一起展示，
    # 否则改完 runtimes.conf 的用户会以为 --list-versions 没生效。
    _lv_dir=$(dirname "$CONFIG_FILE")
    if [[ -f "$_lv_dir/runtimes.conf" ]]; then
        _ws_config_guard "$_lv_dir/runtimes.conf" '运行时配置'
        . "$_lv_dir/runtimes.conf"
    fi
    # 自定义配置目录只放了 versions.conf 时，运行时版本回落到仓库默认
    if [[ -z ${NODE_VERSION_CHOICES:-} && -f "$WS_CONFIG_DIR/runtimes.conf" ]]; then
        _ws_config_guard "$WS_CONFIG_DIR/runtimes.conf" '运行时配置'
        . "$WS_CONFIG_DIR/runtimes.conf"
    fi
    if [[ -f "$_lv_dir/mirrors.conf" ]]; then
        _ws_config_guard "$_lv_dir/mirrors.conf" '镜像配置'
        . "$_lv_dir/mirrors.conf"
    fi
    # local.conf 覆盖层最后加载：与 ws_init 的优先级保持一致
    if [[ -f "$_lv_dir/local.conf" ]]; then
        _ws_config_guard "$_lv_dir/local.conf" '本地覆盖配置'
        . "$_lv_dir/local.conf"
    fi
fi

list_versions() {
    printf '版本清单（配置：%s，基线核对日 2026-11-11）\n' "$CONFIG_FILE"
    printf '%-10s %-12s %s\n' '组件' '默认' '可选版本'
    printf '%-10s %-12s %s\n' 'Nginx'   "${NGINX_VERSION_DEFAULT:-}"   "${NGINX_VERSION_CHOICES:-}（${NGINX_METHOD:-source}）"
    printf '%-10s %-12s %s\n' 'PHP'     "${PHP_VERSION_DEFAULT:-}"     "${PHP_VERSION_CHOICES:-}（${PHP_VERSION_POLICY:-branch}）"
    printf '%-10s %-12s %s\n' 'MariaDB' "${MARIADB_VERSION_DEFAULT:-}"  "${MARIADB_VERSION_CHOICES:-}"
    printf '%-10s %-12s %s\n' 'MySQL'   "${MYSQL_VERSION_DEFAULT:-}"   "${MYSQL_VERSION_CHOICES:-}"
    printf '%-10s %-12s %s\n' 'DB类型'  "${DB_DEFAULT:-}"              "${DB_CHOICES:-}"
    printf '%-10s %-12s %s\n' 'Node.js' "${NODE_VERSION_DEFAULT:-}"    "${NODE_VERSION_CHOICES:-}（${NODE_VERSION_POLICY:-branch}）"
    printf '%-10s %-12s %s\n' 'JDK'     "${JDK_VERSION_DEFAULT:-}"     "${JDK_VERSION_CHOICES:-}（${JDK_VERSION_POLICY:-branch}）"
    printf '%-10s %-12s %s\n' 'Maven'   "${MAVEN_VERSION_DEFAULT:-}"   "${MAVEN_VERSION_CHOICES:-}（${MAVEN_VERSION_POLICY:-branch}）"
    printf '%-10s %-12s %s\n' 'Composer' "${COMPOSER_VERSION:-}" "${COMPOSER_VERSION_CHOICES:-}（固定 SHA256 ${COMPOSER_SHA256:0:12}…）"
    printf '%-10s %-12s %s\n' 'Redis'   "${REDIS_VERSION_DEFAULT:-auto}" "auto=发行版仓库 / 8=$(printf '%s' "${REDIS_PATCH_8:-}") 源码 / 7=$(printf '%s' "${REDIS_PATCH_7:-}") 源码（端口 ${REDIS_PORT:-6379}）"
    printf '%-10s %-12s %s\n' 'Memcached' '发行版包' "${MEMCACHED_BIND_ADDRESS:-127.0.0.1}:${MEMCACHED_PORT:-11211}；托管 drop-in；仅回环监听"
    printf '%-10s %-12s %s\n' 'PostgreSQL' "${POSTGRESQL_VERSION:-auto}" "可选 ${POSTGRESQL_VERSION_CHOICES:-auto}（auto=发行版默认；显式版本走 PGDG）；监听 ${POSTGRESQL_BIND_ADDRESS:-127.0.0.1}:${POSTGRESQL_PORT:-5432}"
    printf '%-10s %-12s %s\n' 'fail2ban' "${FAIL2BAN_ENABLE:-no}" "发行版包；no=只写托管 jail 不启用 / yes=检查 SSH 登录后启用"
    printf '%-10s %-12s %s\n' 'PHP缓存' "${PHP_CACHE_DEFAULT:-}"       "${PHP_CACHE_CHOICES:-}"
    printf '%-10s %-12s %s\n' 'PHP扩展' '-'                            "${PHP_EXT_CHOICES:-}"
    printf '%-10s %-12s %s\n' '预设'    'web'                          "${PRESET_CHOICES:-}"
    cat <<'EOF'

风险提示（2026-11）：
  * PHP 8.5 Active（EOL 2029-12）、8.4 安全维护（EOL 2028-12）、8.3 安全维护（EOL 2027-12）、
    8.2 仅安全修复且 2026-12-31 EOL；8.1 已 EOL。PHP 无官方 LTS 命名。
  * MariaDB LTS：12.3（EOL 2029-06）/ 11.8（2028-06）/ 11.4（2029-05）/ 10.11（2028-02）；10.6 已于 2026-07 EOL。
  * MySQL LTS：8.4（EOL 2032-04）、9.7（EOL 2034-04）；8.0 已于 2026-04 EOL。
  * Nginx 1.30.7 stable（2026-11-18 安全修复）、1.31.9 mainline（2026-11-18）；1.28 已于 2026-04-14 EOL。
  * Node.js 26 / 24 / 22 为 LTS（20 已于 2026-04 EOL；奇数版本是 Current，不列入选择）；JDK 25 / 21 / 17 为 LTS；
    Maven 3.10.0（2026-09 新稳定线）/ 3.9.16（兼容性最好）；Maven 无 LTS 概念。
  * Composer 2.11.2 stable（需 PHP >= 7.2.5）：固定版本 + SHA256，脚本不自动 self-update。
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
# 阶段 0：采集基础信息 → 权限判定 → 前置条件核对；全部早于 ws_init
# ---------------------------------------------------------------------------
# 先推断动作，使权限判断不依赖后续初始化（--help / --list-versions 已在上面退出）。
if [[ -z $ACTION ]]; then
    # 带了参数但没写动作 → 直接按 install 处理；完全无参数 → 交互向导
    if flag mirror_check || flag mirror_restore; then ACTION=mirror
    elif flag components || flag all || flag domain || [[ -n $(opt preset) ]] \
         || [[ -n $(opt node_version) || -n $(opt jdk_version) || -n $(opt maven_version) || -n $(opt composer_version) || -n $(opt redis_version) || -n $(opt postgresql_version) ]]; then ACTION=install
    else ACTION=menu; fi
fi

# 让阶段 0 的「源码版 Nginx 是否已存在」探测用上 --config 里的自定义前缀。
# 这里只做只读 source（配置文件按约定只允许变量赋值），不建立任何目录。
# 运行时配置也一起加载：阶段 0 要展示 Node.js / JDK / Maven 现状。
if [[ -f $CONFIG_FILE ]]; then
    # shellcheck disable=SC1090
    . "$CONFIG_FILE" 2>/dev/null || true
    _early_cfg_dir=$(dirname "$CONFIG_FILE")
    if [[ -f "$_early_cfg_dir/runtimes.conf" ]]; then
        # shellcheck disable=SC1090
        . "$_early_cfg_dir/runtimes.conf" 2>/dev/null || true
    fi
    if [[ -f "$_early_cfg_dir/local.conf" ]]; then
        # shellcheck disable=SC1090
        . "$_early_cfg_dir/local.conf" 2>/dev/null || true
    fi
fi
# 加载运行时探针模块：阶段 0 的现状体检要用，先于 ws_probe_env / preflight_check。
if [[ -f "$WS_LIB_DIR/runtime.sh" ]]; then
    # shellcheck disable=SC1091
    . "$WS_LIB_DIR/runtime.sh" || true
fi
# Redis 组件模块：阶段 0 的现状体检也要用；顶层只定义函数，先加载安全
if [[ -f "$WS_LIB_DIR/redis.sh" ]]; then
    # shellcheck disable=SC1091
    . "$WS_LIB_DIR/redis.sh" || true
fi
# Memcached 组件模块：阶段 0 的现状体检也要用；顶层只定义函数，先加载安全
if [[ -f "$WS_LIB_DIR/memcached.sh" ]]; then
    # shellcheck disable=SC1091
    . "$WS_LIB_DIR/memcached.sh" || true
fi
# PostgreSQL 组件模块：阶段 0 的现状体检也要用；顶层只定义函数，先加载安全
if [[ -f "$WS_LIB_DIR/postgresql.sh" ]]; then
    # shellcheck disable=SC1091
    . "$WS_LIB_DIR/postgresql.sh" || true
fi

# config 子命令：只读配置工具（show/check/init/get/path）。
# 它不需要 root、不跑阶段 0 体检、不建日志/备份目录，也不进入安装流程。
if [[ $ACTION == config ]]; then
    # `config show --config FILE` 里的 --config 属于 config 子命令参数空间：
    # 必须在加载配置之前解析，否则会先用仓库默认值、再报 override 来源，值/来源自相矛盾。
    _cfg_arg_override=''
    if ((${#CONFIG_ARGS[@]})); then
        _cai=0
        while ((_cai < ${#CONFIG_ARGS[@]})); do
            case ${CONFIG_ARGS[$_cai]} in
                --config) _cfg_arg_override=${CONFIG_ARGS[$((_cai + 1))]:-} ;;
                --config=*) _cfg_arg_override=${CONFIG_ARGS[$_cai]#*=} ;;
            esac
            _cai=$((_cai + 1))
        done
    fi
    [[ -n $_cfg_arg_override ]] && CONFIG_FILE=$_cfg_arg_override
    _cfg_files=("$CONFIG_FILE")
    _cfg_dir=$(dirname "$CONFIG_FILE")
    # 与 ws_init 的解析顺序一致：优先确认副本目录里的同名文件，其次 <name>.local.conf
    _cfg_pick=''
    for _cf in runtimes.conf runtimes.local.conf; do
        [[ -f "$_cfg_dir/$_cf" ]] && _cfg_pick="$_cfg_dir/$_cf"
    done
    [[ -n $_cfg_pick ]] && _cfg_files+=("$_cfg_pick")
    _cfg_pick=''
    for _cf in mirrors.conf mirrors.local.conf; do
        [[ -f "$_cfg_dir/$_cf" ]] && _cfg_pick="$_cfg_dir/$_cf"
    done
    [[ -n $_cfg_pick ]] && _cfg_files+=("$_cfg_pick")
    _cfg_pick=''
    for _cf in notify.conf notify.local.conf; do
        [[ -f "$_cfg_dir/$_cf" ]] && _cfg_pick="$_cfg_dir/$_cf"
    done
    [[ -n $_cfg_pick ]] && _cfg_files+=("$_cfg_pick")
    # local.conf 是可选覆盖层：不需要与 versions.conf 同时存在
    [[ -f "$_cfg_dir/local.conf" ]] && _cfg_files+=("$_cfg_dir/local.conf")
    # 安全基线始终来自仓库配置目录，与 ws_init 保持一致
    [[ -f "$WS_CONFIG_DIR/security.conf" ]] && _cfg_files+=("$WS_CONFIG_DIR/security.conf")
    for _cf in "${_cfg_files[@]}"; do
        if [[ ! -f $_cf ]]; then
            printf '[FAIL] 配置文件不存在：%s\n' "$_cf" >&2
            exit 1
        fi
        # shellcheck disable=SC1090
        . "$_cf" 2>/dev/null || { printf '[FAIL] 配置文件加载失败（语法错误？）：%s\n' "$_cf" >&2; exit 1; }
        WS_LOADED_CONFIGS+=("$_cf")
    done
    ws_apply_cli_sets
    if [[ ! -f "$WS_LIB_DIR/config_cmd.sh" ]]; then
        printf '[FAIL] 缺少模块：%s/config_cmd.sh\n' "$WS_LIB_DIR" >&2
        exit 1
    fi
    # shellcheck disable=SC1091
    . "$WS_LIB_DIR/config_cmd.sh"
    config_cmd_main "${CONFIG_ARGS[@]}"
    exit $?
fi

# status / check 是只读动作：连日志/备份/状态目录都不创建（日志写临时文件）。
# self-update 默认只检查；只有 --apply / -y / --rollback 才写系统。
case $ACTION in
    status|health|check|version-check|slow) WS_READONLY_RUN=1 ;;
    app)
        _ws_app_readonly && WS_READONLY_RUN=1 ;;
    site)
        _ws_site_readonly && WS_READONLY_RUN=1 ;;
    self-update)
        if (( ! ASSUME_YES )) && ! flag self_update_apply && ! flag rollback; then
            WS_READONLY_RUN=1
        fi ;;
esac

# 1) 自动采集（纯只读，不创建任何目录、不产生输出）
ws_probe_env

# 只读动作是否允许普通用户：决定阶段 0 报告里「用户与权限」是 OK 还是 WARN
case $ACTION in
    status|health|check|preflight|version-check) WS_PREFLIGHT_NEED_ROOT=0 ;;
    app)
        if _ws_app_readonly; then
            WS_PREFLIGHT_NEED_ROOT=0
        else
            WS_PREFLIGHT_NEED_ROOT=1
        fi ;;
    site)
        if _ws_site_readonly; then
            WS_PREFLIGHT_NEED_ROOT=0
        else
            WS_PREFLIGHT_NEED_ROOT=1
        fi ;;
    self-update)
        if (( ASSUME_YES )) || flag self_update_apply || flag rollback; then
            WS_PREFLIGHT_NEED_ROOT=1
        else
            WS_PREFLIGHT_NEED_ROOT=0
        fi ;;
    mirror)
        if flag mirror_check && ! flag mirror_restore && [[ -z $(opt mirror) ]]; then
            WS_PREFLIGHT_NEED_ROOT=0
        else
            WS_PREFLIGHT_NEED_ROOT=1
        fi ;;
    *) WS_PREFLIGHT_NEED_ROOT=1 ;;
esac

# 2) 权限判定：普通用户直接中止，不打印启动横幅、不创建日志/备份目录，
#    也不输出「排查日志 / 修复后可重复执行」这类会误导排查方向的收尾话术。
require_root_or_exit() {
    (( EUID == 0 )) && return 0
    case $ACTION in
        status|health|check|preflight|config|version-check) return 0 ;;
        app)
            _ws_app_readonly && return 0 ;;
        site)
            _ws_site_readonly && return 0 ;;
        self-update)
            # 默认 self-update 只检查；--apply / -y / --rollback 才需要 root。
            if (( ! ASSUME_YES )) && ! flag self_update_apply && ! flag rollback; then
                return 0
            fi ;;
        mirror)
            # mirror --mirror-check 是纯只读探测，允许普通用户执行
            if flag mirror_check && ! flag mirror_restore && [[ -z $(opt mirror) ]]; then
                return 0
            fi ;;
    esac
    local cmd="sudo bash ${SCRIPT_DIR}/webstack.sh"
    if (( ${#WS_ARGV[@]} )); then cmd="$cmd ${WS_ARGV[*]}"; fi
    printf '%s\n' \
        "[FAIL] 权限不足：当前用户 ${WS_ENV_USER:-?}（uid=${WS_ENV_UID:-$EUID}, gid=${WS_ENV_GID:-?}, ${WS_ENV_SUDO:-unknown}），动作 $ACTION 需要 root，脚本已中止，未对系统做任何变更。" \
        "       请改用 root 运行：$cmd" \
        '       只读动作无需 root：bash webstack.sh status | health | check | preflight | version-check | app list | site list | self-update | --list-versions' >&2
    exit 1
}
require_root_or_exit

# 无参数 / menu：先选动作，再按动作决定是否跑安装向导体检。
# 卸载不跑安装向导体检（环境残缺时仍要能卸）；安装 / 升级照常体检。
# 交互式进入时记下标记，动作执行完后重新启动自己回到主菜单。
if [[ $ACTION == menu ]]; then
    if [[ -t 0 && -t 2 ]] && (( ! ASSUME_YES )); then
        WS_MENU_LOOP=1
    fi
    menu_choose_action
fi

# 3) 前置条件核对。硬性不满足 → 退出码 3 终止，绝不进入阶段 1 / 2。
#    只有交互向导在体检报告后设置暂停点与提醒确认；命令行动作只报告不打断，
#    最后的清单确认仍是它们的取消入口。
case $ACTION in
    preflight)
        preflight_check report-only
        exit 0 ;;
    menu)
        WS_PREFLIGHT_INTERACTIVE=1
        preflight_check normal ;;
    install|vhost|https|renew|backup|mirror|check|upgrade|db-upgrade)
        WS_PREFLIGHT_INTERACTIVE=0
        preflight_check quiet ;;
esac

# ---------------------------------------------------------------------------
# 初始化（交互向导延迟创建运行目录，直到阶段 3 确认清单之后）
# ---------------------------------------------------------------------------
[[ $ACTION == menu ]] && WS_DEFER_DIRS=1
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

# 配置文件里的 root 密码先存一份：向导里可以「改回沿用配置」，
# 若已按 auto 清空过 DB_ROOT_PASSWORD，就再也回不到配置值了。
WS_DB_PASSWORD_CONF=${DB_ROOT_PASSWORD:-}

# 加载功能模块（顶层仅定义函数，无副作用）
for m in components runtime version_pin jdk_security php_security composer redis memcached postgresql fail2ban notify nginx php db backup health sysbaseline app vhost https uninstall upgrade version_check migrations selfupdate slow; do
    [[ -f "$WS_LIB_DIR/$m.sh" ]] || die "缺少模块：$WS_LIB_DIR/$m.sh"
    # shellcheck disable=SC1091
    . "$WS_LIB_DIR/$m.sh" || die "加载模块失败：$m.sh"
done

# 上一次 skip-grant-tables 兜底被中断会留下免密配置，实例会一直不校验密码。
# 写操作在模块加载后立刻清理并重启；只读动作 / dry-run 只告警。
if declare -F db_skip_grant_residual_sweep >/dev/null 2>&1; then
    if (( EUID == 0 )) && [[ ${WS_READONLY_RUN:-0} -eq 0 && ${DRY_RUN:-0} -eq 0 ]]; then
        db_skip_grant_residual_sweep || true
    else
        db_skip_grant_residual_sweep --warn-only || true
    fi
fi

# 注册内置组件（Nginx / PHP / MariaDB / MySQL）、运行时（Node.js / JDK / Maven）与 Redis。
# 注册表让「安装清单 → 进度预算 → 安装循环 → 完成汇总 → 卸载」不再按组件名写死，
# 以后再新增组件只需注册一个描述符（见 lib/components.sh）。
if declare -F component_register_builtin >/dev/null 2>&1; then
    component_register_builtin
fi
if declare -F runtime_register_components >/dev/null 2>&1; then
    runtime_register_components
fi
if declare -F composer_register_components >/dev/null 2>&1; then
    composer_register_components
fi
if declare -F redis_register_components >/dev/null 2>&1; then
    redis_register_components
fi
if declare -F memcached_register_components >/dev/null 2>&1; then
    memcached_register_components
fi
if declare -F postgresql_register_components >/dev/null 2>&1; then
    postgresql_register_components
fi
if declare -F fail2ban_register_components >/dev/null 2>&1; then
    fail2ban_register_components
fi

# ---------------------------------------------------------------------------
# 交互向导的全部实现已拆到 lib/wizard.sh（阶段 1 / 2）与 lib/preflight.sh
# （阶段 0）；本文件只保留「二次保险」式的权限兜底与阶段 3 的清单复核。
# ---------------------------------------------------------------------------
# 正常流程已在 ws_init 之前由 require_root_or_exit 拦下非 root；保留此处，
# 防止将来新增调用路径绕过前置检查。
require_root_for_install() { require_root_or_exit; }

# ---------------------------------------------------------------------------
# 计划与执行
# ---------------------------------------------------------------------------
validate_choice() {
    # 版本清单按空格分隔；显式固定 IFS，防止调用方的 local IFS=',' 沿动态作用域
    # 传进来，把 "1.30.7 1.31.9" 当成一个词而误报「不在允许清单内」。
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
    local mode https_intent=0 idle='' k rw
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
    # 伪静态：归一化后写回 OPT，留给 vhost_add；静态站点只接受 none
    if [[ -n $(opt rewrite) ]]; then
        if ! rw=$(vhost_rewrite_normalize "$(opt rewrite)"); then
            die "未知伪静态规则：$(opt rewrite)（可选：$(vhost_rewrite_choices)）"
        fi
        OPT[rewrite]=$rw
        if flag no_php && [[ $rw != none ]]; then
            die "--no-php（纯静态站点）不能配合 --rewrite $rw：请改用 --rewrite none 或去掉 --no-php"
        fi
        case $ACTION in
            install|vhost|menu|'') ;;
            *) log_warn "--rewrite 只在 install / vhost 动作下生效，本次忽略" ;;
        esac
    fi
    # 冗余 / 覆盖提示（不阻断执行）
    if flag all && [[ -n $(opt components) ]]; then
        log_warn '同时给出 --all 与 --with：--all 会覆盖 --with 的组件清单'
    fi
    if [[ -n $(opt web_root) && -z $(opt domain) ]]; then
        log_warn '指定了 --root 但没有 --domain，该选项本次不会生效'
    fi
    if [[ -n $(opt rewrite) && -z $(opt domain) ]]; then
        log_warn '指定了 --rewrite 但没有 --domain，该选项本次不会生效'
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
        if [[ $comp_db == mysql ]] && declare -F db_mysql_apt_arch_blocked >/dev/null 2>&1 \
           && db_mysql_apt_arch_blocked; then
            die 'MySQL 官方 apt 仓库没有 arm64 包，本机无法用 --with mysql 的 apt 流程安装：请把组件清单里的 mysql 换成 mariadb（向导第 3 项 MariaDB LTS），或自备 arm64 MySQL 源 / tar 包后再试'
        fi
        # root 密码在动系统之前先校验：空值 / 太短 / 含换行都当场拦下
        db_password_plan_check
    elif (( explicit_db )) && [[ $(opt db) != none ]]; then
        log_warn "组件清单里没有数据库，--db $(opt db) 本次不会触发安装"
    fi
    if [[ -z $comp_db ]] && { flag db_root_password || [[ -n $(opt db_pw_mode) ]]; }; then
        log_warn '本次不安装数据库，因此 --db-root-password 不会生效'
    fi

    # 依赖：站点 / HTTPS
    if flag https && [[ -z $(opt domain) ]]; then
        die '启用 HTTPS 必须提供 --domain（或在交互向导里填写域名）'
    fi
    # --root 危险路径在清单展示之前就拦（dry-run 同样拦，避免「预演通过、实装翻车」）
    if [[ -n $(opt domain) ]] && declare -F ws_guard_site_root >/dev/null 2>&1; then
        local _site_root
        _site_root=$(opt web_root "${WEB_ROOT_BASE}/$(opt domain)")
        ws_guard_site_root "$_site_root" "${WEB_ROOT_BASE:-}" \
            || die "站点根目录不安全：$_site_root（--root 请指向 /data/wwwroot 这类专用目录）"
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

    # 提示：--node-version / --jdk-version / --maven-version 只在对应组件入选时生效
    if declare -F runtime_ids >/dev/null 2>&1; then
        local rid rvopt rv
        for rid in $(runtime_ids); do
            rvopt=$(runtime_arg_name "$rid" 2>/dev/null || printf '%s_version' "$rid")
            rv=$(opt "$rvopt")
            [[ -n $rv ]] || continue
            list_contains "$comps" "$rid" && continue
            log_warn "组件清单里没有 $rid，--${rvopt//_/-} $rv 本次不会生效"
        done
    fi
    return 0
}

show_plan() {
    local comps=$1 dbtype=${2:-} dbver=${3:-} net_label='国际 / 海外' db_label
    local site_label cert_label domain a nginx_label php_label rewrite_label
    local want_db_type want_db_ver plan_php_branch plan_php_label
    case ${MIRROR_PROFILE:-off} in
        cn|china|on|yes|custom) net_label='国内' ;;
        auto)                   net_label='自动判断（安装时按上游延迟决定）' ;;
    esac
    want_db_type=${dbtype:-$(opt db "$DB_DEFAULT")}
    want_db_ver=${dbver:-$(opt db_version)}
    [[ -n $want_db_ver ]] || want_db_ver=$([[ $want_db_type == mysql ]] && printf '%s' "$MYSQL_VERSION_DEFAULT" || printf '%s' "$MARIADB_VERSION_DEFAULT")
    want_db_ver=$(version_branch "$want_db_ver")
    db_label="$want_db_type $want_db_ver"
    # 组件清单里没有数据库时，不要把默认版本显示成「将要安装」
    if [[ $want_db_type == none ]] || \
       { ! list_contains "$comps" mysql && ! list_contains "$comps" mariadb && ! flag all; }; then
        db_label='不安装'
    fi
    plan_php_branch=$(version_branch "$(opt php_version "$PHP_VERSION_DEFAULT")")
    plan_php_label=$plan_php_branch
    if [[ ${PHP_VERSION_POLICY:-branch} == pin ]]; then
        plan_php_label=$(opt php_version "$PHP_VERSION_DEFAULT")
    fi
    if [[ $(opt nginx_method "${NGINX_METHOD:-source}") == repo ]]; then
        nginx_label="$(opt nginx_version "$NGINX_VERSION_DEFAULT")（仓库二进制 $(nginx_pkg)，精确锁定）"
    else
        nginx_label="$(opt nginx_version "$NGINX_VERSION_DEFAULT")（源码编译 → $NGINX_PREFIX）"
    fi
    php_label="$plan_php_label  缓存=$(opt php_cache "$PHP_CACHE_DEFAULT")  扩展=$(opt php_ext "$PHP_EXT_DEFAULT")"
    if ! list_contains "$comps" nginx && ! flag all; then
        if [[ -x $NGINX_BIN ]] || command -v nginx >/dev/null 2>&1; then
            nginx_label='不安装（沿用本机已有 Nginx）'
        else
            nginx_label='不安装'
        fi
    fi
    if ! list_contains "$comps" php && ! flag all; then
        if flag need_vhost && flag no_php; then
            php_label='不安装（站点按纯静态创建）'
        elif [[ -n ${WS_ENV_PHP_FPM:-} ]]; then
            php_label="不安装（沿用本机已有 PHP-FPM ${WS_ENV_PHP_FPM// /、}）"
        else
            php_label='不安装'
        fi
    fi

    # 处置动作：本机现状（阶段 0 采集）→ 这次会新装 / 跳过 / 升级 / 冲突
    if list_contains "$comps" nginx || flag all; then
        if [[ -n ${WS_ENV_NGINX_VER:-} ]]; then
            if [[ $WS_ENV_NGINX_VER == "$(opt nginx_version "$NGINX_VERSION_DEFAULT")" ]]; then
                nginx_label="$nginx_label  →  已装同版本（跳过编译，仅校验配置）"
            else
                nginx_label="$nginx_label  →  升级：本机已有 $WS_ENV_NGINX_VER"
            fi
        else
            nginx_label="$nginx_label  →  新装"
        fi
    fi
    if list_contains "$comps" php || flag all; then
        if state_has "php-${plan_php_branch}"; then
            php_label="$php_label  →  已就绪（重跑只补缓存 / 扩展）"
        elif [[ ${WS_ENV_PHP_FPM:-} == *"$plan_php_branch"* ]]; then
            php_label="$php_label  →  本机已有 $plan_php_branch FPM（补齐缓存 / 扩展并接管配置）"
        else
            php_label="$php_label  →  新装"
        fi
    fi
    if [[ $db_label != '不安装' ]]; then
        # 沿用本机实例时，现状版本以服务端二进制为准；拿不到就不猜，避免把目标版本当现状。
        local _db_cur_ver=${WS_ENV_DB_VER:-}
        if [[ -z $_db_cur_ver && ${WS_ENV_DB_SERVER:-no} == yes ]]; then
            _db_cur_ver=$(db_server_binary_version "${WS_ENV_DB_TYPE:-}" 2>/dev/null || printf '')
            _db_cur_ver=$(version_branch "$_db_cur_ver")
            [[ -n $_db_cur_ver ]] && WS_ENV_DB_VER=$_db_cur_ver
        fi
        db_label="$db_label  →  $(db_plan_action "$want_db_type" "$want_db_ver" \
            "${WS_ENV_DB_TYPE:-}" "$_db_cur_ver" "${WS_ENV_DB_SERVER:-no}" "${WS_ENV_DB_CLIENT:-no}")"
    fi

    # 运行时组件（Node.js / JDK / Maven）：按注册表逐项展示版本与处置动作，
    # 新增运行时不需要再改这里（只在 lib/runtime.sh 注册即可）。
    local -a rt_lines=()
    if declare -F runtime_ids >/dev/null 2>&1; then
        local rid rvopt rver rstate rlabel
        for rid in $(runtime_ids); do
            list_contains "$comps" "$rid" || continue
            rvopt=$(runtime_arg_name "$rid" 2>/dev/null || printf '%s_version' "$rid")
            rlabel=$(component_label "$rid" 2>/dev/null || printf '%s' "$rid")
            rver=$(opt "$rvopt" "$(component_default_version "$rid" 2>/dev/null || printf '')")
            rstate='新装'
            if declare -F runtime_present >/dev/null 2>&1 && runtime_present "$rid" 2>/dev/null; then
                local rcur; rcur=$(runtime_detect "$rid" 2>/dev/null || printf '')
                if [[ -n $rcur ]] && { [[ $rcur == "$rver" ]] || { [[ $rver =~ ^[0-9]+$ ]] && [[ ${rcur%%.*} == "$rver" ]]; }; }; then
                    rstate="已装（主版本匹配：$rcur，跳过下载）"
                elif [[ -n $rcur ]]; then
                    rstate="升级：本机已有 $rcur"
                else
                    rstate='本机已存在（保留并校验）'
                fi
            fi
            rt_lines+=("$(printf '%-10s: %s  →  %s' "$rlabel" "$rver" "$rstate")")
        done
    fi

    domain=$(opt domain)
    site_label='（不创建）'
    if [[ -n $domain ]]; then
        if flag no_php; then
            site_label="$domain  纯静态站点（不生成 PHP-FPM pool）  根目录=$(opt web_root "${WEB_ROOT_BASE}/$domain")"
        else
            rewrite_label=$(vhost_rewrite_normalize "$(opt rewrite "$(vhost_rewrite_default)")") \
                || rewrite_label=$(vhost_rewrite_default)
            site_label="$domain  PHP 站点（独立 pool=$(opt php_pool yes)，伪静态=$rewrite_label）  根目录=$(opt web_root "${WEB_ROOT_BASE}/$domain")"
        fi
    fi

    cert_label='否'
    if flag https; then
        cert_label="是  验证=$(opt issue_mode "$ACME_ISSUE_MODE")  邮箱=$(opt email '未填')"
        [[ -n $(opt dns_plugin) ]] && cert_label="$cert_label  DNS 插件=$(opt dns_plugin)"
        cert_label="$cert_label  www=$(flag no_www && printf '否' || printf '是')  HSTS=$(flag hsts && printf '是' || printf '否')"
        flag wildcard && cert_label="$cert_label  泛域名=是"
    fi

    # 向导模式：清单本身就是阶段 3，确认前明确告知「零变更」
    if [[ ${WS_MENU_MODE:-0} -eq 1 ]]; then
        menu_phase 3 '安装清单复核与确认'
        menu_note '以下是本次全部选择；确认之前未安装组件、未修改配置、未创建运行时目录。'
        menu_note '确认方式：y=确认安装 / e=返回阶段 2 修改 / n 或 q=零变更取消。'
    fi
    # 清单是给人看的提示信息，统一写 stderr（stdout 只留给函数返回值）
    printf '\n========== 安装清单 ==========\n' >&2
    printf '  网络环境  : %s\n' "$net_label（镜像档位 ${MIRROR_PROFILE:-off} / 供应商 ${MIRROR_PROVIDER:-auto} / 改系统源 ${MIRROR_OS_REPOS:-yes}）" >&2
    printf '  安装路径  : Nginx=%s  主配置=%s\n' "$NGINX_PREFIX" "$NGINX_CONF" >&2
    printf '  目录/身份 : 站点根=%s  日志=%s  备份=%s  运行=%s:%s\n' \
        "$WEB_ROOT_BASE" "$LOG_DIR" "$BACKUP_ROOT" "$RUN_USER" "$RUN_GROUP" >&2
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
    # root 密码只显示策略，绝不在清单里回显明文
    if [[ $db_label != '不安装' ]]; then
        printf '  root 密码 : %s\n' "$(db_password_label)" >&2
    fi
    if ((${#rt_lines[@]})); then
        local rl
        for rl in "${rt_lines[@]}"; do printf '  运行时    : %s\n' "$rl" >&2; done
        printf '  运行时根  : %s（/usr/local/<id>/current；环境脚本写 %s）\n' \
            "${RUNTIME_PREFIX:-/usr/local}" "${RUNTIME_PROFILE_DIR:-/etc/profile.d}" >&2
    fi
    if list_contains "$comps" composer; then
        local cver cstate ccur
        cver=$(opt composer_version "${COMPOSER_VERSION:-}")
        cstate='新装'
        if declare -F composer_present >/dev/null 2>&1 && composer_present; then
            ccur=$(composer_installed_version 2>/dev/null || printf '')
            if composer_managed; then
                if [[ -n $ccur && $ccur == "$cver" ]]; then
                    cstate="已装（$ccur，跳过下载）"
                else
                    cstate="升级：本机已有 ${ccur:-未知版本}"
                fi
            else
                cstate="本机已有 ${ccur:-未知版本}（非本脚本托管，保留）"
            fi
        fi
        printf '  Composer  : %s  →  %s\n' "$cver" "$cstate" >&2
    fi
    if list_contains "$comps" redis; then
        local redis_ver redis_full redis_state redis_cur
        redis_ver=$(opt redis_version "$REDIS_VERSION_DEFAULT")
        redis_full=$(redis_resolve_version "$redis_ver")
        if [[ $redis_ver == auto ]]; then
            redis_state='新装（发行版仓库，版本自动）'
            if redis_present 2>/dev/null; then
                redis_cur=$(redis_version_installed 2>/dev/null || printf '已安装')
                redis_state="沿用本机已有 Redis ${redis_cur}（不改发行版配置）"
            fi
            printf '  Redis     : %s  →  %s\n' "$redis_ver" "$redis_state" >&2
        else
            redis_cur=''
            redis_source_mode 2>/dev/null && redis_cur=$(redis_source_version)
            if [[ -n $redis_cur && $redis_cur == "$redis_full" ]]; then
                redis_state="已装源码版 ${redis_full}（跳过编译）"
            elif [[ -n $redis_cur ]]; then
                redis_state="源码升级：${redis_cur} → ${redis_full}（旧目录保留）"
            else
                redis_state="新装（源码编译 → ${REDIS_SOURCE_PREFIX%/}/${redis_full}，独立服务 ${REDIS_SOURCE_SERVICE}）"
            fi
            if declare -F ws_port_owner >/dev/null 2>&1; then
                local _rport _rowner
                _rport=$(redis_config_value port "${REDIS_PORT:-6379}")
                _rowner=$(ws_port_owner "$_rport" 2>/dev/null || printf '')
                if [[ -n $_rowner ]]; then
                    redis_state="$redis_state；WARN 端口 ${_rport} 当前被占用（${_rowner}），实装会要求先停用发行版 Redis"
                fi
            fi
            printf '  Redis     : %s（大版本 %s → 源码 %s）  →  %s\n' "$redis_ver" "$redis_ver" "$redis_full" "$redis_state" >&2
        fi
    fi
    if list_contains "$comps" memcached; then
        local mc_state mc_ver
        if memcached_present 2>/dev/null; then
            mc_ver=$(memcached_installed_version 2>/dev/null || printf '已安装')
            if memcached_managed 2>/dev/null; then
                mc_state="${mc_ver}（已托管，将更新 drop-in）"
            else
                mc_state="${mc_ver}（本机已有，保留配置不接管）"
            fi
        else
            mc_state='新装（发行版仓库，写托管 drop-in）'
        fi
        printf '  Memcached : %s  →  %s:%s（内存 %s MB）\n' \
            "$mc_state" "${MEMCACHED_BIND_ADDRESS:-127.0.0.1}" "${MEMCACHED_PORT:-11211}" \
            "${MEMCACHED_MEMORY_MB:-64}" >&2
    fi
    if list_contains "$comps" postgresql; then
        local pg_state pg_ver pg_req
        pg_req=$(postgresql_requested_version "$(opt postgresql_version "${POSTGRESQL_VERSION:-auto}")" 2>/dev/null || true)
        if postgresql_present 2>/dev/null; then
            pg_ver=$(postgresql_installed_version 2>/dev/null || printf '已安装')
            if postgresql_managed 2>/dev/null; then
                pg_state="${pg_ver}（已托管，将更新监听配置并重启）"
            else
                pg_state="${pg_ver}（本机已有，保留配置不接管）"
            fi
        elif [[ -n $pg_req ]]; then
            pg_state="新装 PostgreSQL ${pg_req}（发行版无版本化包时启用 PGDG；RHEL 系首次初始化数据目录）"
        else
            pg_state='新装（发行版仓库；RHEL 系首次初始化数据目录）'
        fi
        printf '  PostgreSQL: %s  →  %s:%s（仅回环；不改 pg_hba.conf）\n' \
            "$pg_state" "${POSTGRESQL_BIND_ADDRESS:-127.0.0.1}" "${POSTGRESQL_PORT:-5432}" >&2
    fi
    if list_contains "$comps" fail2ban; then
        local fb_state fb_jails fb_enable
        fb_enable=${FAIL2BAN_ENABLE:-no}
        [[ -n $(opt fail2ban_enable) ]] && fb_enable=$(opt fail2ban_enable)
        fb_jails=$(fail2ban_active_jails 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
        if fail2ban_present 2>/dev/null; then
            fb_state="$(fail2ban_installed_version 2>/dev/null || printf '已安装')（已安装）"
        else
            fb_state='新装（发行版仓库）'
        fi
        printf '  fail2ban  : %s  →  %s；服务启用=%s；jail=%s\n' \
            "$fb_state" "$(fail2ban_jail_file)" "$fb_enable" "${fb_jails:-无}" >&2
    fi
    if [[ -n $(opt preset) ]]; then
        printf '  预设      : %s\n' "$(opt preset)" >&2
    fi
    printf '  站点      : %s\n' "$site_label" >&2
    printf '  HTTPS     : %s\n' "$cert_label" >&2
    printf '  高级      : %s\n' "强制覆盖=$([[ $FORCE -eq 1 ]] && printf '是' || printf '否')  dry-run=$([[ $DRY_RUN -eq 1 ]] && printf '是' || printf '否')" >&2
    printf '==============================\n\n' >&2
    return 0
}

# 生成清单所需的计算独立成函数：阶段 3 输入 e 返回阶段 2 修改后，
# 必须重新解析组件、重新推断数据库类型与版本，不能沿用旧值。
# 组件名不再写死：注册表里注册过的 id（见 lib/components.sh / lib/runtime.sh）都能写进
# --with / --preset，未注册的名字才会报错。
plan_compute() {
    local raw token normalized="" preset pvar pval
    raw=$(opt components)
    preset=$(opt preset)
    if flag all; then
        if [[ -n $preset ]]; then
            log_warn '同时给出 --all 与 --preset：--all 覆盖预设'
            unset 'OPT[preset]'      # 清单里别再显示一个没被采用的预设名
        fi
        raw="$DEFAULT_COMPONENTS"
    elif [[ -n $preset ]]; then
        preset=$(printf '%s' "$preset" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
        if ! list_contains "${PRESET_CHOICES:-}" "$preset"; then
            die "未知预设：$preset（可用：${PRESET_CHOICES:-none}，可在 versions.conf 里扩展 PRESET_*）"
        fi
        pvar="PRESET_$(printf '%s' "$preset" | tr '[:lower:]' '[:upper:]')"
        pval=${!pvar-}
        if [[ -z $pval ]]; then
            die "预设 $preset 没有定义组件组合（config/versions.conf 缺少 $pvar）"
        fi
        if [[ -n $raw ]]; then
            log_warn "同时给出 --with 与 --preset：--with 优先（预设 $preset 未套用）"
            unset 'OPT[preset]'
        else
            raw=$pval
            log_info "套用预设 $preset：$pval"
        fi
    fi

    # 支持 --with php8.4 这类把版本写在组件名里的写法
    local IFS=', '
    for token in $raw; do
        token=$(printf '%s' "$token" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
        [[ -z $token ]] && continue
        case $token in
            php[0-9]*)
                OPT[php_version]=$(version_branch "${token#php}")
                normalized="$normalized php" ;;
            nginx|php|mysql|mariadb|none)
                normalized="$normalized $token" ;;
            *)
                # 注册表是唯一事实来源：Node.js / JDK / Maven 等新组件注册后即可使用。
                if declare -F component_exists >/dev/null 2>&1 && component_exists "$token"; then
                    normalized="$normalized $token"
                else
                    die "未知组件：$token（可用：$(component_available_names)）"
                fi ;;
        esac
    done
    IFS=$' \t\n'                   # 恢复默认，后续 list_contains 按空格分词
    WS_PLAN_COMPS=$(normalize_list "$normalized")
    ws_expand_component_deps
    # --db-root-password - 先换成真实密码，再进关系校验（否则 "-" 会被当成过短的密码）
    db_password_prompt_if_dash
    validate_install_relations "$WS_PLAN_COMPS"
    # 密码策略落到 DB_ROOT_PASSWORD：向导/命令行优先，其次 versions.conf
    db_password_apply_opt

    WS_PLAN_NGVER=$(opt nginx_version "$NGINX_VERSION_DEFAULT")
    # 版本默认值可能来自自定义的 versions.conf，同样按分支号兜底
    WS_PLAN_PHPVER=$(opt php_version "$PHP_VERSION_DEFAULT")
    if [[ ${PHP_VERSION_POLICY:-branch} != pin ]]; then
        WS_PLAN_PHPVER=$(version_branch "$WS_PLAN_PHPVER")
    fi
    WS_PLAN_DBTYPE=$(opt db "$DB_DEFAULT")
    WS_PLAN_DBVER=$(opt db_version)
    if [[ -z $WS_PLAN_DBVER ]]; then
        if [[ $WS_PLAN_DBTYPE == mysql ]]; then WS_PLAN_DBVER=$MYSQL_VERSION_DEFAULT
        else WS_PLAN_DBVER=$MARIADB_VERSION_DEFAULT; fi
    fi
    WS_PLAN_DBVER=$(version_branch "$WS_PLAN_DBVER")
    # 向导里对 fail2ban 的启用选择直接落到本次运行；未选择时沿用 versions.conf。
    case $(opt fail2ban_enable) in
        yes|no) FAIL2BAN_ENABLE=$(opt fail2ban_enable) ;;
    esac
    return 0
}

# 注册表里的全部组件名（给「未知组件」错误提示用）
component_available_names() {
    if declare -F component_ids >/dev/null 2>&1; then
        printf '%s' "$(component_ids | tr '\n' ' ' | sed 's/ $//')"
    else
        printf 'nginx php mysql mariadb'
    fi
}

# 自动补齐组件依赖（目前最典型的是 Maven 需要 JDK）：与向导里的「自动补齐」语义一致，
# 在清单里明确告警，不静默改用户的选择。
ws_expand_component_deps() {
    declare -F component_ids >/dev/null 2>&1 || return 0
    local id dep dlabel add=0
    for id in $(component_selected_ids "$WS_PLAN_COMPS"); do
        for dep in $(component_deps "$id" 2>/dev/null); do
            list_contains "$WS_PLAN_COMPS" "$dep" && continue
            # 本机已有可用运行时（或 java 命令）时不重复安装
            case $dep in
                jdk)
                    if declare -F runtime_present >/dev/null 2>&1 && runtime_present jdk 2>/dev/null; then continue; fi
                    command -v java >/dev/null 2>&1 && continue ;;
                node|maven)
                    if declare -F runtime_present >/dev/null 2>&1 && runtime_present "$dep" 2>/dev/null; then continue; fi ;;
                php)
                    command -v php >/dev/null 2>&1 && continue ;;
            esac
            dlabel=$(component_label "$dep" 2>/dev/null || printf '%s' "$dep")
            WS_PLAN_COMPS=$(normalize_list "$WS_PLAN_COMPS $dep")
            log_warn "组件 $(component_label "$id" 2>/dev/null || printf '%s' "$id") 依赖 $dlabel：已自动补齐 $dep（可加 --with ... 显式选择版本）"
            add=1
        done
    done
    return 0
}

plan_validate_versions() {
    validate_choice 'Nginx 版本'   "$WS_PLAN_NGVER" "$NGINX_VERSION_CHOICES"
    local nmethod npolicy
    nmethod=$(opt nginx_method "${NGINX_METHOD:-source}")
    validate_choice 'Nginx 安装方式' "$nmethod" 'source repo'
    if [[ $nmethod == repo ]]; then
        pin_is_full_version "$WS_PLAN_NGVER" \
            || die "Nginx repo 模式需要完整补丁版本号（如 1.30.7），当前：$WS_PLAN_NGVER"
        npolicy=${NGINX_VERSION_POLICY:-pin}
        validate_choice 'Nginx 版本策略' "$npolicy" 'branch pin'
    fi
    if [[ ${PHP_VERSION_POLICY:-branch} == pin ]]; then
        pin_is_full_version "$WS_PLAN_PHPVER" \
            || die "PHP pin 策略需要完整补丁版本号（如 8.4.14），当前：$WS_PLAN_PHPVER"
        validate_choice 'PHP 版本分支' "$(version_branch "$WS_PLAN_PHPVER")" "$PHP_VERSION_CHOICES"
    else
        validate_choice 'PHP 版本'     "$WS_PLAN_PHPVER" "$PHP_VERSION_CHOICES"
    fi
    validate_choice '数据库类型'   "$WS_PLAN_DBTYPE" "$DB_CHOICES"
    if [[ $WS_PLAN_DBTYPE == mysql ]]; then
        validate_choice 'MySQL 版本' "$WS_PLAN_DBVER" "$MYSQL_VERSION_CHOICES"
    elif [[ $WS_PLAN_DBTYPE == mariadb ]]; then
        validate_choice 'MariaDB 版本' "$WS_PLAN_DBVER" "$MARIADB_VERSION_CHOICES"
    fi
    # 运行时版本：只校验本次真正入选的组件，避免「没装 Node 却报 Node 版本非法」
    if declare -F runtime_ids >/dev/null 2>&1; then
        local rid rvopt rver rchoices rlabel rpolicy_key rpolicy
        for rid in $(runtime_ids); do
            list_contains "$WS_PLAN_COMPS" "$rid" || continue
            rvopt=$(runtime_arg_name "$rid" 2>/dev/null || printf '%s_version' "$rid")
            rver=$(opt "$rvopt" "$(component_default_version "$rid" 2>/dev/null || printf '')")
            rchoices=$(component_choices "$rid" 2>/dev/null || printf '')
            rlabel=$(component_label "$rid" 2>/dev/null || printf '%s' "$rid")
            rpolicy_key="$(printf '%s' "$rid" | tr '[:lower:]' '[:upper:]')_VERSION_POLICY"
            rpolicy=${!rpolicy_key:-branch}
            if [[ $rpolicy == pin ]]; then
                pin_is_full_version "$rver" \
                    || die "$rlabel pin 策略需要完整版本号（当前：$rver）"
                if [[ $rid == node || $rid == jdk ]]; then
                    validate_choice "$rlabel 版本分支" "$(version_branch "$rver")" "$rchoices"
                else
                    validate_choice "$rlabel 版本" "$rver" "$rchoices"
                fi
            elif [[ $rid != maven ]] && pin_is_full_version "$rver"; then
                die "$rlabel $rver 是完整版本；持续锁定需要 ${rpolicy_key}=pin（或改用主版本）"
            else
                validate_choice "$rlabel 版本" "$rver" "$rchoices"
            fi
        done
    fi
    if list_contains "$WS_PLAN_COMPS" redis; then
        validate_choice 'Redis 版本' "$(opt redis_version "$REDIS_VERSION_DEFAULT")" "$REDIS_VERSION_CHOICES"
    fi
    if list_contains "$WS_PLAN_COMPS" composer; then
        local cver csha
        cver=$(opt composer_version "${COMPOSER_VERSION:-}")
        validate_choice 'Composer 版本' "$cver" "${COMPOSER_VERSION_CHOICES:-}"
        csha=$(_composer_expected_sha "$cver" 2>/dev/null || printf '')
        if [[ -z $csha ]]; then
            log_warn "Composer ${cver} 没有固定 SHA256：请在 versions.conf 配置 COMPOSER_SHA256，安装会中止"
        elif [[ ! $csha =~ ^[0-9a-fA-F]{64}$ ]]; then
            log_warn "COMPOSER_SHA256 格式无效（需要 64 位十六进制）：安装会中止"
        fi
    fi
    if list_contains "$WS_PLAN_COMPS" memcached; then
        if declare -F memcached_validate_config >/dev/null 2>&1; then
            memcached_validate_config || die 'Memcached 配置无效：请按上方告警修正 versions.conf 后重跑'
        fi
    fi
    if list_contains "$WS_PLAN_COMPS" postgresql; then
        validate_choice 'PostgreSQL 版本' "$(opt postgresql_version "${POSTGRESQL_VERSION:-auto}")" "${POSTGRESQL_VERSION_CHOICES:-auto}"
        if declare -F postgresql_validate_config >/dev/null 2>&1; then
            postgresql_validate_config || die 'PostgreSQL 配置无效：请按上方告警修正 versions.conf 后重跑'
        fi
    fi
    if list_contains "$WS_PLAN_COMPS" fail2ban; then
        if declare -F fail2ban_validate_config >/dev/null 2>&1; then
            fail2ban_validate_config || die 'fail2ban 配置无效：请按上方告警修正 versions.conf 后重跑'
        fi
    fi
    case $(version_branch "$WS_PLAN_PHPVER") in
        8.2) log_warn 'PHP 8.2 仅安全修复，2026-12-31 EOL：短期可用，生产建议 8.4 / 8.5' ;;
        8.3) log_warn 'PHP 8.3 已进入仅安全维护（EOL 2027-12-31）：新项目建议 8.4 / 8.5' ;;
        8.1) log_warn 'PHP 8.1 已 EOL：生产请升级到 8.4 / 8.5' ;;
    esac
    if declare -F runtime_ids >/dev/null 2>&1; then
        local _rid _rvo _rv
        for _rid in $(runtime_ids); do
            list_contains "$WS_PLAN_COMPS" "$_rid" || continue
            _rvo=$(runtime_arg_name "$_rid" 2>/dev/null || printf '%s_version' "$_rid")
            _rv=$(opt "$_rvo" "$(component_default_version "$_rid" 2>/dev/null || printf '')")
        done
    fi
    if [[ -n ${NGINX_MAINLINE:-} && $WS_PLAN_NGVER == "$NGINX_MAINLINE" ]]; then
        log_warn "Nginx $WS_PLAN_NGVER 是 mainline（开发分支），生产建议 ${NGINX_VERSION_DEFAULT:-stable}"
    fi
    return 0
}

do_install() {
    require_root_for_install        # 命令行 install 走这里；menu 已在交互前检查过
    validate_option_relations      # 向导已填完 / 命令行已解析完，此刻校验选项关系
    plan_compute

    local ans def=n
    # 清单已经完整展示过：交互向导里回车=确认安装（取消仍需显式输入 n/q），
    # 避免用户看完清单顺手回车却把整个安装取消。
    [[ ${WS_MENU_MODE:-0} -eq 1 ]] && def=y
    (( ASSUME_YES )) && def=y
    while :; do
        validate_option_relations  # 返回阶段 2 修改后重新校验一次
        plan_validate_versions
        show_plan "$WS_PLAN_COMPS" "$WS_PLAN_DBTYPE" "$WS_PLAN_DBVER"
        if [[ ${WS_MENU_MODE:-0} -eq 1 ]]; then
            ans=$(ask 'y 确认安装 / e 返回阶段 2 修改 / n 或 q 取消' "$def")
            case ${ans,,} in
                y|yes|确认)
                    log_step '阶段 3 已确认：开始安装（此后的每一步才会真正写入系统）'
                    break ;;
                e|edit|修改)
                    log_info '返回阶段 2：可继续修改组件清单，完成后再次生成清单'
                    component_catalog
                    plan_compute
                    continue ;;
                *) ws_cancel ;;
            esac
        else
            confirm '确认开始执行？' || { log_info '已取消，未对系统做任何变更'; ws_cancel; }
            break
        fi
    done

    # 确认之后、第一次写系统之前拿安装锁：两个 install 同时跑会互相覆盖
    # /etc/nginx、FPM pool 与状态目录，最后的赢家可能写到一半的配置。
    ws_acquire_lock install WS_INSTALL_LOCK_FD \
        || die '另一个安装进程正在运行，本次未做任何变更（稍后重跑即可）'

    # 交互向导的运行时目录此刻才创建：阶段 1 允许改 LOG_DIR / BACKUP_ROOT，
    # 且确认清单之前必须保持零变更。
    if [[ ${WS_DEFER_DIRS:-0} -eq 1 ]]; then ws_prepare_runtime_dirs; fi
    # 旧版本升级到新脚本后首次 install：先把托管配置 schema 迁到当前代码要求。
    ws_schema_migrate || die '配置 schema 迁移失败'
    # 仅安装流程允许改写系统软件源；vhost/https/check/status 均保持只读
    WS_APPLY_MIRROR=1

    # 进度条总格数：依赖准备 1 格 + 注册表里每个入选组件 1 格 + 站点 / 证书各 1 格。
    # 编译 Nginx、装 MySQL 动辄几分钟没有输出，不给进度用户会以为卡死。
    # 组件数改由注册表计算：新增 Node.js / JDK / Maven 后这里自动适配，不再改预算。
    local total=1 comp_count=0
    if declare -F component_selected_count >/dev/null 2>&1; then
        comp_count=$(component_selected_count "$WS_PLAN_COMPS")
    fi
    total=$((total + comp_count))
    [[ -n $(opt domain) ]] && total=$((total + 1))
    flag https && total=$((total + 1))
    warn_non_utf8_locale
    progress_init "$total"

    progress_step '准备依赖与软件源（镜像 / 基础工具）'
    check_prerequisites
    # RHEL 系默认 firewalld 只放行 SSH、SELinux 强制：不处理会出现「装好了但站点不可达 / PHP 连不上库」
    syssec_firewall_open_web || log_warn '防火墙放行失败，请按提示手工处理'
    syssec_selinux_apply || log_warn 'SELinux 适配失败，请按提示手工处理'
    if declare -F sysbase_apply_all >/dev/null 2>&1; then
        sysbase_apply_all || log_warn '系统基线配置失败，请检查日志'
    fi

    # 组件彼此独立：前一步失败不会重复安装已完成的组件。
    # 顺序与注册顺序一致（Nginx → PHP → 数据库 → Node.js → JDK → Maven），
    # 每个安装函数内部自己打一格进度并挂真实进度心跳。
    local cid
    if declare -F component_selected_ids >/dev/null 2>&1; then
        for cid in $(component_selected_ids "$WS_PLAN_COMPS"); do
            component_install_one "$cid" || die "组件 $cid 安装失败（详见日志 $WS_LOG）"
        done
    else
        # 兜底：注册表模块缺失时退回旧行为（正常安装不会走到这里）
        list_contains "$WS_PLAN_COMPS" nginx && nginx_install "$WS_PLAN_NGVER"
        list_contains "$WS_PLAN_COMPS" php   && php_install "$WS_PLAN_PHPVER" \
            "$(opt php_cache "$PHP_CACHE_DEFAULT")" "$(opt php_ext "$PHP_EXT_DEFAULT")"
        if [[ $WS_PLAN_DBTYPE != none ]] && \
           { list_contains "$WS_PLAN_COMPS" mysql || list_contains "$WS_PLAN_COMPS" mariadb || flag all; }; then
            db_install "$WS_PLAN_DBTYPE" "$WS_PLAN_DBVER"
        fi
    fi

    if [[ -n $(opt domain) ]]; then
        local domain root no_php=0
        domain=$(opt domain)
        root=$(opt web_root "${WEB_ROOT_BASE}/${domain}")
        flag no_php && no_php=1
        if ! list_contains "$WS_PLAN_COMPS" php && ! php_fpm_present "$(version_branch "$WS_PLAN_PHPVER")"; then no_php=1; fi
        # 进度格由 vhost_add 自己打（该函数也用于单独的 vhost 动作），此处不再重复
        vhost_add "$domain" "$root" "$(version_branch "$WS_PLAN_PHPVER")" "$no_php" "$(opt php_pool yes)" "$(opt rewrite)"
    fi

    if flag https; then
        [[ -n $(opt domain) ]] || die '启用 HTTPS 需要 --domain'
        # 同上：进度格由 https_enable 打
        https_enable "$(opt domain)" "$(opt email "$ACME_EMAIL")" \
            "$(opt issue_mode "$ACME_ISSUE_MODE")" "$(opt dns_plugin "$ACME_DNS_PLUGIN")"
    fi

    if (( ! DRY_RUN )) && declare -F ws_logrotate_install >/dev/null 2>&1; then
        ws_logrotate_install || log_warn '日志轮转规则写入失败；不影响本次安装，可稍后重跑 refresh'
    fi
    if (( ! DRY_RUN )) && declare -F backup_install_schedule >/dev/null 2>&1; then
        backup_install_schedule || log_warn '备份定时任务配置失败；不影响本次安装，可稍后重跑 refresh'
    fi
    if (( ! DRY_RUN )) && declare -F health_install_schedule >/dev/null 2>&1; then
        health_install_schedule || log_warn '健康检查定时任务配置失败；不影响本次安装，可稍后重跑 refresh'
    fi

    progress_finish
    if (( DRY_RUN )); then
        ws_summary
        log_warn '本次为 dry-run，未做任何实际变更'
    else
        # 安装成功给一份完整清单：组件版本、路径、账号密码、站点、命令与下一步
        ws_install_report
    fi
    return 0                       # 避免最后一条 [[ ]] 返回 1 让脚本整体退出码变成失败
}

# 独立重置数据库 root 密码：不重装组件、不改站点，只换这一条密码。
# 常规路径复用安装期的「socket → 临时密码」策略；skip-grant-tables 兜底会重启数据库，
# 因此必须由用户显式加 --force-reset 才允许，且交互模式下会再确认一次。
do_db_passwd() {
    local type pass unit
    db_server_present || die '未检测到 MySQL / MariaDB 服务端：本命令只用于重置已安装实例的 root 密码'
    type=$(db_installed_type 2>/dev/null) || type=''
    [[ -n $type ]] || die '检测到数据库服务端，但无法判断是 MySQL 还是 MariaDB：请先确认服务单元与安装包'
    DB_INSTALLED_VERSION=$(db_installed_version)
    unit=$(db_detect_unit "$type" 2>/dev/null) || unit=''

    log_step "重置数据库 root 密码（实例：${type}${DB_INSTALLED_VERSION:+ $DB_INSTALLED_VERSION}，unit=${unit:-未找到服务单元}）"
    if (( DRY_RUN )); then
        log_info "[dry-run] 将确认数据库可连接后重置 root 密码，并更新 $(db_cred_file)（600）"
        flag force_reset && log_info '[dry-run] 已允许 --force-reset：常规方式失败时会临时 skip-grant-tables 重启'
        return 0
    fi

    # 先确认数据库健康（已启动且可连接），再问密码：实例没跑起来时改密必然失败，
    # 不该让用户白输一遍密码，更不该在不可用的实例上做任何变更。
    db_ensure_ready_for_passwd "$unit" || die '数据库未就绪：本次未修改 root 密码'

    db_reset_target_password
    pass=$DB_RESET_TARGET
    DB_ROOT_PASSWORD=$pass
    DB_SECURE_SKIP_POST=1          # 只换密码：不清匿名用户 / test 库

    if flag force_reset; then
        DB_ALLOW_ROOT_RESET=1
        log_warn '已允许 --force-reset：常规方式失败时，会写入临时 skip-grant-tables 并重启数据库'
        log_warn '  期间数据库不接受网络连接，正在执行的写入可能失败；完成后会立即恢复配置'
        if (( ! ASSUME_YES )) && [[ -t 0 ]]; then
            confirm '确认允许必要时用 skip-grant-tables 重启数据库？' || { log_info '已取消，未做任何变更'; ws_cancel; }
        fi
    fi

    if db_secure_new "$type"; then
        ws_summary
        log_info '数据库 root 密码已重置：旧密码立即失效，请同步更新使用 root 的应用配置'
        return 0
    fi

    if ! flag force_reset; then
        log_error '如果当前密码确实已丢失、socket / 临时密码都登录不了，可加 --force-reset 重跑：'
        log_error "  sudo bash ${SCRIPT_DIR}/webstack.sh db-passwd --force-reset"
    fi
    return 1
}

_ws_json_escape() {
    local s=${1:-}
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}

# 把只读列表函数的文本输出转成 JSON 字符串数组（逐行，忽略空行与文本装饰行）
_status_json_lines() {
    local fn=$1 line first=1
    local out
    out=$("$fn" 2>/dev/null || true)
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        [[ $line == --* || $line == '  （'* ]] && continue
        (( first )) || printf ','
        first=0
        printf '"%s"' "$(_ws_json_escape "$line")"
    done <<<"$out"
}

do_status_json() {
    local osid osver nginx_line nginx_ok=false php_line php_ok=false
    local line first u units pu
    osid=$(. /etc/os-release 2>/dev/null; printf '%s' "${ID:-?}")
    osver=$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_ID:-?}")

    printf '{"ok":true'
    printf ',"os":{"id":"%s","version":"%s"}' "$(_ws_json_escape "$osid")" "$(_ws_json_escape "$osver")"

    # 配置来源（去重；--set 不落盘，不在这里出现）
    printf ',"config":['
    local -A seen_cfg=()
    first=1
    for u in "${WS_LOADED_CONFIGS[@]:-}" "${CONFIG_FILE:-}"; do
        [[ -n $u && -z ${seen_cfg[$u]:-} ]] || continue
        seen_cfg[$u]=1
        (( first )) || printf ','
        first=0
        printf '"%s"' "$(_ws_json_escape "$u")"
    done
    printf ']'

    printf ',"components":{'
    if [[ -x $NGINX_BIN ]]; then
        nginx_ok=true
        nginx_line=$("$NGINX_BIN" -v 2>&1 | head -n1)
    else
        nginx_line=''
    fi
    printf '"nginx":{"installed":%s,"version":"%s"}' "$nginx_ok" "$(_ws_json_escape "$nginx_line")"
    if command -v php >/dev/null 2>&1; then
        php_ok=true
        php_line=$(php -v 2>/dev/null | head -n1)
    else
        php_line=''
    fi
    printf ',"php_cli":{"installed":%s,"version":"%s"}' "$php_ok" "$(_ws_json_escape "$php_line")"
    for u in redis composer memcached postgresql fail2ban; do
        printf ',"%s":{' "$u"
        if declare -F "${u}_status_line" >/dev/null 2>&1; then
            line=$("${u}_status_line" 2>/dev/null || printf '未安装')
        else
            line='未安装'
        fi
        if [[ -z $line || $line == *未安装* ]]; then
            printf '"installed":false,"detail":"%s"' "$(_ws_json_escape "${line:-未安装}")"
        else
            printf '"installed":true,"detail":"%s"' "$(_ws_json_escape "$line")"
        fi
        printf '}'
    done
    printf ',"runtimes":['
    if declare -F runtime_ids >/dev/null 2>&1; then
        first=1
        local rid rver rhome rlabel rok
        for rid in $(runtime_ids); do
            rlabel=$(component_label "$rid" 2>/dev/null || printf '%s' "$rid")
            rok=false; rver=''; rhome=''
            if runtime_present "$rid" 2>/dev/null; then
                rok=true
                rver=$(runtime_detect "$rid" 2>/dev/null || printf '')
                rhome=$(runtime_home "$rid" 2>/dev/null || printf '')
            fi
            (( first )) || printf ','
            first=0
            printf '{"id":"%s","label":"%s","installed":%s,"version":"%s","home":"%s"}' \
                "$(_ws_json_escape "$rid")" "$(_ws_json_escape "$rlabel")" "$rok" \
                "$(_ws_json_escape "$rver")" "$(_ws_json_escape "$rhome")"
        done
    fi
    printf ']}'

    printf ',"services":['
    units=''
    command -v systemctl >/dev/null 2>&1 && \
        units=$(systemctl list-unit-files --type=service --no-legend --no-pager 2>/dev/null)
    first=1
    for u in nginx mariadb mysql mysqld php-fpm redis-server redis memcached postgresql fail2ban; do
        if text_has "^${u}\.service" "$units"; then
            (( first )) || printf ','
            first=0
            printf '{"unit":"%s","active":"%s","enabled":"%s"}' "$u" \
                "$(_ws_json_escape "$(systemctl is-active "$u" 2>/dev/null)")" \
                "$(_ws_json_escape "$(systemctl is-enabled "$u" 2>/dev/null)")"
        fi
    done
    if [[ -n $units ]]; then
        while IFS= read -r pu; do
            [[ -n $pu ]] || continue
            (( first )) || printf ','
            first=0
            printf '{"unit":"%s","active":"%s","enabled":"%s"}' "$pu" \
                "$(_ws_json_escape "$(systemctl is-active "$pu" 2>/dev/null)")" \
                "$(_ws_json_escape "$(systemctl is-enabled "$pu" 2>/dev/null)")"
        done < <(printf '%s\n' "$units" | awk '$1 ~ /^php[0-9.]+-fpm\.service$/ { sub(/\.service$/, "", $1); print $1 }' | sort -u)
    fi
    printf ']'

    local db_present=false db_type='' db_ver='' db_unit='' db_managed=false cred_ok=false cred_file cred_status
    if declare -F db_server_present >/dev/null 2>&1 && db_server_present; then
        db_present=true
        db_type=$(db_installed_type 2>/dev/null || printf '')
        db_ver=$(db_installed_version 2>/dev/null || printf '')
        [[ -n $db_type ]] || db_type=${WS_ENV_DB_TYPE:-}
        [[ -n $db_ver ]] || db_ver=${WS_ENV_DB_VER:-}
        db_unit=$(db_detect_unit "$db_type" 2>/dev/null || printf '')
        [[ -n $db_unit ]] || db_unit=${WS_ENV_DB_UNIT:-}
        if [[ -n $db_type && -n $db_ver ]] && state_has "db-${db_type}-${db_ver}"; then
            db_managed=true
        elif [[ -n $db_type ]] && state_has "db-${db_type}-unit"; then
            db_managed=true
        fi
        cred_file=$(db_cred_file 2>/dev/null || printf '')
        if [[ -n $cred_file && -f $cred_file ]]; then
            cred_status=$(db_cred_status "$cred_file" 2>/dev/null || printf '')
            [[ $cred_status == ok* ]] && cred_ok=true
        fi
    fi
    printf ',"database":{"present":%s,"type":"%s","version":"%s","unit":"%s","managed":%s,"credential_ok":%s}' \
        "$db_present" "$(_ws_json_escape "$db_type")" "$(_ws_json_escape "$db_ver")" \
        "$(_ws_json_escape "$db_unit")" "$db_managed" "$cred_ok"

    printf ',"php_fpm":[%s]' "$(_status_json_lines php_fpm_list)"
    printf ',"sites":[%s]' "$(_status_json_lines vhost_list)"
    printf ',"certificates":[%s]' "$(_status_json_lines https_list)"
    printf ',"apps":[%s]' "$(_status_json_lines app_list)"

    printf ',"mirror":{"profile":"%s"}' "$(_ws_json_escape "${MIRROR_PROFILE:-off}")"
    printf ',"paths":{"config":"%s","log_dir":"%s","backup_root":"%s"}' \
        "$(_ws_json_escape "${CONFIG_FILE:-}")" "$(_ws_json_escape "${LOG_DIR:-}")" \
        "$(_ws_json_escape "${BACKUP_ROOT:-}")"
    printf '}\n'
}

do_status() {
    local mode=${1:-text}
    mirror_init
    if [[ $mode == json ]]; then
        do_status_json
        return 0
    fi
    printf '\n===== OneGhost 运行状态 =====\n'
    printf '%-12s %s\n' '系统' "$(. /etc/os-release 2>/dev/null; printf '%s %s' "${ID:-?}" "${VERSION_ID:-?}")"
    printf '%-12s %s\n' '配置' "${WS_LOADED_CONFIGS[*]:-${CONFIG_FILE:-未知}}"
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
    # 运行时组件（Node.js / JDK / Maven）：如实展示版本与安装位置
    if declare -F redis_status_line >/dev/null 2>&1; then
        printf '%-12s %s\n' 'Redis' "$(redis_status_line 2>/dev/null || printf '未安装')"
    fi
    if declare -F runtime_ids >/dev/null 2>&1; then
        local rid rver rhome rlabel
        for rid in $(runtime_ids); do
            rlabel=$(component_label "$rid" 2>/dev/null || printf '%s' "$rid")
            if runtime_present "$rid" 2>/dev/null; then
                rver=$(runtime_detect "$rid" 2>/dev/null || printf '已安装')
                rhome=$(runtime_home "$rid" 2>/dev/null || printf '')
                printf '%-12s %s  %s\n' "$rlabel" "${rver:-已安装}" "$rhome"
            else
                printf '%-12s %s\n' "$rlabel" '未安装'
            fi
        done
    fi
    if declare -F composer_status_line >/dev/null 2>&1; then
        printf '%-12s %s\n' 'Composer' "$(composer_status_line 2>/dev/null || printf '未安装')"
    fi
    if declare -F memcached_status_line >/dev/null 2>&1; then
        printf '%-12s %s\n' 'Memcached' "$(memcached_status_line 2>/dev/null || printf '未安装')"
    fi
    if declare -F postgresql_status_line >/dev/null 2>&1; then
        printf '%-12s %s\n' 'PostgreSQL' "$(postgresql_status_line 2>/dev/null || printf '未安装')"
    fi
    if declare -F fail2ban_status_line >/dev/null 2>&1; then
        printf '%-12s %s\n' 'fail2ban' "$(fail2ban_status_line 2>/dev/null || printf '未安装')"
    fi
    local u units=''
    # 先把单元清单收进变量：`systemctl ... | grep -q` 在 pipefail 下会因 SIGPIPE 误判
    command -v systemctl >/dev/null 2>&1 && \
        units=$(systemctl list-unit-files --type=service --no-legend --no-pager 2>/dev/null)
    for u in nginx mariadb mysql mysqld php-fpm redis-server redis memcached postgresql fail2ban; do
        if text_has "^${u}\.service" "$units"; then
            printf '%-12s %s / %s\n' "$u" \
                "$(systemctl is-active "$u" 2>/dev/null)" "$(systemctl is-enabled "$u" 2>/dev/null)"
        fi
    done
    # 版本化的 PHP-FPM 单元（php8.4-fpm / php8.5-fpm …）不在固定名单里，单独扫一遍
    if [[ -n $units ]]; then
        local pu
        while IFS= read -r pu; do
            [[ -n $pu ]] || continue
            printf '%-12s %s / %s\n' "$pu" \
                "$(systemctl is-active "$pu" 2>/dev/null)" "$(systemctl is-enabled "$pu" 2>/dev/null)"
        done < <(printf '%s\n' "$units" | awk '$1 ~ /^php[0-9.]+-fpm\.service$/ { sub(/\.service$/, "", $1); print $1 }' | sort -u)
    fi

    # 数据库：先把「有没有实例 / 是不是本脚本装的」判断清楚，再决定展示什么。
    # 既有实例（非本脚本安装）绝不显示「密码未生效，重跑 install 可补齐」这种误导话术。
    printf '\n-- 数据库 --\n'
    local db_present=0 db_type='' db_ver='' db_unit='' db_managed=0
    if declare -F db_server_present >/dev/null 2>&1 && db_server_present; then
        db_present=1
        db_type=$(db_installed_type 2>/dev/null || printf '')
        db_ver=$(db_installed_version 2>/dev/null || printf '')
        # 手装实例没有状态记录/包版本：借用阶段 0 采集到的服务端版本（WS_ENV_DB_*），
        # 避免 status 显示「未知版本」。
        [[ -n $db_type ]] || db_type=${WS_ENV_DB_TYPE:-}
        [[ -n $db_ver ]] || db_ver=${WS_ENV_DB_VER:-}
        db_unit=$(db_detect_unit "$db_type" 2>/dev/null || printf '')
        [[ -n $db_unit ]] || db_unit=${WS_ENV_DB_UNIT:-}
        [[ -n $db_type && -n $db_ver ]] && state_has "db-${db_type}-${db_ver}" && db_managed=1
        [[ $db_managed -eq 0 ]] && [[ -n $db_type ]] && state_has "db-${db_type}-unit" && db_managed=1
        printf '  实例    ：%s %s%s\n' \
            "${db_type:-数据库}" "${db_ver:-未知版本}" "${db_unit:+（unit=$db_unit）}"
        printf '  来源    ：%s\n' "$([[ $db_managed -eq 1 ]] && printf '本脚本安装/接管' || printf '本机既有实例（脚本未改动其配置与密码）')"
        # 状态记录可能与实际不符（手工替换过实例 / 先装 MariaDB 后又装了 MySQL）：
        # 以服务单元名做一次交叉核对，避免 status 报出一个跟 systemd 对不上的类型。
        if (( db_managed )); then
            local real_type=''
            case ${db_unit:-} in
                mariadb*) real_type=mariadb ;;
                mysqld*|mysql*) real_type=mysql ;;
            esac
            if [[ -n $real_type && -n $db_type && $real_type != "$db_type" ]]; then
                printf '  注意    ：状态记录为 %s，但服务单元是 %s —— 可能手工替换过实例，请以 systemctl 为准\n' \
                    "$db_type" "$db_unit"
            fi
        fi
    else
        printf '  未检测到 MySQL / MariaDB 服务端\n'
    fi
    local cred_file='' cred_status=''
    cred_file=$(db_cred_file 2>/dev/null || printf '')
    [[ -n $cred_file && -f $cred_file ]] && cred_status=$(db_cred_status "$cred_file" 2>/dev/null || printf '')
    if (( db_present )); then
        # 只在本脚本确实装过/接管过该实例时才宣称密码归属；旧凭据文件不能代表当前实例
        if (( db_managed )); then
            if [[ $cred_status == ok* ]]; then
                printf '  root 密码：已设置并回读验证（凭据 %s，600）\n' "$cred_file"
            else
                printf '  root 密码：未生效 / 未验证（凭据 %s）—— 重跑 install 可补齐\n' "$cred_file"
            fi
            printf '  连接    ：mysql -uroot -p（密码从上方凭据文件读取）\n'
        else
            printf '  root 密码：本脚本未管理（既有实例，未重置）\n'
            printf '  如需接管：sudo bash %s/webstack.sh db-passwd --force-reset\n' "${SCRIPT_DIR:-.}"
            if [[ -n $cred_file && -f $cred_file ]]; then
                printf '  提示    ：保留着旧凭据文件 %s（与本机当前实例无对应关系，可手工删除）\n' "$cred_file"
            fi
        fi
    elif [[ -n $cred_file && -f $cred_file ]]; then
        printf '  提示    ：保留着旧的 root 密码凭据 %s（当前未检测到数据库实例）\n' "$cred_file"
    fi

    printf '\n-- 已安装 PHP-FPM --\n'; php_fpm_list 2>/dev/null || printf '  （无）\n'
    printf '\n-- 站点 --\n';           vhost_list 2>/dev/null  || printf '  （无）\n'
    printf '\n-- 证书 --\n';           https_list 2>/dev/null  || printf '  （无）\n'
    app_list 2>/dev/null || true
    mirror_status
    printf '\n日志目录：%s   备份目录：%s\n' "${LOG_DIR:-}" "${BACKUP_ROOT:-}"
    if [[ -n ${WS_BACKUP_DIR:-} ]]; then
        printf '本次日志：%s   本次备份：%s\n' "${WS_LOG:-}" "$WS_BACKUP_DIR"
    else
        printf '本次只读日志（临时文件，退出即丢弃）：%s\n' "${WS_LOG:-}"
    fi
}

# ---------------------------------------------------------------------------
# dispatch（顶层不要用 local，bash 会直接报语法错误）
# ---------------------------------------------------------------------------
# 非安装动作先校验参数关系；menu 的选项此时还没填完，留到 do_install 再校验
case $ACTION in
    vhost|https|renew) validate_option_relations ;;
esac

# 发行版 / 包管理器一次性补齐：卸载、状态这类动作不走 check_prerequisites，
# 一旦在「先探测再使用」的假设上出错，就会像 `PKG_MGR: unbound variable` 那样
# 刚打出启动信息就崩。这里先填好，后面 detect_os 仍会按需覆盖为精确结果。
ensure_os

case $ACTION in
    db-passwd)
        # 单独动作也给一格进度 + 长命令心跳：改密前的健康检查 / 重启可能静默几十秒
        progress_init 1
        progress_step '重置数据库 root 密码'
        _pw_rc=0
        do_db_passwd || _pw_rc=$?
        progress_finish
        (( _pw_rc == 0 )) || exit "$_pw_rc" ;;
    db-upgrade)
        # 备份 / 装包 / 首次启动都可能静默较久：进度条与心跳必须覆盖整段
        progress_init 1
        progress_step '数据库跨大版本升级'
        _dbu_rc=0
        do_db_upgrade || _dbu_rc=$?
        progress_finish
        if (( _dbu_rc != 0 )); then
            # 交互式主菜单要回到菜单并显示失败；单次命令保持非 0 退出码
            if (( ${WS_MENU_LOOP:-0} == 1 )); then
                false
            else
                exit "$_dbu_rc"
            fi
        else
            ws_summary
        fi ;;
    status)
        # --json：机器可读；退出码 0 正常 / 1 内部错误（die）。健康告警见 health。
        if flag json; then
            do_status json
        else
            do_status text
        fi ;;
    slow)
        # 只读：按站点聚合慢查询 / 慢请求；权限不足时返回 1。
        # 参数已由全局解析器收进 OPT，$@ 在这里是空的，必须从 OPT 取。
        # 主分发不在函数体内，不能用 local
        _slow_rc=0
        _slow_args=()
        flag slow_by_site && _slow_args+=(--by-site)
        flag slow_fpm && _slow_args+=(--fpm)
        flag json && _slow_args+=(--json)
        [[ -n $(opt slow_limit '') ]] && _slow_args+=(--limit "$(opt slow_limit)")
        [[ -n $(opt slow_site '') ]] && _slow_args+=(--site "$(opt slow_site)")
        do_slow "${_slow_args[@]}" || _slow_rc=$?
        exit "$_slow_rc" ;;
    health)
        # 只读：0 正常 / 1 告警 / 2 严重；交互主菜单里不因非 0 退出整个会话
        _health_rc=0
        if flag json; then
            do_health json || _health_rc=$?
        else
            do_health text || _health_rc=$?
        fi
        if (( _health_rc != 0 )); then
            if (( ${WS_MENU_LOOP:-0} == 1 )); then
                false
            else
                exit "$_health_rc"
            fi
        fi ;;
    self-update)
        if flag rollback; then
            ws_self_update_rollback
        elif (( ASSUME_YES )) || flag self_update_apply; then
            ws_self_update_apply
        else
            ws_self_update_check
        fi ;;
    refresh)
        ws_refresh ;;
    version-check)
        version_check_report ;;
    upgrade)
        if flag rollback; then
            # 回滚只依赖上次 upgrade 留下的快照；没有任何升级记录时明确报错
            upgrade_rollback || exit 1
        else
            do_upgrade
        fi ;;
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
    preflight)
        # 阶段 0 已在初始化之前判定过；这里保留兜底，便于将来加动作时不会漏掉。
        preflight_check report-only; exit 0 ;;
    check)
        # check 是纯检测动作：允许普通用户，且不改系统源、不装依赖
        WS_READONLY_CHECK=1
        (( EUID != 0 )) && WS_ALLOW_READONLY_CHECK=1
        check_prerequisites; log_info '阶段 0 体检 + 前提检查通过' ;;
    backup)
        check_prerequisites
        do_backup ;;
    restore)
        RESTORE_FROM=$(opt restore_from)
        RESTORE_ONLY=$(opt restore_only all)
        flag restore_list || check_prerequisites
        _restore_rc=0
        do_restore || _restore_rc=$?
        (( _restore_rc == 0 )) || exit "$_restore_rc"
        flag restore_list || ws_summary ;;
    renew)
        check_prerequisites
        progress_init 1
        progress_step '续期证书（acme.sh）'
        renew_args=(--config "$CONFIG_FILE")
        flag force_renew && renew_args+=(--force)
        [[ -n $(opt domain) ]] && renew_args+=(--domain "$(opt domain)")
        if ! bash "$WS_TOOLS_DIR/renew-all.sh" "${renew_args[@]}"; then
            die '证书续期失败，详见日志'
        fi
        progress_finish ;;
    app)
        # Bash 4.2/4.3 + set -u 不接受空数组的 "${arr[@]}" 展开
        if ((${#APP_ARGS[@]})); then
            app_cmd_main "${APP_ARGS[@]}"
        else
            app_cmd_main
        fi ;;
    site)
        # set / remove 会写系统：与 vhost 一样先补齐发行版前提
        case ${SITE_ARGS[0]:-list} in
            set|remove) check_prerequisites ;;
        esac
        _site_rc=0
        if ((${#SITE_ARGS[@]})); then
            site_cmd_main "${SITE_ARGS[@]}" || _site_rc=$?
        else
            site_cmd_main || _site_rc=$?
        fi
        case ${SITE_ARGS[0]:-list} in
            set|remove) progress_finish ;;
        esac
        (( _site_rc == 0 )) || exit "$_site_rc" ;;
    vhost)
        check_prerequisites
        [[ -n $(opt domain) ]] || die 'vhost 需要 --domain'
        progress_init 1
        vhost_phpver=$(version_branch "$(opt php_version "$PHP_VERSION_DEFAULT")")
        vhost_no_php=0
        flag no_php && vhost_no_php=1
        vhost_add "$(opt domain)" "$(opt web_root "${WEB_ROOT_BASE}/$(opt domain)")" \
            "$vhost_phpver" "$vhost_no_php" "$(opt php_pool yes)" "$(opt rewrite)" \
            "$(opt db '')"
        progress_finish
        ws_summary ;;
    https)
        check_prerequisites
        [[ -n $(opt domain) ]] || die 'https 需要 --domain'
        progress_init 1
        https_enable "$(opt domain)" "$(opt email "$ACME_EMAIL")" \
            "$(opt issue_mode "$ACME_ISSUE_MODE")" "$(opt dns_plugin "$ACME_DNS_PLUGIN")"
        progress_finish
        ws_summary ;;
    menu)
        interactive_menu
        do_install ;;
    uninstall)
        do_uninstall ;;
    install)
        do_install ;;
    *)
        die "未知动作：$ACTION" ;;
esac

# 交互式主菜单：动作完成后重新启动自己，回到主菜单继续选择。
# 必须用 exec 而不是进程内循环：self-update 合并进来的新代码要由新进程接管；
# 同时关闭 self-update 的 flock fd（9），否则新进程会一直持有上一次的锁。
_ws_menu_rc=$?
if (( ${WS_MENU_LOOP:-0} == 1 )); then
    if declare -F menu_should_exit_after_action >/dev/null 2>&1 \
       && menu_should_exit_after_action "$ACTION" "$_ws_menu_rc"; then
        printf '\n[ OK ] 安装完成，已退出主菜单（需要继续配置时重新运行 webstack.sh）。\n' >&2
        exit 0
    fi
    if (( _ws_menu_rc != 0 )); then
        printf '\n[WARN] 动作退出码 %d，已返回主菜单。\n' "$_ws_menu_rc" >&2
    else
        printf '\n[ OK ] 动作已完成，返回主菜单（输入 0 或 q 退出）。\n' >&2
    fi
    { exec 9>&-; } 2>/dev/null || true
    if (( ${#WS_ARGV[@]} )); then
        exec bash "$SCRIPT_DIR/webstack.sh" "${WS_ARGV[@]}"
    fi
    exec bash "$SCRIPT_DIR/webstack.sh"
fi

# 非菜单模式必须把动作退出码交给调用方：上面的 if 在条件不成立时返回 0，
# 会把 do_uninstall / status / health 的失败码吞掉，CI 就分不清成功与失败。
exit "$_ws_menu_rc"
