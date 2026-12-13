# 启动阶段校验与交互顺序

> **入口文档。** OneGhost 的流程说明按动作拆成了几份，按你要做的事选一份读即可，
> 不需要通读。每份都只讲「这条路径怎么走、什么情况下会拒绝、失败时怎么表现」。

| 要做的事 | 读哪份 |
|---|---|
| 安装 / 修改组件、理解阶段 0–4 与执行期约束 | [`flow-install.md`](flow-install.md) |
| 卸载（全部或单个组件、数据保留策略） | [`flow-uninstall.md`](flow-uninstall.md) |
| 脚本自身升级（`self-update` / `refresh`） | [`flow-selfupdate.md`](flow-selfupdate.md) |
| 数据库跨大版本升级 / 降级 | [`flow-db-upgrade.md`](flow-db-upgrade.md) |
| 命令行模式与交互模式的差异 | [`flow-cli.md`](flow-cli.md) |
| 某条规则「为什么是这样」 | [`verification-log.md`](verification-log.md) |

## 全局顺序约束（所有动作共用）

```
[入口] 参数解析 → --help / --list-versions（无需 root，直接退出）
   │
   ├─ 主菜单  1 安装/修改组件 / 2 卸载组件 / 3 升级已安装组件 /
   │          4 数据库跨版本升级 / 5 数据库跨版本降级 / 6 更新 OneGhost 方案 /
   │          7 帮助 / 0 退出
   │
   ├─ 安装：阶段 0 只读体检 → 阶段 1 路径 → 阶段 2 组件 → 阶段 3 清单确认
   │        → 阶段 4 依赖 → 组件 → 站点 → 证书 → 汇总
   │        任一步取消：零变更（确认前不创建任何运行时目录）
   │
   ├─ 卸载：清点 → 选范围 → 复核（输入 yes 才执行）
   └─ 其它动作完成后 exec 重新启动自己，回到主菜单（非交互 / -y 不循环）
```

四条硬约束（细节见各自文档）：

1. 阶段 0 早于任何目录创建与配置写入；硬性检查失败 `exit 3`。
2. 快速部署不跳过阶段 0 与阶段 3。
3. 路径修改只改内存变量，运行时目录在阶段 3 确认后才建。
4. 卸载未命中的东西一律视为用户资产保留，清单里点名说明。

## 其它文档

- 配色规范（终端输出唯一权威）：[`color-style.md`](color-style.md)
- 备份与恢复设计：[`backup-design.md`](backup-design.md)
- 已知误报（看起来像 bug、实测不是）：[`false-positives.md`](false-positives.md)
- 迭代路线：[`roadmap.md`](roadmap.md)
- openEuler 实测踩坑：[`openeuler.md`](openeuler.md)
- 历史审计报告（对旧基线成立）：[`audit-2026-11-11.md`](audit-2026-11-11.md)
