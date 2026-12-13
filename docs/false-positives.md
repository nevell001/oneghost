# 已知误报清单

> 记录「看起来像 bug、但经实证不是 bug」的判断，避免以后重复排查。
>
> **排查方法**：每条都附了「怎么验证的」。下次有人（人或 agent）再次报告
> 同一条时，先跑那条验证命令——如果结果和这里一致，直接跳过。

## 为什么需要这份清单

代码审计（尤其是由 LLM agent 做的）容易产生**看起来极其合理、实际不成立**的
结论。典型模式：

- 推理链正确，但对 bash/工具的实际行为判断错了
- 理论上可能触发，但实际输入规模远达不到触发条件
- 把**有意设计**当成疏忽

一轮 51 条报告里只有 4 条成立——剩下 47 条里如果有重复出现的，值得记下来。

---

## 1. `| grep -q` 在 `set -o pipefail` 下触发 SIGPIPE

**报告的说法**：`gzip -dc x | tail -5 | grep -q 'pattern'` 里 grep 一命中就退出，
上游收到 SIGPIPE（141），pipefail 让整个管道判失败，于是「明明匹配上了却走 else」。

**为什么不是**：SIGPIPE 只在**写端还有大量数据没写完**时发生。
`tail -5` 的输出只有几行，远小于管道缓冲区（通常 64KB），
`gzip`/`tail` 在 grep 退出前就已经写完了。

```bash
# 验证
set -uo pipefail
{ echo "-- MySQL dump"; echo "CREATE DATABASE \`a\`;"; echo "-- Dump completed on x"; } | gzip > /tmp/x.gz
tail_ok=0
gzip -dc /tmp/x.gz 2>/dev/null | tail -5 | grep -qE '^-- Dump completed' && tail_ok=1
echo "tail_ok=$tail_ok"   # → 1（正确）

gzip -dc /tmp/x.gz 2>/dev/null | tail -5 | grep -qE '^-- Dump completed'
echo "管道 rc=$?"          # → 0
```

**什么时候真的会踩**：写端输出远超管道缓冲区（几十 KB 以上），
且匹配出现在输出**早期**。项目里因此提供了 `text_has` / `text_has_i`
（`lib/common.sh`），对大文本做匹配时用它。

**我们自己踩过一次**：`tests/test-os-family-offline.sh` 里用
`printf '%s\n' "$CM" | grep -qF '...'` 检查 `lib/common.sh`（124KB）是否
含某段代码——内容明明有，断言却报「未包含」。原因就是这里的 SIGPIPE。
改成 bash 内置的 `[[ $CM == *'...'* ]]` 后正常。

**经验法则**：管道另一端是「整份文件内容」时，一律用 `[[ ]]` 或
`text_has`，不要用 `grep -q`。

```bash
# 真正会触发的情形
set -o pipefail
t=$(head -c 200000 /dev/urandom | base64)
printf '%s\n' "$t" | grep -q "A"; echo "rc=$?"    # → 141，命中却判失败
```

---

## 2. `grep -c` 返回带前导 0 的数字，`(( ))` 里变成八进制

**报告的说法**：`grep -c` 输出 `08`/`09`，`(( n > 0 ))` 会报 `value too great for base`。

**为什么不是**：`grep -c` 输出的是 `8`，**不带前导零**。

```bash
# 验证
n=$(printf 'CREATE DATABASE a\n%.0s' {1..8} | grep -c '^CREATE DATABASE')
echo "[$n]"          # → [8]
(( n > 0 )) && echo 真   # → 真
```

**什么时候真的会踩**：变量来自 `printf '%02d'`、`date +%m`、文件里手写的
`007` 之类。项目里凡是来自外部文本的数字都做了 `[[ $x =~ ^[0-9]+$ ]]` 校验。

---

## 3. 恢复菜单的 `read` 读不到 stdin

**报告的说法**：`restore_interactive_menu` 里先用 `while ... done < <(backup_list_with_detail)`
读列表，再 `read -r ans`——stdin 已被占用，读不到用户输入，
`${ans:-1}` 的默认值会让「只恢复数据库」变成「全部恢复」。

**为什么不是**：`< <(...)` 是**进程替换**，它给 `while` 换的是**一个独立的 fd**，
不占标准输入。

```bash
# 验证
f() {
  while IFS= read -r l; do :; done < <(printf "a\nb\n")
  read -r ans
  echo "read 得到: [$ans]"
}
printf "123\n" | { f; }     # → read 得到: [123]
```

**注意**：真正会出问题的是 `while ... < <(...)` 之后又用 `read < /dev/tty`
在**非终端**环境——那会失败。项目里 `_backup_pick_from_list` 用了
`< /dev/tty`（因为它前面可能有管道），恢复菜单没用（因为进程替换不占 stdin）。
两种写法都对，取决于上下文。

---

## 4. `local fd` 遮蔽导致内层函数 `unbound variable`

