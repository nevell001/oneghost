# webstack 迭代路线图

> 更新：2026-11-16　当前版本基线：1.0.0（全量自检 59 个文件 / 32 个脚本 / 1831 项断言）
>
> 原则：先补齐运维闭环，再扩应用交付，最后评估生态组件。每个迭代独立发布、独立回滚，并同步 README / startup-flow / 测试。

## 状态总览

| 迭代 | 主题 | 建议版本 | 状态 |
|---|---|---|---|
| 1 | 备份闭环（备份范围 / 保留 / 定时 / restore） | 1.1.0 | 已完成（`5d28694`、`89cb350`） |
| 2 | 健康检查与告警 | 1.1.x | 待开始 |
| 3 | 系统基线（sysctl / swap / 安全更新） | 1.1.x | 待开始 |
| 4 | Composer | 1.2.0 | 待开始 |
| 5 | Node / Java 应用服务模板 | 1.2.0 | 待开始 |
| 6 | fail2ban | 1.2.x | 待开始 |
| 7 | 生态扩展（PostgreSQL / Memcached / 可选增强） | 2.0 评估 | 待决策 |

## 迭代 1：备份闭环（已完成）

**交付**
- `lib/backup.sh`：配置 + 数据库 + 可选站点统一备份，生成 `MANIFEST.txt` / `.backup-meta` / `SHA256SUMS`。
- 保留策略：`BACKUP_KEEP_DAYS` / `BACKUP_KEEP_COUNT`，只处理 `BACKUP_ROOT/run-*`。
- 定时任务：`BACKUP_SCHEDULE=yes` 时由 `install` / `refresh` 维护 `webstack-backup.timer`，cron 兜底。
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
- Smoke：Rocky 10 容器真实入口备份 → 删表 → `restore --only db` → 数据回读；`webstack-backup.timer` 可 enable，手动启动 service 生成 `BACKUP_KIND=scheduled` 备份并通过 SHA256。
- 未验证：大数据量 / 大站点目录的备份时长与磁盘占用、跨版本配置恢复、纯 cron 主机的实际触发。

## 迭代 2：健康检查与告警

**范围**
- 新 `health` 只读动作：Nginx / PHP-FPM / DB / Redis 服务、80/443、磁盘、内存、证书剩余天数、最近备份时间、待重启。
- 输出文本与 `--json`；退出码 `0` 正常、`1` 警告、`2` 严重。
- `webstack-health.timer` 定时执行，异常复用 `notify.sh`，同一问题 12 小时节流。

**验收**
```bash
bash webstack.sh health
bash webstack.sh health --json
systemctl start webstack-health.service
```
容器内停掉一个服务，确认退出码 2 且 webhook 收到告警。

**测试**
- 新 `tests/test-health-offline.sh`：阈值、退出码、JSON、服务缺失、备份过期。
- 确保 health 不创建日志 / 备份 / 状态目录。

## 迭代 3：系统基线

**范围**
- sysctl：`vm.overcommit_memory=1`（Redis）、`net.core.somaxconn`、`fs.file-max`、`vm.swappiness`；只写脚本托管文件，卸载可还原。
- swap：`SWAP_SIZE=2G`（空 = 不创建），`fallocate` + `mkswap` + `fstab`，幂等。
- 安全更新：Debian `unattended-upgrades` / RHEL `dnf-automatic`，只做安全更新，不自动重启；有更新时由 `health` 提示。

**配置**
```bash
SYSCTL_TUNE="yes"
SWAP_SIZE=""
AUTO_SECURITY_UPDATES="no"
```

**验收**
- 容器内重跑两次，`sysctl -p` 与 `swapon --show` 无重复项。
- 卸载后托管 sysctl / swap 条目可清理，不误删用户配置。

**测试**
- 新 `tests/test-system-baseline-offline.sh`：渲染、幂等、fstab 去重、卸载回滚。
- 容器 smoke：Redis 启动不再出现 overcommit 警告。

## 迭代 4：Composer

**范围**
- 作为可选组件加入注册表，依赖 PHP CLI；固定版本与 SHA256。
- 安装到 `/usr/local/bin/composer`，校验 `composer --version`；卸载只删除脚本托管文件。
- 不自动 `self-update`，升级走 `upgrade` 同分支或显式版本。

**配置**
```bash
COMPOSER_VERSION="2.8.x"
COMPOSER_SHA256="<固定值>"
```

**验收**
```bash
sudo bash webstack.sh install --with composer
composer --version
sudo bash webstack.sh uninstall --with composer --dry-run
```

**测试**
- 新 `tests/test-composer-offline.sh`：哈希不符中止、幂等、PHP 缺失依赖补齐、卸载归属。

## 迭代 5：Node / Java 应用服务

**范围**
- 新 `app` 动作：`app add|list|remove`，类型 `node` / `jar`。
- 生成 `webstack-<name>.service`：`WorkingDirectory`、`ExecStart`、`EnvironmentFile`、`Restart=always`、日志走 journald。
- 端口占用预检；卸载只删托管 unit 与环境文件，不删应用目录。

**验收**
```bash
sudo bash webstack.sh app add --type jar --name demo --jar /opt/demo/app.jar --port 8080
systemctl status webstack-demo
sudo bash webstack.sh app remove --name demo --dry-run
```

**测试**
- 新 `tests/test-app-service-offline.sh`：unit 渲染、端口冲突、路径校验、卸载边界。

## 迭代 6：fail2ban

**范围**
- 安装 fail2ban，写托管 `jail.d/99-webstack.local`。
- 默认只启用 `sshd` 与 `nginx-http-auth` / `nginx-limit-req`；`ignoreip` 从配置读取。
- 默认 `FAIL2BAN_ENABLE=no`，开启前确认 SSH 登录方式，避免锁死。

**验收**
```bash
sudo bash webstack.sh install --with fail2ban
fail2ban-client status
sudo bash webstack.sh uninstall --with fail2ban --dry-run
```

**测试**
- 新 `tests/test-fail2ban-offline.sh`：jail 渲染、ignoreip、开关关闭、卸载只删托管配置。

## 迭代 7：生态扩展（需决策）

- **PostgreSQL**：独立组件（5432），覆盖安装、初始化、状态、`pg_dumpall` 备份、卸载、PHP `pdo_pgsql`；跨大版本只支持 dump/restore，不做原地 `pg_upgrade`。
- **Memcached 服务端**：补齐已有 PHP 扩展对应的 daemon，仅监听 `127.0.0.1:11211`。
- **Adminer / Brotli / HTTP3**：保持可选，不默认安装；Adminer 单文件需额外认证保护。

## 发布门禁

每个迭代必须通过：

1. `bash tools/selfcheck.sh` 全绿（Debian 13 / bash 5.2）。
2. 新功能覆盖失败路径、dry-run、幂等、卸载归属。
3. 一次性 Debian 13 / Rocky 10 容器 smoke；涉及服务启停的必须在 systemd 容器里跑。
4. README、`docs/startup-flow.md`、测试断言数同步更新。
5. 按主题拆分提交，确认后才 push。