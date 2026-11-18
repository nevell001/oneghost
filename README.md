# webstack

类 oneinstack 的 Web 运行环境部署脚本。把 **Nginx + PHP-FPM + MySQL/MariaDB/PostgreSQL + Node.js / JDK / Maven + Redis / Memcached + Composer + 站点/虚拟主机 + HTTPS 证书与自动续期**，做成一套可单装、可组合、可重复执行、且每一步都说清楚在做什么的 Bash 工具。

> 定位：面向全新或半全新的 Linux 服务器，用「配置文件 + 模板」描述目标状态。它不是配置管理平台，**不接管你已有的手工配置**。

---

## 特性

- **自由组合**：`nginx` / `php` / `mariadb` / `mysql` 单独装或任意组合，也可 `--all` 一键装
- **扩展组件一等公民**：Node.js / JDK / Maven / Redis / Memcached / PostgreSQL 与 LNMP 同一套安装、清单、进度、状态、汇总与卸载；Node.js / JDK / Maven 下载官方预编译包（Node.js 官方 / Adoptium Temurin / Apache Maven），装到 `/usr/local/<id>/<ver>` 并维护 `<id>/current` 软链、`/usr/local/bin` 命令软链与 `/etc/profile.d` 环境脚本；Maven 自动补齐 JDK；`--preset node|java|full` 一条命令切换组合
- **Composer（可选）**：`--with composer` 安装固定版本 phar 到 `/usr/local/bin/composer`，下载后强制校验配置中的 SHA256；依赖 PHP CLI（已有 `php` 命令时不重复装 PHP 服务）；不自动 `self-update`，升级走 `upgrade --with composer`；卸载只删脚本托管的那一个文件
- **fail2ban（可选）**：`--with fail2ban` 安装发行版包，写托管 `/etc/fail2ban/jail.d/99-webstack.local`（默认 `sshd` / `nginx-http-auth` / `nginx-limit-req`，`ignoreip` 从配置读取）；**默认 `FAIL2BAN_ENABLE=no` 只写配置不启用**，开启前检查 SSH 登录方式，检测到密码登录仍可能可用时中止，避免误封锁死；卸载只停脚本启用的服务、卸脚本装的包、删托管 jail
- **Memcached（可选）**：`--with memcached` 安装发行版包，写托管 systemd drop-in（`/etc/systemd/system/memcached.service.d/99-webstack.conf`），**只监听 `127.0.0.1:11211`、关闭 UDP**、无认证；不改 `/etc/memcached.conf` / `/etc/sysconfig/memcached`；本机已有实例只沿用不接管；卸载只删脚本托管的 drop-in 与本脚本安装的包
- **PostgreSQL（可选）**：`--with postgresql` 安装发行版包（Debian/Ubuntu `postgresql`、RHEL/Rocky `postgresql-server`），**只监听 `127.0.0.1:5432`**；不直接改发行版 `postgresql.conf` / `pg_hba.conf`，监听地址与端口通过 `ALTER SYSTEM` 写入 `postgresql.auto.conf`。RHEL 系首次自动 `postgresql-setup --initdb`，Debian 则按需 `pg_createcluster`；检测到 PHP-FPM 时自动补对应版本的 `pdo_pgsql`；本机已有实例只确保服务运行、不接管配置；备份走 `pg_dumpall`（排除 `postgres` / `template0` / `template1` 并过滤 bootstrap 角色 `postgres`，恢复前断开其它用户库的活跃连接；生产恢复建议先停应用，避免连接池重连竞争），跨大版本只支持 dump/restore，不做原地 `pg_upgrade`
- **应用服务（app）**：`app add|list|remove` 为 Node.js / JAR 生成托管 `webstack-<name>.service` + 环境文件；固定 `Restart=always`、日志走 journald；写盘前检查端口占用；`app remove` 只删托管 unit / 环境文件，不碰应用目录与数据
- **主菜单同级组件**：Nginx / PHP / MariaDB / MySQL / Node.js / JDK / Maven / Redis / Memcached / PostgreSQL / Composer / fail2ban 全部直接列在阶段 2 主菜单，不再套二级菜单；按 Web / 数据库 / 缓存 / 运行时 / 站点与安全分组排列
- **组件注册表**：组件的版本键、清单名、安装函数、依赖与进度权重集中注册在 `lib/components.sh` / `lib/runtime.sh` / `lib/composer.sh` / `lib/fail2ban.sh` / `lib/memcached.sh` / `lib/postgresql.sh`；新增组件只注册描述符，安装清单、进度预算、状态与卸载自动适配
- **配置工具**：`config show` 列出有效配置与来源（default / file / cli）、`config show --json` 机器可读、`config check` 校验语法/枚举/路径/权限、`config init` 生成 600 权限副本、`config get` / `config path`；`--set KEY=VALUE` 临时覆盖，不写回文件；`bash tools/webstack-completion.bash` 提供 Tab 补全
- **透明**：`--trace` 把长命令输出实时镜像到终端（同时仍写日志）；安装结束列出「本次写入的每个文件」与备份位置；`--dry-run` 严格零系统写入（日志写临时文件）；`--version` 打印代码指纹与配置路径；配置加载了哪几个文件、用了哪些 `--set` 都打在启动横幅里
- **版本可选**：Nginx 精确到补丁号（源码编译），PHP 与数据库按分支选（官方/第三方仓库），Node/JDK 按 LTS 主版本自动取最新补丁，Composer 固定完整版本 + SHA256
- **版本体检 / 补丁策略**：`version-check` 只读对比「配置基线 / 本机已装 / 上游最新 / EOL」；`RUNTIME_PATCH_POLICY=latest` 让重跑 install 时同一 LTS 主版本的 Node/JDK 补丁自动跟上（`keep` 可锁定）
- **半年/一年后的补丁升级**：`upgrade` 只处理已安装且脚本托管的组件，默认只做**同分支补丁**（Nginx 1.30.x、PHP 8.4.x、DB 同版本线、Node 24.x、JDK 21.x、Maven 3.9.x、Redis 同大版本、Memcached / PostgreSQL 发行版包、Composer 固定版本）；先打印计划，`--dry-run` 零写入，`-y` 直接执行
- **数据库跨大版本升级**：`db-upgrade --db-version 9.7` 处理 MySQL 8.4→9.7、MariaDB 12.3→13.x 这类跨版本线升级：先做可登录性与目标版本预检 → 备份配置与全库数据（gzip 校验）→ 停服 → 切换脚本托管的官方仓库 → 升级服务端包 → 启动并登录回读，MariaDB 还会自动执行 `mariadb-upgrade`；备份失败立即中止，且不会把旧实例改到一半。数据字典升级不可逆，失败时按日志用备份恢复，不自动降级
- **方案自更新**：`self-update` 默认只读检查，`-y` / `--apply` 执行（ff-only 合并 + 配置备份 + 代码快照 + 用新代码 refresh），`--rollback` 回退；工作区脏或与远端分叉时拒绝执行；`refresh` 只重建托管系统配置，不装组件、不改站点 vhost；`config/local.conf` 作为本机覆盖层不随更新丢失
- **缓存与扩展**：opcache / apcu / redis / memcached，以及 curl / mbstring / gd / zip / bcmath / intl / xml / soap / sockets / pcntl / exif / imagick / fileinfo / pgsql 等常用 PHP 扩展
- **站点**：独立 PHP-FPM pool、fastcgi 片段、纯静态站点、HTTP→HTTPS 跳转、独立日志
- **HTTPS**：acme.sh 签发（webroot / standalone / DNS-01 泛域名）、部署、每日自动续期、续期失败告警（企微/钉钉/飞书/Slack webhook 或邮件）
- **分阶段启动**：首屏选择「快速部署 / 自定义安装」→ 阶段 0 自动体检（发行版 / 架构 / 用户与权限 / 磁盘 / 端口 / 组件现状：Nginx 来源、PHP-FPM 版本、数据库类型与运行状态、PostgreSQL 现状 …）→ 阶段 1 安装路径与全局配置（仅自定义）→ 阶段 2 可选组件清单 → 阶段 3 清单复核确认；**校验不过就终止，不进入配置或组件选择**，完整说明见 [`docs/startup-flow.md`](docs/startup-flow.md)
- **交互向导，两种入口**：首屏可选「1 快速部署（推荐）」——跳过 21 项路径确认，只问网络环境与（可留空的）域名，直接按 `versions.conf` 的默认组合生成清单；或「2 自定义安装」——逐项确认路径后再按需挑选组件。阶段 2 支持 `f` 套用推荐预设、`u` 撤销上一步（整体恢复到那次修改之前）；**确认前零变更**，任意阶段输入 `q` 或按 `Ctrl-C` 均可取消
- **数据库互斥灰显**：清单里选定 MariaDB 或 MySQL 后，另一种立即变灰且输入被拒绝（输入 `11` 解锁），命令行同时给两种会直接报错
- **只读体检动作**：`bash webstack.sh preflight` 无需 root，打印阶段 0 报告且不产生任何变更
- **网络环境前置**：阶段 1 最后一项选「国内 / 国际」，决定全部下载与仓库来源；默认关闭镜像，逐 URL 探活择优，失败自动回落官方上游
- **选项关系校验**：互斥（MariaDB / MySQL）、依赖（站点与 HTTPS 需要 Nginx、泛域名需要 DNS-01）在动系统之前就拦下，向导自动补齐依赖组件并在清单里标注
- **数据库 root 密码**：安装时就要设好 —— 向导里紧跟「选数据库类型/版本」问一次（自动生成 / 手动指定 / 沿用配置），输入隐藏但**每位显示一个 `*`**（退格同步回删，Ctrl-U 清空）；自动生成的是 24 位、大小写+数字+特殊字符齐备（满足 MySQL 8.4 默认的 `validate_password`）；改密前先读实例实际策略，不达标就换合规密码或沿用已生效的旧密码，改完**用新密码真登录一次**才认；密码只显示在终端、不写入日志，落 `/root/.webstack_db_credentials`（600）；忘记或需要轮换时用 `db-passwd` 单独重置，不改组件、不碰站点
  - MariaDB root 默认走 `unix_socket`：脚本会同时配置 `unix_socket + mysql_native_password`（`sudo mariadb` 免密仍可用，密码登录也可用），并用 TCP 回读验证密码——避免“socket 忽略密码”导致的假成功。
- **忘记密码可自助重置**：`sudo bash webstack.sh db-passwd`（或 `tools/reset-db-password.sh`）改密前先确认实例已启动且可连接（没起来会先启动，起不来就打印诊断并中止、不改密码）；按「现有凭据 → socket 免密 → 首次临时密码」依次尝试，交互输入的密码不达标或两次不一致会提示重输而不退出；成功后回读验证并更新凭据文件；确实无法登录时显式加 `--force-reset`，才允许临时 `skip-grant-tables` 重启重置，期间会短暂中断数据库连接
- **备份闭环**：`backup` 统一备份配置、MariaDB/MySQL 全库、PostgreSQL（`pg_dumpall`，可选站点目录），生成 `.backup-meta` / `MANIFEST` / `SHA256SUMS` 并按天数与份数保留；`BACKUP_SCHEDULE=yes` 时 install / refresh 维护每日 systemd timer（cron 兜底）；`restore` 支持 `--list` / `--from` / `--latest-backup` / `--only all|db|config|sites`，恢复前先做安全备份，配置恢复会跑 `nginx -t` 并在失败时自动回滚
- **健康检查与告警**：`health` 只读检查 Nginx / PHP-FPM / 数据库 / Redis / Memcached / PostgreSQL 服务、80/443 端口、根分区与内存使用率、证书剩余天数、最近一次完整备份、待重启标记；文本或 `--json` 输出，退出码 0 正常 / 1 告警 / 2 严重，异常复用 `notify.sh` 推送并按同一问题 12 小时节流。`HEALTH_SCHEDULE=yes`（默认）时 install / refresh 维护 `webstack-health.timer` 每日执行
- **系统基线**：`SYSCTL_TUNE=yes` 写托管 `/etc/sysctl.d/99-webstack.conf` 并立即应用（Redis overcommit、somaxconn、file-max、swappiness）；`SWAP_SIZE=2G` 幂等创建并启用脚本自己的 swapfile，fstab 条目去重；`AUTO_SECURITY_UPDATES=yes` 配置仅安全更新、不自动重启（Debian unattended-upgrades / RHEL dnf-automatic drop-in），`health` 会提示待安装的安全更新；卸载只清理托管内容
- **安装完成信息汇总**：成功收尾时不再只给日志路径，而是一次列出本次安装的组件与版本、程序 / 主配置 / 数据目录、站点地址与 Nginx 配置、证书与私钥路径、root 账号与凭据文件、日志 / 备份位置、常用命令与下一步；数据库密码只在该终端显示，不写入日志文件；密码未生效、数据库未安装、沿用本机已有组件等情况会如实标注，不冒充成功
- **装库前先停旧库**：安装 MySQL/MariaDB 前先检测残留的 `mysqld` / `mariadbd` 进程并优雅停止（systemd / service → `mysqladmin shutdown`）；停不下来就点名 PID 给出手工命令并中止，不带着运行中的旧库硬解包
- **不覆盖用户配置**：托管标记 + 时间戳备份 + `nginx -t` / `php-fpm -t` 校验通过才 reload + 按阶段回滚
- **可卸载**：`uninstall` 按组件 / 站点 / 证书分项卸载，只删带托管标记的内容，站点目录与数据库数据默认保留；系统目录有路径护栏，删前打包，支持 `--dry-run` 预演
- **依赖分级治理**：必需 / 仅编译 Nginx 需要 / 可选三档，装不上时可选项只告警不中止；包名按发行版多候选回落（`pkgconfig → pkgconf-pkg-config`、`pcre2-devel → pcre-devel`），先整批再逐个降级；失败时把 **dnf/apt 的真实报错**回显到终端并给出下一步，而不是只丢一句「退出码 1」
- **进度可见且自适应**：**一行原地心跳**按**实际工作量**推进，并明确写出此刻在做什么 —— `正在下载` / `正在安装` / `正在配置` / `正在清理` / `正在编译` / `正在安装 Nginx（复制文件）`，不再只显示三个点；阶段百分比只算已完成的阶段，阶段内再用下载字节、已装包数（apt `Get:` / `Unpacking` / `Setting up`，dnf `(n/m)` / `Installing` / `Cleanup`）、已编译目标数继续推外层条，运行中封顶 99%，收尾才显示 100%；每一步标注上一步耗时并估算剩余；下载显示**真实字节 / 百分比 / 速度**（拿不到总大小时至少显示已下载量），装包显示「已装包数 / 总数 · 下载 x/y · 当前包名」，源码编译显示「已生成目标数 / 源文件数 · 日志末行」，证书签发 / 长命令每秒刷新日志末行，结束打印总用时；**心跳按终端宽度截断（列宽未知按 80 列兜底，绝不折行）、按 CJK 显示宽度计算、`NO_COLOR` / 非 UTF-8 时降级字形**，重定向到文件时自动退化为普通行，`--no-progress` 可关闭；有活动心跳时日志先清行再写，不会粘在心跳行尾；vhost / https / renew / backup / db-passwd 等单动作也有心跳
- **可观测**：全量日志、`status` 严格只读视图（不建任何运行目录；含运行时版本 / 路径、数据库实例归属）、`--dry-run` 真正零写入的预演（不改系统源、不建目录、不触发下载 / 编译 / 签发、缺失命令只告警）、`--debug`、`--trace`
- **一键自检**：`bash tools/selfcheck.sh` 先 `bash -n` 全部脚本，再顺序跑全部离线测试并汇总；`--list` 列检查项、`--fast` 跳过长测试、`--stop-on-fail` 首个失败即停

