# 命令行模式与交互模式的差异

> 完整的动作与选项清单以 `oneghost --help` 为准；本文只说明两种模式的差异。
> 交互向导见 [`flow-install.md`](flow-install.md)。

---

## 命令行模式的差异

`status` / `check` 为严格只读：不创建日志 / 备份 / 状态目录（日志写临时文件），`auto` 镜像档位也不做上游探测、不写缓存；`status` 会如实区分「本脚本安装/接管」与「本机既有实例（未改动其配置与密码）」，不会把既有实例误报成「密码未生效，重跑 install 可补齐」。

命令行 `install --with ...` / `vhost` / `https` / `renew` / `backup` / `mirror` / `check`：

- 阶段 0 仍**必须执行**，模式为 `quiet`：打印同样的体检报告并做硬性判定，但不额外暂停；最后的 `确认开始执行？` 仍是取消入口。
- 不做阶段 1 / 2 的交互；路径与组件完全由 `--config` 和命令行参数决定。
- `check` 与 `mirror --mirror-check` 是只读动作：`check` 跳过软件源改写与依赖安装，`preflight` 无需 root。
- `status` 不跑阶段 0 判定（纯展示），但仍会采集基础信息。
