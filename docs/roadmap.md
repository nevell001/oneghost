# OneGhost 迭代路线图

> 更新：2026-12-13　当前版本基线：1.3.0（测试数量随增删变化，以 `bash tools/selfcheck.sh` 实际输出为准）
>
> 原则：先补齐运维闭环，再扩应用交付，最后评估生态组件。每个迭代独立发布、独立回滚，并同步 README / startup-flow / 测试。

## 状态总览

| 迭代 | 主题 | 建议版本 | 状态 |
|---|---|---|---|
| 1 | 备份闭环（备份范围 / 保留 / 定时 / restore） | 1.1.0 | 已完成（`5d28694`、`89cb350`） |
| 2 | 健康检查与告警 | 1.1.x | 已完成（`a7dd24e`） |
| 3 | 系统基线（sysctl / swap / 安全更新） | 1.1.x | 已完成（`009dde9`） |
| 4 | Composer | 1.2.0 | 已完成（`115d930`） |
| 5 | Node / Java 应用服务模板 | 1.2.0 | 已完成（`a6e22fb`） |
| 6 | fail2ban | 1.2.x | 已完成（`18c60ff`） |
| 7 | Memcached 与 PostgreSQL | 2.0 评估 | 已完成（Memcached `0fe1fc7`；PostgreSQL `7e08746`，实测修复 `cb11475`） |
| 8 | 可选增强（Adminer / Brotli / HTTP3） | 2.0 评估 | 待决策 |

> **关于「建议版本」列**：这一列记录的是当时的规划设想，不是实际发布记录。
> 项目实际长期停在 1.0.0，各迭代成果都在同一版本线上累积而未逐个发版。
> 2026-11-22 起统一按语义化版本管理：主命令更名（`oneghost`）与站点迁移 /
> 自动建库 / 升级回滚 / 慢请求聚合等向后兼容的新增能力，一并作为 **1.1.0**
> 发布，对应 `VERSION` 文件当前值。后续迭代再按实际变更性质递增版本号，
> 不再回溯对齐本列的历史设想。

## 迭代 1：备份闭环（已完成）

**交付**
- `lib/backup.sh`：配置 + 数据库 + 可选站点统一备份，生成 `MANIFEST.txt` / `.backup-meta` / `SHA256SUMS`。
- 保留策略：`BACKUP_KEEP_DAYS` / `BACKUP_KEEP_COUNT`，只处理 `BACKUP_ROOT/run-*`。
- 定时任务：`BACKUP_SCHEDULE=yes` 时由 `install` / `refresh` 维护 `oneghost-backup.timer`，cron 兜底。
- `restore`：`--list` / `--from` / `--latest-backup` / `--only all|db|config|sites`；恢复前安全备份，配置恢复跑 `nginx -t` 并失败回滚。
- 安全：备份目录 700；清单 / 哈希 / 数据库 / 站点 600；恢复交互输入 `yes`，`-y` 需配合 `--force`。

**配置**
```bash
BACKUP_SCHEDULE="yes"
BACKUP_TIME="*-*-* 02:40:00"
BACKUP_KEEP_DAYS="7"
BACKUP_KEEP_COUNT="14"
BACKUP_INCLUDE_SITES="no"
BACKUP_SITE_EXCLUDES="_acme */cache/* */logs/* */node_modules/* */vendor/bundle/*"
```

**验证**
- 离线：`tests/test-backup-restore-offline.sh`（49 项）；全量 1831 项通过。
- Smoke：Rocky 10 容器真实入口备份 → 删表 → `restore --only db` → 数据回读；`oneghost-backup.timer` 可 enable，手动启动 service 生成 `BACKUP_KIND=scheduled` 备份并通过 SHA256。
- 未验证：大数据量 / 大站点目录的备份时长与磁盘占用、跨版本配置恢复、纯 cron 主机的实际触发。

## 迭代 2：健康检查与告警（已完成）

