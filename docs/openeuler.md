# openEuler 支持说明

> openEuler 24.03 LTS (aarch64) 的实测记录与踩坑清单。
>
> **状态：可用，但不在已验证清单内。** `preflight` 会显示
> 「该版本未列入已验证清单」的提醒——这是事实陈述，不是错误。
>
> 本文档记录在 openEuler 上跑通全部 13 个安装阶段过程中遇到并修复的 16 个问题。
> 大部分问题的共同根因是：**openEuler 的版本号（24）和 RHEL 的版本号
> （8 / 9 / 10）编号体系完全不同**，任何把 `$OS_MAJOR` 直接拼进路径的地方
> 都会出错。

## 实测结论

| 项 | 结果 |
| --- | --- |
| 发行版 | openEuler 24.03 LTS SP4 / aarch64 / kernel 6.6 |
| 包管理器 | dnf |
| Nginx | ✅ 源码编译 1.30.8 |
| PHP | ⚠️ **8.3.37**（发行版仓库）；请求 8.4/8.5/8.6 会降级到 8.3；Remi 不可用，不支持跨分支升级 |
| MySQL | ✅ 8.4 官方源（映射到 el9） |
| MariaDB | ⚠️ **发行版 10.11**（官方 12.3/11.8 源缺 libcrypt.so.2；脚本自动改用发行版包） |
| PostgreSQL | ✅ 15.20（发行版仓库） |
| Redis | ✅ 7.2.16（真 Redis，不是 Valkey） |
| Memcached | ✅ 1.6.42 |
| Node.js / JDK / Maven | ✅ 官方预编译包 |
| Composer | ✅ 2.11.3 |
| **fail2ban** | ❌ **发行版不提供**（基础仓库与 EPOL 均无） |

## 第三方仓库支持情况

| 仓库 | 是否可用 | 说明 |
| --- | --- | --- |
| Remi（PHP） | ❌ | RPM 硬依赖 `redhat-release >= 9.8` / `epel-release = 9`，openEuler 给不出 |
| MySQL 官方源 | ✅ | 需要把版本号映射成 el9 再用 |
| MariaDB 官方源 | ❌ | el9 包要求 `libcrypt.so.2`，openEuler 24.03 不提供；脚本改用发行版 MariaDB 10.11 |
| PGDG（PostgreSQL） | 未测 | 发行版自带的 15.20 够用 |
| EPEL | ❌ | openEuler 不用 EPEL，对应物是 EPOL |

> 2026-12-23 实测：PHP 跨分支升级（如 8.3 → 8.6）在 openEuler 上不可用。
> 升级计划不再提供该候选；即使显式指定也会中止，不会把站点切到未安装的版本。
>
> 2026-12-23 实测：选择 MariaDB 12.3 时 dnf 报
> `nothing provides libcrypt.so.2()(64bit)`。官方 el9 包依赖 libxcrypt 的
> `libcrypt.so.2`，openEuler 只有 `libcrypt.so.1`。现脚本在 openEuler 上
> 自动改用发行版仓库的 MariaDB（当前 10.11）并打印提示；请求 12.3/11.8
> 会被替换成发行版实际分支，请按状态页显示的版本为准。若发行版仓库没有
> `mariadb-server`，脚本会中止并提示改用 MySQL 8.4 或受支持发行版。

## 问题清单

按「遇到顺序」排列，每条包含现象、根因、修法和验证方法。

---

### 1. `dnf repolist` 两列输出被全部滤掉

**现象**

```
[WARN] 软件仓库  未检测到启用的软件仓库（或元数据为空）
```

但 `dnf repolist` 明明列出三个仓库。

**根因**

`dnf repolist` 输出格式随版本不同。RHEL 系是三列
（`repo id / repo name / status`），openEuler 是**两列**
（`repo id / repo name`，没有包数列）。

