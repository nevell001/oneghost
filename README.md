# OneGhost

> 品牌名：**OneGhost**，当前版本 **1.3.0**。主命令为 `oneghost`。
>
> **1.3.0 起命名全量统一**：目录、systemd 单元、配置文件、环境变量前缀
> （`WS_*` → `OG_*`、`WEBSTACK_*` → `ONEGHOST_*`）都改为 `oneghost`。
>
> **这一版不做旧路径迁移**（有意为之）。从 1.2.x 升级的机器，旧的
> `/var/lib/webstack`、`/var/log/webstack`、`/var/backups/webstack`
> 不会被自动搬动，新版本会以空状态启动。两条路：
> - **推荐**：把旧目录当归档留着，按需手工拷贝要保留的文件；
> - 需要接着用旧状态时：`sudo mv /var/lib/webstack /var/lib/oneghost`
>   （日志、备份同理），再做一次 `status` 复核。
>
> **升级注意**：
> - 自定义配置里 `WS_` 开头的键需改成 `OG_`
> - 用 `WEBSTACK_<KEY>=... oneghost config show` 覆盖配置的，前缀改 `ONEGHOST_`
> - 旧命令 `webstack.sh` 保留为转发入口，后续版本移除

类 oneinstack 的 Web 运行环境部署脚本。面向全新或半全新的 Linux 服务器，用「配置文件 + 模板」描述目标状态：Nginx + PHP-FPM + MySQL/MariaDB/PostgreSQL、Node.js / JDK / Maven、Redis / Memcached、Composer、站点与 HTTPS、备份 / 健康检查，以及可选的 fail2ban。

> 不接管已有手工配置；默认只删除带托管标记的文件，站点目录与数据库数据保留。修改类动作都支持 `--dry-run`，清单确认前不落盘。

## 特性一览

| 模块 | 能力 |
|---|---|
| Web | Nginx 源码编译（1.30.9 stable / 1.31.11 mainline，SHA256 校验）或 `--nginx-method repo` 使用 nginx.org 官方仓库二进制并按补丁版本锁定；PHP-FPM 8.2–8.6（可选核心包精确锁定）；MariaDB / MySQL 分支安装；vhost、独立 PHP-FPM pool、伪静态 |
| 运行时 | Node.js 22/24/26、Adoptium JDK 17/21/25、Maven 3.9.x / 3.10.x；支持完整版本 + pin 策略；预编译包安装到 `/usr/local/<id>/<ver>`，维护 `current` 与 `/usr/local/bin` 命令软链 |
| 站点 / HTTPS | acme.sh webroot / standalone / DNS-01、泛域名、自动续期、失败告警；HTTP→HTTPS、HSTS、纯静态与 PHP 站点 |
| 数据与缓存 | Redis（发行版或源码 8/7）、Memcached、PostgreSQL；数据库全库备份与跨大版本 `db-upgrade` |
| 运维 | `backup` / `restore`、`health` + JSON、托管 PHP / JDK 安全基线告警、sysctl / swap / 安全更新基线、`upgrade` 补丁升级（PHP 可 `--php-version` 跨分支）+ `--rollback` 升级回滚、`self-update` 代码更新 |
| 迁移 | `site export` / `site import`：站点文件 + vhost / PHP / 伪静态 / pool 配置 + 证书 + 元数据打成单一归档，支持改名迁移；`--with-db` 连数据库一起带走 |
| 可观测 | `slow` 慢查询与慢请求按站点聚合；`logs` 统一日志查看；`top-sites` 站点级 CPU / 内存占用 |
| 定时 | `tasks` 管理用户自定义 cron（只托管带标记的条目，不碰手工任务） |
| 防护 | fail2ban（默认只写配置不启用，开启前检查 SSH 密码登录）；firewalld / ufw 放行、SELinux 适配 |
| 交互 | 快速部署 / 自定义安装两个入口；阶段 0 体检 → 阶段 3 清单确认；确认前零变更；`--dry-run` 严格零写入 |

设计约束：

- 配置集中在 `config/`，模板在 `templates/`；托管文件首行带 `Managed by oneghost` 标记。
- 下载后以 root 执行或编译的组件做固定哈希校验；缺哈希拒绝安装，不使用下载即执行管道。
- 安装可重入；失败后修好原因重跑同一条命令。卸载默认保留站点目录与数据库数据。

## 版本基线

以 `config/versions.conf` / `config/runtimes.conf` 为准。PHP / MariaDB / MySQL 分支安装默认取 `major.minor`；PHP、Node.js、JDK、Maven 可设 `*_VERSION_POLICY=pin` 并要求完整版本号。Nginx 默认 `NGINX_METHOD=source`；设为 `repo` 时使用 nginx.org 官方仓库，`NGINX_VERSION_POLICY=pin` 会写 apt preferences / dnf versionlock，`upgrade` 不会移动已锁定版本。

| 组件 | 默认 | 可选 |
|---|---|---|
| Nginx | **1.30.9** | 1.30.9 / 1.31.11（mainline） |
| PHP | **8.4** | 8.4 / 8.5 / 8.6 / 8.3 / 8.2 |
| MariaDB | **12.3** | 12.3 / 11.8 / 11.4 / 10.11 |
| MySQL | **8.4** | 8.4 / 9.7 |
| Node.js | **24** | 26 / 24 / 22（LTS） |
| JDK | **21** | 25 / 21 / 17（Temurin LTS） |
| Maven | **3.9.16** | 3.10.3 / 3.10.2 / 3.10.1 / 3.10.0 / 3.9.16 / 3.9.11 / 3.9.10 / 3.9.9 |
| Composer | **2.11.4** | 固定版本 + 固定 SHA256（2.11.3 保留回退） |
| Redis | **auto**（发行版稳定版） | auto / 8 / 7（源码编译） |
| Memcached | 发行版稳定版 | 发行版包 |
| PostgreSQL | **auto**（发行版默认） | auto / 19 / 18 / 17 / 16（显式大版本；发行版无版本化包时启用 PGDG） |
| fail2ban | **不启用** | 发行版包（`FAIL2BAN_ENABLE=no`） |

最后核对：2026-12-11。推荐组合：**Nginx 1.30.9 + PHP 8.5 + MariaDB 12.3**。1.30.9 / 1.31.11 为 2026-12 上游最新补丁版；上一版 1.30.8 / 1.31.10（2026-11-23）修复了 `ssl_early_data` 的 CPU 耗尽（CVE-2026-132779）与后端 SSL 连接空转，1.30.7 / 1.31.9 修复了 try_files+alias 缓冲区溢出、HTTP/2 流控、TLS 1.3 请求体死循环。`version-check` 可联网核对上游最新版与 EOL。

## 上游源与供应链

