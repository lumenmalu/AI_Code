# antigravity-ssh：用 Antigravity CLI（agy）开发远程电脑上的代码

`./remote-antigravity.sh` 先把远程项目挂载到本地 `~/remote/<主机>/<项目>`，再在这个目录里启动 `agy`。agy 直接读写挂载点里的文件；编译、测试、git 通过 `ssh` 在远程执行。远程电脑不用装任何 AI 工具。原理和安全机制见[仓库 README](../../README.md)，配置字段见 [hosts.d](../../hosts.d/README.md)。

## 1. 第一次使用

```bash
sudo apt install sshfs jq
cd ~/lumenma_code/AI_Code/Antigravity/antigravity-ssh

./remote-antigravity.sh list
./remote-antigravity.sh check nvidia-57-100     # SSH 免密、ControlMaster、项目目录、挂载、sshfs 版本
./remote-antigravity.sh setup-ssh nvidia-57-100 # check 提示没有免密别名时
./remote-antigravity.sh cm-setup nvidia-57-100  # check 提示未启用 ControlMaster 时
```

主机配置 `hosts.d/` 由三个工具共用。

## 2. 日常开发

```bash
./remote-antigravity.sh open nvidia-57-100                   # 默认项目
./remote-antigravity.sh open nvidia-57-100:atom_robot_test   # 指定项目
./remote-antigravity.sh a nvidia-57-100                      # a / agy / antigravity 是 open 的简写
./remote-antigravity.sh umount nvidia-57-100                 # 结束后卸载
```

## 3. 开发说明（和 Claude、Codex 的区别）

agy 没有在启动参数里注入说明的机制，所以开发说明写在项目根目录的 `GEMINI.md` 里，具体做法：

- 只更新 `<!-- >>> remote-antigravity-ssh >>>` 和对应结束标记之间的内容，文件里其他内容原样保留；
- 把 `/GEMINI.md` 加入远程仓库的 `.git/info/exclude`，不会被提交；
- **`GEMINI.md` 已被项目 git 跟踪时，不写入**，只给出警告。这时 agy 读不到最新的说明，会照旧内容行事。

项目和团队规则不写在 `GEMINI.md` 里，而是放在项目根 `AGENTS.md`（三个 AI 共用）。agy 会原生读取 `AGENTS.md`：2026-11-28 实测，agy 1.5.18 能读到。`nvidia-57-100:atom_robot_test` 已经按这种方式整理：`GEMINI.md` 移出了版本控制，由本工具生成。

```bash
./remote-antigravity.sh gen-md nvidia-57-100:atom_robot_test   # 只更新 GEMINI.md,不启动
```

## 3.5 长任务

- **长任务**：预计超过 2 分钟的编译、测试，agy 会按注入的写法放到远程后台（日志 `/tmp/ai-jobs/<名>.log`，退出码在 `.rc`）并轮询，以退出码为准。想自己查看：`ssh nvidia-57-100 'tail -f /tmp/ai-jobs/*.log'`。

## 4. 会被拦下的命令

门禁在 `ssh`、`git` 这一层，对 agy 同样有效：

- **真机动作命令**：ssh 到任何真机主机时，`ros2 launch/run`、`topic pub`、`service call`、`bag play`、`cansend`、写串口或 GPIO、`kill`、`systemctl`、`reboot`、`sudo` 等一律拒绝（exit 126）。
- **整仓库写操作**：`git checkout/reset/stash/clean`、全仓库格式化。
  - 远程还有其他 AI 会话时，直接拒绝。
  - 否则列出改动清单，由你确认后才放行。
- **ROBOT=yes 的主机**：
  - 拒绝 `open -y`；
  - conf 的 `AGY_EXTRA_ARGS` 里不能写 `--dangerously-skip-permissions` 或 `--mode auto`，否则启动前报配置错误。

## 5. 额外参数与不支持的功能

```bash
# hosts.d/<主机>.conf
AGY_EXTRA_ARGS="--model <模型名>"   # 原样附加到 agy 启动参数
```

不支持 sync 模式和 `--rewrite`，这两项都依赖 Claude 的 hook。

## 5.5 查看历史对话

关掉终端后，对话还在本机（提示词在 `~/.gemini/antigravity-cli/history.jsonl`，完整对话在 `conversations/*.db`；保留期限未查到官方说明）。

```bash
# 在本工具目录下执行(与上文各节一致)
../../tools/ai-history.sh agy               # 1. 列出最近对话: 时间、对话 ID、项目、首条提示词、恢复命令
../../tools/ai-history.sh agy -k 关键词     #    按关键词找(agy 只在提示词里找);-n 30 列更多
```

```bash
# 2. 复制第 1 步给出的恢复命令执行,在工具里往上翻看完整历史,也可以接着对话
./remote-antigravity.sh open nvidia-57-100:atom_robot_test -- -r <对话ID>
```

| 想做的事 | 命令 |
|---|---|
| 接着最近一次 | `./remote-antigravity.sh open <目标> -- --continue` |
| 打开指定对话 | `./remote-antigravity.sh open <目标> -- -r <对话ID>`（ID 从 `tools/ai-history.sh agy` 获得） |

- **一定要通过 `open … --` 恢复**：直接在挂载目录里运行 `agy` 的恢复命令，会话没有命令门禁和开发说明。
- **会话列表按目录区分**：要用同一个 `主机:项目` 打开，才能看到这个项目的历史。
- **保存成文本**：agy 没有导出命令；对话存在 `~/.gemini/antigravity-cli/conversations/<对话ID>.db`，需要留档就复制这个文件。

## 6. 常见问题

| 现象 | 处理 |
|---|---|
| 启动时警告 `GEMINI.md 已被项目 git 跟踪` | 见第 3 节 |
| `open` 提示没有免密 ssh 别名 | `./remote-antigravity.sh setup-ssh <主机>` |
| 挂载卡住 | 重新 `open` 会自动恢复，或者 `umount <主机> --force` |
| 查看远程上的 AI 会话 | `./remote-antigravity.sh sessions nvidia-57-100` |
