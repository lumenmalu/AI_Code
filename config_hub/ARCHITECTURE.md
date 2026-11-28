# AI_Code 多 AI 工程配置架构与自进化规范（ARCHITECTURE）

> **目标**：把 `AI_Code` 建成一套**跨工具（Claude Code / Codex CLI / Antigravity `agy`）、跨机器、可版本控制、实时可查、绝不削弱模型原生能力**的个人 AI 工程控制面。
> **核心原则**：一次编写、按需加载、声明式合并、零项目污染、先删后加。

---

## 1. 痛点与设计动机

反复切换或重装 Claude Code / Codex / Antigravity 时，传统手工维护 `~/.claude/`、`~/.codex/`、`~/.gemini/` 存在三大系统性失效：

1. **配置丢失与漂移**：`settings.json`、`config.toml` 同时混放“个人意图”和“CLI 运行时状态（信任目录、缓存、NUX 提示、插件哈希）”，无法直接入 Git；升级或换机即从零重配。
2. **过度配置反伤 AI 原生能力（Instruction Degradation / Capability Sabotage）**：
   - 限制内部思考语言（如强制思考过程用中文）直接拉低复杂 C++/数学推理质量；
   - 在全局配置里钉死旧模型或把旗舰模型 `effort` 锁在 `medium`，会在不知不觉中降智；
   - 全局指令动辄数千 token、混入具体机器硬件或单仓库细节、强加刚性回复模板，造成注意力稀释（Context Rot）；
   - 常开大量无关插件/MCP 注入工具 schema，降低工具调用准确率；升级残留死路径导致配置腐化。
3. **黑盒难审计**：多个 AI 的规则、权限、Skills、Hooks、MCP 散落各处，无法一屏查清“每个 AI 到底加载了什么、哪些已经失效、哪些在拖后腿”。

---

## 2. 本机 3 个 AI 现状深度审计记录（2026-11-28 基线）

> 以下问题均来自对 `~/.claude/`、`~/.codex/`、`~/.gemini/` 的真实只读排查，也是本架构重点治理的对象。

| 工具 | 发现的优质资产（须纳入 Git 保护） | 发现的错误 / 削弱能力 / 漂移项 |
|---|---|---|
| **Claude Code (`2.1.332`)** | `~/.claude/rules/{realtime-cpp.md,robot-config.md,docs.md}`：高质量、项目无关且带 `paths:` 条件加载，符合官方最佳实践 | ① `CLAUDE.md` 达 8,989 B（每轮常驻 ~4k tokens），且泄漏单台笔记本硬件（Intel Ultra 5 225H / 30 GB）与单项目脚本（`arm_simulation`）及刚性 6 段回复模板；② `settings.json` 将 `claude-opus-5-5` 锁定 `effortLevel: "medium"`；③ `defaultMode: "auto"` + `skipDangerousModePermissionPrompt: true`（脱离 `ai_remote claude` 存在真机风险）；④ `DISABLE_UPDATES=1`、`ENABLE_CLAUDEAI_MCP_SERVERS=false` 关闭原生能力 |
| **Codex CLI (`0.166.0`)** | 具备 `multi_agent` 与标准 `AGENTS.md` / `SKILL.md` 能力 | ① `~/.codex/AGENTS.md` 含 `包括思考过程` 全中文强约束，**直接削弱内部推理**；② `config.toml` 锁定旧模型 `gpt-5.6-terra` + `medium`（主/子 agent 均锁）；③ 9 个插件常开（含 `spreadsheets`/`presentations`/`pdf`）+ `node_repl` MCP 造成上下文噪声；④ 14 条 `superpowers/6.3.0` skill 路径已失效（物理目录不存在）；⑤ 18 条 `trusted` 项目含整目录 `~` 与过期临时目录 |
| **Antigravity (`1.5.18`)** | 原生支持 `AGENTS.md`、`SKILL.md`、`agentMode`、`permissions`、`statusLine`、`hooks` | ① 全局配置几乎空白（无 `accept-edits`、无只读白名单、无底栏、无通用 Skills）；② `trustedWorkspaces` 含整目录 `~` 与旧 worktree 残留 |

---

## 3. 绝不削弱 AI 能力的 5 条工程铁律（Zero-Sabotage Laws）

