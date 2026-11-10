# webstack

类 oneinstack 的 Web 运行环境部署脚本。把 **Nginx + PHP-FPM + MySQL/MariaDB + 站点/虚拟主机 + HTTPS 证书与自动续期**，做成一套可单装、可组合、可重复执行的 Bash 工具。

> 定位：面向全新或半全新的 Linux 服务器，用「配置文件 + 模板」描述目标状态。它不是配置管理平台，**不接管你已有的手工配置**。

---

## 特性

- **自由组合**：`nginx` / `php` / `mariadb` / `mysql` 单独装或任意组合，也可 `--all` 一键装
- **版本可选**：Nginx 精确到补丁号（源码编译），PHP 与数据库按分支选（官方/第三方仓库）
- **缓存与扩展**：opcache / apcu / redis / memcached，以及 11 项常用 PHP 扩展
- **站点**：独立 PHP-FPM pool、fastcgi 片段、纯静态站点、HTTP→HTTPS 跳转、独立日志
- **HTTPS**：acme.sh 签发（webroot / standalone / DNS-01 泛域名）、部署、每日自动续期、续期失败告警（企微/钉钉/飞书/Slack webhook 或邮件）
- **分步交互向导**：不带参数运行进入 7 步向导（网络环境 → Nginx → PHP → 数据库 → 站点 → HTTPS → 清单确认），逐项选择、统一生成清单、确认后才安装；**确认前零变更**
- **数据库互斥灰显**：向导第 4 步选定 MariaDB 或 MySQL 后，另一种立即变灰且无法再选（输入 `c` 解锁重选），命令行同时给两种会直接报错
- **网络环境前置**：向导第 1 步直接选「国内 / 国际」，决定全部下载与仓库来源；默认关闭镜像，逐 URL 探活择优，失败自动回落官方上游
- **选项关系校验**：互斥（MariaDB / MySQL）、依赖（站点与 HTTPS 需要 Nginx、泛域名需要 DNS-01）在动系统之前就拦下，向导自动补齐依赖组件并在清单里标注
- **不覆盖用户配置**：托管标记 + 时间戳备份 + `nginx -t` / `php-fpm -t` 校验通过才 reload + 按阶段回滚
- **可观测**：全量日志、`status` 只读视图、`--dry-run` 预演、`--debug`

## 版本基线

版本于 **2026-11-10** 联网核对，集中定义在 [`config/versions.conf`](config/versions.conf)，可直接改或用 `--config` 指定副本。

| 组件 | 默认 | 可选 | 说明 |
|---|---|---|---|
| Nginx | **1.30.6** | 1.30.6 / 1.28.3 / 1.31.8 | stable 分支；1.31.8 为 mainline |
| PHP | **8.4** | 8.4 / 8.5 / 8.3 / 8.2 | 8.5、8.4 Active；8.2 于 2026-12-31 EOL，8.1 已 EOL |
| MariaDB | **11.8** | 11.8 / 12.3 / 11.4 / 10.11 | 10.6 已于 2026-07 EOL |
| MySQL | **8.4** | 8.4 / 9.7 | 8.0 已停止标准支持；9.7 仓库尚不普及 |
| PHP 缓存 | opcache,apcu,redis | + memcached | 仓库缺包时只告警跳过，不中断安装 |

**推荐组合：Nginx 1.30.6 + PHP 8.4 + MariaDB 11.8。** 8.4 的 PECL 扩展覆盖比 8.5 全，11.8 是各发行版/面板适配最广的 LTS。

## 环境要求

- Debian 11/12/13、Ubuntu 22.04/24.04；RHEL 8/9 及兼容发行版、Fedora
- systemd（无 systemd 时自动续期改用 cron 兜底）
- root 权限（`sudo bash webstack.sh ...`）：脚本在**任何初始化输出之前**检查权限，普通用户运行安装/修改类动作会立即中止，只输出一行可直接复制的 `sudo bash ...` 命令，不创建日志/备份目录、不改动系统；`status` / `check` / `mirror --mirror-check` / `--list-versions` 等只读动作无需 root
- **必须用 `bash` 执行，不要用 `sh`**：`sh webstack.sh` 会绕过 shebang，交给 `/bin/sh`（多数发行版是 dash），而脚本使用了 `[[ ]]`、数组、进程替换 `< <(...)` 等 bash 特性，会报 `syntax error near unexpected token '<'`。脚本已内置解释器守卫 —— 被 `sh` 调用时会自动用 `bash` 重新执行同一脚本与参数；若切换失败会打印明确原因。
- bash 4.2+（关联数组 + `declare -g`）、curl、tar、openssl、gpg；能访问软件源与上游下载站（国内机器在交互第 1 步选「国内」，命令行用 `--mirror cn`）

