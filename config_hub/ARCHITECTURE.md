# AI_Code 多 AI 工程配置架构、并行开发与自进化规范（ARCHITECTURE）

> **目标**：把 `AI_Code` 建成一套面向 **Claude Code / Antigravity (`agy`) / OpenAI Codex CLI** 的跨机器、可版本控制、省 Token、不削弱原生推理能力、可实证演化的个人 AI 工程控制面。
> **核心原则**：不伤原生、渐进式披露、软硬分离、声明式合并、单写者 worktree 并行、实证先删后加。

配置清单真源见 [`manifest.toml`](manifest.toml)，常用操作命令见根 [`README.md`](../README.md)。磁盘配置仅代表静态基线，实际会话行为还受启动参数、项目覆盖、环境变量与客户端版本影响。

---

## 1. 防削弱与高效上下文五铁律

1. **绝不与模型原生能力对抗**
   - 只约束**面向用户的输出语言**，**永不限制内部思考语言**。
   - **Overlay 中绝不写死模型名或压低 `effort`**，主动清理历史残留的旧模型/低 effort 锁定，始终遵循官方默认与会话内按需切换。
   - 不写刚性回复模板，不手写山寨流程去覆盖原生 `/plan`、subagent、工具调度与权限审批。
   - **每一行常驻规则都要交“房租”**：前沿模型默认做得好的通用废话绝不进 L1。

2. **严格四层隔离 + 渐进式披露（省 Token 核心机制）**

| 层级 | 名称 | 唯一真源（SSOT） | 加载时机与成本 | 严禁出现的内容 |
|---|---|---|---|---|
| **L0** | 运行时与机器态 | `~/.claude/`、`~/.codex/`、`~/.gemini/`（永不入 Git） | CLI 运行时维护 | 个人工程规则、可复用 Skills |
| **L1** | 个人通用基线 | [`global/core_principles.md`](global/core_principles.md) | 每轮常驻（严格控在 ≤ 45 行 / < 2.5 KB） | 单项目仓库名、机型/单机参数、长模板 |
| **L2** | 专业领域包 | [`domains/robotics_rt/`](domains/robotics_rt/) + [`meta_skills/`](meta_skills/) | Claude `paths:` 按后缀加载；三端 `SKILL.md` 未触发仅占 1 行 `description`（≈ 0 正文 token） | 单项目常数（特定关节换算、故障码、临时 worktree 路径） |
| **L3** | 单项目真源 | `<repo>/AGENTS.md`（Claude 用 `@AGENTS.md`）+ `<repo>/.agents/skills/` + `hosts.d/<host>.conf` | 进入项目加载（控在 ≤ 150–200 行） | 跨项目通用基线与重复启动说明 |

3. **省 Token 与加速理解的日常操作原则**
   - **一任务一会话**：切换独立任务直接新开会话或 `/clear`，避免污染上下文导致的注意力稀释与重复计费。
   - **脚本化摘要替代整文件读入**：大日志、CSV、MCAP/rosbag、长构建输出不要整段读进对话；写短脚本过滤统计后只回传摘要与定向切片（通常节省 90%+ token）。
   - **主动定向压缩**：长会话在上下文 40%–60% 时主动 `/compact <保留重点>`，不等 95% 自动压缩。
   - **远程检索走远端与语义索引**：SSHFS 挂载仓禁止本地全仓扫描，用远程 `rg` / `git grep` 或只读 `clangd` MCP 精确定位符号。

4. **软规则归文档，硬门禁归代码（Advisory vs Deterministic）**
   - 零例外底线（真机动作、`--execute`、`sudo`、毁灭性 `git`、`.env` 写入）**只由代码/门禁单一真源强制拦截**：[`lib/robot-deny.regex`](../lib/robot-deny.regex) + `hosts.d/<host>.conf` `DENY_REGEX_EXTRA` 同时驱动 `remote-guard.sh`、`guard-bash.sh` 与 `antigravity.sh`，绝不手抄第二份导致漂移。
   - 工程品味、审查清单、算法评测流程放入精简文档或按需 `SKILL.md`。