1. **绝不与原生能力对抗**
   - 只约束**面向用户的输出语言**，**永不限制内部思考语言**。
   - **Overlay 中绝不写死模型名或压低 `effort`**，始终遵循官方默认与会话内手动切换（如 `/model`）。
   - 不写刚性回复模板，不手写山寨流程去覆盖工具原生 `/plan`、`/boost`、subagent 与工具调度。
   - **每一行全局规则都要交“房租”**：前沿模型默认就会做的事（如“先读代码再改”）不写进全局。
2. **严格四层隔离，严禁跨层污染**

| 层级 | 名称 | 唯一真源（SSOT） | 预算与加载方式 | 严禁出现的内容 |
|---|---|---|---|---|
| **L0** | 运行时与机器态 | `~/.claude/`、`~/.codex/`、`~/.gemini/`（永不入 Git） | CLI 自身维护 | 个人工程规则、可复用 Skills |
| **L1** | 个人通用基线 | `config_hub/global/core_principles.md` | **≤ 45 行（< 2 KB）** 常驻 | 任何具体仓库名、机器人型号、某台电脑配置、长篇模板 |
| **L2** | 专业领域包 | `config_hub/domains/robotics_rt/` | 路径条件规则（编 `.cpp`/`.yaml`/`.md` 才加载）+ 开放标准 `SKILL.md`（未触发 ≈ 0 正文 token） | 单项目常数（如特定关节换算、故障码、特定机型路径） |
| **L3** | 单项目真源 | `<repo>/AGENTS.md`（Claude 用 `@AGENTS.md`）+ `<repo>/.agents/skills/` + `hosts.d/<host>.conf` | **≤ 150–200 行** | 与该项目无关的通用工具用法 |

3. **软规则归文档，硬门禁归代码（Advisory vs Deterministic）**
   - 零例外禁令（真机动作、`--execute`、`sudo`、毁灭性 `git`）**只由代码/门禁强制执行**（`lib/remote-guard.sh` + `lib/robot-deny.regex` + `hosts.d/*.conf` + 工具原生 `permissions.deny`），不造重复的第二套门禁，避免双真源漂移。
   - 工程品味、审查清单、架构偏好放进精简文档或按需 Skills。
4. **纯文件软链接 + 混合配置文件“声明式 Overlay 合并”**
   - **纯内容文件**（L1 规则、L2 规则与 Skills、`statusline.sh`）：由 `AI_Code/config_hub/` 软链接到各 AI 目录，改一处全员同步，Git 完整留痕。
   - **混合配置文件**（`settings.json`、`config.toml`）：`config_hub/adapters/<tool>/` 只声明你关心的极少数键（支持显式删除已知劣化键）。`bin/ai_config apply <tool>` 先做带时间戳备份，再做**键级精准合并**，绝不抹掉认证信息与 CLI 运行时状态。
5. **先删后加 + 周期体检**
   - 每次加规则/Skill 前先检查能否降级为 Skill/脚本，或淘汰旧条目。
   - 每次 CLI 大版本升级后或每月跑一次 `bin/ai_config doctor`，及时清死路径、清冗余插件、控全局体积。

---

## 4. `AI_Code` 目标目录结构与职责

