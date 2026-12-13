# 卸载流程（`uninstall`）

> 卸载讲究「只删自己写的东西」。与安装共用同一套路径变量与状态目录，
> 但流程分开，避免把破坏性动作混进安装向导。
> 安装流程见 [`flow-install.md`](flow-install.md)；历史踩坑见 [`verification-log.md`](verification-log.md)。

---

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
