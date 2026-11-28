# OpenAI Codex CLI (`codex`) 适配与远程开发参考

> 通用远程 SSHFS / 真机门禁 / worktree / 历史导出流程见[根 README](../../../README.md)；本页仅记录 **Codex 专属机制**。

## 1. 本地配置真源（`config_hub`）
- **全局规则**：`~/.codex/AGENTS.md` → 软链自 `config_hub/global/core_principles.md`（修复旧版限制内部思考语言为中文的错误）
- **Skills**：`~/.agents/skills/<name>` → 软链自 `config_hub/domains/robotics_rt/skills/` 与 `config_hub/meta_skills/`
- **配置文件**：`~/.codex/config.toml`（手术式合并 `config.overlay.toml`，**绝不锁 `model`**）
  - 解除旧模型与 `medium` effort 锁定；自动清理失效的 `[[skills.config]]` 死路径；关闭日常不用的办公插件以降低上下文噪声。

## 2. 远程启动差异（`./bin/ai_remote codex` → `lib/adapters/codex.sh`）
- **开发说明送达**：经 `-c developer_instructions="…"` 注入，不写 `AGENTS.md`。
- **真机沙箱与审批（`ROBOT=yes`）**：自动附加 `--sandbox workspace-write`、`-a on-request` 与 `-c sandbox_workspace_write.network_access=true`（放行 ssh），禁止 `danger-full-access`。
- **不支持**：`sync` 模式与 `--rewrite`（依赖 Claude hook）。
- **常见问题**：
  - `bwrap: setting up uid map: Permission denied`：Ubuntu 24.04 的 `kernel.apparmor_restrict_unprivileged_userns=1` 限制；需配置 AppArmor profile 或自行权衡。
  - 审计日志里无 Codex 记录：正常，`workspace-write` 沙箱禁止写 `~/.cache/remote-ai/audit`。
- **常用命令**：
  ```bash
  ./bin/ai_remote codex open nvidia-57-100:atom_robot_test
  ./bin/ai_remote codex open nvidia-57-100:atom_robot_test -- resume <对话ID>
  ```
