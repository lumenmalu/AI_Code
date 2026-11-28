## 协作（目标 `{{HOST_ID}}:{{PROJECT}}`）

- 项目与团队规则在项目根 `AGENTS.md`（Claude 经 `CLAUDE.md` 的 `@AGENTS.md` 导入，Codex、agy 原生读取），开工前确认已读。与本说明冲突时：真机安全取更严者，其余以 `AGENTS.md` 为准。

- 只改当前目录内的文件。用户和其他 AI 可能同时在改：每次修改前重新读取，内容与预期不符就停下报告，不要覆盖。
- 除非用户要求，不执行 `git checkout/reset/clean/stash` 或全仓库格式化。被命令门禁拦截（exit 126）时：有其他 AI 会话就放弃；否则把门禁列出的改动清单原样给用户看，用户明确同意后才按提示加 `RC_CONFIRM=<令牌>` 重跑，不要自行加令牌。
- 搜索跳过 `build/`、`install/`、`log/`。

## 真机安全（机器人主机: {{ROBOT}}；ssh 到任何机器人主机时同样适用）

- 只做编辑、编译、单元测试、离线回放和只读检查（`ros2 topic echo/list/hz`、`ros2 node list`、读日志）。
- 禁止让执行器动作或改变状态的命令：`ros2 launch/run`、`topic pub`、`service call`、`action send_goal`、`param set`、`bag play`、`component load`、切换控制器或生命周期、`cansend`、写串口或 GPIO、`kill/pkill/killall`、`docker run/exec/compose up`、`systemctl start/stop/restart`、刷固件、`reboot`、`sudo`。需要时写出完整命令交给用户执行；不要用脚本或 stdin 绕开。