代码用 `awk 'NF>2'` 过滤表头，两列输出被整行滤掉，计数为 0。

**修法**

改为 `NF>=2`，并用大小写不敏感的前缀排除表头：

```bash
awk 'NF>=2 && tolower($1) != "repo" && $1 !~ /^[Rr]epo/ { print }'
```

再补一层兜底：两种 repolist 都拿不到内容时，直接读
`/etc/yum.repos.d/*.repo`，文件里有至少一个 `[section]` 就算配了仓库。

**验证**

```bash
dnf -q repolist --enabled | awk 'NF>=2 && tolower($1) != "repo"' | wc -l
# 应等于实际仓库数
```

---

### 2. 发行版家族名单缺少 openEuler

**现象**

```
[FAIL] 暂不支持的发行版：openEuler
```

在 install 一开始就中止。

**根因**

`common.sh` 的 `detect_os` 用硬编码名单判断 RHEL 家族，名单里没有
openEuler / Anolis / TencentOS / Kylin / UOS 等国产衍生版。

**修法**

名单扩充，并保持与 `preflight.sh` 的家族判定、`db.sh` 的 EL 版本映射
三处使用同一份名单。

**验证**

```bash
bash -c '. lib/common.sh; OS_ID=openeuler OS_LIKE=""; detect_os; echo "$OS_FAMILY"'
# 应输出 rhel
```

---

### 3. 驼峰 ID 导致 `case` 匹配失败

**现象**

修完第 2 条后**仍然**报「暂不支持的发行版：openEuler」，而且报错文案已经是
新的（含 openEuler/Anolis），说明代码是新的却仍走了 `die` 分支。

**根因**

`/etc/os-release` 里 openEuler 的 `ID` 是 **`openEuler`（驼峰）**，
而 `case` 模式是全小写的 `*openeuler*`：

```bash
[[ openEuler == *openeuler* ]]    # 不匹配
```

**更隐蔽的地方**：`preflight.sh` 那边做了小写转换
（`${OG_ENV_OS_ID,,}`），所以出现「**体检能过、安装被拦**」的错位——
同一个名单，两处匹配方式不同。

**修法**

`detect_os` 匹配前同样转小写。

**验证**

```bash
bash -c 'case "${ID:-openEuler}" in *) : ;; esac'
# 用真实 /etc/os-release 的 ID 跑一遍 detect_os，确认 OS_FAMILY=rhel
grep '^ID=' /etc/os-release
```

**教训**：改名单不等于改匹配。**名单对了，实际值对不上照样失败。**

---

### 4. PHP 第三方源拼出 `el24`（404）

**现象**

```
remi-release-24.rpm → 404
```

**根因**

`lib/php.sh` 用发行版自己的版本号拼第三方仓库路径：

```bash
repo_rpm="enterprise/remi-release-${OS_MAJOR}.rpm"    # openEuler 24.03 → -24
el=${OS_MAJOR:-9}                                      # 速度探测也用 -24
```

Remi 只有 el7/el8/el9/el10。

**修法**

`common.sh` 新增 `os_el_major` / `os_el_candidates`，把发行版版本号
映射成「它兼容哪个 RHEL 大版本」：

| 发行版 | 映射到 |
| --- | --- |
| openEuler 24.03 | el9 |
| openEuler 22.03 | el8 |
| Anolis 23 | el9 |
| TencentOS 4 | el9 |
| Rocky / RHEL / Alma 8-10 | 同名 |

**验证**

```bash
bash -c '. lib/common.sh; OS_FAMILY=rhel OS_ID=openeuler OS_MAJOR=24; os_el_major 9'
# 应输出 9
```

---

### 5. MySQL 第三方源拼出 `el/24`（404）

**现象**

```
[FAIL] Status code: 404 for .../mysql-8.4-community/el/24/aarch64/repodata.xml
```

**根因**

