# Claude Code (`claude`) 适配与远程开发参考

> 通用远程 SSHFS / 真机门禁 / worktree / 历史导出流程见[根 README](../../../README.md)；本页仅记录 **Claude Code 专属机制**。

## 1. 本地配置真源（`config_hub`）
- **全局规则**：`~/.claude/CLAUDE.md` → 软链自 `config_hub/global/core_principles.md`
- **路径条件规则**：`~/.claude/rules/{realtime_cpp,robot_config,docs_governance}.md` → 软链自 `config_hub/domains/robotics_rt/rules/`（原生 `paths:` 按文件后缀条件加载）
- **Skills**：`~/.claude/skills/<name>` → 软链自 `config_hub/domains/robotics_rt/skills/` 与 `config_hub/meta_skills/`
- **配置文件**：`~/.claude/settings.json`（仅合并 `settings.overlay.json` 声明的键，**绝不锁 `model`**）
  - 移除 `effortLevel: "medium"` 降档与 `skipDangerousModePermissionPrompt`；
  - 全局 `permissions.defaultMode` 设为 `acceptEdits`；移除阻断更新/官方能力的 `env` 标志。

## 2. 远程启动差异（`./bin/ai_remote claude` → `lib/adapters/claude.sh`）
- **开发说明送达**：经 `--append-system-prompt-file` 注入，不写任何项目文件；项目规则通过项目根 `CLAUDE.md` 的 `@AGENTS.md` 导入。
- **真机权限钉死（`ROBOT=yes`）**：自动附加 `--permission-mode manual` 覆盖全局模式，并经 `--settings` 加载 PreToolUse 门禁（`lib/guard-bash.sh`）。
- **独有能力**：
  - `--rewrite`（或在 conf 中 `REWRITE_BASH="yes"`）：未包 `ssh` 的命令自动改写到远程执行；
  - `sync` 模式（单人单 AI 时）：本地副本编辑后经 PostToolUse hook 自动 `rsync` 推送到远程。
- **常用命令**：
  ```bash
  ./bin/ai_remote claude open nvidia-57-100:atom_robot_test
  ./bin/ai_remote claude open nvidia-57-100:atom_robot_test --rewrite
  ./bin/ai_remote claude open nvidia-57-100:atom_robot_test -- --resume <对话ID>
  ```
