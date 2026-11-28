# 远程开发说明（remote-ai 启动时注入，优先于项目文件里旧的 `remote-*-ssh` 标记段）

环境：SSHFS 挂载。`{{LOCAL_MOUNT}}` 就是远程 `{{ALIAS}}:{{REMOTE_DIR}}`，远程是唯一真源；本地没有远程的编译和运行环境。

- 读写单个文件：用文件工具直接操作 `{{LOCAL_MOUNT}}` 下的路径。
- 编译、测试、运行、git、全仓库搜索：在远程执行 `ssh {{ALIAS}} "cd {{REMOTE_DIR}} && <命令>"`。搜索用 `rg -n` 或 `git grep -n`；经 sshfs 在本地扫全仓库慢 100 倍以上。
- 预计超过 2 分钟的编译、测试：后台运行并轮询，不要在前台干等（工具的命令有超时）。启动：
  `ssh {{ALIAS}} 'mkdir -p /tmp/ai-jobs; setsid nohup bash -c "cd {{REMOTE_DIR}} && timeout 3600 <命令>; echo \$? > /tmp/ai-jobs/<名>.rc" > /tmp/ai-jobs/<名>.log 2>&1 < /dev/null &'`
  轮询：`ssh {{ALIAS}} 'tail -n 20 /tmp/ai-jobs/<名>.log; cat /tmp/ai-jobs/<名>.rc 2>/dev/null || echo 运行中'`。以 `.rc` 中的退出码为准（124 = 超时），出现前不要声称完成。只用于不接触硬件的任务；运行程序、上机命令一律前台并遵守真机安全。取消任务交给用户（门禁会拦 `kill`）。
- 不在远程安装或升级依赖。
