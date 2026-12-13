# 启动阶段校验与交互顺序（分阶段说明）

> 适用版本：2026-11-11 之后（`lib/preflight.sh` + `lib/wizard.sh` 拆分完成；组件注册表与运行时层见 `lib/components.sh` / `lib/runtime.sh`）。
> 适用入口：`sudo bash oneghost`（不带参数 / `menu`）。命令行模式见最后一节。
> 设计目标：**先核对环境，再确认配置，最后选组件**；任一步不满足或取消，都不产生系统变更。

---

## 0. 流程总览与顺序约束

```
[入口] 参数解析 → --help / --list-versions（无需 root，直接退出）
   │
   ├─ 主菜单  1 安装/修改组件 / 2 卸载组件（全部或单个）/ 3 升级已安装组件 / 4 数据库跨大版本升级 / 5 数据库跨大版本降级 / 6 更新 OneGhost 方案 / 7 帮助 / 0 退出
   │           ├─ 2 卸载：跳过安装向导体检，清点已安装内容 → 选全部/单个组件 → 清单确认（数据默认保留）
   │           ├─ 3 升级：只做同分支补丁，进入阶段 0 体检后打印计划
   │           ├─ 4 数据库升级：选择目标版本 → 登录 / 版本预检 → 全库备份 → 停服升包（交互输入 yes）
   │           ├─ 5 更新方案：先只读检查，确认后 self-update + refresh（不装组件）
   │           ├─ 1 安装：继续下面的阶段 0
   │           └─ 动作完成后 exec 重新启动自己，回到主菜单（7 / h / ? 看帮助，0 / q 退出；非交互 / -y 不循环）
   │
   ├─ 阶段 0  自动采集基础信息 → 权限判定 → 前置条件核对  ← 只读、无交互输入（除确认/取消）
   │            └─ 硬性不满足 → 打印原因/影响/建议 → exit 3（不进入阶段 1、2）
   │
   ├─ ws_init  仅加载配置到内存；交互向导【不创建】日志/备份/状态目录
   │
   ├─ 首屏（仅安装路径）  1 快速部署（推荐） / 2 自定义安装
   │
   ├─ 快速部署：跳过阶段 1 的 21 项逐项确认 → 只问网络环境 → 可选域名 / HTTPS → 直接进入阶段 3
   ├─ 自定义安装：阶段 1 安装路径与全局配置（逐项确认 / 修改）→ 阶段 2 可选组件清单
   │
   ├─ 阶段 3  安装清单复核（两种入口都必经；y 确认 / e 返回阶段 2 / n·q 取消）
   │
   └─ 确认后  → 创建运行时目录 → 准备依赖 → 安装组件 → 建站 → 证书
```

顺序上的四条硬约束：

1. 阶段 0 **早于** `ws_init` 的目录创建和配置交互；失败时 `exit 3`，连日志目录都不会建。
2. 快速部署**不跳过阶段 0 与阶段 3**：环境体检、清单复核、零变更取消都照旧，只省掉阶段 1 的 21 项逐项确认。
3. 阶段 1 的路径修改只改内存变量；运行时目录延迟到**阶段 3 确认之后**才由 `ws_prepare_runtime_dirs` 建立。
4. 阶段 3 输入 `e` 会回到阶段 2，改完重新走 `plan_compute → show_plan`，不会沿用旧清单；快速部署回来的只是组件清单，路径仍为默认值。

---

## 阶段 0：系统环境体检（自动，只读）

**用户确认方式**：无需逐项确认。体检报告打印后，交互向导给出两个明确入口：

- 无提醒项：`按回车继续，输入 q 取消 > `
- 有提醒项：`存在提醒项（不阻断），继续？[Y/n] `（**回车默认继续**，输入 `n` 才取消）
- 非交互 `-y` 自动继续；`Ctrl-C` 随时取消。
- 独立复核入口（无需 root、零变更）：`bash oneghost preflight`。

### 检测项、默认值与判定

| # | 检测项 | 采集方式 | 判定阈值 / 默认值 | 结论 |
|---|---|---|---|---|
| 1 | 发行版 | `/etc/os-release` → `/usr/lib/os-release`（可用 `ONEGHOST_OS_RELEASE_FILE` 覆盖） | 支持 `debian`/`ubuntu` 系与 `rhel`/`fedora`/`centos`/`rocky`/`almalinux`/`ol` 系；已验证版本：Debian 11/12/13、Ubuntu 22.04/24.04/26.04、RHEL 系 8/9、Fedora | 读不到或不在支持清单 → **FAIL**；支持但未验证版本 → WARN |
| 2 | 处理器架构 / 内核 | `uname -m` / `uname -srm` | 白名单 `x86_64`、`aarch64`、`arm64` | 其它 → **FAIL** |
| 3 | 当前用户身份与权限 | `id -un` / `id -u` / `id -g` / `$EUID` / `sudo -n true` | 安装类动作要求 `EUID=0`；只读动作不要求 | 非 root 且动作需要 root → 前置 `require_root_or_exit` 直接 **FAIL**（退出码 1） |
| 4 | 解释器 | `$BASH_VERSINFO` | 要求 bash ≥ 4.2 | 低于 → **FAIL** |
| 5 | 包管理器 / init | `command -v apt-get/dnf/yum`、`/run/systemd/system` | 三者之一；`systemd（运行中）` 为佳 | 找不到包管理器 → **FAIL**；非运行中 systemd → WARN |
| 5b | 软件仓库 | `dnf -C -q repolist --enabled`（30s 超时，先读缓存）／`apt` 用 `find -H -type f` 挑出普通文件后统计传统 `deb` 行 + deb822 `*.sources` 的 `Types:` / `URIs:`（跳过 `Enabled: no`）；`find` / `grep` / `awk` 各自带超时 | 启用仓库数 ≥1 | 为 0 → WARN（确认清单后装依赖会失败，提前告知） |
| 6 | 目录写权限 | `[[ -w /etc ]]` / `[[ -w /usr/local ]]` | root 时两处都必须可写 | 任一不可写 → **FAIL** |
| 7 | 磁盘空间 | `df -Pm /usr/local`（回落 `/`） | `<1024MB` → **FAIL**；`<2048MB` → WARN；默认建议 ≥2048MB | — |
| 8 | 物理内存 | `/proc/meminfo` 的 `MemTotal` | `<1024MB` → WARN（建议把「编译并发数」设为 1）；读不到 → WARN | — |
| 9 | 端口 80 / 443 | `ss -ltn`（回落 `netstat -ltn`） | 被占用 → WARN（HTTP-01 需要 80 端口） | — |
| 10 | 核心命令 | `awk sed grep df id uname date cat tr sort head install cp mkdir chmod` | 全部必须存在 | 缺任一 → **FAIL** |
| 11 | 编译依赖（二进制） | `command -v curl wget make gcc openssl` | 允许缺失，确认清单后自动安装 | 缺失 → WARN |
| 12 | 已有组件现状 | Nginx：`dpkg-query` / `rpm` + `-x ${NGINX_PREFIX}/sbin/nginx` + `nginx -v`；PHP：`/etc/php/*/fpm`、`php -r`；数据库：状态目录 `db-<type>-<ver>` → 服务端包 → 服务单元 → 服务端二进制 `mysqld/mariadbd --version` → 客户端；数据目录读 `my.cnf` 的 `datadir`（外部命令统一 `timeout` 包裹） | 发行版 nginx 包 + 无源码版 Nginx → **FAIL**（`NGINX_METHOD=repo` 时改为 OK）；数据库单列展示类型 / 版本 / 服务单元 / 运行 / 自启，未运行 → WARN；只有客户端 → WARN；Apache / 宝塔面板 → WARN | — |
| 13 | 系统时钟 | `timedatectl` 的 `synchronized` | `yes` → OK；`no` / 无 `timedatectl` → WARN | — |
| 14 | 运行时现状（Node.js / JDK / Maven） | `runtime_detect`：读 `${RUNTIME_PREFIX}/<id>/current/.oneghost-version`，再回落执行 `node --version` / `java -version` / `mvn -version`（统一超时） | 未安装 → OK（选择运行时才会下载）；已装 Maven 但没有 JDK / `java` → WARN | Maven 缺 JDK 时提示「--with maven 会自动补齐」 |
| 15 | Redis 现状 | `redis_present` / `redis_version_installed` / `redis_unit`：包名或源码 current、`redis-server` / `valkey-server --version`、systemd 单元 | 未安装 → OK（`auto` 发行版仓库，RHEL 10 为 Valkey；`8`/`7` 源码编译，需 6379 空闲）；已装 → 显示版本与 unit 状态 | 只读探测，不改发行版配置 |
| 16 | Memcached 现状 | `memcached_present` / `memcached_installed_version` / `memcached_unit`：`memcached -h` 版本、systemd 单元 | 未安装 → OK（发行版包 + 托管 drop-in，只监听 `127.0.0.1:11211`、关闭 UDP）；已装 → 显示版本、运行状态与是否脚本托管 | 只读探测，不改发行版配置 |
| 17 | PostgreSQL 现状 | `postgresql_present` / `postgresql_installed_version` / `postgresql_status_line`：服务端包、`postgres` / `psql` 二进制、集群与服务单元；配置为 `auto` 时按状态记录的 `postgresql-major` 识别已装的显式大版本 | 未安装 → OK（发行版包或显式大版本 + `ALTER SYSTEM` 回环监听，不改 `pg_hba.conf`）；已装 → 显示版本、运行状态与是否脚本托管 | 只读探测，不改发行版配置 |

**数据库现状为什么单列**：安装阶段对已有实例只做「确保启动」，不重置 root 密码、不改写 `my.cnf`。阶段 0 提前把类型 / 版本 / 运行状态 / 开机自启摆出来，阶段 3 清单再标注「新装 / 跳过沿用 / 已就绪 / 冲突」，避免装到一半才发现 3306 已被占用。探测优先级与 `db_installed_type` 一致：本脚本状态记录 → 服务端包 → 服务单元；只有客户端时只提示，不算服务端。

### 报告与异常提示文案

报告表头：

```
===== 阶段 0：系统环境体检（自动采集，只读；共 3 步交互）=====
  说明：本阶段不创建目录、不安装依赖、不修改软件源、不写入任何配置。
  结论  检测项        实测值 / 说明
  ----------------------------------------------------------------------------
  [ OK ]  发行版        Debian GNU/Linux (debian 12, bookworm) / debian 系 / apt
  [WARN]  编译依赖     缺少：wget make gcc
  [FAIL]  处理器架构   i686 不在支持清单（x86_64 / aarch64 / arm64）内
  ----------------------------------------------------------------------------
```

汇总与阻断输出：

```
[ OK ] 环境体检通过：0 项阻断、0 项提醒，前置条件全部满足。
[WARN] 体检通过，但有 N 项提醒（不阻断）：
  1) <检测项>：<实测值/原因>
      处理：<修复建议>

[FAIL] 前置条件不满足，共 N 项阻断，脚本已终止：
  1) <检测项>
      实测/原因：<...>
      影响：本次无法安全安装组件与写入配置。
      建议：<可直接照做的修复动作>

[FAIL] 未创建任何目录、未写入任何配置、未进入配置确认或组件选择，系统保持原样。
[FAIL] 可随时运行只读体检复核：bash oneghost preflight
```

**异常处理**：硬性项用 `exit 3` 立即终止（不是 `die`，避免打印「排查日志 / 修复后可重复执行」这类安装期话术）；提醒项逐条打印「处理」建议，交互模式下**回车默认继续**、输入 `n` 才取消 —— 读报告时顺手一回车不该把整个向导取消，真正的零变更出口在阶段 3。体检阶段不联网、不装包、不改源、不创建目录。

---

## 阶段 1：安装路径与全局配置项（仅自定义安装）

**进入条件**：阶段 0 通过，且首屏选择「2 自定义安装」。

**快速部署跳过本阶段**：路径 / 版本 / 扩展全部取 `config/versions.conf` 的默认值，只保留「网络环境」提问，随后直接进入可选的域名 / HTTPS 与阶段 3；本阶段所有路径校验与自检都不触发（因为没有改动）。
**用户确认方式**：先二选一 —— `1 全部采用默认并继续 / 2 逐项确认或修改`（默认 `1`）。选 `2` 进入逐项循环：

| 输入 | 行为 |
|---|---|
| `回车` | 采用当前默认值，进入下一项 |
| 新值 | 修改该项（先校验，通过才写入内存变量） |
| `-` | 把 `scalar` 类配置项置空（如「编译并发数」） |
| `b` | 返回上一项 |
| `a` | 剩余全部项沿用默认值，结束逐项循环 |
| `q` | 取消向导（零变更退出 130） |

逐项循环结束后立即进入**阶段 1 自检**（路径体检 + 交叉校验，见下节）；自检不通过时会提示 `输入要修改的序号（1-21；回车=从第 1 项重新逐项确认）`，可直接跳到出错的那一项返修，不用从头按 21 次回车。

逐项提示：`  [3/21] 站点配置目录 [/etc/nginx/conf.d] `；非法输入提示：`路径不合法：必须是绝对路径，且不能以 / 结尾`、`这里需要文件路径，但「X」是一个已存在的目录`、`主配置文件必须以 .conf 结尾：「X」看起来是目录而不是文件`、`身份不合法：只允许小写字母、数字、下划线与连字符，且以字母/下划线开头`、`输入未被采纳，请重新输入（b 返回上一项 / a 采用剩余默认值 / q 取消）`。

### 配置项与默认值（来自 `config/versions.conf`）

| 序号 | 变量 | 说明 | 默认值 | 类型 / 校验 |
|---|---|---|---|---|
| 1 | `NGINX_PREFIX` | Nginx 安装前缀 | `/usr/local/nginx` | path |
| 2 | `NGINX_CONF` | Nginx 主配置 | `/etc/nginx/nginx.conf` | file |
| 3 | `NGINX_VHOST_DIR` | 站点配置目录 | `/etc/nginx/conf.d` | path |
| 4 | `NGINX_SNIPPET_DIR` | Nginx 片段目录 | `/etc/nginx/snippets` | path |
| 5 | `NGINX_LOG_DIR` | Nginx 日志目录 | `/var/log/nginx` | path |
| 6 | `WEB_ROOT_BASE` | 站点根目录基址 | `/data/wwwroot` | path |
| 7 | `ACME_WEBROOT` | HTTP-01 验证目录 | `/data/wwwroot/_acme` | path |
| 8 | `SSL_DIR` | 证书存放目录 | `/etc/oneghost/ssl` | path |
| 9 | `LOG_DIR` | 脚本日志目录 | `/var/log/oneghost` | path |
| 10 | `BACKUP_ROOT` | 配置备份根目录 | `/var/backups/oneghost` | path |
| 11 | `STATE_DIR` | 状态目录 | `/var/lib/oneghost` | path |
| 12 | `SRC_CACHE_DIR` | 源码缓存目录 | `/var/cache/oneghost/src` | path |
| 13 | `RUN_USER` | 服务运行用户 | `www` | user |
| 14 | `RUN_GROUP` | 服务运行组 | `www` | user |
| 15 | `NGINX_MAKE_JOBS` | 编译并发数（空 = CPU 核数，按可用内存封顶） | 空 | scalar |
| 16 | `PHP_MEMORY_LIMIT` | PHP 内存上限 | `256M` | scalar |
| 17 | `PHP_UPLOAD_MAX_FILESIZE` | PHP 上传上限 | `64M` | scalar |
| 18 | `PHP_DATE_TIMEZONE` | PHP 时区（空 = 沿用系统时区） | 空 | scalar |
| 19 | `CLIENT_MAX_BODY_SIZE` | Nginx 请求体上限 | `64m` | scalar |
| 20 | `DB_BIND_ADDRESS` | 数据库监听地址 | `127.0.0.1` | scalar |
| 21 | `DB_INNODB_BUFFER_POOL` | InnoDB 缓冲池 | `auto` | scalar |
| 22 | `RENEW_CHECK_TIME` | 每日续期检查时刻 | `*-*-* 03:17:00` | scalar |

`path/file` 校验：绝对路径、不以 `/` 结尾、不含空白、不得是 `/etc`、`/usr`、`/usr/local`、`/var`、`/root` 等系统根目录。
`file` 类（只有「Nginx 主配置文件」）额外三条硬规则：**不能是已存在的目录**、**必须以 `.conf` 结尾**、**已存在时必须是普通文件**；`path` 类反之，指向一个已存在的文件会被拒绝。
`user` 校验：`^[a-z_][a-z0-9_-]*$`。`scalar` 校验：不含换行。非法输入**原地重问**，不终止、不写入。

> 这三条 `file` 规则来自 2026-11-10 的线上事故：把「Nginx 主配置文件」填成目录 `/usr/local/nginx`，单项校验全部通过（它确实是合法的绝对路径），结果主配置被写到错误位置、`mime.types` 也没跟着过去，一路装到最后 `systemctl restart nginx` 才失败，终端只剩一句「Job for nginx.service failed because the control process exited with error code」。

**网络环境**（阶段 1 最后一项；快速部署在域名之前单独提问。默认 `1 国内`，若上次持久化为 `off` 或 `-y` 且无记录则默认 `2 国际`）：

```
  --- 网络环境（阶段 1 最后一项；决定全部下载与仓库来源） ---
   1) 国内服务器  —— 启用国内镜像加速（下载 / 第三方仓库 / 系统源自动择优，失败回落官方）
   2) 国际 / 海外  —— 直连官方上游，不修改任何软件源
  命令行等价参数：--mirror cn / --no-mirror；选择会在安装时持久化
请选择 1 或 2 [1]
```

### 阶段 1 自检：路径体检 + 交叉校验

逐项循环结束后、网络环境选择之前，打印一张路径体检表并做跨项冲突检查（**仍然零写入**）：

```
  --- 阶段 1 自检：路径体检 + 交叉校验（写盘前的最后一道关） ---
  路径项                   当前值                              状态
  ----------------------------------------------------------------------------
  NGINX_CONF               /usr/localcal/nginx                 将创建（⚠ 与已有路径 /usr/local 高度相似，疑似手误）
  NGINX_PREFIX             /usr/local/nginx                    将创建
  ...
```

| 检查 | 判定 | 处理 |
|---|---|---|
| 主配置目录 = `NGINX_PREFIX` | **冲突** | 提示改成 `$NGINX_PREFIX/conf/nginx.conf` 之类的独立目录 |
| 主配置目录 = 站点配置 / 片段 / 日志目录 | **冲突** | 说明会「自己 include 自己」，`nginx -t` 必失败 |
| 任意两个目录类配置项同值 | **冲突** | 指出是哪两项，要求改掉 |
| 第一个不存在的路径分量与已有兄弟目录高度相似（前缀包含、长度差 ≤ 4、长度 ≥ 5、且不属于 `conf`/`conf.d` 这类常见后缀命名） | **可疑** | 需显式确认；回答 `N` 则回到返修提示 |

冲突与可疑分开处理：冲突必须改，改完自动重跑自检；可疑项只需一次 `以上路径确认无误、继续安装？[y/N]`。返修时输入序号可直接跳到该项（`输入要修改的序号（1-21；回车=从第 1 项重新逐项确认）`），不用从头按 21 次回车。`-y` 非交互模式下冲突直接 `menu_abort`（退出 2，零变更），可疑项只打印不阻断。

**一致性异常处理**：vhost 模板里的 `include` 直接渲染 `NGINX_SNIPPET_DIR`，不再假定目录名叫 `snippets`，所以改 `NGINX_CONF` / `NGINX_SNIPPET_DIR` 不需要同步改模板。只做提示，不阻断：

```
[ OK ] 片段目录已自定义：/usr/local/nginx/snipets（vhost 的 include 会按该路径生成，无需再同步模板）
[WARN] 片段目录名不是 snippets（/usr/local/nginx/snipets），若这是手误请返回修改；确认无误可继续
```

第二条是为了兜住手误：目录名拼错仍能装完，但运维看目录时会以为错了。

阶段结束打印「阶段 1 配置摘要」（Nginx 前缀、主配置、站点根、证书目录、日志/备份/状态、运行身份、网络环境），然后进入阶段 2。

---

## 阶段 2：可选组件清单

**进入方式**：自定义安装会进入本阶段；快速部署默认跳过（组件已按 `DEFAULT_COMPONENTS` 填好），阶段 3 输入 `e` 也可回来调整组件（路径仍是阶段 1 的默认值）。

**用户确认方式**：先展示完整清单与当前状态，再按序号进入子对话框；每次修改后重绘清单。版本号在子对话框里**当场校验**：Nginx 必须命中完整补丁号清单，PHP / MariaDB / MySQL 按 `major.minor` 归一化后再校验，Node.js / JDK / Maven 按各自 choices 校验；填错立即提示允许清单并重问（连续 3 次无效回落默认版本），不再拖到阶段 3 才失败。
主提示：`输入序号配置；f 推荐预设；x 解锁数据库；u 撤销；c 清空；d 完成；q 取消 [d] `（无事可选时方括号内显示 `f`）。组件按 Web / 数据库 / 缓存 / 运行时 / 站点与安全分组：Composer 紧跟 PHP，PostgreSQL 与 MariaDB / MySQL 同组，Memcached 紧跟 Redis，Node.js / JDK / Maven 同组，fail2ban 放在站点 / HTTPS 之后；不再套二级菜单。
默认动作随状态变化：**组件为空且没有站点 / HTTPS 需求时回车 = `f`（套用推荐预设），否则回车 = `d`（完成）**，不会拿空清单直接进安装。

| 键 | 组件 / 动作 | 默认状态 | 子对话框默认值 |
|---|---|---|---|
| `1` | Nginx | 未选 | `1 安装/修改版本`（版本默认 `1.30.9`）/ `2 不安装` / `3 返回` |
| `2` | PHP-FPM | 未选 | `1 安装/修改`（`8.5`、缓存 `opcache,apcu,redis`、扩展默认清单）/ `2 不安装` / `3 返回` |
| `3` | Composer | 不装 | `1 安装/修改版本`（固定 `2.11.4` + SHA256）/ `2 不安装` / `3 返回`；依赖 PHP CLI，本机已有 `php` 时不重复装 PHP 服务 |
| `4` | MariaDB LTS | 未选 | `1 安装`（`12.3`）→ 问 root 密码策略 / `2 不安装数据库` / `3 返回` |
| `5` | MySQL LTS | 未选 | `1 安装`（`8.4`）→ 问 root 密码策略 / `2 不安装数据库` / `3 返回` |
| `6` | PostgreSQL | 不装 | `1 安装/更新`（先选 auto / 18 / 17 / 16；发行版无版本化包时启用 PGDG，仅监听 `127.0.0.1:5432`、`ALTER SYSTEM` 写 `auto.conf`）/ `2 不安装` / `3 返回`；有 PHP-FPM 时自动补 `pdo_pgsql` |
| `x` | 清除数据库选择 | — | 解锁 MariaDB / MySQL |
| `7` | Redis | 不装 | `1 安装/修改版本`（`auto` 发行版 / `8` 源码 8.10.3 / `7` 源码 7.4.12）/ `2 不安装` / `3 返回`；源码版需 6379 空闲，使用独立 `redis-oneghost` 服务 |
| `8` | Memcached | 不装 | `1 安装/更新托管 drop-in`（发行版包，仅监听 `127.0.0.1:11211`、关 UDP）/ `2 不安装` / `3 返回` |
| `9` | Node.js | 未选 | `1 安装/修改版本`（`24`/`22`/`20`）/ `2 不安装` / `3 返回`；装到 `${RUNTIME_PREFIX}/node/current` |
| `10` | JDK | 未选 | `1 安装/修改版本`（`25`/`21`/`17`）/ `2 不安装` / `3 返回`；Adoptium Temurin，环境脚本写 `JAVA_HOME`，并在 `/usr/local/bin` 维护 `java` / `javac` 软链 |
| `11` | Maven | 未选 | `1 安装/修改版本`（`3.9.16`/`3.9.11`/…）/ `2 不安装` / `3 返回`；选 Maven 时自动补齐 JDK |
| `12` | 站点 / 虚拟主机 | 不创建 | `1 PHP 站点` / `2 纯静态站点` / `3 不创建（同时取消 HTTPS）` / `4 返回`；域名默认空、根目录默认 `${WEB_ROOT_BASE}/${domain}`；选 PHP 站点后再问伪静态（`wordpress` 默认 / `thinkphp` / `laravel` / 不启用） |
| `13` | HTTPS 证书 | 不启用 | `1 不启用` / `2 启用` / `3 返回`；邮箱默认 `ACME_EMAIL`、验证方式 `webroot`、www `yes`、HSTS `no` |
| `14` | fail2ban | 不装 | `1 只写配置不启用`（默认，写托管 jail）/ `2 安装并启用`（先检查 SSH 登录方式，密码登录仍可能可用时需输入 `yes` 二次确认）/ `3 不安装` / `4 返回` |
| `f` | 套用推荐预设 | — | 组件恢复为 `DEFAULT_COMPONENTS`（默认 `nginx,php,mariadb`）；站点 / 证书 / 密码策略保持不变；数据库类型变化时清掉旧 `db_version` |
| `u` | 撤销最近一次修改 | — | 快照式恢复：组件、自动补齐标注、相关选项整体回到那次修改之前（不是删除组件），只能撤一步 |
| `c` | 清空全部选择 | — | 保留阶段 1 的路径与网络配置 |
| `d` | 完成，生成清单 | 默认动作（有选择时） | 进入阶段 3 |
| `q` | 取消 | — | 零变更退出 130 |