5. **纯文件软链接 + 混合配置文件声明式 Overlay（支持 `--rules-only` 与完整治理分流）**
   - **纯内容文件**（L1、L2 规则与 Skills、`statusline.sh`、`title.sh`）：由 `AI_Code/config_hub/` 软链接到各 AI 目录，改一处全端同步。注意：已软链源文件改动立即生效，配置快照恢复的是旧文件/链接而非源码 Git 历史。
   - **混合配置文件**（`settings.json`、`config.toml`）：
     - `bin/ai_config apply <tool> --rules-only`：仅同步规则与 Skills，**零触碰**本机运行设置、状态栏与标题栏。
     - `bin/ai_config apply <tool>`：完整事务式应用（原子写入 + 自动生成可一键回滚快照），同时落盘声明式 Overlay（防削弱治理 + 状态栏/标题栏 + `.env` 保护 + 换机复原），绝不抹掉认证信息与未声明运行态。

---

## 2. 仓库目录结构与职责全景

```text
AI_Code/
├── README.md                                  # 总入口：配置中心 + 远程开发 + 历史/导出速查
├── AGENTS.md / CLAUDE.md                      # 本仓开发入口（CLAUDE.md 仅一行 @AGENTS.md）
├── .gitignore                                 # 忽略本地运行时、__pycache__、local_only 导出与 *.projects
│
├── bin/                                       # 统一顶层命令（加入 PATH 即可随处调用）
│   ├── ai_remote                              # 远程开发统一入口：ai_remote <claude|codex|agy> <子命令...>
│   ├── ai_config                              # 多 AI 配置控制面：overview/status/doctor/inspect/diff/apply/backups/rollback/export
│   ├── ai_history                             # 三端历史检索与恢复命令生成（融合 agy SQLite 索引）
│   └── ai_session_export                      # 单会话 Markdown 导出（local_only 不提交 vs shared 可提交）
│
├── config_hub/                                # 多 AI 配置唯一真源（SSOT，零单项目泄漏）
│   ├── ARCHITECTURE.md                        # 本文件：架构、防削弱原则、多 AI 并行与实证演化规范
│   ├── manifest.toml                          # 声明式总清单（Python 3.11+ tomllib 直接解析）
│   ├── global/core_principles.md              # L1 个人通用基线（≤ 45 行）
│   ├── domains/robotics_rt/                   # L2 实时机器人领域包
│   │   ├── rules/{realtime_cpp,robot_config,docs_governance}.md
│   │   └── skills/{rt_control_review,trace_diagnostics,algorithm-eval,hardware_runbook,oss_library_eval}/SKILL.md
│   ├── meta_skills/                           # 自进化元技能
│   │   ├── ai_config_audit/SKILL.md
│   │   └── prompt_absorber/SKILL.md
│   ├── adapters/                              # 三端专属说明与声明式 Overlay
│   │   ├── antigravity/{settings.overlay.json, README.md}
│   │   ├── claude/{settings.overlay.json, README.md}
│   │   └── codex/{config.overlay.toml, README.md}
│   ├── scripts/
│   │   ├── config_manager.py                  # bin/ai_config 核心引擎（纯 Python3 标准库）
│   │   ├── statusline.sh                      # 通用 SSHFS 零阻塞底栏（适配 agy 动态彩色与 Claude 纯文本）
│   │   └── title.sh                           # Antigravity 动态终端窗口标题（纯 ASCII）
│   └── prompts/                               # 0 常驻 token 的人工复制模板
│       ├── cross_ai_audit_prompt.md
│       ├── absorb_external_trick.md
│       └── portable_robotics_context.md
│
├── hosts.d/                                   # 远程主机配置与项目级门禁（DENY_REGEX_EXTRA / ROBOT_APPROVAL）
├── lib/                                       # 共享 SSHFS / 门禁 / sync / worktree 实现
│   ├── adapters/{antigravity,claude,codex}.sh # 三端远程启动薄适配器
│   └── remote-common.sh / remote-guard.sh / guard-bash.sh / rules-match.sh / *.regex / instr-*.md
├── session_exports/                           # 单会话导出归档（local_only/ 忽略，shared/ 跟踪）
├── tools/                                     # 历史、导出、备份、配对评测、sshfs 安装及只读/语义 MCP
│   ├── ai-history.sh / ai_session_export.py / backup-ai-logs.sh / install-sshfs.sh
│   ├── compare_ai_runs.py                     # 离线配对评测统计（通过率/退化/每通过项用量与耗时）
│   ├── kitt_clangd_mcp.py                     # 远程只读 C++ clangd 语义索引 MCP（自动推导路径/可配 env）
│   └── ros2_readonly_mcp.py                   # 严格只读白名单 ROS 2 诊断与相机抓帧 MCP
└── tests/                                     # 全离线测试（tests/run.sh + test_config_hub/session_export/compare_ai_runs/mcp_tools）
```

