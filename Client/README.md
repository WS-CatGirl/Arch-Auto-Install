# Client/bootstrap.sh

非交互引导器。只做三件事：**拉仓库 → 核验 → 交棒**。

它**不装系统**。分区、格式化、子卷、挂载、pacstrap、GRUB、chroot 配置全部由 `Arch-Auto-Install.sh` 与 `lib/install/` 下的阶段脚本完成。bootstrap 只负责把主脚本安全、完整地拿到本机并交出去。

## 用法

```bash
# 最简：默认分支、默认落点 /root/arch-auto-install
curl -fsSL https://ws-catgirl.top/bootstrap.sh | bash

# 钉住一个提交，内容不对就拒绝运行
AIT_EXPECT_SHA=<40 位 commit id> curl -fsSL https://ws-catgirl.top/bootstrap.sh | bash

# 只演练：照样拉取、核验，但不启动安装器
AIT_DRY_RUN=1 curl -fsSL https://ws-catgirl.top/bootstrap.sh | bash
```

要求：在已启动的 Arch 安装 ISO 里、以 root 运行。脚本会检查 `/etc/arch-release`，不是 Arch 直接报错退出。

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `AIT_REPO_URL` | `https://github.com/Whites0cks/Arch-Auto-Install.git` | 仓库地址 |
| `AIT_BRANCH` | `main` | 分支 |
| `AIT_TARGET` | `/root/arch-auto-install` | 仓库落点 |
| `AIT_EXPECT_SHA` | 空 | 非空则 commit 必须严格相等，否则拒绝运行 |
| `AIT_DRY_RUN` | 空 | `1` = 拉取并核验，但只打印 `exec` 而不启动安装器 |
| `AIT_NO_COLOR` | 空 | `1` = 关闭颜色（`NO_COLOR`、`TERM=dumb` 同效） |

## 四个步骤

1. **检查环境** — 必须 root、必须是 Arch、缺 `git` 时只装 `git` 这一个包。
2. **拉取** — 优先 `git clone --depth 1`；已存在 git 仓库则 `fetch` + `checkout FETCH_HEAD`；已存在但不是仓库则先警告再删掉重来。`git` 缺失或失败时退到 GitHub codeload 的 tar.gz（`https://codeload.github.com/<owner>/<repo>/tar.gz/refs/heads/<branch>`）。
3. **核验** — ① `git rev-parse HEAD` 与 `AIT_EXPECT_SHA` 比对（不符会打印期望值与实际值）；② `Arch-Auto-Install.sh`、`lib/common.sh`、`lib/config/main.sh`、`lib/install/stage-04-disk.sh` 必须存在且非空；③ 对树下所有 `*.sh` 跑 `bash -n`，任何一个解析失败就报出文件名与解析器原文并退出。语法坏掉的脚本交给安装器只会死得更晚、更难查。
4. **交棒** — 打印接下来会发生什么和三条提醒（别选 U 盘、双系统要保留 ESP、首次开机后 `ssh-keygen -R <host>`），然后 `exec bash "${AIT_TARGET}/Arch-Auto-Install.sh"`。用 `exec` 而不是 `bash ... && exit`，Ctrl-C 与退出码行为才和直接运行一致。

## 与 `Arch-Auto-Install.sh` 的分工

| | `Client/bootstrap.sh` | `Arch-Auto-Install.sh` |
|---|---|---|
| 职责 | 拉取、核验、交棒 | 真正的安装流程 |
| 交互 | 零交互 | 几十个问题 |
| 会动磁盘吗 | 不会 | 会（阶段 4–10） |
| 失败点 | 网络、分支、内容不完整、脚本语法 | 分区、格式化、pacstrap、GRUB…… |

一句话：**bootstrap 只交棒，不装机。**

## 已知边界

- 私有仓库不能用默认的交互式凭据：脚本设了 `GIT_TERMINAL_PROMPT=0`，git 会立刻失败而不是卡在用户名提示上；此时需要 URL 里带 token，或先手工 clone 好再跑本脚本（`AIT_TARGET` 指向已有仓库即可）。
- tar.gz 退路没有 git 元数据，所以只有「关键文件 + `bash -n`」两项能验；此时若设了 `AIT_EXPECT_SHA` 会直接拒绝运行。