### 互斥与依赖的异常处理

- **数据库互斥**：选了 MariaDB 后 MySQL 行立即变灰（终端用 ANSI 亮黑，非终端降级为 `[灰显·不可选]`），说明文字变成 `已锁定：本次已选 MariaDB 12.3，输入 x 清除数据库选择后解锁`。此时输入 `5` 被明确拒绝：

```
[WARN] 本次已选 mariadb，mysql 当前灰显不可选。
[WARN] 请先输入 x 清除数据库选择（或输入 c 清空全部），再回来选 mysql。
```

- **依赖自动补齐**：按 `d` 时统一重算（用户后来移除组件也不会留悬空依赖），清单里用 `→ 自动补齐 xxx（原因）` 标注：
  - 站点 / HTTPS → Nginx（本机已有 Nginx 则不补）
  - PHP 站点 → PHP-FPM
  - 启用 HTTPS → 隐含创建站点
  - Maven → JDK（本机已有 JDK / `java` 时不补）
  依赖来自组件注册表的 `COMP_DEPS`，新增运行时组件不需要改向导代码。
- **Redis**：与 LNMP 同级；选择只表示「装包 + 启动 + 开机自启」，不改写发行版 `/etc/redis/redis.conf`，默认 `127.0.0.1:6379`。国内网络（`--mirror cn`）时 apt 系统源已切换为国内镜像，Redis 随系统源下载；国际网络直连发行版官方源。
- **Memcached**：与 LNMP 同级；发行版包 + 托管 drop-in（`/etc/systemd/system/memcached.service.d/99-oneghost.conf`），只监听 `127.0.0.1:11211` 并关闭 UDP；无认证，不允许改成非回环地址。不改写发行版 `/etc/memcached.conf` / `/etc/sysconfig/memcached`，本机已有实例只沿用不接管。
- **PostgreSQL**：与 LNMP 同级；默认 `auto` 使用发行版包，也可用 `--postgresql-version` / `POSTGRESQL_VERSION` 选 18 / 17 / 16。显式大版本装版本化包（Debian `postgresql-<ver>`，RHEL `postgresql<ver>-server` + `postgresql-<ver>` unit）；发行版仓库没有时启用 PGDG，apt / RPM 公钥先按固定指纹校验。只监听 `127.0.0.1:5432`，监听地址与端口通过 `ALTER SYSTEM` 写 `postgresql.auto.conf`，不改写发行版 `postgresql.conf` / `pg_hba.conf`。Debian 按指定大版本 `pg_createcluster`，RHEL 首次执行版本化 `postgresql-<ver>-setup initdb`；有 PHP-FPM 时自动补对应 `pdo_pgsql` 包。本机已有实例只确保服务运行、不接管配置；请求的大版本与已装实例不一致时直接拒绝（不做原地跨大版本升级）；端口被其它进程占用时拒绝安装。
- **fail2ban**：与其它组件同级，但默认只写托管 `/etc/fail2ban/jail.d/99-oneghost.local`、不启用服务；开启前读取 `sshd_config` 并展示 SSH 登录方式，检测到密码登录仍可能可用时要求输入 `yes` 确认已有可用密钥会话，否则保持关闭。默认 jail 为 `sshd` / `nginx-http-auth` / `nginx-limit-req`，缺 sshd / Nginx 时自动跳过。
- **域名**：`站点域名（例 example.com；输入 s 跳过站点与 HTTPS，q 取消向导）`。空域名重问最多 3 次，然后 `menu_abort` 以退出码 2 终止；输入 `s` 只跳过站点/HTTPS，不留下「只为证书补的组件」。
- **站点根目录默认值不写死**：`configure_site` 的根目录提示默认是 `${WEB_ROOT_BASE}/${domain}`；直接回车时**不把它写入 `OPT[web_root]`**，之后改域名根目录会跟着变。只有用户显式填写了不同路径才持久化。
- **DNS-01**：插件名必填，空值重问 3 次后终止，并提示 `DNS-01 需事先 export 对应 API 凭据`。
- **无效键**：`无法识别 'x'：可选 1-14 / x / f / u / c / d / q`；子对话框连续 3 次无效输入 → `[FAIL] 输入无效：只能选 ...` + `向导已终止：未安装组件、未修改配置、未创建运行时目录，系统保持原样。`（退出码 2）。

---

## 阶段 3：安装清单复核与确认

**进入方式**：快速部署与自定义安装都**必经**本阶段；清单在这里统一重算依赖并展示，确认之前不创建任何运行时目录。

### 数据库 root 密码（紧跟类型 + 版本之后问）

数据库不是「装完就完」的组件：root 没有密码，这套环境等于半成品，用户还得自己回头
grep 临时密码、手工 `ALTER USER`。所以密码策略是**阶段 2 的子步骤**，不是装完的补充说明：

| 键 | 选项 | 结果 |
|---|---|---|
| `1` | 自动生成 24 位随机密码（默认） | 小写/大写/数字/特殊字符各至少一个，特殊字符只取 `!@#%^+=~-_.`（不需要 SQL / shell 转义），安装结束在终端显示一次 |
| `2` | 手动指定密码 | 输入隐藏但**每位显示一个 `*`**（退格同步回删、Ctrl-U 清空）；空 / <8 位 / 含换行 / 缺大小写或数字或特殊字符都会被拒绝并说明缺哪一类；**连续 3 次不达标自动改用 24 位随机密码继续**（安装结束显示一次），不再作废整轮向导 |
| `3` | 沿用 `versions.conf` 的 `DB_ROOT_PASSWORD` | 配置为空时等同自动生成；配置里的密码不达标会当场提示，执行期改用自动生成 |

- 清单（阶段 3）只显示策略与位数：`root 密码 : 手动指定（13 位；安装结束显示一次并写入 0600 凭据文件）`，**不回显明文**。
- 密码在执行期才真正落库；无论成功失败都会写进 `/root/.oneghost_db_credentials`（600），
  成功记 `DB_ROOT_PASSWORD_STATUS=ok`，失败记「未生效」并给出三行手工命令。
- 已有实例（非本脚本安装）**绝不改密码**；本脚本装过的实例重入时若现有密码能登录则保持不变。
- **为什么门槛卡在大小写+数字+特殊字符**：MySQL 8.4 默认启用 `validate_password`（MEDIUM），
  纯数字 / 纯字母会被 `ERROR 1819` 直接拒掉（线上真实踩过：8 位纯数字，装到最后一步才失败）。
  与其装完再报错，不如在动系统之前就按默认策略问清楚；确认实例确实关了策略时可加
  `--allow-weak-db-password` 放行。

清单字段：网络环境（档位/供应商/是否改系统源）、**安装路径**（Nginx 前缀与主配置）、**目录/身份**（站点根、日志、备份、运行用户组）、安装组件（含自动补齐标注）、Nginx/PHP 版本与扩展、数据库（未选的那种画成灰色）、**运行时**（Node.js / JDK / Maven 的版本、处置动作与安装根 / 环境脚本位置）、**Redis**（版本 / 新装或沿用 / 端口绑定）、**Memcached**（版本 / 新装或沿用 / 监听地址）、**PostgreSQL**（版本 / 新装或沿用 / 监听地址）、预设名（用了 `--preset` 时）、站点类型 / 根目录 / **伪静态档位**、HTTPS（验证方式/邮箱/www/HSTS/泛域名）、高级开关（`--force` / `--dry-run`）。

**用户确认方式**：

```
  确认方式：y=确认安装 / e=返回阶段 2 修改 / n 或 q=零变更取消。
y 确认安装 / e 返回阶段 2 修改 / n 或 q 取消 [n]
```

| 输入 | 行为 |
|---|---|
| `y` / `yes` / 回车（交互向导） | 打印 `阶段 3 已确认：开始安装（此后的每一步才会真正写入系统）`，随后才创建运行目录、准备依赖；交互向导里回车默认=确认安装，取消需显式 `n` / `q` |
| `e` | `返回阶段 2：可继续修改组件清单，完成后再次生成清单` → 重绘清单 → 重新 `plan_compute` → 重新展示阶段 3 |
| `n` / `q` / 回车 | 统一取消出口，零变更退出 130 |
| `-y` | 默认改为 `y`，自动确认 |

**异常处理**：版本合法性、选项互斥/依赖在生成清单**之前**由 `validate_choice` / `validate_option_relations` / `validate_install_relations` 校验，冲突会在确认提示出现前就报错。PHP / MariaDB / MySQL 版本只取 `major.minor`，多写的补丁号静默截断（DEBUG 日志留一行记录）；Nginx 版本按完整补丁号校验。取消时不调用任何安装函数。

---

## 阶段 4：确认后的依赖准备（唯一会装系统包的前置动作）

确认清单之后、安装组件之前，`check_prerequisites` 做三件事：解析镜像档位（`mirror_init`）→ 按需改写系统软件源 → `ensure_base_deps` 补齐编译依赖。

### 依赖按「等级」区分，不搞一刀切

| 等级 | 内容（RHEL 系 / Debian 系） | 装不上的后果 |
|---|---|---|
| 必需 `req` | `curl`、`ca-certificates`、`tar`、`gzip` | **中止**（exit 1），给出真实报错与处理建议 |
| 编译 `build` | `make`、`gcc`、`glibc-devel` / `libc6-dev`、`pcre2-devel`、`zlib-devel`、`openssl-devel` / `libpcre2-dev`、`zlib1g-dev`、`libssl-dev`；**仅在本次要编译 Nginx（或未来有源码编译组件）时才要求** | **中止**，并在提示里甩出 `dnf install -y zlib-devel openssl-devel pcre2-devel` 的现成命令 |
| 可选 `opt` | `openssl`、`socat`、`cronie`/`cron`、`gnupg2`、`wget`、`pkgconf-pkg-config` | 只 WARN，主流程继续 |

> 只装 PHP / 数据库 / Node.js / JDK / Maven 时不再要求 `make` / `gcc`：运行时是官方预编译包，PHP/DB 走仓库包，装一个用不到的编译器只会浪费空间、还可能因为装不上而中止。

### 四个避免「无谓失败」的机制

1. **虚拟包名识别**：RHEL 系的 `pkgconfig`、`mysql-server` 等只是*虚拟提供*，`rpm -q pkgconfig` 永远查不到。改用 `rpm -q --whatprovides` 先查提供者，已装就不再重复安装。
2. **候选包名回落**：同一用途在各发行版包名不同，按逻辑名声明需求、逐个候选尝试 —— `pkgconfig → pkgconf-pkg-config / pkgconf / pkgconfig`、`pcre-devel → pcre2-devel / pcre-devel`、`cron → cronie / cron`。
3. **整批失败即降级为逐个**：先按一次事务装（最快），失败则逐个重试并各自判定等级。一个包名不适用，不会把整批依赖一起拖死。
4. **编译类依赖真链接探测**：`pcre2` / `zlib` / `openssl` 不只看头文件，装完用 `cc` 编译链接一个最小程序（`-lpcre2-8` / `-lz` / `-lssl -lcrypto`），与 `./configure` 的口径一致；dev 包不完整或装错架构时在编译前中止，并给出 `--reinstall` 命令。

### 失败提示文案（会带上真实报错）

```
[FAIL] 必需依赖安装失败（基础依赖缺失）：make gcc
       真实输出（末尾 2 行）：
         Error: Unable to find a match: make
         Last metadata expiration check: 0:12:31 ago
[FAIL] 可能原因与处理：
[FAIL]   1) 软件仓库未启用 / 不可达：sudo dnf repolist --all 查看；必要时 sudo dnf config-manager --set-enabled <repo>
[FAIL]   2) 包名不适用于当前系统版本：sudo dnf search <关键字> 确认真实包名后再装
[FAIL]   3) 订阅型 RHEL 未注册：sudo subscription-manager status；注册后 sudo dnf makecache
[FAIL] 手工装好上述包后重新运行同一命令即可，已完成的步骤会自动跳过。
[FAIL] 未安装任何组件、未创建站点、未写入 Nginx / PHP / 数据库配置
```

> 之前这里只输出 `命令失败（退出码 1）：dnf install -y pkgconfig`，真实报错全被吞进日志。现在 `run` / `pkg_install` 都会捕获输出尾部（末尾 12 行）并回显；`die` 拆出 `die_finish`，顺序固定为「失败原因 → 真实输出 → 排查指引 → 日志路径」。

---

## 执行期：进度反馈（安装 / 卸载共用）

编译 Nginx、`dnf install mysql-community-server`、首次初始化数据目录、acme.sh 签发，
这些步骤短则几十秒、长则几分钟，中间**一行输出都没有**。没有反馈时用户只能盯着光标，
分不清「在编译」还是「已经卡死」，于是中途 Ctrl-C，留下装了一半的环境。

因此确认清单后进入两级反馈，命令级再按「真实在做什么」分多种心跳。进度引擎在
`lib/progress.sh`（从 `common.sh` 抽出），安装 / 卸载 / 建站 / HTTPS / 续期 / 备份 /
改密共用同一套：

| 级别 | 显示 | 说明 |
|---|---|---|
| 阶段级 | `[3/7] ██████░░░░░░  32%  组件：MySQL 8.4（仓库安装 + 初始化）（上一步 1m12s）（预计剩余 ~4m10s）` | 总格数在确认清单后按**组件注册表**计算：依赖准备 1 格 + 注册表里每个入选组件 1 格 + 站点 / 证书各 1 格。新增 Node.js / JDK / Maven 后自动多出对应格数，不再改预算。**百分比只算已完成的阶段**，进入第 N 步不会直接跳到 N/N；阶段内再由下面的真实工作量继续推；运行中封顶 99%，收尾才显示 100%。括号里是上一步耗时；已完成 ≥2 步时按均值估算剩余时间 |
| 下载心跳 | `[4/4] ██████████░░░░  87%  正在下载 Nginx  50%  1.2MB/2.3MB  310KB/s  · 4s` | 直接数 `.part` 文件的真实字节；总大小取远端 `Content-Length`，取不到时退化为「已下载 1.2MB」；外层条已在走时不再叠一条内层条 |
| 装包心跳 | `[3/5] ███████░░░░░░░  52%  正在下载 2/4  1m08s  mysql-community-server` | 装包清单取自 `apt-get -s install` 的 `Inst` 行（真实待装总数，不含推荐包），下载总数取 `--print-uris` 的 URI 行数。apt 用 `Get:` / `Unpacking` / `Setting up` 判定阶段；dnf/yum 用 `(n/m):` / `Installing :` / `Cleanup :`。阶段会写进动词：`正在下载`（0–59%）、`正在安装` / `正在配置` / `正在清理`（60–99%），并带上当前包名 |
| 仓库元数据心跳 | `[3/5] ███████░░░░░░░  52%  刷新 MySQL 仓库元数据  · 2m10s  最后输出：...` | 新写第三方仓库后的 `dnf makecache` 首次要拉整套元数据，弱网下能静默几分钟；统一走 `pkg_makecache`（`tail` 心跳 + 120s 超时 / 3 次重试），失败只告警、由调用方决定是否继续 |
| 编译 / 签发心跳 | `[4/4] ████████████░░  91%  正在编译 Nginx  24/31 个目标  · 2m41s  最后输出：objs/ngx_modules.o` | 编译按 `src/**/*.c` 总数与 `objs/**/*.o` 完成数推进；`make` 与 `make install` 拆成两个阶段，复制文件时显示 `正在安装 Nginx（复制文件）`；末行取出前先按 `\r` 拆帧、去掉 TAB / 转义再截断，能看出卡在 configure、make 还是 acme.sh 的哪一步验证 |
| 普通心跳 | `[2/5] ████░░░░░░░░░░  31%  dnf install -y mysql-community-server  · 1m20s` | 没有专门进度来源的命令，至少标出在执行哪条命令、已经跑了多久 |
| 收尾 | `[done] ██████████████████████  100%  7 个阶段全部完成，总用时 6m42s` | 明确「不是卡住，是自己跑完了」，并给出总耗时 |

心跳每秒刷新一次（命令结束立即清除该行并清空进度来源，避免下一条命令显示上一条的旧数据）。
外层条在当前阶段内按真实工作量插值：`已完成阶段基准 + 本阶段跨度 × 阶段内完成度`，例如 4 个阶段里第 3 步下载到一半 → `50% + 25% × 50% ≈ 62%`，而不是一进入第 3 步就报 75%。

### 终端适配（「完美适配」的边界）

1. **宽度自适应**：阶段级普通行走 `_ws_term_width`（`OG_PROGRESS_WIDTH` > `COLUMNS` > `tput cols`）；原地心跳走 `_ws_live_width`，同样按上述顺序取列宽，**拿不到列宽时按 80 列兜底**，上限 100 列并留 1 列余量，正文按显示宽度截断——保证原地刷新永不折行（折行会让 `\r` 只清掉最后一个物理行，屏幕上堆满历史帧）。条宽在 8..22 之间伸缩。
2. **CJK 宽度**：`_ws_display_width` / `_ws_fit` 按「中文 / 全角 2 列、ASCII 1 列」计算，截断不切断 UTF-8 多字节字符，结尾补 `…`；纯 bash 实现，不依赖 python / perl。
3. **颜色与字形降级**：`NO_COLOR`、`TERM=dumb` 时不出 ANSI；`LC_ALL` / `LC_CTYPE` 显式为非 UTF-8（如 `LC_ALL=C`）或 `OG_ASCII_BAR=1` 时条用 `#` / `-`、截断符用 `...`。`LANG` 未设置不触发降级。
4. **心跳不残留**：每次刷新先 `\r\033[K` 清整行再写；有活动心跳时 `log_raw` 会先清行，日志独占一行而不是粘在心跳行尾；ticker 子 shell 在 stderr 已关闭时静默退出；`die` / 取消 / 退出时先收掉心跳行再打印，失败信息不会被 `\r` 覆盖。
5. **透明模式**：`--trace`（`OG_TRACE=1`）时 `_ws_run_capture` 不挂心跳，边跑边把命令 stdout+stderr 实时镜像到终端（不丢行、不写 `\r`），同时完整写日志；失败仍回显末尾 `OG_CMD_TAIL_LINES` 行。
6. **单动作也有反馈**：`vhost` / `https` / `renew` / `backup` / `db-passwd` 也走 `progress_init 1` + 心跳，不再出现「只有安装才有进度条」。
7. `--no-progress`（或 `OG_NO_PROGRESS=1`）可完全关闭进度条与心跳。

约束：

- 进度条与心跳只写 **stderr**，且仅在 stderr 是终端时启用进度条；重定向到文件 / CI 时自动退化为
  `[3/7  43%] 组件：MySQL 8.4` 这样的普通行，日志里不出现 `\r` 与 ANSI 转义。
- 命令本身仍在**前台**执行（stdin、信号、Ctrl-C 行为不变）；心跳只是一个旁挂子 shell，
  收到 `INT/TERM` 或脚本退出时由 trap 收掉，不会留下孤儿进程。
- 卸载复用同一套：每个待删条目 1 格（`停止并删除服务单元` / `删除配置文件` / `打包后删除目录` …），
  外加「清理状态记录」「收尾」两格。

## 执行期：`--dry-run` 的边界

预演只打印「将会做什么」，必须做到**零写入、零联网副作用**。2026-11-10 与 2026-11-11 修掉了多类「假预演」：

| 位置 | 旧行为 | 现状 |
|---|---|---|
| `safe_install` | 先 `mkdir -p` 再判断 dry-run，预演会创建备份 / 配置目录 | dry-run 判定提前，直接打印目标路径后返回 |
| `ws_prepare_runtime_dirs` | 预演仍创建 `/var/log/oneghost`、备份目录、状态目录 | dry-run 不创建任何系统目录，日志写 `mktemp` 临时文件 |
| `nginx_install` | 继续走源码包校验，把尚未下载的包报成「源码包损坏」 | 进入前直接返回，不校验 / 不解包 / 不编译 |
| `php_install` | 仍会配置 sury / remi 仓库、导入 GPG key | 直接返回，只打印版本 / 缓存 / 扩展 |
| `vhost_add` / `mirror_setup_os_repos` | 仍要求 Nginx 二进制、仍改写系统源 | 直接返回，只打印将创建 / 将切换的目标 |
| `ensure_base_deps` | 缺 `curl` / `make` 时 `need_cmd` 直接中止，预演在最小机器上必失败 | dry-run 下缺失命令只 WARN（「实装时会自动补齐」），不中止 |
| `runtime_install` | 无 | 打印将下载的缓存路径、解压目录、`current` 软链、profile.d 环境脚本与 bin 软链，零下载零写入 |

`--dry-run` 仍会走阶段 0 体检与阶段 3 清单，所以能完整验证「选了什么、会装什么」；但不会下载源码包、不访问 CA、不重启服务。内置自检可直接跑 `bash tools/selfcheck.sh`（见 README「一键自检」）。

### 源码编译失败必须回显真实报错

2026-11-10 的真实运行（Debian 13 arm64）里，`./configure` 失败后终端只有一句
`[FAIL] Nginx ./configure 失败，详见 /var/log/oneghost/... 末尾`，用户无法判断是缺库、编译器不可用还是目录不可执行。
同一份日志里的真实原因是 `the HTTP rewrite module requires the PCRE library`——
而依赖自检此前只查 `/usr/include/pcre2.h` 是否存在，头文件在、库链接不到时仍判为「已齐备」。

现在分两层处理：

1. **依赖自检真编译链接**：`pcre2` / `zlib` / `openssl` 用 `cc` 编译一个最小程序并链接
   （`-lpcre2-8` / `-lz` / `-lssl -lcrypto`），与 `./configure` 的探测口径一致。
   失败就判为缺失，重装后仍失败则在 `./configure` 之前中止，回显编译器输出并给出
   `--reinstall` 命令——不再把问题拖到编译阶段。
2. **失败时回显真实输出**：`configure` 与 `make` 的输出同时写日志并捕获末尾 20 行，
   终端直接打印「真实输出（末尾 N 行）」，并额外回显 `objs/autoconf.err`——
   nginx 把每个探测程序的源码、编译命令与链接器报错都记在那里（例如
   `ld: cannot find -lpcre2-8`）。随后给出四类最常见原因：

- C 编译器不可用 / 无法运行（`cc -v`、`gcc -v`）；
- 开发库缺库文件（`zlib1g-dev libssl-dev libpcre2-dev` / RHEL 系 `-devel`）；
- 报错含「requires the PCRE library」：头文件在但链接不到 `-lpcre2-8`，多为 dev 包不完整或装错架构；
- 源码缓存目录挂载了 `noexec`，configure 的测试程序无法执行。