## 版本基线

版本于 **2026-11-11** 联网核对：LNMP 版本在 [`config/versions.conf`](config/versions.conf)，运行时版本在 [`config/runtimes.conf`](config/runtimes.conf)；均可直接改或用 `--config` 指定副本。

| 组件 | 默认 | 可选 | 说明 |
|---|---|---|---|
| Nginx | **1.30.6** | 1.30.6 / 1.31.8 | stable 分支；1.31.8 为 mainline；1.28 已于 2026-04-14 EOL |
| PHP | **8.4** | 8.4 / 8.5 / 8.3 / 8.2 | 8.5、8.4 Active；8.2 于 2026-12-31 EOL，8.1 已 EOL |
| MariaDB | **12.3** | 12.3 / 11.8 / 11.4 / 10.11 | 10.6 已于 2026-07 EOL |
| MySQL | **8.4** | 8.4 / 9.7 | 8.0 已停止标准支持；9.7 仓库尚不普及 |
| Node.js | **24** | 26 / 24 / 22 | 仅 LTS 主版本（20 已于 2026-04 EOL，不再列入）；实际补丁号在安装时联网解析（`latest-v24.x/SHASUMS256.txt`） |
| JDK | **21** | 25 / 21 / 17 | Adoptium Temurin LTS；只下载预编译包，不本地编译 |
| Maven | **3.9.16** | 3.9.16 / 3.9.11 / 3.9.10 / 3.9.9 | 需 JDK；`--with maven` 会自动补齐 |
| Composer | **2.11.2** | 2.11.2 | PHP CLI 依赖；下载后强制校验固定 SHA256；不自动 `self-update`，升级改配置后走 `upgrade --with composer` |
| Redis | **auto**（发行版稳定版） | auto / 8 / 7 | `auto` 用 Debian/Ubuntu/RHEL 仓库稳定版；`8`/`7` 源码编译最新 8.x / 7.x 到 `/usr/local/redis/<ver>`，独立服务 `redis-webstack`、独立配置与数据目录（需 6379 空闲）。Redis 无官方 LTS 命名 |
| Memcached | **发行版稳定版** | 发行版包 | 安装 `memcached` 包，托管 drop-in 只监听 `127.0.0.1:11211` 并关闭 UDP；无认证，不对外暴露 |
| PostgreSQL | **发行版稳定版** | 发行版包 | Debian/Ubuntu 包名 `postgresql`，RHEL/Rocky 为 `postgresql-server`；只监听 `127.0.0.1:5432`，通过 `ALTER SYSTEM` 写 `auto.conf`；有 PHP-FPM 时自动补 `pdo_pgsql` |
| fail2ban | **不启用**（`FAIL2BAN_ENABLE=no`） | 发行版包 | 默认只写托管 `jail.d/99-webstack.local`，不启动服务；开启前检查 SSH 登录方式，避免误封锁死 |
| PHP 缓存 | opcache,apcu,redis | + memcached | 仓库缺包时只告警跳过，不中断安装 |

命令行与向导里的 PHP / MariaDB / MySQL 版本只按 `major.minor` 解析（写 `12.3.3` 等同 `12.3`，DEBUG 日志会留一行记录）；Nginx 必须写完整补丁号，源码按该版本编译。

**推荐组合：Nginx 1.30.6 + PHP 8.4 + MariaDB 12.3。** 8.4 的 PECL 扩展覆盖比 8.5 全，12.3 是维护期最长的最新 LTS；若所用面板/周边工具尚未适配 12.3，可改选 11.8。

## 环境要求

- Debian 11/12/13、Ubuntu 22.04/24.04；RHEL 8/9/10 及兼容发行版、Fedora（Rocky 10.2 已在 systemd 容器完整走通 LNMP + 站点 + 备份）
- systemd（无 systemd 时自动续期改用 cron 兜底）
- root 权限（`sudo bash webstack.sh ...`）：阶段 0 先自动采集发行版、架构、用户身份与权限等信息；普通用户运行安装/修改类动作会立即中止，只输出可直接复制的 `sudo bash ...` 命令，不创建日志/备份目录、不改动系统；`status` / `health` / `check` / `preflight` / `mirror --mirror-check` / `--list-versions` 等只读动作无需 root
- **必须用 `bash` 执行，不要用 `sh`**：`sh webstack.sh` 会绕过 shebang，交给 `/bin/sh`（多数发行版是 dash），而脚本使用了 `[[ ]]`、数组、进程替换 `< <(...)` 等 bash 特性，会报 `syntax error near unexpected token '<'`。脚本已内置解释器守卫 —— 被 `sh` 调用时会自动用 `bash` 重新执行同一脚本与参数；若切换失败会打印明确原因。
- bash 4.2+（关联数组 + `declare -g`）、curl、tar、openssl、gpg；能访问软件源与上游下载站（国内机器在阶段 1 选「国内」，命令行用 `--mirror cn`）

---

## 快速开始

```bash
# 0) 上传整个目录到服务器（保持 *.sh 为 LF 行尾）
scp -r webstack/ root@server:/opt/

# 1) 一键自检：bash -n 全部脚本 + 顺序跑全部离线测试并汇总（不需要 root、不联网）
cd /opt/webstack
bash tools/selfcheck.sh            # --list 看检查项；--fast 跳过最慢的几项；--stop-on-fail 首个失败即停

# 2) 只读环境体检（无需 root；打印阶段 0 报告，零变更）
bash webstack.sh preflight
bash webstack.sh config check      # 配置文件语法 / 枚举 / 路径 / 权限校验

# 3) 只读前提检查（权限 / OS / 依赖 / 端口）
sudo bash webstack.sh check

# 4) 预演，不落盘（日志写临时文件，不建 /var 下目录）
sudo bash webstack.sh --dry-run install --all
sudo bash webstack.sh --dry-run install --preset java    # 看看 Node/JDK/Maven 会装什么

# 5) 实装：一键全套 + 建站 + HTTPS（国内机器加 --mirror cn）
sudo bash webstack.sh --mirror cn install --all \
    --domain example.com --email you@example.com --https

# 6) 只装扩展组件组合（不碰 LNMP）
sudo bash webstack.sh install --preset java --jdk-version 21
sudo bash webstack.sh install --with node --node-version 24
sudo bash webstack.sh install --with redis
```

若上传后出现 `bash: ^M: bad interpreter` 之类报错，说明行尾被改成了 CRLF，执行：

```bash
sed -i 's/\r$//' webstack.sh lib/*.sh tools/*.sh tests/*.sh
```

仓库内的 `.gitattributes` 已强制 `*.sh` 使用 LF，正常 `git clone` 不会遇到此问题。

### 预演（`--dry-run`）的边界

`--dry-run` 只打印「将会做什么」：不下载源码包、不建安装前缀 / 站点目录、不改系统软件源、不编译、不重启服务、不访问 CA、**不创建日志 / 备份 / 状态目录**（预演日志写 `mktemp` 临时文件）。2026-11-10 修复了预演仍会创建备份目录、切换镜像源、把尚未下载的源码包误报成「源码包损坏」等问题；2026-11-11 又修掉了「预演在缺 `curl` / `make` 的最小机器上直接中止」和「预演仍创建 `/var/log/webstack`」；现在可以先用它完整走一遍向导与安装清单，包括 Node.js / JDK / Maven 的下载 / 解压 / 命令软链 / 环境脚本计划。

## 常用命令

完整说明见 `sudo bash webstack.sh --help` 或 `--list-versions`。

```bash
# 分阶段交互向导（第一次使用推荐，需 sudo）
# 首屏：1 快速部署（只问网络/域名，默认组合）/ 2 自定义安装（逐项路径 + 组件）
# 阶段 0 环境体检（自动）→ 阶段 1 路径/配置（仅自定义）→ 阶段 2 组件清单
# → 阶段 3 统一清单确认；确认后才开始安装，确认前零变更，q / Ctrl-C 随时取消
sudo bash webstack.sh

# 只读环境体检（无需 root，零变更）
bash webstack.sh preflight

# 配置工具（无需 root）：看有效配置与来源 / 校验 / 机器可读 / 临时覆盖
bash webstack.sh config show --sources
bash webstack.sh config show --json
bash webstack.sh config check
bash webstack.sh config init /etc/webstack-conf
sudo bash webstack.sh --set PHP_MEMORY_LIMIT=512M install --preset web

# 运行时组合（预编译包，不本地编译）
sudo bash webstack.sh install --preset java --jdk-version 21 --maven-version 3.9.16
sudo bash webstack.sh install --with node --node-version 24
# Composer（固定版本 + SHA256；依赖 PHP CLI）
sudo bash webstack.sh install --with composer
composer --version
sudo bash webstack.sh uninstall --with composer --dry-run
sudo bash webstack.sh install --preset full

# Node / Java 应用服务：生成托管 systemd unit（日志走 journald）
sudo bash webstack.sh app add --type jar --name demo --jar /opt/demo/app.jar --port 8080
sudo bash webstack.sh app add --type node --name api --node /opt/api/server.js --port 3000
bash webstack.sh app list
sudo bash webstack.sh app remove --name demo --dry-run

# 单独装 Redis（发行版仓库，RHEL 10 为 Valkey；不改发行版配置）
sudo bash webstack.sh install --with redis
# Memcached（发行版包 + 托管 drop-in，只监听 127.0.0.1:11211，关闭 UDP）
sudo bash webstack.sh install --with memcached
# PostgreSQL（发行版包 + ALTER SYSTEM 回环监听；不改 pg_hba.conf）
sudo bash webstack.sh install --with postgresql
# fail2ban（默认只写托管 jail，不启用；开启前会检查 SSH 登录方式）
sudo bash webstack.sh install --with fail2ban
sudo bash webstack.sh --set FAIL2BAN_ENABLE=yes install --with fail2ban
sudo fail2ban-client status
sudo bash webstack.sh uninstall --with fail2ban --dry-run
# 扩展组件一起装（含 Redis）
sudo bash webstack.sh install --preset full

# 版本体检：配置基线 / 本机已装 / 上游最新 / EOL（只读，无需 root）
bash webstack.sh version-check

# 运行期体检：服务 / 端口 / 磁盘 / 内存 / 证书 / 备份 / 待重启（只读，无需 root）
bash webstack.sh health
bash webstack.sh health --json

# 系统基线：随 install / refresh 应用；可在配置里关闭或调整
sudo bash webstack.sh --set SYSCTL_TUNE=no refresh
sudo bash webstack.sh --set SWAP_SIZE=2G refresh

# 已部署环境半年 / 一年后：补丁升级（先看计划，再执行；只做同分支补丁）
sudo bash webstack.sh upgrade --dry-run
sudo bash webstack.sh upgrade -y --with nginx,php,db,node,jdk,maven,redis,memcached,postgresql

# 数据库跨大版本（如 MySQL 8.4 → 9.7）：先预演，再按提示输入 yes
sudo bash webstack.sh db-upgrade --db-version 9.7 --dry-run
sudo bash webstack.sh db-upgrade --db-version 9.7
# MariaDB 默认逐个大版本（10.11 → 11.4 → 11.8 → 12.3）；确有把握时才 --force 跳版
sudo bash webstack.sh db-upgrade --db-version 12.3

# 更新 webstack 方案本身（代码 / 模板）：默认只读检查，-y 执行并自动 refresh
bash webstack.sh self-update
sudo bash webstack.sh self-update -y
sudo bash webstack.sh self-update --rollback

# 只重建脚本托管的系统级配置（换模板 / 改 local.conf 后；不装组件、不改站点 vhost）
sudo bash webstack.sh refresh

# 透明模式：实时看长命令输出（同时仍写日志）；脚本指纹
sudo bash webstack.sh --trace install --with nginx
bash webstack.sh --version

# 只装 Nginx，指定版本
sudo bash webstack.sh install --with nginx --nginx-version 1.30.6

# 已有 Nginx，只补 PHP 8.5 + 缓存与扩展
sudo bash webstack.sh install --with php --php-version 8.5 \
    --php-cache opcache,redis --php-ext gd,zip,intl,imagick

# 只建站（不装软件），或建纯静态站
sudo bash webstack.sh vhost --domain example.com
sudo bash webstack.sh vhost --domain static.example.com --no-php

# PHP 站点伪静态：wordpress（默认）/ thinkphp / laravel / none
sudo bash webstack.sh vhost --domain example.com --rewrite thinkphp

# 单独给已有站点开 HTTPS + 自动续期
sudo bash webstack.sh https --domain example.com --email admin@example.com

# 泛域名证书（DNS-01，需事先 export 对应 DNS API 凭据）
sudo bash webstack.sh https --domain example.com --issue-mode dns \
    --dns-plugin dns_ali --wildcard --email admin@example.com

# 重置数据库 root 密码（常规方式失败、确认密码已丢失时加 --force-reset）
sudo bash webstack.sh db-passwd
sudo bash webstack.sh db-passwd --force-reset

# 手动续期 / 查看状态 / 备份配置与数据库
sudo bash webstack.sh renew --domain example.com
sudo bash webstack.sh status
sudo bash webstack.sh backup

# 查看 / 预演 / 执行恢复（恢复前自动做安全备份；交互输入 yes）
sudo bash webstack.sh restore --list
sudo bash webstack.sh restore --latest-backup --only db --dry-run
sudo bash webstack.sh restore --from /var/backups/webstack/run-20261116-024000 --only db

# 卸载（先预演，再动手）
sudo bash webstack.sh uninstall --with all --dry-run
sudo bash webstack.sh uninstall --with site --domain old.example.com
sudo bash webstack.sh uninstall --with runtime --dry-run     # 运行时（node/jdk/maven 任一或全部）
```

## 卸载

`sudo bash webstack.sh uninstall` 不带参数时进入卸载向导（清点 → 选范围 → 复核），也可以用 `--with` 直接指定（`--all` 等同于 `--with all`）。**默认只删脚本托管的东西，数据一律不动**；想一次清干净可以直接用 `--purge-all`（见下）。