```text
AI_Code/
├── README.md                                  # 总入口：远程开发 + 多 AI 配置中心一页速查
├── .gitignore                                 # 忽略 .claude/ .cursor/ __pycache__/ 导出临时物
│
├── bin/                                       # 统一顶层命令（加入 PATH 即可随处调用）
│   ├── ai_remote                              # 统一远程入口：ai_remote <claude|codex|agy> <命令...>
│   ├── ai_config                              # 多 AI 配置中心：overview / status / doctor / diff / apply / backups / rollback / export
│   ├── ai_history                             # 三端历史对话搜索与恢复命令生成
│   └── ai_session_export                      # 单会话 Markdown 导出（local_only/ 不提交 vs shared/ 可提交）
│
├── config_hub/                                # 多 AI 配置唯一真源（SSOT，零单项目硬编码、零硬编码用户名）
│   ├── ARCHITECTURE.md                        # 本文件：架构、审计、原则与自进化规范
│   ├── manifest.toml                          # 声明式总清单（Python 3.12 原生 tomllib 直接读取，真唯一真源）
│   ├── global/                                # L1 个人通用基线（≤ 45 行）
│   │   └── core_principles.md
│   ├── domains/                               # L2 专业领域包（可按需扩展新领域）
│   │   └── robotics_rt/
│   │       ├── rules/                         # 路径条件规则（跨 AI 共享）
│   │       │   ├── realtime_cpp.md
│   │       │   ├── robot_config.md
│   │       │   └── docs_governance.md
│   │       └── skills/                        # 开放标准 agentskills.io 通用机器人技能
│   │           ├── rt_control_review/SKILL.md
│   │           ├── trace_diagnostics/SKILL.md
│   │           ├── hardware_runbook/SKILL.md
│   │           └── oss_library_eval/SKILL.md
│   ├── meta_skills/                           # 跨领域自进化技能
│   │   ├── ai_config_audit/SKILL.md
│   │   └── prompt_absorber/SKILL.md
│   ├── adapters/                              # 各 AI 统一说明与声明式 Overlay（绝不锁模型、绝不存密钥）
│   │   ├── antigravity/{settings.overlay.json, README.md}
│   │   ├── claude/{settings.overlay.json, README.md}
│   │   └── codex/{config.overlay.toml, README.md}
│   ├── scripts/
│   │   ├── config_manager.py                  # bin/ai_config 核心引擎（纯 Python3 标准库）
│   │   └── statusline.sh                      # SSHFS 零阻塞底栏（适配 agy 与 Claude Code）
│   └── prompts/                               # 可复制的跨 AI 互审 / 吸收 / 便携提示词
│       ├── cross_ai_audit_prompt.md
│       ├── absorb_external_trick.md
│       └── portable_robotics_context.md
│
├── hosts.d/                                   # 远程主机与项目级命令门禁（DENY_REGEX_EXTRA）
├── lib/                                       # 共享 SSHFS / 门禁 / sync / worktree 核心实现
│   ├── adapters/{antigravity,claude,codex}.sh # 各 AI 薄远程启动适配器（彻底取代旧三层大写目录）
│   └── remote-common.sh / remote-guard.sh / guard-bash.sh / rules-match.sh / *.regex / instr-*.md
├── session_exports/                           # 单会话导出归档（local_only/ 忽略不提交，shared/ 跟踪可提交）
├── tools/                                     # 历史检索、单会话导出引擎、日志备份、sshfs 编译安装
└── tests/                                     # 离线全量测试（tests/run.sh 统一入口，含 test_config_hub.py 与 test_session_export.py）
```

---

## 5. 各 AI 的能力映射与适配器设计

| 配置对象 | Antigravity (`agy`) | Claude Code (`claude`) | Codex CLI (`codex`) |
|---|---|---|---|
| **L1 全局规则** | `~/.gemini/GEMINI.md`（symlink） | `~/.claude/CLAUDE.md`（symlink） | `~/.codex/AGENTS.md`（symlink） |
| **L2 路径条件规则** | 随需 via Skill / 手动引用 | `~/.claude/rules/*.md`（原生 `paths:` 按后缀自动加载，symlink） | 随需 via Skill / `AGENTS.md` 索引 |
| **L2 + Meta Skills** | `~/.gemini/config/skills/<name>`（symlink） | `~/.claude/skills/<name>`（symlink） | `~/.agents/skills/<name>`（symlink，Codex/agy 通用标准路径） |
| **混合配置文件** | `~/.gemini/antigravity-cli/settings.json`（overlay 合并，不锁 `model`） | `~/.claude/settings.json`（overlay 合并，解除 `effortLevel` 降档、关闭危险自动放行、不锁 `model`） | `~/.codex/config.toml`（overlay 合并，移除旧模型钉死与死路径 `superpowers/6.3.0`，精简常开插件） |
| **底栏状态条** | `~/.gemini/antigravity-cli/statusline.sh`（symlink） | `~/.claude/statusline.sh`（symlink） | 使用原生 TUI 状态栏 |
| **真机命令门禁** | `AI_Code/lib/remote-guard.sh`（PATH 包装，统一生效） | `remote-guard.sh` + `lib/guard-bash.sh`（PreToolUse hook） | `remote-guard.sh` + `--sandbox workspace-write` |

> **安全边界**：`bin/ai_config apply` **强制要求显式指定单个目标**（`agy` / `claude` / `codex`），且先支持 `--dry-run` 预览；不会在未经你明确指定的情况下触碰其他 AI 的配置。

---

## 6. 日常使用与自进化标准操作流程（SOP）

