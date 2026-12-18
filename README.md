# AI_Code — 多 AI 工程配置中心 + 远程开发工具（SSHFS + SSH）

本仓库统一管理 **Claude Code / Codex / Antigravity (`agy`)** 的两大基础设施：

1. **多 AI 配置管控中心（[`config_hub/`](config_hub/ARCHITECTURE.md) + `bin/ai_config`）**：把跨项目通用的个人基线（L1）、实时机器人领域条件规则与开放标准 Skills（L2）、各 AI 的声明式配置补丁（不锁模型、不削弱原生能力、不混入单项目细节）纳入 Git 唯一真源；随时一键体检、脱敏导出、跨 AI 盲审，按目标预演、同步和回滚。
2. **远程开发与真机门禁（`bin/ai_remote` + `hosts.d/` + `lib/`）**：在本地运行三大 AI CLI，通过 SSHFS 编辑远程电脑代码，编译、测试、运行通过 SSH 在远程执行；远程电脑**不安装任何 AI 工具**，只需要 sshd。

---

## 多 AI 配置中心速查（`bin/ai_config`）

```bash
./bin/ai_config overview               # 全景总览：每个 AI 工具上你的全部个人规则、Skills、Hooks、MCP、插件与可还原备份
./bin/ai_config status                 # 一屏查看 Claude / Codex / agy 的版本、模型、规则体积、Skills/插件与健康度
./bin/ai_config doctor                 # 防削弱自动体检（静态预算、思考语言限制、effort 降档、死路径、失效软链、脚本/规则单项目泄漏）
./bin/ai_config inspect all            # 查看各 AI 磁盘配置摘要（自动脱敏，分享前复核）
./bin/ai_config diff claude --rules-only     # 仅看规则和技能变化（不动 settings 与状态栏）
./bin/ai_config apply claude --rules-only --dry-run  # 仅同步规则和技能的演练
./bin/ai_config diff antigravity       # 只读预览与 config_hub 真源的精确差异（支持 antigravity/claude/codex/all）
./bin/ai_config apply antigravity --dry-run  # 演练应用（不落盘）
./bin/ai_config apply antigravity            # 仅对显式指定的单个 AI 事务式应用（原子写入 + 自动生成可还原快照）
./bin/ai_config backups                # 查看全部可一键还原的历史快照列表
./bin/ai_config rollback antigravity   # 一键还原至最近一次 apply 前的完整状态（删掉新建软链、恢复原文件与旧目录，且还原本身也可撤销）
./bin/ai_config export                 # 导出脱敏审计快照到 ~/.local/state/ai_config/exports/(仓库外,0600)
```

- **设计原理、防削弱五铁律、省 Token 实践、多 AI 并行与配对评测**：详见 [`config_hub/ARCHITECTURE.md`](config_hub/ARCHITECTURE.md) 与 [`config_hub/manifest.toml`](config_hub/manifest.toml)。
- **跨 AI 盲审与外部技巧吸收提示词**：[`config_hub/prompts/`](config_hub/prompts/)。

## 一步启用全局快捷命令（可选，建议放到 `~/.bashrc`）

```bash
echo 'export PATH="$HOME/lumenma_code/AI_Code/bin:$PATH"' >> ~/.bashrc
source ~/.bashrc
```

配置完成后，可在**任意目录**直接执行（无需先 `cd` 到仓库）：

```bash
ai_remote agy open nvidia-57-100:atom_robot_test
ai_remote claude open nvidia-57-100:atom_robot_test

# 以下三个入口任选一个写入同一工作树，并行修改请使用不同工作树
ai_remote claude open nvidia-57-100:atom_robot_test_worktree_human_interaction
ai_remote agy open nvidia-57-100:atom_robot_test_worktree_human_interaction
ai_remote codex open nvidia-57-100:atom_robot_test_worktree_human_interaction

# 新建 worktree 分支，以下命令二选一
ai_remote claude worktree nvidia-57-100:atom_robot_test human_interaction
ai_remote agy worktree nvidia-57-100:atom_robot_test human_interaction
ai_config overview
ai_history -k 头部随动
ai_session_export --list
```

---

## 远程开发入口（SSHFS + SSH）

