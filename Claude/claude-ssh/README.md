# claude-ssh：用 Claude Code 开发远程电脑上的代码

`./remote-claude.sh` 先把远程项目挂载到本地 `~/remote/<主机>/<项目>`，再在这个目录里启动 `claude`。Claude 直接读写挂载点里的文件；编译、测试、git 通过 `ssh` 在远程执行。远程电脑不用装任何 AI 工具。原理和安全机制见[仓库 README](../../README.md)，配置字段见 [hosts.d](../../hosts.d/README.md)。

## 1. 第一次使用

```bash
sudo apt install sshfs jq                 # 本机依赖
cd ~/lumenma_code/AI_Code/Claude/claude-ssh

./remote-claude.sh list                   # 查看已配置的主机/项目
./remote-claude.sh check nvidia-57-100    # 诊断: SSH 免密、ControlMaster、项目目录、挂载、sshfs 版本
```

`check` 有报错时：

| 提示 | 处理 |
|---|---|
| 没有免密别名 | `./remote-claude.sh setup-ssh nvidia-57-100`，生成密钥并写入带 ControlMaster 的 ssh 别名 |
| 未启用 ControlMaster | `./remote-claude.sh cm-setup nvidia-57-100`，会先备份 `~/.ssh/config` |
| sshfs < 3.7.6 | `../../tools/install-sshfs.sh`（需要先 `sudo apt install libfuse3-dev meson ninja-build`） |
| 项目目录不存在 | 检查 `hosts.d/<主机>.conf` 中 `PROJECTS` 的路径 |

新增一台主机：

```bash
./remote-claude.sh add robot3                          # 交互填写用户、地址、项目目录,生成 hosts.d/robot3.conf
./remote-claude.sh setup-ssh robot3                    # 免密 + 连接复用
./remote-claude.sh add-project robot3 ros_ws /home/nvidia/ros2_ws/src   # 再加一个项目目录
```

## 2. 日常开发

```bash
./remote-claude.sh open nvidia-57-100                     # 默认项目
./remote-claude.sh open nvidia-57-100:atom_robot_test     # 指定项目(主机:项目)
./remote-claude.sh c nvidia-57-100                        # c / claude 是 open 的简写
```

`open` 依次完成以下几步：
1. 挂载项目目录。已挂载就复用；挂载失效时会先卸载再重挂。
2. 建立命令门禁。
3. 生成开发说明，用 `--append-system-prompt-file` 注入给 Claude，不写任何项目文件。
4. 在挂载点里启动 `claude`。

启动信息里会显示目标、模式、门禁和开发说明的送达方式。

在会话里可以直接对 Claude 说：
- “编译一下”：Claude 会执行 `ssh nvidia-57-100 "cd <远程目录> && colcon build …"`；
- “搜一下哪里用了 X”：在远程执行 `rg`，比经 sshfs 在本地扫全仓库快 100 倍；
- 读、改文件：直接操作挂载点里的路径。

结束后：

```bash
./remote-claude.sh umount nvidia-57-100       # 卸载该主机全部项目;有进程在用时拒绝,确认后可加 --force
./remote-claude.sh status nvidia-57-100       # 查看挂载状态
```

## 3. 多项目、多 AI 同时开发

```bash
./remote-claude.sh open nvidia-57-100:atom_robot_test      # 终端 A
./remote-claude.sh open nvidia-57-100:ros_ws               # 终端 B,另一个项目
../../Codex/codex-ssh/remote-codex.sh open nvidia-57-100   # 终端 C,Codex 和 Claude 共用同一个挂载
./remote-claude.sh sessions nvidia-57-100                  # 查看远程上有哪些 AI 会话在开发
```

- 你自己也可以同时在远程直接改代码。Claude 每次修改前都会重新读文件，发现内容和预期不一致就停下来报告。
- 两个 AI 不要改**同一个文件**。要在同一仓库里并行开发，用 worktree 分开：
  ```bash
  ./remote-claude.sh worktree nvidia-57-100:atom_robot_test feat-x   # 远程新建 worktree 和分支 wt/feat-x,并登记为项目 feat-x
  ./remote-claude.sh open nvidia-57-100:feat-x
  ```

## 3.5 项目规则与长任务