同时 `configure` 显式使用 `cc`，没有 `cc` 别名时回落到 `gcc`，避免仅因编译器入口名不同而白跑一轮。

## 执行期：装数据库前先停旧进程

`dpkg` 解包 MariaDB / MySQL 时，`preinst` 会尝试停掉已有实例；如果旧实例是手工启动的、
或者服务单元名对不上（`Failed to stop mysql.service: Unit mysql.service not loaded`），
`preinst` 直接以 `exitcode 5` 失败，整个安装中止 —— 2026-11-10 线上复现的正是这一幕。

因此服务端包装包之前固定先做一次「停库」：

1. 用 `ps -eo pid=,comm=` 找 `mysqld` / `mariadbd` / `mysqld_safe` / `mariadbd-safe`；没有就直接继续。
2. 有 systemd 时对存在的 `mariadb` / `mysql` 单元 `systemctl stop`，否则 `service … stop`；最多等 10 秒。
3. 服务停了但进程还在，再用 `mysqladmin --protocol=socket shutdown` 优雅关闭，最多等 15 秒。
4. 仍然停不掉就点名 PID，给出手工命令（`systemctl stop` / `mysqladmin shutdown` / `kill`）并中止，
   打印「未做任何安装变更」；**不会** `kill -9`，也不会带着运行中的实例硬解包。
5. 成功停止只动进程，不碰数据目录；后续安装照常进行。

## 执行期：本机已有数据库实例时

安装前先分清「服务端」与「仅客户端」：只有 `mariadb` / `mysql` 客户端二进制不算实例，
不会触发接管逻辑。阶段 0 的「数据库现状」按同一口径展示（本脚本状态记录 → 服务端包 →
服务单元；只有客户端时明确写「只检测到客户端」），阶段 3 清单再标注处置动作，避免
「体检说没装、安装时却说已有实例」。

真正的既有服务端（服务端包或服务单元存在）且状态里没有本脚本的安装标记时，
只做「确保在跑」，不改配置、不碰密码；以下几种情况都只告警、安装继续：

| 情况 | 行为 |
|---|---|
| 既有实例类型与本次选择不同（如本机 MySQL、清单选 MariaDB） | 不启动、不改写，提示改用 `--with <类型>` 或先备份停用 |
| 判断不出实例类型 | 不改动，提示人工确认 |
| 找不到服务单元 | 点名候选单元，跳过启动 |
| 服务启动失败 | 打印 `systemctl status` / `journalctl` 末尾与手工命令，不影响后续 Nginx / PHP / 站点 |

服务单元探测也只认真实存在的单元：候选顺序决定「优先挑哪个」，不再在什么都没探测到时
凭空返回 `mysqld`（线上事故：凭空兜底导致 `systemctl start mysqld` 启动失败，整轮安装中止）。
本脚本亲手安装的新实例启动失败仍视为真实故障并中止，但会先打印 systemd 的真实报错。

### 手装实例：客户端与 socket 都不在默认位置

`/usr/local/mysql` 这类手装实例有两个坑：`sudo` 的 PATH 只有
`/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`，找不到
`/usr/local/mysql/bin` 下的客户端；socket 也常写成
`/usr/local/mysql/data/mysql.sock`，不在三个默认路径里。`db-passwd` 现在会：

- 先在 `/usr/local/mysql/bin`、`/usr/local/mariadb/bin`、`/opt/*/bin` 找
  `mysql` / `mariadb` 与 `mysqladmin` / `mariadb-admin`，再回落 PATH；
- 从 `/etc/my.cnf`、`/etc/mysql/my.cnf` 与各 `*.conf.d` 片段读取 `socket=`，
  就绪探测、socket 登录、改密、读密码策略全部带同一个 `--socket`；
- 服务已经 active 时**只探测、不重启**；连不上会在数秒内打印客户端与 socket 路径后中止，
  不再对健康实例 `restart` 后静默等 120 秒。

阶段 0 的版本探测也优先用 `mysqld` / `mariadbd --version`，避免把发行版附带的
旧客户端版本（例如 MySQL 8.4 主机上的 MariaDB 10.11 客户端）当成服务端版本。

## 执行期：root 密码怎么设（三条策略 + 强制回读验证）

装完 `mysql-community-server` 就 `ALTER USER` 是必然失败的：服务还在初始化数据目录，
MySQL 的 root 此时既没有密码、也没有可用的认证插件状态。顺序固定为
**配置 → 启动 → 等就绪（最多 120s）→ 改密 → 回读验证**，改密本身按三条策略依次尝试：

| 顺序 | 策略 | 适用场景 | 判定依据 |
|---|---|---|---|
| 0 | 现有密码已可用 | 重入、上一轮已完成 | 用目标密码 `SELECT 1` 成功 → 直接返回，**绝不轮换** |
| 1 | socket 免密 | MariaDB `unix_socket`、Debian/Ubuntu MySQL `auth_socket` | `mysql --protocol=socket -uroot` 免密可登录 |
| 2 | 首次安装临时密码 | RHEL 系 MySQL 8.x 首次初始化 | 在 `/var/log/mysqld.log`、`/var/log/mysql/*.log`、`/var/log/mariadb/*.log`、datadir `*.err` 里找 `temporary password`，带 `--connect-expired-password` 登录 |
| 3 | 免密重启兜底 | 临时密码已被消费 / 认证插件异常 / 半初始化数据目录 | 写临时 `skip-grant-tables + skip-networking` → 重启 → `FLUSH PRIVILEGES` + `ALTER USER` → **删掉临时配置** → 重启 |

**改密之前先对齐密码策略**（策略 1/2/3 每次动手前都过一遍，只对齐一次）：

1. 用当前可用的认证方式读 `SHOW VARIABLES LIKE 'validate_password%'`，解析出
   `policy / length / mixed_case_count / number_count / special_char_count`；
   实例没装该组件（MariaDB、手工关掉的 MySQL）时视为无策略，直接放行。
2. 按这些值逐条判定目标密码，不合规时：
   - 凭据文件里已有的密码**此刻能登录** → 沿用它（否则每次重跑都会轮换一次密码）；
   - 否则生成一个满足该策略的随机密码（最多重抽 6 次），并把「原密码不合规、已替换」
     写进凭据文件的 `DB_ROOT_PASSWORD_NOTE`，终端也会再说一遍。
3. 判定结果会带到失败提示里：真失败且输出含 `1819` 时，直接打印
   `SHOW VARIABLES LIKE 'validate_password%'` 与「至少 8 位且含四类字符」的建议，
   而不是笼统一句「未能自动设置」。

约束：

- 策略 3 只对**本次由本脚本安装**的实例开放（`DB_ALLOW_ROOT_RESET=1`）；非本脚本安装的实例
  连试都不试，避免把线上库的密码改掉。
- 临时免密配置（`zz-oneghost-root-reset.cnf`）**必须删掉**：删不掉就 `die` 中止并打印
  `rm -f` + `systemctl restart` 的手工命令 —— 留着一个免密数据库比安装失败严重得多。
- 密码含单引号 / 反斜杠时先做 SQL 转义再拼语句，否则只有一条 `ERROR 1064`，看不出是字符问题。
- 无论走哪条策略，最后都**用新密码真登录一次**；只有登录成功才写 `DB_ROOT_PASSWORD_STATUS=ok`。
- 密码本身只 `printf` 到 stderr（终端），**从不写进日志文件**；凭据文件 `0600`。
- 失败不 `die`：已装好的 Nginx / PHP 不该被一个密码拖下水，但汇总行会亮红并给出三行手工命令。
- **失败时不覆盖还能用的凭据**：如果凭据文件里的旧密码此刻仍能登录，就不写「未生效」的新密码进去 ——
  那等于把唯一可用的凭据也弄丢了；此时只提示「新密码没生效、凭据保持原样」。
- 密码输入（向导与 `--db-root-password -`）逐字符读入、每位回显 `*`：既不泄露内容，
  也能看出输了几位、退格有没有生效（老实现 `read -s` 全程一片空白，只能盲打）。

## 忘记密码 / 需要轮换：`db-passwd`

安装期那套密码逻辑是给「装完立刻设好」用的；密码用久了要轮换、或者压根忘了，
需要一个**不重装、不碰站点**的独立入口：

```bash
sudo bash oneghost db-passwd                        # 交互输入新密码（两次）
sudo bash oneghost db-passwd -y                     # 自动生成 24 位随机密码
sudo bash oneghost db-passwd --db-root-password 'Str0ng!Pass9'
sudo bash oneghost db-passwd --force-reset          # 忘记密码、常规方式连不上时
sudo bash tools/reset-db-password.sh                   # 等价入口
```

流程与安装期共用同一套改密实现，但边界更明确：

| 步骤 | 行为 |
|---|---|
| 识别实例 | 先读脚本的状态记录（`db-mariadb-11.8`），其次看服务端包名，最后看服务单元；只有客户端没有服务端时直接拒绝 |
| 新密码 | 显式参数 > 交互输入 > 非交互（`-y`）自动生成；不走凭据文件里的旧密码（重置的目的就是换掉它）；强度门槛与安装期一致；交互输入不达标或两次不一致时**提示重输，不立刻退出脚本**（与安装期向导一致，连续 3 次才中止） |
| 健康检查 | 改密前先确认实例已启动且可连接；已在运行时**不重启**，避免无谓中断；没起来先启动并等就绪（最多 120s）；启动失败或仍连不上就打印诊断并中止——**不问密码、不做任何改密** |
| 改密 | 依次尝试现有凭据 → socket 免密 → 首次临时密码；成功后**用新密码真登录一次**才认 |
| 收尾 | 更新 `/root/.oneghost_db_credentials`（600）并提示旧密码立即失效；只换密码，**不清匿名用户 / test 库** |
| 兜底 | 常规方式全部失败时，只有显式 `--force-reset` 才允许写 `skip-grant-tables` 临时配置并重启；交互模式还会再确认一次，完成后无论成败都恢复配置并重启 |

`--force-reset` 是唯一会让数据库短暂拒绝网络连接的路径：执行前请避开业务高峰，
并确保知道哪些应用在用 `root`（虽然正常的站点连接应使用独立账号）。
没有该开关时，命令失败只打印原因和下一步命令，不会擅自重启既有实例。

## 执行期：安装完成信息汇总

组件、站点、证书全部走完后，`install` 不再只打印日志与备份路径，而是输出一块
「安装完成」清单（`ws_install_report`，`lib/common.sh`；dry-run 仍走原来的
`ws_summary`，不会冒充安装成功）：

| 区块 | 内容 |
|---|---|
| 组件 | 本次已就绪 / 沿用本机已有的 Nginx、PHP、数据库、PostgreSQL，版本取自真实二进制或状态记录；程序、主配置、站点配置 / 片段、PHP-FPM 服务与 pool 目录、数据库调优配置与数据目录、监听地址。是否「本次已就绪」按脚本状态标记判断，二进制存在但没有标记的按「沿用本机已有」展示 |
| 站点 | 访问地址（HTTP / HTTPS）与根目录、Nginx 配置文件、证书与私钥路径、自动续期任务；未建站点时给创建命令 |
| root 账号 | 账号、密码、凭据文件（600）、连接方式；密码**只 printf 到终端，不经过任何 `log_*`**，因此不会进日志文件 |
| 目录 | 站点根、脚本日志、配置备份、状态目录、SSL 目录，以及本次日志与备份清单 |
| 常用命令 / 下一步 | `status`、`nginx -t`、`db-passwd`、`renew`；放置网站文件、DNS 指向、改配置后的校验顺序 |

如实标注的边界：

- 凭据文件 `STATUS` 不是 `ok` 时，**不打印一个不能用的密码**，只提示未生效并给出重跑命令；
- 检测到数据库服务端但凭据文件不存在（别人装的实例）时，明确写「未由本脚本管理，密码未改动」；
- 组件不在本次清单里但本机已存在时，标注「沿用本机已有」，不冒充本次安装；
- 未安装数据库时，不出现 root 账号与 `db-passwd` 命令。

## 执行期：站点伪静态（PHP）

伪静态规则是 `location /` 里的一条转发指令，做成**独立片段**而不是写死进 vhost：

| 档位 | 片段内容 | 适用 |
|---|---|---|
| `wordpress`（默认） | `try_files $uri $uri/ /index.php?$query_string;` | WordPress / Laravel 常规前端控制器 |
| `thinkphp` | `if (!-e $request_filename) { rewrite ^(.*)$ /index.php?s=$1 last; }` | ThinkPHP 的 `index.php?s=` 路由 |
| `laravel` | 同 `wordpress` | 站点根目录指向项目的 `public/` |
| `none` | `try_files $uri $uri/ =404;` | 不做前端控制器回退，只返回真实文件 |

- 片段写在 `${NGINX_SNIPPET_DIR}/rewrite-<fd>.conf`（带托管标记），vhost 只 `include` 它；
- 档位记录在状态 `vhost-<fd>-rewrite`，**开 HTTPS 重建 vhost 时只引用已有片段**，不会把 ThinkPHP 改回默认；重跑 `vhost` 不传 `--rewrite` 也沿用已记录档位；
- 纯静态站点固定 `=404`，向导不追问、命令行 `--no-php` 配非 `none` 档位直接报错；
- 老站点没有状态记录时，优先沿用 vhost 里已有的 `rewrite-*.conf` include，再退回通用 `try_files`；
- 卸载站点时连同托管片段一起清理。自定义框架规则可手工改该片段（去掉首行托管标记后不再被覆盖）。

## 执行期：证书这一步失败时不许动站点

HTTPS 是整条链里**唯一依赖外部条件**（DNS 指向、80 可达、CA 限流）的步骤，
失败是常态而不是异常。它必须满足两条硬约束：

1. **失败即停，不降级继续**。签发 / 部署失败后不能接着渲染 443 配置——
   拿不到证书时渲染出来的就是 `ssl_certificate ;`，`nginx -t` 报的是
   `invalid number of arguments`，真因（签发失败）反而被盖掉；更糟的是
   80→443 跳转会被一起写进去，把本来还能用的 HTTP 站点也打挂。
2. **失败不写盘**。证书没下来就一行配置都不改，原 vhost 原样保留，
   用户至少还能通过 HTTP 访问；重跑只补证书这一步。

实现上的坑（线上踩过）：`primary=$(https_issue ...)` 这种「命令替换取返回值」的写法，
`die` 里的 `exit` 只退出子 shell，主流程拿到空字符串继续往下跑，于是出现了
「先报签发失败 → 又报部署失败 → 照样生成 443 站点 → nginx -t 炸」的连环日志。
现在结果一律走全局变量：

| 函数 | 结果变量 | 失败行为 |
|---|---|---|
| `https_issue` | `HTTPS_PRIMARY` | `die`（退出码 1） |
| `https_deploy_cert` | `HTTPS_CERT` | `die`；主域名为空时提前拦截 |

渲染前还有一层兜底：`https_render_vhost` 在动手写文件之前检查证书 / 私钥
**非空且文件存在**，否则直接 `die`。三道闸门任意一道命中，都不会产生坏配置。

顺带一个降低失败率的改动：加 `-d www.example.com` 之前先探一次解析，
www 记录不存在就只签主域名（CA 对每个 `-d` 单独做 HTTP-01，缺一条就整单失败，
而 www 通常只是可选别名）。`--no-www` 可显式跳过。

`--dry-run` 下整段 HTTPS 直接跳过，只打印「将会做什么」，不访问 CA、不写配置。

## 执行期：Nginx 配置校验与启动顺序

2026-11-10 之前的顺序是「先 `systemctl restart`，再 `nginx -t`」——配置有问题时，用户看到的只有 systemd 的 `Job for nginx.service failed because the control process exited with error code`，真正的原因（哪个 `include` 找不到文件）被吞进 journal。现在固定为：

| 顺序 | 动作 | 失败时 |
|---|---|---|
| 1 | 写入主配置 / 片段 / systemd 单元 / logrotate | `die`，按阶段回滚 |
| 2 | 主配置目录的标准文件就位（`mime.types` 等从 `$NGINX_PREFIX/conf` 补齐） | 缺 `mime.types` 直接 `die`，并给出「路径填错 / Nginx 未编译」两种可能 |
| 3 | `nginx -t -c $NGINX_CONF` | 打印 `nginx -t` 真实输出 → 回滚本次写入 → `die`，服务不动 |
| 4 | 端口 80/443 占用者核查（`ss -ltnp` → PID + 进程名 + `readlink /proc/PID/exe`） | 占用者不是本脚本的 nginx → 回滚 → `die`，提示停谁 |
| 5 | `systemctl enable` + `start/restart` | 采集诊断（`nginx -t`、端口、`journalctl -u nginx`、`systemctl status`、`error.log` 尾部）→ 回滚 → `die` |

回滚只回滚本次写入的文件（`rollback_since $mark`），更早完成的组件不受影响；已存在的服务保持原状。

日志轮转也不再写死 `/var/log/nginx` 与 `www`，改为按 `NGINX_LOG_DIR` / `RUN_USER:RUN_GROUP` 渲染（`templates/nginx-logrotate.tpl`），否则自定义日志目录后轮转脚本每天报「no such file」。

临时文件目录（`client_body_temp_path` / `proxy_temp_path` / `fastcgi_temp_path` / `uwsgi_temp_path` / `scgi_temp_path`）固定渲染为 `/var/lib/nginx/*`，并在写主配置前 `install -d` 预创建（父目录 0755、子目录 0700、属主 `$RUN_USER`）。这不是洁癖：托管 unit 带 `ProtectSystem=full`，`/usr`（含默认前缀 `/usr/local/nginx`）只读，而源码编译的默认临时目录正是 `$NGINX_PREFIX/*_temp`——沿用默认值会让大上传 / 大 PHP 响应（超过 `fastcgi_buffers` 16×16k）在运行期以 `EROFS` 返回 500，安装期的 `nginx -t` 却因为目录已被 root 建好而全绿。`health` 也新增了对应检查，按主配置里的 `*_temp_path` 核对「存在 / 不在只读系统目录 / 属主与写权限」。安装时还会在 `$NGINX_PREFIX` 下补建 `client_body_temp` 等旧目录：历史上用户可能给 unit 加过 `ReadWritePaths=/usr/local/nginx/client_body_temp`，systemd 要求该路径存在，否则启动会报 `226/NAMESPACE`；nginx 本身已不再使用这些目录。

日志保留期同样可配置，不再写死在模板里：`LOG_KEEP_DAYS`（脚本日志、托管任务日志、PHP-FPM、DB 慢日志，单位天）与 `NGINX_LOG_KEEP_DAYS`（Nginx 日志，单位天），默认 `auto` 维持 30 天 / 8 周 / 14 天。模板同时渲染 `rotate`（份数）与 `maxage`（按天硬删）——只写 `rotate` 时，logrotate 没按天跑就会变成「保留 N 份而不是 N 天」；按周轮转的组用 `ceil(天数/7)` 折算份数。`oneghost config check` 会拒绝非 `auto`、非 1-3650 的值，改动在重跑 `install` / `refresh` 时生效。

journald 也纳入了系统基线：默认写 `/etc/systemd/journald.conf.d/99-oneghost.conf`（`SystemMaxUse=500M`），改完 `systemctl reload systemd-journald` 并 `journalctl --vacuum-size` 一次；`JOURNAL_MAX_USE=none` 会删除托管 drop-in，恢复发行版默认。`health` 新增「日志轮转」检查：托管规则存在但没装 `logrotate`、或状态文件显示上次运行超过 48 小时，都会告警——规则写进去不等于会执行，精简镜像里这是真实故障。

---

## 取消操作矩阵

| 场景 | 入口 | 结果 |
|---|---|---|
| 主菜单动作选择 | `q` | 零变更退出 130 |
| 阶段 0 报告后（安装 / 升级路径） | 输入 `q`；有提醒时输入 `n`（回车默认继续） | 零变更退出 130 |
| 首屏部署方式 | `q` | 零变更退出 130 |
| 快速部署：网络 / 域名 / HTTPS / 邮箱 | `q` | 零变更退出 130 |
| 快速部署：域名提示 | 留空 / `s` / `skip` | 只装组件、不建站；继续进入阶段 3 |
| 阶段 1 任意提示 | `q` | 零变更退出 130 |
| 阶段 2 任意提示 | `q` | 零变更退出 130 |
| 阶段 2 域名提示 | `s` | 只跳过站点/HTTPS（继续向导） |
| 阶段 3 | `n` / `q` / 回车 | 零变更退出 130 |
| 任意阶段 | `Ctrl-C` | trap → 统一取消出口，退出 130 |
| 前置条件不满足 | 自动 | 退出 3，不进入阶段 1/2 |
| 子对话框反复无效 | 自动 | 退出 2，零变更 |
| 普通用户跑安装动作 | 自动 | 退出 1，给出可直接复制的 `sudo bash ...` |

统一取消文案：

```
[CANCEL] 操作已取消，脚本已退出（退出码 130）。
[CANCEL] 未创建运行时目录、未安装任何组件、未修改任何系统配置，系统保持原样。
[CANCEL] 需要继续时重新运行同一命令即可，已确认过的选择不会被写入磁盘。
```

> 实现细节：`ask` / `menu_pick` 常被 `$(...)` 调用，子 shell 里的 `exit` 只结束子 shell。因此 `ws_cancel` 在子 shell 中会向顶层 shell 发 `USR1`（顶层 trap 只做 `exit 130`），保证「输入 q」在任何提示处都能真正终止整个脚本，而不是拿着空结果继续往下走。

---

## 命令行模式的差异

`status` / `check` 为严格只读：不创建日志 / 备份 / 状态目录（日志写临时文件），`auto` 镜像档位也不做上游探测、不写缓存；`status` 会如实区分「本脚本安装/接管」与「本机既有实例（未改动其配置与密码）」，不会把既有实例误报成「密码未生效，重跑 install 可补齐」。

命令行 `install --with ...` / `vhost` / `https` / `renew` / `backup` / `mirror` / `check`：

- 阶段 0 仍**必须执行**，模式为 `quiet`：打印同样的体检报告并做硬性判定，但不额外暂停；最后的 `确认开始执行？` 仍是取消入口。
- 不做阶段 1 / 2 的交互；路径与组件完全由 `--config` 和命令行参数决定。
- `check` 与 `mirror --mirror-check` 是只读动作：`check` 跳过软件源改写与依赖安装，`preflight` 无需 root。
- `status` 不跑阶段 0 判定（纯展示），但仍会采集基础信息。

---

## 数据库跨大版本升级流程（`db-upgrade`）

`upgrade` 只做同分支补丁；跨版本线（MySQL 8.4→9.7、MariaDB 12.3→13.x）必须显式走 `db-upgrade`，因为它会停库、替换软件包并升级数据字典，和补丁升级的风险等级不同。

```
db-upgrade --db-version <目标>
  → 预检（只读）
       ├─ 服务端存在 / 类型可识别（--db 传入时校验一致）
       ├─ 当前版本 → 目标版本必须更高且在版本清单内
       ├─ MariaDB 默认只允许下一个大版本（跳版需 --force）
       ├─ 实例由本脚本托管（没有状态记录时需 --force，避免接管手装库）
       └─ 用现有凭据或 socket 真登录一次（凭据失效立即中止）
  → DRY_RUN 到此为止；交互模式打印计划并要求输入 yes（-y 不够）
  → 配置备份
  → 全库逻辑备份到 <时间戳>/db-pre-upgrade/ + gzip -t 校验（失败即中止，未停服）
  → 停库
  → 强制切到目标分支的脚本托管仓库（DB_REPO_FORCE_VERSION=1，仅本次生效）
  → RHEL 系 MariaDB：先移除旧服务端包（数据目录与配置保留；RPM 的 %prein 拒绝跨大版本原地升级）
  → 安装目标服务端包 → 校验二进制分支
  → 启动 + 等待就绪 + 登录回读
  → MariaDB 执行 mariadb-upgrade 更新系统表
  → 状态迁移：删旧分支标记，写 db-<类型>-<目标> / -pkg / -unit
```

