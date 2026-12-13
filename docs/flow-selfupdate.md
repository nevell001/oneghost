# 方案自更新（`self-update` / `refresh`）

> 安装流程见 [`flow-install.md`](flow-install.md)；历史踩坑见 [`verification-log.md`](verification-log.md)。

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