和第 4 条**完全相同的问题**，但修 PHP 时漏了 MySQL。
`lib/db.sh` 有三处直接用了 `$OS_MAJOR`：探测 URL、repo 文件 baseurl、
镜像探针。

**修法**

三处全部改用映射。另外新增 `_db_el_major`，在 `common.sh` 未加载时
（如单独 source `db.sh` 的测试场景）也能工作，避免拼出 `el//` 双斜杠。

**验证**

```bash
curl -sS -o /dev/null -w '%{http_code}\n' \
  https://repo.mysql.com/yum/mysql-8.4-community/el/9/aarch64/repodata/repomd.xml
# 应返回 200
```

**教训**：第 4 条和第 5 条是同一个 bug 的两个副本。修一处时必须
`grep -rn 'OS_MAJOR'` 扫全项目。

---

### 6. Remi 不支持 openEuler

**现象**

```
Problem: 冲突的请求
 - nothing provides (redhat-release >= 9.8 or centos-stream-release >= 9)
 - nothing provides epel-release = 9
 - nothing provides system-release(releasever) = 9
```

**根因**

`remi-release` 的 RPM 写死了这几条依赖。RHEL/Rocky/Alma/CentOS Stream
通过 `redhat-release` / `centos-stream-release` / `epel-release` 提供这些
虚拟能力；openEuler 提供的是 `openEuler-release`，一个都给不出。

**这是上游的边界，无法绕过。**

**修法**

装 remi-release 之前先判定 `*-release` 包名，不满足就分三档处理：

1. 本机已有 php-fpm → 接管
2. 发行版仓库有 php-fpm → 装它
3. 都没有 → 才中止

**验证**

```bash
rpm -qa --qf '%{NAME}\n' | grep -iE 'release$'
# RHEL 系应有 redhat-release / rocky-release 等；openEuler 只有 openEuler-release
```

---

### 7. 发行版 PHP 版本与请求不符

**现象**

清单请求 8.5，实际装的是 8.3.37，报告却显示「PHP 8.5（已就绪）」。

**根因**

两层问题：

1. **版本没对齐**：接管后 `ver` 仍是请求版本，后续配置按 8.4/8.5 的路径
   写，实际跑的是 8.3 → `fastcgi_pass` 指向不存在的 socket
2. **没有传递通道**：`PHP_DISTRO_MODE=1` 写完之后全仓无人读取

**修法**

- 装完读实际版本（`php -r 'echo PHP_VERSION;'`），不一致时改 `ver` 并告警
- 新增 `PHP_INSTALLED_BRANCH`（export）+ `state_set php-installed-branch`，
  站点生成和清单显示都用它

**验证**

```bash
php -v | head -1
grep fastcgi_pass /etc/nginx/snippets/php-*.conf
ls /run/php-fpm/
# fastcgi_pass 指向的 socket 必须真实存在
```

---

### 8. fail2ban 在 openEuler 上不存在

**现象**

```
[FAIL] 软件源中找不到 fail2ban
[FAIL] 操作已中止
```

**根因**

openEuler 24.03 的基础仓库、`openEuler-everything`、`openEuler-update`、
`openEuler-EPOL`（main / update / multi_version）**全都没有 fail2ban**。
源码在 `src-openeuler/fail2ban`（已迁移到 AtomGit），但从未发布 RPM。

**连锁问题**：原实现任何组件失败都 `die`，一个安全加固组件缺失
让已经装好的 9 个组件全部作废。

**修法**

1. 组件注册表新增 optional 标记，fail2ban 标为可降级
2. 软失败路径：`_fail2ban_soft_die`（log + return 1），不 exit
3. 阶段 2 清单里前置标为 `[不可选]`

**注意**：光加 optional 标记不够——`_fail2ban_die` 内部调用 `die`，
而 `die` 会 `exit 1`，主循环的降级判断根本没机会执行。
这是**修了三次才对**的地方。

**验证**