**交付**
- `lib/health.sh`：Nginx / PHP-FPM / DB / Redis 服务、80/443、根分区、内存、证书剩余天数、最近完整备份、待重启标记。未安装组件记 SKIP；已安装未运行记严重；unit 缺失记告警。
- 输出：文本 `[ OK ] / [WARN] / [FAIL] / [SKIP]` 与 `--json`（`status` / `exit_code` / `generated_at` / `checks[]`）；退出码 `0` 正常、`1` 告警、`2` 严重（1.3.0 起告警改为返回 `0`，只保留 `0` 正常或告警 / `2` 严重，见 README 升级说明）。
- 只读：`health` 走 `OG_READONLY_RUN=1`，不创建日志 / 备份 / 状态目录，无需 root。
- 告警：告警 / 严重项复用 `notify_send`，按 `health-<检查项>` 节流，同一问题 12 小时（`NOTIFY_THROTTLE_SECONDS`）不重复推送。
- 定时：`install` / `refresh` 维护 `oneghost-health.service` + `oneghost-health.timer`（`Persistent=true`、随机延迟），无 systemd 时告警跳过；卸载 `oneghost` 范围清除单元。
- 接线：CLI 帮助 / 动作分发 / 只读白名单、`selfupdate` 的 `refresh`、`uninstall` 计划、bash 补全。

**配置**
```bash
HEALTH_SCHEDULE="yes"
HEALTH_TIME="*-*-* 07:00:00"
HEALTH_RANDOM_DELAY="15m"
HEALTH_CHECK_PORTS="yes"
HEALTH_DISK_WARN="85"
HEALTH_DISK_CRIT="95"
HEALTH_MEM_WARN="90"
HEALTH_MEM_CRIT="98"
HEALTH_CERT_WARN_DAYS="14"
HEALTH_CERT_CRIT_DAYS="7"
HEALTH_BACKUP_WARN_HOURS="36"
HEALTH_BACKUP_CRIT_HOURS="72"
```

**验证**
- 离线：新增 `tests/test-health-offline.sh`（97 项：阈值与退出码 / JSON / 服务缺失与停止 / 证书与备份过期 / 告警节流键 / 只读不建目录 / timer 安装与无 systemd 降级）；`test-config-cmd-offline.sh` 的 JSON 项数更新为 54。全量 **61 个文件 / 33 个脚本 / 1928 项断言全部通过**。
- 实测（开发机）：`bash oneghost health` 输出文本报告、退出码 1（存在未生成备份的告警项）；`--json` 输出合法 JSON，`status=warning` / `exit_code=1`。（1.3.0 起改为告警返回 0，`exit_code` 同步为 0。）
- 未验证：真实 systemd 容器内停服后退出码 2 与 webhook 实投（本机 Docker Hub 拉取超时；离线测试已用桩覆盖停止服务 → 严重 → `notify_send` 的同一路径），`systemctl start oneghost-health.service` 的实机触发。

## 迭代 3：系统基线（已完成）

**交付**
- `lib/sysbaseline.sh`：sysctl / swap / 自动安全更新，install 与 refresh 共用；每项失败只告警，不阻断组件安装。
- sysctl：托管 `/etc/sysctl.d/99-oneghost.conf`（`vm.overcommit_memory=1`、`net.core.somaxconn=65535`、`net.ipv4.tcp_max_syn_backlog=65535`、`fs.file-max=1048576`、`vm.swappiness=10`）并立即 `sysctl -p`；用户同名文件无托管标记时只写 `.oneghost.dist`。
- swap：`SWAP_SIZE` 非空时 `fallocate`（失败退回 `dd`）+ `mkswap` + `swapon`，fstab 写一条带托管标记的记录；重复执行不重复写，托管条目重复时去重；用户 swap 条目 / swapfile 不动。
- 安全更新：`AUTO_SECURITY_UPDATES=yes` 时安装 `unattended-upgrades` / `dnf-automatic`，只做安全更新、不自动重启；Debian 写托管 apt drop-in，RHEL 写托管配置 + systemd drop-in（不改发行版 `/etc/dnf/automatic.conf`）；脚本启用的 timer 与原本已启用的分开记录。
- health：新增 `updates` 检查，启用自动安全更新后用本地索引提示待安装的安全更新。
- 卸载：`un_plan_baseline` 只登记托管 sysctl 文件、托管 swap（fstab 条目 + swapfile）与托管安全更新配置；用户配置不进入清单。

**配置**
```bash
SYSCTL_TUNE="yes"
SWAP_SIZE=""
AUTO_SECURITY_UPDATES="no"
```

**验收**
- 离线：`tests/test-system-baseline-offline.sh`（83 项：sysctl 渲染 / 幂等 / 用户文件不覆盖、swap 创建 / fstab 去重 / 用户条目保留、dry-run 零写入、安全更新托管配置与 owned/preexisting、health 提示、卸载计划）。全量 **63 个文件 / 34 个脚本 / 2011 项断言全部通过**。
- 实测（开发机）：`config show` 出现「系统基线」分组，`config check` 30/0；`health --json` 新增 `updates` 检查（默认 skip）。
- 未验证：真实 systemd 容器内重跑两次后 `sysctl -p` / `swapon --show` 无重复项、Redis 启动 overcommit 警告消失（本机 Docker Hub 拉取超时；离线测试用桩覆盖幂等与 fstab 去重）。

