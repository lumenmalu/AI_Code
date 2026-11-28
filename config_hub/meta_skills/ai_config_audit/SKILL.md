---
name: ai-config-audit
description: Audit, compare, and prune configurations across Claude Code, Codex CLI, and Antigravity CLI to prevent context bloat, dead paths, and capability degradation. Use when reviewing AI setups, after CLI upgrades, or when configs drift.
---

# Multi-AI Configuration Audit & Hygiene Workflow

Use `AI_Code/bin/ai_config` to inspect all AI tools safely without silently mutating unmanaged configs.

## Audit Sequence
1. Run read-only diagnostics:
   - `./bin/ai_config status`
   - `./bin/ai_config doctor`
   - `./bin/ai_config diff all`
2. Check for the **5 Capability-Sabotage Anti-Patterns**:
   - **CoT language restriction**: Any rule forcing internal thinking/reasoning into a single language.
   - **Hardcoded model / effort cap**: Pinning outdated models or capping flagship reasoning effort (e.g., `effortLevel: "medium"`).
   - **Global context bloat**: Global rules exceeding ~60 lines / ~2.8 KB, or containing rigid universal reply templates.
   - **Scope leakage**: Specific repo names, hardware specs, fault codes, or machine RAM limits inside global configs.
   - **Dead / noisy extensions**: Missing skill/plugin paths, >5 globally enabled plugins/MCPs, or duplicated safety hooks.
3. Output a **Prune-First Action Plan**:
   - Group into: **Delete/Fix Now**, **Demote from Global to Skill/Repo**, and **Keep As-Is**.
   - Never modify `~/.claude/`, `~/.codex/`, or `~/.gemini/` unless the user explicitly authorizes `ai_config apply <target>`.
4. After approved edits in `config_hub/`, re-run `./bin/ai_config doctor` (expect 0 FAIL) and `./bin/ai_config export` for record keeping.
