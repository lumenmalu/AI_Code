# Claude Code (`claude`) 适配说明

> 通用远程 SSHFS / 真机门禁 / worktree / 历史导出流程见[根 README](../../../README.md)；本页仅记录 **Claude Code 专属机制**。

## 1. 本地配置真源（`config_hub`）
- **全局规则**：`~/.claude/CLAUDE.md` → 软链自 `config_hub/global/core_principles.md`
- **路径条件规则**：`~/.claude/rules/{realtime_cpp,robot_config,docs_governance}.md` → 软链自 `config_hub/domains/robotics_rt/rules/`（原生 `paths:` 按文件后缀条件加载）
- **Skills**：`~/.claude/skills/<name>` → 软链自 `config_hub/domains/robotics_rt/skills/` 与 `config_hub/meta_skills/`
- **状态栏**：`~/.claude/statusline.sh` → 软链自 `config_hub/scripts/statusline.sh`
- **配置文件**：`~/.claude/settings.json`（仅声明式合并 `settings.overlay.json`，**绝不锁 `model`**）
  - 完整 `apply`：移除 `effortLevel` 降档、`skipDangerousModePermissionPrompt` 及阻断更新/官方能力的 `env` 标志；全局 `permissions.defaultMode` 设为 `acceptEdits`，追加 `.env` 写入拒绝项与底栏。
  - 保守同步：仅管理规则与技能时运行 `./bin/ai_config apply claude --rules-only --dry-run`（保留本机运行设置与状态栏）。

## 2. 远程启动差异（`./bin/ai_remote claude` → `lib/adapters/claude.sh`）
- **开发说明送达**：经 `--append-system-prompt-file` 注入，不写任何项目文件；项目规则通过项目根 `CLAUDE.md` 的 `@AGENTS.md` 导入。
- **专属能力**：
  - **PreToolUse Bash 门禁**（`lib/guard-bash.sh`）：除 PATH `remote-guard.sh` 外，本地 Bash 工具同样做真机正则拦截。
  - **`sync` 模式**：支持 `PostToolUse(Edit|Write)` 自动 `rsync` 推送（`PROJECT_MODES=([proj]=sync)`）。
  - **`--rewrite`**：未包 `ssh` 的命令自动改写为远程执行（`REWRITE_BASH="yes"`）。
- **真机权限模式**：`ROBOT=yes` 默认钉 `--permission-mode manual`；显式配置 `ROBOT_APPROVAL="guarded-auto"` 时切为 `--permission-mode auto`，同时启用 `guard-bash.sh --ask-high-risk`（对 `git commit/push/reset`/`rm -r`/包管理返回 `permissionDecision: "ask"`）并完整保留 `PreToolUse` + `remote-guard.sh` 双重硬门禁。
- **透传与恢复**：`./bin/ai_remote claude open <目标> -- --resume <ID>` 或 `-- --continue`。
