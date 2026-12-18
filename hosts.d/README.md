# hosts.d — 主机与项目配置(三个工具共用)

每台远程主机一个 `<主机>.conf`,文件名即主机标识。`claude-ssh`、`codex-ssh`、`antigravity-ssh` 读取同一份,改一处全部生效。
可用环境变量 `REMOTE_AI_HOSTS_DIR` 指向其他目录(例如把含内网 IP 的配置放到仓库外)。

## 字段

| 字段 | 必填 | 默认 | 说明 |
|---|---|---|---|
| `REMOTE_USER` | 是 | | SSH 用户 |
| `REMOTE_HOST` | 是 | | IP / 域名 |
| `SSH_PORT` | 否 | 22 | 仅在无 SSH 别名时使用 |
| `SSH_ALIAS` | 否 | | 复用 `~/.ssh/config` 中的 Host(需免密);留空时依次尝试 `<主机>`、`remote-ai_<主机>`、旧版 `claude_/codex_/agy_<主机>`;都没有时 `open` 拒绝,先运行 `setup-ssh` |
| `PROJECTS` | 是* | | bash 数组,每项 `"名称=远程绝对路径"`;挂载到 `~/remote/<主机>/<名称>`。也可以只写在 [`<主机>.projects`](#项目登记文件-主机projects) 里 |
| `DEFAULT_PROJECT` | 否 | 第一项 | 目标省略项目时使用 |
| `ROBOT` | 否 | **yes** | `yes` = 连接真实执行器:禁止 `-y` 及其他跳过权限配置;任何会话 ssh 到这台主机时都应用真机规则 |
| `ROBOT_APPROVAL` | 否 | strict | `ROBOT=yes` 下的审批档:`strict` = 逐次人工确认;`guarded-auto` = 保留全部真机硬门禁(`remote-guard.sh` + Claude `PreToolUse`),常规开发命令自动放行;**边界**: Claude 经 `guard-bash.sh --ask-high-risk` 对 `git commit/push/reset`/`rm -r`/包管理强制询问;Codex 用 `--approve-for-me`(workspace-write 沙箱);agy 用按 token 匹配的本地 `deny`/`ask` 并禁直接调用 `*/ssh`(但 `agy` 无法检视 `ssh` 字符串内部的非 `robot-deny`/`repo-write` 命令,需对每条远程命令逐次确认请用 `strict`) |
| `SKIP_PERMISSIONS` | 否 | no | 仅 `ROBOT="no"` 时允许 `yes` |
| `DENY_REGEX_EXTRA` | 否 | () | 追加的拦截正则(ERE);对所有会话中 ssh 到任一真机主机的命令生效 |
| `SSHFS_EXTRA_OPTS` | 否 | () | 追加的 sshfs `-o` 选项 |
| `MODE` / `PROJECT_MODES` | 否 | sshfs / () | 主机默认模式与按项目覆盖,如 `PROJECT_MODES=([atom_robot_test]=sync)`;见[根 README](../README.md#sync-模式可选单人单-ai-时更快) |
| `SYNC_EXCLUDES` | 否 | () | sync 推送时追加的 rsync 排除规则 |
| `REWRITE_BASH` | 否 | no | `yes` = Claude 常开 `--rewrite`(Codex/agy 忽略) |
| `REWRITE_LOCAL_REGEX` | 否 | sync 下为 `^git` | 匹配的命令不改写,在本地执行 |
| `SANDBOX_MODE` / `CODEX_NETWORK` | 否 | workspace-write / yes | Codex 专用;`ROBOT=yes` 时禁止 `danger-full-access` |
| `AGY_EXTRA_ARGS` | 否 | | Antigravity 额外参数;`ROBOT=yes` 时禁止跳过权限的参数,`--mode` 只能是 `accept-edits`/`plan` |

\* 旧格式 `REMOTE_DIR` + `LOCAL_MOUNT` 仍兼容,视为单个项目 `default`(不能与 `<主机>.projects` 同时使用)。

配置在启动前校验,有错就拒绝执行(fail closed)。`ROBOT` 缺省为 `yes`,需要显式声明 `ROBOT="no"` 才放开。

## 多目录示例

```bash
PROJECTS=(
  "atom_robot_test=/home/nvidia/Documents/luchuang/atom_robot_test"
  "ros_ws=/home/nvidia/ros2_ws/src"
)
DEFAULT_PROJECT="atom_robot_test"
```

```bash
./bin/ai_remote claude open nvidia-57-100                        # 默认项目
./bin/ai_remote claude open nvidia-57-100:ros_ws                 # 另一个终端,同时开发另一个目录
./bin/ai_remote claude add-project nvidia-57-100 tools /home/nvidia/tools
./bin/ai_remote claude worktree nvidia-57-100 human_interaction  # 同一仓库并行: 远程建 worktree 并登记为项目
```

## 项目登记文件 `<主机>.projects`

`add-project` 和 `worktree` 只往 `<主机>.projects` 追加项目，不改动 `.conf`；`worktree-remove` 只删除对应的那一行。

- **格式**：每行一个 `名称=远程绝对路径`，路径原样书写，不加引号、不转义，可以含空格；`#` 开头的行和空行忽略。
- **安全**：这个文件只逐行读取，从不 source，`$(…)` 等内容按字面处理。它和 conf 里的 `PROJECTS` 合并后走同一套校验，出错时报告具体的文件名和行号。
- **兼容旧版本**：旧版本把登记写成 conf 里的 `PROJECTS+=(…)` 行，这些行照常生效，`worktree-remove` 也能清理。