---

## 快速开始

```bash
# 0) 上传整个目录到服务器（保持 *.sh 为 LF 行尾）
scp -r webstack/ root@server:/opt/

# 1) 语法自检 —— 上生产前务必在目标机跑一次
cd /opt/webstack
bash -n webstack.sh && for f in lib/*.sh tools/*.sh; do bash -n "$f"; done

# 2) 只读前提检查（权限 / OS / 依赖 / 端口）
sudo bash webstack.sh check

# 3) 预演，不落盘
sudo bash webstack.sh --dry-run install --all

# 4) 实装：一键全套 + 建站 + HTTPS（国内机器加 --mirror cn）
sudo bash webstack.sh --mirror cn install --all \
    --domain example.com --email you@example.com --https
```

若上传后出现 `bash: ^M: bad interpreter` 之类报错，说明行尾被改成了 CRLF，执行：

```bash
sed -i 's/\r$//' webstack.sh lib/*.sh tools/*.sh
```

仓库内的 `.gitattributes` 已强制 `*.sh` 使用 LF，正常 `git clone` 不会遇到此问题。

## 常用命令

完整说明见 `sudo bash webstack.sh --help` 或 `--list-versions`。

```bash
# 7 步交互向导（第一次使用推荐，需 sudo）
# 1 网络环境 → 2 Nginx → 3 PHP → 4 数据库（二选一，选一个另一个灰显）
# → 5 站点 → 6 HTTPS → 7 统一清单；确认后才开始安装，确认前零变更
sudo bash webstack.sh

# 只装 Nginx，指定版本
sudo bash webstack.sh install --with nginx --nginx-version 1.30.6

# 已有 Nginx，只补 PHP 8.5 + 缓存与扩展
sudo bash webstack.sh install --with php --php-version 8.5 \
    --php-cache opcache,redis --php-ext gd,zip,intl,imagick

# 只建站（不装软件），或建纯静态站
sudo bash webstack.sh vhost --domain example.com
sudo bash webstack.sh vhost --domain static.example.com --no-php

# 单独给已有站点开 HTTPS + 自动续期
sudo bash webstack.sh https --domain example.com --email admin@example.com

# 泛域名证书（DNS-01，需事先 export 对应 DNS API 凭据）
sudo bash webstack.sh https --domain example.com --issue-mode dns \
    --dns-plugin dns_ali --wildcard --email admin@example.com

# 手动续期 / 查看状态 / 只备份配置
sudo bash webstack.sh renew --domain example.com
sudo bash webstack.sh status
sudo bash webstack.sh backup
```

## 交互式向导（不带参数运行）

`sudo bash webstack.sh` 进入 7 步向导，每步只做一件事，全部选完**统一生成清单并确认**，确认之前不安装任何组件、不修改任何系统配置：

| 步骤 | 内容 | 说明 |
|---|---|---|
| 1 | 网络环境 | 国内（镜像加速）/ 国际（直连官方）；等价 `--mirror cn` / `--no-mirror` |
| 2 | Nginx | 安装或不安装、版本 |
| 3 | PHP-FPM | 安装或不安装、版本、缓存组件、常用扩展 |
| 4 | 数据库 | MariaDB / MySQL / 不安装；**选定一种后另一种立即变灰且不可再选**，输入 `c` 解锁重选 |
| 5 | 站点 | PHP 站点 / 纯静态站点 / 不创建；域名、根目录 |
| 6 | HTTPS | 不启用 / 启用；邮箱、验证方式、DNS 插件、www、HSTS |
| 7 | 安装清单 | 汇总全部选择，确认后才开始安装；输入 `N` 取消，全过程零变更 |

灰显在交互终端用 ANSI 灰色显示，非终端环境降级为 `[灰显·不可选]` 纯文本标记；它不只是显示效果 —— 输入被锁定的序号会被明确拒绝并提示先输入 `c` 解锁。第 7 步清单里也会把未选的那种数据库画成灰色。

依赖会自动补齐并在清单里用 `→ 自动补齐` 标注：站点 / HTTPS 需要 Nginx、PHP 站点需要 PHP-FPM、启用 HTTPS 隐含创建站点。非交互 `-y` 按各步默认值走完（默认组合 `nginx,php,mariadb`，不建站、不开证书）。