## 迭代 4：Composer（已完成）

**交付**
- `lib/composer.sh`：可选组件 `composer`，注册在 PHP 之后（依赖 `php`）；固定完整版本 + `COMPOSER_SHA256`，下载后强制校验，哈希不符立即中止并删除坏缓存。
- 安装：下载到 `${SRC_CACHE_DIR}/composer/composer-<ver>.phar`，命中缓存先核对哈希；复制到目标目录临时文件 → 执行 `--version` 自检 → 原子替换 `/usr/local/bin/composer`，失败不破坏已有版本。
- 幂等与归属：已托管且版本 / 哈希吻合直接跳过；用户自装的同版本文件保留、不接管、不写状态；`--force` 覆盖前先备份为 `<bin>.oneghost.bak.<时间戳>`。
- 升级：不自动 `self-update`；`upgrade --with composer` 只按配置把托管文件重钉到 `COMPOSER_VERSION`，非托管 / 已被 self-update 修改的实例跳过。
- 卸载：`uninstall --with composer` 仅在 `state/composer-bin` 路径一致且哈希或版本仍吻合时删除那一个文件；缓存保留，非托管文件保留并在清单点名。
- 接线：`oneghost` 的 `--with` / `--composer-version` / 帮助 / 模块加载 / 注册 / 状态 / 计划 / `--list-versions`；`upgrade`、`uninstall`（含向导第 8 项与 `all` 范围）、安装完成汇总、`config show|check|path`、Tab 补全。

**配置**
```bash
COMPOSER_VERSION="2.11.3"
COMPOSER_VERSION_CHOICES="2.11.3"
COMPOSER_SHA256="dd158c0afd41d15fac89e1b4e47b5d42911fe316c3687cd5edac98319b25d028"
COMPOSER_DOWNLOAD_BASE="https://getcomposer.org/download"
COMPOSER_BIN="/usr/local/bin/composer"
COMPOSER_CACHE_SUBDIR="composer"
```

**验收**
```bash
sudo bash oneghost install --with composer
composer --version
sudo bash oneghost uninstall --with composer --dry-run
```

- 离线：新增 `tests/test-composer-offline.sh`（73 项：固定版本 / SHA256、PHP 缺失中止且不下载、哈希不符中止并清缓存、未配置哈希中止、dry-run 零写入、安装与幂等不重复下载、缓存复用、非托管同版本保留、托管卸载项与状态清理、self-update 后不删除、CLI / 升级 / 卸载 / 补全接线）。`test-config-cmd-offline.sh` 的 JSON 项数随新配置更新为 61。全量 **65 个文件 / 35 个脚本 / 2084 项断言全部通过**。
- 实测（开发机）：`config show` 出现「Composer」分组；配置校验覆盖版本格式 / 64 位 SHA256 / HTTPS 下载源。
- 未验证：真实 `getcomposer.org` 下载与哈希（开发机下载超时；离线测试用可执行假 phar 覆盖下载 → 校验 → 自检 → 原子替换 → 归属的同一路径）、真实 `composer --version` 与 `uninstall --with composer --dry-run` 的目标机执行。

## 迭代 5：Node / Java 应用服务（已完成）

**交付**
- `lib/app.sh`：新 `app` 动作 `add|list|remove`，类型 `jar` / `node`；生成 `oneghost-<name>.service` 与 `/etc/oneghost/apps/<name>.env`。
- unit：`WorkingDirectory` / `EnvironmentFile` / `ExecStart` / `Restart=always` / `RestartSec=3s`；stdout/stderr 写 journald，`SyslogIdentifier=oneghost-<name>`；env 记录 `APP_NAME` / `APP_PORT`（640，unit 644）。
- 端口：写盘前用 `ss` / `netstat` 检查；被其他进程或另一个已托管应用（即使未启动）占用时拒绝并显示占用者；本应用自己的旧服务占着同一端口时允许更新并 `restart`。
- 校验：名称（小写字母/数字/`-`/`_`，32 字符）、端口 1-65535、入口/工作目录/解释器均为存在且可用的绝对路径；全部在写入前完成。
- 安全：只写托管文件；非托管 unit / env 默认拒绝，`--force` 覆盖前备份；启动失败摘掉 enable 软链并按本次写入回滚；dry-run 零写入。
- 卸载边界：`app remove` 只 `disable --now` 并删除带托管标记的 unit / env 与状态；应用目录、数据、日志保留；非托管 unit 拒绝删除，手工改过标记的 env 保留。
- 归属区分：`app list/remove` 用 `# oneghost-app-type=` 识别应用 unit，不会误删 `oneghost-renew.service` 等其它托管服务。
- 接线：`oneghost` 的 `app` 参数空间 / 只读白名单（`app list` 无需 root）/ 模块加载 / 分发 / 帮助 / `status` 列表；Tab 补全（子命令 / 选项 / 类型）。