| 组件 | 官方上游 | 配置键 | 校验 / 说明 |
|---|---|---|---|
| Nginx 源码 | [nginx.org/download](https://nginx.org/download/) | `NGINX_DOWNLOAD_BASE` / `NGINX_DOWNLOAD_CHECKSUM_REQUIRED` | 固定版本 tarball + SHA256；缺哈希拒绝编译 |
| Nginx 二进制（repo 模式） | [nginx.org/packages](https://nginx.org/packages/) | `NGINX_METHOD` / `NGINX_REPO_*` / `NGINX_VERSION_POLICY` | 官方仓库包；公钥指纹 `8540A6…B49F6B46` 校验后导入；精确版本写 apt / dnf 锁定 |
| PHP（Debian / Ubuntu） | [packages.sury.org/php](https://packages.sury.org/php/)、[ondrej PPA](https://launchpad.net/~ondrej/+archive/ubuntu/php) | `PHP_REPO_DEBIAN` / `PHP_REPO_UBUNTU` / `SURY_KEY_FINGERPRINT` | Debian 用 sury；Ubuntu 默认 ondrej，启用国内镜像时改用 sury；sury 公钥导入前校验指纹 |
| PHP（RHEL 系） | [rpms.remirepo.net](https://rpms.remirepo.net/) | `PHP_REPO_RHEL` | remi 仓库包 |
| MariaDB | [mariadb_repo_setup](https://downloads.mariadb.com/MariaDB/mariadb_repo_setup)、[apt](https://apt.mariadb.org/mariadb/repo/)、[yum](http://yum.mariadb.org/) | `MIRROR_MARIADB_*` / `MARIADB_SETUP_SHA256` / `MARIADB_KEY_FINGERPRINT` | setup 脚本固定 SHA256；国内网络可直写镜像源并导入官方公钥；公钥导入前校验指纹 |
| MySQL | [repo.mysql.com/apt](https://repo.mysql.com/apt/)、[repo.mysql.com/yum](https://repo.mysql.com/yum/) | `MIRROR_MYSQL_*` / `MYSQL_KEY_FINGERPRINT` | 官方仓库；RHEL 系校验公钥有效期与签名 UID；需要固定时填当年公钥指纹 |
| Node.js | [nodejs.org/dist](https://nodejs.org/dist/) | `NODE_DOWNLOAD_BASES` | 官方 tarball + `SHASUMS256.txt` |
| JDK | [Adoptium Temurin](https://adoptium.net/temurin/releases/)、[assets API](https://api.adoptium.net/v3/assets) | `JDK_DOWNLOAD_BASES` | 预编译 Temurin；通过 assets API 校验 sha256（可关） |
| Maven | [archive.apache.org/dist](https://archive.apache.org/dist/) | `MAVEN_DOWNLOAD_BASES` | 官方二进制 + `.sha512` |
| Composer | [getcomposer.org/download](https://getcomposer.org/download/) | `COMPOSER_DOWNLOAD_BASE` | 固定版本 phar + 固定 SHA256；不自动 self-update |
| Redis（源码 8/7） | [download.redis.io/releases](https://download.redis.io/releases/) | `REDIS_SOURCE_BASES` | 固定源码包 SHA256；独立 `redis-oneghost` 服务 |
| acme.sh | [GitHub v3.1.8](https://github.com/acmesh-official/acme.sh/releases/tag/v3.1.8) | `ACME_TARBALL_URL` / `MIRROR_ACME_*` | `vendor/` 固定副本 + SHA256；Gitee 镜像兜底；不使用下载即执行管道 |
| 版本 / EOL | [endoflife.date](https://endoflife.date/) | `lib/version_check.sh` | 只读查询；无 jq 依赖 |
| PostgreSQL（显式大版本） | [apt.postgresql.org](https://apt.postgresql.org/)、[yum.postgresql.org](https://download.postgresql.org/pub/repos/yum/) | `POSTGRESQL_VERSION` / `PGDG_*` / `MIRROR_PGDG_*` | 发行版仓库没有版本化包时才启用 PGDG；apt / RPM 公钥导入前按固定指纹校验 |
| 系统包 | 发行版仓库 | apt / dnf | fail2ban、Memcached 与编译依赖都走发行版仓库；PostgreSQL 默认仍用发行版包 |

国内镜像默认关闭（`MIRROR_PROFILE=off`）。可选候选包括 [USTC](https://mirrors.ustc.edu.cn/)、[TUNA](https://mirrors.tuna.tsinghua.edu.cn/)、[Aliyun](https://mirrors.aliyun.com/)、[华为云](https://repo.huaweicloud.com/)、[腾讯云](https://mirrors.cloud.tencent.com/)、[搜狐](https://mirrors.sohu.com/)、[npmmirror](https://npmmirror.com/mirrors/node)。完整 URL 模板见 [config/mirrors.conf](config/mirrors.conf)：每个候选先探活，失败自动回落官方上游；系统源只做白名单域名替换，并保留 `*.oneghost-orig`。

## 环境要求

- Debian 11/12/13、Ubuntu 22.04/24.04；RHEL 8/9/10 及 Rocky / AlmaLinux / Fedora 等兼容发行版。
- systemd；无 systemd 时自动续期改用 cron 兜底。
- 安装 / 修改类动作需要 root（`sudo bash oneghost ...`）；`preflight`、`status`、`health`、`check`、`version-check`、`mirror --mirror-check` 等只读动作无需 root。
- 必须用 `bash` 执行，不要用 `sh oneghost`：脚本使用 `[[ ]]`、数组、进程替换等 bash 特性，并内置 `sh → bash` re-exec 守卫。
- bash 4.2+、curl、tar、openssl、gpg；能访问上游下载站或配置的国内镜像。

## 快速开始

**第 0 步：获取代码**（都用自己的账号执行，不要加 sudo）

```bash
# 方式 A（推荐）：git clone 到家目录 —— 只有这种能用 self-update 自动更新与回滚
# 国内网络优先用 Gitee（需先配置 SSH 公钥；匿名 HTTPS 拉取会被要求登录）
git clone git@gitee.com:nevell/oneghost.git ~/oneghost
cd ~/oneghost && chmod -R go-w .

# 海外或 Gitee 不可用：GitHub
git clone https://github.com/nevell001/oneghost.git ~/oneghost
cd ~/oneghost && chmod -R go-w .

# 方式 B：想固定在某个版本（仓库地址同上，任选其一）
git clone --branch v1.3.0 git@gitee.com:nevell/oneghost.git ~/oneghost
```

**关于仓库地址**：

| 地址 | 适用 | 说明 |
|---|---|---|
| `git@gitee.com:nevell/oneghost.git` | 国内推荐 | 需配置 SSH 公钥；Gitee 匿名 HTTPS 拉取要求登录 |
| `https://github.com/nevell001/oneghost.git` | 海外 / 备用 | GitHub 主仓；与 Gitee 的 main 保持同步 |

> 国内网络建议把 `origin` 指向 Gitee：菜单 6「更新 OneGhost 方案」的
> `self-update` 和 `git pull` 都跟踪 `origin`。GitHub 可保留为备用远程：
> `git remote set-url origin git@gitee.com:nevell/oneghost.git`
> `git remote add github git@github.com:nevell001/oneghost.git`

**方式 C：下载 ZIP**（无法自动更新，升级要手动覆盖 + `refresh`）

在任一仓库页面点「克隆/下载 → 下载 ZIP」，解压到 `~/oneghost` 即可。

安装到 `/opt` 或直接在家目录运行都可以。要放到 `/opt`，**先 clone 再移动**
（`/opt` 属 root，普通用户不能直接在其中 clone；而 `sudo git clone` 拿不到
你的 git 凭证，会卡在输入用户名）：

```bash
sudo mv ~/oneghost /opt/oneghost
sudo chown -R root:root /opt/oneghost
sudo chmod -R go-w /opt/oneghost
```

> `chmod -R go-w` 不是可选项：Debian/Ubuntu 默认 `umask 002`，clone 出来的文件带组写位，
> root 运行时会因「代码可被其他账户改写」被拒绝（见下方「配置与自定义」）。
>
> **ZIP 与 git clone 的区别**：`self-update` 需要 `.git` 目录。用 ZIP 安装时
> `self-update` 只能提示「非 git 目录」，`--rollback` 直接不可用；升级请下载新 ZIP
> 覆盖后执行 `refresh`。长期使用建议用 git clone。

```bash
# 1) 一键自检：bash -n + 全部离线测试（不需要 root、不联网）
bash tools/selfcheck.sh            # --list / --fast / --stop-on-fail

# 2) 只读环境体检 + 配置校验（零变更）
bash oneghost preflight
bash oneghost config check

# 3) 预演：确认会做什么，不落盘
sudo bash oneghost --dry-run install --all

# 4) 实装：LNMP + 站点 + HTTPS（国内机器加 --mirror cn）
sudo bash oneghost --mirror cn install --all \
    --domain example.com --email you@example.com --https

# 5) 只装运行时组合
sudo bash oneghost install --preset java --jdk-version 21
sudo bash oneghost install --with node --node-version 24

# 6) Nginx 改用官方仓库二进制并锁定到完整补丁版本
sudo bash oneghost install --with nginx --nginx-method repo --nginx-version 1.30.9
```

## 常用命令

| 目的 | 命令 |
|---|---|
| 交互向导 | `sudo bash oneghost`（首屏选快速部署或自定义安装） |
| 只读检查 | `bash oneghost preflight`、`config check`、`version-check`、`health` |
| 安装 LNMP + 站点 + HTTPS | `sudo bash oneghost --mirror cn install --all --domain example.com --email you@example.com --https` |
| 运行时组合 | `sudo bash oneghost install --preset java --jdk-version 21`、`install --with node --node-version 24` |
| 可选组件 | `install --with composer`、`install --with redis`、`install --with memcached`、`install --with postgresql --postgresql-version 16`、`install --with fail2ban` |
| 只建站 / 只开 HTTPS | `vhost --domain example.com`、`https --domain example.com --email admin@example.com` |
| 裸域跳 www | `vhost --domain example.com --www-redirect`（向导里默认推荐开启）；关掉用 `--no-www-redirect` |
| 自写伪静态 | `vhost --domain example.com --rewrite other`，再编辑生成的 `rewrite-example.com.conf` |
| 修正目录属主 | `vhost --domain example.com --fix-owner`（sudo 上传后属主变 root、PHP 写不进时用）；先 `--dry-run` 看影响范围 |
| 站点管理 | `site list`、`site show --domain example.com`、`site set --domain example.com --php-version 8.3`、`site remove --domain example.com [--purge-dir]` |
| 建站自动建库 | `vhost --domain example.com --db auto`（建库 + 建用户 + 只授权本库 + 写 600 凭据文件） |
| 站点迁移 | `site export --domain example.com [--with-db 库名]`、目标机 `site import --from 归档 [--domain 新域名]` |
| 升级回滚 | `upgrade --rollback --dry-run`、`upgrade --rollback`（按升级前快照降级软件包） |
| 慢请求定位 | `slow --by-site`、`slow --by-site --site example.com`、`slow --fpm`、`slow --json` |
| 日志查看 | `logs`、`logs --site example.com --type nginx`、`logs --site example.com --type php --follow` |
| 日志保留 | `LOG_KEEP_DAYS`（脚本 / PHP-FPM / DB 慢日志 / 托管任务日志，天）与 `NGINX_LOG_KEEP_DAYS`（Nginx 日志，天）设保留期，如 90；`auto` = 30 天 / 8 周 / 14 天。规则同时写 `rotate` 与 `maxage`，重跑 `install` / `refresh` 生效 |
| journald 上限 | 默认写托管 drop-in `/etc/systemd/journald.conf.d/99-oneghost.conf`，`SystemMaxUse=500M`（`JOURNAL_MAX_USE` 可改，`none` 恢复发行版默认）；应用 stdout/stderr 与系统日志不再无界增长，改完立即 vacuum |
| 定时任务 | `tasks list`、`tasks add --name wp-cron --schedule "*/10 * * * *" --command "..."`、`tasks run --name X`、`tasks remove --name X` |
| 站点资源 | `top-sites`、`top-sites --sort mem`、`top-sites --json`（按站点聚合 FPM 进程数 / CPU / 内存） |
| 补丁升级 | `sudo bash oneghost upgrade --dry-run`、`upgrade -y --with nginx,php,db,node,jdk,maven,redis,memcached,postgresql` |
| 跨分支升级 | `sudo bash oneghost upgrade --php-version 8.6 --node-version 26 --jdk-version 25 --maven-version 3.10.3 --nginx-version 1.31.11 --redis-version 8`（PHP 还会把托管站点切过去；菜单 3 会列出可选项） |
| 数据库跨大版本 | `sudo bash oneghost db-upgrade --db-version 9.7 --dry-run`（确认后去掉 `--dry-run`） |
| 方案自更新 | `bash oneghost self-update`（只读检查）、`sudo bash oneghost self-update -y`、`self-update --rollback`、`refresh` |
| 备份 / 恢复 | `sudo bash oneghost backup`、`restore --list`、`restore --latest-backup --only db --dry-run` |
| 状态 / 健康 | `bash oneghost status`、`status --json`、`bash oneghost health`、`health --json` |
| 卸载 | `sudo bash oneghost uninstall --with all --dry-run`、`uninstall --all`、`uninstall --purge-all --dry-run` |
| 帮助 | `bash oneghost --help`（精简，一屏看完）、`--help all`（完整）、`--list-versions`、`config show --sources` |

## 交互向导与选项关系

| 入口 | 行为 |
|---|---|
| `1` 快速部署 | 跳过 21 项路径确认，只问网络环境、可留空的域名和是否启用 HTTPS；其余采用 `versions.conf` 默认值 |
| `2` 自定义安装 | 逐项确认 21 项路径 / 运行身份 / 关键参数，再进入阶段 2 选择组件 |

阶段 0 体检不通过会直接终止；阶段 1 仅自定义安装进入；阶段 2 选择组件；阶段 3 统一复核，确认后才开始安装。任意阶段输入 `q` 或 `Ctrl-C` 可取消，确认前零变更。

关键关系：

- MariaDB / MySQL 互斥，选定一种后另一种灰显；命令行同时给出两者会直接报错。
- 站点 / HTTPS 依赖 Nginx；PHP 站点依赖 PHP-FPM；Maven 自动补齐 JDK。
- 泛域名证书必须走 DNS-01，并需要事先导出对应 DNS API 凭据。
- `--set KEY=VALUE` 优先级最高，只对本次运行生效，不写回配置。
- 完整检测项、默认值和提示文案见 [`docs/flow-install.md`](docs/flow-install.md)（阶段 0 一节）。

## 配置与自定义

```bash
# 生成 600 权限的本地配置副本
bash oneghost config init /etc/oneghost-conf
sudo bash oneghost --config /etc/oneghost-conf/versions.conf install --all

# 推荐：在配置目录写只含覆盖键的 local.conf（被 .gitignore 排除，self-update 不会动）
cat > config/local.conf <<'EOF'
PHP_VERSION_DEFAULT="8.5"
MIRROR_PROFILE="cn"
EOF

# 临时覆盖，不落盘
sudo bash oneghost --set PHP_MEMORY_LIMIT=512M install --preset web

# 校验语法 / 枚举 / 路径 / 权限，查看有效配置来源
bash oneghost config check
bash oneghost config show --sources
```

加载顺序：默认值 → `versions.conf` → `runtimes.conf` → `mirrors.conf` → `notify.conf` → `local.conf` → `--set`。配置文件只允许变量赋值与注释，不要写命令。

| 项目 | 位置 / 做法 |
|---|---|
| PHP ini | 不改编发行版 `php.ini`；只写 `99-oneghost-opcache.ini` 与 `99-oneghost.ini`（99- 前缀保证后于发行版的 `10-opcache.ini` 加载）。自定义写同目录的 `zz-oneghost-custom.ini`，已存在永不覆盖 |
| 站点目录属主 | 站点目录属于 `www:www`。Nginx worker（`nginx.conf` 的 `user`）、PHP-FPM pool（`user`/`group`）、目录属主**三者同身份**才不会 403。用 `sudo` 传文件会让新文件变 `root:root`，PHP 随即写不进去；用 `vhost --domain X --fix-owner` 递归改回（`--dry-run` 先看影响范围）。想改成"属主是你自己"见下节 |
| 站点伪静态 | 预设规则在 `rewrite-<域名>.conf`（托管，勿改）。`--rewrite` 可选 `wordpress` / `thinkphp` / `laravel` / `other` / `none` |
| 伪静态自写 | `other` 生成带 8 类示例的模板，去掉行首 `#` 即生效；另有一份 `rewrite-<域名>-custom.conf`（只生成一次，永不覆盖）|
| 站点级限制 | `open_basedir`、`error_log`、慢日志走对应 PHP-FPM pool，不写全局 ini |
| 凭据 | 数据库密码落 `/root/.oneghost_db_credentials`（600）；webhook 地址属于凭据，不要提交到公开仓库；填了真实地址后执行 `chmod 600 config/notify.conf`（`config check` 会对宽松权限告警），发送时 URL 走 600 临时 curl 配置，不出现在 `ps` 命令行 |
| 代码属主（root 运行） | `sudo` 下运行时会检查代码目录与 `lib/common.sh`：**符号链接一律拒绝**；**组/其他可写一律拒绝**；属主必须是 root 或触发 `sudo` 的那个用户。`git clone` 到家目录再 `sudo bash oneghost ...` 属于合法用法。Debian/Ubuntu 默认 `umask 002` 会 clone 出组可写文件，先执行 `chmod -R go-w .`。确需绕过（如仓库由第三方账户维护）：`OG_ALLOW_UNSAFE_CODE=1 sudo -E bash oneghost ...`（普通 `sudo` 不保留环境变量，必须加 `-E`） |

### 本批次引入的行为变更

以下默认值/行为与上一版不同，升级后需要留意：

| 项 | 变更 | 如何调整 |
|---|---|---|
| 数据库非回环绑定 | `DB_BIND_ADDRESS` 不是回环地址时，写入配置前要求**交互输入 `yes`**；`-y` 不足以跳过。无人值守环境会直接中止 | 交互机器按提示输入；CI / 定时任务设 `DB_BIND_FORCE=yes` 或传 `--force` |
| Redis 源码版内存 | 默认写入 `maxmemory 256mb` + `allkeys-lru`，重跑会把既有实例的缓存容量**截断到 256MB** | 改配置里的 `REDIS_MAXMEMORY`（如 `1gb`）后重跑；不需要上限时设为空 |
| Redis 密码 | `REDIS_REQUIREPASS` 默认为空（不认证，兼容旧客户端）；一旦设置，`redis.conf` 变 `0640` 并 `chgrp` 到 redis 组 | 客户端连接串需带密码；`REDIS_REQUIREPASS=""` 可关闭 |
| `health` 退出码 | 只返回 `0`（正常）/ `2`（严重），**不再返回 `1`** | 依赖 `$? -eq 1` 判断告警的监控改读 `state/health-last` 或 `--json` 的 `severity` |
| Nginx 并发推导 | `worker_connections` 由内存/核数推导（1G 2C ≈ 16384），auto 上限 60000 给文件句柄留余量 | 显式设 `NGINX_WORKER_CONNECTIONS` |
| PHP-FPM 并发上限 | 新增 `PHP_FPM_MAX_CHILDREN`（auto/1-200）：默认仍按 `MemTotal 60% / (memory_limit+24MB)` 推导；高并发站点可显式设 20/30，仍会按 60% 预算告警 | 在 `config/versions.conf` 设置后重跑 `vhost` / `config` 生效 |
| Nginx 未知 Host | 新增 80 端口 `444` 兜底 server，未匹配的 Host 不再回落到某个站点 | 需要保留旧行为时在站点里显式 `server_name _;` |
| Nginx 限流 | `NGINX_LIMIT_ENABLE=yes` 目前只影响 fail2ban 的 `nginx-limit-req` jail 开关，**站点模板尚未注入 `limit_req`**，限流实际不生效 | 需自行在站点伪静态里写 `limit_req`；见「限流」一节 |
| 备份默认内容 | `BACKUP_INCLUDE_CREDS` 默认不含数据库 root 凭据 | 需要连凭据一起备份时设为 `yes`（注意备份包安全性） |
| `fail2ban` 限流 jail | 限流未开启时不再生成 `nginx-limit-req` jail | 开启限流后自动恢复 |
| Nginx systemd 单元 | 强化为 `PrivateDevices` / `ProtectSystem` / `NoNewPrivileges` / `RestrictAddressFamilies` 等 | 若目标机 nginx 启动失败（`/dev` 非常规挂载、或需要额外地址族），用 `systemctl edit nginx` 覆盖该指令 |
| Nginx 临时目录 | 固定为 `/var/lib/nginx/{client_body,proxy,fastcgi,uwsgi,scgi}` 并预创建（父 0755 / 子 0700 / 属主 `RUN_USER`，默认 www；放在 `/usr`、`/boot` 下会被直接拒绝），不再跟随安装前缀：`ProtectSystem=full` 下 `/usr` 只读，旧默认值会让大上传与大 PHP 响应在运行期 500（EROFS）。同时保留创建 `$NGINX_PREFIX/*_temp` 兼容目录，避免旧 unit drop-in 的 `ReadWritePaths` 指向缺失路径导致启动报 226/NAMESPACE | 需要换盘时在配置里追加 `NGINX_TMP_DIR=/data/nginx-tmp` 后重跑；`oneghost health` 会核对目录可写性 |

### 站点目录属主与上传方式

默认 `www:www`，Nginx 与 PHP 都是这个身份，目录就归它。

**日常上传文件最省心的做法**是用 `sudo` 传完后跑一次修正：

```bash
sudo bash oneghost vhost --domain example.com --fix-owner --dry-run   # 先看影响范围
sudo bash oneghost vhost --domain example.com --fix-owner
```

它只改属主、不递归改文件权限（不会破坏你设的 `600` 配置/私钥），并拒绝 `/`、`/etc`、`/usr`、`/var`、`/root` 等系统目录。

**如果希望站点目录归你自己**（便于直接编辑、跑 `git pull`），需要**三步齐全**，
缺任何一步都会静默失败——文件能上传、PHP 却写不进去：

```bash
sudo chown -R youruser:www /data/wwwroot/example.com
sudo chmod 2775 /data/wwwroot/example.com        # 2 是 setgid：新子目录自动继承 www 组
sudo usermod -aG www youruser                    # 之后必须重新登录
```

实测各步缺失的结果：

| 配置 | 新建目录属主 | PHP 能否写入 |
|---|---|---|
| 只 `chown youruser:www` + `775` | `youruser:youruser 755` | 否 |
| 加 `umask 002` 但未加 www 组 | `youruser:youruser 775` | 否（组不是 www） |
| 加了组但未重新登录 | `youruser:youruser 755` | 否 |
| 三步齐全 | `youruser:www 2775` | 是 |

最常见的坑是 `usermod -aG` 之后没重新登录：`id` 里看不到 www 组，配置看着全对却不生效。
另外 `site export` / `site import` 恢复后属主会回到 `www:www`，自定义属主需重新设置。

本脚本不提供自动化该模式的命令：它的三个前提无法自动保证，配错时表现为
"上传能用但 PHP 写不进"，排查成本高于直接用 `--fix-owner`。

## 备份、恢复与健康检查

| 功能 | 行为 |
|---|---|
| `backup` | 交互式入口（现状 + 菜单）；**可选备份内容**（全部 / 只数据库 / 只站点 / 自定义逐项挑选）、**可选备份位置**（`--backup-dir`）；配置 + 全库或指定库 + PostgreSQL + 指定站点；生成 `.backup-meta`、`MANIFEST`、`SHA256SUMS`；备份前检查磁盘，失败自动清理残缺目录，完成后给出体积与耗时 |
| `restore` | 支持 `--list`、`--from`、`--latest-backup`；`--only` 可选 `all`、`db`、`config`、`sites`。恢复前先做安全备份；配置恢复跑 `nginx -t`，失败自动回滚 |
| `health` | 检查服务、80/443、根分区、内存、证书剩余天数、最近完整备份、待重启标记、日志轮转（logrotate 是否安装 / 是否在跑）、托管 PHP / JDK 安全基线；文本或 `--json`；退出码 0 正常或告警 / 2 严重；同一问题 12 小时告警节流 |
| 定时任务 | `BACKUP_SCHEDULE=yes` 维护每日备份 timer；`HEALTH_SCHEDULE=yes` 维护每日健康检查 timer |
| 基线备份 | `install` 成功后自动做一次（已有备份则跳过）；失败只告警，不影响安装结果 |
| 保留策略 | `BACKUP_KEEP_DAYS` 选保留天数（3/7/14/30/90/自定义）；`BACKUP_KEEP_COUNT=auto` 即天数×2，也可写显式份数。清理语义为「先按天数筛，再按份数截断」 |
| 失败追踪 | 记录连续失败次数（含锁冲突跳过）；`health` 在连续失败达到 `HEALTH_BACKUP_FAIL_TOLERANCE`（默认 2）时告警、再多一次时严重；设 1 即严格模式 |
| 系统基线 | `SYSCTL_TUNE`、`SWAP_SIZE`、`AUTO_SECURITY_UPDATES`、`JOURNAL_MAX_USE` 写托管配置；卸载只清理托管内容 |

> 备份的设计取舍（为什么保留策略改了语义、为什么 verify 不导入、
> 为什么站点保持默认不备）见 [docs/backup-design.md](docs/backup-design.md)。

恢复同样有交互菜单（不带 `--from` / `--latest` 时自动进入）：

```
sudo bash oneghost restore
  ===== OneGhost 恢复 =====
  1) run-20261128-185332  2026-11-28 18:53  manual     47MB  配置 · 库:app_db,blog_db · 站点:example.com
  2) run-20261128-180000  2026-11-28 18:00  scheduled  45MB  配置 · 全库
  ↓ 选中后
  1) 全部恢复（按备份范围）
  2) 只恢复数据库
  3) 只恢复站点
  4) 只恢复配置
  ↓ 最后展示「将覆盖什么」并要求输入 yes
```

备份列表直接显示时间、来源、体积与**内容范围**，不必先 `--list` 再拼 `--from`。

选择性备份（只手动备份可选，定时备份始终全量）：

```
sudo bash oneghost backup
  1) 立即备份
     ↓
  ===== 选择备份内容 =====
    1) 全部（配置 + 数据库 + 站点）
    2) 只备份数据库     → 列出业务库（隐藏 mysql/sys 等系统库）含大小，可多选
    3) 只备份站点       → 列出站点目录含大小，可多选
    4) 自定义（逐项挑选）
```

单库备份用 `mysqldump --databases`（含 `CREATE DATABASE`），恢复时可直连导入。
范围记录在 `.backup-meta` 的 `BACKUP_DB_SCOPE` / `BACKUP_DB_NAMES` 等字段；
从选择性备份恢复时会先展示「将覆盖 X、Y，其他库保持现状」并要求确认。

备份可恢复性验证：

```bash
sudo bash oneghost backup --verify     # 验证最近一次完整备份
```

只做结构校验（SHA256 → gzip 完整性 → dump 头部 → 版本兼容 → 语句结构），**不连接数据库执行任何 SQL**。
全量导入需要改写 dump 里的库名，而数据内容可能包含相同字符串，改写有误伤风险——验证功能不该比被验证对象更危险。
**这是结构验证，不保证数据内容无误**；建议定期在测试机做一次真实恢复演练。

交互入口的兼容策略（不会让 cron / 脚本卡在菜单）：`--yes`、`--quiet`、`BACKUP_KIND=scheduled`、
`--dry-run`、或 stdin 不是终端时，直接备份不弹菜单。

PHP 安全基线：`health` 按已安装的 PHP-FPM / CLI 分支，对照 `config/security.conf` 的最低修复版本（当前为 8.2.36 / 8.3.37 / 8.4.28 / 8.5.13 / 8.6.0）；低于基线告警，升级后需重启对应 PHP-FPM。

JDK 安全基线：`health` 扫描 `/usr/local/jdk/*`（含 `current` 与历史残留目录），对照 `config/security.conf` 中每个大版本的最低修复版本。低于基线时，x86-64 且具备 AVX-512 VBMI 指令集的机器记告警；ARM64 或缺少对应指令集时降为提示。告警只读、不自动升级，也不改用户 JVM 参数；`JDK_SECURITY_ALERT_LEVEL=crit` 可把受影响场景提升为严重。

## 限流（不做 WAF，给你基础方案）

OneGhost 不提供 WAF / 防 CC 组件（理由见 [roadmap 的「明确不做」](docs/roadmap.md)）。
下面两段是 Nginx 官方自带能力的示例，可直接放进站点配置的 `server { }` 里；
`limit_req_zone` / `limit_conn_zone` 必须写在 `http { }` 层，建议放
`/etc/nginx/conf.d/` 下的独立文件（本脚本不托管该文件，也不会覆盖它）。

```nginx
# /etc/nginx/conf.d/ratelimit.conf（http 层，全局共享计数）
limit_req_zone  $binary_remote_addr zone=perip:10m rate=10r/s;
limit_conn_zone $binary_remote_addr zone=connperip:10m;
```

```nginx
# 站点 server { } 内
limit_req  zone=perip burst=20 nodelay;   # 每秒 10 次，突发 20
limit_conn connperip 20;                   # 单 IP 并发连接上限
limit_req_status 429;                      # 超限返回 429 而非默认 503
```

调参要点：`rate` 按业务正常峰值的 2–3 倍设置；对 API 与静态资源分别设限
（静态可放宽或只做 `limit_conn`）；改完执行 `nginx -t && systemctl reload nginx`。
真正的 CC 防护需要识别行为特征，超出 Nginx 自身能力，请交给上游 CDN / 云 WAF。

## HTTPS 与续期

- acme.sh 固定为 tag `v3.1.8`，归档与单文件放在 `vendor/`，按固定 SHA256 校验；`--mirror cn` 优先走 Gitee 固定副本，官方 GitHub 同 tag 兜底，失败再退单文件版。单文件版只支持 webroot / standalone，DNS-01 泛域名需要完整 tarball。
- 续期统一由 `tools/renew-all.sh` 承担：systemd timer 优先、cron 兜底；同时看 `acme.sh --renew` 退出码和续期后证书剩余天数，能抓到「返回 0 但证书没换上」的假成功。未续到新证书时跳过部署与 reload，多张证书同时续期只 reload 一次。
- 告警支持企微 / 钉钉 / 飞书 / Slack webhook 与邮件，带 12 小时节流。

**站点启用了「裸域 301 到 www」时，证书必须覆盖 www**：用户实际访问的是
`https://www.example.com`，缺了它的证书就是主站不匹配。这种情况下 www 从
「可选」变成「必须」——解析不到会直接中止签发，并提示补 A/AAAA 记录或先
`--no-www-redirect`。`--no-www` 与该跳转互斥，会明确报冲突而不是静默忽略。

```bash
# 普通站点 / 泛域名示例
sudo bash oneghost https --domain example.com --email admin@example.com
sudo bash oneghost https --domain example.com --issue-mode dns \
    --dns-plugin dns_ali --wildcard --email admin@example.com
```

## 方案自更新

```bash
bash oneghost self-update             # 只读检查
sudo bash oneghost self-update -y     # ff-only 合并 + 配置备份 + 代码快照 + refresh
sudo bash oneghost self-update --rollback
sudo bash oneghost refresh            # 只重建托管系统配置
```

- `self-update` 只更新代码 / 模板 / 文档，不改组件版本、不安装组件。
- 工作区有受跟踪改动或与远端分叉时拒绝执行；`config/local.conf` 作为本机覆盖层不随代码更新丢失。
- `refresh` 只重建 Nginx / PHP / systemd / 证书续期 / 定时任务等托管配置，不重写站点 vhost、不碰用户手写文件、不改软件源。
- 国内网络建议 `origin` 指向 Gitee（菜单 6 与 `git pull` 都走 `origin`）；GitHub 留作备用远程。

**自更新检查失败？** 九成是这两个原因：

| 现象 | 原因 | 处理 |
|---|---|---|
| `could not read Username for 'https://...'` | remote 是 HTTPS，匿名拉取要凭证 | 改用 SSH：`git remote set-url origin git@gitee.com:nevell/oneghost.git` |
| `SSL_ERROR_SYSCALL` / `fetch 超时` | 到 GitHub 的网络不稳 | 先 `git remote -v` 确认地址；国内建议 origin 指向 Gitee，GitHub 留作备用 |

超时默认 60 秒（`OG_SELF_UPDATE_FETCH_TIMEOUT=数字` 可调）。检查失败不会改动任何系统文件。

## 卸载与安全边界

```bash
sudo bash oneghost uninstall --with all --dry-run
sudo bash oneghost uninstall --with nginx,php,db
sudo bash oneghost uninstall --all
sudo bash oneghost uninstall --purge-all --dry-run
```

- 只删首行含 `Managed by oneghost` 的配置；没有托管标记的文件当成用户资产，清单里点名保留。
- 路径护栏拒绝 `/`、`/usr/local`、`/etc/nginx`、`/var/lib` 等目录、含 `..`、相对路径和含空白的目标。
- 删配置与编译目录前先打包到 `$BACKUP_ROOT/run-<时间戳>/uninstall-*.tar.gz`；含数据删除时即使加了 `-y` 也要再输入 `yes`。
- 默认保留站点目录、数据库数据与 acme.sh 本体；证书属于站点 / `https` 托管范围，随对应范围删除；`--purge-all` 才会连 acme.sh 一起清空，并先还原被镜像加速改写的系统源。

## MySQL ↔ MariaDB 兼容性

两者共享大量 SQL 语法，但**不是版本号一一对应**。按 GA 时间看，MySQL 8.0（2018-04）
与 MariaDB 10.3～10.5 同期；本脚本可选的 MariaDB 10.11 / 11.4 / 11.8 / 12.3
在语法层面都已覆盖 8.0 的常用特性（CTE、窗口函数、JSON 函数、生成列、不可见列）。

**切换前必须检查这三个差异**，它们比 SQL 语法更容易咬人：

| 差异 | 影响 | 处理 |
|---|---|---|
| `caching_sha2_password` | MySQL 8.x 默认认证插件，MariaDB 不支持 | 迁移后把账号改成 `mysql_native_password` 或 MariaDB 的 `ed25519`；应用连接串同步调整 |
| `utf8mb4_0900_ai_ci` | MySQL 8.0 新增的排序规则，**MariaDB 完全没有** | 建表 / 建库语句里出现它会导致 MariaDB 报 `Unknown collation`；改成 `utf8mb4_unicode_ci` |
| 原子 DDL | MySQL 8.0 特性，MariaDB 部分支持 | 不影响日常 SQL，只影响崩溃恢复行为；有强一致性要求时评估 |

本脚本生成的 `db-tuning.cnf` 固定用 `utf8mb4_unicode_ci`，正是为了让同一份配置在
两种数据库上都能启动——**不要改成 `utf8mb4_0900_ai_ci`**，否则在 MariaDB 上会直接起不来。

迁移前的自查：

```bash
# 1) 找出用了 0900 排序规则的库表
SELECT TABLE_SCHEMA, TABLE_NAME, TABLE_COLLATION
FROM information_schema.TABLES
WHERE TABLE_COLLATION LIKE '%0900%';

# 2) 找出用 caching_sha2_password 的账号
SELECT user, host, plugin FROM mysql.user WHERE plugin = 'caching_sha2_password';
```

> 从 MySQL 8.0 迁到 MariaDB 属于跨产品迁移，本脚本的 `db-upgrade` / `db-downgrade`
> 只管同一产品内的跨大版本，**不处理产品间迁移**。正确路径是：`backup` 逻辑备份 →
> 卸载旧产品 → 安装新产品 → `restore` 导入，并在导入前按上表改掉不兼容的定义。

## 自检与排错

```bash
bash tools/selfcheck.sh            # bash -n + 全部离线测试 + 汇总
bash tools/selfcheck.sh --list     # 列出检查项
bash tools/selfcheck.sh --fast     # 跳过长测试
bash tools/check-versions.sh       # 核查各组件是否落后于上游（只读，不联网也能跑）
```

`tools/check-versions.sh` 与 `oneghost version-check` 分工不同：

| 工具 | 查什么 | 数据源 |
| --- | --- | --- |
| `check-versions.sh` | **补丁号**（8.4.27 → 8.4.28）、各分支最新版 | 上游发布页 / API |
| `oneghost version-check` | **产品生命周期**（EOL 日期、是否停止维护） | endoflife.date |

```bash
bash tools/check-versions.sh              # 全部组件
bash tools/check-versions.sh php nginx    # 只看几个
bash tools/check-versions.sh --json       # 机器可读
```

脚本只把事实列出来，不替你决定该不该升——LTS 与 rolling 的区别（如 MariaDB 13.x 是 rolling 而非 LTS）、新大版本的兼容性影响，仍需人工判断。

- 依赖分必需 / 仅编译 Nginx 需要 / 可选三档；可选依赖装不上只告警，不中止。
- 包名按发行版多候选回落（如 `pkgconfig → pkgconf-pkg-config`），失败时回显 dnf / apt 原始报错与下一步。
- 国内镜像导致仓库 404 时加 `--no-mirror` 重跑；被改写的系统源会保留 `*.oneghost-orig`，失败按阶段还原。
- Nginx 编译依赖缺失时，Debian / Ubuntu 装 `libpcre2-dev zlib1g-dev libssl-dev`，RHEL 系装 `pcre2-devel zlib-devel openssl-devel`。
- 装到一半失败：修好原因后重跑同一条命令即可，已完成的组件按状态标记跳过，用户配置不会覆盖；完整日志在 `/var/log/oneghost/`。

## 目录结构

```text
oneghost                    主入口：参数解析、动作分发、交互向导、config 子命令入口
webstack.sh                 兼容入口：转发到 oneghost（旧脚本无需改动）
VERSION                     方案版本号
README.md                   项目说明
LICENSE                     MIT 许可证
config/
  versions.conf runtimes.conf mirrors.conf notify.conf security.conf
docs/
  startup-flow.md flow-install.md flow-uninstall.md flow-selfupdate.md
  flow-db-upgrade.md flow-cli.md verification-log.md roadmap.md
  audit-2026-11-11.md backup-design.md color-style.md false-positives.md openeuler.md
lib/
  common.sh progress.sh components.sh runtime.sh version_pin.sh composer.sh app.sh
  redis.sh memcached.sh postgresql.sh fail2ban.sh version_check.sh upgrade.sh
  selfupdate.sh migrations.sh config_cmd.sh preflight.sh wizard.sh mirror.sh
  nginx.sh php.sh db.sh backup.sh health.sh doctor.sh jdk_security.sh php_security.sh
  sysbaseline.sh vhost.sh https.sh syssec.sh uninstall.sh notify.sh slow.sh
  tasks.sh logs.sh topsites.sh
templates/
  配置模板（以目录实际文件为准）：Nginx 主配置、vhost、SSL、ACME、FPM pool、PHP ini、伪静态、
  systemd unit、日志轮转、数据库调优、登录环境脚本
tools/
  renew-all.sh reset-db-password.sh selfcheck.sh sync-acme.sh check-versions.sh oneghost-completion.bash
vendor/
  acme.sh acme.sh.sha256 acme.sh-v3.1.8.tar.gz acme.sh-v3.1.8.tar.gz.sha256 acme.sh.version LICENSE.acme.sh README.md
tests/
  离线测试，由自检脚本统一调度
```

## 已知限制 / 上生产前必读

| 级别 | 项 |
|---|---|
| **High** | 已在 Debian 13 / Rocky Linux 10.2 aarch64 容器验证 LNMP、站点、备份恢复、PostgreSQL 与 MariaDB 11.8→12.3；仍未在真实目标机验证：MySQL 8.4→9.7 的数据目录升级、Debian 系 MariaDB 跨大版本原地包升级、SELinux Enforcing、公网 ACME 签发、Rocky 10 上的 MySQL 8.4、Node.js / JDK / Maven 真实下载安装、Composer 真实 phar 下载。上生产前请在同版本预发布机完整演练安装 + 重启 + 备份恢复。 |
| **Mid** | `upgrade` 默认只做同分支补丁；可用 `--php-version` / `--node-version` / `--jdk-version` / `--maven-version` / `--nginx-version` / `--redis-version`（源码版）跨分支（PHP 会把托管站点切过去）；数据库跨 minor / 大版本用 `db-upgrade --db-version <目标>`。`db-upgrade` 会强制全库逻辑备份，备份失败即中止；升级中数据库停机，数据字典升级不可逆，失败只能按备份恢复，不能二进制降级。 |
| **Mid** | Node.js / JDK / Maven 仅适配 Linux x64 / aarch64；无 musl / Alpine、armv7 / 32 位适配，不支持的架构会明确报错。JDK 的 SHA256 校验默认开启（多一次 Adoptium assets API 请求）；内网无法访问该 API 时可关闭校验或降低严格模式。 |
| **Mid** | sury / ondrej / remi / repo.mysql.com 的 URL 与包名随发行版变化；脚本逐包探测，缺包告警跳过。MySQL 9.7 仓库在部分发行版尚未提供。RHEL 系写 MySQL yum 源时会校验公钥有效期与签名 UID，失效时从镜像或官方目录索引挑最新有效公钥。 |
| **Mid** | MariaDB 12.3 的官方 `mariadb_repo_setup` 依赖 `dlm.mariadb.com`；国内网络解析不了时，`--mirror cn` 会直写国内镜像 APT 源并导入官方签名公钥。RHEL 衍生版不跑 repo_setup，而是映射 EL 主版本后直接写托管 yum 源。 |
| **Low** | Redis `auto` 走发行版仓库；RHEL 10 起发行版用 Valkey 替代 Redis（协议兼容），脚本自动选择可用包。源码版使用独立服务 `redis-oneghost` 与 `/var/lib/redis-oneghost`，不自动迁移发行版数据。 |
| **Low** | Memcached 无认证，托管 drop-in 强制只监听回环地址并关闭 UDP；PostgreSQL 只通过 `ALTER SYSTEM` 追加 `listen_addresses` / `port`，不改 `postgresql.conf` / `pg_hba.conf`，需要远程访问时请自行配置并放行防火墙。 |
| **Low** | 运行时升级只替换目标版本目录与 `current` 软链，旧版本目录不自动清理；`/etc/profile.d` 环境脚本只对加载它的登录 shell 生效，zsh 等环境需手动 `source` 才能获得 `JAVA_HOME` / `MAVEN_HOME`（命令由 `/usr/local/bin` 软链兜底）。 |
| **Low** | `health` 的 JDK 安全基线只检查本脚本托管的 `/usr/local/jdk/*` 目录与 `current`，不扫描系统其它 Java 进程、应用自带 JRE 或容器内运行时；基线数据随方案版本更新，不自动联网拉取 CVE。 |
| **Low** | `--force` 会覆盖无托管标记的用户配置（仍先备份）；Ubuntu 的 ondrej PPA 无可靠国内镜像，启用 `cn` 时改用 sury；`config show` 只展示内置的已知键，其它变量用 `config get KEY`。 |
| **Low** | Nginx `repo` 模式需要完整补丁号；官方仓库只保留当前可见的包版本。仓库裁剪目标版本时会失败并列出可用版本，可改版本、切回 `source` 或显式开启 `NGINX_SOURCE_FALLBACK=yes`。首次接管发行版主配置会备份为 `nginx.conf.oneghost-pkg-orig`。 |
| **Low** | `health` 的 PHP 安全基线只检查本机已安装的 PHP-FPM / CLI 分支，不检查容器内独立 PHP 或应用自带运行时；基线数据随方案版本更新。 |
| **Mid** | `site import` 不会自动导入数据库：归档里的 `db/*.sql.gz` 只解出到备份目录并打印恢复命令，覆盖目标库是不可逆操作，必须由管理员执行。导入默认不覆盖已存在站点或非空根目录（需 `--force`），证书默认不恢复（域名可能已变，用 `--with-cert`）。站点里的绝对路径按目标机的 `WEB_ROOT_BASE` 重新落位。 |
| **Mid** | `upgrade --rollback` 只按快照降级**软件包**：node / JDK / Maven 与源码编译组件不走包管理器，需手工重装旧版本；数据库与 Redis 的**数据目录不还原**，若新版本已迁移数据文件，必须从备份恢复数据。旧版本若已从仓库缓存清除，降级会失败并如实报错。快照只保留最近一次 `upgrade` 的起点版本。 |
| **Low** | `slow` 的数据库慢查询按 SQL 里的 `/* site:<域名> */` 注释聚合；系统无法自动得知站点与库的关系，**应用侧必须自带该标记**，否则归入「未标记」。站点名由 PHP-FPM pool 的 `env[ONEGHOST_SITE]` 提供。未标记比例高时先检查应用是否加了注释，而不是怀疑采集。 |
| **Low** | JDK `pin` 依赖 Adoptium 当前可解析的构建；历史精确补丁若已不在 latest/feature API 中会失败并提示改用主版本，不能伪造下载地址。PHP `pin` 只锁定 cli/fpm/common/mysql 等核心包，PECL / 扩展版本仍独立。 |

## 文档

- [启动流程索引](docs/startup-flow.md) —— 入口；按动作分到 flow-install / flow-uninstall / flow-selfupdate / flow-db-upgrade / flow-cli
- [验证记录（历史）](docs/verification-log.md) —— 每条规则当时的踩坑与验证方式
- [迭代路线图](docs/roadmap.md)
- [全项目审计报告](docs/audit-2026-11-11.md)
- [备份设计取舍](docs/backup-design.md)
- [配色规范](docs/color-style.md) —— 新增终端输出前先读，改动配色时同步更新
- [已知误报清单](docs/false-positives.md) —— 审计时先对照，避免重复排查同一批「看起来像 bug」
- [openEuler 支持说明](docs/openeuler.md) —— 16 个实测踩坑与排查顺序；在 openEuler 上报错先读这份
- 帮助：`bash oneghost --help` 精简版（约 40 行）／`--help all` 完整版
- 完整选项：`bash oneghost --help all`、`bash oneghost --list-versions`
- 自检项：`bash tools/selfcheck.sh --list`

## 许可证

[MIT](LICENSE) © 2026 nevell。可自由使用、修改、商用与再分发，只需保留版权与许可声明。

`vendor/` 下是上游 acme.sh 的原样副本（GPL-3.0-only），单独保留其 `LICENSE.acme.sh` 与版权声明；它以独立进程被调用，属于 GPL 聚合，不影响本项目自身的 MIT 授权。

## 参与贡献时请注意

本仓库是**公开仓库**，提交上去的内容会永久留在 Git 历史里（即使事后删除文件，历史中仍可检索到）。请勿提交真实的 webhook 地址、API 令牌、数据库密码、私有镜像地址或生产环境配置。

`.gitignore` 已排除 `*.local.conf`、`*.cred`、`*.secret`、`*_token.txt` 等常见凭据文件名，但**不能替代人工检查**——提交前请自己看一眼 `git status` 与 `git diff`：

```bash
# 提交前自查：确认暂存区里没有疑似凭据
git diff --cached | grep -inE 'webhook|token|secret|password|api[_-]?key|BEGIN .*PRIVATE KEY'
```

只想改本机配置、不打算提交的，写进 `config/local.conf`（已被忽略）或使用 `--config` 指向仓库外的文件。

**把本脚本装到生产机后**，同样注意：`/root/.oneghost_db_credentials` 为 `600`、SSL 私钥 `600`、备份归档 `600`，不要把它们拷进任何会公开的位置。
