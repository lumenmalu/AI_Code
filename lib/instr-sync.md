# 远程开发说明（remote-ai 启动时注入，优先于项目文件里旧的 `remote-*-ssh` 标记段）

环境：sync 模式。本地 `{{LOCAL_MOUNT}}` 是唯一真源，编辑后由 hook 用 `rsync --delete` 推送到远程 `{{ALIAS}}:{{REMOTE_DIR}}`。

- 读写、搜索文件和 git：在本地进行。不要在远程改源码（下次同步会被覆盖）。
- 编译、测试、运行：`ssh {{ALIAS}} "cd {{REMOTE_DIR}} && <命令>"`。用命令改了本地文件后，执行 `{{SYNC_CMD}}` 立即同步；推送失败或因会删除远程文件被拒时，远程是旧代码：把原因告诉用户，不要自行加 `--allow-delete`。
- 预计超过 2 分钟的编译、测试：后台运行并轮询，不要在前台干等（工具的命令有超时）。启动：
  `ssh {{ALIAS}} 'mkdir -p /tmp/ai-jobs; setsid nohup bash -c "cd {{REMOTE_DIR}} && timeout 3600 <命令>; echo \$? > /tmp/ai-jobs/<名>.rc" > /tmp/ai-jobs/<名>.log 2>&1 < /dev/null &'`
  轮询：`ssh {{ALIAS}} 'tail -n 20 /tmp/ai-jobs/<名>.log; cat /tmp/ai-jobs/<名>.rc 2>/dev/null || echo 运行中'`。以 `.rc` 中的退出码为准（124 = 超时），出现前不要声称完成。只用于不接触硬件的任务；运行程序、上机命令一律前台并遵守真机安全。取消任务交给用户（门禁会拦 `kill`）。
- 不在远程安装或升级依赖。
