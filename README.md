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
- **分阶段启动**：阶段 0 自动体检（发行版 / 架构 / 用户与权限 / 磁盘 / 端口 / 已有软件 …）→ 阶段 1 安装路径与全局配置 → 阶段 2 可选组件清单 → 阶段 3 清单复核确认；**校验不过就终止，不进入配置或组件选择**，完整说明见 [`docs/startup-flow.md`](docs/startup-flow.md)
- **交互向导**：组件清单统一展示，按序号选择 / 修改 / 移除，选完统一生成清单、确认后才安装；**确认前零变更**，任意阶段输入 `q` 或按 `Ctrl-C` 均可取消
- **数据库互斥灰显**：清单里选定 MariaDB 或 MySQL 后，另一种立即变灰且输入被拒绝（输入 `7` 解锁），命令行同时给两种会直接报错
- **只读体检动作**：`bash webstack.sh preflight` 无需 root，打印阶段 0 报告且不产生任何变更
- **网络环境前置**：阶段 1 最后一项选「国内 / 国际」，决定全部下载与仓库来源；默认关闭镜像，逐 URL 探活择优，失败自动回落官方上游
- **选项关系校验**：互斥（MariaDB / MySQL）、依赖（站点与 HTTPS 需要 Nginx、泛域名需要 DNS-01）在动系统之前就拦下，向导自动补齐依赖组件并在清单里标注
- **数据库 root 密码**：安装时就要设好 —— 向导里紧跟「选数据库类型/版本」问一次（自动生成 / 手动指定 / 沿用配置），输入隐藏但**每位显示一个 `*`**（退格同步回删，Ctrl-U 清空）；自动生成的是 24 位、大小写+数字+特殊字符齐备（满足 MySQL 8.4 默认的 `validate_password`）；改密前先读实例实际策略，不达标就换合规密码或沿用已生效的旧密码，改完**用新密码真登录一次**才认；密码只在终端显示一次，落 `/root/.webstack_db_credentials`（600），不进日志
- **不覆盖用户配置**：托管标记 + 时间戳备份 + `nginx -t` / `php-fpm -t` 校验通过才 reload + 按阶段回滚
- **可卸载**：`uninstall` 按组件 / 站点 / 证书分项卸载，只删带托管标记的内容，站点目录与数据库数据默认保留；系统目录有路径护栏，删前打包，支持 `--dry-run` 预演
- **依赖分级治理**：必需 / 仅编译 Nginx 需要 / 可选三档，装不上时可选项只告警不中止；包名按发行版多候选回落（`pkgconfig → pkgconf-pkg-config`、`pcre2-devel → pcre-devel`），先整批再逐个降级；失败时把 **dnf/apt 的真实报错**回显到终端并给出下一步，而不是只丢一句「退出码 1」
- **进度可见**：安装/卸载按「阶段数 + 进度条 + 百分比」推进，`dnf install` / 源码编译这类长命令每 5 秒原地刷新「运行中 1m20s（命令）」心跳，结束打印总用时；重定向到文件时自动退化为普通行，`--no-progress` 可关闭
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
- root 权限（`sudo bash webstack.sh ...`）：阶段 0 先自动采集发行版、架构、用户身份与权限等信息；普通用户运行安装/修改类动作会立即中止，只输出可直接复制的 `sudo bash ...` 命令，不创建日志/备份目录、不改动系统；`status` / `check` / `preflight` / `mirror --mirror-check` / `--list-versions` 等只读动作无需 root
- **必须用 `bash` 执行，不要用 `sh`**：`sh webstack.sh` 会绕过 shebang，交给 `/bin/sh`（多数发行版是 dash），而脚本使用了 `[[ ]]`、数组、进程替换 `< <(...)` 等 bash 特性，会报 `syntax error near unexpected token '<'`。脚本已内置解释器守卫 —— 被 `sh` 调用时会自动用 `bash` 重新执行同一脚本与参数；若切换失败会打印明确原因。
- bash 4.2+（关联数组 + `declare -g`）、curl、tar、openssl、gpg；能访问软件源与上游下载站（国内机器在阶段 1 选「国内」，命令行用 `--mirror cn`）

---

## 快速开始

