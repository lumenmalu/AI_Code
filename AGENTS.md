# AI_Code 开发入口

- 配置由 config_hub/manifest.toml 声明，逻辑在 config_hub/scripts/config_manager.py。全局规则和技能可能已软链到真实 HOME，改源文件会直接影响其他会话。先查 bin/ai_config status，测试写入用临时 --home。
- 远程入口 bin/ai_remote 共用 lib/remote-common.sh，工具差异看 lib/adapters/。不要用真实主机测试。门禁变更先确认设计，保留拒绝路径。
- 历史与导出看 tools/ 和 session_exports/README.md。不要批量加载会话、个人配置或主机记录，测试使用合成数据。
- 并行时各自负责独立路径，共用接口和集成测试指定一人。交接给出基线、改动路径、可复现命令和剩余风险，合并前复核当前差异。
- 配置快测用 python3 -I -m unittest discover -s tests -p test_config_hub.py。综合验证用 tests/run.sh 和 git diff --check。未获授权不提交、不推送。