| 范围 | 会做什么 | 默认保留 |
|---|---|---|
| `nginx` | 停并禁用服务、删托管主配置 / systemd 单元 / 轮转规则 / acme 片段、删源码编译目录与 `--sbin-path` 安装的二进制（先打包），并清掉 `nginx-<ver>` 状态 | 无托管标记的配置、软件包提供的 nginx 二进制、`/var/log/nginx` |
| `php` | 删脚本托管的 ini / 站点 pool / 源文件；**只有本脚本安装过的版本**（有状态记录）才停 FPM 并 `purge` 软件包；本机自带 / 手工安装的 PHP 只删托管配置，不动服务和包 | 发行版自带 `www.conf`、未记录来源的扩展包、无导入记录的公钥、非托管 PHP 的服务与包 |
| `db`（含 `mysql`/`mariadb`） | **只有本脚本安装过的实例**（状态记录 `db-<type>-<ver>`）才停服务、删脚本写的仓库文件、卸载服务端包；检测到本机既有实例（如手装 `/usr/local/mysql`）时整段跳过并在清单点名「不停止服务、不卸载软件包、不删除数据目录」 | **数据目录**（要 `--purge-data`）、`/root/.webstack_db_credentials`、非托管实例的服务与包 |
| `site` / `--domain` | 删 vhost、站点独立 pool 与伪静态片段；连带该站点的证书 | **站点根目录**（要 `--purge-sites`） |
| `https` | 删证书目录、从 acme.sh 续期表摘除域名；证书全清后移除续期定时器 | acme.sh 本体（要 `--purge-acme`） |
| `redis` | **仅本脚本安装过**才处理：`auto` 停托管服务、卸脚本装的 `redis-server`/`redis`/`valkey` 包；`8`/`7` 源码版停 `redis-webstack`、删托管 unit/配置/`/usr/local/redis`；数据目录默认保留 | 非托管 Redis/Valkey 的服务/包、发行版配置、`/var/lib/redis`、`/var/lib/valkey`、源码版 `/var/lib/redis-webstack` 数据 |
| `memcached` | **仅本脚本托管**才处理：停托管服务（本脚本启动 / 管理时才停）、删托管 drop-in、卸脚本装的 `memcached` 包（`--keep-packages` 时保留）；缓存数据本身不落盘 | 非托管 Memcached 的服务/包、发行版 `/etc/memcached.conf` 与 `/etc/sysconfig/memcached`、用户自建 drop-in |
| `postgresql` | **仅本脚本安装**才处理：按 Debian 集群（`postgresql@<ver>-<cluster>`）或 RHEL `postgresql` 停服务、卸脚本装的包与 `pdo_pgsql` 扩展、清状态；数据目录仅 `--purge-data` 且确认是本脚本安装并含 `PG_VERSION` 时删除 | PostgreSQL 数据目录（默认）、发行版 `postgresql.conf` / `pg_hba.conf`、`postgresql.auto.conf`、非托管实例的服务与包 |
| `runtime`（或 `node` / `jdk` / `maven`） | **仅本脚本安装过**（有 `runtime-<id>-*` 状态记录且 `current/.webstack-version` 标记存在）才删 `/usr/local/<id>`（先打包）、托管的 `/etc/profile.d/webstack-<id>.sh`、指向该目录的 `/usr/local/bin` 软链与状态记录 | 非托管安装（用户自己解压的 `/usr/local/node` 等）、无托管标记的同名 profile.d 文件、源码下载缓存 |
| `composer` | **仅本脚本托管**（`state/composer-bin` 路径一致，且哈希或版本仍与安装记录吻合）才删 `/usr/local/bin/composer`；缓存保留 | 用户自装的同版本 / `self-update` 后版本或哈希已变化的文件 |
| `webstack` | 脚本自身的状态记录 | 日志与备份（要 `--purge-backup`） |

安全约束（都有离线测试锁定）：

- 只删首行含 `Managed by webstack.sh` 的配置；没有标记的文件当成你的资产，清单里点名「将保留」；
- 路径护栏：`/`、`/usr/local`、`/etc/nginx`、`/var/lib` 等目录、含 `..`、相对路径、含空白的路径一律拒绝递归删除；站点根目录等于 `WEB_ROOT_BASE` 或 ACME 目录时拒绝删除；
- 删配置与编译目录前先打包到 `$BACKUP_ROOT/uninstall-*.tar.gz`，清单里显示体积；
- 含数据删除时即使加了 `-y` 也要再输入 `yes`（要跳过需同时给 `--force`）；
- 卸载会清掉对应状态文件，之后重新 `install` 不会误判「已安装」而跳过。

```bash
sudo bash webstack.sh uninstall --with all --dry-run      # 零风险预演，只看清单
sudo bash webstack.sh uninstall --all --dry-run           # 同上（--all 是 --with all 的别名）
sudo bash webstack.sh uninstall --with nginx,php,db       # 拆组件，留数据和站点目录
sudo bash webstack.sh uninstall --with all                # 全拆（数据仍保留）
sudo bash webstack.sh uninstall --with all --purge-sites --purge-data   # 连数据清空

sudo bash webstack.sh uninstall --purge-all --dry-run     # 只读预览：不确认、不停止服务、不删任何东西
sudo bash webstack.sh uninstall --purge-all               # 一键清空（现场输入 yes 才执行）
```

`--purge-all` 等价于「全部范围 + 四个 purge 开关 + 源码缓存 / 状态目录」，会删除本脚本安装的软件包、托管配置、全部站点与证书、数据库数据、acme.sh、脚本日志 / 备份 / 状态，并先还原被镜像加速改写的系统软件源、再删掉 `*.webstack-orig` 与数据库凭据文件；不能再和 `--with`、`--domain`、`--keep-packages` 同用。`-y` 不足以跳过确认，要静默需同时给 `--force`。`--dry-run` 是纯预览：不需要确认，也不会进入执行阶段（不删文件、不卸载包、不写状态）。

## 交互式向导（不带参数运行）

`sudo bash webstack.sh` 第一屏先选动作，再按固定阶段执行；**阶段 0 不过就不进入后面的配置或组件选择**，阶段 3 确认之前不安装组件、不修改配置、甚至不创建运行时目录（交互向导里「确认清单」的回车默认是**确认安装**；取消需显式输入 `n` / `q`）：

| 主菜单 | 内容 |
|---|---|
| `1` 安装 / 修改组件（默认） | 进入下面的部署向导：阶段 0 体检 → 快速部署 / 自定义安装 → 阶段 3 清单复核 |
| `2` 卸载全部组件 | 等价 `uninstall --with all`：移除本脚本托管的组件、站点配置与证书，**数据库数据与站点目录默认保留**；先打印清单，输入 `yes` 才执行 |
| `3` 升级已安装组件 | 等价 `upgrade`：只升级已安装且由本脚本托管的组件（同分支补丁），先打印计划再确认 |
| `4` 数据库跨大版本升级 | 等价 `db-upgrade`：按当前实例提示目标分支，先备份再停服升级；交互输入 `yes` 才执行，MariaDB 默认逐个大版本 |
| `5` 更新 webstack 方案 | 等价 `self-update --apply`：先只读检查，确认后更新代码并 `refresh`（不装组件、不改站点 vhost） |
| `0` 退出 | 不执行动作直接退出（`q` 同样退出） |

交互式运行时，动作执行完成后自动回到主菜单继续选择；每个动作在独立进程中执行，自更新合并的新代码会立即生效。非交互 / `-y` 运行仍保持一次性执行。

选 `1` 后进入部署方式首屏：

| 首屏 | 内容 |
|---|---|
| `1` 快速部署（推荐） | 跳过阶段 1 的 21 项逐项确认，路径 / 版本 / 扩展全部采用 `versions.conf` 默认值；只问「国内 / 国际」网络环境，再问可留空的站点域名（留空 = 只装组件不建站），以及是否同时启用 HTTPS。一路回车即可走到阶段 3 |
| `2` 自定义安装 | 逐项确认 21 项路径 / 运行身份 / 关键参数，再进入阶段 2 按需挑选组件 |

| 阶段 | 内容 | 确认 / 取消方式 |
|---|---|---|
| 0 | 环境体检：自动采集并核对发行版、架构、当前用户身份与权限、内核、包管理器、init、目录写权限、磁盘、内存、80/443 端口、组件现状（Nginx 来源与版本、PHP-FPM 版本、数据库类型 / 版本 / 运行 / 自启）、Redis / Memcached / PostgreSQL 现状、系统时钟、必需命令 | 无需逐项确认；无提醒时「回车继续 / `q` 取消」，有提醒时 `[Y/n]`（回车默认继续，输入 `n` 才取消）；硬性不满足自动终止（退出码 3） |
| 1 | 仅自定义安装进入：安装路径与全局配置 21 项，最后选「国内 / 国际」 | `1` 全部采用默认 / `2` 逐项确认；逐项模式回车=默认、输入新值=修改、`-`=置空、`b`=返回、`a`=采用剩余默认、`q`=取消 |
| 2 | 可选组件清单：按组平铺 Nginx / PHP / Composer、MariaDB / MySQL / PostgreSQL、Redis / Memcached、Node.js / JDK / Maven、站点 / HTTPS / fail2ban，按序号进入子对话框选择或修改；选完数据库的**类型 + 版本后紧接着问 root 密码策略**（自动生成 / 手动指定 / 沿用 `versions.conf`） | `1`–`14` 配置（`3` Composer / `4` MariaDB / `5` MySQL / `6` PostgreSQL / `7` Redis / `8` Memcached / `9` Node.js / `10` JDK / `11` Maven / `12` 站点 / `13` HTTPS / `14` fail2ban）、`x` 解锁数据库、`f` 套用推荐预设、`u` 撤销上一步、`c` 清空、`d` 完成、`q` 取消 |
| 3 | 安装清单复核：快速部署与自定义安装都要在这里确认 | `y` 确认 / `e` 返回阶段 2 修改 / `n`·`q` 零变更取消 |

阶段 2 的默认动作随状态变化：**什么都没选时回车 = `f`（套用推荐预设），已有选择时回车 = `d`（完成）**，避免空清单直接进安装。版本号在子对话框里**当场校验**（Nginx 必须完整补丁号，PHP / 数据库只取 `major.minor`），填错会立即提示允许清单并重问，不再等到阶段 3 才失败；root 密码连续 3 次不达标会**自动改用随机密码继续**，不会作废整轮向导。`u` 不是「删掉上一次选的组件」，而是把组件、自动补齐标注和相关选项整体**恢复到那次修改之前**（快照式撤销，连续按也只能撤回一步）；要清空请用 `c`。快速部署生成清单后若想换组件，可在阶段 3 输入 `e` 回到阶段 2 调整；但路径仍是默认值，要改路径请重新运行并选自定义安装。

灰显在交互终端用 ANSI 灰色显示，非终端环境降级为 `[灰显·不可选]` 纯文本标记；它不只是显示效果 —— 输入被锁定的序号会被明确拒绝并提示先输入 `x` 清除数据库选择。阶段 3 清单里也会把未选的那种数据库画成灰色。

依赖会在按 `d`（或快速部署收尾）时统一重算并自动补齐，清单里用 `→ 自动补齐` 标注：站点 / HTTPS 需要 Nginx、PHP 站点需要 PHP-FPM、启用 HTTPS 隐含创建站点、**Maven 需要 JDK**（本机已有 JDK / `java` 时跳过）。依赖来自组件注册表（`COMP_DEPS`），不是写死的 if。非交互 `-y` 采用默认组合 `nginx,php,mariadb`，不建站、不开证书、镜像档位默认 `off`。

> 各阶段的**检测项、默认值、确认方式、异常处理与精确提示文案**见 [`docs/startup-flow.md`](docs/startup-flow.md)。

## 选项之间的逻辑关系

向导与命令行共用同一套校验：冲突在**安装任何组件之前**报错，依赖在向导里自动补齐并在清单里标注。

| 关系 | 选项 | 行为 |
|---|---|---|
| 互斥 | 阶段 2 清单 `MariaDB` / `MySQL` | 共用 3306 端口与数据目录，只能二选一：选定一种后另一种**变灰且输入被拒绝**（`x` 清除数据库选择后解锁）；命令行 `--with mysql,mariadb` 直接报错 |
| 互斥 | `--no-php` / `--php-pool yes` | 纯静态站点不能同时创建独立 PHP-FPM pool；向导用「PHP 站点 / 纯静态站点」单选天然避开 |
| 互斥 | `--no-php` / `--rewrite <非 none>` | 纯静态站点没有前端控制器，伪静态只接受 `--rewrite none`；向导里纯静态站点不会追问伪静态 |
| 隐含 | 阶段 2 HTTPS → 建站 | 启用 HTTPS 自动带上建站，并要求填域名（输入 `s` 可跳过站点与 HTTPS，只装组件） |
| 依赖 | 站点 / HTTPS → Nginx | 向导自动补齐 Nginx 并在清单标注；命令行请自行在 `--with` 里加 `nginx` |
| 依赖 | `--db TYPE` ↔ `--with` 数据库 | 必须一致；未写 `--db` 时按组件自动推断，避免 `--with mysql` 误用 MariaDB 版本清单 |
| 校验 | `--db-root-password` / `DB_ROOT_PASSWORD` | 动系统之前校验：空值、少于 8 位、含换行/制表符直接报错；清单里只显示「手动指定（N 位）」，不回显明文 |
| 依赖 | `--wildcard` → `--issue-mode dns` + `--dns-plugin` | 泛域名证书只能走 DNS-01，且需事先 `export` 对应 API 凭据 |
| 依赖 | `--dns-plugin` → `--issue-mode dns` | 给了插件却不是 dns 模式会直接报错 |
| 覆盖 | `--all` / `--with` / `--preset` | 优先级 `--all` > `--with` > `--preset`；被覆盖的一方会给告警 |
| 依赖 | `maven` → `jdk` | 命令行自动补齐（本机已有 `java` 时跳过）并在清单标注；向导里同样自动补齐 |
| 冗余 | `--node-version` / `--jdk-version` / `--maven-version` 但没选对应组件 | 只告警，本次不生效 |
| 覆盖 | `--set KEY=VALUE` | 优先级高于所有配置文件，仅本次运行生效、不写回；未知键 / 非法键名 / 含换行会告警并忽略 |
| 冗余 | `--php-cache` / `--php-ext` / `--php-pool` 但没装 PHP | 只告警不阻断；向导里选 PHP 站点会自动补齐 PHP-FPM，命令行未装 PHP 的站点按纯静态创建 |
| 冗余 | `--rewrite` 但没给 `--domain` | 只告警，本次不生效 |
| 冗余 | `--hsts` / `--no-www` / `--email` 等但没启用 HTTPS | 只告警，本次不生效 |

向导的「网络环境」属于阶段 1 的最后一项，与阶段 2 的组件清单完全解耦：选「国内」= 启用镜像加速，选「国际」= 直连官方上游。命令行等价参数是 `--mirror cn` / `--no-mirror`；向导选择会在安装时持久化，下次默认沿用上次选择。

## 国内镜像（阶段 1 最后一项选择，命令行默认关闭）

不带参数进入交互向导时，阶段 0 体检通过后，**阶段 1 的最后一项**会问「1 国内 / 2 国际」，与组件清单完全分开。命令行模式不额外提问，用下面的开关控制：