```bash
dnf list fail2ban
dnf --enablerepo=openEuler-EPOL list fail2ban
# 都为空 = 确实不提供
```

**替代方案**

openEuler 上做 SSH 防护，用 sshd 自带的限制比 fail2ban 更根本：

```bash
sudo sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sudo sed -i 's/^#*MaxAuthTries.*/MaxAuthTries 3/' /etc/ssh/sshd_config
sudo systemctl reload sshd
```

（禁用密码登录前先确认密钥能登录。）

---

### 9. 旧 systemd drop-in 导致 `status=127`

**现象**

```
Drop-In: /etc/systemd/system/mysqld.service.d
         └─custom.conf
ExecStart=/bin/sh -c exec /usr/libexec/mysqld ... >>/tmp/mysqld_debug.log 2>&1
Main PID: 206991 (code=exited, status=127)
```

MySQL 8.4 装好了但起不来。

**根因**

openEuler 自带的 `mysql-server` 会放一个 `custom.conf`，把 `ExecStart`
改写成 `/usr/libexec/mysqld`。这个文件在 `/etc` 下，**卸载包时不会删**。

装 MySQL 官方版后 mysqld 在 `/usr/sbin/`，旧路径不存在 → systemd 报
127（命令找不到）。

**修法**

安装数据库包之前调用 `db_clean_stale_dropin`：

- 遍历 `*.service.d`，找覆盖了 `ExecStart` 的 drop-in
- 提取它指向的可执行文件，**不存在**才处理（二进制在就完全不动）
- 直接删除，并 `rmdir` 空目录

**注意**：提取时要合并**所有** `ExecStart` 行。systemd 惯例是先写一行
空的 `ExecStart=` 清除包自带默认值，真正的命令在下一行——只取 `head -1`
会永远提取不到。

**验证**

```bash
cat /etc/systemd/system/mysqld.service.d/custom.conf   # 文件应该已不存在
ls -l /usr/libexec/mysqld /usr/sbin/mysqld
systemctl status mysqld --no-pager | head -5
```

---

### 10. 新建的 PHP pool 被「清理旧 pool」删掉

**现象**

```
[ OK ] 已生成：/etc/php-fpm.d/localhost.conf
[ OK ] 已移除旧 PHP 8.4 的站点 pool：/etc/php-fpm.d/localhost.conf
                                    ↑ 同一个文件
```

站点访问返回 502（静态文件仍 200，所以容易忽略）。

**根因**

`php_pool_dir` 在 RHEL 系（含 openEuler）**忽略版本参数**，永远返回
`/etc/php-fpm.d`。切换 PHP 版本 8.4 → 8.3 时，「旧 pool 路径」和「刚写的
新 pool 路径」完全相同，清理逻辑就把新文件删了。

**修法**

删除前比较 `oldpool` 与 `newpool`，相同就完全不碰。

**注意**：不能用 `return 0` 跳过——那会跳过函数后面所有配置写入（Nginx
conf、reload 等），问题比原来更大。要把判断并入 `if` 条件。

**验证**

```bash
ls -l /etc/php-fpm.d/localhost.conf
ls /run/php-fpm/localhost.sock
curl -sS -o /dev/null -w '%{http_code}\n' http://localhost/index.php
```

**通用教训**：日志里出现「同一路径先生成后删除」是最强的 bug 信号。
看到这种自相矛盾的行，先停下来问「这是对的吗」，而不是继续往下读。

---

### 11. 菜单颜色打出 `\033[32m` 字面量

**现象**

```
 > \033[32m1) Nginx（Web 服务）—— ...\033[0m
```

**根因**

`OG_CLR_*` 存的是**字面量** `\033[32m`（反斜杠 + 0 3 3），而 `printf`
只在两处解释它：