**验收**
```bash
sudo bash oneghost app add --type jar --name demo --jar /opt/demo/app.jar --port 8080
systemctl status oneghost-demo
journalctl -u oneghost-demo -f
sudo bash oneghost app remove --name demo --dry-run
```

- 离线：新增 `tests/test-app-service-offline.sh`（154 项：JAR / Node unit 渲染、环境文件与权限、端口冲突（进程 / 已配置应用）与自有服务更新、名称/端口/路径校验、无 systemd、启动失败回滚、dry-run 零写入、list 只列 app、移除边界与状态清理、其它 OneGhost 托管 unit 保护、CLI 与补全接线）。全量 **67 个文件 / 36 个脚本 / 2238 项断言全部通过**。
- 未验证：真实 systemd 主机上的 `systemctl status` / 日志落盘 / 端口占用探测；离线测试用可控桩覆盖同一路径。

## 迭代 6：fail2ban（已完成）

**范围**
- 安装 fail2ban，写托管 `jail.d/99-oneghost.local`。
- 默认只启用 `sshd` 与 `nginx-http-auth` / `nginx-limit-req`；`ignoreip` 从配置读取。
- 默认 `FAIL2BAN_ENABLE=no`，开启前确认 SSH 登录方式，避免锁死。

**实现**
- `lib/fail2ban.sh`：发行版包安装 + 托管 jail 渲染；`[DEFAULT]` 写 `ignoreip` / `bantime` / `findtime` / `maxretry`，各 jail 独立 `enabled = true`。未检测到 sshd / Nginx 时对应 jail 写 `enabled = false`，覆盖发行版默认配置并避免因缺日志启动失败。
- 配置：`FAIL2BAN_ENABLE` / `FAIL2BAN_IGNOREIP` / `FAIL2BAN_BANTIME` / `FAIL2BAN_FINDITIME` / `FAIL2BAN_MAXRETRY` / `FAIL2BAN_JAILS` / `FAIL2BAN_JAIL_FILE`；`config check` 校验开关、时间格式、重试阈值、jail 白名单与路径。
- SSH 保护：读取 `/etc/ssh/sshd_config` 与 `sshd_config.d/*.conf`；检测到 `PasswordAuthentication yes` 或未显式关闭时中止，要求先确认密钥登录可用，或显式 `--force` / 向导内输入 `yes`；dry-run 只告警。
- 开关：`FAIL2BAN_ENABLE=no` 时装包、写 jail 后停用服务（新装或本脚本托管才停），不碰用户已有服务；`yes` 时启动并开机自启。
- 归属：状态记录 `fail2ban-pkg` / `fail2ban-jail` / `fail2ban-enabled` / `fail2ban-version`；卸载只停本脚本启用的服务、卸本脚本安装的包、删带托管标记且路径吻合的 jail，用户 `jail.local` 与其它配置保留。
- 接线：`oneghost` 模块加载 / 注册 / 计划 / 状态 / `--list-versions` / 帮助；`uninstall` 新增 `fail2ban` 范围（含 `all` 与向导）；`config show|check` 分组；Tab 补全；安装汇总。

**验收**
```bash
sudo bash oneghost install --with fail2ban
sudo fail2ban-client status
sudo bash oneghost uninstall --with fail2ban --dry-run
```

**测试**
- 新 `tests/test-fail2ban-offline.sh`（105 项：配置默认值与校验、jail 渲染与 ignoreip、缺服务跳过、dry-run 零写入、关闭 / 启用、SSH 密码登录拦截与 `--force`、幂等、卸载只删托管配置、CLI / 向导 / 补全接线）。
- 全量 **69 个文件 / 37 个脚本 / 2343 项断言全部通过**。
- 已实测（开发机 WSL2 Debian 13）：真实 `apt` 安装 fail2ban 1.1.0、`FAIL2BAN_ENABLE=yes` 启动并开机自启、`fail2ban-client status` 显示 0 个 jail（本机无 sshd / Nginx，托管文件显式 `enabled = false`）、`uninstall --with fail2ban` 停止服务 / 删除托管 jail / 卸载包并清理状态。
- 未验证：Rocky / EPEL 安装路径，以及真实 sshd / Nginx 日志下的 jail 过滤与封禁动作；离线测试用桩覆盖同一路径。