```bash
sudo bash webstack.sh --mirror cn install --all        # 本次及以后都启用（档位持久化）
sudo bash webstack.sh --mirror auto install --with nginx,php   # 上游慢/不可达时才启用
sudo bash webstack.sh --mirror cn --mirror-os-repos no install --with nginx,php
sudo bash webstack.sh mirror --mirror-check            # 只读探测当前系统会用到的候选
sudo bash webstack.sh mirror --mirror-restore          # 恢复被替换过的系统源
sudo bash webstack.sh --no-mirror install --all        # 关闭
```

配置文件见 [`config/mirrors.conf`](config/mirrors.conf)。加速覆盖 Nginx 源码包、sury / remi / MariaDB / MySQL 仓库、acme.sh、系统 apt 源，以及扩展组件：Node.js（npmmirror / 华为云 / 清华）、JDK（清华 Adoptium 镜像）、Maven（清华 / 华为 / 阿里 Apache 镜像）、Redis（随系统 apt 源）。**选「国际 / 海外」时全部直连官方上游，不尝试国内镜像**。三条硬约定：

1. 镜像只是**加速候选**，探活、下载失败（含 `tar` 完整性校验失败）自动回落官方上游；
2. 系统源只做**白名单域名替换**，改前留 `*.webstack-orig`，改完立即刷新索引，失败按阶段自动还原；私有源与已换过的国内源一律跳过；
3. 只有 `install` / 交互向导允许改系统源，`check` / `status` / `vhost` / `https` / `renew` 全部只读。

MySQL 的 yum 镜像还多一层**版本化探针**：镜像站普遍镜像了 `/mysql/yum` 目录，却不一定含新版本子目录（实测清华 `/mysql/yum/` 返回 200，但 `mysql-8.4-community/el/8/x86_64/repodata/repomd.xml` 是 404）。
只探目录首页就会挑中「有目录、没包」的镜像，随后 dnf 报「仓库中找不到服务端包」。现在探针带 `%VER% / %OS_MAJOR% / %ARCH%` 直接探该版本的 `repomd.xml`，探不到就回落官方源。

## 目录结构

```
webstack.sh                 主入口：参数解析、阶段 0 调度、动作分发、阶段 3 清单复核、config 子命令入口
VERSION                     方案版本号（self-update / --version 展示）
config/
  versions.conf             版本基线、路径、组件默认组合、--preset 预设
  runtimes.conf             运行时（Node.js / JDK / Maven）版本、下载源（含国内镜像候选）、安装前缀、校验开关
  mirrors.conf              国内镜像档位 / 供应商 / URL 候选
  notify.conf               续期失败告警（webhook / 邮件）
docs/
  roadmap.md                迭代路线图：备份闭环 / 健康检查 / 系统基线 / Composer / 应用服务 / fail2ban / 生态扩展
  startup-flow.md           启动阶段分阶段说明（检测项 / 默认值 / 确认方式 / 异常 / 文案 / 进度适配）
  audit-2026-11-11.md       全项目审计报告（P0–P3 分级 + file:line + 复现 + 修复建议）
lib/
  common.sh                 日志、取消出口、备份、模板渲染、幂等状态、按阶段回滚、依赖准备
  progress.sh               进度引擎：终端宽度 / CJK 自适应、颜色与字形降级、真实工作量心跳、--trace 透明模式
  components.sh             组件注册表：版本键 / 清单名 / 安装分发 / 依赖 / 进度权重
  runtime.sh                Node.js / JDK / Maven：下载、校验、解压、current 软链、bin 软链、profile.d、探测、卸载项
  composer.sh               Composer：固定版本 + SHA256、临时文件自检后原子替换、幂等、归属与卸载
  app.sh                    Node / Java 应用服务：unit + 环境文件渲染、端口预检、托管归属与移除边界
  redis.sh                  Redis / Valkey：发行版仓库安装、服务启停、配置/数据只读探测、状态 / 报表 / 卸载信息
  memcached.sh              Memcached：发行版包 + 托管 drop-in（仅回环、关 UDP）、dry-run、归属与卸载
  postgresql.sh             PostgreSQL：发行版包 + ALTER SYSTEM 回环监听、初始化、pdo_pgsql、pg_dumpall 备份、归属与卸载
  fail2ban.sh               fail2ban：托管 jail 渲染、SSH 登录方式保护、服务开关、状态与归属卸载
  version_check.sh          只读版本体检：配置 / 本机 / 上游最新 / EOL（endoflife.date，无 jq 依赖）
  upgrade.sh                同分支补丁升级：计划 / 范围过滤 / 包升级 / 源码补丁 / 服务重启
  selfupdate.sh             方案自更新：只读检查 / merge --ff-only / 配置备份 / 代码快照 / 回滚 / refresh
  migrations.sh             托管配置 schema 版本与增量迁移
  config_cmd.sh             config 子命令：show（含 JSON / shell / 来源）/ check / init / get / path
  preflight.sh              阶段 0：基础信息采集 + 体检报告 + 前置条件判定
  wizard.sh                 阶段 1 配置确认、阶段 2 组件清单、取消/撤销/互斥交互
  mirror.sh                 镜像探活、候选回落、下载、系统源替换与恢复
  nginx.sh php.sh db.sh     三个组件的安装与调优；db.sh 另含备份与跨大版本升级（db-upgrade）
  backup.sh                 备份范围 / 清单校验 / 保留策略 / 定时任务 / restore
  health.sh                 只读健康检查：服务 / 端口 / 磁盘 / 内存 / 证书 / 备份 / 待重启、文本与 JSON、告警与 timer
  sysbaseline.sh            系统基线：托管 sysctl、swapfile 与 fstab 去重、仅安全更新（不自动重启）
  vhost.sh                  虚拟主机 + 独立 PHP-FPM pool + 伪静态片段（WordPress / ThinkPHP / Laravel）
  https.sh                  证书签发/部署/SSL vhost/续期定时任务
  syssec.sh                 防火墙放行（firewalld / ufw）与 SELinux 适配
  uninstall.sh              卸载：路径护栏、托管判定、计划生成、打包备份、按序执行（含运行时）
  notify.sh                 告警推送（12 小时节流）
tools/
  renew-all.sh              每日续期任务（flock 防并发 + 双层失败判定）
  reset-db-password.sh      重置数据库 root 密码（等价于 webstack.sh db-passwd）
  selfcheck.sh              一键自检：bash -n + 顺序跑全部离线测试 + 汇总（--list / --fast / --stop-on-fail）
  sync-acme.sh              同步 acme.sh 固定版本到 vendor/，并更新 mirrors.conf 的地址与 SHA256
  webstack-completion.bash  bash Tab 补全（动作 / 全局选项 / config 子命令 / --with / preset）
vendor/                     第三方上游固定副本（acme.sh tag 归档 / 单文件 / GPL 许可证 / 元数据）
tests/                      离线测试（不需要 root、不联网），由 tools/selfcheck.sh 统一调度
  test-progress-offline.sh  进度引擎：宽度 / CJK / 颜色降级 / 透明模式 / 阶段化心跳 / 既有输出契约（167 项断言）
  test-runtime-offline.sh   组件注册表 + Node/JDK/Maven 端到端假安装 / 幂等 / 国内镜像顺序 / 补丁策略 / 卸载项（198 项断言）
  test-config-cmd-offline.sh config show/check/init/get/path + JSON / shell / 来源（129 项断言）
  test-audit-hygiene-offline.sh 静态卫生回归：解释器守卫 / 危险模式 / 文档一致 / 测试有效性（25 项规则）
  test-redis-offline.sh     Redis 组件：注册 / 版本与配置解析 / dry-run / 假安装 / Valkey 兼容 / 大版本源码模式 / 仅核心编译 / 编译工具链与失败诊断 / 卸载归属（67 项断言）
  test-version-check-offline.sh 版本体检：JSON 解析 / 最新版 / EOL / LTS / 报告降级（15 项断言）
  test-upgrade-offline.sh   升级计划：同分支补丁 / 范围过滤 / remi 只有 php 命令时的版本回退 / 分发参数 / dry-run（27 项断言）
  test-db-upgrade-offline.sh 数据库跨大版本：计划校验 / 类型不符 / MariaDB 逐版与 --force / 未托管与凭据失效拦截 / dry-run 零写入 / 执行顺序与状态迁移 / 备份、仓库、旧包移除失败恢复原服务 / RPM 旧包替换顺序 / 包版本不符恢复（73 项断言）
  test-self-update-offline.sh 方案自更新：VERSION / 本机覆盖层 / schema 迁移（缺目录自动创建、dry-run 零写入）/ 只读检查 / 分叉与脏工作区拒绝 / dry-run / 配置备份与代码快照 / refresh 边界 / vhost 重跑保留 443（44 项断言）
  test-safety-guards-offline.sh  入口 / 危险路径护栏：缺值死循环 / --root / 卸载逃逸 / 本机覆盖层加载 / status 只读（84 项断言）
  test-rewrite-offline.sh   伪静态：档位归一化 / 片段生成 / 自定义规则文件 / UTF-8 locale 提示 / 自定义 location 护栏 / HTTPS 重建复用与缺失回退 / 老站点兼容 / CLI 与向导接线（73 项断言）
  test-acme-vendor-offline.sh  acme.sh 供应链：vendor 哈希 / 下载优先级 / 哈希不符中止并清缓存 / tag 路径 / --outdated / 同哈希不重写（54 项断言）
  test-php-ini-offline.sh   PHP 自定义 ini：说明文件 / 加载顺序 / 重跑不覆盖 / Debian 与 RHEL 路径（14 项断言）
  test-supply-chain-offline.sh  下载供应链：Nginx 按版本哈希 / 缺失哈希拒绝编译 / 哈希不符中止 / MariaDB repo_setup 固定哈希（12 项断言）
  test-syssec-offline.sh    防火墙与 SELinux：firewalld / ufw 幂等放行 / 失败只告警 / 站点目录标签 / 开关关闭（26 项断言）
  test-db-backup-offline.sh 数据库备份：TCP / socket 凭据选择 / 失败清理半成品 / 无服务端跳过 / 升级前自动备份与失败中止（38 项断言）
  test-backup-restore-offline.sh 备份闭环：范围与站点排除 / 元数据与 SHA256 / 保留策略 / dry-run / 恢复前安全备份 / db / sites / config 回滚 / timer 与 cron / 权限收紧（49 项断言）
  test-health-offline.sh    健康检查：阈值与退出码 / JSON / 服务缺失与停止 / 证书与备份过期 / 告警节流键 / 只读不建目录 / timer 安装（97 项断言）
  test-system-baseline-offline.sh 系统基线：sysctl 托管与关闭 / swap 幂等与 fstab 去重 / dry-run / 安全更新托管配置 / health 提示 / 卸载只清托管（83 项断言）
  test-composer-offline.sh  Composer：固定版本与 SHA256 / 哈希不符中止 / PHP 缺失 / dry-run 零写入 / 幂等与缓存复用 / 非托管保留 / 卸载归属（73 项断言）
  test-fail2ban-offline.sh  fail2ban：配置校验 / jail 渲染与 ignoreip / 缺服务跳过 / dry-run / 开关关闭与启用 / SSH 登录保护 / 卸载只删托管（105 项断言）
  test-memcached-offline.sh Memcached：配置校验 / drop-in 渲染 / dry-run / 假安装与幂等 / 沿用既有实例 / 端口冲突 / 启动失败回滚 / 卸载归属（102 项断言）
  test-postgresql-offline.sh PostgreSQL：配置校验 / dry-run / 假安装与幂等 / 沿用既有实例 / 端口冲突 / 启动失败 / pdo_pgsql / pg_dumpall 备份 / 恢复前断开活跃连接 / 卸载与数据保留（112 项断言）
  test-app-service-offline.sh Node / Java 应用服务：unit 渲染 / 端口冲突与自有服务更新 / 路径与名称校验 / 启动失败回滚 / dry-run / list / 卸载边界与状态清理（154 项断言）
  test-deps-offline.sh、test-db-repo-offline.sh、test-db-unit-offline.sh …（其余 15 个既有脚本）
templates/                  21 个配置模板：nginx 主配置、systemd unit（含应用服务与续期）、日志轮转、HTTP/HTTPS vhost、
                            SSL 参数、ACME 片段、FPM pool、PHP ini（含用户自定义说明）、伪静态预设与
                            自定义说明、DB 调优、profile.d
```

## 扩展组件（Node.js / JDK / Maven / Redis / Memcached / PostgreSQL / Composer / fail2ban）

运行时与 LNMP 走同一套「清单 → 确认 → 进度 → 汇总 → 卸载」流程，可单选、可组合、可 `--preset`。
**版本选择只列 LTS / 稳定线**：Node.js 26 / 24 / 22（20 已 EOL 不列入）、JDK 25 / 21 / 17、Maven 3.10.0 / 3.9.16（无 LTS 概念）、Redis `auto`（发行版）/ `8` / `7`（源码编译）、Memcached / PostgreSQL 发行版稳定版：

```bash
sudo bash webstack.sh install --with node --node-version 24
sudo bash webstack.sh install --with jdk,maven --jdk-version 21
sudo bash webstack.sh install --preset java            # nginx,jdk,maven,mariadb
sudo bash webstack.sh install --preset full            # LNMP + 三种运行时 + Redis
bash webstack.sh status                                # 版本 / 安装位置
sudo bash webstack.sh uninstall --with runtime --dry-run
```