### 6.1 日常排查、维护与一键还原
```bash
cd /home/luchuang/lumenma_code/AI_Code

./bin/ai_config overview               # 全景总览：各 AI 个人规则、Skills、Hooks、MCP、插件与最近可还原快照
./bin/ai_config status                 # 一屏查看 3 个 AI 的同步态、模型/effort、规则体积、Skills/插件数
./bin/ai_config doctor                 # 自动体检：抓退化项、死路径、失效软链、项目泄漏、权限风险
./bin/ai_config inspect all            # 人类易读清单（自动脱敏，过滤运行时脏键）
./bin/ai_config diff agy               # 预览 agy 与真源的精确差异（只读）
./bin/ai_config apply agy --dry-run    # 演练应用（不落盘）
./bin/ai_config apply agy              # 确认无误后事务式应用（原子写入 + 自动记录完整回滚快照）
./bin/ai_config backups                # 列出所有可一键还原的历史快照（权限 0700）
./bin/ai_config rollback agy           # 一键还原最近一次 apply（删新建软链、恢复原文件/目录，且还原前自动再留安全快照）
./bin/ai_config export                 # 导出脱敏 Markdown 快照到 ~/.local/state/ai_config/exports/(仓库外)
```

### 6.2 吸收外部优秀项目提示词 / 技巧的 5 步流水线
1. **隔离拆解**：用 [`prompts/absorb_external_trick.md`](prompts/absorb_external_trick.md) 把外部提示词/文章/仓库拆成原子条目，禁止整段粘贴进全局文件。
2. **四道防削弱门禁**：
   - **不伤原生**：限制思考语言、钉死模型/降 effort、覆盖原生 `/plan`/subagent → **拒绝**；
   - **交得起房租**：前沿模型不写也默认会做 → **拒绝**；
   - **最小作用域**：能做按需 Skill / 路径规则 / 确定性脚本，就不进 L1 全局；
   - **零项目泄漏**：含具体项目/机器/机型事实 → 路由到 `<repo>/AGENTS.md`。
3. **跨 AI 盲审**：跑 `./bin/ai_config export`，把导出快照 + 拟改动配合 [`prompts/cross_ai_audit_prompt.md`](prompts/cross_ai_audit_prompt.md) 贴给**另一家 AI** 挑刺。
4. **先删后加 + 真源落盘**：改 `config_hub/` → 跑 `./bin/ai_config doctor`（要求 0 FAIL）→ 按需 `./bin/ai_config apply <tool>` → 提交到 `AI_Code` Git 仓库。
5. **换机 / 重装 10 秒复原**：`git clone <AI_Code>` → 按需 `./bin/ai_config apply agy`（或 `claude` / `codex`）→ 零配置丢失。

---

## 7. 待办规划：真机侧终极内核级安全边界（Jetson，当前仅记录未实施）

### 背景
`lib/remote-guard.sh` 与各 AI 权限门禁属于**防误操作层**：它们能拦截绝大多数误发命令，但无法阻止本地脚本直接调用 `/usr/bin/ssh` 或在远程写脚本执行硬件操作。真正不可绕过的安全边界应由真机 Linux 内核权限系统强制执行。

### 规划方案（下次去 Jetson `nvidia-57-100` 时约 10 分钟落地）
1. **建立无特权 AI 开发账号**：在 `nvidia-57-100` 上创建独立账号（例如 `ai_dev`）：
   - **不加入** `sudo`、`dialout`、`plugdev`、`video`、`gpio`、`i2c` 及 CAN/EtherCAT 相关硬件组；
   - **禁止**无密码 `sudo`，无法调用 `systemctl` / 写设备节点 / 启停执行器守护进程。
2. **目录级最小授权**：通过共享用户组 + `setgid` / ACL，仅授予 `ai_dev` 对代码工作区（如 `/home/nvidia/Documents/luchuang/`）的读写、编译、单测权限。
3. **切换 AI 远程入口**：
   - 为 `ai_dev@192.168.57.100` 配好免密 SSH 别名与 ControlMaster；
   - 在 `hosts.d/nvidia-57-100.conf` 中将 `REMOTE_USER` 改为 `ai_dev`；
   - 真机上机执行（`--execute`、`run.sh stand` 等）仍由你本人登录 `nvidia` 账号在独立终端手动完成。
4. **验收标准**：以 `ai_dev` 经 SSH 尝试 `sudo -n true`、写 `/dev/tty*` 或启停服务均被内核拒绝（Permission denied），同时 `cmake` / `colcon` / `ctest` / `git` 正常通过。