---

## 3. 三端能力映射矩阵

| 配置维度 | Antigravity (`agy`) | Claude Code (`claude`) | OpenAI Codex CLI (`codex`) |
|---|---|---|---|
| **L1 全局规则** | `~/.gemini/GEMINI.md`（symlink） | `~/.claude/CLAUDE.md`（symlink） | `~/.codex/AGENTS.md`（symlink） |
| **L2 路径条件规则** | 随需经 Skill / 项目 `AGENTS.md` | `~/.claude/rules/*.md`（原生 `paths:` 条件加载，symlink） | 随需经 Skill / 目录级 `AGENTS.md` |
| **L2 + Meta Skills** | `~/.gemini/config/skills/<name>`（symlink，优先于 `~/.agents/skills`） | `~/.claude/skills/<name>`（symlink） | `~/.agents/skills/<name>`（symlink，开放标准路径） |
| **混合配置文件** | `~/.gemini/antigravity-cli/settings.json`（overlay 合并：accept-edits、只读白名单、`.env` deny、底栏与标题，不锁 model） | `~/.claude/settings.json`（overlay 合并：acceptEdits、`.env` deny、底栏、移除 effort 降档与禁用更新 env，不锁 model） | `~/.codex/config.toml`（手术式 TOML 合并：解除旧模型/effort 锁、清死路径、开 `multi_agent`、关办公插件） |
| **底栏 / 标题** | `statusline.sh`（`stack_with_default`）+ `title.sh` | `statusline.sh`（纯文本） | 原生 TUI 状态栏 |
| **真机命令门禁** | `remote-guard.sh` + 动态生成 `--settings`（`strict` 或 `guarded-auto`，由 `$G_RULES` 单一真源驱动） | `remote-guard.sh` + `guard-bash.sh`（PreToolUse hook） | `remote-guard.sh` + `--sandbox workspace-write` |

> **安全边界**：`bin/ai_config apply` 强制显式指定单个目标（全量需 `--yes-all`），支持 `--dry-run` 与 `--rules-only`；每个目标单独生成快照，跨目标无整体事务；测试写入一律使用 `--home "$(mktemp -d)"`。

---

## 4. 多 AI 并行开发与单写者 Worktree 规范

- **一任务一工作树一写者**：同一工作目录同一时刻只允许一个主写者；多 AI 并行修改代码必须使用独立 Git worktree（远程用 `ai_remote <tool> worktree <host>:<proj> <task>`），只读调研与盲审可共享同一基线。`sync` 模式严格限单写者。
- **典型角色分工**（Claude / Antigravity / Codex 可互换）：
  - 主写者 A（独立 worktree）：实现核心模块与单测；
  - 主写者 B（另一 worktree 或独立路径）：编写兼容/回归用例或独立子模块；
  - 独立审查者（只读）：不看作者自述，直接读需求、差异与测试结果做盲审；
  - 集成人：独占维护共享清单（`manifest.toml`、接口头、锁文件、集成测试），核对基线漂移后逐项集成并全量重跑测试。