边界与失败处理：

- 目标版本不能低于当前版本，MySQL ↔ MariaDB 切换不支持；MariaDB 官方建议逐个大版本升级，默认强制该规则，`--force` 只是跳过检查，不改变风险。
- 数据字典升级不可逆：**不会自动降级**。升级失败时服务保持停止，终端给出备份路径和恢复命令；恢复是「用备份导入新实例」，不是把旧二进制装回去。
- `--dry-run` 零写入，也不会调用 dump；备份失败发生在停服之前，数据库保持原状。
- 备份是强制项，不受 `DB_BACKUP_BEFORE_UPGRADE` 影响；需要数据库正在运行且本机有 `mariadb-dump` / `mysqldump`。

---

## 方案自更新流程（`self-update` / `refresh`）

`upgrade` 升级组件，`self-update` 升级脚本自身（代码、模板、文档），两者分开执行、互不替代。

```
self-update（默认）
  └─ 只读检查：git fetch → 当前/远端版本 → ahead/behind → 新提交 → 待迁移 schema → 工作区改动
       ├─ 非 git 目录（离线包）→ 提示解压新版后执行 refresh，直接返回
       ├─ 已最新 / 本地领先 → 结束，不写系统
       ├─ 分叉 / 工作区脏 → 打印原因与处理方式，拒绝自动更新
       └─ 可更新 → 打印下一步命令（self-update -y）

self-update -y / --apply
  → 重新检查 → 工作区脏则中止 → 分叉则中止 → DRY_RUN 则到此为止
  → 确认（-y 跳过）→ flock 防并发
  → [--backup-db] 数据库逻辑备份
  → 配置备份（600，versions/runtimes/mirrors/notify/local 及其 .local）
  → 当前代码快照（git archive，600）
  → git merge --ff-only
  → 记录 self-update-prev / snapshot / config-backup / from / to / at
  → 用新代码启动子进程执行 refresh
       ├─ schema 增量迁移（$STATE_DIR/state/schema_version）
       ├─ Nginx 主配置 / snippets / systemd / 日志轮转
       ├─ PHP ini + 各分支 FPM 单元
       ├─ 防火墙 / SELinux 适配
       └─ 证书续期计划（存在证书元数据时）
```

边界：`refresh` **不安装组件、不改软件源、默认不重写站点 vhost、不覆盖用户手写文件**；`refresh --vhosts` 只重建首行带托管标记的 vhost，用户自建/已去掉标记的配置不动。Nginx 主配置校验失败时按本次备份回滚，不会留下“新主配置 + 旧 vhost”。没有检测到任何托管组件时只告警。代码更新成功但 `refresh` 失败时，终端直接给出重跑 `refresh` 或 `--rollback` 的命令。

Git 身份：以 root 运行（`sudo bash oneghost self-update`）时，`fetch` / `merge` / `reset` 自动通过 `runuser`（或 `sudo -u`）切换到仓库属主身份，使用该用户的 SSH key 与 git 配置；避免 root 没有私钥导致 fetch 失败，也避免工作区文件变成 root 属主。`git archive` 仍在 root 身份下写入备份目录。

`self-update --rollback` 只对**本命令执行过**的更新有效：要求状态目录里记录了 `self-update-prev`、工作区干净、目标提交仍存在；`git reset --hard` 到该提交后再用回退后的代码执行 `refresh`。

配置覆盖层：`config/local.conf` 与本机配置副本不随代码更新；加载顺序为默认值 → `versions.conf` → `runtimes.conf` → `mirrors.conf` → `notify.conf` → `local.conf` → `--set`。

站点重跑：已开 HTTPS 的托管站点再次执行 `vhost --domain` 时，从 `$STATE_DIR/certs/<域名>` 读取证书路径，按新参数重建 80→443 配置（不重签）；证书文件缺失时拒绝执行，避免 HTTP 配置覆盖掉 443。

---

## 卸载流程（`uninstall` 动作，独立的 3 步）

安装讲究「确认前零变更」，卸载讲究「只删自己写的东西」。两者共用同一套路径变量与状态目录，但流程分开，避免把破坏性动作混进安装向导。

| 阶段 | 内容 | 确认 / 取消方式 |
|---|---|---|
| U1 清点 | 只读扫描：Nginx 版本与二进制、PHP 各版本 FPM、数据库 unit、PostgreSQL 集群 / 服务、站点列表、证书列表、日志/备份目录 | 无需确认，`q` 取消 |
| U2 选范围 | `a` 全部组件（数据默认保留）/ `1` Nginx / `2` PHP / `3` 数据库 / `4` 全部站点 / `5` 仅证书 / `6` 运行时（**子菜单**：Node.js / JDK / Maven 可单独选，也可整组）/ `7` Redis / `8` Composer / `9` fail2ban / `10` Memcached / `11` PostgreSQL / `p` 附加选项（删站点目录、删数据库数据、保留软件包、删日志备份、删 acme.sh）/ `b` 返回主菜单 | 再次输入同一序号=取消该项；只选一项即只卸该组件；`a` 直接全选并生成清单；`b` 清空选择并返回主菜单（零变更）；`d` 生成清单；`q` 取消（零变更） |
| U3 复核 | 分三区展示：**将停止并禁用的服务** / **将删除的文件与目录**（`[配置]` `[目录]` `[数据]` 标注）/ **将卸载的软件包**，外加**将保留**区块 | 输入 `yes` 执行；其他任意键取消 |

**判定规则（决定一项东西删还是留）**

| 对象 | 判据 | 未命中时 |
|---|---|---|
| 配置文件 | 首行含 `Managed by oneghost` | 视为用户资产，进「将保留」并说明原因 |
| Nginx 编译目录 | `$NGINX_PREFIX` 下存在 `sbin/nginx` 或 `conf/` | 不动 |
| Nginx 二进制 | `$NGINX_BIN` 存在且不被任何软件包拥有（`dpkg -S` / `rpm -qf`） | 软件包提供时保留并说明；源码编译到 `--sbin-path` 的一并删除 |
| 站点根目录 | 状态文件 `vhost-<fd>-root`；且不等于 `WEB_ROOT_BASE` / `ACME_WEBROOT` | 默认保留；`--purge-sites` 才删 |
| 伪静态片段 | `${NGINX_SNIPPET_DIR}/rewrite-<fd>.conf` 且带托管标记 | 删站点时一并删除，同时清掉 `vhost-<fd>-rewrite` 状态；无托管标记的片段视为用户资产保留 |
| 数据库 / PHP 归属 | 状态记录 `db-<type>-<ver>`、`db-<type>-unit`、`php-<ver>`、`php-<ver>-pkgs` | **没有记录 = 本机既有 / 手工安装**：整段跳过，不停服务、不卸包、不删数据，清单里点名说明 |
| 运行时归属 | `state/runtime-<id>-*` 且 `${RUNTIME_PREFIX}/<id>/current/.oneghost-version` 存在 | 非托管（用户自己解压的 `/usr/local/node` 等）：保留目录 / 环境脚本 / 软链；同名无托管标记的 profile.d 文件也不删 |
| Redis 归属 | `state/redis-pkg` / `state/redis-<ver>` 存在 | 非托管：不停服务、不卸包；配置 `/etc/redis/redis.conf` 与 `/var/lib/redis` 默认保留 |
| Memcached 归属 | `state/memcached-*` 存在或托管 drop-in 路径吻合 | 非托管：不停服务、不卸包；`/etc/memcached.conf`、`/etc/sysconfig/memcached` 与用户其它 drop-in 保留 |
| PostgreSQL 归属 | `state/postgresql-*` 存在（尤其 `postgresql-pkg`）且服务端仍在；配置为 `auto` 时按 `postgresql-major` 识别显式大版本 | 非托管：不停服务、不卸包；发行版 `postgresql.conf` / `pg_hba.conf` / `postgresql.auto.conf` 保留；数据目录默认保留，`--purge-data` 也只删本脚本安装且含 `PG_VERSION` 的目录；只清理状态记录且带托管标记的 PGDG 源文件 / 公钥 |
| 数据库 datadir | `my.cnf` 里的 `datadir`，否则 `/var/lib/mysql`、`/var/lib/mariadb`；且必须是本脚本装过的实例 | 默认保留；`--purge-data` 也只删本脚本装过的数据目录 |
| 软件包 | 安装时记录在 `state/php-<ver>-pkgs`、`state/db-<type>-<ver>-pkg`；兼容旧状态里的逗号分隔清单 | 无记录时不动软件包（只删脚本托管配置），避免误删用户自己装的 PHP / 数据库 |
| PHP apt 源 / 公钥 | `oneghost-php.list` 带托管标记；公钥有 `state/php-sury-keyring` 记录 | 源文件按标记删；公钥无导入记录时保留（可能是你自建的 sury 源） |
| 续期定时器 | 现有证书状态文件减去本次要删的证书，仍有剩余就留 | 证书全清后移除 `oneghost-renew.timer` / `/etc/cron.d/oneghost-renew` |

**执行顺序**：`--purge-all` 时先还原镜像加速改写的系统软件源 → 摘 acme.sh 续期表 → 停服务并删单元 → 删文件（先备份）→ 删目录（先打包）→ 卸载软件包 → 清状态记录 → 删日志 / 备份 / 状态 / 源码缓存（`[数据]`，放最后，避免后续输出无处落盘）→ `daemon-reload` → 若只删站点而 Nginx 还在，`nginx -t` 通过后 reload。

**异常处理**：单步失败不中断其余步骤，最后在「卸载结果」里列出未成功的条目；删包失败会回显 dnf/apt 真实输出并提示可能是依赖关系。路径护栏命中时直接拒绝该条并记入失败清单，不会退化成对父目录递归删除。

**安全阈值**：路径必须是绝对路径、不含 `..` / 空白、不在禁止清单（`/`、`/usr/local`、`/etc/nginx`、`/var/lib` …）内、目录层级 ≥ 2 级；含 `--purge-*` 时即使 `-y` 也要现场输入 `yes`，要静默跳过必须同时给 `--force`。

**一键清空**：`uninstall --purge-all` 等价于 `--with all` + `--purge-sites --purge-data --purge-acme --purge-backup`，并额外删除源码缓存、脚本状态目录、数据库凭据文件与 `*.oneghost-orig`（删前先还原系统软件源）；它不能与 `--with` / `--domain` / `--keep-packages` 同用，执行前仍会渲染完整清单并要求输入 `yes`。

**`--all` 是 `--with all` 的别名**：参数解析阶段 `OPT[all]` 会被拼进范围字符串，不再落回交互向导——线上「有时能卸、有时不能」就是这个静默忽略造成的。

### 卸载不干净的四个根因（2026-11-10，Debian 13 真机）

同一份日志里 `uninstall --all` 弹交互向导、Nginx 每次都被判定「没有可删除的内容」、PHP 卸完 `status` 仍显示 PHP-FPM 8.4：

| 现象 | 根因 | 修法 |
|---|---|---|
| `uninstall --all` 进向导 | `OPT[all]` 只在解析时置位，`un_init_from_cli` 只读 `--with` | `flag all` 时把 `all` 拼进范围；与 `--purge-all` 同用时把 `all` 视为无冲突 |
| Nginx 卸不掉 | 编译用 `--sbin-path="$NGINX_BIN"`（默认 `/usr/sbin/nginx`），卸载只删 `$NGINX_PREFIX`；`nginx-<ver>` 状态也没清 | 二进制不在包所有权内就按文件删；同时清理 `state/nginx-*` |
| PHP 包卸了但 `/etc/php` 还在 | `apt-get remove` 保留 conffiles，`php_fpm_present` 只看目录 | PHP scope 改走 `apt-get purge`；`oneghost-php.list` 从 db scope 挪回 php scope，公钥按导入记录删 |
| 数据库「软件包未安装，跳过」 | 无状态记录时盲猜 `mysql-community-server`，Debian 上实际是 `mysql-server` / `default-mysql-server` | 按候选清单探测实际已安装的包再卸 |
| 卸完 `status` 仍显示镜像加速 | 镜像档位与 `.oneghost-orig` 留在系统源里 | `--purge-all` 先 `mirror_restore_all` 再删副本；连同状态目录与凭据一起清 |

另外修正了清点页 `systemctl is-active` 的 `inactive\n?` 拼接：它先打印状态再以非 0 退出，`$(... || printf '?')` 会把两行都收进来，现在改为直接取输出。

### 卸载也是「先探测再用」：`PKG_MGR` 必须就位

线上（2026-11-10，Anolis 8.10）执行 `sudo bash oneghost uninstall --with all --purge-sites --purge-data`，
刚打出启动信息就退出：

```
lib/common.sh: line 371: PKG_MGR: unbound variable
```

`PKG_MGR` / `OS_*` 只在 `detect_os()` 里赋值。`install`、`vhost`、`https`、`menu` 都会先经
`check_prerequisites → detect_os` 走一遍，所以从没暴露；`uninstall`（以及 `status`、`backup`）直接进自己的流程，
第一次 `pkg_installed` 就撞上 `set -u`。

修法不是「在 `do_uninstall` 里补一句 `detect_os`」——那样只是把同一个坑留给下一个动作。三层一起收口：

| 层 | 做法 |
|---|---|
| 变量 | `PKG_MGR` / `OS_ID` / `OS_VERSION_ID` / `OS_CODENAME` / `OS_MAJOR` / `OS_LIKE` / `OS_FAMILY` 在公共库里有空字符串默认值，永远不存在「未定义」 |
| 函数 | `ensure_os()` 惰性探测：包相关函数（`pkg_installed` / `pkg_available` / `pkg_candidates` / `pkg_install*` / `_ws_dep_spec`）各自先自愈，探测不到包管理器就降级为「当作没装」，**不 die** |
| 入口 | 参数解析完、动作分发前统一 `ensure_os`，任何动作进来时变量都是齐的；之后 `detect_os` 仍会把结果覆盖成精确值 |

配套规矩：**可能为空的全局量一律写成 `${VAR:-}`**，`case $VAR in` 这种写法在 `set -u` 下等于埋雷；
测试也不要整体桩掉 `pkg_installed` —— 老测试正是把这条路桩没了，才让线上第一次真调用就崩。

---

## 验证记录（2026-11-11）

> **本节是历史快照，不是当前状态。** 每一条记录的是当时那次验证的数字，
> 测试数量与断言数一路在涨（从 15 个脚本 / 630 项断言到今天的 68 个 / 4981 项）。
> 想知道现在的基线，只看下方「当前全量」那一条，或直接跑 `bash tools/selfcheck.sh`。
>
> 历史条目（2026-11-10，15 个离线脚本 / 630 项断言）保留在下方；2026-11-11 增补了
> 进度引擎、组件注册表与运行时、config 子命令、审计卫生四层测试；2026-11-12 增补
> 站点伪静态；2026-11-13 增补 acme.sh 供应链、PHP 自定义 ini 位置与站点伪静态自定义规则，
> 并修复测试环境隔离，全量自检 49 个文件 / 26 个离线脚本 / 1553 项断言全部通过；
> 2026-11-13 晚重构心跳为单行阶段化显示，并给生成文件的中文注释补 vim 编码提示。

- 全量 `bash -n`（主入口 + 全部 `lib/*.sh` + `tools/*.sh`）、`--help`、`--list-versions` 通过。
- `bash oneghost preflight` 在 Windows 开发机上按预期阻断（缺 `/etc/os-release` 与包管理器），退出码 3，输出原因/影响/建议。
- 离线驱动模拟合规 Debian 12 / x86_64 主机，覆盖：阶段 0 阻断（i686 → 不进入阶段 1）、完整全套选择、数据库灰显拒绝 + `7` 解锁改选、`u` 撤销 / `c` 清空、阶段 1 逐项改路径、`q`/`n` 取消（各阶段均零安装）、阶段 3 `e` 返回修改后重新出清单、`-y` 非交互默认组合。
- 依赖层用桩程序模拟 RHEL（`dnf` + `rpm`）验证（`tests/test-deps-offline.sh`，22 项断言）：`pkgconfig` 经 `--whatprovides` 判为已装、`pcre2-devel` 缺失自动回落 `pcre-devel`、必需依赖失败带真实输出中止（exit 1）、可选依赖失败仅 WARN（exit 0）、`pkg_install` 严格失败回显报错；逗号分隔的组件清单（向导写入的 `OPT[components]` 与 `--with nginx,php`）同样会触发编译档，装齐 `pcre-devel` / `zlib-devel` / `ssl-devel`。
- MySQL/MariaDB 仓库层（`tests/test-db-repo-offline.sh`，122 项断言）：镜像有目录但缺该版本 repodata → 回落官方；脚本托管文件指向旧版本 → 备份重写；用户自建 repo → 不覆盖且 `DB_REPO_SOURCE` 标记为用户自建；MariaDB 新版 `dlm.mariadb.com/repo/mariadb-server/<ver>/repo/<dist>` 与两种旧写法都改写成 `<mirror>/<ver>/<dist>` 且带托管标记；RHEL 的 `dlm.../<ver>/yum/rhel/<el>/<arch>` 改写成 `<mirror>/mariadb/yum/<ver>/rhel/<el>/<arch>`（真实踩坑：旧代码只替换 yum.mariadb.org，12.3 repo_setup 仍走官方 dlm，dnf 卡 10 分钟以上）；**发行版归类**：deb 系按 `debian` / `ubuntu` 分别拼 `<ver>/<distro> <codename> main`（Ubuntu 衍生版用 `UBUNTU_CODENAME`），RHEL 系把发行版版本映射成 EL 主版本（openEuler 22.03 → EL8、Anolis 23 / openEuler 24.03 → EL9 并留 EL8 兜底；RHEL 7 / Fedora 40 不猜，openEuler 不会拼出 `rhel/22`）；**RHEL 系（Anolis / OpenEuler 等）不再运行 `mariadb_repo_setup`，改为探测 repodata 后直接写 yum 源**（镜像优先、`dlm` 官方兜底、带 `module_hotfixes=1` 与本地公钥）；RHEL 失败提示按 EL/架构列出可用版本且不再出现 `Debian n/a`；dnf 下包名优先 `MariaDB-server`；MySQL yum 源在配置时自动校验本地公钥是否过期 / 是否 MySQL 签名密钥，失效时从镜像或官方目录索引按年份选最新的有效公钥（索引不可读时按年份探测），存成不带年份的本地文件并用 `file://` 引用；导入前清掉 rpmdb 旧条目，避免续期自签名被当成「已安装」；公钥全不可达时回落官方地址并告警；已有 MariaDB 源在重跑时也会补一次镜像改写；官方仓库不支持当前发行版时点名版本并列出本系统可用版本与 apt 候选；MySQL apt 源组件为 `mysql-<ver>-lts`（不是 `-community`）；arm64 上官方 apt 源无包 → 提前拦截并建议 MariaDB，用户自建源不拦不改；出厂 `nginx.conf`（与 `.default` 一致）→ 走替换分支；vhost 模板按自定义片段目录渲染且无残留占位符。
- 阶段 1 路径校验（`tests/test-cfg-validate-offline.sh`，20 项断言）：目录填进「文件」项被拒、非 `.conf` 被拒、主配置放在安装前缀根下 / 与站点目录同目录被判冲突、两个配置项同值被判冲突、`/usr/localcal` 这类手误被识别为可疑、`conf`/`conf.d` 不误报。
- 安装期顺序契约（`tests/test-nginx-start-order-offline.sh`，21 项断言）：`nginx -t` 失败 → 不起服务 + 回滚 + 打印真实报错；端口被外部进程占用 → 不起服务 + 回滚；端口被本脚本 nginx 占用（重启场景）→ 正常启动；启动失败 → 打印诊断 + 回滚。
- 卸载层（`tests/test-uninstall-plan-offline.sh`，75 项断言）：`/`、`/usr/local`、`/etc/nginx`、`/var/lib`、含 `..`、相对路径、带空格路径全部拒绝；托管配置删 / 无标记配置留；站点目录默认保留、`--purge-sites` 才删、记录异常（等于基址）拒绝删；证书目录 + acme 续期表同步摘除；仍有其他证书时保留续期定时器、全清后移除；同一路径被多 scope 命中只登记一次；`--sbin-path` 落在 prefix 外的 Nginx 二进制按文件删且软件包提供时保留、`nginx-<ver>` 状态一并清；PHP 包走 `purge`、托管源文件与有导入记录的公钥进 php scope；数据库无记录时按已安装包探测；`--purge-all` 收走凭据文件、`*.oneghost-orig`、状态目录与源码缓存。
- 数据库单元层（`tests/test-db-unit-offline.sh`，162 项断言）：`text_has` 在长文本里不被 SIGPIPE 误判；单元探测按安装类型排候选（mysql → `mysqld`/`mysql`/`mariadb`）、只有 mariadb 时才回落 mariadb、什么都没探测到时返回空而不是凭空造 `mysqld`；`systemctl` 输出里能定位 `mysqld.service`；既有实例类型不符 / 无服务单元 / 启动失败 / 判断不出类型都只告警并继续安装，不去动别人的实例；凭据读取；重入时已有密码能登录则保持不变、失效时才重新生成并记 STATUS；`启动 → 等就绪（60s）→ 设密码` 的顺序；单元缺失时点名候选并中止、不去启动猜出来的单元；服务端存在必须看包或二进制（只有残留单元不算）；非空残留数据目录可识别、空目录与有服务端二进制时不算，安装前会中止保护数据；进度条格数 / 百分比 / 时长格式化 / 无总格数时退化 / 上一步耗时 / 下载进度（百分比 + 字节 + 速度、无总大小时只报已下载）/ 装包进度按已装数量推进 / apt 真实待装清单与待下包数 / 外层条按下载字节与编译目标数插值且封顶 99% / 编译日志末行 / 命令结束后清空实时进度来源；安装前识别并停止残留 `mysqld` / `mariadbd`，停不掉时点名 PID 中止且不改系统；systemd 惰性探测在未走 `check_prerequisites` 的动作里也能正确判断并缓存结果；手装实例的客户端从 `/usr/local/mysql/bin` 这类目录解析、socket / datadir 从 `my.cnf` 读取并带进 ping / 登录 / 临时密码搜索；服务已 active 时连不上只做快速探测与诊断、绝不重启，未运行时才启动一次。
- root 密码层（`tests/test-db-root-password-offline.sh`，138 项断言）：SQL 转义（单引号 / 反斜杠 / 混合）、随机密码长度与字符集、手动密码门槛（空 / 7 位 / 含换行）、auto/manual/config 三种策略落法、清单只显示位数不回显明文、密码来源三层优先、三条改密策略各自生效、兜底只对新装实例开放且临时配置必删、全失败返回 1 不 die、计划阶段拦下空值/过短、收尾结论两种状态、密码不写进日志、dry-run 不落盘；重置动作的密码来源（显式 / 交互两次确认 / `-y` 随机、不沿用旧凭据）、弱密码或不一致时提示重输而不立刻退出（连续 3 次才中止）、改密前健康检查（已就绪不动 / 未就绪先启动 / 启动失败或连不上则中止且不改密）、实例类型与版本识别（残留单元不算服务端，服务端二进制存在才算）、重置只换密码不清理匿名用户 / test 库、`db-passwd` 与独立脚本的入口接线（健康检查在问密码之前）。
- 密码策略层（`tests/test-db-password-policy-offline.sh`，36 项断言）：按 `policy/length/mixed/number/special` 逐条判定并给出具体理由（纯数字点出缺小写/大写/特殊字符，长度不够点出位数）；生成器连抽 100 次全部满足 STRONG/length=12 且不含需转义字符；读策略的三种通道（socket / 临时密码 / 无组件视为放行）；对齐三分支（合规不动 / 凭据里能登录就沿用 / 都没有才换新的）；端到端复现线上那一幕（8 位纯数字 + MEDIUM 策略）最终改密成功且凭据记录 NOTE；合规密码不被替换；重跑不轮换；失败时文案点名 ERROR 1819；门槛默认拒绝弱密码、`--allow-weak-db-password` 才放行。
- 证书失败路径（`tests/test-https-fail-offline.sh`，23 项断言）：签发成功经 `HTTPS_PRIMARY` 返回、www 解析不到时剔除 www、签发/部署失败退出码为 1（`die` 不再被 `$( )` 吞掉）、主域名为空提前拦截、证书为空或文件不存在时拒绝渲染且不落盘、源码层不含 `$(https_issue ...)`、全链路上 CA 失败时原 HTTP vhost 字节级不变且不生成任何 443 配置、进度条超预算不撑大总数。
- 卸载入口层（`tests/test-uninstall-cli-offline.sh`，62 项断言）：未探测系统时 `pkg_installed` / `pkg_available` / `pkg_candidates` / `_ws_dep_spec` 全部自愈且不出现 `unbound variable`；`ensure_os` 正确认出 apt（debian）/ dnf（rhel）并在已探测时保持幂等；`--all` 等价于 `--with all`、`--purge-all` 打开全部范围与删除开关；直接跑 `--with all --purge-sites --purge-data` 的规划阶段与 `do_uninstall` dry-run 全流程不崩、计划含文件 / 单元 / `wipedir` 条目、dry-run 不删文件不产备份包；静态护栏确保入口分发前调用 `ensure_os` 且全仓没有裸 `$PKG_MGR`。
- 完整安装（编译 Nginx / 装包 / 签发证书）仍需在目标 Linux 主机复验。
- 菜单流程（`tests/test-menu-flow-offline.sh`，96 项断言）：空清单默认动作 = `f`、已有选择默认 = `d`；`f` 恢复 `DEFAULT_COMPONENTS` 且不碰站点 / 证书、数据库类型变化时清掉旧版本；`u` 快照恢复组件 / 自动标注 / 选项键值，不误删无关项且只能撤一步；快速部署三种输入（不留域名 / 建站不开 HTTPS / 开 HTTPS 并填邮箱 + 国内镜像）；`configure_site` 根目录采用派生默认值时不写入 `OPT[web_root]`；PHP / 数据库版本补丁号截断、Nginx 保留完整版本；主菜单四条路由（安装 / 卸载组件 / 补丁升级 / 数据库跨大版本）、卸载二级菜单的 a 全选、帮助项（7 / h / ?）及「主菜单先于阶段 0 体检」的顺序护栏。
- 站点伪静态（`tests/test-rewrite-offline.sh`，79 项断言）：`wp` / `tp` / `关闭` 等别名归一化、未知档位报错、`REWRITE_DEFAULT` / `REWRITE_CHOICES` 可覆盖；三套模板内容与托管标记；片段写入 `${NGINX_SNIPPET_DIR}/rewrite-<fd>.conf`、`none` 不写预设文件；所有站点生成 `rewrite-<fd>-custom.conf` 说明文件（只含注释、重跑保留用户规则）；vhost 模板在 server 级引用该文件，且位于 managed PHP location 之后；HTTPS 重建只引用已有片段（不写盘）、按状态保留 ThinkPHP、`none` 站点仍 `=404`、片段被手工删除时退回通用回退；老站点沿用已有 include 或退回通用回退，且不会把 `-custom.conf` 误当成预设；静态站点固定 `=404`；`vhost_add` dry-run 预告档位且不建目录；CLI / 向导 / 卸载 / 状态记录接线齐全；生成文件首行带 ASCII 编码提示，非 UTF-8 locale 安装时给出 `LANG=C.UTF-8 vim` 告警；自定义模板禁止 `location /` 与 `location ~ \.php$`。
- 预演边界（`tests/test-dry-run-offline.sh`，23 项断言）：`safe_install` 不建目录、`nginx_install` 不报「源码包损坏」也不建安装前缀、`php_install` 不配置仓库、`vhost_add` 不要求 Nginx 二进制也不建站点目录、`mirror_setup_os_repos` 不改写系统源；`--mirror-check` 在 Debian 不列 remi / yum 候选、在 RHEL 不列 sury / apt 候选，没有镜像候选的类型不显示。
- 编译失败反馈与链接探测（`tests/test-nginx-configure-fail-offline.sh`，26 项断言）：configure 失败回显真实报错、`objs/autoconf.err`（含 `ld: cannot find -lpcre2-8`）、常见原因与「真实输出」标题，不再只说「详见日志」；完整输出仍进日志；make 失败同样回显；`make` 与 `make install` 分开执行，编译成功但安装失败时精确报「Nginx 安装失败」并回显 `make install` 的真实报错；链接探测在库链接失败时判为不可用并保留编译器报错，无编译器时返回「退回看头文件」。
- 安装完成汇总（`tests/test-install-report-offline.sh`，51 项断言）：组件版本与真实二进制一致、程序 / 主配置 / PHP pool / 数据库调优配置与监听地址、站点地址与 Nginx 配置、HTTPS 证书与私钥、自动续期、root 账号与凭据路径、日志与备份清单、常用命令与下一步；汇总不写日志（密码无泄漏路径）、只走 stderr；密码未生效时不展示不可用密码并给重跑命令；数据库未安装时不出现 root 账号与 `db-passwd`；沿用本机已有组件不冒充本次安装；沿用既有数据库时不误报自动改密失败、密码标注未改动，且不用目标版本冒充实际版本；未建站点给创建命令；`do_install` 成功走汇总、dry-run 仍走原摘要。
- 阶段 0 组件现状（`tests/test-preflight-db-offline.sh`，77 项断言）：MariaDB 客户端文本取 `Distrib` 而不是 `Ver 15.1`、apt epoch / 补丁后缀只留 major.minor；数据库类型按「状态记录 → 服务端包 → 服务单元 → 客户端提示」探测，手装 MySQL 的版本取 `mysqld --version` 而不是发行版旧客户端、datadir 读 `my.cnf`，只有客户端时不算服务端；服务端存在必须有包或二进制，只有残留单元不算；残留非空数据目录单独告警并提示不要用低版本覆盖；运行 / 自启状态只认 systemctl 白名单输出，其余归 `unknown`；清单处置动作区分「新装 / 只有客户端的新装 / 跳过沿用 / 已就绪 / 冲突」；报告写出类型、版本、来源、服务单元、运行、自启、数据目录与包名，未运行的已有实例给出保护既有密码的 WARN。
- 真实编译成功路径：Debian 13 arm64 容器内用新包装跑通 Nginx 1.28.3 `configure → make -j2 → make install`，产物 `nginx -v` 正常。
- deb822 仓库识别：在 Debian 13 容器内运行 `bash oneghost preflight`，`repo_count=2`（系统默认 `*.sources` 被正确统计，不再误报「未检测到启用的软件仓库」）。
- 手装 MySQL 布局（`/usr/local/mysql` + `/etc/my.cnf` 自定义 socket）在容器内模拟通过：客户端从手装目录解析、就绪探测实际带上 `--socket=/usr/local/mysql/data/mysql.sock`；服务 active 且连不上时 5 秒内带诊断中止、全程没有 `systemctl restart`。
- 2026-11-10 在 Debian 13 / bash 5.2 容器（`--network none`）中跑通全部 15 个离线测试脚本、共 630 项断言；`--dry-run install --all --domain example.com --email … --https` 全流程 RC=0，快速部署与自定义安装的脚本化输入均走到阶段 3 并正常确认。

