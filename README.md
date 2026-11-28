# AI 远程开发工具（SSHFS + SSH）

在本地运行 **Claude Code / Codex / Antigravity (`agy`)**，通过 SSHFS 编辑远程电脑上的代码，编译、测试、运行通过 SSH 在远程执行。远程电脑**不安装任何 AI 工具**，只需要 sshd。

| 工具 | 入口 | 开发说明怎么给到 AI |
|---|---|---|
| Claude | [`Claude/claude-ssh/remote-claude.sh`](Claude/claude-ssh/remote-claude.sh) | 启动参数注入，不写项目文件 |
| Codex | [`Codex/codex-ssh/remote-codex.sh`](Codex/codex-ssh/remote-codex.sh) | 启动参数注入，不写项目文件 |
| agy | [`Antigravity/antigravity-ssh/remote-antigravity.sh`](Antigravity/antigravity-ssh/remote-antigravity.sh) | 写入项目根 `GEMINI.md` 的标记段 |

三个入口命令完全相同，共用 [`hosts.d/`](hosts.d/README.md) 配置和 [`lib/`](lib/) 实现。

```text
~/remote/<主机>/<项目>  ── sshfs ──>  远程 <项目目录>      AI 在这里读写文件
ssh <别名> "cd <远程目录> && <命令>"                       编译/测试/git 在远程执行
```

---

## 快速开始

```bash
sudo apt install sshfs jq
cd Claude/claude-ssh                                     # Codex / agy 换对应目录即可

./remote-claude.sh check nvidia-57-100                   # 诊断 SSH、连接复用、目录、挂载
./remote-claude.sh open nvidia-57-100                    # 挂载并启动(默认项目)
./remote-claude.sh open nvidia-57-100:atom_robot_test    # 指定项目
./remote-claude.sh umount nvidia-57-100                  # 卸载(有进程在用时拒绝)
```

新主机：

```bash
./remote-claude.sh add robot3          # 交互生成 hosts.d/robot3.conf
./remote-claude.sh setup-ssh robot3    # 免密登录 + 生成带 ControlMaster 的 ssh 别名
./remote-claude.sh cm-setup robot3     # 已有别名、只缺连接复用时用这个
```

**必须免密 + ControlMaster**：每条远程命令都复用同一条 SSH 连接（实测单次往返约 7 ms），AI 执行命令才不卡。没有免密别名的主机，`open` 会直接拒绝并提示先运行 `setup-ssh`。

## 多项目、多 AI 同时开发

```bash
./remote-claude.sh add-project nvidia-57-100 ros_ws /home/nvidia/ros2_ws/src
./remote-claude.sh open nvidia-57-100:atom_robot_test     # 终端 A
./remote-claude.sh open nvidia-57-100:ros_ws              # 终端 B
./remote-claude.sh worktree nvidia-57-100:atom_robot_test feat-x   # 同一仓库并行: 远程建 worktree 并登记为新项目
```

- 你本人和多个 AI 可以同时改同一台远程电脑。远程目录是唯一真源，改动最多延迟 1–5 s 可见。
- 两个 AI 改**同一个文件**仍会互相覆盖：按文件或子目录分工，或者用 `worktree` 分开。
- `sessions <主机>` 查看远程上有哪些 AI 会话在开发，`--prune` 清理已过期的登记。

## 命令

| 命令 | 说明 |
|---|---|
| `open <主机[:项目]> [-y]` | 挂载 → 建立命令门禁 → 给 AI 开发说明 → 启动 CLI（`claude`/`codex`/`agy` 是同义词） |
| `list` / `status [目标]` / `check [主机]` | 状态与诊断 |
| `mount` / `umount <目标> [--force]` / `mount-all` / `umount-all` | 挂载管理 |
| `sessions <主机> [--prune]` | 远程上活跃的 AI 会话 |
| `add` / `add-project` / `worktree` / `remove` | 配置管理 |
| `setup-ssh` / `cm-setup <主机>` | 免密 / 连接复用 |
| `ssh <目标>` | 进入远程项目目录的 shell |
| `gen-md <目标>` | 查看本次给 AI 的开发说明（agy 会写入 `GEMINI.md`） |
| `sync <目标> [--dry-run\|--allow-delete]` / `pull <目标> [--force]` | sync 模式：推送 / 初次拉取（见下节） |
| `open <目标> --rewrite` | Claude：没包 ssh 的命令自动改写到远程执行（见下节） |