**报告的说法**：`https_enable` 有 `local fd`，`https_issue` 里用 `${fd:-...}`
读调用方的 fd；同名的 local 会遮蔽，导致读不到或报 unbound。

**为什么不是**：bash 是**动态作用域**——被调用函数能读到调用者的 `local` 变量。
只有内层函数**自己也声明**同名的 `local` 时才会遮蔽。

```bash
# 验证
outer()  { local fd=example.com; inner; }
inner()  { echo "读到: [${fd:-空}]"; }
outer      # → 读到: [example.com]

# 真正遮蔽的情形：内层自己也 local
inner2() { local fd; echo "[${fd:-空}]"; }   # → [空]
```

---

## 5. 「撤销」会重放过期快照

**报告的说法**：`menu_restore_snapshot` 恢复后把 `MENU_SNAP_VALID` 置 0，
但快照数组没清空；再次修改后按 u 会恢复到**过期**的快照。

**为什么不是**：每次进入配置项都会 `menu_snapshot` **重写**快照数组
（`wizard.sh:1612-1614` 等），不存在"过期快照"可用。

```bash
# 验证：第二次撤销的行为
# 实测（bash 5.2）：第一次撤销恢复成功；第二次正确提示「没有可撤销的」
```

---

## 6. 按天数清理备份不检查 `.backup-meta`

**报告的说法**：`backup_prune` 的按天分支直接 `rm -rf` 过期目录，
不检查有没有 `.backup-meta`，会把配置回滚目录当备份删掉。

**为什么不是**：这是**有意设计**，代码注释写明了：

```
只统计完整备份：每次写操作都会创建一个 run-* 回滚目录（没有 .backup-meta），
把它们算进份数会把真正的备份挤掉。没有元数据的目录交给按天清理。
```

无 `.backup-meta` 的是「配置回滚目录」，本来就需要过期清理。

---

## 7. `find -printf` 不可移植

**报告的说法**：`_backup_summary` 用了 GNU 专有的 `find -printf`，在 BusyBox / BSD find 下失败。

**为什么不是**：目标平台是 **Rocky/Debian/Ubuntu**，findutils 都是 GNU 版本。

```bash
# 验证
find --version | head -1      # GNU findutils
```

**前提**：脚本明确不支持 macOS / BSD / BusyBox 作为**目标机**
（macOS 只能作为开发机的 bash 3.2 语法检查环境）。

---

## 怎么判断一条报告值不值得验证

| 信号 | 说明 |
| --- | --- |
| 报告引用了**实测输出** | 值得查，但要看实测环境是否和目标平台一致 |
| 只给推理链、没有实测 | 优先怀疑——尤其涉及 bash 语义 |
| 涉及 `set -u` / `pipefail` / 进程替换 / 动态作用域 | 高度怀疑，这类语义容易被误判 |
| 说「注释与代码矛盾」 | 查注释——注释往往记录了为什么这样写 |
| 说「理论上可能」 | 先问「实际输入能达到这个条件吗」 |

## 验证一条报告的标准动作

```bash
# 1) 读代码，确认报告引用的行确实是这样
sed -n '440,455p' lib/backup.sh

# 2) 在容器里构造最小复现（不要只在脑子里推演）
docker run --rm debian:bookworm-slim bash -c 'set -uo pipefail; ...'

# 3) 确认目标平台的行为与开发机一致
#    （macOS 的 bash 3.2 / BSD 工具会给出错误结论）

# 4) 只有能稳定复现的才修
```

---

**最后核对日期**：2026-11-28（对应 commit `bf2218b`，审计 51 条中成立 4 条）
## 8. `status` 退出码被可选分支污染

**报告的说法**：`oneghost status && echo ok` 偶尔不打印 ok，但状态输出完整。

**结论：真 bug，已修（2026-12-13）。** 不是误报，记在这里是因为它属于同一类
「看起来像环境问题、实则是自己的末尾语句返回值」：`do_status` 最后一段若走到
`return 1` 的分支（例如无镜像档位时的 `mirror_status`），整个函数以 1 结束。
现在 `do_status` 显式 `return 0`，健康告警仍由 `health` 的退出码表达。

```bash
# 验证
sudo bash oneghost status >/dev/null; echo "rc=$?"   # → rc=0
```

## 9. 测试读到真机环境（不是产品 bug）

**报告的说法**：`test-db-unit` / `test-redis` / `test-self-update` 在真机上失败，怀疑产品坏了。

**为什么不是**：断言读到的是宿主机的 `/etc/init.d/mariadb`、真实 `valkey.service`、
`/etc/php/8.5`、非空 `/var/lib/mysql`、真实 `.git`。修法是给每个测试加隔离变量
（`DB_INITD_DIR`、`REDIS_UNIT_DIRS`、`PHP_ETC`、`OG_DB_DATADIRS`、`ws_su_git` 桩）。

**判断方法**：在同一个容器里先 `apt-get install mariadb-server redis-server valkey-server`
再跑 `bash tools/selfcheck.sh`；两次结果应完全一致。不一致就是测试没隔离，不是产品问题。