### 2026-11-11 增补

- 进度引擎（`tests/test-progress-offline.sh`，167 项断言）：宽度截断与显示宽度守恒（`COLUMNS=60` 下每行 ≤60、列宽未知按 79 列兜底、上限 99）、CJK 宽度计算、`_ws_fit` / `_ws_display_width`、`_ws_tail_last_line`（按 `\r` 拆帧 / 去 TAB / 截断）、NO_COLOR / `OG_ASCII_BAR` 降级、`OG_NO_PROGRESS`、`OG_TRACE` 实时输出与退出码 / 尾部回显、ticker 幂等、日志前清心跳行、重复 source 不重置状态、阶段化心跳（apt 下载 / 安装 / 配置、dnf 下载 / 安装 / 清理、编译、普通 tail）与既有输出契约（百分比 / 上一步耗时 / 下载 / 装包 / 编译 / 99% 封顶）。
- 组件注册表与运行时（`tests/test-runtime-offline.sh`，242 项断言）：注册顺序与字段、`component_selected_ids` / 版本归一化、URL 与架构映射、dry-run 零写入、Node/JDK/Maven 端到端假安装（解压 / current 软链 / profile.d / bin 软链 / 状态）、幂等不重复下载、版本探测、卸载项与状态键、SHA256 不符中止。
- config 子命令（`tests/test-config-cmd-offline.sh`，147 项断言）：show 文本 / JSON / shell / 来源（default / file / cli）、check 对语法 / 非法行 / 枚举 / 路径 / 权限的判定、init 权限与防覆盖、get / path、全程不写仓库。
- 审计卫生（`tests/test-audit-hygiene-offline.sh`，24 项规则）：解释器守卫、禁止 `curl | sh`、密码不得拼进命令行 / `log_*`、`rm -rf` 危险展开、禁止 `set -e` 与 bash 4.3+ 特性、usage 覆盖全部动作、README 与目录结构一致、配置只含赋值、测试有效性底线；另有 `tools/selfcheck.sh` 一条命令跑 `bash -n` + 全部离线测试。
- Redis 组件（`tests/test-redis-offline.sh`，81 项断言）：注册与主菜单同级、版本/配置解析、dry-run 不写状态、发行版假安装（装包 / 起服务 / 状态）、RHEL 10 Valkey 兼容（候选包 / 二进制 / unit / 配置 / 数据目录 / 报表）、大版本 8/7 解析与源码模式状态、源码目录选择不命中 build 自身、C 工具链探测与编译失败真实输出、卸载归属（非托管保留 / 托管停服务卸包清状态 / 源码版停独立服务并删托管目录，数据保留）。
- 升级计划（`tests/test-upgrade-offline.sh`，70 项断言）：同分支补丁识别、只处理托管组件、`--with` 范围、分发参数、dry-run 零动作。
- 数据库跨大版本（`tests/test-db-upgrade-offline.sh`，73 项断言）：目标版本白名单与必须更高、类型不符拒绝、MariaDB 逐个大版本与 `--force`、未托管实例与失效凭据拦截、dry-run 零写入、MySQL / MariaDB 执行顺序、备份失败在停服前中止、仓库切换失败恢复原服务、RPM 旧包移除失败恢复原服务、RPM 先移除旧包再装新包、MySQL 不误删 RPM、包版本不符恢复原服务、状态标记迁移、`db_server_pkg` 分发。
- 版本体检（`tests/test-version-check-offline.sh`，25 项断言）：上游 JSON 解析（最新版 / EOL / LTS）、报告字段、网络不可达优雅降级、只读退出 0。
- 入口与危险路径护栏（`tests/test-safety-guards-offline.sh`，156 项断言）：`--domain` / `--config` / `--with` 等 19 个需要值的选项漏写参数时 rc=2 快速失败（不再 `shift 2` 死循环）；`--root /etc|/usr|/var/lib|相对路径|..` 在清单前拒绝且 dry-run 零目录写入；`un_valid_domain` 拒绝 `../` 逃逸；`un_rm_file` 过路径护栏；同目录 `*.local.conf` 真正加载。
- 备份与恢复（`tests/test-backup-restore-offline.sh`，173 项断言）：配置 / 数据库 / 站点归档与排除、`.backup-meta` / `MANIFEST` / `SHA256SUMS`、dry-run 零写入、按份数保留、恢复源路径与哈希校验、恢复前安全备份、`--only db/sites/config`、Nginx 校验失败自动回滚、cron 与 systemd timer 渲染。
- 当前全量：**111 个文件 `bash -n` 通过、68 个离线测试脚本、4981 项断言通过**（2026-12-13，Debian 12 / bash 5.2.15 / aarch64；干净容器与「已装 MariaDB + Redis + Valkey」容器均全绿，Rocky Linux 10.3 真机同样全绿）。此数字随测试增删而变化，以 `bash tools/selfcheck.sh` 的实际输出为准。
- 第三轮真机反馈修复（2026-11-11 晚）：新增 PHP/DB 软件源后强制刷新 apt 索引（否则先装依赖置位 APT_UPDATED，新仓库不入索引 → 误报「仓库中找不到 php8.5-cli」）；去掉并不存在的 apt 包 `xz` 伪依赖；卸载 Nginx 后若仍有手工启动的进程占用 80/443，点名 PID 提示；`--set` 白名单、config 注入检测、runtime 归属卸载等回归测试同步。
- 第二轮审计修复（2026-11-11 晚）：非托管 `/usr/local/node` 不再被 uninstall 删除（状态 + `.oneghost-version` 双判定）；`config check` 拦截配置里的命令注入且不执行；`config show/get --config` 位置参数读到正确值；`--set` 只允许覆盖配置文件里定义过的键；运行时校验改为严格模式（清单不可得即失败，可配置放宽）并支持 JDK Adoptium checksum；`config init` 用 `install -m 600` 原子写入。
- 真机反馈修复（2026-11-11 晚）：`status` / `check` 严格只读（不建目录、不探测 auto 镜像、不写缓存）；卸载按归属执行（非本脚本安装的 MySQL/PHP 不再被停服务 / 卸包 / 删数据，状态里的逗号包清单会被归一化）；向导版本号当场校验（不再拖到阶段 3）、预设后数据库版本不再显示空、root 密码连续失败自动改用随机密码；acme.sh 在官方源不可达时自动尝试 Gitee 备用源（与 `--mirror` 档位无关）。
- 主入口集成冒烟（Debian 13 / bash 5.2 容器、`--network none`）：`--version` / `--list-versions` / `--help`、`config show|check|get`、`--set` 覆盖、`--dry-run --preset java`（5 格进度、零系统目录）、`uninstall --with runtime --dry-run` 均 RC=0。
- 完整安装（编译 Nginx / 装包 / 签发证书）仍需在目标 Linux 主机复验。

### 2026-11-12 增补：MariaDB 发行版归类与回归验证

- MariaDB 仓库归类（`lib/db.sh`）：deb 系区分 `debian` / `ubuntu`（Ubuntu 衍生版用 `UBUNTU_CODENAME`）；RHEL 系把发行版版本映射成 EL 主版本（Anolis 8.x → EL8、23 → EL9/8；openEuler 20/22 → EL8、24/25 → EL9/8；TencentOS 3 → EL8、4 → EL9），RHEL 7 / Fedora 40 不猜，不会拼出 `rhel/22`、`rhel/40`；RHEL 衍生版不再运行 `mariadb_repo_setup`，改为探测 repodata 后直写 yum 源；dnf 包名优先 `MariaDB-server`。测试覆盖见上节 `test-db-repo-offline.sh`（79 项断言）。
- 回归验证（提交 `3d68e84`，WSL2 / Debian 13 trixie / bash 5.2.37 / x86_64）：`git worktree` 在 `HEAD~1` 检出基线，两边跑同一套 `bash tools/selfcheck.sh`，逐脚本比较失败数与断言数。

  | 指标 | HEAD~1（基线） | 3d68e84（本次） | 变化 |
  |---|---|---|---|
  | 语法检查 | 45 / 45 | 45 / 45 | — |
  | 离线脚本 | 19 通过 / 4 失败 | 19 通过 / 4 失败 | — |
  | 断言 | 1297 通过 / 30 失败 | **1325 通过 / 30 失败** | +28 通过 |
  | `test-db-repo-offline.sh` | 51 / 0 | **79 / 0** | +28 |

  4 个失败脚本与失败数逐项一致，均为改动前既存失败、与 MariaDB 仓库层无关：`test-db-password-policy-offline.sh`（20/14）、`test-db-root-password-offline.sh`（98/12）、`test-db-unit-offline.sh`（101/3）、`test-safety-guards-offline.sh`（83/1）。
- 结论：本次变更未引入新回归；新增 28 项断言全部通过。完整安装（编译 Nginx / 装包 / 签发证书）仍需在目标 Linux 主机复验。

### 2026-11-13 增补：acme.sh 供应链固定版本

- 背景：Gitee 的 `neilpang/acme.sh` 只是原作者账号下的镜像（官方 README 未承诺），且 Gitee 一个仓库只能镜像一个 GitHub 上游，`nevell/oneghost` 无法直接同步 `acmesh-official/acme.sh`；此前默认还跟随 `master`，下载后默认不做哈希校验。
- 固定副本（`vendor/`）：GitHub tag `v3.1.8`（commit `b97f768379c96213161ff2f8d2ae8a67dbf0411b`）的源码归档、单文件、`LICENSE.acme.sh`（GPL-3.0）与 `acme.sh.version` 元数据；归档 SHA256 `86aaff8a…a1a3a7`，单文件 SHA256 `b605e8d6…5d2c7b`。
- 下载链：`--mirror cn` 时优先本仓库 Gitee 的 `vendor/` 固定 tarball → 官方 GitHub 同 tag 归档 → 本仓库 Gitee 单文件 → 官方同 tag 单文件；任何来源都按 `ACME_TARBALL_SHA256` / `ACME_SINGLE_SHA256` 校验，不符立即中止并删除坏缓存（否则按哈希命名的缓存会让每次重跑都读到同一份坏包）。缓存文件按预期哈希命名，版本升级后不会误用旧包。
- 同步工具：`tools/sync-acme.sh --latest | --tag vX.Y.Z | --tarball FILE | --check | --outdated`，一次更新 `vendor/` 与 `config/mirrors.conf`；tag、commit、两个哈希都没变时只校验并跳过重写，保留原 `SYNCED_AT`，`mirrors.conf` 内容相同也不替换；`--check` 可离线校验三方一致性；`--outdated` 只联网查询上游 tag（0=已最新，1=有新版，2=查询失败），适合每周 cron / CI 告警，升级仍由人工审阅后提交。Gitee 下载地址已随本次提交推送，实测归档与单文件均可下载且 SHA256 与固定值一致。
- 回归验证（WSL2 / Debian 13 trixie / bash 5.2.37 / x86_64）：本地在 `402aa7d` 上开发，推送前已 rebase 到远端 `d482b35`（伪静态 + MySQL 公钥轮换），因此基线取 `d482b35`。

  | 指标 | d482b35（基线） | 本次 | 变化 |
  |---|---|---|---|
  | 语法检查 | 46 / 46 | 48 / 48 | +2 |
  | 离线脚本 | 20 通过 / 4 失败（24） | **25 通过 / 0 失败（25）** | +5 通过，-4 失败 |
  | 断言 | 1385 通过 / 30 失败 | **1466 通过 / 0 失败** | +81 通过，-30 失败 |
  | `test-acme-vendor-offline.sh` | — | **54 / 0** | +54 |
  | `test-audit-hygiene-offline.sh` | 24 / 0 | 25 / 0 | +1（README 目录结构检查由 WARN 转 PASS） |

  基线里的 4 个失败脚本（30 条断言）已定位为测试环境隔离问题并修复，不是产品缺陷：

  - `test-db-password-policy` / `test-db-root-password` / `test-db-unit`：`db_find_bin` 先查 `/usr/bin` 等固定目录再回落 PATH，宿主机装了 mariadb-client 时真实客户端会顶掉测试桩；三个脚本改为显式 `DB_CLIENT_DIRS=$FAKE_BIN`，保持离线、不依赖宿主环境。
  - `test-safety-guards`：非 root 时入口先报「权限不足」，走不到 `--root` 护栏；该节改为按 EUID 分支——root 下验证护栏文案，非 root 下验证入口中止与护栏接线，零目录写入检查保持不变。
- 结论：未引入新回归；供应链固定版本 + 哈希校验 + 下载优先级 + `--outdated` 均有离线断言覆盖，测试套件在本机 25/25 全过。

### 2026-11-13 增补：PHP 用户自定义 ini 的固定位置

- 背景：PHP 只加载 `conf.d` 下的 `*.ini`，且按文件名字典序加载、后加载覆盖先加载。此前用户要改 `memory_limit` 等参数时没有明确落点：改发行版 `php.ini` 会被包升级覆盖，改 `99-oneghost.ini` 会在重跑时被脚本覆盖，随手新建的文件又可能排在脚本默认值之前而“写了不生效”。
- 方案（`lib/php.sh` 的 `php_configure`）：在 `php_conf_dir` 生成 `zz-oneghost-custom.ini`，内容只有说明、注释与示例，**只在文件不存在时写入，之后永不覆盖**。`zz-` 前缀保证它排在 `10-oneghost-opcache.ini`、`99-oneghost.ini` 之后，用户的同名指令能覆盖脚本默认值。
- 路径：Debian / Ubuntu 为 `/etc/php/<ver>/fpm/conf.d/zz-oneghost-custom.ini`；RHEL / remi 为 `/etc/php.d/zz-oneghost-custom.ini`。站点级限制（`open_basedir` / `error_log` / 慢日志）仍写独立 FPM pool，不放进全局 ini；CLI 的 `conf.d` 与 FPM 分开，需要在 `php -i` 生效时要另放一份。
- 文案：文件内直接写明加载顺序、重载命令（`php-fpm -t` + `systemctl reload`）与“不要改 99-oneghost.ini”；README「自定义配置」新增「PHP 配置（ini）写在哪」一节。
- 回归：新增 `tests/test-php-ini-offline.sh`（13 项断言）覆盖说明文件生成、只含注释、`LC_ALL=C` 下的加载顺序、重跑保留用户修改、Debian 与 RHEL 两种路径。全量自检 49 个文件 / 26 个脚本 / **1493 项断言全部通过**（约 20s），无新增提醒。

### 2026-11-13 增补：站点伪静态的固定自定义位置

- 背景：预设片段 `rewrite-<fd>.conf` 由脚本托管，重跑会按预设重新渲染；用户想加自己的跳转 / 重写规则时没有固定落点，直接改预设文件会被覆盖，改 vhost 又可能在下一次 HTTPS 重建时丢失。
- 方案（`lib/vhost.sh`）：每个站点额外生成 `${NGINX_SNIPPET_DIR}/rewrite-<fd>-custom.conf`，内容只有说明、注释与示例，**文件已存在就永不覆盖**。`vhost-http.tpl` / `vhost-https.tpl` 在 server 级 include 它，规则先于 `location /` 里的预设执行，因此能拦截特定路径；纯静态站点同样生成，可写跳转 / 防盗链。
- HTTPS 兼容：`https_render_vhost` 在渲染 443 vhost 前补生成该文件，老站点升级后首次重建 HTTPS 不会因 include 缺失导致 `nginx -t` 失败；`https_detect_php_lines` 的老站点回退只认预设片段，不会把 `-custom.conf` 误当成预设。
- 卸载：自定义文件视为用户内容——填过规则就保留并 `un_keep` 提示，仍为纯说明时才随站点清理。
- 文案：文件内写明 server 级执行顺序、`nginx -t && systemctl reload nginx`、不要写 `try_files`、不要重写 `/.well-known/acme-challenge/`、以及 `--rewrite none` 可完全关闭预设；README「自定义配置」新增「站点伪静态（rewrite）写在哪」。
- 回归：`tests/test-rewrite-offline.sh` 由 45 项增至 **59 项断言**，新增说明文件生成 / 只含注释 / 重跑保留用户规则 / 纯静态站点也生成 / 两个 vhost 模板引用 / 老站点不误认自定义片段 / 建站与 HTTPS 重建接线。全量自检 49 个文件 / 26 个脚本 / **1493 项断言全部通过**，无新增提醒。

### 2026-11-13 增补：单行阶段化心跳