## sync 模式（可选，单人单 AI 时更快）

本地放一份完整副本 `~/remote-src/<主机>/<项目>`，AI 在本地读写和搜索，速度和本地仓库一样。每次编辑后自动用 rsync 推送到远程，编译仍在远程进行。**只适合一个人、一个 AI 改这个目录**：远程上别人的改动会被覆盖。只有 Claude 支持（依赖它的 PostToolUse hook）。

```bash
# hosts.d/<主机>.conf 里按项目开启
PROJECT_MODES=([atom_robot_test]=sync)

./remote-claude.sh pull nvidia-57-100:atom_robot_test           # 第一次: 远程 -> 本地
./remote-claude.sh open nvidia-57-100:atom_robot_test           # 启动前先预览,有删除会先问你
./remote-claude.sh sync nvidia-57-100:atom_robot_test --dry-run # 手动预览
```

- **推送方式**：`rsync -rlpt --delete`，`build/ install/ log/ .git` 不推送，远程的这几个目录也不会被删。要排除更多路径，在 conf 里写 `SYNC_EXCLUDES=(…)`。
- **自动推送**：每次 Edit/Write 后自动推送。推送失败时会告诉 AI“远程是旧代码”。
- **会删除远程文件时**（远程有、本地没有的文件，例如远程录的包、标定结果），自动推送和 `sync` 都**不执行**，而是列出这些文件。你确认要删时，运行 `sync <目标> --allow-delete`；要保留，就把它们移出项目目录，或者先拉回本地。

## Bash 自动改写（`--rewrite`，仅 Claude）

AI 忘了加 `ssh` 时，命令会在本地跑错机器。`--rewrite` 会把没包 ssh 的命令自动改写成 `ssh <别名> 'cd <远程目录> && <命令>'`，命令里的本地挂载路径也会换成远程路径。

```bash
./remote-claude.sh open nvidia-57-100 --rewrite    # 单次启用
REWRITE_BASH="yes"                                 # 或写进 conf 常开(只对 Claude 生效,Codex/agy 忽略)
```

- **不改写的命令**：
  - 已经是 ssh 的命令，包括带 `RC_CONFIRM=…`、`timeout`、`env` 前缀的；
  - 以 `LOCAL=1 ` 开头的命令（需要在本地执行时用）；
  - 匹配 conf 中 `REWRITE_LOCAL_REGEX` 的命令。sync 模式下默认是 `^git`，git 在本地执行。
- **权限与门禁**：Claude 按改写后的命令询问权限，真机门禁检查的也是改写后的命令。

## 真机安全

hosts.d 里的主机默认 `ROBOT="yes"`，即连接着真实执行器。对这类主机：

- **禁止跳过权限**：拒绝 `-y`。conf 里写 `SKIP_PERMISSIONS=yes`、`SANDBOX_MODE=danger-full-access`，或给 agy 加跳过权限的参数，启动前就会报错。
- **命令门禁**：`open` 把会话专用的 `ssh`、`git` 包装放到 PATH 最前面，对三个 AI 都生效，实现见 [`lib/remote-guard.sh`](lib/remote-guard.sh)。
  - 只要 ssh 到任何一台真机主机，命令文本和经 stdin 传入的脚本（`bash -s`、heredoc）一旦命中 [`lib/robot-deny.regex`](lib/robot-deny.regex) 就拒绝，exit 126。规则覆盖 `ros2 launch/run`、`topic pub`、`service call`、`bag play`、`cansend`、写串口或 GPIO、`kill`、`docker run`、`systemctl`、`reboot`、`sudo` 等。
  - 会丢改动的操作（`git checkout/reset/clean/stash`、全仓库格式化，规则见 [`lib/repo-write.regex`](lib/repo-write.regex)）：
    - 远程同一目录还有其他 AI 会话时，直接拒绝；
    - 否则列出远程未提交的改动，你确认后，AI 才能带 `RC_CONFIRM=<令牌>` 重跑；
    - 改动内容一有变化，令牌就失效。
  - 任何环节出错都按拒绝处理（fail closed）。审计日志在 `~/.cache/remote-ai/audit/audit.log`。