| 工具 | 统一命令 | 底层适配器与专属文档 | 开发说明怎么给到 AI |
|---|---|---|---|
| Claude | `./bin/ai_remote claude` | [`lib/adapters/claude.sh`](lib/adapters/claude.sh) · [说明](config_hub/adapters/claude/README.md) | 启动参数注入，不写项目文件 |
| Codex | `./bin/ai_remote codex` | [`lib/adapters/codex.sh`](lib/adapters/codex.sh) · [说明](config_hub/adapters/codex/README.md) | 启动参数注入，不写项目文件 |
| agy | `./bin/ai_remote agy` | [`lib/adapters/antigravity.sh`](lib/adapters/antigravity.sh) · [说明](config_hub/adapters/antigravity/README.md) | 写入项目根 `GEMINI.md` 的标记段 |

三个入口命令完全相同，共用 [`hosts.d/`](hosts.d/README.md) 配置和 [`lib/`](lib/) 实现。

```text
~/remote/<主机>/<项目>  ── sshfs ──>  远程 <项目目录>      AI 在这里读写文件
ssh <别名> "cd <远程目录> && <命令>"                       编译/测试/git 在远程执行
```

---

## 快速开始

```bash
sudo apt install sshfs jq
cd /home/luchuang/lumenma_code/AI_Code

./bin/ai_remote claude check nvidia-57-100                   # 诊断 SSH、连接复用、目录、挂载(claude/codex/agy 均可)
./bin/ai_remote claude open nvidia-57-100                    # 挂载并启动(默认项目)
./bin/ai_remote agy open nvidia-57-100:atom_robot_test       # 指定项目
./bin/ai_remote claude umount nvidia-57-100                  # 卸载(有进程在用时拒绝)
```

新主机：

```bash
./bin/ai_remote claude add robot3          # 交互生成 hosts.d/robot3.conf
./bin/ai_remote claude setup-ssh robot3    # 免密登录 + 生成带 ControlMaster 的 ssh 别名
./bin/ai_remote claude cm-setup robot3     # 已有别名、只缺连接复用时用这个
```

**必须免密 + ControlMaster**：每条远程命令都复用同一条 SSH 连接（实测单次往返约 7 ms），AI 执行命令才不卡。没有免密别名的主机，`open` 会直接拒绝并提示先运行 `setup-ssh`。

## 多项目、多 AI 同时开发

```bash
./bin/ai_remote claude add-project nvidia-57-100 ros_ws /home/nvidia/ros2_ws/src
./bin/ai_remote claude open nvidia-57-100:atom_robot_test     # 终端 A
./bin/ai_remote agy open nvidia-57-100:ros_ws                 # 终端 B
./bin/ai_remote claude worktree nvidia-57-100:atom_robot_test human_interaction
                                                              # 同一仓库并行: 远程建 <基础>_worktree_<任务名> 并 1:1 登记挂载(默认分支 feature/<任务名>)
./bin/ai_remote claude worktree-list nvidia-57-100:atom_robot_test
                                                              # 查看远程所有 worktree 与本地挂载状态
./bin/ai_remote claude worktree-remove nvidia-57-100:atom_robot_test_worktree_human_interaction
                                                              # 安全卸载、移除远程 worktree、prune 并清理登记(--delete-branch 顺便删已合并分支)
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

./bin/ai_remote claude pull nvidia-57-100:atom_robot_test           # 第一次: 远程 -> 本地
./bin/ai_remote claude open nvidia-57-100:atom_robot_test           # 启动前先预览,有删除会先问你
./bin/ai_remote claude sync nvidia-57-100:atom_robot_test --dry-run # 手动预览
```

- **远程目录限制**：sync 项目的远程目录不能是 `/`、一级目录或家目录本身（推送带 `--delete`）。
- **推送方式**：`rsync -rlpt --delete`，`build/ install/ log/ .git` 不推送，远程的这几个目录也不会被删。要排除更多路径，在 conf 里写 `SYNC_EXCLUDES=(…)`。
- **自动推送**：每次 Edit/Write 后自动推送。推送失败时会告诉 AI“远程是旧代码”。
- **会删除远程文件时**（远程有、本地没有的文件，例如远程录的包、标定结果），自动推送和 `sync` 都**不执行**，而是列出这些文件。你确认要删时，运行 `sync <目标> --allow-delete`；要保留，就把它们移出项目目录，或者先拉回本地。

## Bash 自动改写（`--rewrite`，仅 Claude）

AI 忘了加 `ssh` 时，命令会在本地跑错机器。`--rewrite` 会把没包 ssh 的命令自动改写成 `ssh <别名> 'cd <远程目录> && <命令>'`，命令里的本地挂载路径也会换成远程路径。