| 项目 | 说明 |
|---|---|
| 下载源 | **国内网络（`--mirror cn` / 向导选国内）**：Node → npmmirror / 华为云 / 清华 nodejs-release；JDK → 清华 Adoptium 镜像；Maven → 清华 / 华为 / 阿里 Apache 镜像；全部失败自动回落官方。**国际网络**：直连 nodejs.org / Adoptium API / archive.apache.org，不尝试国内镜像。Redis 走系统 apt 源（国内档位时随系统源一起切换）。候选与 URL 模板在 [`config/runtimes.conf`](config/runtimes.conf) |
| 安装布局 | `${RUNTIME_PREFIX}/<id>/<ver>`（默认 `/usr/local/node/24.11.0`），`<id>/current` 软链指向当前版本；`RUNTIME_LINK_BIN=yes` 时在 `/usr/local/bin` 维护 `node` / `npm` / `npx` / `java` / `javac` / `mvn` 软链 |
| 环境脚本 | `${RUNTIME_PROFILE_DIR}/webstack-<id>.sh`（默认 `/etc/profile.d`）：Node 前置 `PATH`，JDK 设 `JAVA_HOME` + `PATH`，Maven 设 `MAVEN_HOME` + `PATH`；**登录 shell 重新登录后生效**。非登录 shell / zsh 等未加载 `/etc/profile.d` 的环境，命令由 `/usr/local/bin` 软链兜底；`JAVA_HOME` 仍需 `source /etc/profile.d/webstack-jdk.sh` 或写入自己的 shell 配置 |
| 校验 | Node 校验 `SHASUMS256.txt`、Maven 校验 `.sha512`、JDK（开关打开时）通过 Adoptium assets API 校验 sha256；**哈希不符直接中止**。`RUNTIME_VERIFY_STRICT=yes`（默认）时，清单拉不到/缺条目也中止；内网镜像只有包没有清单时可设为 `no` 降级为告警 |
| 补丁策略 | `RUNTIME_PATCH_POLICY=latest`（默认）：重跑 install 时 Node.js / JDK 同一 LTS 主版本若上游有更新补丁则自动升级；`keep` 则已装同主版本即跳过。Nginx / Maven 为完整版本号，需改配置后重跑 |
| 幂等 | 同版本已装则跳过下载；升级只替换目标版本目录与 `current`；失败清理临时目录，不留半个版本 |
| 依赖 | Maven 自动补齐 JDK；Node / JDK / Maven 都是预编译包，不需要 `make` / `gcc` / C 库 |
| 卸载 | `uninstall --with runtime`（或 `node` / `jdk` / `maven`）、`--with redis` / `memcached` / `postgresql`：仅删除本脚本安装 / 托管过的实例；非托管安装保留 |
| Redis | `auto`：发行版仓库安装包并启动/开机自启（RHEL 10 起发行版为 Valkey，Redis 协议兼容），**不改写** `/etc/redis/redis.conf` 或 `/etc/valkey/valkey.conf`（默认仅监听 127.0.0.1）；`8`/`7`：源码编译到 `/usr/local/redis/<ver>`，托管配置 `/etc/redis/webstack.conf` + 独立 systemd 服务 `redis-webstack`，安装前要求 `${REDIS_PORT}` 空闲；两种模式的报表都会展示实际版本/端口/绑定/数据目录，卸载只清理脚本托管部分，数据保留 |
| Memcached | 发行版包 + 托管 drop-in（`MEMCACHED_DROPIN`，默认 `/etc/systemd/system/memcached.service.d/99-webstack.conf`）：`-l 127.0.0.1 -p 11211 -U 0`，内存 / 连接数从配置读取；**不改写**发行版 `/etc/memcached.conf` 或 `/etc/sysconfig/memcached`；Memcached 无认证，只允许回环绑定；本机已有实例只沿用不接管，卸载只删托管 drop-in 与脚本装的包 |
| PostgreSQL | 发行版包 + 最小化托管配置：包名按发行版（`POSTGRESQL_PKG_DEBIAN` / `POSTGRESQL_PKG_RHEL`），监听 `POSTGRESQL_BIND_ADDRESS:POSTGRESQL_PORT`（默认 `127.0.0.1:5432`），只接受回环地址。监听地址与端口通过 `ALTER SYSTEM` 写 `postgresql.auto.conf`，**不改写** `postgresql.conf` / `pg_hba.conf`；RHEL 首次 `postgresql-setup --initdb`，Debian 包未建集群时 `pg_createcluster`。有 PHP-FPM 时自动安装对应 `pdo_pgsql` 包并记录归属；本机已有实例只确保服务运行、不接管配置，卸载只停脚本装的服务 / 卸脚本装的包，数据目录默认保留 |

### Composer（PHP 依赖管理器）

Composer 作为可选组件走同一套清单 / 进度 / 状态 / 卸载流程，安装到 `/usr/local/bin/composer`：

| 项目 | 行为 |
|---|---|
| 版本 | 固定完整版本（当前 `2.11.2`），同时配置 `COMPOSER_SHA256`；下载后强制校验，哈希不符立即中止并删除坏缓存 |
| 依赖 | 需要 PHP CLI；`--with composer` 会自动补齐 `php` 组件，但本机已有 `php` 命令时不会重复安装 PHP 服务 |
| 安装 | 先写同目录临时文件 → 执行 `--version` 自检 → 原子替换；失败不破坏已有版本。已有同版本且非本脚本托管的文件保留、不接管 |
| 升级 | **不自动 `self-update`**：改 `COMPOSER_VERSION` 与对应 `COMPOSER_SHA256` 后 `sudo bash webstack.sh upgrade --with composer`（或显式 `install --with composer --composer-version ...`） |
| 卸载 | `uninstall --with composer` 只删除脚本托管的那一个文件；文件被手工替换 / `self-update` 后不再视为托管，保留 |

```bash
sudo bash webstack.sh install --with composer
composer --version
sudo bash webstack.sh uninstall --with composer --dry-run
```

### fail2ban（SSH / Nginx 防护）

fail2ban 与其它组件走同一套清单 / 进度 / 状态 / 卸载流程，但**默认只写配置、不启用服务**：

| 项目 | 行为 |
|---|---|
| 安装 | 发行版仓库安装 `fail2ban`，写托管 `/etc/fail2ban/jail.d/99-webstack.local`（0644）；已有非托管 jail 同名时先备份再覆盖，uninstall 时只删带托管标记的版本 |
| 默认 jail | `sshd`、`nginx-http-auth`、`nginx-limit-req`；未检测到 sshd / Nginx 时对应 jail 写 `enabled = false`（覆盖发行版默认），避免因缺日志启动失败 |
| 参数 | `FAIL2BAN_IGNOREIP`（默认 `127.0.0.1/8 ::1`）、`FAIL2BAN_BANTIME`、`FAIL2BAN_FINDITIME`、`FAIL2BAN_MAXRETRY`、`FAIL2BAN_JAILS` 写在 `[DEFAULT]` / 各 jail 段；`config check` 校验格式与 jail 白名单 |
| 开关 | `FAIL2BAN_ENABLE=no`（默认）：装包并写 jail 后停用服务，避免发行版 postinst 自动启动；只有明确设为 `yes` 才启用并开机自启 |
| SSH 保护 | 开启前读取 `/etc/ssh/sshd_config` / `sshd_config.d/*.conf`；检测到 `PasswordAuthentication yes` 或未显式关闭时中止，要求先确认密钥登录可用，或显式 `--force` / 向导内输入 `yes` 二次确认 |
| 状态 / 卸载 | `status` 展示版本、托管 jail 与启用状态；`uninstall --with fail2ban` 只停脚本启用的服务、卸脚本安装的包、删托管 jail；用户 `jail.local` 与其它 jail 配置保留 |

```bash
sudo bash webstack.sh install --with fail2ban                    # 只写配置，不启用
sudo bash webstack.sh --set FAIL2BAN_ENABLE=yes install --with fail2ban
sudo fail2ban-client status
sudo bash webstack.sh uninstall --with fail2ban --dry-run
```

## 应用服务（Node.js / JAR）

`app` 面向「已经放到服务器上的 Node / Java 应用」，只负责 systemd 托管层；不下载应用、不改应用目录。

```bash
# JAR：ExecStart=<java> -jar /opt/demo/app.jar
sudo bash webstack.sh app add --type jar --name demo --jar /opt/demo/app.jar --port 8080

# Node：ExecStart=<node> /opt/api/server.js；--dir 指定工作目录
sudo bash webstack.sh app add --type node --name api --node /opt/api/server.js \
    --port 3000 --dir /opt/api

bash webstack.sh app list                    # 只读，无需 root
sudo bash webstack.sh app remove --name demo --dry-run
```

| 项目 | 行为 |
|---|---|
| 生成文件 | `/etc/systemd/system/webstack-<name>.service` + `/etc/webstack/apps/<name>.env`（unit 644，env 640） |
| unit | `WorkingDirectory` / `EnvironmentFile` / `ExecStart` / `Restart=always` / `RestartSec=3s`；stdout/stderr 写 journald，`SyslogIdentifier=webstack-<name>` |
| 端口 | 写盘前用 `ss` / `netstat` 检查；被其他进程或另一个已托管应用（即使当前未启动）占用时拒绝并打印占用者。本应用自己的旧服务占着同一端口时允许更新并 `restart` |
| 校验 | 名称仅小写字母/数字/`-`/`_`；入口必须是存在的绝对路径；工作目录必须存在；解释器必须可执行；以上都在写入前完成 |
| 幂等 | 重复 `app add` 内容不变则跳过；已存在非托管 unit / env 默认拒绝，`--force` 覆盖前先备份；启动失败回滚本次写入并摘掉 enable 软链 |
| 卸载边界 | `app remove` 只 `disable --now` 并删除带托管标记的 unit 与 env，清理状态；**应用目录、日志、数据一律保留**。用户自建 unit 拒绝删除；被手工改掉标记的 env 保留 |
| 其它托管 unit | `app list/remove` 通过 `# webstack-app-type=` 区分应用 unit，不会误删 `webstack-renew.service` 等其它托管服务 |
| 日志 | `systemctl status webstack-<name>`；`journalctl -u webstack-<name> -f` |

> `app remove` 不会停止由应用自己 fork 出去、脱离 unit cgroup 的进程；如遇残留端口占用，按提示用 `ss -ltnp` 定位后处理。

## 版本更新策略（补丁升级怎么跟）

`version-check` 会拉取 endoflife.date 的上游发布 / EOL 数据，和「配置基线 / 本机已装」逐项对比；网络不可达时只显示本机信息，退出 0，不改任何东西。
`upgrade` 在此基础上只对**已安装且脚本托管**的组件做**同分支补丁升级**：先打印计划；`--dry-run` 零写入；`-y` 执行；`--with` 限定范围。跨 minor / 大版本不会自动做。

数据库的跨大版本（MySQL 8.4→9.7、MariaDB 12.3→13.x）走独立动作 `db-upgrade`，不混在 `upgrade` 里：它先验证当前实例类型与登录凭据，再把全库逻辑备份写到 `<时间戳>/db-pre-upgrade/`（备份失败直接中止），之后才停服、把脚本托管的仓库切到目标分支并升级服务端包；启动后登录回读版本，MariaDB 还会执行 `mariadb-upgrade` 更新系统表。RHEL 系的 MariaDB 包会主动拒绝跨大版本原地升级，脚本按官方路径先移除旧服务端包（数据目录与配置保留）再安装目标包；Debian 系走包管理器原地升级。目标版本必须在 `MYSQL_VERSION_CHOICES` / `MARIADB_VERSION_CHOICES` 内且高于当前版本；MySQL ↔ MariaDB 切换不支持。MariaDB 官方建议逐个大版本升级，脚本默认强制该规则，确需跳版时显式 `--force`。数据字典升级不可逆，失败不会自动降级，按日志用刚生成的备份恢复到新实例即可。

| 组件 | 版本怎么跟 | 补丁升级动作 |
|---|---|---|
| Node.js / JDK | 配置里是 **LTS 主版本**（Node 26/24/22，JDK 25/21/17），安装时联网解析最新补丁 | `RUNTIME_PATCH_POLICY=latest`（默认）下重跑 `install --with node` / `--with jdk`：主版本相同但补丁落后会自动装新补丁；设 `keep` 可锁定 |
| Nginx | 完整版本号（如 1.30.6 / 1.31.8），源码编译 | 上游发新补丁后改 `NGINX_VERSION_DEFAULT` 或 `--nginx-version`，重跑 `install --with nginx`；旧前缀会按新版本目录处理 |
| Maven | 完整版本号（3.10.0 / 3.9.16…） | 改 `MAVEN_VERSION_DEFAULT` 或 `--maven-version` 重跑；Maven 无 LTS，3.10.0 为 2026-09 新稳定线 |
| PHP / MariaDB / MySQL | 分支（如 8.4 / 12.3 / 8.4），走发行版仓库 | 分支内补丁随 apt 仓库更新：`apt-get --only-upgrade install <包>` 或系统常规升级后重启服务；数据库跨分支用 `db-upgrade --db-version <目标>`；`version-check` 会显示本机 / 上游最新 |
| Redis | `auto` 发行版稳定版；`8` / `7` 源码编译（基线 `REDIS_PATCH_8` / `REDIS_PATCH_7`） | `auto` 随系统 apt 升级；源码版改 `REDIS_PATCH_8` / `REDIS_PATCH_7` 与对应 SHA256 后重跑，会停旧服务、装新版本、保留旧目录与数据。源码版与发行版 Redis 不能同时占用 6379 |
| Memcached | 发行版稳定版（包名随配置 `MEMCACHED_PKG`） | `upgrade --with memcached` 只对本脚本装过的包执行 `--only-upgrade`（dnf 为 `upgrade`），重启服务；drop-in 与内存 / 端口参数不变 |
| PostgreSQL | 发行版稳定版（包名随配置 `POSTGRESQL_PKG_DEBIAN` / `POSTGRESQL_PKG_RHEL`） | `upgrade --with postgresql` 只升级本脚本装过的包并重启；`auto.conf` 与监听参数不变。跨大版本只支持 `pg_dumpall` + `restore` 迁移，不做原地 `pg_upgrade` |

EOL 数据（2026-11 核对）：Nginx 1.28 已于 2026-04-14 EOL；PHP 8.2 于 2026-12-31 EOL、8.3/8.4 仅安全维护；MariaDB 10.11/11.4/11.8/12.3 均为 LTS；MySQL 8.4/9.7 为 LTS；Node 26/24/22 为 LTS。`version-check` 的分支明细会实时显示这些日期。

## 方案自更新（self-update / refresh）

`upgrade` 升的是**组件**（Nginx / PHP / DB / 运行时），`self-update` 升的是**脚本自身**（代码、模板、文档）。两者互不替代。

```bash
bash webstack.sh self-update                     # 只读：当前/远端版本、新提交、待迁移 schema、工作区改动
sudo bash webstack.sh self-update -y             # 执行：git merge --ff-only → 用新代码 refresh
sudo bash webstack.sh self-update --apply        # 同上，但逐项确认
sudo bash webstack.sh self-update --to v1.2.0    # 指定分支 / 标签 / 提交（默认跟踪上游）
sudo bash webstack.sh self-update -y --backup-db # 更新前额外做一次数据库逻辑备份
sudo bash webstack.sh self-update --rollback     # 回退到上一次自动更新前的提交并 refresh
sudo bash webstack.sh refresh                    # 只重建托管系统配置，不跑更新
```

边界与安全约定：

| 项目 | 行为 |
|---|---|
| 会做 | 快进合并上游代码；备份配置；生成当前代码快照（`git archive`，600）；记录更新前后提交；用**新代码**启动子进程执行 `refresh` |
| 不会做 | 安装 / 升级组件；重写站点 vhost；改软件源；动 `config/local.conf`；覆盖用户手写配置 |
| 拒绝条件 | 工作区有未提交的受跟踪改动；本地与远端分叉（需先手工 rebase / 合并）；远端不可达（除非 `--to` 指向本机已有 ref） |
| 回滚 | `--rollback` 仅在**本命令执行过**更新时可用（记录在状态目录），要求工作区干净，`git reset --hard` 到记录的前一提交后 refresh |
| 运行身份 | 以 root 执行时，`fetch` / `merge` / `reset` 自动切换到仓库属主身份运行（使用该用户的 SSH key / git 配置），避免 root 无凭据导致 fetch 失败，也避免把工作区文件改成 root 属主；`git archive` 仍由 root 写入备份目录 |
| 离线包 | 非 git 目录不会自动更新；解压新版覆盖后执行 `refresh` 即可 |
| 并发 | 用 `flock` 防止两个 self-update / refresh 同时改配置；拿不到锁直接中止 |