| 写法 | 结果 |
| --- | --- |
| `printf '\033[32m%s\033[0m' "$t"` | ✅ 格式串里的会解释 |
| `printf '%b%s%b' "$c" "$t" "$r"` | ✅ `%b` 参数会解释 |
| `printf '%s%s%s' "$c" "$t" "$r"` | ❌ 原样输出 |

`menu_item` 用的是第三种。

**修法**

改用 `%b`。并加了自动检查：扫描全部 `lib/*.sh`，`printf` 里同时出现
`%s` 和 `OG_CLR_` 却没用 `%b` 的直接报出文件名和行号。

**验证**

```bash
bash -c '. lib/common.sh; printf "%b%s%b\n" "$OG_CLR_OK" "X" "$OG_CLR_RST"' | cat -v
# 应看到 ^[[32m 而不是 \033[32m
```

**这个问题出现了两次**（`og_colorize` 和 `menu_item`），所以改成了自动检查。

---

### 12. `status` 误报「PHP 8.4/8.5 服务单元未注册」

**现象**

```
php-fpm   active / enabled                                  ← 明明在跑
PHP 8.3：状态记录存在，但服务单元 php-fpm 未注册            ← 误报
PHP 8.4：状态记录存在，但服务单元 php-fpm 未注册
PHP 8.5：状态记录存在，但服务单元 php-fpm 未注册
```

**根因**

两个问题叠加：

**(a) `cmd | grep -q .` 踩 SIGPIPE**

```bash
if ! ws_systemctl_probe list-unit-files --no-legend "$unit" | grep -q .
```

`grep -q` 命中即退出 → `systemctl` 收到 SIGPIPE(141) → `set -o pipefail`
下整条管道判失败 → 「单元存在」被误报成「未注册」。

**这是同一个坑的第四次复发**。前三次影响的是测试（假失败），第四次
影响到了实际功能输出。

**(b) RHEL 系的 `php_fpm_unit` 忽略版本**

```bash
php_fpm_unit() {
    debian) printf 'php%s-fpm' "$1" ;;   # 8.3 → php8.3-fpm
    *)      printf 'php-fpm' ;;          # 所有版本 → php-fpm
}
```

历史遗留的 `php-8.4-pkgs`、`php-8.5-pkgs` 状态文件让同一个单元被判定
三次，于是输出三条一模一样的错误。

**修法**

- 新增 `ws_unit_exists`：先取输出再判断，**不走管道**
- 非 Debian 系直接看 `php-fpm` 是否存在，存在就跳过所有版本的重复判定
- 加全项目断言：不得再有 `cmd | grep -q .` 的探测写法

**验证**

```bash
sudo bash oneghost status | grep -i php
# 应只有 PHP CLI 与 php-fpm active/enabled，没有「未注册」
```

**为什么复发四次**：前三次都是就地改成 `[[ ]]` 或变量，**没有建统一函数**，
所以每换一处新代码又会踩一次。第四次之后才建 `ws_unit_exists`。

---

### 13. `status` 把发行版自带的 php-fpm 标成 remi，并显示无关的 sury 源

**现象**

```
-- 已安装 PHP-FPM --
  php-fpm (remi)                                   ← openEuler 上不是 remi
    sury_base → https://packages.sury.org/php/     ← Debian/Ubuntu 才用的源
```

**根因**

**(a) 来源标注硬编码**

```bash
[[ -f /etc/php-fpm.conf ]] && printf '  php-fpm (remi)\n'
```

`/etc/php-fpm.conf` 确实是 remi 的布局，但 openEuler / Anolis 等发行版
自带的 php-fpm **也用同一个路径**，于是被误标成 remi。

**(b) 镜像状态不分发行版全量打印**

状态目录 `mirror-chosen/` 里残留的 `sury_base`（Debian 才用的 PHP 源）
在 RHEL 系上照样显示，排查时会让人困惑「我什么时候配了 sury」。

**修法**

- 来源按实情判断：有 `remi.repo` / `remi-modular.repo` / `/opt/remi`
  才标 remi，否则标「发行版」