- **Claude 的额外检查**：Claude 另挂一个 PreToolUse hook（[`lib/guard-bash.sh`](lib/guard-bash.sh)），本地命令也按同一套规则检查。

**门禁的边界**：它只看命令文本，拦不住 Python 脚本内部发出的指令，也拦不住远程脚本文件里的动作，或者用绝对路径 `/usr/bin/ssh` 的调用；令牌本身 AI 也看得到。真正可靠的边界，是在远程给 AI 建一个低权限账号：不给 sudo，不加 dialout/CAN 组。

## 开发说明怎么送达

开发说明告诉 AI：命令到远程执行、全仓库搜索在远程做、遵守真机安全规则。内容由 [`lib/instr-sshfs.md`](lib/instr-sshfs.md) 和 [`lib/instr-common.md`](lib/instr-common.md) 组成，约 2 KB，每次启动时生成。

- **Claude、Codex**：Claude 用 `--append-system-prompt-file`，Codex 用 `-c developer_instructions` 注入，不改动你的仓库。
- **旧版工具写入的标记段**（`<!-- >>> remote-*-ssh >>>`）：所在文件没被 git 跟踪，就自动删除；已被跟踪的不改，只提示你手动删除。
- **agy**：没有注入参数，只能写 `GEMINI.md`。这个文件如果已被 git 跟踪就不写，那次会话就读不到新说明。

## 项目规则：多个 AI 共用一份 `AGENTS.md`

工具规则（怎么在 sshfs 上工作、命令门禁、长任务写法）由本工具每次启动时注入，项目里不用写。**项目和团队规则**放在项目仓库里，三个 AI 共用一份：

| 文件 | 内容 | 是否提交 |
|---|---|---|
| `AGENTS.md` | 唯一的项目规则：常用命令、真机安全边界、团队约定、多 AI 协作与交接 | 提交 |
| `CLAUDE.md` | 只有一行 `@AGENTS.md`（Claude 通过导入读取） | 提交 |
| `GEMINI.md` | agy 的工具说明，由本工具生成 | 不提交（写入 `.git/info/exclude`） |

Codex 和 agy 会原生读取 `AGENTS.md`。2026-11-28 在临时仓库实测：agy 1.5.18 能直接读到，Claude Code 2.1.332 能通过 `@AGENTS.md` 读到；Codex 因用量受限，未实测。注入说明和 `AGENTS.md` 冲突时，真机安全以更严的一方为准，其余以 `AGENTS.md` 为准。

`AGENTS.md` 里列出需要授权的项目命令（例如 `run.sh stand`、`--execute`），同时写进主机 conf 的 `DENY_REGEX_EXTRA`，由命令门禁强制执行，不只靠 AI 自觉。示例见 `nvidia-57-100:atom_robot_test`。

## 长任务

预计超过 2 分钟的编译和测试，在远程用 `setsid nohup … timeout 3600 …` 放到后台跑，日志写 `/tmp/ai-jobs/<名>.log`，退出码写 `.rc`，然后轮询，以退出码为准（124 表示超时）。

- 原因：AI 工具执行单条命令有超时，前台干等会被中断。
- 已实测：ssh 立即返回，断开后任务继续运行，退出码与超时都记录正确。
- 范围：只用于不接触硬件的任务。运行程序、上机命令一律在前台执行。

## 查看历史对话

关掉终端（包括 Warp）后，对话没有丢：提示词、AI 的回复、执行过的命令和输出，三个 CLI 都存在本机。终端里看到的只是显示。

**第 1 步：找到对话**