- 背景：长任务的心跳此前只显示进度来源和「三个点」，看不出正在下载、安装、配置还是复制文件；同时心跳行在窄终端会折行，`\r\033[K` 只能清掉最后一个物理行，屏幕上堆满历史帧。
- 宽度：原地心跳改走 `_ws_live_width`，拿不到列宽时按 80 列兜底、上限 100 列并留 1 列余量；正文始终按显示宽度截断，原地刷新不再折行（阶段级普通行仍走 `_ws_term_width`，保持既有输出契约）。
- 阶段：apt 用 `Get:` / `Unpacking` / `Setting up`，dnf/yum 用 `(n/m):` / `Installing :` / `Cleanup :` 判断当前阶段，动词明确为 `正在下载`（0–59%）、`正在安装` / `正在配置` / `正在清理`（60–99%），并带上当前包名；`make` 与 `make install` 拆成两段，复制文件时显示 `正在安装 Nginx（复制文件）`。
- 日志末行：先按 `\r` 拆帧、去掉 TAB / 转义并压缩空格再截断，dnf 的刷新片段不会被糊成一行；有活动心跳时 `log_raw` 先清行，日志不会粘在心跳行尾。
- 回归：`tests/test-progress-offline.sh` 增至 **167 项断言**（新增宽兜底、`_ws_tail_last_line`、日志清行与 apt/dnf 阶段化心跳），`test-db-unit-offline.sh` 105 项、`test-nginx-configure-fail-offline.sh` 23 项；全量自检 49 个文件 / 26 个脚本 / **1514 项断言全部通过**。

### 2026-11-13 增补：生成文件的中文注释与 vim 编码

- 背景：用户反馈 `rewrite-<域名>.conf` / `rewrite-<域名>-custom.conf` 用 vim 打开中文乱码。四个伪静态模板与 `php-custom.ini.tpl` 均为合法 UTF-8，生成后落盘字节也未被改写；根因是 Debian 最小安装默认不设置 `LANG`，vim 的 `encoding` 落到 `latin1`，按单字节解释 UTF-8 中文。
- 边界：只查看或只改 ASCII 规则再保存，字节不变；但 `:e ++enc=utf-8` 或 `fileencoding` modeline 在 `encoding=latin1` 下会把中文写坏（前者替换成 `¿`，后者二次编码），因此不采用这两种方案。
- 方案：模板首行加 ASCII 提示（`# UTF-8 file. If Chinese looks garbled in vim: LANG=C.UTF-8 vim <this file>`；PHP ini 用 `;`），乱码时这行仍可读；托管预设的提示放在 `Managed by oneghost` 之后，保持卸载识别的首行标记不变。
- 安装提示：`common.sh` 新增 `warn_non_utf8_locale`，按 `LC_ALL` → `LC_CTYPE` → `LANG` 判定，非 UTF-8 时提示用 `LANG=C.UTF-8 vim` 打开；只告警，不修改系统 locale。
- 文档：README「站点伪静态（rewrite）写在哪」补充 locale 说明与两种会写坏文件的错误做法。
- 回归：`tests/test-rewrite-offline.sh` 增至 **69 项断言**（模板 / 生成文件编码提示、C locale 告警、UTF-8 locale 静默、安装流程接线），`test-php-ini-offline.sh` 增至 **14 项断言**；全量自检 49 个文件 / 26 个脚本 / **1525 项断言全部通过**。

### 2026-11-14 增补：PHP 站点自定义伪静态的 location 护栏

- 背景：审计 PHP 站点的「预设片段 + PHP location + 自定义片段」是否存在冲突。用真实 nginx 生成 wordpress / thinkphp / laravel / none 四套 vhost，`nginx -t` 全部通过；运行时 `/hello` 均按预期回退到 `index.php`，静态文件正常，`none` 不回退。默认预设没有冲突。
- 冲突一：自定义片段写 `location /` 会与 vhost 自带的 `location /` 重复，`nginx -t` 报 `duplicate location "/"`。这是语法级失败。
- 冲突二：自定义片段原先 include 在 managed PHP location 之前，写 `location ~ \.php$` 时按正则出现顺序先匹配，会静默遮蔽 FPM handler；实测 `/index.php` 与回退请求全部返回自定义规则的结果，PHP 不执行。
- 方案：`vhost-http.tpl` / `vhost-https.tpl` 把自定义片段移到 `{{PHP_INCLUDE}}` 之后、`location /` 之前。server 级 `rewrite` / `return` 仍先于所有 location 执行；自定义正则不再能遮蔽 managed PHP。自定义模板与 README 明确禁止 `location /` 和 `location ~ \.php$`，推荐 `location = /path` / `location ^~ /path/`。
- 验证：调整后默认四套配置 `nginx -t` 通过；自定义 `location ~ \.php$` 场景由 403 变回 502（请求进入 managed FPM handler）；`location /` 仍按预期报 duplicate，需要文档层拦截。
- 回归：`tests/test-rewrite-offline.sh` 增至 **73 项断言**（两个 vhost 模板的 include 顺序、自定义模板两条禁止说明）；全量自检 49 个文件 / 26 个脚本 / **1541 项断言全部通过**。

### 2026-11-14 增补：主菜单加入「卸载全部组件」与「组件升级」

- 背景：卸载与升级原先只能在命令行执行（`uninstall --with all` / `upgrade`），交互入口没有对应菜单项。
- 方案：`oneghost` 在无参数 / `menu` 时先调用 `menu_choose_action`（`lib/wizard.sh`），在阶段 0 体检之前给出三选一：`1` 安装 / 修改组件、`2` 卸载全部组件、`3` 升级已安装组件。
- 路由：选 `1` 保持 `ACTION=menu`，后续阶段 0 与部署向导不变；选 `2` 设 `ACTION=uninstall` + `OPT[components]=all`，等价 `uninstall --with all`（全部范围，数据默认保留，清单确认需输入 `yes`）；选 `3` 设 `ACTION=upgrade`，先打印升级计划再确认。
- 顺序：卸载不跑安装向导体检，避免环境残缺（缺包 / 端口占用 / 组件缺失）时反而卸不掉；安装与升级仍走阶段 0。阶段 0 的暂停提示改为中性文案（`按回车继续，输入 q 取消`）。
- 回归：`tests/test-menu-flow-offline.sh` 增至 **48 项断言**（三条路由 + 主菜单先于体检 + 帮助文本）；全量自检 49 个文件 / 26 个脚本 / **1541 项断言全部通过**。

### 2026-11-14 增补：MySQL 公钥过期与自动校验更新

- 现象：Rocky Linux 10.2 aarch64 安装 MySQL 8.4.13，dnf 拒绝 `mysql-community-common/common/icu-data-files/libs/server-8.4.13-1.el10.aarch64.rpm`，报「公钥不可信任 / GPG 检查失败」；仓库已配置 `file://` 的 `RPM-GPG-KEY-mysql-2023` 与 `-2025` 两把公钥。
- 根因：两个文件是同一把主密钥 `B7B3B788A8D3785C`（`BCA43417C3B485DD128EC6D4B7B3B788A8D3785C`）。2023 文件的自签名创建于 2023-10-23、`keyexpire` 两年，已于 2025-10-22 过期；2025 文件是同一把密钥的续期自签名。rpm 公钥包的 NEVRA 只含「主密钥 ID + 创建时间」，续期前后完全相同，先导入 2023 后 rpm 把 2025 当成「已安装」跳过，dnf 继续按过期自签名验签并整批失败。已在 `rockylinux/rockylinux:10-minimal` + dnf 4.20 复现：只装 2023 或先装 2023 再装 2025 均失败；清掉 rpmdb 条目后只装 2025 成功。
- 公钥发现：MySQL 按年份发布公钥（`RPM-GPG-KEY-mysql-YYYY`），不带年份的 `RPM-GPG-KEY-mysql` 实测仍是 2019 旧主密钥 `8C718D3B5072E1F5`，rpm 会以 `No binding signature` 拒收，不能当稳定别名。
- 方案（`lib/db.sh`）：选择 MySQL 时先校验本地公钥——临时 rpmdb 试导入，拒绝过期 / 导入失败 / 非 `MySQL Release Engineering` 的密钥；有效就复用，失效则从镜像与官方目录索引提取年份文件，按年份从新到旧逐个校验（目录索引不可读时按当前年份向前探测），选最新的有效公钥存成固定的 `RPM-GPG-KEY-mysql-current`，repo 的 `gpgkey` 始终引用该本地路径。导入真实 rpmdb 前按 UID 清掉旧的 MySQL 公钥条目，避免同 NEVRA 的续期自签名被当成「已安装」跳过。
- 验证：Rocky 10 容器中预先导入过期 2023 公钥（模拟失败主机），首次运行自动发现并导入 2025；第二次运行命中缓存复用；把本地文件替换成过期的 2023 内容后再次运行，自动识别并更新回 2025；随后 `dnf install mysql-community-common-8.4.13` 成功。
- 回归：`tests/test-db-repo-offline.sh` 增至 **97 项断言**（公钥有效性 / 过期 / 导入失败 / 非 MySQL 拒绝、目录索引发现、缓存复用、缓存失效更新、索引不可用时年份探测、全失败回落、rpmdb 旧条目清理）；全量自检 49 个文件 / 26 个脚本 / **1541 项断言全部通过**。

### 2026-11-15 增补：RHEL 10 的 Redis 改由 Valkey 提供

- 现象：Rocky Linux 10.2 aarch64 安装时选择 Redis `auto`，前面组件全部成功，最后一步报「发行版仓库中找不到 Redis 服务端包（候选：redis redis-server ）」并中止。
- 根因：RHEL / Rocky 10 的 AppStream 已用 Valkey（Redis 协议兼容分支）取代 Redis，仓库里只有 `valkey` 8.0.11，没有 `redis` / `redis-server`；脚本只探测旧包名，因此误判为仓库缺包。
- 方案（`lib/redis.sh`）：RHEL 系候选包改为 `redis` → `redis-server` → `valkey`，并按实际提供者适配二进制（`valkey-server` / `valkey-cli`）、服务单元（`valkey.service`）、配置（`/etc/valkey/valkey.conf`）、数据目录（`/var/lib/valkey`）与报表标签。Valkey 默认配置的 `dir ./` 会按 unit 的实际工作目录解析为 `/var/lib/valkey`，不再显示 `./`。
- 附带修复（`lib/uninstall.sh`）：卸载计划原先只按路径去重，服务单元与软件包同名时（`redis-server`、`valkey`）后登记的卸包项会被丢掉；改为按 `kind+path` 去重，确保托管包会被卸载。
- 验证：真实 `rockylinux/rockylinux:10-minimal` + dnf 4.20 中，`auto` 正确识别只有 `valkey` 可用，安装 `valkey-8.0.11-1.el10_2`，记录包名 / 版本 / unit / 配置 / 数据目录均正确；`valkey-server --version` 解析为 8.0.11。
- 回归：`tests/test-redis-offline.sh` 增至 **58 项断言**（新增 Valkey 候选、配置与数据目录、安装、版本、unit、报表、卸载）；全量自检 49 个文件 / 26 个脚本 / **1553 项断言全部通过**。

### 2026-11-15 增补：生产阻断项闭环（供应链 / 防火墙 / 数据库备份）

- 供应链校验：Nginx 源码包按版本取 `NGINX_SHA256_<ver>`，缺失哈希时在 `NGINX_DOWNLOAD_CHECKSUM_REQUIRED=yes`（默认）下拒绝编译；`mariadb_repo_setup` 固定 `MARIADB_SETUP_SHA256`；JDK 的 Adoptium checksum 默认开启。校验失败一律中止，不做「告警后继续」。
- 防火墙 / SELinux：新增 `lib/syssec.sh`。安装、建站、开 HTTPS 前自动放行 80/443（firewalld `--permanent` + `--reload`，或 ufw）；SELinux Enforcing 时打开 `httpd_can_network_connect_db` 并给站点根目录打 `httpd_sys_content_t`。适配失败只告警并打印可复制的修复命令；`preflight` 新增只读的防火墙 / SELinux 现状报告。
- 数据库备份：新增 `db_backup_dump()`（`backup` 动作与计划含数据库的 `upgrade` 共用）：`--single-transaction --quick --routines --events --triggers --all-databases`，有凭据走 TCP `127.0.0.1`、无凭据走本地 socket，`MYSQL_PWD` 避免密码进入 argv，gzip 后目录 700 / 文件 600；失败会删掉半成品文件，升级前备份失败则中止升级。
- E2E 实测修复：MariaDB 开启 `skip_name_resolve` 后 TCP `127.0.0.1` 不匹配 `root@localhost`，改密 SQL 现在同时创建 / 更新 `root@127.0.0.1` 并授权；`preflight` 在 remi 环境正确识别 `/etc/php-fpm.conf`，并把 `--sbin-path` 落在 `/usr/sbin/nginx` 的源码版识别为「本脚本源码版」；`status` 不再把无 `server_name` 的 `php-fpm.conf` 列成站点；`upgrade` 在只有 `php` 命令的 remi 环境回退读出当前补丁版本（主版本必须匹配）。
- 回归：新增 `tests/test-supply-chain-offline.sh`（12 项）、`tests/test-syssec-offline.sh`（26 项）、`tests/test-db-backup-offline.sh`（38 项）；`test-preflight-db-offline.sh` 增至 63 项、`test-upgrade-offline.sh` 增至 27 项、`test-db-root-password-offline.sh` 增至 110 项。全量自检 **53 个文件 / 29 个脚本 / 1634 项断言全部通过**。
- E2E 范围：Rocky Linux 10.2 aarch64 systemd 容器中完整安装 Nginx 1.30.6（源码 + SHA256）、PHP 8.4.27、MariaDB 12.3.3、Valkey 8.0.11、站点 `example.test`、firewalld 放行、数据库备份；容器重启后四类服务全部自恢复，站点返回 200、PHP 探针正常、数据库可登录。**未验证**：真实 SELinux Enforcing 主机、公网 ACME 签发、Debian 上 `mariadb_repo_setup` 的真实下载路径、Rocky 10 的 MySQL 8.4、Node.js / JDK / Maven 的真实下载安装。

### 2026-11-15 增补：方案自更新（self-update / refresh）

- 背景：已有 `upgrade` 只升级组件，脚本自身（代码、模板、文档）没有升级通道；手工 `git pull` 会踩到「改过配置冲突」「跑到一半代码被换掉」「重跑 vhost 把 443 覆盖成 HTTP」。
- 新增动作：`self-update` 默认只读检查（当前/远端版本、ahead/behind、新提交、待迁移 schema、工作区改动），`-y` / `--apply` 执行，`--to` 指定 ref，`--rollback` 回退，`--backup-db` 更新前备份数据库；`refresh` 只重建脚本托管的系统级配置（Nginx / PHP / systemd / 日志轮转 / 防火墙 / SELinux / 证书续期）。
- 安全边界：工作区有受跟踪改动或本地与远端分叉时拒绝执行；更新前备份配置（600）并用 `git archive` 生成代码快照（600），记录 `self-update-prev`；`flock` 防止并发；merge 后**由新代码启动子进程执行 refresh**，回滚后同理；`refresh` 不安装组件、不改软件源、不重写站点 vhost；`config/local.conf` 作为本机覆盖层不随代码更新。
- 配置层：新增 `VERSION` 与可选 `config/local.conf`（加载顺序最后、优先级低于 `--set`，`config show --sources` 标为 `local`，已加入 `.gitignore`）；托管配置 schema 版本记录在 `$STATE_DIR/state/schema_version`，`refresh` 只跑增量迁移。
- 站点重跑：已开 HTTPS 的托管站点再次执行 `vhost --domain` 时，从证书元数据重建 80→443 配置并保留证书（不重签）；证书文件缺失时拒绝执行，避免 HTTP 配置覆盖 443。
- 主菜单：交互式运行时动作完成后用 `exec` 重新启动自己回到主菜单（新增 `0` 退出；非交互 / `-y` 保持一次性执行）。用新进程而不是进程内循环，既让自更新合并的新代码立即生效，也避免动作之间共享 OPT / 运行时目录状态；重入前关闭 self-update 的 `flock` fd（9）。
- 回归：新增 `tests/test-self-update-offline.sh`（40 项：VERSION / local.conf / schema 迁移 / 只读检查 / 分叉与脏工作区拒绝 / dry-run / 配置备份与代码快照 / refresh 边界 / vhost 保留 443）。Debian 13 + bash 5.2.37 全量自检 **56 个文件 / 30 个脚本 / 1675 项断言全部通过**。
- E2E 范围：Debian 13 一次性容器中构造本地 bare 远端，实测「只读检查 → `self-update -y`（ff-only merge + 配置备份 + 代码快照 + 新代码 refresh + schema 0→1）→ `--rollback`（回到 1.0.0 + refresh）」全链路；另用 PTY 实测主菜单选 `5`（已是最新）后自动回到主菜单、`0` 正常退出（`menu` 动作同样生效）。**未验证**：真实 Gitee 远端与网络失败分支、更新时正在运行 Nginx/PHP 的主机上的配置热重载、真实数据库的 `--backup-db` 备份内容。
- 环境说明：同一套测试在 Rocky 10.2 容器（`ws-e2e`）中运行 `test-redis` / `test-syssec` / `test-preflight-db` / `test-safety-guards` 会有 4 个与本次改动无关的环境性失败（容器自带 firewalld、MariaDB 客户端 12.3 等）；用 HEAD 原始代码在同一容器复跑同样失败，属既有环境差异，不是本次回归。

### 2026-11-15 增补：数据库跨大版本升级（`db-upgrade`）

- 背景：`install` 对已有数据库一律「跳过安装、沿用本机实例」，`upgrade` 又只做同分支补丁，MySQL 8.4→9.7 / MariaDB 12.3→13.x 这类升级没有安全入口；手工改仓库再 `install` 会绕过备份、凭据校验与状态迁移。
- 新增动作：`db-upgrade --db-version <目标> [--db TYPE] [--force] [--dry-run]`。预检阶段只读：类型一致、目标在版本清单内且更高、MariaDB 默认只允许下一个大版本、实例必须由本脚本托管（无状态记录需 `--force`）、用现有凭据或 socket 真登录一次。
- 执行顺序：配置备份 → 全库逻辑备份 + `gzip -t`（失败在停服前中止）→ 停库 → `DB_REPO_FORCE_VERSION=1` 强制切到目标分支的脚本托管仓库（仅本次生效，避免既有源导致跳过切换）→ RHEL 系 MariaDB 先移除旧服务端包（数据目录保留）→ 装包 → 校验二进制分支 → 启动并登录回读 → MariaDB 执行 `mariadb-upgrade` → 迁移状态标记（删旧分支，写新 `db-<类型>-<版本>` / `-pkg` / `-unit`）。
- 真实环境踩坑：命令行升级不经过安装向导的 `detect_os`，最初只有 `ensure_os` 填了 `PKG_MGR`，切 yum 源时 `OS_ID/OS_MAJOR` 为空、EL 版本判定成 `?`；现计划阶段主动补 `detect_os`。MariaDB 12.3 的 RPM `%prein` 会直接拒绝从 11.x 原地升级（提示需 dump/restore 或先移除旧包），现按官方路径先 `rpm -e --nodeps` 移除旧服务端栈再安装目标包，数据目录不在 RPM 删除范围。
- 安全边界：交互模式必须输入 `yes`（`-y` 不够，自动化需同时 `--force`）；数据字典升级不可逆，失败不自动降级，只给备份路径与恢复命令；`--dry-run` 零写入且不调用 dump；MariaDB 跳版只跳过检查，不改变风险。
- 顺带修复：`upgrade.sh` 调用的 `db_server_pkg()` 之前未定义（数据库补丁升级计划会失败），现补在 `lib/db.sh`；安装 / 升级前停库提示改为通用措辞，不再只提 apt。另修复非交互 `install` 首次执行时在状态目录创建前写 `schema_version` 失败的问题（`--dry-run` 同样会失败），现在缺失目录会自动创建，dry-run 仍保持零写入。
- 主菜单：新增 `4 数据库跨大版本升级`（等价 `db-upgrade`），原 `4 更新 OneGhost 方案` 顺延为 `5`；Tab 补全与帮助文本同步。
- 回归：新增 `tests/test-db-upgrade-offline.sh`（73 项）；`test-menu-flow-offline.sh` 增至 50 项（四条路由）、`test-self-update-offline.sh` 增至 44 项（缺目录迁移 / dry-run 零写入）。Debian 13 + bash 5.2.37 全量自检 **57 个文件 / 31 个脚本 / 1754 项断言全部通过**。
- E2E 实测：一次性 Rocky Linux 10.2 aarch64 systemd 容器中先装 MariaDB 11.8.9，写入测试表后执行 `db-upgrade --db-version 12.3`：自动备份（gzip 校验 + 备份内含测试数据）→ 停服 → 切 12.3 仓库 → 移除 11.8 的 MariaDB 包 → 安装 12.3.3 → `mariadb-upgrade` → 状态迁移为 `db-mariadb-12.3`；升级后测试表数据、root 登录、`systemctl restart mariadb` 后读写均正常。**未验证**：MySQL 8.4→9.7 真实升级、Debian apt 跨大版本原地升级、大数据量与长停机窗口。

### 2026-11-16 增补：数据库接管判定与残留数据保护

- 事故现场：主机上 MariaDB 服务端包、`mariadb.service`、`/usr/sbin/mariadbd` 都已不存在，只剩 `/etc/init.d/mariadb`、旧 journal 与 `/var/lib/mysql`。旧逻辑把「能找到一个单元文件」当成已有实例，于是跳过数据库安装并去 `systemctl start mariadb`，报 `Unit mariadb.service not found`；日报又 tail 了 11-14 的旧 journal，真正的错误被埋掉。
- 判定收紧：`db_server_present()` 与预检的 `OG_ENV_DB_SERVER` 现在要求**服务端包或可执行二进制**，只有单元 / init.d / 状态文件残留不算；预检把残留数据目录单独列为 WARN。
- 数据保护：`db_install` 在真正装库前检查非空数据目录；没有服务端却还有数据时直接中止，并给出备份 / 恢复原版本 / 移走目录三条路，避免用低版本覆盖高版本数据字典。
- 报告修正：沿用既有实例时按服务端二进制展示真实版本，不再拿本次目标版本冒充现状；`db_cred_brief` 与安装汇总不再把旧凭据文件的失败状态说成「本次自动改密失败」，改为「本次未改动密码」。
- 诊断修正：启动失败只展示最近 10 分钟的 journal，并同时捕获 `systemctl status` 的 stderr 与 `LoadState/SubState`；启动前先 `reset-failed`，避免 start-limit 命中时只得到一句无原因的失败。
- 文案：`upgrade` 计划里的「跨大版本请重新 install」改为数据库用 `db-upgrade`、其它组件改配置后 `install`。
- 回归：`test-db-unit-offline.sh` 112 项、`test-db-root-password-offline.sh` 111 项、`test-preflight-db-offline.sh` 68 项、`test-install-report-offline.sh` 51 项、`test-acme-vendor-offline.sh` 54 项；全量自检 **57 个文件 / 31 个脚本 / 1782 项断言全部通过**。另在干净 Debian 13 容器中构造「只剩 `/etc/init.d/mariadb` + 非空 `/var/lib/mysql`」场景，预检输出与上面一致。
- Redis 源码编译：`find "$build" -maxdepth 1` 会把 `redis-<ver>.build` 目录自身也匹配成源码目录，导致 `make` 在无 Makefile 的父目录立即失败；改为 `-mindepth 1 -print -quit`。同时在编译前探测 C 工具链（`gcc` 存在但缺 `libc6-dev` 时自动补 `build-essential`），失败时回显真实编译输出、保留源码目录并给出依赖 / `MALLOC=libc` 提示。
- acme 同步：`sync-acme.sh` 仅在 tag / commit / 哈希变化时重写 `vendor/` 与 `mirrors.conf`；内容一致时保留原 `SYNCED_AT` 与文件 mtime，避免“只有日期变化”的提交。

### 2026-11-16 增补：备份闭环（迭代 1）