```bash
./bin/ai_remote claude open nvidia-57-100 --rewrite    # 单次启用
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
- **审批档位（`ROBOT_APPROVAL`）**：
  - `strict`（默认）：启动时钉死逐次人工确认，覆盖全局自动模式（Claude `--permission-mode manual`、Codex `-a on-request`、agy `--mode accept-edits` + `permissions.ask: ["command(*)"]`）。
  - `guarded-auto`（可在 `hosts.d/<主机>.conf` 按主机显式启用）：放行常规开发/编译/只读命令以提效（Claude `--permission-mode auto` + `guard-bash.sh --ask-high-risk` 对 `git commit/push`/`rm -r`/包管理强制询问；Codex `--approve-for-me`；agy `toolPermission: "always-proceed"` + 按 token 匹配的本地 `deny`/`ask` 与禁直接 `*/ssh`），同时**完整保留全部底层真机 `deny` 硬门禁**（`remote-guard.sh` + Claude `PreToolUse`）。需对每条远程命令逐次人工确认请保持默认 `strict`。
  - 经 `--` 透传或写在 `AGY_EXTRA_ARGS` 里的仍只允许同等或更严的模式；`ROBOT=no` 的主机沿用全局配置。
- **命令门禁**：`open` 把会话专用的 `ssh`、`git` 包装放到 PATH 最前面，对三个 AI 都生效，实现见 [`lib/remote-guard.sh`](lib/remote-guard.sh)。
  - 只要 ssh 到任何一台真机主机，命令文本和经 stdin 传入的脚本（`bash -s`、heredoc）一旦命中 [`lib/robot-deny.regex`](lib/robot-deny.regex) 就拒绝，exit 126。规则覆盖 `ros2 launch/run`、`topic pub`、`service call`、`bag play`、`cansend`、`ip link set`、写串口 / GPIO / I2C / 寄存器、内核模块装卸、`kill`、容器启停、`systemctl`/`service`、`reboot`、`sudo`/`su`/`pkexec` 等；选项插在命令和子命令之间（`systemctl --user stop`、`docker compose -f x up`）同样拦截。远程命令以 `ssh -G` 的生效配置为准，`-F` 或 ssh 配置里的 `RemoteCommand` 也检查。
  - 会丢改动的操作（`git checkout/reset/clean/stash`、全仓库格式化，规则见 [`lib/repo-write.regex`](lib/repo-write.regex)；本地 git 别名按展开后的命令检查）：
    - 远程同一目录还有其他 AI 会话时，直接拒绝；
    - 否则列出远程未提交的改动，你确认后，AI 才能带 `RC_CONFIRM=<令牌>` 重跑；
    - 改动内容一有变化，令牌就失效。
  - 任何环节出错都按拒绝处理（fail closed）。审计日志在 `~/.cache/remote-ai/audit/audit.log`。
- **透传参数限制**：`open … --` 之后不允许跳过权限、预先批准工具或关闭 hook 的参数（`--bare`、`--allowedTools`、Codex 的 `-a`/`-s`/`-p`/`-c` 等），所有主机都生效；ROBOT=no 需要跳过权限时用 `-y`。透传与 `AGY_EXTRA_ARGS` 共用一份检查（`cli_arg_violation`）。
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
./bin/ai_history                       # 三个工具各列最近 10 个对话（等价 tools/ai-history.sh）
./bin/ai_history claude -n 30          # 只看 Claude,列 30 个
./bin/ai_history -k 头部随动           # 按关键词找,提示词、回复、命令输出都算
```

每个对话会显示：最后活动时间、对话 ID、项目目录、首条提示词，以及一条能直接复制的**恢复命令**。脚本只读，不改任何记录。

**第 2 步：打开对话查看或继续**

执行第 1 步给出的恢复命令，例如：

```bash
./bin/ai_remote claude open nvidia-57-100:atom_robot_test -- --resume <对话ID>
```

完整的历史会在工具界面里显示，往上翻就能看；接着输入就能继续对话。想直接用工具自带的列表选择，也可以这样：

| 工具 | 列表选择 | 接着最近一次 |
|---|---|---|
| Claude | `open <目标> -- --resume` | `open <目标> -- --continue` |
| Codex | `open <目标> -- resume`（加 `--all` 显示所有目录） | `open <目标> -- resume --last` |
| agy | `open <目标> -- -r <ID>`（ID 从第 1 步获得） | `open <目标> -- --continue` |

务必通过本工具的 `open … --` 恢复。在挂载目录里直接运行 `claude --resume`，恢复的会话没有命令门禁，也没有开发说明。

**第 3 步（可选）：单独导出某次会话为干净的 Markdown**