`refresh` 只重建脚本托管的系统级配置：Nginx 主配置 / snippets / systemd 单元 / 日志轮转、PHP ini 与 FPM 单元、防火墙与 SELinux 适配、证书续期计划；**不重装组件、不改站点 vhost、不碰用户自定义文件**。没有检测到任何托管组件时只告警。

配置迁移用 `$STATE_DIR/state/schema_version` 记录已完成的最高版本，`refresh` 只跑增量迁移；自更新检查里会显示「待迁移 schema N → M」。更新代码后如果 `refresh` 失败，终端会直接给出重跑 `refresh` 或 `--rollback` 的命令，不会停在「新代码 + 旧托管配置」而不提示。

重复执行 `vhost --domain` 时，已开 HTTPS 的托管站点会按证书元数据（`$STATE_DIR/certs/<域名>`）重建 80→443 配置并保留证书，**不会重签**；证书文件缺失时拒绝执行，避免用 HTTP 配置把 443 整段覆盖掉。

`VERSION` 记录方案版本；`--version` / 启动横幅显示「版本号（git 短哈希）」，有未提交改动时标注 `+改动未提交`。

## 配置工具（config / --set / Tab 补全）

「配置在哪、当前生效值是什么、从哪来的」不用再翻文件：

```bash
bash webstack.sh config show --sources     # 分组表格：有效值 + 来源（default / file:<路径> / cli）
bash webstack.sh config show --json        # 机器可读，适合审计 / 提交 CMDB
bash webstack.sh config show --shell       # 输出可 source 的 KEY='value'
bash webstack.sh config check              # 语法 / 只允许变量赋值 / 枚举 / 路径 / notify.conf 权限
bash webstack.sh config init /etc/webstack-conf   # 复制一份 600 权限的本地配置
bash webstack.sh config get NGINX_VERSION_DEFAULT
bash webstack.sh config path               # 配置加载顺序
sudo bash webstack.sh --set PHP_MEMORY_LIMIT=512M --set RUN_USER=nginx install --preset web
source tools/webstack-completion.bash      # Tab 补全（或放进 /etc/bash_completion.d/）
```

- `--set` 只允许覆盖**已定义**的配置键（拼错会告警而不是静默无效），仅本次生效、不写回文件；它在配置加载后、阶段 0 体检之后生效，所以体检报告里显示的路径/版本可能仍是配置文件原值；
- 启动横幅会列出本次实际加载的配置文件与生效的 `--set` 项；
- `config check` 不需要 root，也不写任何文件，适合放进 CI 或部署前检查。

## 透明与进度

- **每一步看得见**：启动横幅带代码指纹（git 短哈希 + 未提交标记）与配置文件列表；阶段级进度 + 命令级心跳；
  每步标注上一步耗时并估算剩余；安装结束汇总列出本次写入的每个文件与备份位置。
- **进度条自适应**：心跳按终端宽度截断（拿不到列宽时按 80 列兜底再留 1 列余量，确保原地刷新永不折行）、
  按显示宽度（CJK 算 2 列）计算、`NO_COLOR` / 非 UTF-8 时不出 ANSI / 降级为 ASCII 条；重定向到文件或
  `--no-progress` 时退化为普通行，日志里没有 `\r` 与转义。
- **心跳说清在做什么**：下载 / 装包 / 编译 / 复制安装 / 配置 / 清理各有明确动词和计数，
  `make` 与 `make install` 拆成两个阶段，复制文件时显示「正在安装 Nginx（复制文件）」。原生日志里的
  `\r` 刷新片段与 TAB 会先折成单行再截断，不会把多帧糊成一行；有活动心跳时日志先清行再写。
- **`--trace`**：把长命令的 stdout / stderr 实时镜像到终端（不丢行），同时完整写入日志；失败仍回显末尾若干行。
- **`--dry-run` 零系统写入**：不建日志 / 备份 / 状态目录（日志写临时文件），缺失命令只告警。
- **失败不猜**：命令失败时回显真实输出末尾、`nginx -t` 逐行、端口占用者 PID / 进程名、数据库临时密码位置与手工修复命令；
  数据库密码只显示在终端、不进日志，命令行传密码改用 `MYSQL_PWD`（`ps` 不可见）。

## 一键自检

```bash
bash tools/selfcheck.sh               # bash -n 全部脚本 + 顺序跑全部离线测试 + 汇总
bash tools/selfcheck.sh --list        # 只列检查项
bash tools/selfcheck.sh --fast        # 跳过最慢的几项（会说明跳过项）
bash tools/selfcheck.sh --stop-on-fail
```

自检不联网、不需要 root、不写系统目录，适合在目标机首次部署前、升级后或 CI 里跑一遍。
另外 `tests/test-audit-hygiene-offline.sh` 把「以后别再犯」的规则固化成了静态检查（`set -e`、
`curl | sh`、密码进命令行 / 日志、`rm -rf` 危险展开、bash 4.3+ 特性、README 与目录结构一致等）。

## 安全约定（重复执行时）

- 已安装且版本匹配的组件**跳过**；已存在的数据库绝不重置 root 密码、绝不改写原有 `my.cnf`；类型不符 / 找不到服务单元 / 启动失败只告警，不让既有实例的问题拖垮整次安装
- 只有残留数据目录 / 单元文件、没有服务端包或二进制时**不算**「已安装数据库」：preflight 明确提示，`install` 在动任何文件前中止，避免用低版本覆盖更高版本的数据目录。沿用既有实例时按服务端真实版本展示，root 密码保持原样
- 脚本生成的配置首行带 `# Managed by webstack.sh — DO NOT EDIT`；**无此标记的文件一律视为用户资产，绝不覆盖**，只在旁边留一份 `.webstack.dist` 供对比
- 只有显式 `--force` 才覆盖用户配置，且覆盖前仍做时间戳备份
- `nginx -t` / `php-fpm -t` 失败时 `rollback_since` 只回滚**本阶段**写入，不误伤前面已装好的组件
- 日志全部走 stderr，stdout 只留给函数返回值，避免命令替换被日志文本污染
- 所有配置写入前备份到 `${BACKUP_ROOT}/<时间戳>/`，并生成变更清单
- 数据库 root 密码通过 `MYSQL_PWD` 环境变量传给客户端，**不拼进命令行**（`ps` 不可见）；失败路径的手工 `ALTER USER` 命令只打印到终端，不写日志
- 卸载打包的 `uninstall-*.tar.gz` 用 `umask 077` 生成并 `chmod 600`（里面可能含 TLS 私钥、acme 账户密钥、数据库凭据）；凭据文件与私钥始终 600
- 删除文件 / 目录前统一过 `un_path_guard`；`--domain` 拒绝 `../` 等路径逃逸；站点根目录拒绝 `/etc`、`/usr`、`/var/lib` 等系统目录
- 卸载按**归属**执行：没有本脚本状态记录的数据库 / PHP 只删托管配置，绝不停服务、卸软件包或删数据；`--purge-data` 也只对本脚本装过的数据目录生效
- `status` / `health` / `check` 是严格只读：不创建日志 / 备份 / 状态目录（日志写临时文件），`auto` 镜像档位也不做联网探测/写缓存
- **配置文件是 bash 脚本**：`--config` 指定的文件会被 `source`（这是 oneinstack 类工具的通用约定）。只应使用自己控制的文件；`config check` 会拦截明显的命令注入（`; & | < >`、反引号、`$()`），但它不是沙箱，不要对来源不明的文件执行任何动作
- `--dry-run` 严格零系统写入：不建日志 / 备份 / 状态 / 源码缓存目录，日志写 `mktemp` 临时文件；镜像档位也不落盘
- 下载后以 root 执行的组件（Nginx 源码、mariadb_repo_setup、acme.sh）均按 SHA256 固定并在校验失败时中止；Nginx 按 `NGINX_VERSION_DEFAULT` 取 `NGINX_SHA256_<ver>`，未知版本在 `NGINX_DOWNLOAD_CHECKSUM_REQUIRED=yes`（默认）下直接拒绝编译
- 安装期自动适配系统安全策略：检测到 firewalld / ufw 时永久放行 80/443（`FIREWALL_AUTO_OPEN`），SELinux Enforcing 时打开 `httpd_can_network_connect_db` 并给站点根目录打 `httpd_sys_content_t` 标签（`SELINUX_AUTO_ADAPT`）；适配失败只告警并给出可复制的修复命令，不改动其他 SELinux 策略
- `backup` 除配置外还做数据库全库逻辑备份（`mariadb-dump` / `mysqldump`，`--single-transaction --routines --events --triggers --all-databases`），目录 700、文件 600；升级计划包含数据库时先自动备份，失败即中止升级

## 备份与恢复

```bash
# 配置 + 数据库全库逻辑备份；站点目录由 BACKUP_INCLUDE_SITES=yes 打开
sudo bash webstack.sh backup
# 默认在 ${BACKUP_ROOT}/run-<时间戳>/：MANIFEST / .backup-meta / SHA256SUMS / db/
```

`BACKUP_SCHEDULE=yes`（默认）时，`install` / `refresh` 会维护每日备份任务：systemd 用 `webstack-backup.timer`，无 systemd 时写 `/etc/cron.d/webstack-backup`。`BACKUP_TIME` 同时支持 OnCalendar（`*-*-* 02:40:00`）和 `HH:MM`；`BACKUP_KEEP_DAYS` / `BACKUP_KEEP_COUNT` 控制保留，`BACKUP_INCLUDE_SITES` 决定是否打包 `${WEB_ROOT_BASE}`，`BACKUP_SITE_EXCLUDES` 默认排除 `_acme`、`cache`、`logs`、`node_modules`。

`restore` 只接受 `${BACKUP_ROOT}/run-*` 下带 `.backup-meta` 的完整备份，并先校验 `SHA256SUMS`：

```bash
sudo bash webstack.sh restore --list
sudo bash webstack.sh restore --latest-backup --only db --dry-run
sudo bash webstack.sh restore --from /var/backups/webstack/run-20261116-024000 --only db
# --only 可选 all（默认）/ db / config / sites
```

恢复前会自动做一份安全备份。`db` 用现有凭据或 socket 导入；`sites` 解压到 `${WEB_ROOT_BASE}`；`config` 回写清单里的配置并执行 `nginx -t`，校验失败会自动回滚配置。交互模式必须输入 `yes`，`-y` 需同时加 `--force`；`--dry-run` 零写入。

`upgrade` 的计划里包含数据库包升级时，会在确认后、执行前自动做一次全库备份到 `<时间戳>/db-pre-upgrade/`；备份失败则中止升级，数据库保持原状。设置 `DB_BACKUP_BEFORE_UPGRADE=no` 可关闭（不推荐）。`db-upgrade` 的备份是强制项，不受该开关影响：备份失败、gzip 校验不通过都会在停服前中止。备份需要数据库服务正在运行，且本机有 `mariadb-dump` / `mysqldump`；没有数据库服务端时自动跳过。

恢复是破坏性操作，建议先在测试实例演练；恢复后按站点逐个验证连接与页面。备份文件含全部业务数据，按敏感数据管理。

## 健康检查与告警

`health` 是严格只读动作（无需 root，不创建日志 / 备份 / 状态目录），一次检查服务、端口、容量、证书、备份与重启标记：

```bash
bash webstack.sh health          # 文本报告
bash webstack.sh health --json   # 机器可读（status / exit_code / checks[]）
```

| 检查项 | 判定 |
|---|---|
| 服务 | Nginx / PHP-FPM / 数据库 / Redis / Memcached / PostgreSQL：未安装则跳过；已安装但未运行记严重；unit 缺失记告警 |
| 端口 | 80 未监听记严重；存在证书时再查 443（`HEALTH_CHECK_PORTS=no` 可关闭） |
| 磁盘 / 内存 | 根分区使用率与内存使用率，超过 `HEALTH_DISK_WARN/CRIT`、`HEALTH_MEM_WARN/CRIT` 分别告警 / 严重 |
| 证书 | 遍历 `${STATE_DIR}/certs/*` 的 `fullchain`，剩余天数低于 `HEALTH_CERT_WARN_DAYS` / `HEALTH_CERT_CRIT_DAYS` 告警 / 严重 |
| 备份 | 最近一次带 `.backup-meta` 的完整备份距今超过 `HEALTH_BACKUP_WARN_HOURS` / `HEALTH_BACKUP_CRIT_HOURS` 告警 / 严重；从未备份记告警 |
| 待重启 | `/var/run/reboot-required`、`/run/reboot-required` 或 `needs-restarting -r` 命中记告警 |

退出码：`0` 正常、`1` 告警、`2` 严重。出现告警 / 严重项时复用 `notify.sh` 的 webhook / 邮件通道，同一检查项按 `NOTIFY_THROTTLE_SECONDS`（默认 12 小时）节流，不会刷屏。

`HEALTH_SCHEDULE=yes`（默认）时，`install` / `refresh` 维护 `webstack-health.timer`（`HEALTH_TIME` 为 OnCalendar，`HEALTH_RANDOM_DELAY` 打散并发；无 systemd 时跳过并告警）。手工触发一次：`sudo systemctl start webstack-health.service`。

## 系统基线（sysctl / swap / 安全更新）

`install` / `refresh` 会应用一套最小系统基线，全部只写脚本托管内容：

| 项 | 默认 | 行为 |
|---|---|---|
| sysctl | `SYSCTL_TUNE=yes` | 写 `/etc/sysctl.d/99-webstack.conf` 并 `sysctl -p`：`vm.overcommit_memory=1`（Redis）、`net.core.somaxconn=65535`、`fs.file-max=1048576`、`vm.swappiness=10`；用户已有同名文件无托管标记时只留 `.webstack.dist`，不覆盖 |
| swap | `SWAP_SIZE=""` | 非空（如 `2G`）时创建/启用 `/swapfile.webstack`，fstab 写入带托管标记的一条记录；重复执行不重复写、托管条目重复时自动去重；用户自己的 swap 条目与 swapfile 不动 |
| 安全更新 | `AUTO_SECURITY_UPDATES=no` | `yes` 时安装 `unattended-upgrades` / `dnf-automatic`，只做安全更新、不自动重启；Debian 写托管 apt drop-in，RHEL 写托管配置 + systemd drop-in（不改发行版 `/etc/dnf/automatic.conf`） |

`SWAP_SIZE` 留空或设为 `0` 表示不创建 swap。关闭上述开关后，下次 `install` / `refresh` 只移除脚本托管的那部分配置，不碰用户配置。`health` 在启用自动安全更新后，会用本地索引检查待安装的安全更新并给出告警。

```bash
# 调整后重跑 refresh 即可应用
sudo bash webstack.sh --set SWAP_SIZE=2G --set AUTO_SECURITY_UPDATES=yes refresh
```

## HTTPS 与续期

