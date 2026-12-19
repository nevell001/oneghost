# 数据库跨大版本升级（`db-upgrade` / `db-downgrade`）

> 安装流程见 [`flow-install.md`](flow-install.md)；历史踩坑见 [`verification-log.md`](verification-log.md)。

---

## 数据库跨大版本升级流程（`db-upgrade`）

`upgrade` 默认只做同分支补丁（PHP 可用 `--php-version` 跨分支）；跨版本线（MySQL 8.4→9.7、MariaDB 12.3→13.x）必须显式走 `db-upgrade`，因为它会停库、替换软件包并升级数据字典，和补丁升级的风险等级不同。

## 什么时候不能直接 `dnf update` / `apt upgrade`

包管理器只换软件包，**不迁移数据字典、不改配置布局**。以下情况必须走 oneghost 的对应动作：

| 组件 | 跨大版本示例 | 必须用 | 直接升级的后果 |
|---|---|---|---|
| MariaDB | 12.3 → 13.x | `sudo bash oneghost db-upgrade` | 数据字典无法识别，`mariadbd` 起不来 |
| MySQL | 8.4 → 9.x | `sudo bash oneghost db-upgrade` | 同上 |
| PostgreSQL | 16 → 17 | `sudo bash oneghost db-upgrade` | 数据目录格式变化，postgres 拒绝启动 |
| PHP | 8.5 → 8.6 | `sudo bash oneghost install --with php` | FPM pool、扩展路径、`php.d` 布局整体变化 |

补丁版本（8.1.10 → 8.1.12、12.3.3 → 12.3.4）可以正常升级，放心 `dnf update`。

### 升级前先看清单

```bash
sudo dnf update --assumeno 2>&1 | grep -iE 'mariadb|php-|nginx|valkey|postgres'
```

输出里全是同一大版本内的补丁，再执行真正的升级。

### 自动检查

- `bash tools/check-versions.sh`：读本地包元数据，**仓库里若有更高主版本会直接告警**并给出正确命令。
- `sudo bash oneghost health`：不查仓库（保持本地只读），但会打印当前组件版本与「跨大版本请走 oneghost」的提示。

### 想彻底避免误升

```bash
# Rocky / RHEL
sudo dnf install -y 'dnf-command(versionlock)'
sudo dnf versionlock add mariadb-server
sudo dnf versionlock add php-fpm

# Debian / Ubuntu
sudo apt-mark hold mariadb-server php-fpm
```

锁定后需要升级时先 `versionlock delete` / `apt-mark unhold`，再走 oneghost 的动作。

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