```bash
# 0) 上传整个目录到服务器（保持 *.sh 为 LF 行尾）
scp -r webstack/ root@server:/opt/

# 1) 语法自检 + 离线回归 —— 上生产前务必在目标机跑一次
cd /opt/webstack
bash -n webstack.sh && for f in lib/*.sh tools/*.sh; do bash -n "$f"; done
bash tests/test-deps-offline.sh        # 16 项断言，不需要 root、不联网
bash tests/test-db-repo-offline.sh     # 23 项断言，MySQL 仓库选择 / 自愈 / 模板渲染

# 2) 只读环境体检（无需 root；打印阶段 0 报告，零变更）
bash webstack.sh preflight

# 3) 只读前提检查（权限 / OS / 依赖 / 端口）
sudo bash webstack.sh check

# 4) 预演，不落盘
sudo bash webstack.sh --dry-run install --all

# 5) 实装：一键全套 + 建站 + HTTPS（国内机器加 --mirror cn）
sudo bash webstack.sh --mirror cn install --all \
    --domain example.com --email you@example.com --https
```

若上传后出现 `bash: ^M: bad interpreter` 之类报错，说明行尾被改成了 CRLF，执行：

```bash
sed -i 's/\r$//' webstack.sh lib/*.sh tools/*.sh tests/*.sh
```

仓库内的 `.gitattributes` 已强制 `*.sh` 使用 LF，正常 `git clone` 不会遇到此问题。

## 常用命令

完整说明见 `sudo bash webstack.sh --help` 或 `--list-versions`。

```bash
# 分阶段交互向导（第一次使用推荐，需 sudo）
# 阶段 0 环境体检（自动）→ 阶段 1 路径/配置 → 阶段 2 组件清单（数据库二选一灰显）
# → 阶段 3 统一清单确认；确认后才开始安装，确认前零变更，q / Ctrl-C 随时取消
sudo bash webstack.sh

# 只读环境体检（无需 root，零变更）
bash webstack.sh preflight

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

# 卸载（先预演，再动手）
sudo bash webstack.sh uninstall --with all --dry-run
sudo bash webstack.sh uninstall --with site --domain old.example.com
```

## 卸载

`sudo bash webstack.sh uninstall` 不带参数时进入卸载向导（清点 → 选范围 → 复核），也可以用 `--with` 直接指定。**默认只删脚本托管的东西，数据一律不动**：

| 范围 | 会做什么 | 默认保留 |
|---|---|---|
| `nginx` | 停并禁用服务、删托管主配置 / systemd 单元 / 轮转规则 / acme 片段、删源码编译目录（先打包） | 无托管标记的配置、发行版的 nginx 包、`/var/log/nginx` |
| `php` | 停 FPM、删托管 ini 与站点 pool、按安装记录卸载软件包 | 发行版自带 `www.conf`、未记录来源的扩展包 |
| `db`（含 `mysql`/`mariadb`） | 停服务、删脚本写的仓库文件、卸载服务端包 | **数据目录**（要 `--purge-data`）、`/root/.webstack_db_credentials` |
| `site` / `--domain` | 删 vhost 与站点独立 pool；连带该站点的证书 | **站点根目录**（要 `--purge-sites`） |
| `https` | 删证书目录、从 acme.sh 续期表摘除域名；证书全清后移除续期定时器 | acme.sh 本体（要 `--purge-acme`） |
| `webstack` | 脚本自身的状态记录 | 日志与备份（要 `--purge-backup`） |

安全约束（都有离线测试锁定）：

- 只删首行含 `Managed by webstack.sh` 的配置；没有标记的文件当成你的资产，清单里点名「将保留」；
- 路径护栏：`/`、`/usr/local`、`/etc/nginx`、`/var/lib` 等目录、含 `..`、相对路径、含空白的路径一律拒绝递归删除；站点根目录等于 `WEB_ROOT_BASE` 或 ACME 目录时拒绝删除；
- 删配置与编译目录前先打包到 `$BACKUP_ROOT/uninstall-*.tar.gz`，清单里显示体积；
- 含数据删除时即使加了 `-y` 也要再输入 `yes`（要跳过需同时给 `--force`）；
- 卸载会清掉对应状态文件，之后重新 `install` 不会误判「已安装」而跳过。

```bash
sudo bash webstack.sh uninstall --with all --dry-run      # 零风险预演，只看清单
sudo bash webstack.sh uninstall --with nginx,php,db       # 拆组件，留数据和站点目录
sudo bash webstack.sh uninstall --with all                # 全拆（数据仍保留）
sudo bash webstack.sh uninstall --with all --purge-sites --purge-data   # 连数据清空
```

## 交互式向导（不带参数运行）

