# 数据库跨大版本升级（`db-upgrade` / `db-downgrade`）

> 安装流程见 [`flow-install.md`](flow-install.md)；历史踩坑见 [`verification-log.md`](verification-log.md)。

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