使用 acme.sh（下载到本地后执行，不使用 `curl | sh`，安装时 `--nocron` 禁用其自带定时任务）。版本固定为 tag（当前 `v3.1.6`），源码归档与单文件都放在本仓库 `vendor/` 下，并由 `tools/sync-acme.sh` 同步 tag、commit 与 SHA256：

1. `--mirror cn` 时优先从本仓库 Gitee 的 `vendor/` 固定副本下载；
2. 官方 GitHub 同 tag 归档兜底；
3. 前两者都失败时退回单文件版（仅 webroot / standalone，DNS-01 需完整 tarball）。

任何来源下载后都按 `ACME_TARBALL_SHA256` / `ACME_SINGLE_SHA256` 校验，**哈希不符立即中止**，不会把未知内容以 root 执行。升级 acme.sh：`bash tools/sync-acme.sh --latest`，提交 `vendor/` 与 `config/mirrors.conf` 后推送到 Gitee；tag / commit / 两个哈希都没变时脚本只做校验，不重写 vendor 文件、不更新 `SYNCED_AT`，也不产生无意义 diff。定期检查上游：`bash tools/sync-acme.sh --outdated`（0=已最新，1=有新版，2=查询失败），可配 cron / CI；升级仍需人工审阅后提交，不自动跟随上游。续期统一由 `tools/renew-all.sh` 承担：**systemd timer 优先、cron 兜底**。

失败判定为两层：`acme.sh --renew` 退出码 **和** 续期后证书剩余天数是否仍低于 30 天——能抓到「返回 0 但证书没换上」的假成功。告警支持企微/钉钉/飞书/Slack webhook 与邮件，带 12 小时节流防刷屏。

## 自定义配置

复制配置文件再改，不要直接改仓库内的默认值（避免升级时被覆盖）：

```bash
# 一条命令生成 600 权限的本地配置副本（versions / runtimes / mirrors / notify）
bash webstack.sh config init /etc/webstack-conf
sudo bash webstack.sh --config /etc/webstack-conf/versions.conf install --all

# 也可以手工复制（仓库默认值升级时不会被覆盖）
cp config/versions.conf config/versions.local.conf
cp config/runtimes.conf config/runtimes.local.conf
sudo bash webstack.sh --config /path/to/versions.local.conf install --all

# 推荐：在配置目录写一个只含覆盖键的 local.conf（被 .gitignore 排除，self-update 不会动它）
cat > config/local.conf <<'EOF'
PHP_VERSION_DEFAULT="8.5"
MIRROR_PROFILE="cn"
EOF

# 临时覆盖，不落盘（优先级最高）
sudo bash webstack.sh --set NGINX_MAKE_JOBS=2 --set PHP_MEMORY_LIMIT=512M install --preset web

# 改完先校验：语法 / 枚举 / 路径 / 权限
bash webstack.sh config check /etc/webstack-conf/versions.conf
bash webstack.sh config show --sources
```

`--config` 指定副本时，会优先读取**该副本所在目录**的 `runtimes.conf` / `mirrors.conf` / `notify.conf` / `local.conf`。加载顺序为：默认值 → `versions.conf` → `runtimes.conf` → `mirrors.conf` → `notify.conf` → `local.conf`（可选覆盖层，只写要改的键）→ `--set`（仅本次）。`config show --sources` 会把来自覆盖层的项标为 `local`。配置文件只允许变量赋值与注释，不要写命令；`config check` 会拦下非法行、非法枚举与相对路径。

> ⚠️ `notify.conf` 里的 webhook 地址属于凭据，**不要提交到公开仓库**；`.gitignore` 已排除 `*.local.conf` 与 `config/local.conf`。

### PHP 配置（ini）写在哪

脚本不改发行版自带的 `php.ini`，只写两个托管 drop-in：

| 文件 | Debian / Ubuntu | RHEL / remi |
| --- | --- | --- |
| `10-webstack-opcache.ini`（启用 opcache 时） | `/etc/php/<ver>/fpm/conf.d/` | `/etc/php.d/` |
| `99-webstack.ini`（通用调优） | 同上 | 同上 |

安装 PHP 时还会在同一目录生成 `zz-webstack-custom.ini`，内容只有说明和示例，**已存在就永不覆盖**。把自己的指令直接写进这个文件即可；`zz-` 前缀保证它排在 `99-webstack.ini` 之后加载，同名指令会覆盖脚本默认值：

```bash
sudoedit /etc/php/8.4/fpm/conf.d/zz-webstack-custom.ini
sudo /usr/sbin/php-fpm8.4 -t && sudo systemctl reload php8.4-fpm
# RHEL：sudoedit /etc/php.d/zz-webstack-custom.ini && sudo php-fpm -t && sudo systemctl reload php-fpm
```

站点级限制（`open_basedir`、`error_log`、慢日志）不要写全局 ini，改对应的 FPM pool：Debian / Ubuntu 在 `/etc/php/<ver>/fpm/pool.d/`，RHEL / remi 在 `/etc/php-fpm.d/`。CLI 是独立目录（Debian 下为 `/etc/php/<ver>/cli/conf.d/`），要让 `php -i` 也生效需另放一份。

### 站点伪静态（rewrite）写在哪

每个站点的 vhost 在 server 级 include 一个固定的用户规则文件，**只改这个文件即可**：

| 用途 | 路径 |
| --- | --- |
| 预设规则（脚本托管，勿改） | `<片段目录>/rewrite-<域名>.conf` |
| 用户自定义（只生成一次，永不覆盖） | `<片段目录>/rewrite-<域名>-custom.conf` |

`<片段目录>` 即 `versions.conf` 里的 `NGINX_SNIPPET_DIR`，默认 `/etc/nginx/snippets`。自定义文件里写 `rewrite` / `return` / `if`，或精确 / 前缀 `location`（如 `location = /healthz`、`location ^~ /downloads/`）；server 级规则在 `location` 匹配之前执行，因此可以拦截特定路径，WordPress / ThinkPHP / Laravel 预设仍负责默认的 PHP 回退。纯静态站点也会生成这个文件，可用来加跳转或防盗链规则。

不要写 `location /`（与 vhost 自带的重叠，`nginx -t` 会报 `duplicate location "/"`），也不要写 `location ~ \.php$`（会遮蔽管理的 PHP-FPM location，导致 PHP 不执行）。自定义片段在 PHP location 之后 include，正是为了让管理的 `.php` 正则优先匹配。

```nginx
rewrite ^/old/(.*)$ /new/$1 permanent;
location = /healthz { return 200 "ok\n"; }
```

改完执行 `nginx -t && systemctl reload nginx`。不要写 `try_files`（默认回退已在 `location /` 里），也不要重写 `/.well-known/acme-challenge/`，否则证书续期会失败；想完全关掉预设、只用自己的规则，建站或重建时加 `--rewrite none`。

> 生成文件的注释是 UTF-8。若 `vim` 打开显示乱码（常见于 `LANG` 未设置的 Debian 最小安装），请用 `LANG=C.UTF-8 vim <文件>` 打开，或先 `export LANG=C.UTF-8`。**不要**用 `:e ++enc=utf-8` 或给文件加 `fileencoding` modeline 抢救：在 `encoding=latin1` 下它们会把中文写坏。`zz-webstack-custom.ini` 同理。

## 依赖与软件源排错

清单确认后，脚本才会安装编译依赖。依赖分三档：**必需**（`curl ca-certificates tar gzip`）、**仅编译 Nginx 需要**（`make gcc` + C 库头文件 + `pcre2-devel zlib-devel openssl-devel` / `libpcre2-dev zlib1g-dev libssl-dev`）、**可选**（`socat cronie gnupg2 wget pkgconf-pkg-config openssl xz`）。只装 PHP / 数据库 / Node.js / JDK / Maven 时不会要求 `make` / `gcc`：运行时是官方预编译包，PHP/DB 走仓库包，装一个用不到的编译器只会浪费空间。可选项装不上只告警，不会中止。

编译类依赖不再只看「头文件在不在」：装完会用 `cc` **真编译链接**一个小程序（`-lpcre2-8` / `-lz` / `-lssl -lcrypto`），和 `./configure` 的判定口径一致。dev 包不完整、装错架构、`.so` 缺失都会在这里提前拦住并给出 `--reinstall` 命令，而不是等到编译阶段才失败。

组件清单在 `--with` 与向导里是逗号分隔（`nginx,php,mariadb`）。判断「是否需要装编译档」前会先归一化，否则 `nginx,php` 匹配不上 `nginx`，`libpcre2-dev` 等三个包会被整档跳过，最终在 `./configure` 报 `the HTTP rewrite module requires the PCRE library`。

装不上时终端会直接给出 dnf/apt 的原始报错末 12 行 + 按发行版定制的处理建议。常见情形：

| 现象 | 原因 | 处理 |
|---|---|---|
| `No match for argument: pkgconfig` / `Unable to find a match: pkgconfig` | RHEL 系 `pkgconfig` 是 `pkgconf-pkg-config` 的*虚拟提供*，不是真实包名 | 新版已自动按 `--whatprovides` 识别并提供 `pkgconf-pkg-config` 候选；老版手工 `sudo dnf install -y pkgconf-pkg-config` |
| `Unable to find a match: <任意包>` | 仓库未启用 / 未注册 / 元数据为空 | `sudo dnf repolist --all`；RHEL 订阅版 `sudo subscription-manager register --auto-attach`；`apt` 系 `sudo apt-get update` |
| 开了国内镜像后所有仓库都 404 | 系统源被改到了与发行版不匹配的镜像 | 加 `--no-mirror` 重跑（脚本本身失败会自动还原 `*.webstack-orig`） |
| `Nginx 编译依赖不可用（pcre2 zlib openssl）` | 依赖包可能已装，但头文件缺失 / `.so` 链接不到（dev 包不完整、装错架构） | 新版用真实编译链接探测，失败时回显编译器输出并中止在 `./configure` 之前；按提示执行 `sudo apt-get install --reinstall -y libpcre2-dev zlib1g-dev libssl-dev`（RHEL：`dnf reinstall -y pcre2-devel zlib-devel openssl-devel`） |
| 阶段 0 报 `未检测到启用的软件仓库` | 体检阶段就发现装不了包 | 先修好仓库再跑向导，避免填完整套菜单才失败 |
| 阶段 0 在 Debian 12+ / Ubuntu 24.04+ 误报 `未检测到启用的软件仓库` | 这些版本默认使用 deb822 格式的 `/etc/apt/sources.list.d/*.sources`，里面只有 `Types:` / `URIs:` 字段，没有传统的 `deb http://...` 行；旧版只统计后者 | 新版同时解析 deb822 配置（跳过 `Enabled: no`）；可运行 `bash webstack.sh preflight` 复检 |
| 阶段 0 停在「包管理器」那一行不动，后面的「软件仓库」永远不出来 | 5b 的仓库统计对 `/etc/apt/sources.list*` 做无超时读取：该路径若是 FIFO、指向设备 / 网络挂载的符号链接，或 `sources.list.d` 本身是符号链接，`grep` / `awk` 会一直阻塞；向导不报错、按键只回显 | 新版只把普通文件交给 `grep` / `awk`（`find -H -type f`），并给 `find` / `grep` / `awk` 各加超时，异常文件会被跳过而不是卡死；旧版可先 `timeout 5 grep -rhE '^[[:space:]]*deb' /etc/apt/sources.list /etc/apt/sources.list.d/` 确认卡在哪 |
| `仓库中找不到 mysql 8.4 的服务端包` | 仓库文件指向了没有该版本 repodata 的镜像目录（或文件是旧的脚本托管文件、指向别的版本） | 新版会先探该版本 `repomd.xml`，探不到自动回落官方源，并打印「已启用仓库 / 可见包」诊断；旧版请删掉 `/etc/yum.repos.d/webstack-mysql.repo` 后重跑 |
| `检测到用户自定义配置，未覆盖：…/nginx.conf` | 该文件没有托管标记 | 若是 `make install` 出的出厂配置（与 `nginx.conf.default` 内容一致），新版会直接替换；若是你自己改过的，脚本只在旁边留 `.webstack.dist` |
| `Failed to enable unit: Unit file mariadb.service does not exist` | 装的是 MySQL（单元名 `mysqld`），但探测走了硬编码兜底 `mariadb`。根因是 `systemctl list-unit-files \| grep -q` 在 `set -o pipefail` 下必然失败：grep 一命中就退出，systemctl 收到 SIGPIPE（141），管道整体被判为「没匹配」 | 新版按安装类型排候选（mysql → `mysqld`/`mysql`/`mariadb`）并直接检查单元文件是否存在，不再解析命令输出；找不到时会打印候选名单与本机实际存在的相关单元。旧版可手工 `sudo systemctl enable --now mysqld` 后重跑 |
| `lib/common.sh: line 371: PKG_MGR: unbound variable`（刚打出启动信息就退出） | `PKG_MGR` / `OS_*` 只在 `detect_os()` 里赋值，而 `install` / `vhost` / `https` 都会经 `check_prerequisites → detect_os`；`uninstall`、`status`、`backup` 直接进自己的流程，第一次调用 `pkg_installed` 就撞上 `set -u` | 新版给这些变量补了空字符串默认值，并加了惰性探测 `ensure_os()`（包相关函数各自先自愈，入口分发前再统一补一次），探测不到包管理器时只降级为「当作没装」，不会中止；`bash webstack.sh status` 也可用来快速验证。旧版临时绕过：`sudo bash webstack.sh uninstall ... --keep-packages` 前先跑一次 `sudo bash webstack.sh check`（会填好变量） |
| `ERROR 1819 (HY000): Your password does not satisfy the current policy requirements`（终端只显示「root 密码未能自动设置」） | MySQL 8.4 默认启用 `validate_password`（MEDIUM：≥8 位且含大小写+数字+特殊字符）。老版本自动生成的密码是纯字母数字、手动输入的常是纯数字，两者都被这个策略拒掉；脚本还把三条改密策略拿同一个不合格密码重试，于是全失败，错误原因被「未能设置」盖住 | 新版改了三点：① 生成器产出 24 位四类字符齐备的密码；② 改密前先读实例的 `validate_password` 策略逐条判定，不达标就换成合规密码（凭据里已有能登录的密码则沿用它，不轮换）；③ 手动/配置的密码在**动系统之前**就按默认策略拦下，并说明缺哪一类。已经装完的机器：重跑 `install`（会自动重试改密）或用 `--db-root-password-auto` 让它生成合规密码 |
| `无法自动设置 root 密码` 但服务其实正常 | ① 老版在装完包、**服务还没启动**时就去 `ALTER USER`；② MySQL 8.4 首次初始化给的是**临时密码**，只写在错误日志里，路径随发行版而变（`/var/log/mysqld.log`、`/var/log/mysql/error.log`、datadir 下 `*.err`）；③ 只试 socket 一种认证方式，MySQL 上必然不通；④ 改完不看结果 | 新版顺序是「配置 → 启动 → 等就绪（最多 120s）→ 三条策略依次改密（socket 免密 → 首次临时密码 → 免密重启兜底）→ **用新密码回读登录验证**」，凭据文件里的 `DB_ROOT_PASSWORD_STATUS` 如实记录结果。仍失败时终端给出三行可复制的手工命令，重跑 `install` 会自动重试（不会重装组件） |
| `Job for nginx.service failed because the control process exited with error code` | 常见三种：① 阶段 1 的「Nginx 主配置文件」填成了目录（如 `/usr/local/nginx`），主配置写到了错误位置；② 主配置目录里没有 `mime.types`；③ 80/443 被别的进程占着 | 新版**先 `nginx -t` 再启动**，失败时直接打印 `nginx -t` 的真实报错行、端口占用者 PID/进程名、`journalctl -u nginx` 与 `error.log` 尾部，然后回滚本次写入；阶段 1 现在也会拒绝「文件项填目录」与非 `.conf` 路径，并对 `/usr/localcal` 这类手误提示确认 |
| `[FAIL] Nginx ./configure 失败`（终端看不到原因） | 旧版只打印「详见日志」，编译器的真实报错全在日志里；常见原因是 `cc` 不可用、开发库缺库文件（头文件在但 `.so` 不在 / dev 包不完整）、或源码缓存目录挂载了 `noexec` | 新版失败时直接回显日志末尾 20 行 + **`objs/autoconf.err` 里探测程序的编译/链接报错**（例如 `ld: cannot find -lpcre2-8`）+ 四类常见原因；完整日志仍在 `/var/log/webstack/`。也可执行 `sudo tail -n 60 /var/log/webstack/webstack-*.log` |