`sudo bash webstack.sh` 按固定顺序执行四个阶段；**阶段 0 不过就不进入后面的配置或组件选择**，阶段 3 确认之前不安装组件、不修改配置、甚至不创建运行时目录：

| 阶段 | 内容 | 确认 / 取消方式 |
|---|---|---|
| 0 | 环境体检：自动采集并核对发行版、架构、当前用户身份与权限、内核、包管理器、init、目录写权限、磁盘、内存、80/443 端口、已有软件、系统时钟、必需命令 | 无需逐项确认；无提醒时「回车继续 / `q` 取消」，有提醒时 `[y/N]` 显式确认；硬性不满足自动终止（退出码 3） |
| 1 | 安装路径与全局配置：21 项路径 / 运行身份 / 关键参数，最后选「国内 / 国际」 | `1` 全部采用默认 / `2` 逐项确认；逐项模式回车=默认、输入新值=修改、`-`=置空、`b`=返回、`a`=采用剩余默认、`q`=取消 |
| 2 | 可选组件清单：Nginx、PHP-FPM、MariaDB/MySQL、站点、HTTPS 一次性展示，按序号进入子对话框选择或修改；选完数据库的**类型 + 版本后紧接着问 root 密码策略**（自动生成 / 手动指定 / 沿用 `versions.conf`） | `1`–`6` 配置、`7` 解锁数据库、`u` 撤销、`c` 清空、`d` 完成、`q` 取消 |
| 3 | 安装清单复核：统一汇总并确认 | `y` 确认 / `e` 返回阶段 2 修改 / `n`·`q` 零变更取消 |

灰显在交互终端用 ANSI 灰色显示，非终端环境降级为 `[灰显·不可选]` 纯文本标记；它不只是显示效果 —— 输入被锁定的序号会被明确拒绝并提示先输入 `7` 清除数据库选择。阶段 3 清单里也会把未选的那种数据库画成灰色。

依赖会在按 `d` 完成时统一重算并自动补齐，清单里用 `→ 自动补齐` 标注：站点 / HTTPS 需要 Nginx、PHP 站点需要 PHP-FPM、启用 HTTPS 隐含创建站点。非交互 `-y` 采用默认组合 `nginx,php,mariadb`，不建站、不开证书、镜像档位默认 `off`。

> 各阶段的**检测项、默认值、确认方式、异常处理与精确提示文案**见 [`docs/startup-flow.md`](docs/startup-flow.md)。

## 选项之间的逻辑关系

向导与命令行共用同一套校验：冲突在**安装任何组件之前**报错，依赖在向导里自动补齐并在清单里标注。

| 关系 | 选项 | 行为 |
|---|---|---|
| 互斥 | 阶段 2 清单 `MariaDB` / `MySQL` | 共用 3306 端口与数据目录，只能二选一：选定一种后另一种**变灰且输入被拒绝**（`7` 清除数据库选择后解锁）；命令行 `--with mysql,mariadb` 直接报错 |
| 互斥 | `--no-php` / `--php-pool yes` | 纯静态站点不能同时创建独立 PHP-FPM pool；向导用「PHP 站点 / 纯静态站点」单选天然避开 |
| 隐含 | 阶段 2 HTTPS → 建站 | 启用 HTTPS 自动带上建站，并要求填域名（输入 `s` 可跳过站点与 HTTPS，只装组件） |
| 依赖 | 站点 / HTTPS → Nginx | 向导自动补齐 Nginx 并在清单标注；命令行请自行在 `--with` 里加 `nginx` |
| 依赖 | `--db TYPE` ↔ `--with` 数据库 | 必须一致；未写 `--db` 时按组件自动推断，避免 `--with mysql` 误用 MariaDB 版本清单 |
| 校验 | `--db-root-password` / `DB_ROOT_PASSWORD` | 动系统之前校验：空值、少于 8 位、含换行/制表符直接报错；清单里只显示「手动指定（N 位）」，不回显明文 |
| 依赖 | `--wildcard` → `--issue-mode dns` + `--dns-plugin` | 泛域名证书只能走 DNS-01，且需事先 `export` 对应 API 凭据 |
| 依赖 | `--dns-plugin` → `--issue-mode dns` | 给了插件却不是 dns 模式会直接报错 |
| 覆盖 | `--all` 与 `--with` | `--all` 覆盖 `--with` 的组件清单（给出告警） |
| 冗余 | `--php-cache` / `--php-ext` / `--php-pool` 但没装 PHP | 只告警不阻断；向导里选 PHP 站点会自动补齐 PHP-FPM，命令行未装 PHP 的站点按纯静态创建 |
| 冗余 | `--hsts` / `--no-www` / `--email` 等但没启用 HTTPS | 只告警，本次不生效 |