## 迭代 7：Memcached 与 PostgreSQL

### 7.1 Memcached（已提交 `0fe1fc7`）

**范围**
- 补齐已有 PHP `memcached` 扩展对应的 daemon，发行版包安装 + 托管 systemd drop-in。
- 无认证的缓存服务只监听回环地址，默认 `127.0.0.1:11211`，关闭 UDP。

**实现**
- `lib/memcached.sh`：`MEMCACHED_PKG` / `MEMCACHED_UNIT` / `MEMCACHED_DROPIN` / `MEMCACHED_BIND_ADDRESS` / `MEMCACHED_PORT` / `MEMCACHED_MEMORY_MB` / `MEMCACHED_MAX_CONNECTIONS`。绑定地址只接受 `127.*` / `::1`；端口、内存、连接数、unit、包名与 drop-in 路径均在写入前校验。
- drop-in：`/etc/systemd/system/memcached.service.d/99-oneghost.conf`（0644，带托管标记）。`ExecStart=` 清空后写 `-m <MB> -p <端口> -l <回环地址> -c <连接数> -U 0`，`Restart=on-failure`；不改写 `/etc/memcached.conf` / `/etc/sysconfig/memcached`。
- 归属：`memcached-pkg` / `memcached-dropin` / `memcached-unit` / `memcached-version`。重跑只更新托管 drop-in 并重启；本机已有实例只确保服务在跑，不写 drop-in、不接管。端口被其它进程占用时拒绝，占用者就是 memcached 自身时允许 restart 接管。
- 回滚：drop-in 写入后启动失败，删除本次写入的 drop-in、停用服务、清状态并 `daemon-reload`。
- 接线：`oneghost` 模块加载 / 注册 / 安装计划 / `status` / `--list-versions` / 帮助；`health` 的 `service-memcached`；`upgrade --with memcached`；`uninstall --with memcached`（含 `all` 与向导第 10 项）；`config show|check`（JSON 项数 75）；`preflight` 现状；Tab 补全；安装汇总。

**验收**
```bash
sudo bash oneghost install --with memcached
systemctl status memcached
ss -lntp | grep 11211
sudo bash oneghost uninstall --with memcached --dry-run
```

- 离线：新增 `tests/test-memcached-offline.sh`（102 项：配置校验、drop-in 渲染、dry-run 零写入、新装与幂等、沿用既有实例、端口冲突、启动失败回滚、卸载归属、接线）。全量 **71 个文件 / 38 个脚本 / 2444 项断言全部通过**。
- 已实测（开发机 WSL2 Debian 13）：真实 `apt` 安装 Memcached 1.6.38，systemd `active` / `enabled`，仅监听 `127.0.0.1:11211` TCP（无 UDP 11211），进程以 `memcache:memcache` 运行；协议探测、`health` 的 `service-memcached`、幂等重装、`status` 托管标注、卸载预演与实际卸载均正常，且保留 `/etc/memcached.conf` 与用户 drop-in。Debian 的 `memcache` 账号与 RHEL 系的 `memcached` 账号差异已按本机实际账号自动解析。
- 未验证：Rocky / EPEL 上的 Memcached 包与账号路径；离线测试用两种账号桩覆盖同一渲染路径。

### 7.2 PostgreSQL（已提交 `7e08746`；实测修复 `cb11475`）

**范围**
- 独立组件（5432），覆盖安装、初始化、状态、`pg_dumpall` 备份 / restore、卸载与 PHP `pdo_pgsql`。
- 跨大版本只支持 dump/restore，不做原地 `pg_upgrade`。