| `nginx: [emerg] invalid number of arguments in "ssl_certificate"` | 证书没签下来，但主流程没停：`primary=$(https_issue ...)` 的命令替换开了子 shell，`die` 里的 `exit` 只退出子 shell，主流程拿着空字符串继续渲染，443 配置里就出现 `ssl_certificate ;`。空路径还会把 80→443 跳转一起写进去，等于顺手把还能用的 HTTP 站点打挂 | 新版把结果改成全局变量（`HTTPS_PRIMARY` / `HTTPS_CERT`），`die` 能真正终止；渲染前再查一遍证书非空且文件存在。签发失败时**一行配置都不写**，原 HTTP 站点原样可用。重跑只补证书这一步 |
阶段 0 的只读体检也会报告「软件仓库」这一项，属于**提前告知**：那时不会装任何东西。

### 装到一半失败后怎么恢复

脚本的每一步都可重入：已编译的组件会按状态标记跳过、托管的配置文件会覆盖、无托管标记的用户配置只备份不覆盖。所以失败后**修好原因再跑同一条命令**即可，不需要重装。

唯一需要手工收尾的是「上一轮用错的路径」留下的残留。以实测事故为例：阶段 1 把「Nginx 主配置文件」填成了 `/usr/localcal/nginx`，脚本在那里建了目录并写入了配置。重跑时新配置会写到正确位置并由新的 systemd 单元接管，但旧目录不会被自动删除（脚本无法判断它是不是用户自己的东西）。确认没用了再删：

```bash
# 先看里面有什么，确认没有你自己的文件
sudo ls -la /usr/localcal 2>/dev/null
# 只删脚本写进去的那个目录（存在才删）
sudo rm -rf /usr/localcal
# 让 systemd 忘掉旧的坏单元，再重跑
sudo systemctl daemon-reload
```

重跑前可以用 `sudo bash ./webstack.sh --preflight` 复检环境；`--force` 只影响「无托管标记的配置文件」，不用于清理残留。

## 已知限制 / 上生产前必读

| 级别 | 项 |
|---|---|
| **High** | 2026-11-13 在 Debian 13 / bash 5.2 容器（`--network none`）跑通全量自检；2026-11-15 在 Rocky Linux 10.2 aarch64 systemd 容器（Docker，firewalld active）完整走通：Nginx 1.30.6 源码编译 + SHA256 校验、PHP 8.4.27、MariaDB 12.3.3、Valkey 8.0.11、站点 vhost / PHP-FPM pool、防火墙放行、数据库逻辑备份、容器重启后 Nginx / PHP-FPM / MariaDB / Valkey 全部自恢复且站点与数据库可用。当前全量：**73 个文件 `bash -n`、39 个离线测试脚本、2581 项断言全部通过**（Debian 13 / bash 5.2.37）；方案自更新的 merge / refresh / rollback 全链路另在一次性容器中实测通过。`db-upgrade` 已在一次性 Rocky Linux 10.2 aarch64 容器中实测 MariaDB 11.8.9 → 12.3.3：自动备份、停服、切 12.3 仓库、移除旧 RPM 包、安装新包、`mariadb-upgrade`、数据与状态迁移、服务重启后读写均正常。**仍未在真实目标机验证**：MySQL 8.4→9.7 的真实数据目录升级、Debian 系 MariaDB 跨大版本的原地包升级、大数据量/长停机窗口下的升级、SELinux Enforcing 主机、公网 ACME 签发、Debian 上 `mariadb_repo_setup` 的真实下载路径、Rocky 10 上的 MySQL 8.4、Node.js / JDK / Maven 的真实下载安装、Composer 真实 phar 下载与哈希（开发机网络超时，离线测试用可执行假 phar 覆盖同一安装 / 自检 / 归属路径）。fail2ban 已在开发机 WSL2 Debian 13 实测真实包安装、启用、`fail2ban-client status` 与卸载；Memcached 也在同一开发机实测安装 / 幂等 / 仅回环 TCP 监听 / 健康检查 / 卸载，Debian 包的 `memcache` 与 RHEL 系的 `memcached` 账号差异已按本机实际账号自动解析；仍未验证 Rocky / EPEL 上的 Memcached 包与真实 sshd / Nginx jail。**另外，PostgreSQL 已在开发机 WSL2 Debian 13 与 Rocky Linux 10 systemd 容器完成实测**：真实安装 17.12 / 16.15、集群初始化、`ALTER SYSTEM` 改端口、`pg_dumpall` 备份与删库 / 全新集群 / 17→18 跨大版本恢复、`pdo_pgsql`（临时安装 PHP 8.4 验证 FPM/CLI 与 PDO socket/TCP 后清理）；（5）多角色库的属主 / 只读授权 / TCP 登录在恢复后保持；（6）保持活跃连接时恢复，导入前自动终止非 `postgres` / 模板库会话并成功回到备份点；（7）100 万行 / 95 MB 表备份为 22 MB gzip，备份与恢复各约 3 秒，逐行 MD5 校验和一致；（8）备份 `SHA256SUMS` 全量校验、`restore --list` / `--dry-run` / 非法来源拒绝均通过；（9）Rocky 10 容器完成真实卸载：默认保留数据并可重装读回，`--purge-data` 删除前自动打包；Debian 卸载 dry-run 正确选中 `postgresql@17-main`。实测同时修复了实际端口探测、模板库 / bootstrap 角色恢复冲突、恢复预检端口与活跃连接阻塞 `DROP DATABASE`。PostgreSQL 剩余风险：SELinux Enforcing 主机（开发机 WSL 内核 SELinux 为 permissive，无法安全验证）。上生产前请按「快速开始」第 1～4 步自检，并在与生产同版本的预发布机演练一次完整安装 + 重启 + 备份恢复（数据库升级前额外做一次全库备份）。 |
| **Mid** | `upgrade` 默认只做同分支补丁；数据库跨 minor / 大版本（MySQL 8.4→9.7、MariaDB 12.3→13.x）用 `db-upgrade --db-version <目标>`，PHP / Maven 等其它组件跨分支仍需显式改配置后 `install`。`db-upgrade` 会强制做全库逻辑备份，备份失败即中止；升级中数据库停机，且数据字典升级不可逆（失败只能按备份恢复，不能二进制降级）。MariaDB 默认要求逐个大版本，跳版需 `--force`；仍建议在业务低峰执行并保留一份离线备份。
| **Mid** | Node.js / JDK / Maven 仅适配 Linux x64 / aarch64（Node arm64、JDK aarch64、Maven x64 占位）；无 musl / Alpine、armv7 / 32 位适配，不支持的架构会明确报错。运行时下载走 `config/runtimes.conf` 的候选，不参与 `--mirror` 的系统源改写。 |
| **Mid** | JDK 的 SHA256 校验默认开启（`JDK_VERIFY_CHECKSUM=yes`，每次安装多一次 Adoptium assets API 请求）；内网无法访问该 API 时可设为 `no`，此时只做大小/解压校验。内网镜像只提供安装包、不提供 SHASUMS/.sha512 时，需要把 `RUNTIME_VERIFY_STRICT` 设为 `no`，否则会按失败中止。 |
| **Mid** | MariaDB 12.3 的官方 `mariadb_repo_setup` 依赖 `dlm.mariadb.com`；国内网络解析不了它时，`--mirror cn` 会直接写国内镜像 APT 源并导入官方签名公钥，不再运行 repo_setup。deb 系按 `<ver>/<debian|ubuntu> <codename> main` 归类：Debian 用 `VERSION_CODENAME`，Ubuntu 及 Mint/Pop!_OS 等衍生版用 `UBUNTU_CODENAME`（缺失时回退 `VERSION_CODENAME`）。仍失败时可选发行版自带的 MariaDB 11.8 LTS。 |
| **Mid** | RHEL 系（含 Anolis / OpenEuler / TencentOS 等衍生版）不再执行 `mariadb_repo_setup`：该脚本只按发行版 ID 识别 RHEL/Rocky/CentOS，衍生版会报 `Could not identify OS type`。脚本先把发行版映射成 EL 主版本（Anolis 8.x / openEuler 20.03、22.03 / TencentOS 3.x → EL8；Anolis 23 / openEuler 24.03+ / TencentOS 4.x → EL9，并保留 EL8 兜底；映射不出的版本不猜，如 Fedora 40 不会拼成 `rhel/40`），再按版本探测 repodata 后直接写 `/etc/yum.repos.d/webstack-mariadb.repo`（镜像 `<mirror>/mariadb/yum/<ver>/rhel/<el>/<arch>`，官方兜底 `dlm.mariadb.com/.../yum/rhel/<el>/<arch>`），并把签名公钥导入 `/etc/pki/rpm-gpg`；安装包名优先 `MariaDB-server`。重跑时也会修正已有的 dlm/yum.mariadb.org 源。dnf 增加了 120s 连接超时与 3 次重试，网络慢会失败重试而不是无限挂起。 |
| **Mid** | sury / ondrej / remi / repo.mysql.com 的 URL 与包名随发行版变化；脚本逐包探测，缺包告警跳过。MySQL 9.7 仓库在部分发行版尚未提供，建议用 8.4。RHEL 系写 MySQL yum 源时会自动校验本地公钥：用临时 rpmdb 确认未过期且 UID 是 `MySQL Release Engineering`，有效就复用；失效时从镜像 / 官方目录索引里按年份挑最新的有效公钥（目录索引不可读时按年份探测），存成不带年份的 `/etc/pki/rpm-gpg/RPM-GPG-KEY-mysql-current` 并由仓库 `file://` 引用。导入前会清掉 rpmdb 里的旧 MySQL 公钥条目：rpm 同 NEVRA 只留一份，续期自签名否则不会生效，dnf 会按过期密钥验签并整批报「公钥不可信任」。 |
| **Mid** | acme.sh 固定为 tag `v3.1.6`（不再跟随 master）；`--mirror cn` 优先从本仓库 Gitee 的 `vendor/` 副本下载，官方 GitHub 同 tag 兜底，下载内容按固定 SHA256 校验。升级需运行 `tools/sync-acme.sh` 并推送 Gitee；首次签发前确认 DNS 已指向本机、80 端口未被占用。 |
| **Low** | Redis `auto` 走发行版仓库；RHEL 10 起发行版已用 Valkey 替代 Redis（协议兼容），脚本自动选择可用的 `redis` / `redis-server` / `valkey` 包。`8`/`7` 为源码编译（独立服务 `redis-webstack`，需独占 6379、首次编译需 gcc/make，旧目录不自动清理）。两种模式都不改写发行版 `/etc/redis/redis.conf` 或 `/etc/valkey/valkey.conf`；源码版数据目录 `/var/lib/redis-webstack` 与发行版 `/var/lib/redis`、`/var/lib/valkey` 相互独立，不做自动迁移。 |
| **Low** | Memcached 无认证，托管 drop-in 强制只监听回环地址并关闭 UDP；`MEMCACHED_BIND_ADDRESS` 只接受 `127.*` 或 `::1`。发行版配置 `/etc/memcached.conf` / `/etc/sysconfig/memcached` 不改写，drop-in 以 `ExecStart=` 清空后重建启动命令；本机已有实例只沿用、不接管。 |
| **Low** | PostgreSQL 只通过 `ALTER SYSTEM` 追加 `listen_addresses` / `port`，卸载默认保留 `postgresql.auto.conf`；需要远程访问时请自行改 `pg_hba.conf` 并放行防火墙，脚本不会替你开放 5432。跨大版本不做原地 `pg_upgrade`，只能 `pg_dumpall` + restore 迁移。Debian 的 `postgresql.service` 是 meta unit，重启按 `pg_ctlcluster` 逐集群执行且只重启 online 集群；RHEL 系首次安装依赖 `postgresql-setup --initdb`。 |
| **Low** | 运行时升级只替换目标版本目录与 `current` 软链，旧版本目录不自动清理（需要时手工删）；`/etc/profile.d` 环境脚本只对加载它的登录 shell 生效，zsh 等未加载 `/etc/profile.d` 的环境需 `source /etc/profile.d/webstack-<id>.sh` 才能获得 `JAVA_HOME` / `MAVEN_HOME` 等变量（`java` / `javac` / `mvn` 等命令由 `/usr/local/bin` 软链兜底）。 |
| **Low** | `--force` 会覆盖无托管标记的用户配置（仍先备份）；`http2 on;` 要求 Nginx ≥ 1.25.1，清单内版本均满足。 |
| **Low** | Ubuntu 的 launchpad PPA 无可靠国内镜像，启用 `cn` 时改用 sury；Gitee 单文件兜底不含 `dnsapi` 插件，DNS-01 泛域名签发需完整 tarball。 |
| **Low** | `config check` 的「只允许变量赋值」按行首模式判定；枚举 / 路径校验以 source 后的有效值为准。`config show` 只展示内置的 43 个已知键，其它变量用 `config get KEY` 取。 |

## 许可证

[MIT](LICENSE) © 2026 nevell。可自由使用、修改、商用与再分发，只需保留版权与许可声明。

`vendor/` 下是上游 acme.sh 的原样副本（GPL-3.0-only），单独保留其 `LICENSE.acme.sh` 与版权声明；它以独立进程被调用，属于 GPL 聚合，不影响本项目自身的 MIT 授权。

> 本仓库建议设为**私有**。即便如此，也请勿提交真实的 webhook 地址、API 令牌、数据库密码或生产环境配置——`.gitignore` 已排除 `*.local.conf` 与常见凭据文件名，但不等于可以替代人工检查。