```bash
tools/ai-history.sh                    # 三个工具各列最近 10 个对话
tools/ai-history.sh claude -n 30       # 只看 Claude,列 30 个
tools/ai-history.sh -k 头部随动        # 按关键词找,提示词、回复、命令输出都算
```

每个对话会显示：最后活动时间、对话 ID、项目目录、首条提示词，以及一条能直接复制的**恢复命令**。脚本只读，不改任何记录。

**第 2 步：打开对话查看或继续**

执行第 1 步给出的恢复命令，例如：

```bash
Claude/claude-ssh/remote-claude.sh open nvidia-57-100:atom_robot_test -- --resume <对话ID>
```

完整的历史会在工具界面里显示，往上翻就能看；接着输入就能继续对话。想直接用工具自带的列表选择，也可以这样：

| 工具 | 列表选择 | 接着最近一次 |
|---|---|---|
| Claude | `open <目标> -- --resume` | `open <目标> -- --continue` |
| Codex | `open <目标> -- resume`（加 `--all` 显示所有目录） | `open <目标> -- resume --last` |
| agy | `open <目标> -- -r <ID>`（ID 从第 1 步获得） | `open <目标> -- --continue` |

务必通过本工具的 `open … --` 恢复。在挂载目录里直接运行 `claude --resume`，恢复的会话没有命令门禁，也没有开发说明。

**第 3 步（可选）：保存成文本**

在 Claude 会话里输入 `/export ~/ai-logs/export/<日期>-<主题>.md`。Codex 在会话里用 `/rollout` 查看记录文件的路径，复制出来即可；agy 没有导出命令。

**保留期限**：
- Claude 按默认设置，30 天后自动删除旧对话；要长期保留的，用第 3 步导出。
- Codex 不自动删除。
- agy 未查到官方说明。
- 需要整体备份时，可以手动运行一次 [`tools/backup-ai-logs.sh`](tools/backup-ai-logs.sh)（增量复制到 `~/ai-logs/raw/`，不删除已有备份）。

## 挂载参数

`reconnect`、`auto_cache`、`dir_cache` 5 s、`attr_timeout=1`、`ServerAliveInterval=15`，sshfs 用独立的 SSH 连接（`ControlPath=none`）。

- **不用 `kernel_cache`**：否则远端和其他 AI 的改动会长时间看不到。
- **不用 `compression`**：会增加 Jetson 的 CPU 负担。
- **不用 `follow_symlinks`**：会让搜索重复遍历 `install/`。

额外参数在 conf 里写 `SSHFS_EXTRA_OPTS=(…)`。

sshfs 低于 3.7.6 时存在 CVE-2026-47187 和 CVE-2026-48711。Ubuntu 24.04 的 apt 只有 3.7.3，可以用 [`tools/install-sshfs.sh`](tools/install-sshfs.sh) 从源码装到 `~/.local`（会校验 sha256 和签名）。

## 常见问题

- **挂载失效或卡住**：重新 `open`/`mount` 会自动恢复，也可以 `umount <主机> --force`。
- **`/dev/fuse` 不存在**：`sudo modprobe fuse && sudo apt install fuse3`。
- **Codex 无法 ssh**：脚本已经加了 `-c sandbox_workspace_write.network_access=true`。如果 Codex 沙箱报 `bwrap: setting up uid map`，原因是 Ubuntu 的 `kernel.apparmor_restrict_unprivileged_userns=1`。
- **有线还是无线**：优先有线。`nvidia-57-100`（有线）和 `10.17.18.33`（无线）是同一台机器。2026-11-27 实测：有线 RTT 0.2 ms、吞吐约 470 Mbit/s；无线 RTT 2.4 ms、吞吐约 29 Mbit/s。
- **全仓库搜索慢**：经 sshfs 在本地扫全仓库要 2–8 s，远程 `rg` 只要 0.02–0.04 s。开发说明里已经要求 AI 在远程搜索。

## 测试

```bash
tests/run.sh      # 离线测试,ssh/sshfs 全部用桩替换,约 50 s
```
