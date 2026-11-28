# Antigravity CLI (`agy`) 适配与远程开发参考

> 通用远程 SSHFS / 真机门禁 / worktree / 历史导出流程见[根 README](../../../README.md)；本页仅记录 **Antigravity 专属机制**。

## 1. 本地配置真源（`config_hub`）
- **全局规则**：`~/.gemini/GEMINI.md` → 软链自 `config_hub/global/core_principles.md`
- **Skills**：`~/.gemini/config/skills/<name>` → 软链自 `config_hub/domains/robotics_rt/skills/` 与 `config_hub/meta_skills/`
- **配置文件**：`~/.gemini/antigravity-cli/settings.json`（仅合并 `settings.overlay.json` 声明的键，**绝不锁 `model`**）
  - `agentMode: "accept-edits"`（工作区改文件免反复确认，命令仍走审批）
  - 只读白名单放行 `${HOME}/remote`、`${AI_CODE_ROOT}`、`${HOME}/.gemini`
  - 底栏 `statusline.sh` 直读 `.git/HEAD`，SSHFS 零阻塞（< 20 ms）
- **应用 / 还原**：Antigravity 禁止代理直接编辑自身 `settings.json`，请在本机终端执行 `./bin/ai_config apply antigravity` 或 `./bin/ai_config rollback antigravity`。

## 2. 远程启动差异（`./bin/ai_remote agy` → `lib/adapters/antigravity.sh`）
- **开发说明送达**：agy 无 CLI 注入参数，启动时更新项目根 `GEMINI.md` 标记段（`<!-- >>> remote-antigravity-ssh >>>`），并写入 `.git/info/exclude`；若 `GEMINI.md` 已被 git 跟踪则拒绝覆盖并告警。
- **真机权限钉死（`ROBOT=yes`）**：自动附加 `--mode accept-edits` 与会话专用 `--settings`（合并全局 permissions 并强制 `ask: ["command(*)"]`）；`AGY_EXTRA_ARGS` 只允许 `accept-edits` 或 `plan`。
- **不支持**：`sync` 模式与 `--rewrite`（仅 Claude hook 支持）。
- **常用命令**：
  ```bash
  ./bin/ai_remote agy open nvidia-57-100:atom_robot_test
  ./bin/ai_remote agy open nvidia-57-100:atom_robot_test -- -r <对话ID>
  ./bin/ai_remote agy gen-md nvidia-57-100:atom_robot_test
  ```
