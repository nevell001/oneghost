# vendor/：第三方上游固定副本

本目录只存放**从上游官方仓库按 tag 固定**的第三方文件，供 `webstack.sh` 在
GitHub 不可达时从项目自己的 Gitee 仓库下载。文件内容保持上游原样，不做修改。
当前固定的 tag、commit、哈希与同步日期以 [`acme.sh.version`](acme.sh.version) 为准。

## acme.sh

| 文件 | 说明 |
| --- | --- |
| `acme.sh-<tag>.tar.gz` | GitHub tag 归档（含 `dnsapi/` 插件） |
| `acme.sh-<tag>.tar.gz.sha256` | 上面归档的 SHA256 |
| `acme.sh` | 同一 tag 内的单文件脚本（仅 webroot / standalone 可用，无 `dnsapi` 插件） |
| `acme.sh.sha256` | 单文件的 SHA256 |
| `acme.sh.version` | tag、commit、哈希、同步日期等元数据 |
| `LICENSE.acme.sh` | 上游 `LICENSE.md` 原样副本（GPL-3.0） |

- 上游：<https://github.com/acmesh-official/acme.sh>
- 许可证：GPL-3.0-only。acme.sh 以独立进程方式被调用，属于 GPL 聚合（mere
  aggregation），不影响本项目（MIT）的授权；但再分发本目录时请保留
  `LICENSE.acme.sh` 与上游版权声明。
- 为什么放在项目仓库里：Gitee 的一个仓库只能镜像一个 GitHub 上游，
  `nevell/oneghost` 无法直接镜像 `acmesh-official/acme.sh`。把固定副本放在
  本仓库的 `vendor/` 下，国内机器可直接从
  `https://gitee.com/nevell/oneghost/raw/main/vendor/...` 取到同一份文件，
  并用固定 SHA256 校验。

## 更新流程

```bash
# 维护者在能访问 GitHub 的机器上执行：
bash tools/sync-acme.sh --latest              # 自动取最新 tag
bash tools/sync-acme.sh --tag v3.1.6          # 固定到指定 tag
bash tools/sync-acme.sh --tag v3.1.6 --tarball /path/acme.sh.tar.gz   # 离线/代理场景
bash tools/sync-acme.sh --check               # 只校验本地副本与配置是否一致
bash tools/sync-acme.sh --outdated            # 查上游新 tag（0=最新，1=有新版，2=查询失败）
```

`--outdated` 只联网查询、不写文件，适合放进每周 cron / CI，发现新版本后再人工升级：

```cron
17 4 * * 1  cd /path/to/oneghost && bash tools/sync-acme.sh --outdated >>/var/log/acme-outdated.log 2>&1 || \
            echo "acme.sh 有新版本或查询失败" | mail -s "acme.sh vendor check" admin@example.com
```

同步完成后提交 `vendor/` 与 `config/mirrors.conf` 的变更，再推送到 Gitee。
旧版本的 `acme.sh-v*.tar.gz` 会保留，确认没有旧客户端依赖后可手工删除。

运行时找 acme.sh 的顺序：

- `--mirror cn`：`MIRROR_ACME_URLS`（本仓库 Gitee 固定 tarball）→ `ACME_TARBALL_URL`（官方同 tag 归档）
- 默认 / `--mirror off`：`ACME_TARBALL_URL` 优先，失败后仍会试 `MIRROR_ACME_URLS`
- 两种档位下 tarball 都失败时：`MIRROR_ACME_SINGLE_URLS`（本仓库 Gitee 单文件）→ `MIRROR_ACME_SINGLE_OFFICIAL`（官方同 tag 单文件）

任何来源下载后都会按 `ACME_TARBALL_SHA256` / `ACME_SINGLE_SHA256` 校验，
不匹配立即中止，不会把未知内容以 root 执行。
