# 跨 AI 盲审提示词模板（Cross-AI Config Audit Prompt）

> **用法**：
> 1. 在 `AI_Code/` 目录运行 `./bin/ai_config export`（生成脱敏快照 `~/.local/state/ai_config/exports/audit_snapshot_latest.md`）。
> 2. 将下方提示词 + 该快照（或你想评审的特定配置文件）贴给**另一家 AI**（如用 Claude 审 Codex/agy，或用 Codex/agy 审 Claude）。

---

```markdown
你是一名精通 Claude Code、OpenAI Codex CLI、Antigravity CLI (`agy`) 与 Agent Engineering 的资深架构师。
请对我下面提供的个人多 AI 配置快照做一次**严格、不客气的盲审**。

我的最高原则是：**绝不能因为我自己的过度配置或错误设置，削弱或破坏 AI 工具本身的原生推理、规划、工具调用和自纠错能力**；同时要保证跨项目干净隔离、可维护、重装不丢。

请按以下 5 个维度逐条审查并给出直接结论（少客套，直接指出问题与删改建议）：

1. **能力削弱与反模式排查（最高优先级）**：
   - 有没有限制内部思考语言、钉死旧模型/低 effort、强加刚性输出模板、或与工具原生 `/plan` / subagent / 权限系统打架的规则？
   - 有没有常开但低价值的插件 / MCP / Hook 在白白消耗上下文或降低工具选择精度？

2. **冗余与“交不起房租”的规则（重点做减法）**：
   - 哪些全局规则是现代前沿模型本来就会做的废话？列出可直接删除的具体条目。
   - 全局常驻文本（L1）是否足够短小精悍（目标 ≤ 45–60 行）？

3. **作用域泄漏检查**：
   - 是否有具体仓库名、单机硬件参数、单机型常数混进了全局配置或通用领域包？

4. **安全边界与防漂移检查**：
   - 软规则（Markdown）和硬门禁（脚本/permissions/sandbox）分工是否合理？是否存在重复造轮子或安全盲区？

5. **按收益排序的 Top 5 优化动作**：
   - 每条写明：改哪个文件、怎么改、为什么、如果不改会有什么实际坏处。

---
[在此粘贴 `~/.local/state/ai_config/exports/audit_snapshot_latest.md` 内容]
```