- **项目规则**：写在项目根 `AGENTS.md`，三个 AI 共用。Claude 通过项目根 `CLAUDE.md` 里的一行 `@AGENTS.md` 读取。新增团队规定时只改 `AGENTS.md`，不要写进 `CLAUDE.md` 或 `CLAUDE.local.md`。详见[仓库 README](../../README.md#项目规则多个-ai-共用一份-agentsmd)。
- **长任务**：预计超过 2 分钟的编译、测试，Claude 会按注入的写法放到远程后台（日志 `/tmp/ai-jobs/<名>.log`，退出码在 `.rc`）并轮询，以退出码为准。想自己查看：`ssh nvidia-57-100 'tail -f /tmp/ai-jobs/*.log'`。

## 4. 会被拦下的命令（真机安全）

`ROBOT="yes"` 的主机（默认就是）有以下限制：

- **禁止跳过权限**：`open -y` 会被拒绝。
- **真机动作命令**：Claude 执行 `ros2 launch/run`、`topic pub`、`service call`、`bag play`、`cansend`、写串口或 GPIO、`kill`、`systemctl`、`reboot`、`sudo` 这类命令时，会被拦下（exit 126）。Claude 会把完整命令写出来，交给你在自己的终端执行。
- **整仓库写操作**：`git checkout/reset/stash/clean`、全仓库格式化会先被拦下。
  - 远程还有其他 AI 会话在开发时，直接拒绝。
  - 否则 Claude 会把门禁列出的改动清单给你看。你同意后，它才会按提示加 `RC_CONFIRM=<令牌>` 重跑。

## 5. 可选：Bash 自动改写（`--rewrite`）

Claude 有时会忘记加 `ssh`，命令就会在本地（错误的机器）上执行。打开 `--rewrite` 后，没包 ssh 的命令会自动改写到远程执行：

```bash
./remote-claude.sh open nvidia-57-100 --rewrite
# 常开: 在 hosts.d/nvidia-57-100.conf 里写 REWRITE_BASH="yes"(只对 Claude 生效)
```

| Claude 执行的命令 | 实际执行 |
|---|---|
| `hostname && pwd` | `ssh nvidia-57-100 'cd <远程目录> && hostname && pwd'` |
| `cat ~/remote/nvidia-57-100/atom_robot_test/a.cpp` | 本地挂载路径换成远程路径后在远程执行 |
| `ssh …`、`RC_CONFIRM=… ssh …`、`timeout 600 ssh …` | 不改写 |
| `LOCAL=1 <命令>` | 不改写，在本地执行 |

2026-11-28 在真机上验证过：`hostname` 返回远程主机名 `kitt15-116`；`RC_CONFIRM=x ssh … 'echo ok'` 没有被包两层，正常输出 `ok`。

## 6. 可选：sync 模式（只有你和一个 Claude 在改这个项目时）

sshfs 模式下读写和搜索都要走网络。sync 模式在本地放一份完整副本，Claude 在本地读写和搜索，速度和本地仓库一样；每次编辑后自动用 rsync 推送到远程，编译仍在远程进行。**不要在多人或多 AI 同时改同一个项目时用**：远程上别人的改动会被覆盖。

```bash
# 1) hosts.d/nvidia-57-100.conf 里按项目开启
PROJECT_MODES=([atom_robot_test]=sync)

# 2) 第一次: 远程 -> 本地 ~/remote-src/nvidia-57-100/atom_robot_test
./remote-claude.sh pull nvidia-57-100:atom_robot_test

# 3) 日常: 启动前会先预览推送;如果会删除远程文件,会先问你
./remote-claude.sh open nvidia-57-100:atom_robot_test

# 手动操作
./remote-claude.sh sync nvidia-57-100:atom_robot_test --dry-run        # 只预览
./remote-claude.sh sync nvidia-57-100:atom_robot_test                  # 推送;会删除远程文件时拒绝并列出
./remote-claude.sh sync nvidia-57-100:atom_robot_test --allow-delete   # 你确认后才用
```

- **不推送的目录**：`build/ install/ log/ .git` 不推送，远程的这几个目录也不会被删除。
- **推送失败时**：Claude 会收到“远程是旧代码”的提示，不会在旧代码上编译。
- **会删除远程文件时**：远程有、本地没有的文件（例如远程录的包），自动推送会**拒绝并列出这些文件**。Claude 会把决定交给你，你选择保留，或者用 `--allow-delete` 删除。2026-11-28 真机验证过：放到远程的临时文件被列出且保留，那次修改没有推送。

## 6.5 查看历史对话

关掉终端后，对话还在本机（`~/.claude/projects/` 下，按默认设置 30 天后自动删除，要长期保留就导出）。

```bash
# 在本工具目录下执行(与上文各节一致)
../../tools/ai-history.sh claude               # 1. 列出最近对话: 时间、对话 ID、项目、首条提示词、恢复命令
../../tools/ai-history.sh claude -k 关键词     #    按关键词找(提示词、回复、命令输出都算);-n 30 列更多
```

```bash
# 2. 复制第 1 步给出的恢复命令执行,在工具里往上翻看完整历史,也可以接着对话
./remote-claude.sh open nvidia-57-100:atom_robot_test -- --resume <对话ID>
```

| 想做的事 | 命令 |
|---|---|
| 从列表里选 | `./remote-claude.sh open <目标> -- --resume` |
| 接着最近一次 | `./remote-claude.sh open <目标> -- --continue` |
| 打开指定对话 | `./remote-claude.sh open <目标> -- --resume <对话ID>` |

- **一定要通过 `open … --` 恢复**：直接在挂载目录里运行 `claude` 的恢复命令，会话没有命令门禁和开发说明。
- **会话列表按目录区分**：要用同一个 `主机:项目` 打开，才能看到这个项目的历史。
- **保存成文本**：在会话里输入 `/export ~/ai-logs/export/<日期>-<主题>.md`，导出到 `~/.claude` 以外的目录。

## 7. 常见问题

| 现象 | 处理 |
|---|---|
| `open` 提示没有免密 ssh 别名 | `./remote-claude.sh setup-ssh <主机>` |
| 挂载卡住、`ls` 不动 | 重新 `open`/`mount` 会自动恢复，或者 `umount <主机> --force` |
| 启动时提示 `CLAUDE.local.md 含旧版工具写入的标记段` | 项目仓库里提交了旧的工具说明段。注入的新说明会优先，不影响使用；建议在仓库里删掉 `<!-- >>> remote-claude-ssh >>>` 那一段 |
| 想看这次给 Claude 的开发说明 | `./remote-claude.sh gen-md nvidia-57-100` |
| 远程挂着的会话太多、有残留 | `./remote-claude.sh sessions nvidia-57-100 --prune` |
| 查看被拦下或经你确认放行的命令 | `~/.cache/remote-ai/audit/audit.log` |
