# codex-ssh：用 Codex 开发远程电脑上的代码

`./remote-codex.sh` 先把远程项目挂载到本地 `~/remote/<主机>/<项目>`，再在这个目录里启动 `codex`。Codex 直接读写挂载点里的文件；编译、测试、git 通过 `ssh` 在远程执行。远程电脑不用装任何 AI 工具。原理和安全机制见[仓库 README](../../README.md)，配置字段见 [hosts.d](../../hosts.d/README.md)。

## 1. 第一次使用

```bash
sudo apt install sshfs jq                 # 本机依赖(jq 用于把开发说明编码后传给 Codex)
cd ~/lumenma_code/AI_Code/Codex/codex-ssh

./remote-codex.sh list
./remote-codex.sh check nvidia-57-100     # SSH 免密、ControlMaster、项目目录、挂载、sshfs 版本
./remote-codex.sh setup-ssh nvidia-57-100 # check 提示没有免密别名时
./remote-codex.sh cm-setup nvidia-57-100  # check 提示未启用 ControlMaster 时
```

主机配置 `hosts.d/` 由三个工具共用。用 Claude 或 agy 配好的主机，这里可以直接用。

## 2. 日常开发

```bash
./remote-codex.sh open nvidia-57-100                     # 默认项目
./remote-codex.sh open nvidia-57-100:atom_robot_test     # 指定项目
./remote-codex.sh codex nvidia-57-100                    # codex 是 open 的简写
./remote-codex.sh umount nvidia-57-100                   # 结束后卸载(有进程在用时拒绝)
```

`open` 会用下面这些参数启动 Codex：

| 参数 | 作用 |
|---|---|
| `-c developer_instructions="…"` | 注入开发说明：命令在远程执行、在远程搜索、真机安全规则。不写 `AGENTS.md` |
| `--sandbox workspace-write` | 只能写挂载点。conf 的 `SANDBOX_MODE` 可改为 `read-only`；ROBOT=yes 的主机禁止 `danger-full-access` |
| `-c sandbox_workspace_write.network_access=true` | 沙箱默认禁网，不放开就无法 ssh。由 conf 的 `CODEX_NETWORK="yes"` 控制 |

会话里让 Codex 编译、测试、搜索，它会用 `ssh nvidia-57-100 "cd <远程目录> && …"` 在远程执行。

## 3. 和 Claude、agy 同时开发

```bash
./remote-codex.sh open nvidia-57-100:atom_robot_test                 # 终端 A: Codex
../../Claude/claude-ssh/remote-claude.sh open nvidia-57-100:ros_ws   # 终端 B: Claude 改另一个项目
./remote-codex.sh sessions nvidia-57-100                             # 远程上有哪些 AI 会话
```

同一个项目可以多个 AI 同时开，它们共用同一个挂载点。但不要让它们改同一个文件；要在同一仓库里并行开发，用 worktree 分开：

```bash
./remote-codex.sh worktree nvidia-57-100:atom_robot_test codex-feat   # 远程新建 worktree 和分支 wt/codex-feat
./remote-codex.sh open nvidia-57-100:codex-feat
```

## 3.5 项目规则与长任务

- **项目规则**：Codex 原生读取项目根的 `AGENTS.md`（三个 AI 共用的项目规则）。开发说明经 `developer_instructions` 注入，两者不冲突；冲突时，真机安全以更严的一方为准，其余以 `AGENTS.md` 为准。
- **长任务**：预计超过 2 分钟的编译、测试，Codex 会按注入的写法放到远程后台（日志 `/tmp/ai-jobs/<名>.log`，退出码在 `.rc`）并轮询，以退出码为准。想自己查看：`ssh nvidia-57-100 'tail -f /tmp/ai-jobs/*.log'`。

## 4. 会被拦下的命令

门禁在 `ssh`、`git` 这一层，不依赖 Codex 本身，所以对 Codex 一样有效：

- **真机动作命令**：ssh 到任何真机主机时，`ros2 launch/run`、`topic pub`、`service call`、`bag play`、`cansend`、写串口或 GPIO、`kill`、`systemctl`、`reboot`、`sudo` 等一律拒绝（exit 126）。经 `bash -s` 或 heredoc 从 stdin 传入的脚本也会被检查。
- **整仓库写操作**：`git checkout/reset/stash/clean`、全仓库格式化，挂载点里的本地 git 也算在内。
  - 远程还有其他 AI 会话在开发时，直接拒绝。
  - 否则会列出改动清单，你同意后 Codex 才能加 `RC_CONFIRM=<令牌>` 重跑。
- **ROBOT=yes 的主机**：拒绝 `open -y`（Codex 的 `--dangerously-bypass-approvals-and-sandbox`）。

## 5. 不支持的功能

- **sync 模式**：依赖 Claude 的 PostToolUse hook 在每次编辑后推送，Codex 没有对应机制，`open` 会直接拒绝。
- **`--rewrite`**：依赖 Claude 的 PreToolUse hook。conf 里写的 `REWRITE_BASH=yes` 对 Codex 不起作用。

## 5.5 查看历史对话

关掉终端后，对话还在本机（`~/.codex/sessions/` 下，不自动删除）。

```bash
# 在本工具目录下执行(与上文各节一致)
../../tools/ai-history.sh codex               # 1. 列出最近对话: 时间、对话 ID、项目、首条提示词、恢复命令
../../tools/ai-history.sh codex -k 关键词     #    按关键词找(提示词、回复、命令输出都算);-n 30 列更多
```

```bash
# 2. 复制第 1 步给出的恢复命令执行,在工具里往上翻看完整历史,也可以接着对话
./remote-codex.sh open nvidia-57-100:atom_robot_test -- resume <对话ID>
```

| 想做的事 | 命令 |
|---|---|
| 从列表里选 | `./remote-codex.sh open <目标> -- resume`（看不到时加 `--all`） |
| 接着最近一次 | `./remote-codex.sh open <目标> -- resume --last` |
| 打开指定对话 | `./remote-codex.sh open <目标> -- resume <对话ID>` |

- **一定要通过 `open … --` 恢复**：直接在挂载目录里运行 `codex` 的恢复命令，会话没有命令门禁和开发说明。
- **会话列表按目录区分**：要用同一个 `主机:项目` 打开，才能看到这个项目的历史。
- **保存成文本**：Codex 没有导出命令；在会话里用 `/rollout` 查看记录文件的路径，复制到 `~/ai-logs/export/` 即可。

## 6. 常见问题

| 现象 | 处理 |
|---|---|
| `bwrap: setting up uid map: Permission denied` | Ubuntu 24.04 开启了 `kernel.apparmor_restrict_unprivileged_userns=1`，Codex 的沙箱起不来。可以给 Codex 配 AppArmor profile，或者由你权衡后执行 `sudo sysctl kernel.apparmor_restrict_unprivileged_userns=0`（会降低整机隔离） |
| Codex 无法 ssh | 确认 conf 里 `CODEX_NETWORK="yes"`、`SANDBOX_MODE="workspace-write"` |
| `open` 提示没有免密 ssh 别名 | `./remote-codex.sh setup-ssh <主机>` |
| 提示 `AGENTS.md 含旧版工具写入的标记段` | 项目仓库里提交了旧的工具说明段。注入的新说明会优先；建议在仓库里删掉这一段 |
| 想看这次注入的开发说明 | `./remote-codex.sh gen-md nvidia-57-100` |
| 审计日志里没有 Codex 的记录 | 正常：workspace-write 沙箱不允许写 `~/.cache/remote-ai/audit` |