统一使用 `./bin/ai_session_export`（同时支持 **agy / Claude Code / Codex**，自动脱敏密钥、原子写入），默认输出到本仓库的 [`session_exports/`](session_exports/README.md) 两个隔离目录：

- `session_exports/local_only/`：**默认（不提交，已写入 `.gitignore`，权限 `0700/0600`）**
- `session_exports/shared/`：**显式加 `--shared` / `--commit` 才写入（Git 跟踪，强制脱敏，拒绝 `--no-mask`）**

```bash
./bin/ai_session_export --list                                        # 列出三端最近会话及导出命令
./bin/ai_session_export <会话ID或唯一前缀>                              # 默认导出到 session_exports/local_only/（不提交）
./bin/ai_session_export <ID> --full --name ai_config_hub_design       # 含折叠思考与工具输出，自动加 _full 后缀
./bin/ai_session_export <ID> --shared --name ai_config_hub_design     # 导出到 session_exports/shared/（准备提交）
./bin/ai_session_export --latest --tool agy                           # 导出最近一次 agy 会话
```

也可通过 `-o <路径>` 或 `--stdout` 覆盖默认路径；Claude 会话内仍可用原生 `/export`。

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

- **Warp 里误按 Ctrl+Z，提示 `[1]+ 已停止`**：进程只是被挂起，没有退出，对话也还在。在同一个终端输入 `fg` 回车；有多个任务时先 `jobs`，再 `fg %1`。不要按 `Ctrl+C`，那会终止进程。`fg` 提示没有这个任务时，进程已经结束，用上方向键取出原命令重新执行。关掉整个终端后要接着看对话，用上面的「查看历史对话」，不要用 `fg`。
- **挂载失效或卡住**：重新 `open`/`mount` 会自动恢复，也可以 `umount <主机> --force`。
- **`/dev/fuse` 不存在**：`sudo modprobe fuse && sudo apt install fuse3`。
- **Codex 无法 ssh**：脚本已经加了 `-c sandbox_workspace_write.network_access=true`。如果 Codex 沙箱报 `bwrap: setting up uid map`，原因是 Ubuntu 的 `kernel.apparmor_restrict_unprivileged_userns=1`。
- **有线还是无线**：优先有线。`nvidia-57-100`（有线）和 `10.17.18.33`（无线）是同一台机器。2026-11-27 实测：有线 RTT 0.2 ms、吞吐约 470 Mbit/s；无线 RTT 2.4 ms、吞吐约 29 Mbit/s。
- **全仓库搜索慢**：经 sshfs 在本地扫全仓库要 2–8 s，远程 `rg` 只要 0.02–0.04 s。开发说明里已经要求 AI 在远程搜索。

## 辅助工具（`tools/`）

| 工具 | 用途 |
|---|---|
| [`tools/ai-history.sh`](tools/ai-history.sh)（`bin/ai_history`） | 三端只读历史检索与恢复命令生成（`agy` 融合 `history.jsonl` + `conversation_summaries.db`） |
| [`tools/ai_session_export.py`](tools/ai_session_export.py)（`bin/ai_session_export`） | 单会话脱敏 Markdown 导出 |
| [`tools/backup-ai-logs.sh`](tools/backup-ai-logs.sh) | 增量备份三端本地会话（含 agy SQLite 一致快照、`conversation_summaries.db` 与 `brain/`） |
| [`tools/compare_ai_runs.py`](tools/compare_ai_runs.py) | 离线配对评测统计（通过率、退化、每通过项 token/耗时对比） |
| [`tools/kitt_clangd_mcp.py`](tools/kitt_clangd_mcp.py) | 远程只读 `clangd` C++ 语义索引 MCP（支持 `REMOTE_CLANGD_*` 环境变量与自动路径推导） |
| [`tools/ros2_readonly_mcp.py`](tools/ros2_readonly_mcp.py) | 严格只读白名单 ROS 2 诊断与相机单帧抓取 MCP |
| [`tools/install-sshfs.sh`](tools/install-sshfs.sh) | 校验 sha256 与 GPG 签名编译安装 sshfs ≥ 3.7.7 |

## 测试

```bash
tests/run.sh                                              # 全量离线测试：SSHFS / 门禁 / worktree / tools + Python 单测
python3 -I -m unittest discover -s tests -p "test_*.py"   # 只跑 Python 单元测试（config_hub / session_export / compare_ai_runs / mcp_tools）
shellcheck -S warning bin/* lib/*.sh lib/adapters/*.sh tools/*.sh config_hub/scripts/*.sh tests/run.sh
git diff --check
```