- 新增 `mirror_status_key_applicable`：apt 系隐藏 `*_yum` / `*_rpm`，
  yum 系隐藏 `sury_*` / `*_apt`。**只影响展示，不影响内部逻辑**

**验证**

```bash
sudo bash oneghost status | sed -n '/已安装 PHP-FPM/,/^$/p'
# RHEL 系应显示 php-fpm (发行版)，且没有 sury_base 这一行
ls /etc/yum.repos.d/remi*.repo 2>/dev/null
# 没有输出 = 确实不是 remi 装的
```

---

### 14. 测试在真实终端里卡死（`test-syssec` 超时 900s）

**现象**

在真机跑 `tools/selfcheck.sh`：

```
离线测试    : 通过 51 / 失败 13
总耗时      : 962s
[FAIL] tests/test-syssec-offline.sh   超时（>900s）
```

在容器里跑同一个脚本：**64 套件全过，46s**。

**根因**

不在代码，在**执行环境**：

```
容器：stdin 不是终端 → [[ -t 0 ]] 为假 → 跳过 confirm
真机：stdin 是终端   → [[ -t 0 ]] 为真 → confirm 等输入，没人输入 → 卡死
```

`lib/syssec.sh` 的 `_syssec_warn_exposure` 里有二次确认：

```bash
if [[ -t 0 && ${ASSUME_YES:-0} -ne 1 ]] && declare -F confirm; then
    confirm '仍要继续自动放行 80/443？' || return 1
fi
```

**这个判断本身是对的**（交互安装该问）。问题是测试脚本以真实终端执行时
也会走到这里，而测试没有任何输入。

这 13 个失败里，`test-health`、`test-postgresql`、`test-preflight-db`、
`test-help`、`test-redis` 等多个套件都受同一个影响。

**修法**

新增 `OG_NONINTERACTIVE` 开关（语义是「别问」，与 `ASSUME_YES` 同效但
不动业务语义）。**全部 64 个测试脚本**在 `set -uo pipefail` 之后统一
`export OG_NONINTERACTIVE=1`。

**验证**

```bash
bash tools/selfcheck.sh 2>&1 | tail -5
# 修复前 962s（含 900s 超时），修复后 ~50s
```

**教训**：容器里跑测试必须加 `-t` 才能覆盖到 `[[ -t 0 ]]` 为真的分支。
不加 `-t` 时，所有依赖终端判断的代码路径**根本没被测到**。

---

### 15. `doctor` 把连接正常的 MySQL 报成「SELECT 1 失败：1」

**现象**

```
[FAIL] mysql 连接    SELECT 1 失败：1
```

「失败：1」里的 `1` 正是 `SELECT 1` 的正确返回值 —— 连接完全正常。

**根因**

```bash
if out=$("$cli" ... -e 'SELECT 1' 2>&1) && [[ $out == 1 ]]; then
```

用「输出内容等于 1」判断成功。但客户端可能：

- 把提示 / 警告混进 stdout
- 输出带 `\r`（CRLF 换行）

两者都会让 `== 1` 不成立。

**修法**

以**退出码**为准，输出只做宽容确认：

```bash
out=$(...); rc=$?
if (( rc == 0 )) && [[ $out == *1* ]]; then ok
elif (( rc == 0 )); then warn   # 能连上但输出异常
else fail                       # 真连不上
```

**验证**

```bash
sudo bash oneghost doctor | grep -i mysql
# 应显示 [OK] mysql 连接  TCP + 密码认证，SELECT 1 成功
```

**通用教训**：判断「命令是否成功」看退出码，不要看输出内容。
输出只用来区分「成功但有异常」和「彻底失败」。

---

### 16. `doctor` 在缺少 curl 时报站点全部不可用

**现象**

容器里跑 `doctor`（容器通常不装 curl），所有站点都报：