- 备份范围：配置、数据库、可选站点目录统一写入 `BACKUP_ROOT/run-<时间戳>/`；生成 `MANIFEST.txt`、`.backup-meta`（类型 / 时间 / DB / 站点 / 配置条目数）与 `SHA256SUMS`。站点归档按 `BACKUP_SITE_EXCLUDES` 排除 `_acme`、cache、logs、node_modules 等。
- 保留策略：`BACKUP_KEEP_DAYS` 与 `BACKUP_KEEP_COUNT` 先按天、再按份数清理，只处理 `run-*`，不删本次目录。
- 定时任务：`BACKUP_SCHEDULE=yes` 时 `install` / `refresh` 维护 `oneghost-backup.timer`（systemd）或 `/etc/cron.d/oneghost-backup`（cron 兜底）；`BACKUP_TIME` 支持 OnCalendar 与 `HH:MM`，定时失败走 `notify.sh`。
- 恢复：新增 `restore --list / --from DIR / --latest-backup / --only all|db|config|sites`；只接受 `${BACKUP_ROOT}/run-*` 且通过 `.backup-meta` / SHA256 校验的备份；恢复前自动安全备份，交互输入 `yes`，`-y` 需配合 `--force`，`--dry-run` 零写入。`db` 导入、`sites` 解压、`config` 回写后跑 `nginx -t`，失败自动回滚配置。
- 配置：`config/versions.conf` 新增 `BACKUP_SCHEDULE` / `BACKUP_TIME` / `BACKUP_KEEP_DAYS` / `BACKUP_KEEP_COUNT` / `BACKUP_INCLUDE_SITES` / `BACKUP_SITE_EXCLUDES`；新增 `lib/backup.sh`。
- 卸载：`oneghost` 范围会停止并删除备份 timer / cron 文件，备份数据仍按 `--purge-backup` 决定是否删除。
- 回归：新增 `tests/test-backup-restore-offline.sh`（49 项）；全量自检 **59 个文件 / 32 个脚本 / 1831 项断言全部通过**。
- Smoke：Rocky 10 容器中用真实入口备份现有库 → 删除测试表 → `restore --only db` 恢复，表数据回读一致；另行验证 `oneghost-backup.timer` 可 enable、手动启动 service 后生成 `BACKUP_KIND=scheduled` 的完整备份并通过 SHA256 校验。

### 2026-11-17 增补：健康检查与告警（迭代 2）

- 新增只读动作：`bash oneghost health`（文本）/ `health --json`（`status` / `exit_code` / `checks[]`）。检查项：Nginx / PHP-FPM / 数据库 / Redis 服务、80/443、根分区、内存、证书剩余天数、最近一次完整备份、待重启标记；退出码 `0` 正常 / `1` 告警 / `2` 严重。
- 只读边界：`health` 与 `status` 一样走临时日志、跳过 root 前置检查、不创建日志 / 备份 / 状态目录；未安装的组件记 SKIP，已安装但未运行记严重，unit 缺失记告警。
- 告警：告警 / 严重项复用 `notify_send`，按 `health-<检查项>` 作节流键，同一问题 12 小时（`NOTIFY_THROTTLE_SECONDS`）内不重复推送；未配置通道时只提示，不写节流状态。
- 定时任务：`HEALTH_SCHEDULE=yes`（默认）时 `install` / `refresh` 维护 `oneghost-health.service` + `oneghost-health.timer`（`OnCalendar` 取 `HEALTH_TIME`，`RandomizedDelaySec=HEALTH_RANDOM_DELAY`，`Persistent=true`）；无 systemd 时告警并跳过。卸载的 `oneghost` 范围会清除这两个单元。
- 配置：`config/versions.conf` 新增 `HEALTH_SCHEDULE` / `HEALTH_TIME` / `HEALTH_RANDOM_DELAY` / `HEALTH_CHECK_PORTS` / `HEALTH_DISK_WARN|CRIT` / `HEALTH_MEM_WARN|CRIT` / `HEALTH_CERT_WARN_DAYS|CRIT_DAYS` / `HEALTH_BACKUP_WARN_HOURS|CRIT_HOURS`；`config show` 归入「健康检查」分组，`config check` 校验开关与阈值。
- 接线：`oneghost` 的动作清单 / 帮助 / 只读白名单 / 模块加载 / 分发 / install 后定时任务；`lib/selfupdate.sh` 的 `refresh` 同步重建 timer；`tools/oneghost-completion.bash` 补全 `health` 与 `--json`。
- 回归：新增 `tests/test-health-offline.sh`（97 项：阈值与退出码、JSON、服务缺失与停止、证书 / 备份过期、告警节流键、只读不建目录、timer 安装与无 systemd 降级）；`test-config-cmd-offline.sh` 的 JSON 项数随新配置更新为 54。全量自检 **61 个文件 / 33 个脚本 / 1928 项断言全部通过**。
- 实测（开发机，非容器）：`bash oneghost health` 正常输出文本报告并以退出码 1 结束（未生成过备份，符合告警定义）；`--json` 输出合法 JSON 且 `status=warning` / `exit_code=1`。**未验证**：真实 systemd 容器中停服后退出码 2 与 webhook 实投（本机 Docker Hub 拉取超时，离线测试已用桩覆盖同一路径）。

### 2026-11-17 增补：系统基线（迭代 3）

- sysctl：`SYSCTL_TUNE=yes`（默认）时写托管 `/etc/sysctl.d/99-oneghost.conf` 并 `sysctl -p`，内容为 `vm.overcommit_memory=1`、`net.core.somaxconn=65535`、`net.ipv4.tcp_max_syn_backlog=65535`、`fs.file-max=1048576`、`vm.swappiness=10`。用户已有同名文件且无托管标记时只写 `.oneghost.dist`，不覆盖、不应用；`SYSCTL_TUNE=no` 只删除脚本托管文件。
- swap：`SWAP_SIZE` 非空（如 `2G`）时创建 `/swapfile.oneghost`（`fallocate`，失败退回 `dd`）→ `chmod 600` → `mkswap` → `swapon`，并在 `/etc/fstab` 写一条带托管标记的记录。重复执行不重复写；同一托管条目重复时先去重再写；用户自己的 swap 条目与 swapfile 不动。`SWAP_SIZE` 留空或 `0` 跳过。
- 自动安全更新：`AUTO_SECURITY_UPDATES=yes` 时安装 `unattended-upgrades`（Debian）或 `dnf-automatic`（RHEL），只做安全更新、不自动重启。Debian 写托管 `/etc/apt/apt.conf.d/99-oneghost-security`（显式只保留 Debian/Ubuntu security 源）；RHEL 写托管配置 `/etc/dnf/automatic.conf.oneghost` + `dnf-automatic.service` drop-in，不改发行版 `/etc/dnf/automatic.conf`。脚本启用的 timer 记录为 `owned`，原本已启用的记录为 `preexisting`，关闭时只停前者。
- 接线：`oneghost` 模块加载与 install 流程、`selfupdate` 的 `refresh`、`uninstall` 的 `un_plan_baseline`（新 kind `baseline` / `baseline-security`）、`health_check_updates`。卸载只清托管 sysctl 文件、托管 fstab 条目 / swapfile 与托管安全更新配置。
- 回归：新增 `tests/test-system-baseline-offline.sh`（83 项：sysctl 渲染与幂等 / 用户文件不覆盖 / swap 创建与 fstab 去重 / dry-run 零写入 / 安全更新托管配置与 owned/preexisting / health 提示 / 卸载计划）。`test-config-cmd-offline.sh` 的 JSON 项数随新配置更新为 57；`test-health-offline.sh` 的模块加载断言同步。全量自检 **63 个文件 / 34 个脚本 / 2011 项断言全部通过**。
- 实测（开发机）：`bash oneghost config show` 出现「系统基线」分组，`config check` 通过 30 / 失败 0；`health --json` 新增 `updates` 检查（默认 `AUTO_SECURITY_UPDATES=no`，结果为 skip）。**未验证**：真实 systemd 容器内 `sysctl -p` / `swapon --show` 无重复项、Redis 启动 overcommit 警告消失（本机 Docker Hub 拉取超时；离线测试覆盖幂等与 fstab 去重）。

### 2026-11-17 增补：Composer（迭代 4）

- 组件：`composer` 注册在 PHP 之后，依赖 `php`；`--with composer` 与向导第 12 项都能选。依赖补齐时若本机已有 `php` 命令，不会为了 Composer 再装一套 PHP-FPM 服务。
- 固定供应链：`COMPOSER_VERSION` + `COMPOSER_SHA256` 写在 `config/versions.conf`；下载 `${COMPOSER_DOWNLOAD_BASE}/<ver>/composer.phar` 到 `${SRC_CACHE_DIR}/composer/`，缓存命中也要重新核对哈希，不符立即中止并删除坏文件。
- 安装顺序：临时文件（目标同目录）→ 执行 `--version` 自检 → `mv -f` 原子替换 `/usr/local/bin/composer`；任一步失败都不动已有文件，不留下半成品。
- 幂等与归属：已托管且版本 / 哈希一致直接跳过；非托管的同版本文件保留、不接管、不写状态；版本不同则需要 `--force`，覆盖前备份为 `<bin>.oneghost.bak.<时间戳>`。
- 升级 / 卸载：不自动 `self-update`；`upgrade --with composer` 只把托管文件重钉到配置版本。`uninstall --with composer` 仅在 `state/composer-bin` 路径一致且哈希或版本仍吻合时删除那一个文件，缓存与用户自装文件保留。
- 接线：`oneghost` 的 `--composer-version` / 模块加载 / 注册 / 状态 / 计划 / `--list-versions` / 安装汇总；`upgrade` 的 `composer` 分支；`uninstall` 的 `composer` 范围（含 `all` 与向导第 8 项）；`config show|check|path` 的 Composer 分组；Tab 补全。
- 回归：新增 `tests/test-composer-offline.sh`（73 项：固定版本与 SHA256、PHP 缺失中止且不下载、哈希不符中止并清缓存、未配置哈希中止、dry-run 零写入、安装 / 幂等 / 缓存复用、非托管同版本保留、托管卸载项、self-update 后不删除、接线）。`test-config-cmd-offline.sh` 的 JSON 项数更新为 61。全量自检 **65 个文件 / 35 个脚本 / 2084 项断言全部通过**。
- 实测（开发机）：`config show` 出现「Composer」分组；`config check` 校验版本格式 / 64 位 SHA256 / HTTPS 下载源。**未验证**：真实 `getcomposer.org` 下载与哈希（开发机下载超时；离线测试用可执行假 phar 覆盖同一路径）、目标机上的真实 `composer --version` 与 `uninstall --with composer --dry-run`。

### 2026-11-17 增补：Node / Java 应用服务（迭代 5）

- 新动作：`app add|list|remove`。`add` 接受 `--type jar|node`、`--name`、`--port`、`--jar` / `--node`、`--dir`、`--java` / `--node-bin`；省略 `--type` 时按 `--jar` / `--node` 推断。`list` 只读，普通用户即可执行；`add` / `remove` 需要 root。
- 生成物：`/etc/systemd/system/oneghost-<name>.service`（644）与 `/etc/oneghost/apps/<name>.env`（640）。unit 固定 `WorkingDirectory` / `EnvironmentFile` / `ExecStart` / `Restart=always` / `RestartSec=3s`，stdout/stderr 写 journald，`SyslogIdentifier=oneghost-<name>`；env 记录 `APP_NAME` / `APP_PORT`。
- 端口预检：写盘前用 `ss -ltn`（回落 `netstat` / `/dev/tcp`）检查。被其它进程占用时中止并打印 `pid|exe|comm`；另一个已托管应用（即使当前未启动）已配置同一端口时也拒绝；若占用者是本应用自己的旧 unit 且端口与状态记录一致，则允许更新 unit 并 `restart`。
- 校验：名称 `^[a-z0-9][a-z0-9_-]{0,31}$`；端口 1-65535；入口 / 工作目录 / 解释器必须是存在的绝对路径，路径不得含空白、`.` / `..` 段；名称与系统组件冲突（如 `nginx`）直接拒绝。所有检查都在写盘前完成。
- 幂等与安全：重复 `add` 内容不变则 `safe_install` 跳过；非托管 unit / env 默认拒绝，`--force` 覆盖前备份；启动失败先摘掉 enable 软链，再按本次写入回滚（含恢复旧 unit 并重新启动）；dry-run 只打印计划，零写入。
- 移除边界：`remove` 只 `disable --now` 并删除带托管标记的 unit / env 与 `app-<name>-*` 状态；应用目录、数据、日志一律保留。非托管 unit 拒绝删除；env 被手工改掉托管标记时保留并提示。`app` unit 通过 `# oneghost-app-type=` 与 `oneghost-renew.service` 等其它托管服务区分，避免误删。
- 接线：`oneghost` 的 `app` 独立参数空间（`APP_ARGS`）、只读 / root 白名单（`app list`）、模块加载、`status` 列表、帮助与示例；`tools/oneghost-completion.bash` 增加子命令、选项与 `--type` 值补全。
- 回归：新增 `tests/test-app-service-offline.sh`（154 项：unit / env 渲染与权限、JAR / Node ExecStart、端口冲突（进程 / 已配置应用）与自有服务更新、名称/端口/路径校验、无 systemd、启动失败回滚、dry-run 零写入、list 过滤、移除边界与状态清理、其它托管 unit 保护、CLI 与补全接线）。`test-health-offline.sh` 的模块循环断言同步。全量自检 **67 个文件 / 36 个脚本 / 2238 项断言全部通过**。
- 未验证：真实 systemd 主机上的 `systemctl status` / journald 落盘 / `ss` 端口占用探测；离线测试用可控桩覆盖同一路径。

### 2026-11-17 增补：fail2ban（迭代 6）

- 组件：`fail2ban` 注册为 service，与 LNMP / 运行时同级；`--with fail2ban` 或向导第 13 项选择。默认 `FAIL2BAN_ENABLE=no`：安装发行版包并写托管 jail，但停用服务，避免发行版 postinst 自动启动。
- 托管 jail：`/etc/fail2ban/jail.d/99-oneghost.local`（0644，带 `Managed by oneghost` 标记）。`[DEFAULT]` 写 `ignoreip` / `bantime` / `findtime` / `maxretry`；默认 `sshd` / `nginx-http-auth` / `nginx-limit-req` 三个 jail，各自 `enabled = true`。未检测到 sshd / Nginx 时对应 jail 写 `enabled = false`，覆盖发行版默认配置并避免缺日志启动失败。
- 配置：`FAIL2BAN_ENABLE` / `FAIL2BAN_IGNOREIP` / `FAIL2BAN_BANTIME` / `FAIL2BAN_FINDITIME` / `FAIL2BAN_MAXRETRY` / `FAIL2BAN_JAILS` / `FAIL2BAN_JAIL_FILE`；`config check` 拒绝非法开关、空 / 注入型 `ignoreip`、非法时间、越界 `maxretry`、未知 jail 与相对路径。
- SSH 保护：开启前读取 `/etc/ssh/sshd_config` 与 `sshd_config.d/*.conf`。检测到 `PasswordAuthentication yes` 或未显式关闭时中止，要求先确认密钥登录可用，或显式 `--force` / 向导内输入 `yes`。dry-run 只打印告警，不写系统。
- 开关与归属：`FAIL2BAN_ENABLE=yes` 时启动并开机自启；`no` 时只停新装或本脚本托管的服务，不碰用户已有服务。状态记录 `fail2ban-pkg` / `fail2ban-jail` / `fail2ban-enabled` / `fail2ban-version`；卸载只停本脚本启用的服务、卸本脚本装的包、删路径吻合且带托管标记的 jail，用户 `jail.local` 与其它配置保留。
- 接线：`oneghost` 模块加载 / 注册 / 安装计划 / `status` / `--list-versions` / 帮助；`uninstall` 新增 `fail2ban` 范围（含 `all` 与向导第 9 项）；`config show|check` 分组；Tab 补全；安装汇总；`health` 仍只检查既有服务，不额外启停 fail2ban。
- 回归：新增 `tests/test-fail2ban-offline.sh`（105 项：配置默认值与校验、jail 渲染与 ignoreip、缺服务跳过、dry-run 零写入、关闭 / 启用、SSH 密码登录拦截与 `--force`、幂等、卸载只删托管配置、CLI / 向导 / 补全接线）。`test-config-cmd-offline.sh` 的 JSON 项数更新为 68，`test-composer-offline.sh` 的 `uninstall all` 范围同步。全量自检 **69 个文件 / 37 个脚本 / 2343 项断言全部通过**。
- 已实测（开发机 WSL2 Debian 13）：`apt` 安装 fail2ban 1.1.0、开启后 systemd active / enabled、`fail2ban-client status` 正常（本机无 sshd / Nginx，jail 数为 0）、卸载预演与实际卸载均只处理脚本托管内容。
- 未验证：Rocky / EPEL 安装路径与真实 sshd / Nginx 日志下的 jail 过滤 / 封禁动作；离线测试用包管理器 / 服务 / SSH 探测桩覆盖同一路径。

### 2026-11-17 增补：Memcached（迭代 7 第一部分）

- 组件：`memcached` 注册为 service，与 LNMP / 运行时同级；`--with memcached` 或向导第 14 项选择。`status` / 阶段 0 报告会显示版本、运行状态与是否脚本托管。
- 托管 drop-in：`/etc/systemd/system/memcached.service.d/99-oneghost.conf`（0644，带 `Managed by oneghost` 标记）。先 `ExecStart=` 清空发行版命令行，再写 `memcached -m <MB> -p <端口> -l <回环地址> -c <连接数> -U 0`；`User/Group` 按本机实际账号解析（Debian 包创建 `memcache`，RHEL 系为 `memcached`，解析不到时回退 `memcached`）；`Restart=on-failure`。
- 配置：`MEMCACHED_PKG` / `MEMCACHED_UNIT` / `MEMCACHED_DROPIN` / `MEMCACHED_BIND_ADDRESS` / `MEMCACHED_PORT` / `MEMCACHED_MEMORY_MB` / `MEMCACHED_MAX_CONNECTIONS`。绑定地址只接受 `127.*` / `::1`，端口 1-65535，内存 1-65536 MB，最大连接 1-100000；drop-in 必须是绝对路径、无空白且位于 `<unit>.service.d/` 下。
- 安全：Memcached 无认证，默认只监听 `127.0.0.1:11211` 并关闭 UDP（`-U 0`）；不改写发行版 `/etc/memcached.conf` / `/etc/sysconfig/memcached`，也不接管用户自建 drop-in。
- 归属与幂等：本脚本装过的实例记录 `memcached-pkg` / `memcached-dropin` / `memcached-unit` / `memcached-version`；重跑只更新托管 drop-in 并重启。检测到本机已有实例但没有托管记录时只 `service_start_soft`，不写 drop-in、不接管。端口被其它进程占用时拒绝；占用者就是 memcached 自己时允许 restart 接管。
- 失败回滚：drop-in 写入后服务启动失败，会删除本次写入的 drop-in、停用服务、清掉对应状态并 `daemon-reload`，不留下已知起不来的覆盖配置。
- 接线：`oneghost` 模块加载 / 注册 / 安装计划 / `status` / `--list-versions` / 帮助；`health` 增加 `service-memcached` 检查；`upgrade --with memcached` 只升级脚本装过的包并重启；`uninstall` 新增 `memcached` 范围（含 `all` 与向导第 10 项）；`config show|check` 分组与校验；`preflight` 阶段 0 现状；Tab 补全；安装汇总。
- 回归：新增 `tests/test-memcached-offline.sh`（102 项：配置默认值与校验、drop-in 渲染、dry-run 零写入、新装与幂等、沿用既有实例、端口冲突、启动失败回滚、卸载归属、CLI / 健康 / 升级 / 补全接线）。`test-config-cmd-offline.sh` 的 JSON 项数更新为 75。全量自检 **71 个文件 / 38 个脚本 / 2444 项断言全部通过**。
- 已实测（开发机 WSL2 Debian 13）：`apt` 安装 Memcached 1.6.38，systemd `active` / `enabled`，仅监听 `127.0.0.1:11211` TCP（UDP 11211 未监听），进程以 `memcache:memcache` 运行；协议探测返回 `VERSION 1.6.38`，`health` 的 `service-memcached` 为 ok，`status` 标注脚本托管；重复安装幂等；卸载预演与实际卸载均只处理托管 drop-in / 包 / 状态，保留 `/etc/memcached.conf` 与用户 drop-in。
- 未验证：Rocky / EPEL 上的包与账号差异（离线测试用两种账号桩覆盖同一渲染路径）。PostgreSQL 作为迭代 7 后续部分已实现，见下一条。


### 2026-11-17 增补：PostgreSQL（迭代 7 第二部分）

- 组件：`postgresql` 注册为 db，与 LNMP / 运行时同级；`--with postgresql` 或向导第 15 项选择。`status` / 阶段 0 报告显示版本、运行状态、监听地址与是否脚本托管。
- 安装：Debian / Ubuntu 装 `postgresql`，RHEL / Rocky / AlmaLinux 装 `postgresql-server`。Debian 包通常自动建集群，缺失时回退 `pg_createcluster <最新版本> main --start`；RHEL 系首次执行 `postgresql-setup --initdb`。启动后通过 `ALTER SYSTEM SET listen_addresses` / `port` 写 `postgresql.auto.conf`，再重启并 `SHOW` 回读校验；**不改写**发行版 `postgresql.conf` / `pg_hba.conf`。实际端口按「配置端口 → 状态记录端口 → 集群端口」实际连接探测，因为 `pg_lsclusters` 读发行版配置、不反映 `auto.conf`。
- 配置：`POSTGRESQL_PKG_DEBIAN` / `POSTGRESQL_PKG_RHEL` / `POSTGRESQL_UNIT` / `POSTGRESQL_BIND_ADDRESS` / `POSTGRESQL_PORT`。绑定地址只接受 `127.*` / `::1`，端口 1-65535，unit 与包名在写入前校验。
- 归属与幂等：记录 `postgresql-pkg` / `postgresql-version` / `postgresql-unit` / `postgresql-port` / `postgresql-datadir` / `postgresql-settings` / `postgresql-php-pkgs`。重跑只更新回环监听配置；检测到本机已有实例但没有托管记录时只确保服务运行，不改配置、不接管。端口被其它进程占用时拒绝，占用者就是 PostgreSQL 自身时允许重启接管。
- PHP：检测 `/etc/php/*/fpm` 中已安装的版本；Debian 装 `php<ver>-pgsql`，RHEL 装 `php-pgsql`，包名记入状态供卸载。找不到包或安装失败只告警，不中止 PostgreSQL 安装。
- 服务管理：Debian 的 `postgresql.service` 是 meta unit，重启按 `pg_ctlcluster` 逐集群执行，且**只重启 online 集群**，不把用户刻意停掉的集群顺手拉起；RHEL 走 `systemctl` / `service`。
- 备份 / 恢复：`backup` 调用 `pg_dumpall --clean --if-exists`，排除 `postgres` / `template0` / `template1` 并过滤 bootstrap 角色 `postgres` 的 `DROP` / `CREATE`（恢复会话不能删除自己，模板库不能覆盖），再 `gzip`；写 `<备份目录>/pg/pg-all-<时间戳>.sql.gz`（600），元数据增加 `BACKUP_PG_FILE` 并进入 `SHA256SUMS`。托管实例备份失败按失败处理；非托管实例失败只告警、继续备份其它内容。`restore --only db` 会同时导入 MariaDB/MySQL 与 PostgreSQL，按实际端口预检；导入前先终止除 `postgres` / 模板库之外的用户库会话，避免活跃连接阻塞 `DROP DATABASE`，恢复前仍先做安全备份。恢复配置后若 PostgreSQL 在运行，按提示重启使配置生效。
- 升级：`upgrade --with postgresql` 只升级本脚本装过的包并重启；执行前若配置要求数据库备份，会先跑 `pg_dumpall`。跨大版本不做原地 `pg_upgrade`，只能 dump/restore 到新实例。
- 健康：`health` 增加 `service-postgresql`：优先 `pg_isready`，非 systemd 环境按告警处理；集群显示 online 但连接失败、unit 缺失分别告警 / 严重。
- 卸载：只对本脚本安装的实例停服务、卸包与 `pdo_pgsql` 扩展、清状态。Debian 按集群登记 `postgresql@<ver>-<cluster>`；数据目录默认保留，`--purge-data` 也只删有安装记录且含 `PG_VERSION` 的目录；`postgresql.conf` / `pg_hba.conf` / `postgresql.auto.conf` 一律保留。`all` 范围与向导第 11 项已包含 `postgresql`。
- 接线：`oneghost` 模块加载 / 注册 / 安装计划 / `status` / `--list-versions` / 帮助；`config show|check` 分组（JSON 项数 80）；`preflight` 现状；`health`；`upgrade`；`backup` / `restore`；`uninstall`；Tab 补全；安装汇总。
- 回归：新增 `tests/test-postgresql-offline.sh`（112 项：配置校验、实际端口探测（配置 / 状态 / 集群 / 回退）、Debian meta unit 回退、dry-run 零写入、假安装与幂等、沿用既有实例、端口冲突、启动失败保留包归属、`pdo_pgsql`、`pg_dumpall` 备份（模板库排除与 bootstrap 角色过滤）、恢复前终止用户库活跃连接、卸载默认保留数据与 `--purge-data`、非托管保护、CLI / 向导 / 健康 / 升级 / 备份 / 补全接线）。全量自检 **73 个文件 / 39 个脚本 / 2593 项断言全部通过**。
- 已实测（开发机 WSL2 Debian 13 + Rocky Linux 10 systemd 容器）：`apt` 安装 PostgreSQL 17.12；集群 `17/main` online，`pg_isready` 通过；`ALTER SYSTEM` 写入 `postgresql.auto.conf`，端口在 5432 ↔ 5433 间切换后 `SHOW` / 监听端口一致；`backup` 生成 600 的 `pg-all-*.sql.gz` 并进入 `SHA256SUMS`；删库后 `restore --from ... --only db -y --force` 恢复出测试库与全部行；`health` / `status` 按实际端口报告 ok。补充验证：（1）临时安装 PHP 8.4 后脚本自动装 `php8.4-pgsql`，CLI / FPM 均加载 `pdo_pgsql`，PDO 经 unix socket 与 TCP 查询成功，验证后清理 PHP；（2）新建独立 PG17 集群（55432）后用 `restore --only db` 导入备份并读回数据；（3）把 17.12 备份导入临时 PG18.7 实例（PGDG 官方包解压运行，未改系统包）并读回数据，验证 17→18 跨大版本恢复；（4）Rocky 10 容器真实安装 PostgreSQL 16.15，`postgresql-setup --initdb`、systemd active/enabled、`ALTER SYSTEM` 落盘均通过；（5）多角色库（属主 / 只读授权 / TCP 登录）备份恢复后属主、授权与口令登录均保持；（6）保持 `pg_sleep` 活跃连接时恢复，导入前自动终止非 `postgres` / 模板库会话，恢复成功且数据回到备份点；（7）100 万行 / 95 MB 表备份为 22 MB gzip，备份与恢复各约 3 秒，恢复后行数、`sum(id)` 与逐行 MD5 校验和一致；（8）备份 `SHA256SUMS` 全量校验通过，`restore --list` / `--dry-run` / 非法来源拒绝符合预期；（9）Rocky 10 容器中完成真实卸载：默认保留 `/var/lib/pgsql/data` 与 `postgresql.auto.conf`，重装后数据可读回；`--purge-data` 删除数据目录且删除前自动打包；Debian 开发机卸载 dry-run 正确选择 `postgresql@17-main`。实测同时修复：`pg_lsclusters` 不反映 `auto.conf` 的端口误判、`pg_dumpall --clean` 的模板库 / `postgres` 角色恢复冲突、恢复预检仍用配置端口、活跃连接阻塞 `DROP DATABASE`。
- 未验证：SELinux Enforcing 主机。开发机 WSL 内核虽加载 SELinux LSM，但策略处于 permissive（`enforce=0`）且无 refpolicy，无法在不影响整机的前提下验证 Enforcing 行为；离线测试用服务、SQL、包管理与二进制桩覆盖其余失败路径。

