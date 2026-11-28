# 会话导出目录说明（`session_exports/`）

本目录用于存放 `./bin/ai_session_export` 导出的单次 AI 会话 Markdown 记录，严格区分**不提交**与**可提交**两个区域：

| 目录 | Git 状态 | 触发方式 | 文件权限 | 适用场景 |
|---|---|---|---|---|
| `local_only/` | **不提交（已加入 `.gitignore`）** | **默认**（不加参数） | 目录 `0700` / 文件 `0600` | 日常随时导出、全量存档（`--full`）、含个人路径或临时排障日志的会话 |
| `shared/` | **可提交（Git 跟踪）** | 显式加 `--shared`（或 `--commit`） | 目录 `0755` / 文件 `0644` | 经筛选的高价值架构讨论、里程碑复盘、可复用参考对话（强制启用脱敏，拒绝 `--no-mask`） |

## 常用示例

```bash
# 默认导出到 session_exports/local_only/（不提交，自动脱敏）
./bin/ai_session_export 47a602b9
./bin/ai_session_export 47a602b9 --full --name ai_config_hub_design

# 显式导出到 session_exports/shared/（准备纳入 Git 提交，强制脱敏）
./bin/ai_session_export 47a602b9 --shared --name ai_config_hub_design
```

> **提交前自查**：即使 `--shared` 已自动脱敏密钥/Token/口令，提交前仍建议扫一眼是否包含不愿公开的内网 IP、主机名或私有代码片段。
