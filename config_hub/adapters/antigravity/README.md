# Antigravity CLI (`agy`) 适配说明

> 通用远程 SSHFS / 真机门禁 / worktree / 历史导出流程见[根 README](../../../README.md)；本页仅记录 **Antigravity (`agy`) 专属机制**。

## 1. 本地配置真源（`config_hub`）
- **全局规则**：`~/.gemini/GEMINI.md` → 软链自 `config_hub/global/core_principles.md`
- **Skills**：`~/.gemini/config/skills/<name>` → 软链自 `config_hub/domains/robotics_rt/skills/` 与 `config_hub/meta_skills/`（专用目录优先于 `~/.agents/skills`）
- **状态栏与窗口标题**：
  - `~/.gemini/antigravity-cli/statusline.sh` → 软链自 `config_hub/scripts/statusline.sh`（纯 ASCII 零重影动态底栏，SSHFS 零阻塞，配置 `stack_with_default: true`）
  - `~/.gemini/antigravity-cli/title.sh` → 软链自 `config_hub/scripts/title.sh`（动态终端窗口标题）
- **配置文件**：`~/.gemini/antigravity-cli/settings.json`（仅声明式合并 `settings.overlay.json`，**绝不锁 `model`**）
  - 完整 `apply`：`agentMode: "accept-edits"`、只读白名单（`${HOME}/remote`、`${AI_CODE_ROOT}`、`${HOME}/.gemini`）、`.env` 写入拒绝、底栏与标题栏。
  - 保守同步：仅管理规则与技能时运行 `./bin/ai_config apply antigravity --rules-only --dry-run`（不触碰 `settings.json` 与底栏/标题）。
- **应用 / 还原**：Antigravity 禁止代理直接编辑自身 `settings.json`，请在本机终端执行 `./bin/ai_config apply antigravity` 或 `./bin/ai_config rollback antigravity`。

## 2. 远程启动差异（`./bin/ai_remote agy` → `lib/adapters/antigravity.sh`）
- **开发说明送达**：agy 无 CLI 注入参数，启动时更新项目根 `GEMINI.md` 标记段（`<!-- >>> remote-antigravity-ssh >>>`），并写入 `.git/info/exclude`；若 `GEMINI.md` 已被 git 跟踪则拒绝覆盖并告警。
- **真机权限模式**：
  - `ROBOT=yes` + `ROBOT_APPROVAL=strict`（默认）：钉 `--mode accept-edits`，并通过会话 `--settings` 注入 `permissions.ask: ["command(*)"]`（保留已有 `allow`/`deny`，全局 settings 非合法 JSON 时 fail closed）。
  - `ROBOT=yes` + `ROBOT_APPROVAL=guarded-auto`：启用 `toolPermission: "always-proceed"` 放行常规开发命令，按 `agy 1.6.0` token 匹配语义注入本地真机 `deny`、高危 `ask`（`rm` / 破坏性 `git` / 包管理 / 容器 / 网络）及禁止直接调用 `*/ssh`（迫使所有 `ssh` 走 `PATH` 前置的 `remote-guard.sh` 完整规则），并从 `${G_SDIR}/robot.regex` 同步提取单 token 专属规则。需对每条远程命令逐次确认请用 `strict`。
- **透传与恢复**：`./bin/ai_remote agy open <目标> -- -r <会话ID>` 或 `-- --continue`；不允许透传 `--mode auto` / `--yolo` / `--settings`。
- **主机配置支持**：`AGY_EXTRA_ARGS`（如 `--model ...`），`ROBOT=yes` 下禁止跳过权限或弱于人工确认的参数。
