# OpenAI Codex CLI (`codex`) 适配说明

> 通用远程 SSHFS / 真机门禁 / worktree / 历史导出流程见[根 README](../../../README.md)；本页仅记录 **Codex 专属机制**。

## 1. 本地配置真源（`config_hub`）
- **全局规则**：`~/.codex/AGENTS.md` → 软链自 `config_hub/global/core_principles.md`
- **Skills**：`~/.agents/skills/<name>` → 软链自 `config_hub/domains/robotics_rt/skills/` 与 `config_hub/meta_skills/`（开放标准共享路径）
- **配置文件**：`~/.codex/config.toml`（手术式 TOML 合并 `config.overlay.toml`，保留注释与未涉及节，**绝不锁 `model`**）
  - 完整 `apply`：解除旧模型与 `medium` effort 锁定；自动清理失效的 `[[skills.config]]` 死路径；开启 `features.multi_agent`；关闭日常不用的办公插件降低上下文噪声。
  - 保守同步：仅管理规则与技能时运行 `./bin/ai_config apply codex --rules-only --dry-run`（不修改 `config.toml`）。

## 2. 远程启动差异（`./bin/ai_remote codex` → `lib/adapters/codex.sh`）
- **开发说明送达**：经 `-c developer_instructions="…"` 注入，不写 `AGENTS.md`。
- **沙箱与网络**：`--sandbox workspace-write`（默认开启 `sandbox_workspace_write.network_access=true` 允许 ssh）；`ROBOT=yes` 禁止 `danger-full-access`。
- **真机审批策略**：`ROBOT=yes` 默认钉 `--sandbox "$SANDBOX_MODE" -a on-request`；显式配置 `ROBOT_APPROVAL="guarded-auto"` 且 `SANDBOX_MODE=workspace-write` 时改传 `--approve-for-me`（自动启用 `workspace-write` 沙箱与自动审批审查，兼容 `codex-cli 0.177.4`，并保留 `remote-guard.sh` 硬门禁）。
- **不支持项**：无 PostToolUse hook 与 Bash 命令改写，因此不支持 `sync` 模式与 `--rewrite`（conf 中 `REWRITE_BASH=yes` 会自动忽略）。
- **透传与恢复**：`./bin/ai_remote codex open <目标> -- resume <ID>` 或 `-- resume --last`。