向导的「网络环境」属于阶段 1 的最后一项，与阶段 2 的组件清单完全解耦：选「国内」= 启用镜像加速，选「国际」= 直连官方上游。命令行等价参数是 `--mirror cn` / `--no-mirror`；向导选择会在安装时持久化，下次默认沿用上次选择。

## 国内镜像（阶段 1 最后一项选择，命令行默认关闭）

不带参数进入交互向导时，阶段 0 体检通过后，**阶段 1 的最后一项**会问「1 国内 / 2 国际」，与组件清单完全分开。命令行模式不额外提问，用下面的开关控制：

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

MySQL 的 yum 镜像还多一层**版本化探针**：镜像站普遍镜像了 `/mysql/yum` 目录，却不一定含新版本子目录（实测清华 `/mysql/yum/` 返回 200，但 `mysql-8.4-community/el/8/x86_64/repodata/repomd.xml` 是 404）。
只探目录首页就会挑中「有目录、没包」的镜像，随后 dnf 报「仓库中找不到服务端包」。现在探针带 `%VER% / %OS_MAJOR% / %ARCH%` 直接探该版本的 `repomd.xml`，探不到就回落官方源。

## 目录结构

```
webstack.sh                 主入口：参数解析、阶段 0 调度、动作分发、阶段 3 清单复核
config/
  versions.conf             版本基线、路径、组件默认组合
  mirrors.conf              国内镜像档位 / 供应商 / URL 候选
  notify.conf               续期失败告警（webhook / 邮件）
docs/
  startup-flow.md           启动阶段分阶段说明（检测项 / 默认值 / 确认方式 / 异常 / 文案）
lib/
  common.sh                 日志、取消出口、备份、模板渲染、幂等状态、按阶段回滚、依赖准备
  preflight.sh              阶段 0：基础信息采集 + 体检报告 + 前置条件判定
  wizard.sh                 阶段 1 配置确认、阶段 2 组件清单、取消/撤销/互斥交互
  mirror.sh                 镜像探活、候选回落、下载、系统源替换与恢复
  nginx.sh php.sh db.sh     三个组件的安装与调优
  vhost.sh                  虚拟主机 + 独立 PHP-FPM pool
  https.sh                  证书签发/部署/SSL vhost/续期定时任务
  uninstall.sh              卸载：路径护栏、托管判定、计划生成、打包备份、按序执行
  notify.sh                 告警推送（12 小时节流）
tools/
  renew-all.sh              每日续期任务（flock 防并发 + 双层失败判定）
tests/
  test-deps-offline.sh      依赖层离线回归（桩模拟 RHEL，16 项断言，不需要 root）
  test-db-repo-offline.sh   MySQL 仓库选择/自愈 + nginx 出厂配置 + 模板渲染（23 项断言）
  test-cfg-validate-offline.sh 阶段 1 路径校验：目录填进文件项 / 非 .conf / 交叉冲突 / 手误路径（20 项断言）
  test-nginx-start-order-offline.sh  安装期顺序契约：nginx -t 失败不启动、端口被占不启动、失败必回滚（17 项断言）
  test-uninstall-plan-offline.sh     卸载护栏：系统目录拒删、无标记不删、数据默认保留、清单去重（37 项断言）
  test-uninstall-cli-offline.sh      卸载入口全流程：未探测系统时包函数自愈 + 用户那条 --with all 命令的规划与 dry-run（28 项断言）
  test-db-unit-offline.sh    数据库单元探测（按类型选 mysqld/mariadb）+ 启动→就绪→设密码顺序 + 重入不轮换密码 + 进度条（35 项断言）
  test-db-root-password-offline.sh  root 密码：SQL 转义 / 策略优先级 / 三条改密策略 / 兜底护栏 / 回读验证 / 密码不进日志（60 项断言）
  test-db-password-policy-offline.sh  密码 vs 实例策略：逐条判定 / 生成器四类齐备 / 对齐三策略 / ERROR 1819 定向提示（34 项断言）
  test-https-fail-offline.sh 证书失败不得生成 443 配置 + die 不被 $( ) 吞掉 + 进度条不超预算（23 项断言）
templates/                  14 个配置模板：nginx 主配置、systemd unit、日志轮转、HTTP/HTTPS vhost、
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

## 依赖与软件源排错

清单确认后，脚本才会安装编译依赖。依赖分三档：**必需**（`curl tar gzip make gcc` + C 库头文件）、**仅编译 Nginx 需要**（`pcre2-devel zlib-devel openssl-devel` / `libpcre2-dev zlib1g-dev libssl-dev`）、**可选**（`socat cronie gnupg2 wget pkgconf-pkg-config openssl`）。可选项装不上只告警，不会中止。

装不上时终端会直接给出 dnf/apt 的原始报错末 12 行 + 按发行版定制的处理建议。常见情形：

| 现象 | 原因 | 处理 |
|---|---|---|
| `No match for argument: pkgconfig` / `Unable to find a match: pkgconfig` | RHEL 系 `pkgconfig` 是 `pkgconf-pkg-config` 的*虚拟提供*，不是真实包名 | 新版已自动按 `--whatprovides` 识别并提供 `pkgconf-pkg-config` 候选；老版手工 `sudo dnf install -y pkgconf-pkg-config` |
| `Unable to find a match: <任意包>` | 仓库未启用 / 未注册 / 元数据为空 | `sudo dnf repolist --all`；RHEL 订阅版 `sudo subscription-manager register --auto-attach`；`apt` 系 `sudo apt-get update` |
| 开了国内镜像后所有仓库都 404 | 系统源被改到了与发行版不匹配的镜像 | 加 `--no-mirror` 重跑（脚本本身失败会自动还原 `*.webstack-orig`） |
| `缺少编译头文件（zlib openssl pcre）` | 只装了运行时包，没装 `-devel` | `sudo dnf install -y zlib-devel openssl-devel pcre2-devel`（Debian：`zlib1g-dev libssl-dev libpcre2-dev`） |
| 阶段 0 报 `未检测到启用的软件仓库` | 体检阶段就发现装不了包 | 先修好仓库再跑向导，避免填完整套菜单才失败 |
| `仓库中找不到 mysql 8.4 的服务端包` | 仓库文件指向了没有该版本 repodata 的镜像目录（或文件是旧的脚本托管文件、指向别的版本） | 新版会先探该版本 `repomd.xml`，探不到自动回落官方源，并打印「已启用仓库 / 可见包」诊断；旧版请删掉 `/etc/yum.repos.d/webstack-mysql.repo` 后重跑 |
| `检测到用户自定义配置，未覆盖：…/nginx.conf` | 该文件没有托管标记 | 若是 `make install` 出的出厂配置（与 `nginx.conf.default` 内容一致），新版会直接替换；若是你自己改过的，脚本只在旁边留 `.webstack.dist` |
| `Failed to enable unit: Unit file mariadb.service does not exist` | 装的是 MySQL（单元名 `mysqld`），但探测走了硬编码兜底 `mariadb`。根因是 `systemctl list-unit-files \| grep -q` 在 `set -o pipefail` 下必然失败：grep 一命中就退出，systemctl 收到 SIGPIPE（141），管道整体被判为「没匹配」 | 新版按安装类型排候选（mysql → `mysqld`/`mysql`/`mariadb`）并直接检查单元文件是否存在，不再解析命令输出；找不到时会打印候选名单与本机实际存在的相关单元。旧版可手工 `sudo systemctl enable --now mysqld` 后重跑 |
| `lib/common.sh: line 371: PKG_MGR: unbound variable`（刚打出启动信息就退出） | `PKG_MGR` / `OS_*` 只在 `detect_os()` 里赋值，而 `install` / `vhost` / `https` 都会经 `check_prerequisites → detect_os`；`uninstall`、`status`、`backup` 直接进自己的流程，第一次调用 `pkg_installed` 就撞上 `set -u` | 新版给这些变量补了空字符串默认值，并加了惰性探测 `ensure_os()`（包相关函数各自先自愈，入口分发前再统一补一次），探测不到包管理器时只降级为「当作没装」，不会中止；`bash webstack.sh status` 也可用来快速验证。旧版临时绕过：`sudo bash webstack.sh uninstall ... --keep-packages` 前先跑一次 `sudo bash webstack.sh check`（会填好变量） |
| `ERROR 1819 (HY000): Your password does not satisfy the current policy requirements`（终端只显示「root 密码未能自动设置」） | MySQL 8.4 默认启用 `validate_password`（MEDIUM：≥8 位且含大小写+数字+特殊字符）。老版本自动生成的密码是纯字母数字、手动输入的常是纯数字，两者都被这个策略拒掉；脚本还把三条改密策略拿同一个不合格密码重试，于是全失败，错误原因被「未能设置」盖住 | 新版改了三点：① 生成器产出 24 位四类字符齐备的密码；② 改密前先读实例的 `validate_password` 策略逐条判定，不达标就换成合规密码（凭据里已有能登录的密码则沿用它，不轮换）；③ 手动/配置的密码在**动系统之前**就按默认策略拦下，并说明缺哪一类。已经装完的机器：重跑 `install`（会自动重试改密）或用 `--db-root-password-auto` 让它生成合规密码 |
| `无法自动设置 root 密码` 但服务其实正常 | ① 老版在装完包、**服务还没启动**时就去 `ALTER USER`；② MySQL 8.4 首次初始化给的是**临时密码**，只写在错误日志里，路径随发行版而变（`/var/log/mysqld.log`、`/var/log/mysql/error.log`、datadir 下 `*.err`）；③ 只试 socket 一种认证方式，MySQL 上必然不通；④ 改完不看结果 | 新版顺序是「配置 → 启动 → 等就绪（最多 120s）→ 三条策略依次改密（socket 免密 → 首次临时密码 → 免密重启兜底）→ **用新密码回读登录验证**」，凭据文件里的 `DB_ROOT_PASSWORD_STATUS` 如实记录结果。仍失败时终端给出三行可复制的手工命令，重跑 `install` 会自动重试（不会重装组件） |
| `Job for nginx.service failed because the control process exited with error code` | 常见三种：① 阶段 1 的「Nginx 主配置文件」填成了目录（如 `/usr/local/nginx`），主配置写到了错误位置；② 主配置目录里没有 `mime.types`；③ 80/443 被别的进程占着 | 新版**先 `nginx -t` 再启动**，失败时直接打印 `nginx -t` 的真实报错行、端口占用者 PID/进程名、`journalctl -u nginx` 与 `error.log` 尾部，然后回滚本次写入；阶段 1 现在也会拒绝「文件项填目录」与非 `.conf` 路径，并对 `/usr/localcal` 这类手误提示确认 |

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
| **High** | 已在真实 Linux 主机验证过 `bash` 启动、配置加载与交互流程（2026-11-10）；2026-11-10 又在开发机用 bash 5.3 跑通**全量 `bash -n`**（主入口 + 全部 12 个 lib/tools 脚本）、`--help` / `--list-versions` / `preflight` 实跑，并用离线驱动模拟了 9 组启动流程（阶段 0 阻断与通过、阶段 1 改路径、阶段 2 数据库灰显拒绝 / `7` 解锁 / `u` 撤销 / `c` 清空、阶段 3 返回修改与确认、各阶段 `q`/`n` 取消、`-y` 非交互）与 6 组依赖安装场景（虚拟包名识别、候选包名回落、必需依赖失败中止、可选依赖失败不中止）。**但完整安装流程（编译 Nginx / 装包 / 签发证书）仍未在目标机跑完**，请务必按「快速开始」第 1～4 步依次自检，再上预发布机。 |
| **Mid** | sury / ondrej / remi / repo.mysql.com 的 URL 与包名随发行版变化；脚本逐包探测，缺包告警跳过。MySQL 9.7 仓库在部分发行版尚未提供，建议用 8.4。 |
| **Mid** | acme.sh tarball 默认拉 GitHub，国内不通时开 `--mirror cn`（Gitee 镜像）或设置 `ACME_TARBALL_URL`；首次签发前确认 DNS 已指向本机、80 端口未被占用。 |
| **Low** | `--force` 会覆盖无托管标记的用户配置（仍先备份）；`http2 on;` 要求 Nginx ≥ 1.25.1，清单内版本均满足。 |
| **Low** | Ubuntu 的 launchpad PPA 无可靠国内镜像，启用 `cn` 时改用 sury；Gitee 单文件兜底不含 `dnsapi` 插件，DNS-01 泛域名签发需完整 tarball。 |

## 许可证

[MIT](LICENSE) © 2026 nevell。可自由使用、修改、商用与再分发，只需保留版权与许可声明。

> 本仓库建议设为**私有**。即便如此，也请勿提交真实的 webhook 地址、API 令牌、数据库密码或生产环境配置——`.gitignore` 已排除 `*.local.conf` 与常见凭据文件名，但不等于可以替代人工检查。