**实现**
- `lib/postgresql.sh`：Debian/Ubuntu 装 `postgresql`，RHEL/Rocky 装 `postgresql-server`；`POSTGRESQL_PKG_DEBIAN` / `POSTGRESQL_PKG_RHEL` / `POSTGRESQL_UNIT` / `POSTGRESQL_BIND_ADDRESS` / `POSTGRESQL_PORT`。绑定只接受 `127.*` / `::1`，端口、unit、包名写入前校验。
- 监听配置：Debian 包未建集群时 `pg_createcluster`，RHEL 首次 `postgresql-setup --initdb`；启动后 `ALTER SYSTEM SET listen_addresses` / `port` 写 `postgresql.auto.conf`，重启并回读 `SHOW` 校验。**不改写**发行版 `postgresql.conf` / `pg_hba.conf`。实际端口按「配置端口 → 状态记录端口 → 集群端口」实际连接探测（`pg_lsclusters` 读发行版配置，不反映 `auto.conf`）。
- 归属与幂等：状态记录 `postgresql-pkg` / `postgresql-version` / `postgresql-unit` / `postgresql-port` / `postgresql-datadir` / `postgresql-settings` / `postgresql-php-pkgs`。重跑只更新回环监听；本机已有实例只确保服务运行、不接管配置。端口被其它进程占用时拒绝，PostgreSQL 自身占用时允许重启接管。
- 服务：Debian 按 `pg_ctlcluster` 逐集群重启且只重启 online 集群；RHEL 走 `systemctl` / `service`。
- PHP：检测已安装 PHP-FPM 版本，Debian 装 `php<ver>-pgsql`，RHEL 装 `php-pgsql`，失败只告警。
- 备份 / 恢复：`pg_dumpall --clean --if-exists` 排除 `postgres` / `template0` / `template1`，并过滤 bootstrap 角色 `postgres` 的 `DROP` / `CREATE`（恢复会话不能删除自己，模板库也不能覆盖），再 `gzip`；写 `<备份目录>/pg/pg-all-<时间戳>.sql.gz`（600），元数据增加 `BACKUP_PG_FILE` 并纳入 `SHA256SUMS`；托管实例失败按失败处理，非托管失败只告警。`restore --only db` 同时导入 MariaDB/MySQL 与 PostgreSQL，按实际端口预检，恢复前仍做安全备份。
- 升级：`upgrade --with postgresql` 只升级脚本装过的包并重启，执行前按需自动 `pg_dumpall`。
- 健康：`service-postgresql` 优先 `pg_isready`，集群 online 但连接失败记告警，未就绪记严重。
- 卸载：只停脚本装的服务、卸脚本装的包与 `pdo_pgsql`、清状态；Debian 按集群登记服务。数据目录默认保留，`--purge-data` 也只删本脚本安装且含 `PG_VERSION` 的目录；发行版配置与 `postgresql.auto.conf` 保留。
- 接线：CLI / 向导第 15 项 / 卸载第 11 项 / `config show|check`（JSON 80 项）/ preflight / health / upgrade / backup / restore / 补全 / 安装汇总。

**验收**
```bash
sudo bash oneghost install --with postgresql
pg_isready -h 127.0.0.1 -p 5432
sudo bash oneghost status
sudo bash oneghost backup
sudo bash oneghost uninstall --with postgresql --dry-run
```

- 离线：新增 `tests/test-postgresql-offline.sh`（112 项：配置校验、实际端口探测（配置 / 状态 / 集群 / 回退）、Debian meta unit 回退、dry-run 零写入、假安装与幂等、沿用既有实例、端口冲突、启动失败保留包归属、`pdo_pgsql`、`pg_dumpall` 备份（模板库排除与 bootstrap 角色过滤）、恢复前终止用户库活跃连接、卸载默认保留数据与 `--purge-data`、非托管保护、CLI / 向导 / 健康 / 升级 / 备份 / 补全接线）。全量 **73 个文件 / 39 个脚本 / 2560 项断言全部通过**。
- 已实测（开发机 WSL2 Debian 13 + Rocky Linux 10 systemd 容器）：`apt` 安装 PostgreSQL 17.12；Debian 集群 `17/main` online，`pg_isready` 通过；`ALTER SYSTEM` 写入 `postgresql.auto.conf`，端口在 5432 ↔ 5433 间切换后 `SHOW` / 监听端口均一致；`backup` 生成 600 的 `pg-all-*.sql.gz` 并进入 `SHA256SUMS`；删库后 `restore --from ... --only db -y --force` 恢复出测试库与全部行；`health` / `status` 按实际端口报告 ok。补充验证：（1）临时安装 PHP 8.4 后脚本自动装 `php8.4-pgsql`，CLI / FPM 均加载 `pdo_pgsql`，PDO 经 unix socket 与 TCP 查询成功，验证后清理 PHP；（2）新建独立 PG17 集群（55432）后用 `restore --only db` 导入备份并读回数据；（3）把 17.12 备份导入临时 PG18.7 实例（PGDG 官方包解压运行，未改系统包）并读回数据，验证 17→18 跨大版本恢复；（4）Rocky 10 容器真实安装 PostgreSQL 16.15，`postgresql-setup --initdb`、systemd active/enabled、`ALTER SYSTEM` 落盘均通过；（5）多角色库（属主 / 只读授权 / TCP 登录）备份恢复后属主、授权与口令登录均保持；（6）保持 `pg_sleep` 活跃连接时恢复，导入前自动终止非 `postgres` / 模板库会话，恢复成功且数据回到备份点；（7）100 万行 / 95 MB 表备份为 22 MB gzip，备份与恢复各约 3 秒，恢复后行数、`sum(id)` 与逐行 MD5 校验和一致；（8）备份 `SHA256SUMS` 全量校验通过，`restore --list` / `--dry-run` / 非法来源拒绝符合预期；（9）Rocky 10 容器中完成真实卸载：默认保留 `/var/lib/pgsql/data` 与 `postgresql.auto.conf`，重装后数据可读回；`--purge-data` 删除数据目录且删除前自动打包；Debian 开发机卸载 dry-run 正确选择 `postgresql@17-main`。实测同时修复：`pg_lsclusters` 不反映 `auto.conf` 导致的端口误判、`pg_dumpall --clean` 的模板库 / `postgres` 角色恢复冲突、恢复预检仍用配置端口、活跃连接阻塞 `DROP DATABASE`。对应修复提交 `cb11475`。
- 未验证：SELinux Enforcing 主机。开发机 WSL 内核虽加载 SELinux LSM，但策略处于 permissive（`enforce=0`）且无 refpolicy，无法在不影响整机的前提下验证 Enforcing 行为；离线测试用服务、SQL、包管理与二进制桩覆盖其余失败路径。