### 2026-11-17 增补：阶段 2 菜单分组与 fail2ban 默认值修复

- 菜单重排为分组平铺：Nginx / PHP / Composer → MariaDB / MySQL / PostgreSQL → Redis / Memcached → Node.js / JDK / Maven → 站点 / HTTPS / fail2ban。`x` 单独作为「清除数据库选择 / 解锁互斥」，不再占用组件序号；锁定提示从「输入 11」改为「输入 x」。
- 分发序号同步：3 Composer、4 MariaDB、5 MySQL、6 PostgreSQL、7 Redis、8 Memcached、9 Node.js、10 JDK、11 Maven、12 站点、13 HTTPS、14 fail2ban；无效键提示改为 `1-14 / x`。
- 修复 `configure_fail2ban` 默认值展开：`$(FAIL2BAN_IGNOREIP:-127.0.0.1/8 ::1)` 改为 `${FAIL2BAN_IGNOREIP:-127.0.0.1/8 ::1}`，避免接管单字符时执行命令、`ignoreip` 变成空值。
- 回归：`test-menu-flow-offline.sh` 增至 81 项（菜单顺序、x 解锁、分发接线、ignoreip 默认值、安装成功退出规则）；`test-postgresql-offline.sh` 的向导菜单断言同步为 `menu_item 6`；`test-system-baseline-offline.sh` 在最小容器中提供假 `sysctl`，避免环境缺命令造成假失败。全量自检 **73 个文件 / 39 个脚本 / 2593 项断言全部通过**。

### 2026-11-17 增补：Redis 8 只构建核心

- 现场：Redis 8.10.3 顶层默认目标 `make build` 会尝试构建 RedisJSON / RediSearch / RedisBloom / RedisTimeSeries，源码包未带 Rust/Cargo 子模块时核心 `redis-server` 已编出但 `make` 仍以模块失败退出。
- 修复：改为 `make -C src` 构建核心、`make -C src PREFIX=... install` 安装核心；本脚本只用 `redis-server` / `redis-cli`，不依赖 Redis 模块。Redis 7.x 同样兼容。
- 验证：Rocky 10 容器中通过真实 `_redis_source_install 8.10.3` 编译、安装、启动并 `PING` 成功；离线断言新增“只构建 src/ 核心”。
- 回归：`test-redis-offline.sh` 增至 67 项；全量自检 **73 个文件 / 39 个脚本 / 2593 项断言全部通过**。

### 2026-11-17 增补：安装成功后退出主菜单

- 规则：交互主菜单里「1 安装/修改组件」成功（`ACTION=menu` 且退出码 0）后打印提示并 `exit 0`；升级、卸载、数据库升级、备份/恢复、状态、健康检查等其它动作仍返回菜单。
- 失败仍保留菜单并显示动作退出码，方便修复后重试；取消（`q` / Ctrl-C）仍按现有 130 退出。
- 回归：`menu_should_exit_after_action()` 覆盖安装成功/失败与 7 类其它动作；`test-menu-flow-offline.sh` 增至 81 项；全量自检 **73 个文件 / 39 个脚本 / 2593 项断言全部通过**。

### 2026-11-18 增补：站点管理（site）

- 新动作：`site list|show|set|remove`。只接管首行带 `Managed by oneghost` 的 vhost；`list` / `show` 只读，普通用户即可执行，`set` / `remove` 需要 root。
- `set`：未给出的项沿用站点状态记录（根目录 / PHP 版本 / 静态 / 伪静态 / pool），最终仍走 `vhost_add`，因此保留 PHP 降级拒绝、HTTPS 重建与旧 pool 清理等既有校验；`--static` 与 `--php-version` 互斥。
- `remove`：删除 vhost / PHP 片段 / 伪静态片段 / FPM pool / 证书目录（先打包到备份目录）与 `vhost-*` / `cert-*` 状态；站点根目录默认保留，`--purge-dir` 先打包再删，且要求现场输入 `yes`（`-y` 不足，自动化可加 `--force`），路径必须位于 `WEB_ROOT_BASE` 下且不能是 ACME 验证目录。已填写规则的自定义伪静态保留。acme.sh 里的续期记录不自动删除，日志提示用 `uninstall --with https --domain` 清理。
- 回滚：删除后 `nginx -t` 失败时，按删除前备份恢复本次删掉的配置文件，避免留下半删状态。
- 接线：`oneghost` 的 `site` 独立参数空间（`SITE_ARGS`）、只读 / root 白名单（`site list|show`）、帮助与示例；`tools/oneghost-completion.bash` 增加子命令与选项补全；README 命令表。
- 回归：新增 `tests/test-site-cli-offline.sh`（87 项：list/show 输出、set 参数沿用与冲突、非托管拒绝、remove 默认保留目录与状态清理、自定义伪静态保留、nginx 校验失败还原、`--purge-dir` 输入 yes / `--force` / 越界拒绝、CLI 与补全接线）。全量自检 **79 个文件 / 45 个脚本 / 2935 项断言全部通过**。

### 2026-11-19 增补：PostgreSQL 大版本选择

- 配置：新增 `POSTGRESQL_VERSION`（默认 `auto`）与 `POSTGRESQL_VERSION_CHOICES`（默认 `auto 18 17 16`）；CLI 增加 `--postgresql-version`，向导 PostgreSQL 项在加入清单前询问版本，`config show` / `list-versions` / 帮助与补全同步。
- 行为：`auto` 保持原样，继续使用发行版包；显式大版本装版本化包（Debian `postgresql-<ver>`，RHEL `postgresql<ver>-server`）。只有发行版仓库找不到版本化包时才启用 PGDG 官方仓库：apt 写 `signed-by` 源并导入 `ACCC4CF8` 公钥，RPM 写 `pgdg-common` + `pgdg<ver>` 仓库并导入 `B408B40D20` 公钥；两者都先校验固定指纹，源文件带托管标记，已存在的非托管同名文件拒绝覆盖。
- 服务：RHEL 显式版本使用 `postgresql-<ver>` unit 与 `/var/lib/pgsql/<ver>/data`，首次执行版本化 `postgresql-<ver>-setup initdb`；Debian 用 `pg_createcluster <ver> main --start`。查询版本、数据目录、启动 / 重启与 SQL 工具都优先走 `/usr/pgsql-<ver>/bin` 或 `/usr/lib/postgresql/<ver>/bin`，只操作目标大版本的集群。
- 状态与安全：安装后记录 `postgresql-major`，配置仍为 `auto` 时 status / 重跑 / 卸载也按该大版本识别实例；已装实例与请求大版本不一致时拒绝安装，提示先 `pg_dumpall` 备份并停用旧实例；卸载只清理状态记录且带托管标记的 PGDG 源文件 / 公钥。
- 验证：`tests/test-postgresql-offline.sh` 覆盖版本归一化与非法值拒绝、Debian / RHEL 版本化包与 unit、PGDG 源与指纹失败中止、非托管文件拒绝覆盖、跨大版本冲突、dry-run 零写入、卸载清理（209 项通过）。已在 Debian 13 一次性容器联网实装 PostgreSQL 16.16：发行版仓库无 `postgresql-16` 时自动写入 PGDG apt 源与 keyring、指纹校验通过、集群 `16/main` online、`ALTER SYSTEM` 后实际监听 `127.0.0.1:5432`。尚未在 RHEL 实机联网验证 PGDG RPM 安装；上线前请在目标发行版先 `--dry-run`，再实装验证仓库可达性与公钥指纹。

### 2026-11-19 增补：JDK 安全基线告警（P1）

- 背景：OpenJDK 2026-11-17 公告 CVE-2026-114938（Java4Shell），影响 OpenJDK 17.0.6 及以上的 x86-64 AVX-512 VBMI 路径；ARM64 不受影响。修复构建为 17.0.21.1 / 21.0.13.1 / 25.0.5.1（27.0.1.1 一并登记）。
- 数据：新增 `config/security.conf`，按分支维护 `JDK_SECURITY_MIN_<branch>`、`JDK_SECURITY_ADVISORY_<branch>`、受影响架构与 CPU 指令集；文件由方案版本统一更新，不复制到 `--config` 副本。用户开关在 `versions.conf` 的「健康检查」段：`JDK_SECURITY_CHECK`（默认 yes）、`JDK_SECURITY_ALERT_LEVEL`（warn | crit）。
- 检查：`health` 扫描 `RUNTIME_PREFIX/jdk/*`，包含历史残留目录与 `current`；版本优先读 `.oneghost-version`，缺失时执行 `bin/java -version`。同一分支的多个目录合并为一项，取最低版本与基线比较。
- 版本解析（2026-11-20 修正）：分支取「第一个数字段」（21.0.13+9 → 21），不再用 `${v%%.*}`——那样 21.0.13+9 会变成键 `JDK_SECURITY_MIN_21.0.13+9` 而整段跳过。基线比较先剥离 Adoptium 构建号（`+9` / `+LTS`）再补到四段用 `sort -V`：`21.0.13+9` 判为 `21.0.13.0.0`，**不**视为等效于公告的 `21.0.13.1`（公告写 .1 就要求真的到 .1，否则继续告警）；基线只给主版本（如 `"21"`）时该分支任何版本都达标。
- 判定：低于基线且当前为受影响架构 / CPU 时为 `warn`；`JDK_SECURITY_ALERT_LEVEL=crit` 时升级为 `crit`。ARM64 或缺少 AVX-512 指令集时为 `ok`，detail 说明“当前硬件不受该 CVE 影响，仍建议升级”；无法读取 cpuinfo 时按受影响处理并注明。未安装 JDK 或关闭检查时只记 `skip`。
- 告警：复用 `health_notify` 与 12 小时节流，key 为 `security-jdk-<branch>`；detail 带 CVE、当前最低版本、基线与托管目录。只读，不自动升级、不修改 JVM 参数；升级仍需管理员执行 `upgrade --with jdk` 并重启 Java 服务。
- 接线：`oneghost` 模块加载 `jdk_security`、`health` 调用基线检查、`ws_init` 与 `config` 子命令加载 `security.conf`；`config show` 新增「JDK 安全基线」分组，`config check` 校验开关、级别与版本格式；README 与帮助同步。
- 回归：新增 `tests/test-jdk-security-offline.sh`（45 项：基线数据、架构 / 指令集判定、版本读取与历史目录、warn / ok / crit / skip、JSON、告警键、接线）。`test-health-offline.sh` 97 项、`test-config-cmd-offline.sh` 142 项通过。全量自检 83 个文件 / 48 个脚本 / 3291 项断言；唯一失败为既有 `test-supply-chain-offline.sh`（aarch64 容器环境，已在改动前复现），本次相关项均通过。
- 未覆盖：非本脚本托管的 Java 进程及其自带 JDK、容器内应用自带运行时；这些需要后续扫描进程 / app 配置，不在 P1 范围。


### 2026-11-19 增补：仓库二进制与精确版本锁定（P2）

- 配置：新增 `NGINX_METHOD=source|repo`（默认 `source`）、`NGINX_VERSION_POLICY=branch|pin`（默认 `pin`）、nginx.org 仓库地址 / 公钥指纹 / keyring / 源文件路径与 `NGINX_SOURCE_FALLBACK`。`--nginx-method` 同步到 CLI、向导展示、`config show/check` 与补全。
- 版本语义：`pin` 要求完整补丁号；安装时解析包管理器中的完整包版本并写锁定。apt 写 `/etc/apt/preferences.d/oneghost-nginx.pref`（托管标记、精确版本、优先级 1001），dnf 使用 versionlock（插件缺失时自动尝试安装，添加后回读确认）。`branch` 只安装当前解析版本，不写持久锁。
- Nginx repo：按目标版本选择 stable / mainline 官方仓库；下载 `nginx_signing.key` 后按固定指纹 `8540A6F18833A80E9C1653A42FD21310B49F6B46` 校验，再导入 apt keyring 或 RPM。安装后用 `nginx -V` 检查 SSL / HTTP2 / realip 必要模块，可选模块缺失只告警。
- 配置接管：首次 repo 安装会把发行版主配置备份为 `nginx.conf.oneghost-pkg-orig`，再写脚本模板；非托管主配置不会被静默覆盖。`nginx.service` 描述区分 source / package。
- 升级 / 卸载：repo + pin 的 Nginx 在 `upgrade` 中显示“已锁定，跳过”；修改配置并重跑 install 才会换版本。卸载 repo 范围会释放 pin、删除本脚本导入的仓库文件，并卸载状态记录的包；`--keep-packages` 时保留包。
- 验证：新增 `tests/test-nginx-repo-offline.sh`（51 项：版本语义、apt / dnf 候选解析、精确安装、pin 写入/拒绝非托管/释放、Nginx source/repo 分发、stable/mainline 仓库文件和接线）。`test-config-cmd-offline.sh` 的 JSON 项数更新为 116。全量自检 85 个文件 / 49 个脚本 / 3341 项断言；唯一失败为既有 `test-supply-chain-offline.sh`（aarch64 容器环境）。
- 已实测（Debian 13 arm64 容器）：nginx.org 公钥指纹校验通过；apt 解析并安装 `nginx 1.30.8-1~trixie`；`nginx -V` 含 SSL / HTTP2 / realip / stream / slice / secure_link 等模块（官方包未带 `--with-pcre-jit`，脚本未将其列为必需）；`/etc/apt/preferences.d/oneghost-nginx.pref` 将候选固定为指定版本（Pin-Priority 1001），用生成的主配置执行 `nginx -t` 通过，发行版主配置备份文件存在。
- 未验证：RHEL RPM 实装与 versionlock 全链路、x86_64 包、真实站点 / HTTPS 流量。上线前先在目标发行版用 `--dry-run` 检查，再实装并核对 `nginx -V`。


### 2026-11-19 增补：PHP 核心包与运行时精确版本（P3）

- 配置：新增 `PHP_VERSION_POLICY`（默认 `branch`）、`NODE_VERSION_POLICY` / `JDK_VERSION_POLICY` / `MAVEN_VERSION_POLICY`（默认 `branch`）；`config show|check` 增加策略项与校验，JSON 项数为 127。
- PHP：`PHP_VERSION_POLICY=pin` 要求完整补丁号（如 `8.4.14`）。核心包 `cli/fpm/common/mysql` 逐包解析到同一上游补丁并精确安装，随后写多包 apt preferences / dnf versionlock；PECL/扩展包不跟随 PHP 补丁锁定。`branch` 模式保留原有行为；完整版本在 branch 下只做本次精确安装、不写持久锁。
- 运行时：Node.js / Maven 完整版本直接按版本目录安装；JDK 完整版本使用 Adoptium 当前可解析的构建，下载仍走 feature 主版本的 API，安装目录与状态记录完整版本。历史 JDK 构建若 Adoptium API 已不再暴露会失败并提示改用主版本，不伪造 URL。
- 升级：PHP 或运行时状态记录 `version-<component>-policy=pin` / `runtime-<id>-policy=pin` 时，`upgrade` 显示“已锁定，跳过”；修改配置并重跑 install 才会换版本。PHP 从 pin 改回 branch 会释放旧锁定。
- 接线：`oneghost` 的 PHP 计划保留完整版本、vhost 仍使用 `major.minor`；PHP 安装接受完整版本并按分支使用包名；runtime 安装记录策略状态；README 与帮助同步。
- 回归：新增 `tests/test-php-pin-offline.sh`（6 项：核心包精确安装、多包锁定、状态与策略）；`test-runtime-offline.sh` 增至 212 项；`test-config-cmd-offline.sh` 142 项通过。全量自检 86 个文件 / 50 个脚本 / 3356 项断言；唯一失败为既有 `test-supply-chain-offline.sh`（aarch64 容器环境）。
- 已实测：sury 仓库 `php8.4-cli/fpm/common/mysql` 均可解析到 `8.4.28-2+0~deb.sury.org.1+debian13`，多包 `.pref` 写入后 `apt-cache policy` 优先级为 1001；Node.js `v24.11.0` 与 Maven `3.9.16` 的完整版本下载 URL 可达；Adoptium 当前 latest 接口返回 `21.0.13+9`（不是历史 `.1` 构建）。
- 未验证：真实 PHP 8.4.x 核心包完整安装、Node/JDK/Maven 完整版本安装、JDK 历史构建；Adoptium feature/latest API 不暴露的历史构建会按设计失败，RHEL versionlock 全链路仍需目标机验证。


### 2026-11-20 增补：PHP 安全基线告警

- 背景：2026-10-21 PHP2Shell（CVE-2026-109618/109619）与 2026-11-19 PHP-FPM 请求走私等安全版（CVE-2026-129289/115560）均影响 PHP 8.2–8.5；最低修复版本为 8.2.36 / 8.3.37 / 8.4.28 / 8.5.13。
- 数据：`config/security.conf` 增加 `PHP_SECURITY_MIN_82..85` 与 `PHP_SECURITY_ADVISORY`；`versions.conf` 增加 `PHP_SECURITY_CHECK`（默认 yes）和 `PHP_SECURITY_ALERT_LEVEL`（warn | crit）。
- 检查：`health` 扫描 `/etc/php/<branch>/fpm` 及 `php` CLI，优先 `php<branch> -v` / `php-fpm<branch> -v`；同一分支只报一项。低于基线默认 warn，`PHP_SECURITY_ALERT_LEVEL=crit` 时升级为 crit；版本无法识别或没有基线数据分别给出 warn / skip。
- 告警：复用 `health_notify` 与 12 小时节流，key 为 `security-php-<branch>`；detail 指明当前版本、最低修复版本和升级命令。只读，不自动升级；PHP 升级后需重启对应 FPM。
- 接线：`oneghost` 加载 `php_security`、`health` 调用检查、`config show|check` 增加 PHP 安全基线分组与校验；README 同步。
- 回归：新增 `tests/test-php-security-offline.sh`（27 项：基线、分支边界、未知版本、严格模式、JSON、告警键、接线）；`test-jdk-security-offline.sh` 45 项、`test-config-cmd-offline.sh` 142 项通过。全量自检 88 个文件 / 51 个脚本 / 3387 项断言全部通过；`test-supply-chain-offline.sh` 已改为自带 `file://` curl 桩，不再依赖宿主机安装 curl。
- 未覆盖：容器内独立 PHP / 应用自带运行时；不自动修改 `session.*`、`memory_limit` 等缓解参数。

### 2026-12-13 增补：安全审计与生产默认性能

- 安全修复：`postgresql_psql` 原先把库名与 SQL 拼进 `su -c` 命令串，库名里一个单引号就能在 postgres 账号下执行任意命令；改为参数经环境变量传入、SQL 走 stdin，并先校验库名格式。凭据仍统一走 `MYSQL_PWD` 环境变量，不进入命令行与日志。
- 数据库：InnoDB buffer pool 不再固定 4G 封顶，按 MemTotal 分档放宽到 8G / 16G / 32G；单实例仍可显式 `DB_INNODB_BUFFER_POOL`。
- 内核参数：新增 `net.core.netdev_max_backlog`、`net.ipv4.ip_local_port_range`、`tcp_tw_reuse`、`tcp_slow_start_after_idle`、`tcp_fastopen`、`tcp_congestion_control=bbr`、`net.core.default_qdisc=fq`（`-` 前缀容忍内核不支持）、`vm.max_map_count`。
- Nginx：`keepalive_requests 1000`、`client_header_buffer_size`、`large_client_header_buffers`、`gzip_static` 与更多 `gzip_types`；站点为构建产物目录（`/assets`、`/static`、`/build`、`/dist`、`/_next/static`、主题 assets）单独给 1 年 `immutable` 缓存，通用静态仍 30 天且不在子级 `location` 加 `add_header`（保持安全头继承）。
- PHP-FPM：`pm.max_children` 改为按常驻 RSS（默认 48MB，`PHP_FPM_CHILD_RSS_MB` 可覆盖）推导，4G / 单站点从 8 提升到 34；硬性内存预算仍由 `vhost_php_budget_check` 告警。
- Redis 源码版：写入 `lazyfree-lazy-*`（按大版本判断）、`tcp-keepalive 300`、`repl-backlog-size 8mb`。
- 状态与测试：`status` 显式 `return 0`，避免可选分支失败污染退出码；`test-self-update` 不再打到真实仓库（`ws_su_git` 指向测试桩），`test-security-hardening` 按 location 段落断言缓存策略。干净容器与「已装 MariaDB + Redis + Valkey」容器中 selfcheck 均为 **68 / 68、4981 项断言全部通过**。