```
[FAIL] 站点 xxx    无法连接（连接被拒绝 / 超时）
```

但站点其实没问题 —— 是验证工具缺失。

**根因**

`curl` 不存在时命令返回 127，`$(...)` 得到空，代码把空值当成了 HTTP
状态码 `000`，于是一律走失败分支。

**修法**

进 `doctor_check_sites` 先检查 curl：

```bash
if ! command -v curl >/dev/null 2>&1; then
    _doctor_skip sites '站点' '缺少 curl，无法做 HTTP 端到端验证'
    return 0
fi
```

**验证**

```bash
command -v curl || echo '没有 curl'
sudo bash oneghost doctor | grep 站点
# 无 curl 时应显示 SKIP 且说明原因，而不是 FAIL
```

**通用教训**：**工具的缺失不是服务的故障**。任何「因为环境里没有某个
工具而无法检查」的情况，都应该报 SKIP 并说明原因，不能报 FAIL ——
否则会把「没装 curl」误导成「站点全挂了」。

---

## 排查顺序建议

在 openEuler 上遇到安装失败，按这个顺序查：

1. **看版本号有没有被拼进路径** —— `grep -n 'OS_MAJOR' lib/*.sh`，
   凡是拼 URL 的都要确认走了 `os_el_major` / `_db_el_major`
2. **看是不是第三方仓库不支持** —— Remi / EPEL 一律不支持；
   MySQL / PGDG 靠 el9 映射可以，MariaDB 官方 el9 包缺 `libcrypt.so.2`，
   应改用发行版 MariaDB 10.11（脚本会自动切换）
3. **看 systemd 状态码** —— 127 = 命令找不到（通常是旧 drop-in 残留），
   其他码看 `journalctl -xeu <unit>`
4. **看日志里有没有自相矛盾的行** —— 同一个文件先生成后删除、
   同一个值先说 A 后说 B，都是强信号
5. **确认实际版本** —— PHP / MySQL 的「请求版本」和「实际版本」
   在 openEuler 上经常不一致

## 常用检查命令

```bash
# 发行版家族与 EL 映射
grep -E '^(ID|VERSION_ID|ID_LIKE)=' /etc/os-release

# PHP 实际版本与 socket
php -v | head -1
grep fastcgi_pass /etc/nginx/snippets/php-*.conf
ls /run/php-fpm/

# MySQL 实际状态
systemctl status mysqld --no-pager | head -5
# 凭据文件 600，仅 root 可读；sudo 必须包住整条命令，否则 $(sed …) 仍以普通用户执行
sudo bash -c 'mysql -uroot -p"$(sed -n "s/^DB_ROOT_PASSWORD=//p" /root/.oneghost_db_credentials)" -h127.0.0.1 -e "SELECT VERSION();"'

# 所有托管服务
systemctl is-active nginx php-fpm mysqld redis memcached postgresql

# 日志
sudo tail -50 /var/log/oneghost/oneghost-$(date +%Y%m%d).log
```

## 与已验证发行版的差异

| 能力 | Rocky / AlmaLinux / Debian | openEuler |
| --- | --- | --- |
| PHP 版本 | 请求什么装什么 | 只有发行版仓库的 8.3 |
| PHP 扩展 | Remi 全覆盖 | 发行版仓库，部分缺失（apcu / redis） |
| fail2ban | 可用 | **不可用** |
| 第三方仓库 | 原生支持 | 需 el9 映射 |
| systemd 单元 | 干净 | 可能有旧包残留的 drop-in |

## 反馈

如果你在 openEuler 上遇到本文档没覆盖的问题，请附上：

1. `grep -E '^(ID|VERSION_ID)=' /etc/os-release` 的输出
2. `/var/log/oneghost/oneghost-YYYYMMDD.log` 中失败段落
3. `bash oneghost preflight` 的完整输出

失败日志里**真实报错的最后几行**最关键，比结论行有用得多。