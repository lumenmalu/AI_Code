# Antigravity (agy) 多主机远程开发管理工具

通过 SSHFS 将多台远程电脑的不同目录挂载到本地，在本地运行 **Antigravity CLI (`agy`)** 编辑远程代码。
**远程电脑不需要安装 Antigravity，只需要开启 SSH 服务。**

本方案仿照 `claude-ssh` / `codex-ssh` 实现，并针对 Antigravity (`agy`) 做了适配（使用 `GEMINI.md` 标记段，支持 `--dangerously-skip-permissions` 与额外参数，完全共享挂载点与 SSH 免密别名）。

## 方案原理

```text
本地电脑
┌──────────────────────────────────────────────────────────┐
│  remote-antigravity.sh (多主机管理器)                     │
│                                                           │
│  hosts.d/nvidia-57-100.conf ─> SSHFS ─> Nvidia (192.168.57.100) │
│  hosts.d/10.17.18.33.conf   ─> SSHFS ─> Nvidia (10.17.18.33)    │
│                                                           │
│  Antigravity (agy) ─> 本地挂载点 ─> 编辑远程文件           │
│                    └─> ssh 别名  ─> 执行远程命令           │
└──────────────────────────────────────────────────────────┘
```

- **文件编辑**：Antigravity 通过 SSHFS 直接读写远程文件（透明同步）
- **命令执行**：Antigravity 通过 SSH 在远程执行编译、测试等命令（通过 `GEMINI.md` 告知）
- **多主机**：每台远程电脑一个独立配置文件，互不干扰
- **远程零安装**：远程电脑只需 SSH 服务

## 目录结构

```text
antigravity-ssh/
├── remote-antigravity.sh   # 主脚本(多主机管理入口)
├── GEMINI-template.md      # GEMINI.md 模板(自动填充)
├── README.md               # 本文档
└── hosts.d/                # 主机配置目录
    ├── README.md           # 配置说明
    ├── nvidia-57-100.conf  # 192.168.57.100 (复用别名 nvidia-57-100)
    ├── 10.17.18.33.conf    # 无线 Nvidia, 复用 Host 10.17.18.33
    └── ...                 # 每台主机一个 .conf 文件
```

## 前置条件

本地电脑需要：

```bash
sudo apt update
sudo apt install sshfs
sudo modprobe fuse          # 若 /dev/fuse 不存在
```

验证：

```bash
sshfs --version
ls /dev/fuse
agy --help                  # Antigravity CLI 已安装
```

远程电脑只需要：开启 SSH 服务（`sudo apt install openssh-server && sudo systemctl enable --now ssh`）。

## 快速开始

### 日常使用（推荐一键）

```bash
cd /home/luchuang/lumenma_code/AI_Code/Antigravity/antigravity-ssh

./remote-antigravity.sh open nvidia-57-100           # 编辑 192.168.57.100 上的 atom_robot_test
./remote-antigravity.sh open nvidia-57-100 -y        # 同上,跳过权限询问(更流畅)
./remote-antigravity.sh check nvidia-57-100          # 诊断 SSH/目录/挂载
./remote-antigravity.sh umount nvidia-57-100         # 用完后卸载

./remote-antigravity.sh open 10.17.18.33             # 编辑 10.17.18.33 上的 atom_robot_test
./remote-antigravity.sh open 10.17.18.33 -y          # 同上,跳过权限询问
./remote-antigravity.sh check 10.17.18.33            # 诊断 SSH/目录/挂载
./remote-antigravity.sh umount 10.17.18.33           # 用完后卸载
```

### 分步使用

```bash
./remote-antigravity.sh mount nvidia-57-100          # 挂载远程目录
./remote-antigravity.sh gen-gemini-md nvidia-57-100  # 生成 GEMINI.md
./remote-antigravity.sh agy nvidia-57-100            # 启动(未挂载会自动挂载)
./remote-antigravity.sh ssh nvidia-57-100            # 进入远程项目目录 shell
./remote-antigravity.sh status                       # 查看所有主机状态
```

### 添加新主机

```bash
./remote-antigravity.sh add robot2
./remote-antigravity.sh setup-ssh robot2             # 若未复用已有 SSH 别名
```

## 命令速查

| 命令 | 缩写 | 说明 |
|------|------|------|
| `open <别名> [-y]` | `o` | **一键**：挂载 + 生成 `GEMINI.md` + 启动 `agy` |
| `check [别名]` | `ck` / `doctor` | 诊断 SSH / 远程目录 / 挂载 / 指令文件 |
| `list` | `ls` | 列出所有主机 |
| `add <别名>` | - | 交互式添加主机 |
| `mount <别名>` | `m` | 挂载远程目录 |
| `umount <别名>` | `u` | 卸载 |
| `agy <别名> [-y]` | `a` / `antigravity` / `c` | 启动 `agy`（未挂载自动挂载；`-y` 跳过权限） |
| `ssh <别名>` | - | 进入远程项目目录的交互 shell |
| `status [别名]` | `st` | 查看状态 |
| `gen-gemini-md <别名>` | - | 生成 `GEMINI.md`（标记段幂等更新，不覆盖用户内容） |
| `remove <别名>` | `rm` | 删除主机配置 |
| `setup-ssh <别名>` | - | SSH 免密登录 |
| `mount-all` | - | 挂载全部 |
| `umount-all` | - | 卸载全部 |
| `help` | - | 帮助 |

## 与 claude-ssh / codex-ssh 共享挂载点

三套工具对同一台机器**共享同一个本地挂载点** `~/remote/<别名>/` 与同一个 SSH 免密别名：

- **挂载一次共用**：任一工具 `mount` 后，其余工具自动复用。
- **指令文件共存**：
  - Antigravity 读 `GEMINI.md`（标记段 `<!-- >>> remote-antigravity-ssh >>>`）
  - Claude Code 读 `CLAUDE.local.md`（标记段 `<!-- >>> remote-claude-ssh >>>`）
  - Codex CLI 读 `AGENTS.md`（标记段 `<!-- >>> remote-codex-ssh >>>`）

```bash
# 1. 挂载一次
./remote-antigravity.sh mount nvidia-57-100

# 2. 分别生成指令文件（共存互不干扰）
./remote-antigravity.sh gen-gemini-md nvidia-57-100
../../Claude/claude-ssh/remote-claude.sh gen-claude-md nvidia-57-100
../../Codex/codex-ssh/remote-codex.sh gen-agents nvidia-57-100

# 3. 不同终端分别启动
./remote-antigravity.sh agy nvidia-57-100 -y
```

> ⚠️ **卸载需协调**：任一方 `umount` 后，所有工具都不可访问该目录，需重新 `mount`。