## 选项之间的逻辑关系

向导与命令行共用同一套校验：冲突在**安装任何组件之前**报错，依赖在向导里自动补齐并在清单里标注。

| 关系 | 选项 | 行为 |
|---|---|---|
| 互斥 | 第 4 步 `MariaDB` / `MySQL` | 共用 3306 端口与数据目录，只能二选一：选定一种后另一种**变灰且输入被拒绝**（`c` 解锁重选）；命令行 `--with mysql,mariadb` 直接报错 |
| 互斥 | `--no-php` / `--php-pool yes` | 纯静态站点不能同时创建独立 PHP-FPM pool；向导用「PHP 站点 / 纯静态站点」单选天然避开 |
| 隐含 | 第 6 步 HTTPS → 第 5 步建站 | 启用 HTTPS 自动带上建站，并要求填域名（输入 `q` 可跳过，只装组件） |
| 依赖 | 站点 / HTTPS → Nginx | 向导自动补齐 Nginx 并在清单标注；命令行请自行在 `--with` 里加 `nginx` |
| 依赖 | `--db TYPE` ↔ `--with` 数据库 | 必须一致；未写 `--db` 时按组件自动推断，避免 `--with mysql` 误用 MariaDB 版本清单 |
| 依赖 | `--wildcard` → `--issue-mode dns` + `--dns-plugin` | 泛域名证书只能走 DNS-01，且需事先 `export` 对应 API 凭据 |
| 依赖 | `--dns-plugin` → `--issue-mode dns` | 给了插件却不是 dns 模式会直接报错 |
| 覆盖 | `--all` 与 `--with` | `--all` 覆盖 `--with` 的组件清单（给出告警） |
| 冗余 | `--php-cache` / `--php-ext` / `--php-pool` 但没装 PHP | 只告警不阻断；向导里选 PHP 站点会自动补齐 PHP-FPM，命令行未装 PHP 的站点按纯静态创建 |
| 冗余 | `--hsts` / `--no-www` / `--email` 等但没启用 HTTPS | 只告警，本次不生效 |

向导的「网络环境」是第 1 步，与后面各步的组件选择完全解耦：选「国内」= 启用镜像加速，选「国际」= 直连官方上游。命令行等价参数是 `--mirror cn` / `--no-mirror`；向导选择会在安装时持久化，下次默认沿用上次选择。

## 国内镜像（交互第 1 步选择，命令行默认关闭）

不带参数进入交互向导时，**第 1 步**就会问「1 国内 / 2 国际」，与后面的组件选择完全分开。命令行模式不额外提问，用下面的开关控制：

```bash
sudo bash webstack.sh --mirror cn install --all        # 本次及以后都启用（档位持久化）
sudo bash webstack.sh --mirror auto install --with nginx,php   # 上游慢/不可达时才启用
sudo bash webstack.sh --mirror cn --mirror-os-repos no install --with nginx,php
sudo bash webstack.sh mirror --mirror-check            # 只读探测候选可达性
sudo bash webstack.sh mirror --mirror-restore          # 恢复被替换过的系统源
sudo bash webstack.sh --no-mirror install --all        # 关闭
```

配置文件见 [`config/mirrors.conf`](config/mirrors.conf)。加速覆盖 Nginx 源码包、sury / remi / MariaDB / MySQL 仓库、acme.sh 以及系统 apt 源。三条硬约定：

1. 镜像只是**加速候选**，探活、下载失败（含 `tar` 完整性校验失败）自动回落官方上游；
2. 系统源只做**白名单域名替换**，改前留 `*.webstack-orig`，改完立即刷新索引，失败按阶段自动还原；私有源与已换过的国内源一律跳过；
3. 只有 `install` / 交互向导允许改系统源，`check` / `status` / `vhost` / `https` / `renew` 全部只读。

## 目录结构

```
webstack.sh                 主入口：参数解析、7 步交互向导、动作分发、安装清单
config/
  versions.conf             版本基线、路径、组件默认组合
  mirrors.conf              国内镜像档位 / 供应商 / URL 候选
  notify.conf               续期失败告警（webhook / 邮件）
lib/
  common.sh                 权限/OS/依赖检查、日志、备份、模板渲染、幂等状态、按阶段回滚
  mirror.sh                 镜像探活、候选回落、下载、系统源替换与恢复
  nginx.sh php.sh db.sh     三个组件的安装与调优
  vhost.sh                  虚拟主机 + 独立 PHP-FPM pool
  https.sh                  证书签发/部署/SSL vhost/续期定时任务
  notify.sh                 告警推送（12 小时节流）
tools/
  renew-all.sh              每日续期任务（flock 防并发 + 双层失败判定）
templates/                  13 个配置模板：nginx 主配置、systemd unit、HTTP/HTTPS vhost、
                            SSL 参数、ACME 片段、FPM pool、PHP ini、DB 调优、续期 service
```