- **最小交接契约**（省 token，不贴长日志）：
  1. 基线 commit / 分支与工作树路径；
  2. 改动文件与接口/行为变化；
  3. 可复现验证命令与实测结果（注明验证级别）；
  4. 剩余风险与待用户确认项。
- **并发资源核算**：所有并发会话的编译/测试总并发受 `floor((可用内存 - 系统预留) / 单进程实测峰值)` 与 CPU 核数双重约束；未知峰值先串行实测，防范 CMake/Ninja/pytest 嵌套并发 OOM。绝不并行控制同一物理设备。

---

## 5. 实证评测与自进化闭环

参考现代智能体评测实践：**从反复出现的真实失误提炼最小复现，每次只改一项，用自动化测试与配对数据决定是否保留**。

1. **优先代码化**：能写成单元测试、linter 或确定性门禁的约束，绝不只写进 Markdown 提示词（纯文本规则非确定性，代码门禁零例外）。
2. **四道防削弱筛选**：外部技巧与新规则走 [`prompts/absorb_external_trick.md`](prompts/absorb_external_trick.md) 与 [`meta_skills/prompt_absorber/SKILL.md`](meta_skills/prompt_absorber/SKILL.md)。
3. **跨 AI 独立盲审**：用 `./bin/ai_config export` + [`prompts/cross_ai_audit_prompt.md`](prompts/cross_ai_audit_prompt.md) 请另一家 AI 独立挑刺。
4. **离线配对统计（`tools/compare_ai_runs.py`）**：
   - 基线与候选各保存一份仓库外 JSONL（每行对应一个任务的一轮完整尝试，含所有并行子会话、失败与重试）：
     ```json
     {"case":"配置回滚","trial":1,"passed":true,"input":900,"output":150,"cache_read":80,"cache_write":0,"seconds":12.5,"retries":1}
     ```
   - 运行 `python3 tools/compare_ai_runs.py 基线.jsonl 候选.jsonl`：严格按 `(case, trial)` 配对，先查**退化清单**，再看每通过一项总消耗（含失败成本）与共同通过项差值中位数。出现安全退化或正确性下降立即撤销候选；客户端/模型大版本升级后复跑基线。
5. **换机 / 重装复原与日常体检**：
   ```bash
   ./bin/ai_config doctor                     # 要求 0 FAIL
   ./bin/ai_config diff agy                   # 预览完整差异（或加 --rules-only 仅同步规则/技能）
   ./bin/ai_config apply agy --dry-run        # 演练
   ./bin/ai_config apply agy                  # 事务应用 + 自动留快照
   ./bin/ai_config rollback agy               # 一键还原（还原本身也可撤销）
   ```

---

## 6. 真机侧终极内核级安全隔离规划（目标机待实施）

`lib/remote-guard.sh`、`lib/guard-bash.sh` 与各 AI 权限规则属于**防误操作层**，无法阻止直接调用 `/usr/bin/ssh` 或在远程写脚本执行硬件动作。不可绕过的终极边界由真机 Linux 内核权限强制执行：

1. 在远程真机主机（`<robot-host>`）建立无特权 AI 开发账号（如 `ai_dev`）：不加入 `sudo`、`dialout`、`plugdev`、`video`、`gpio`、`i2c` 及 CAN/EtherCAT 硬件组，禁止无密码 `sudo`。
2. `hosts.d/<robot-host>.conf` 将 `REMOTE_USER` 切为 `ai_dev`；代码目录通过共享开发组 + setgid 实现只改源码与离线测试。
3. 真机上电/执行由操作员本人账号在独立终端执行，AI 账号物理上无权触碰执行器与系统服务。
