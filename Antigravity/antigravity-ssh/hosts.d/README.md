# hosts.d 配置目录说明

每个远程主机对应一个 `.conf` 文件，文件名(去掉后缀)即主机别名。

## 快速新增一台主机

方式一(推荐): 用脚本交互式添加

```bash
./remote-antigravity.sh add robot2
```

方式二: 复制现有配置后手动修改

```bash
cp nvidia-57-100.conf robot2.conf
# 编辑 robot2.conf,修改用户名、IP、目录、挂载点
```

## 配置字段

| 字段 | 必填 | 说明 |
|------|------|------|
| `REMOTE_USER`      | 是 | SSH 用户名 |
| `REMOTE_HOST`      | 是 | IP 地址或域名 |
| `REMOTE_DIR`       | 是 | 远程项目目录(绝对路径) |
| `LOCAL_MOUNT`      | 是 | 本地挂载点,每台主机应不同(与 claude-ssh / codex-ssh 共享) |
| `SSH_PORT`         | 否 | SSH 端口,默认 22 |
| `SSH_ALIAS`        | 否 | 复用已有的 SSH 别名(如 nvidia-57-100),留空则本工具生成 `agy_<别名>` |
| `SKIP_PERMISSIONS` | 否 | `no`(默认,询问权限) 或 `yes`(跳过权限,用 `--dangerously-skip-permissions`) |
| `AGY_EXTRA_ARGS`   | 否 | 传递给 `agy` 的额外参数(如 `"--effort high"` 或 `"--mode auto"`) |

## 复用已有免密配置(推荐)

如果某台机器已经在 `~/.ssh/config` 里配过免密，直接在 conf 里设：

```bash
SSH_ALIAS="nvidia-57-100"   # 指向 ~/.ssh/config 中已有的别名
```

Antigravity、Claude 与 Codex 填同一个别名即可共用，无需再运行 `setup-ssh`。

## 典型场景

多台机器人/服务器，每台对应一个项目：

```text
hosts.d/
├── nvidia-57-100.conf  # 192.168.57.100 (复用别名 nvidia-57-100, atom_robot_test)
├── 10.17.18.33.conf    # 无线 Nvidia, 复用 Host 10.17.18.33, 目录 atom_robot_test
├── gpu-box.conf        # 192.168.1.50  GPU 训练服务器
└── dev-server.conf     # dev.example.com 开发服务器
```

使用：

```bash
./remote-antigravity.sh open nvidia-57-100      # 一键编辑 192.168.57.100 上的 atom_robot_test
./remote-antigravity.sh open nvidia-57-100 -y   # 同上,跳过权限询问
./remote-antigravity.sh check nvidia-57-100     # 诊断连通性
./remote-antigravity.sh umount nvidia-57-100    # 用完卸载
./remote-antigravity.sh mount-all               # 一次挂载全部
./remote-antigravity.sh status                  # 查看全部状态
```