## 维护修复

### self-update 在 sudo 下使用仓库属主身份执行 Git（已提交 `5a75725`）

**问题**
- `sudo bash oneghost self-update` 以 root 执行 `git fetch`；SSH 远端 `git@gitee.com:nevell/oneghost.git` 的私钥属于普通用户，root 的 `/root/.ssh` 没有私钥，返回 `Permission denied (publickey)`，升级检查中止。
- 若由 root 直接执行 `merge` / `reset`，还会把工作区文件改成 root 属主。

**修复**
- `lib/selfupdate.sh`：新增仓库属主解析与 Git 身份切换；root 下 `fetch` / `merge` / `reset` 及只读 Git 查询通过 `runuser -u <owner> -- env HOME=... USER=... LOGNAME=... git ...` 执行，`sudo -u` 兜底；单测中的 `git` shell 函数保持原地调用。
- `git archive` 仍在 root 身份下写入 700 备份目录，并加 `safe.directory`。
- `fetch` 失败时打印 Git 返回的首行，并提示已尝试的仓库属主。

**验证**
- `sudo bash oneghost self-update` 正常返回「已是最新」，rc=0。
- `tests/test-self-update-offline.sh` 44 项通过；全量自检 **73 个文件 / 39 个脚本 / 2581 项断言全部通过**。
- 文档同步：`README.md` 的方案自更新边界表、`docs/startup-flow.md` 的自更新流程。

## 迭代 8：可选增强（待决策）

- **Adminer / Brotli / HTTP3**：保持可选，不默认安装；Adminer 单文件需额外认证保护。

## 迭代 9：运维可观测与定时任务（1.2.0，已完成）

补齐调研中确认的三个高频缺口，均为只读或托管型能力，不引入常驻进程。

| 能力 | 命令 | 说明 |
|---|---|---|
| 用户定时任务 | `tasks add/list/run/remove` | 只管理 root crontab 中带 `# oneghost-task: <名称>` 标记的条目，用户手写 cron 一行不碰；名称白名单 + 计划 5 段校验 + 命令拒绝换行（防逃逸）；改动前备份、写入后回读校验 |
| 统一日志查看 | `logs [--site] [--type nginx\|php\|slow\|app\|access] [--follow]` | 只扫托管站点日志；access 与 nginx 错误分开归类；不可读时明确提示而非静默返回空 |
| 站点资源统计 | `top-sites [--sort cpu\|mem\|workers] [--json]` | 一次 `ps` 采集全部 FPM worker 再按 pool 聚合；CPU% 为进程生命周期均值、内存为 RSS 快照（文档已标注）；用共享 pool 的站点无法拆分，单独提示 |

实现要点：`tasks` 必须早于通用动作白名单匹配，否则参数会被吞（实测踩过，
已加用例锁定）；`top-sites` 的 JSON 转义自带实现，不依赖模块加载顺序。

## 待评估：arm64 上的 MySQL 二进制安装

> 状态：**搁置**。已有调研结论，等真实需求出现再决定是否实现。
> 记录在此是为了避免重复调研。

