# hosts.d 配置目录说明

每个远程主机对应一个 `.conf` 文件,文件名(去掉后缀)即主机别名。

## 快速新增一台主机

方式一(推荐): 用脚本交互式添加

```bash
./remote-codex.sh add robot2
```

方式二: 复制现有配置后手动修改

```bash
cp nvidia-18-11.conf robot2.conf
# 编辑 robot2.conf,修改用户名、IP、目录、挂载点
```

## 配置字段

| 字段 | 必填 | 说明 |
|------|------|------|
| `REMOTE_USER`  | 是 | SSH 用户名 |
| `REMOTE_HOST`  | 是 | IP 地址或域名 |
| `REMOTE_DIR`   | 是 | 远程项目目录(绝对路径) |
| `LOCAL_MOUNT`  | 是 | 本地挂载点,每台主机应不同 |
| `SSH_PORT`     | 否 | SSH 端口,默认 22 |
| `SSH_ALIAS`    | 否 | 复用已有的 SSH 别名(如 nvidia-18-11),留空则使用文件名别名 |
| `SANDBOX_MODE` | 否 | `workspace-write`(默认) 或 `danger-full-access` |

## 典型场景

多台机器人/服务器,每台对应一个项目:

```text
hosts.d/
├── nvidia-18-11.conf   # 10.17.18.11 Nvidia(复用别名 nvidia-18-11)
├── nvidia-57-100.conf  # 192.168.57.100 Nvidia(复用别名 nvidia-57-100)
├── gpu-box.conf    # 192.168.1.50  GPU 训练服务器
└── dev-server.conf # dev.example.com 开发服务器
```

使用:

```bash
./remote-codex.sh mount nvidia-18-11     # 挂载 10.17.18.11
./remote-codex.sh mount nvidia-57-100    # 挂载 192.168.57.100
./remote-codex.sh codex nvidia-18-11     # 编辑 Nvidia 上的代码
./remote-codex.sh mount-all         # 一次挂载全部
./remote-codex.sh status            # 查看全部状态
```