## 安全约定（重复执行时）

- 已安装且版本匹配的组件**跳过**；已存在的数据库绝不重置 root 密码、绝不改写原有 `my.cnf`
- 脚本生成的配置首行带 `# Managed by webstack.sh — DO NOT EDIT`；**无此标记的文件一律视为用户资产，绝不覆盖**，只在旁边留一份 `.webstack.dist` 供对比
- 只有显式 `--force` 才覆盖用户配置，且覆盖前仍做时间戳备份
- `nginx -t` / `php-fpm -t` 失败时 `rollback_since` 只回滚**本阶段**写入，不误伤前面已装好的组件
- 日志全部走 stderr，stdout 只留给函数返回值，避免命令替换被日志文本污染
- 所有配置写入前备份到 `${BACKUP_ROOT}/<时间戳>/`，并生成变更清单

## HTTPS 与续期

使用 acme.sh（下载到本地后执行，不使用 `curl | sh`，安装时 `--nocron` 禁用其自带定时任务）。续期统一由 `tools/renew-all.sh` 承担：**systemd timer 优先、cron 兜底**。

失败判定为两层：`acme.sh --renew` 退出码 **和** 续期后证书剩余天数是否仍低于 30 天——能抓到「返回 0 但证书没换上」的假成功。告警支持企微/钉钉/飞书/Slack webhook 与邮件，带 12 小时节流防刷屏。

## 自定义配置

复制配置文件再改，不要直接改仓库内的默认值（避免升级时被覆盖）：

```bash
cp config/versions.conf config/versions.local.conf
cp config/mirrors.conf  config/mirrors.local.conf
cp config/notify.conf   config/notify.local.conf
sudo bash webstack.sh --config /path/to/versions.local.conf install --all
```

`--config` 指定副本时，会优先读取**该副本所在目录**的 `mirrors.conf` / `notify.conf`。配置文件只允许变量赋值与注释，不要写命令。

> ⚠️ `notify.conf` 里的 webhook 地址属于凭据，**不要提交到公开仓库**；`.gitignore` 已排除 `*.local.conf`。

## 已知限制 / 上生产前必读

| 级别 | 项 |
|---|---|
| **High** | 已在真实 Linux 主机验证过 `bash` 启动、配置加载与交互流程（2026-11-10）；2026-11-10 又在开发机用 bash 5.3 跑通**全量 `bash -n`**（主入口 + 全部 10 个 lib/tools 脚本），并用离线驱动模拟了 5 组向导交互（含数据库互斥灰显、拒绝输入、`c` 解锁改选、自动补齐、域名 `q` 跳过、`-y` 非交互），流程与清单均符合预期。**但完整安装流程（编译 Nginx / 装包 / 签发证书）仍未在目标机跑完**，请务必按「快速开始」第 1～3 步依次自检，再上预发布机。 |
| **Mid** | sury / ondrej / remi / repo.mysql.com 的 URL 与包名随发行版变化；脚本逐包探测，缺包告警跳过。MySQL 9.7 仓库在部分发行版尚未提供，建议用 8.4。 |
| **Mid** | acme.sh tarball 默认拉 GitHub，国内不通时开 `--mirror cn`（Gitee 镜像）或设置 `ACME_TARBALL_URL`；首次签发前确认 DNS 已指向本机、80 端口未被占用。 |
| **Low** | `--force` 会覆盖无托管标记的用户配置（仍先备份）；`http2 on;` 要求 Nginx ≥ 1.25.1，清单内版本均满足。 |
| **Low** | Ubuntu 的 launchpad PPA 无可靠国内镜像，启用 `cn` 时改用 sury；Gitee 单文件兜底不含 `dnsapi` 插件，DNS-01 泛域名签发需完整 tarball。 |

## 许可证

[MIT](LICENSE) © 2026 nevell。可自由使用、修改、商用与再分发，只需保留版权与许可声明。

> 本仓库建议设为**私有**。即便如此，也请勿提交真实的 webhook 地址、API 令牌、数据库密码或生产环境配置——`.gitignore` 已排除 `*.local.conf` 与常见凭据文件名，但不等于可以替代人工检查。