**背景**：Oracle 的 MySQL apt 源不提供 arm64 包，因此在 Debian/Ubuntu
arm64 上选 MySQL 会失败（当前实现已在清单里标为不可选并提示改选 MariaDB）。

**技术可行性**：成立。Oracle 确实提供 arm64 的通用二进制包，例如
`mysql-8.4.7-linux-glibc2.28-aarch64.tar.xz`（约 909 MB，官方 CDN 可下载）；
要求 glibc ≥ 2.28，Debian 12/13 与 Rocky 9/10 均满足。

**不做的理由（当前判断）**：

1. `lib/db.sh` 有 63 处依赖仓库包（`db_repo_setup` / `pkg_install` / 服务单元），
   二进制路径是一条**平行实现**，无法复用；
2. 需要自建：mysql 用户与数据目录、systemd 单元、`mysqld --initialize`、
   客户端软链（且不能与 MariaDB 的 `mysql` / `mysqldump` 冲突）、卸载清理；
3. `upgrade` 与 `db-upgrade` **完全依赖包管理器**，二进制安装下两者都不可用，
   等于这两个命令要各写一套或明确不支持；
4. 估算 400–600 行代码 + 独立测试，且只服务于「arm64 且必须用 MySQL」
   这一个组合；
5. **已有一个零成本替代**：MariaDB 是 MySQL 分支，arm64 支持完整。

**如果将来要做**，建议的最小范围：只实现「下载官方 tar.xz → 解压到
`/usr/local/mysql` → 初始化 → 写 systemd unit → 启动」，用独立开关
（如 `--db-method=binary`）与现有仓库路径隔离，并**明确声明不支持**
`upgrade` / `db-upgrade`（遇到时提示改用 MariaDB 或手工迁移）。约 200 行。

**触发条件**（满足其一再评估）：出现明确的 arm64 + MySQL 生产需求；
或上游发行版/第三方提供了可靠的 arm64 MySQL 仓库。

## 明确不做（已决策，不再重复讨论）

以下能力被有意排除在本项目范围之外。写在文档里是为了避免每次讨论功能时
重新论证一遍——不是「还没排期」，而是「判断过不该做」。

| 能力 | 不做的理由 |
|---|---|
| **FTP / FTPS 服务**（Pure-FTPd / vsftpd） | FTP 本身是明文协议（FTPS 也只是打补丁），而 SSH 自带的 SFTP 已覆盖同样需求且无需额外服务与端口。引入 FTP 等于新增一个长期暴露的攻击面，换不来任何能力。需要文件传输时用 `sftp` / `rsync over ssh`。 |
| **WAF / 防 CC 防火墙** | 自研 WAF 的规则维护成本极高且必然误伤业务；成熟方案（ModSecurity + OWASP CRS）的调优工作量远超本工具的定位。这类需求应交由专业组件或上游 CDN / 云防护处理，本项目只在 `README` 里给出 Nginx 官方 `limit_req` / `limit_conn` 的基础限流示例。 |
| **Web 图形面板** | 与本项目的核心定位冲突：OneGhost 是「无守护进程、无数据库后台的 Shell 脚本」，落盘即生效、卸载即干净。面板会引入常驻进程、自身数据库、登录与会话体系，**面板本身就会成为最大的攻击面**（同类面板的历史漏洞多出于此）。需要图形化管理时，请选择专门的运维面板，与 OneGhost 分工。 |
| **phpMyAdmin / Adminer 默认集成** | 数据库管理界面把「能执行任意 SQL」暴露成 Web 入口，认证一旦被绕过即等于数据库失守。列入迭代 8 也仅作为「可选手动部署」参考，不纳入托管安装与自动配置。生产环境建议 SSH 隧道 + 本地客户端，或只在内网且强认证后使用。 |

**判断标准**（用于评估未来是否属于同类需求）：引入常驻服务或常驻进程；新增
需要长期暴露的端口或 Web 入口；需要持续维护策略/规则库；与「幂等、可卸载、
零常驻」的既有设计冲突。命中任意一条即默认不做，除非有明确且可验证的收益。

## 发布门禁

每个迭代必须通过：

1. `bash tools/selfcheck.sh` 全绿（Debian 13 / bash 5.2）。
2. 新功能覆盖失败路径、dry-run、幂等、卸载归属。
3. 一次性 Debian 13 / Rocky 10 容器 smoke；涉及服务启停的必须在 systemd 容器里跑。
4. README、`docs/startup-flow.md`、测试断言数同步更新。
5. 按主题拆分提交，确认后才 push。