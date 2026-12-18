#!/usr/bin/env bash
#
# remote-common.sh - claude-ssh / codex-ssh / antigravity-ssh 共用的多主机、多项目远程开发逻辑
#
# 由各工具入口脚本在定义适配变量与 tool_build_args() 之后 source,再调用 rc_main "$@"。
# 适配器需要提供:
#   TOOL_ID        工具标识(claude/codex/agy),用于状态文件命名
#   TOOL_BIN       本地 CLI 可执行名
#   TOOL_LABEL     展示名
#   TOOL_CMDS      启动子命令名(空格分隔,如 "claude c")
#   TOOL_GEN_CMDS  生成指令文件的旧子命令名(兼容,如 "gen-claude-md")
#   TOOL_INSTR     开发说明送达方式: inject(启动参数注入,用 $G_INSTR) | file(写入 INSTR_FILE 标记段)
#   INSTR_FILE     项目根的指令文件名(file 型写入;inject 型只用于清理旧版写入的标记段)
#   INSTR_MARKER   标记段名
#   TOOL_SUPPORTS_SYNC / TOOL_SUPPORTS_HOOKS  yes 表示支持 sync 模式 / --rewrite(仅 Claude)
#   SCRIPT_NAME    入口脚本名(提示信息用)
#   tool_build_args <skip:yes|no>   填充全局数组 TOOL_ARGS
#
# 配置: 仓库根 hosts.d/<主机>.conf,三个工具共用。格式见 hosts.d/README.md。
# 目标写法: <主机>[:<项目>],省略项目时用 DEFAULT_PROJECT。

set -euo pipefail

RC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RC_ROOT="$(cd "${RC_LIB_DIR}/.." && pwd)"
CONF_DIR="${REMOTE_AI_HOSTS_DIR:-${RC_ROOT}/hosts.d}"
MOUNT_BASE="${REMOTE_AI_MOUNT_BASE:-$HOME/remote}"
SRC_BASE="${REMOTE_AI_SRC_BASE:-$HOME/remote-src}"
STATE_DIR="${REMOTE_AI_STATE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/remote-ai}"
RC_MOUNTS_FILE="${RC_MOUNTS_FILE:-/proc/self/mounts}"
RC_SSH_CONFIG="${RC_SSH_CONFIG:-$HOME/.ssh/config}"
RC_DENY_DEFAULT="${RC_LIB_DIR}/robot-deny.regex"
RC_GUARD="${RC_LIB_DIR}/guard-bash.sh"
RC_INSTR_COMMON="${RC_LIB_DIR}/instr-common.md"
# 入口脚本绝对路径(hook 回调用)
RC_ENTRY="$(readlink -f "$0")"
# sync 模式默认排除: 生成物、git 元数据、本地专用指令文件。--delete 不会删除接收端被排除的路径。
RC_SYNC_EXCLUDES_DEFAULT=("/build/" "/install/" "/log/" ".git" "/CLAUDE.local.md")

if [[ -t 1 ]]; then
    GREEN='\033[0;32m' RED='\033[0;31m' YELLOW='\033[1;33m' BLUE='\033[0;34m'
    CYAN='\033[0;36m' BOLD='\033[1m' NC='\033[0m'
else
    GREEN='' RED='' YELLOW='' BLUE='' CYAN='' BOLD='' NC=''
fi

msg_ok()   { echo -e "${GREEN}[OK]${NC}     $*"; }
msg_err()  { echo -e "${RED}[ERROR]${NC}  $*" >&2; }
msg_warn() { echo -e "${YELLOW}[WARN]${NC}   $*" >&2; }
msg_info() { echo -e "${BLUE}[INFO]${NC}   $*"; }
die()      { msg_err "$*"; exit 1; }

NAME_RE='^[A-Za-z0-9._-]+$'

# ---------------------------------------------------------------------------
# 配置加载
# ---------------------------------------------------------------------------

list_host_ids() {
    local f out=()
    [[ -d "$CONF_DIR" ]] || { echo ""; return 0; }
    for f in "$CONF_DIR"/*.conf; do
        [[ -f "$f" ]] || continue
        out+=("$(basename "$f" .conf)")
    done
    echo "${out[*]:-}"
}

reset_host_vars() {
    REMOTE_USER="" REMOTE_HOST="" SSH_PORT="22" SSH_ALIAS=""
    REMOTE_DIR="" LOCAL_MOUNT="" DEFAULT_PROJECT=""
    SKIP_PERMISSIONS="no" ROBOT="yes" ROBOT_APPROVAL="strict"
    # shellcheck disable=SC2034  # CODEX_NETWORK 由 lib/adapters/codex.sh 的 tool_build_args 读取
    SANDBOX_MODE="workspace-write" CODEX_NETWORK="yes" AGY_EXTRA_ARGS=""
    MODE="sshfs" REWRITE_BASH="no" REWRITE_LOCAL_REGEX=""
    PROJECTS=() DENY_REGEX_EXTRA=() SSHFS_EXTRA_OPTS=() SYNC_EXCLUDES=()
    unset PROJECT_MODES; declare -gA PROJECT_MODES=()
    PROJ_NAMES=() PROJ_DIRS=() PROJ_MOUNTS=() PROJ_MODES=()
}

# load_host_config <host>  校验失败返回 1(fail closed,不做任何远程动作)
# conf 是会被 source 的 bash 代码,只放可信内容。
# 项目登记数据文件: add-project / worktree 写入,每行 "名称=远程绝对路径",# 注释;只逐行读取,从不 source
projects_file() { printf '%s/%s.projects' "$CONF_DIR" "$1"; }

# remove_line_exact <文件> <整行内容>: 删除与整行完全相同的行。同目录临时文件 + 原子替换,保留权限;软链写到目标文件。
# 返回 0 已删除 1 没有该行 2 失败(原文件不变)
remove_line_exact() {
    local f; f="$(readlink -f "$1")" || return 2
    grep -qxF -- "$2" "$f" 2>/dev/null || return 1
    local tmp rc=0
    tmp="$(mktemp "${f}.XXXXXX")" || return 2
    grep -vxF -- "$2" "$f" > "$tmp" || rc=$?
    if (( rc > 1 )) || ! chmod --reference="$f" "$tmp" || ! mv -f "$tmp" "$f"; then
        rm -f "$tmp"; return 2
    fi
    return 0
}

load_host_config() {
    local host="$1"
    [[ "$host" =~ $NAME_RE ]] || { msg_err "主机名非法: '${host}'"; return 1; }
    local conf="${CONF_DIR}/${host}.conf"
    if [[ ! -f "$conf" ]]; then
        msg_err "主机 '${host}' 不存在 (${conf})"
        local avail; avail="$(list_host_ids)"
        [[ -n "$avail" ]] && echo "  可用主机: $avail" >&2
        return 1
    fi
    reset_host_vars
    HOST_ID="$host"
    # shellcheck disable=SC1090
    source "$conf" || { msg_err "配置语法错误: $conf"; return 1; }

    local err=()
    [[ -n "$REMOTE_USER" ]] || err+=("REMOTE_USER 为空")
    [[ -n "$REMOTE_HOST" ]] || err+=("REMOTE_HOST 为空")
    [[ "$SSH_PORT" =~ ^[0-9]+$ ]] && (( SSH_PORT >= 1 && SSH_PORT <= 65535 )) || err+=("SSH_PORT 非法: ${SSH_PORT}")
    [[ "$ROBOT" == yes || "$ROBOT" == no ]] || err+=("ROBOT 只能是 yes/no")
    [[ "$ROBOT_APPROVAL" == strict || "$ROBOT_APPROVAL" == guarded-auto ]] || err+=("ROBOT_APPROVAL 只能是 strict/guarded-auto")
    [[ "$SKIP_PERMISSIONS" == yes || "$SKIP_PERMISSIONS" == no ]] || err+=("SKIP_PERMISSIONS 只能是 yes/no")
    [[ "$ROBOT" == yes && "$SKIP_PERMISSIONS" == yes ]] && \
        err+=("ROBOT=yes 的主机禁止 SKIP_PERMISSIONS=yes(真机安全,fail closed)")
    case "$SANDBOX_MODE" in
        read-only|workspace-write) ;;
        danger-full-access) [[ "$ROBOT" == yes ]] && err+=("ROBOT=yes 的主机禁止 SANDBOX_MODE=danger-full-access(真机安全,fail closed)") ;;
        *) err+=("SANDBOX_MODE 非法: ${SANDBOX_MODE}") ;;
    esac
    # ROBOT=no 需要跳过权限时用 SKIP_PERMISSIONS=yes,不在这里拦
    if [[ "$ROBOT" == yes && -n "$AGY_EXTRA_ARGS" ]]; then
        local -a ax; read -r -a ax <<<"$AGY_EXTRA_ARGS"
        local bad_arg
        bad_arg="$(cli_arg_violation agy yes "${ax[@]}")" && \
            err+=("ROBOT=yes 的主机禁止 AGY_EXTRA_ARGS 中跳过权限或弱于人工确认的参数: ${bad_arg}")
    fi

    # 项目来源: conf 中的 PROJECTS(含旧版本追加的 PROJECTS+= 行)+ 数据文件 <主机>.projects(逐行读取,不 source)
    local -a entries=() origins=()
    local e name dir where i
    for e in "${PROJECTS[@]}"; do entries+=("$e"); origins+=("${conf##*/}"); done
    local pf; pf="$(projects_file "$host")"
    if [[ -e "$pf" ]]; then
        if [[ ! -r "$pf" ]]; then
            err+=("项目登记文件不可读: ${pf}")
        elif (( ${#PROJECTS[@]} == 0 )) && [[ -n "$REMOTE_DIR" ]]; then
            err+=("旧格式配置(REMOTE_DIR)不能与 ${pf##*/} 同时使用,请先改为 PROJECTS 数组")
        else
            local line n=0
            while IFS= read -r line || [[ -n "$line" ]]; do
                n=$((n + 1))
                [[ -z "${line//[[:space:]]/}" || "$line" =~ ^[[:space:]]*# ]] && continue
                entries+=("$line") origins+=("${pf##*/}:${n}")
            done < "$pf"
        fi
    fi
    if (( ${#entries[@]} > 0 )); then
        for i in "${!entries[@]}"; do
            e="${entries[i]}" where="(${origins[i]})"
            if [[ "$e" != *=* ]]; then err+=("项目登记缺少 '=': '${e}' ${where}"); continue; fi
            name="${e%%=*}" dir="${e#*=}"
            [[ "$name" =~ $NAME_RE ]] || { err+=("项目名非法: '${name}' ${where}"); continue; }
            [[ "$dir" == /* ]] || { err+=("项目 ${name} 的目录必须是绝对路径: '${dir}' ${where}"); continue; }
            [[ "$dir" != *$'\n'* ]] || { err+=("项目 ${name} 的目录含换行 ${where}"); continue; }
            [[ "/${dir}/" != */../* && "/${dir}/" != */./* ]] || { err+=("项目 ${name} 的目录不能含 . 或 .. : '${dir}' ${where}"); continue; }
            if (( ${#PROJ_NAMES[@]} > 0 )) && printf '%s\n' "${PROJ_NAMES[@]}" | grep -qxF -- "$name"; then
                err+=("项目名重复: ${name} ${where}"); continue
            fi
            local pm="${PROJECT_MODES[$name]:-$MODE}" d="${dir%/}"
            # sync 推送带 --delete: 目标过宽(根、一级目录、家目录)时一次误操作会删掉远程大量文件
            if [[ "$pm" == sync && ( -z "$d" || "$d" =~ ^/[^/]+$ || "$d" =~ ^/home/[^/]+$ ) ]]; then
                err+=("项目 ${name} 为 sync 模式,远程目录过宽: '${dir}'(须是具体项目目录,如 /home/<用户>/ws/src/<项目>) ${where}"); continue
            fi
            PROJ_NAMES+=("$name") PROJ_DIRS+=("${dir%/}") PROJ_MODES+=("$pm")
            if [[ "$pm" == sync ]]; then
                PROJ_MOUNTS+=("${SRC_BASE}/${host}/${name}")
            else
                PROJ_MOUNTS+=("${MOUNT_BASE}/${host}/${name}")
            fi
        done
        local k
        for k in "${!PROJECT_MODES[@]}"; do
            printf '%s\n' "${PROJ_NAMES[@]}" | grep -qxF -- "$k" || err+=("PROJECT_MODES 中的项目不存在: ${k}")
        done
    elif [[ -n "$REMOTE_DIR" ]]; then
        # 兼容旧格式: 单目录 REMOTE_DIR + LOCAL_MOUNT
        [[ "$REMOTE_DIR" == /* ]] || err+=("REMOTE_DIR 必须是绝对路径")
        [[ "$MODE" == sshfs ]] || err+=("旧格式(REMOTE_DIR)只支持 sshfs 模式,改用 PROJECTS 数组")
        PROJ_NAMES+=("default") PROJ_DIRS+=("${REMOTE_DIR%/}") PROJ_MODES+=("sshfs")
        PROJ_MOUNTS+=("${LOCAL_MOUNT:-${MOUNT_BASE}/${host}}")
    else
        err+=("未配置 PROJECTS(或旧格式 REMOTE_DIR)")
    fi
    local m
    for m in "$MODE" "${PROJECT_MODES[@]}"; do
        [[ "$m" == sshfs || "$m" == sync ]] || err+=("模式只能是 sshfs/sync: '${m}'")
    done
    [[ "$REWRITE_BASH" == yes || "$REWRITE_BASH" == no ]] || err+=("REWRITE_BASH 只能是 yes/no")
    if (( ${#PROJ_NAMES[@]} > 0 )); then
        [[ -n "$DEFAULT_PROJECT" ]] || DEFAULT_PROJECT="${PROJ_NAMES[0]}"
        printf '%s\n' "${PROJ_NAMES[@]}" | grep -qxF -- "$DEFAULT_PROJECT" || \
            err+=("DEFAULT_PROJECT='${DEFAULT_PROJECT}' 不在 PROJECTS 中")
    fi
    if (( ${#err[@]} > 0 )); then
        msg_err "配置无效: $conf"
        printf '  - %s\n' "${err[@]}" >&2
        return 1
    fi
    resolve_ssh_target
    return 0
}

# parse_target <host[:project]>  -> TGT_HOST TGT_PROJ(可为空)
parse_target() {
    local spec="${1:-}"
    [[ -n "$spec" ]] || return 1
    TGT_HOST="${spec%%:*}"
    if [[ "$spec" == *:* ]]; then TGT_PROJ="${spec#*:}"; else TGT_PROJ=""; fi
    [[ "$TGT_HOST" =~ $NAME_RE ]] || { msg_err "主机名非法: '${TGT_HOST}'"; return 1; }
    [[ -z "$TGT_PROJ" || "$TGT_PROJ" =~ $NAME_RE ]] || { msg_err "项目名非法: '${TGT_PROJ}'"; return 1; }
}

# select_project <name|空>  -> PROJECT P_DIR P_MOUNT P_MODE
# P_MOUNT 是 AI CLI 的本地工作目录: sshfs 模式为挂载点,sync 模式为本地源码目录
select_project() {
    local want="${1:-$DEFAULT_PROJECT}" i
    for i in "${!PROJ_NAMES[@]}"; do
        if [[ "${PROJ_NAMES[$i]}" == "$want" ]]; then
            PROJECT="$want" P_DIR="${PROJ_DIRS[$i]}" P_MOUNT="${PROJ_MOUNTS[$i]}" P_MODE="${PROJ_MODES[$i]}"
            return 0
        fi
    done
    msg_err "主机 ${HOST_ID} 没有项目 '${want}',可用: ${PROJ_NAMES[*]}"
    return 1
}

# load_target <host[:project]>  加载配置并选中项目
load_target() {
    parse_target "${1:-}" || return 1
    load_host_config "$TGT_HOST" || return 1
    select_project "$TGT_PROJ"
}

# ---------------------------------------------------------------------------
# SSH
# ---------------------------------------------------------------------------

# 判断 ssh 配置(含 Include / 多名 Host 行)是否对该名字有专门配置:
# 与一个必然不存在的名字的 `ssh -G` 结果比较,剔除 host/hostname 两行后不同即有专门配置。
# 与一个不存在的探针名比较 ssh -G 输出。通配 Host * 里的 %C/%h 等 token 会让任何名字的输出都不同:
# ControlPath 两侧都钉成 none(%C 是哈希,无法归一化),其余值中出现的名字本身替换为占位符。
has_ssh_host() {
    local h="${1:-}" probe=remote-ai-nonexistent-probe a b
    [[ -n "$h" ]] || return 1
    a="$(ssh -G -o ControlPath=none -- "$h" 2>/dev/null </dev/null | grep -vE '^(host|hostname) ')" || return 1
    b="$(ssh -G -o ControlPath=none -- "$probe" 2>/dev/null </dev/null | grep -vE '^(host|hostname) ')" || return 1
    [[ "${a//"$h"/@H@}" != "${b//"$probe"/@H@}" ]]
}

# 解析连接目标: SSH_ALIAS > 同名 Host > 历史生成的 <tool>_<host> 别名 > user@host(需密码)
# 结果: USE_ALIAS SSH_DEST NEED_PASSWORD SSH_ARGS[]
resolve_ssh_target() {
    USE_ALIAS="" NEED_PASSWORD=0
    local c
    if [[ -n "$SSH_ALIAS" ]]; then
        has_ssh_host "$SSH_ALIAS" && USE_ALIAS="$SSH_ALIAS"
    else
        for c in "$HOST_ID" "remote-ai_${HOST_ID}" "claude_${HOST_ID}" "codex_${HOST_ID}" "agy_${HOST_ID}"; do
            if has_ssh_host "$c"; then USE_ALIAS="$c"; break; fi
        done
    fi
    SSH_ARGS=(-o ConnectTimeout=8)
    if [[ -n "$USE_ALIAS" ]]; then
        SSH_DEST="$USE_ALIAS"
        SSH_ARGS+=(-o BatchMode=yes)
    else
        SSH_DEST="${REMOTE_USER}@${REMOTE_HOST}"
        NEED_PASSWORD=1
        [[ "$SSH_PORT" != 22 ]] && SSH_ARGS+=(-p "$SSH_PORT")
    fi
}

# rssh <远程命令字符串>  非交互远程执行
rssh() { ssh "${SSH_ARGS[@]}" "$SSH_DEST" "$@" </dev/null; }

# 远程命令中安全引用路径
rq() { printf '%q' "$1"; }

# 当前目标是否启用了 ControlMaster
cm_enabled() {
    local v
    v="$(ssh -G -- "$SSH_DEST" 2>/dev/null </dev/null | awk '$1=="controlmaster"{print $2}')"
    [[ -n "$v" && "$v" != "false" && "$v" != "no" ]]
}

# ---------------------------------------------------------------------------
# 挂载
# ---------------------------------------------------------------------------

# 挂载表中的路径用 \040 等八进制转义空格
mtab_escape() { local p="$1"; p="${p//\\/\\134}"; p="${p// /\\040}"; p="${p//$'\t'/\\011}"; printf '%s' "$p"; }

in_mount_table() {
    local m; m="$(mtab_escape "$1")"
    awk -v m="$m" '$2==m{f=1} END{exit !f}' "$RC_MOUNTS_FILE" 2>/dev/null
}

# mount_state <路径>: 0=已挂载且可用 1=未挂载 2=已挂载但失效(远端重启/断网)
mount_state() {
    local m="$1"
    in_mount_table "$m" || return 1
    timeout 4 stat -t -- "$m/." >/dev/null 2>&1 || return 2
    return 0
}

# 挂载点的任一上级目录本身是挂载点(且不是 / 或 $HOME 所在的普通文件系统)时拒绝,
# 防止在旧版单目录挂载(~/remote/<host>)里 mkdir,把目录建到远程机器上。
check_parent_not_mounted() {
    local m="$1" p
    p="$(dirname "$m")"
    while [[ "$p" == "$MOUNT_BASE"* && "$p" != "$MOUNT_BASE" ]]; do
        if in_mount_table "$p"; then
            msg_err "上级目录 ${p} 仍是一个挂载点(可能是旧版单目录挂载)"
            echo "  请先卸载: fusermount -u ${p}" >&2
            return 1
        fi
        p="$(dirname "$p")"
    done
    return 0
}

# sshfs 版本 < 3.7.6 存在 CVE-2026-47187 / CVE-2026-48711;返回 0=安全 1=需升级
sshfs_version() { sshfs --version 2>&1 | sed -nE 's/.*SSHFS version ([0-9.]+).*/\1/p' | head -1; }
sshfs_version_ok() {
    local v; v="$(sshfs_version)"
    [[ -n "$v" ]] || return 1
    [[ "$(printf '%s\n%s\n' "3.7.6" "$v" | sort -V | head -1)" == "3.7.6" ]]
}
warn_sshfs_version() {
    sshfs_version_ok || msg_warn "sshfs $(sshfs_version) < 3.7.6,存在 CVE-2026-47187/48711;升级: ${RC_ROOT}/tools/install-sshfs.sh"
}

lock_path() { mkdir -p "${STATE_DIR}/locks"; echo "${STATE_DIR}/locks/${HOST_ID}__${PROJECT}${1:-}.lock"; }

sshfs_opts() {
    local sshcmd="ssh -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=8 -o ServerAliveInterval=15 -o ServerAliveCountMax=3"
    if [[ "$NEED_PASSWORD" -eq 1 ]]; then
        [[ "$SSH_PORT" != 22 ]] && sshcmd+=" -p ${SSH_PORT}"
    else
        sshcmd+=" -o BatchMode=yes"
    fi
    # 不用 kernel_cache: 远端 git checkout / colcon / 其他 agent 的写入会长时间不可见,导致基于旧内容的 Edit 覆盖新改动。
    # auto_cache 按 mtime/size 失效页缓存;目录与属性缓存保持短超时。
    # 不用 compression: 局域网下只增加 Jetson CPU 负担。
    # 不用 follow_symlinks: colcon --symlink-install 会让 Grep/Glob 重复遍历 install/ 下的源码链接。
    SSHFS_OPTS=(
        -o reconnect
        -o "ssh_command=${sshcmd}"
        -o auto_cache
        -o dir_cache=yes -o dcache_timeout=5
        -o attr_timeout=1 -o entry_timeout=1
        -o noatime
        -o idmap=user
    )
    local o
    for o in "${SSHFS_EXTRA_OPTS[@]}"; do SSHFS_OPTS+=(-o "$o"); done
}

# probe_remote_dir: 0=可达且目录存在 1=SSH 不通 2=目录不存在
probe_remote_dir() {
    local out
    out="$(rssh "test -d $(rq "$P_DIR") && echo RC_DIR_OK || echo RC_DIR_MISSING" 2>/dev/null)" || return 1
    [[ "$out" == *RC_DIR_OK* ]] && return 0
    [[ "$out" == *RC_DIR_MISSING* ]] && return 2
    return 1
}

# mount_users <挂载点>: 使用该挂载的本机进程 pid(空格分隔);fuser 在失效 FUSE 上可能卡住,限时 5 s
mount_users() { timeout 5 fuser -m "$1" 2>/dev/null | tr -s ' ' ' ' | sed 's/^ *//;s/ *$//' || true; }

show_mount_users() {
    # shellcheck disable=SC2086
    ps -o pid=,comm=,args= -p ${1// /,} 2>/dev/null | cut -c1-120 | sed 's/^/    /' >&2 || true
}

# unmount_stale <挂载点> [--force]: 失效(stat 超时/ENOTCONN)的挂载懒卸载。
# stat 超时也可能只是链路慢(无线),所以仍有进程使用时不带 --force 拒绝,避免把别的会话的 cwd 卸掉。
# 懒卸载后仍在挂载表中则失败: 继续 ls/mkdir 会在失效 FUSE 上无限阻塞。
unmount_stale() {
    local m="$1" force="${2:-}" pids
    pids="$(mount_users "$m")"
    if [[ -n "$pids" && "$force" != --force ]]; then
        msg_err "${m} 无响应(已失效或链路慢),但仍有进程在用,拒绝卸载。确认这些进程可以中断后: ${SCRIPT_NAME} umount ${HOST_ID}:${PROJECT} --force"
        show_mount_users "$pids"
        return 1
    fi
    fusermount -uz "$m" 2>/dev/null || true
    if in_mount_table "$m"; then
        msg_err "懒卸载失败,${m} 仍在挂载表中(请人工处理: fusermount -uz ${m})"
        return 1
    fi
    return 0
}

# _do_mount: 在锁内执行,返回码表示结果,不 exit
_do_mount() {
    local quiet="$1" st=0
    mount_state "$P_MOUNT" || st=$?
    if [[ $st -eq 0 ]]; then
        [[ "$quiet" == quiet ]] || msg_info "${HOST_ID}:${PROJECT} 已挂载在 ${P_MOUNT}"
        return 0
    fi
    if [[ $st -eq 2 ]]; then
        msg_warn "${P_MOUNT} 挂载已失效(远端重启或断网),先懒卸载再重挂"
        unmount_stale "$P_MOUNT" || return 1
    fi
    check_parent_not_mounted "$P_MOUNT" || return 1
    if [[ -d "$P_MOUNT" ]] && [[ -n "$(timeout 4 ls -A "$P_MOUNT" 2>/dev/null)" ]]; then
        msg_err "挂载点非空且未挂载: ${P_MOUNT}(拒绝覆盖本地文件,请人工检查)"
        return 1
    fi
    mkdir -p "$P_MOUNT"

    local rc=0
    if [[ "$NEED_PASSWORD" -eq 0 ]]; then
        probe_remote_dir || rc=$?
        case $rc in
            1) msg_err "无法 SSH 连接 ${SSH_DEST}"
               echo "  1. ping ${REMOTE_HOST}  2. ssh ${SSH_DEST}  3. ${SCRIPT_NAME} setup-ssh ${HOST_ID}" >&2
               return 1 ;;
            2) msg_err "远程目录不存在: ${SSH_DEST}:${P_DIR}"; return 1 ;;
        esac
    else
        msg_warn "未找到 ${HOST_ID} 的免密 SSH 别名,将使用密码(建议 ${SCRIPT_NAME} setup-ssh ${HOST_ID})"
    fi

    warn_sshfs_version
    sshfs_opts
    [[ "$quiet" == quiet ]] || msg_info "挂载 ${SSH_DEST}:${P_DIR} -> ${P_MOUNT}"
    local out
    # 关闭锁 fd 再启动: sshfs 常驻后台,继承锁 fd 会让锁永不释放
    if ! out="$(sshfs "${SSH_DEST}:${P_DIR}" "$P_MOUNT" "${SSHFS_OPTS[@]}" 2>&1 {RC_LOCK_FD}>&-)"; then
        [[ -n "$out" ]] && sed 's/^/  /' <<<"$out" >&2
    fi
    if mount_state "$P_MOUNT"; then
        msg_ok "已挂载 ${HOST_ID}:${PROJECT}  ${SSH_DEST}:${P_DIR} -> ${P_MOUNT}"
        return 0
    fi
    msg_err "挂载失败: ${HOST_ID}:${PROJECT}(诊断: ${SCRIPT_NAME} check ${HOST_ID})"
    return 1
}

# mount_selected [quiet]  flock 串行化同一项目的并发挂载;锁 fd 存于全局 RC_LOCK_FD
RC_LOCK_FD=""
mount_selected() {
    command -v sshfs >/dev/null 2>&1 || die "sshfs 未安装: sudo apt install sshfs"
    local lf rc=0
    lf="$(lock_path)"
    exec {RC_LOCK_FD}>"$lf"
    if ! flock -w "${RC_LOCK_WAIT:-60}" "$RC_LOCK_FD"; then
        exec {RC_LOCK_FD}>&-
        msg_err "等待挂载锁超时: $lf"
        return 1
    fi
    _do_mount "${1:-}" || rc=$?
    exec {RC_LOCK_FD}>&-
    return $rc
}

# umount_selected [--force]  有进程在用时拒绝,除非 --force
umount_selected() {
    local force="${1:-}" st=0
    [[ "$P_MODE" == sync ]] && return 0
    mount_state "$P_MOUNT" || st=$?
    if [[ $st -eq 1 ]]; then
        msg_info "${HOST_ID}:${PROJECT} 未挂载"
        return 0
    fi
    if [[ $st -eq 2 ]]; then
        msg_warn "${P_MOUNT} 无响应(已失效或链路慢),懒卸载"
        unmount_stale "$P_MOUNT" "$force"
        return
    fi
    local pids
    pids="$(mount_users "$P_MOUNT")"
    if [[ -n "$pids" && "$force" != "--force" ]]; then
        msg_err "${P_MOUNT} 正被进程使用,拒绝卸载(确认无误可加 --force):"
        show_mount_users "$pids"
        return 1
    fi
    if fusermount -u "$P_MOUNT" 2>/dev/null; then
        msg_ok "已卸载 ${HOST_ID}:${PROJECT}"
    elif [[ "$force" == "--force" ]]; then
        fusermount -uz "$P_MOUNT"
        msg_warn "已懒卸载 ${HOST_ID}:${PROJECT}(仍在使用的进程会收到 I/O 错误)"
    else
        msg_err "卸载失败: ${P_MOUNT}"
        return 1
    fi
}

# ---------------------------------------------------------------------------
# sync 模式: 本地源码目录为唯一真源,rsync 单向推到远程
# ---------------------------------------------------------------------------

# 本地目录不存在或为空时返回 1
local_dir_ready() { [[ -d "$P_MOUNT" && -n "$(ls -A "$P_MOUNT" 2>/dev/null)" ]]; }

rsync_ssh_cmd() {
    local c="ssh" a
    for a in "${SSH_ARGS[@]}"; do c+=" $(rq "$a")"; done
    printf '%s' "$c"
}

write_sync_excludes() {
    mkdir -p "$STATE_DIR"
    local f="${STATE_DIR}/sync-excludes-${HOST_ID}__${PROJECT}" e
    { for e in "${RC_SYNC_EXCLUDES_DEFAULT[@]}" "${SYNC_EXCLUDES[@]}"; do printf '%s\n' "$e"; done; } > "$f"
    echo "$f"
}

# sync_push [--dry-run]  输出 rsync --itemize-changes 列表到 stdout;返回 rsync 退出码
# 远程端被排除的路径(build/install/log/.git)不会被 --delete 删除。
# 参数: --dry-run 只预览;--max-delete=N 限制本次最多删除 N 个(预览之后远程新出现的文件不会被删,rsync 返回 25)
_sync_push_locked() {
    local ex a
    local_dir_ready || { msg_err "本地工作区为空或不存在: ${P_MOUNT}(先运行 ${SCRIPT_NAME} pull ${HOST_ID}:${PROJECT})"; return 1; }
    ex="$(write_sync_excludes)"
    # --modify-window=-1: 按纳秒比较 mtime。默认秒级比较 + 大小相同会跳过同一秒内的等长修改
    # (实测 rsync 3.2.7: v1->v2 被静默跳过),hook 连续 Edit 时远程会留旧代码。
    local -a args=(-rlpt --delete --modify-window=-1 --itemize-changes --exclude-from="$ex" -e "$(rsync_ssh_cmd)")
    for a in "$@"; do
        case "$a" in
            --dry-run|--max-delete=[0-9]*) args+=("$a") ;;
            "") ;;
            *) msg_err "内部错误: 未知推送参数 $a"; return 1 ;;
        esac
    done
    rsync "${args[@]}" -- "${P_MOUNT}/" "${SSH_DEST}:${P_DIR}/" {RC_LOCK_FD}>&-
}

with_lock() {
    local suffix="$1"; shift
    local lf rc=0
    lf="$(lock_path "$suffix")"
    exec {RC_LOCK_FD}>"$lf"
    if ! flock -w "${RC_LOCK_WAIT:-60}" "$RC_LOCK_FD"; then
        exec {RC_LOCK_FD}>&-
        msg_err "等待锁超时: $lf"
        return 1
    fi
    "$@" || rc=$?
    exec {RC_LOCK_FD}>&-
    return $rc
}

sync_push() { command -v rsync >/dev/null 2>&1 || die "本地未安装 rsync"; with_lock .sync _sync_push_locked "$@"; }

# 从 --itemize-changes 输出中统计远程将被删除的条目
count_deletions() { grep -c '^\*deleting' <<<"$1" || true; }

# 推送前在同一把锁内先 dry-run: 会删除远程文件(远程有、本地没有,如远程生成的录包、标定结果)时不推送,
# 输出待删清单并返回 3;否则正式推送。--allow-delete 跳过检查(只应由用户使用)。
_sync_push_checked_locked() {
    local allow="${1:-}" out
    out="$(_sync_push_locked --dry-run)" || return $?
    if [[ "$allow" != --allow-delete && "$(count_deletions "$out")" -gt 0 ]]; then
        grep '^\*deleting' <<<"$out" | sed 's/^\*deleting */    /'
        return 3
    fi
    # 预览与正式推送之间远程可能新出现文件(如正在录制的数据): 未经 --allow-delete 时正式推送不删除任何远程文件
    if [[ "$allow" == --allow-delete ]]; then _sync_push_locked; else _sync_push_locked --max-delete=0; fi
}
sync_push_checked() { command -v rsync >/dev/null 2>&1 || die "本地未安装 rsync"; with_lock .sync _sync_push_checked_locked "$@"; }

# pull [--force]: 初次从远程拉取到本地工作区(含 .git,不含 build/install/log);不删除本地文件
_sync_pull_locked() {
    local force="${1:-}"
    if local_dir_ready && [[ "$force" != --force ]]; then
        msg_err "本地工作区非空: ${P_MOUNT}(拉取会覆盖同名文件;确认后加 --force)"
        return 1
    fi
    mkdir -p "$P_MOUNT"
    rsync -rlpt --itemize-changes --exclude=/build/ --exclude=/install/ --exclude=/log/ \
        -e "$(rsync_ssh_cmd)" -- "${SSH_DEST}:${P_DIR}/" "${P_MOUNT}/" {RC_LOCK_FD}>&- | tail -5
    return "${PIPESTATUS[0]}"
}

cmd_sync() {
    local spec="$1"; shift
    local dry="" hook="" allow="" a
    for a in "$@"; do
        case "$a" in
            --dry-run|-n) dry=--dry-run ;;
            --hook) hook=1 ;;
            --allow-delete) allow=--allow-delete ;;
            *) die "未知参数: $a" ;;
        esac
    done
    if [[ -n "$hook" ]]; then
        # Claude PostToolUse 回调: 丢弃 stdin;失败时 exit 2 把原因反馈给模型
        cat >/dev/null 2>&1 || true
        local out rc=0
        out="$( { load_target "$spec" && [[ "$P_MODE" == sync ]] && sync_push_checked; } 2>&1 )" || rc=$?
        if [[ $rc -eq 3 ]]; then
            echo "remote-ai sync: 本次未推送,远程代码未更新。推送会删除远程以下文件(远程有、本地没有):" >&2
            grep '^    ' <<<"$out" | head -20 >&2
            echo "不要自行删除或加 --allow-delete。请告诉用户: 要保留就让用户在远程把它们移出项目或拉回本地;确认删除由用户运行 ${SCRIPT_NAME} sync ${spec} --allow-delete。" >&2
            exit 2
        fi
        if [[ $rc -ne 0 ]]; then
            echo "remote-ai sync: 推送到远程失败(rc=${rc}),远程代码未更新,不要在远程编译或运行旧代码。原因:" >&2
            tail -5 <<<"$out" >&2
            exit 2
        fi
        exit 0
    fi
    load_target "$spec" || exit 1
    [[ "$P_MODE" == sync ]] || die "${HOST_ID}:${PROJECT} 不是 sync 模式"
    local out rc=0
    if [[ "$dry" == --dry-run ]]; then out="$(sync_push --dry-run)" || rc=$?
    else out="$(sync_push_checked "$allow")" || rc=$?; fi
    if [[ $rc -eq 3 ]]; then
        msg_err "推送会删除远程以下文件(远程有、本地没有),未推送:"
        echo "$out" >&2
        die "确认删除: ${SCRIPT_NAME} sync ${HOST_ID}:${PROJECT} --allow-delete;要保留: 先把这些文件拉回本地或在远程移出项目"
    fi
    [[ -n "$out" ]] && sed 's/^/  /' <<<"$out"
    [[ $rc -eq 0 ]] || die "rsync 失败(rc=${rc})"
    if [[ "$dry" == --dry-run ]]; then
        msg_info "预览: 文件变更 $(grep -cE '^([<>]f|cL|\*deleting)' <<<"$out" || true) 项,其中远程删除 $(count_deletions "$out") 项;目录时间戳行不计(未执行)"
    else
        msg_ok "已同步 ${P_MOUNT} -> ${SSH_DEST}:${P_DIR}"
    fi
}

cmd_pull() {
    local spec="$1" force="${2:-}"
    load_target "$spec" || exit 1
    [[ "$P_MODE" == sync ]] || die "${HOST_ID}:${PROJECT} 不是 sync 模式"
    command -v rsync >/dev/null 2>&1 || die "本地未安装 rsync"
    with_lock .sync _sync_pull_locked "$force" || die "拉取失败"
    msg_ok "已拉取 ${SSH_DEST}:${P_DIR} -> ${P_MOUNT}"
}

# open 前同步: 先预览;会删除远程文件时需要交互确认,非交互则拒绝
sync_before_open() {
    local out rc=0 n
    out="$(sync_push --dry-run)" || rc=$?
    [[ $rc -eq 0 ]] || { [[ -n "$out" ]] && echo "$out" >&2; return 1; }
    n="$(count_deletions "$out")"
    if (( n > 0 )); then
        msg_warn "同步将删除远程 ${n} 个文件/目录(远程有而本地没有):"
        grep '^\*deleting' <<<"$out" | head -20 | sed 's/^/    /' >&2
        if [[ -t 0 ]]; then
            local c; read -rp "  确认以本地为准删除? (输入 yes): " c
            [[ "$c" == yes ]] || { msg_info "已取消。可先 ${SCRIPT_NAME} pull ${HOST_ID}:${PROJECT} --force 把远程改动拉回"; return 1; }
        else
            msg_err "非交互环境拒绝删除远程文件"
            return 1
        fi
    fi
    # 删除数不超过用户刚确认的数量;预览之后远程新出现的文件不删(rsync 返回 25,不启动)
    sync_push "--max-delete=${n}" >/dev/null || return 1
    msg_ok "已同步到远程: ${SSH_DEST}:${P_DIR}"
}

# ---------------------------------------------------------------------------
# 开发说明(指令)
# ---------------------------------------------------------------------------
# 内容 = lib/instr-sshfs.md 或 lib/instr-sync.md + lib/instr-common.md,三个工具共用一份。
# 送达方式由入口脚本的 TOOL_INSTR 决定:
#   inject  启动参数注入(Claude: --append-system-prompt-file;Codex: -c developer_instructions),
#           不写任何项目文件;旧版写入的标记段: 未被 git 跟踪时删除,被跟踪时只警告(不改用户仓库)
#   file    写入项目根 INSTR_FILE 的标记段(agy 没有注入参数);被 git 跟踪时不写,只警告

RC_INSTR_SSHFS="${RC_LIB_DIR}/instr-sshfs.md"
RC_INSTR_SYNC="${RC_LIB_DIR}/instr-sync.md"

sed_escape() { printf '%s' "$1" | sed -e 's/[\\|&]/\\&/g'; }

# render_instructions <out>  按当前项目模式渲染开发说明
render_instructions() {
    local out="$1" tpl="$RC_INSTR_SSHFS"
    [[ "$P_MODE" == sync ]] && tpl="$RC_INSTR_SYNC"
    [[ -f "$tpl" && -f "$RC_INSTR_COMMON" ]] || { msg_err "模板不存在: $tpl / $RC_INSTR_COMMON"; return 1; }
    local qdir; qdir="$(rq "$P_DIR")"
    sed \
        -e "s|{{ALIAS}}|$(sed_escape "$SSH_DEST")|g" \
        -e "s|{{REMOTE_HOST}}|$(sed_escape "$REMOTE_HOST")|g" \
        -e "s|{{REMOTE_USER}}|$(sed_escape "$REMOTE_USER")|g" \
        -e "s|{{SSH_PORT}}|$(sed_escape "$SSH_PORT")|g" \
        -e "s|{{REMOTE_DIR}}|$(sed_escape "$qdir")|g" \
        -e "s|{{LOCAL_MOUNT}}|$(sed_escape "$P_MOUNT")|g" \
        -e "s|{{HOST_ID}}|$(sed_escape "$HOST_ID")|g" \
        -e "s|{{PROJECT}}|$(sed_escape "$PROJECT")|g" \
        -e "s|{{ROBOT}}|$(sed_escape "$ROBOT")|g" \
        -e "s|{{SYNC_CMD}}|$(sed_escape "$(rq "$RC_ENTRY") sync ${HOST_ID}:${PROJECT}")|g" \
        <(cat "$tpl"; echo ""; cat "$RC_INSTR_COMMON") > "$out" || return 1
    [[ -s "$out" ]]
}

instr_markers() { MS="<!-- >>> ${INSTR_MARKER} >>>"; ME="<!-- <<< ${INSTR_MARKER} <<<"; }

# strip_marked_section <file>  删除标记段(两个标记都存在时才删);删除后只剩空白则删除文件
# 返回 0 已处理 1 无标记段或标记不完整
strip_marked_section() {
    local file="$1" tmp
    instr_markers
    grep -qxF -- "$MS" "$file" 2>/dev/null && grep -qxF -- "$ME" "$file" 2>/dev/null || return 1
    tmp="$(mktemp)" || return 1
    awk -v ms="$MS" -v me="$ME" '$0 == ms { s = 1; next } $0 == me { s = 0; next } !s { print }' "$file" > "$tmp"
    sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$tmp"
    if [[ -z "$(tr -d '[:space:]' < "$tmp")" ]]; then rm -f "$file"; else cat "$tmp" > "$file"; fi
    rm -f "$tmp"
}

# update_marked_section <file> <content_file>
# 只替换标记段,其余内容原样保留;只有一个标记(用户删掉了另一个)时拒绝修改,避免吞掉用户内容。
# 内容未变化时不写(避免远端 mtime 抖动)。
update_marked_section() {
    local file="$1" cf="$2" tmp new
    instr_markers
    if [[ -f "$file" ]]; then
        local hs=0 he=0
        grep -qxF -- "$MS" "$file" && hs=1
        grep -qxF -- "$ME" "$file" && he=1
        if [[ $hs -ne $he ]]; then
            msg_err "${file} 中的标记段不完整(只有一个标记),为避免误删内容未修改;请手动修复"
            return 1
        fi
    fi
    tmp="$(mktemp)" new="$(mktemp)"
    if [[ -f "$file" ]]; then
        awk -v ms="$MS" -v me="$ME" '$0 == ms { s = 1; next } $0 == me { s = 0; next } !s { print }' "$file" > "$tmp"
        sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$tmp"
    fi
    {
        if [[ -s "$tmp" ]]; then cat "$tmp"; echo ""; fi
        echo "$MS"; cat "$cf"; echo ""; echo "$ME"
    } > "$new"
    if [[ ! -f "$file" ]] || ! cmp -s "$new" "$file"; then
        cat "$new" > "$file"
    fi
    rm -f "$tmp" "$new"
}

# instr_git_state -> TRACKED | UNTRACKED | NOGIT | UNKNOWN(INSTR_FILE 在项目 git 中的状态)
# sshfs: 在远程查询;sync: 查本地工作区
instr_git_state() {
    if [[ "$P_MODE" == sync ]]; then
        git -C "$P_MOUNT" rev-parse --git-dir >/dev/null 2>&1 || { echo NOGIT; return 0; }
        git -C "$P_MOUNT" ls-files --error-unmatch -- "$INSTR_FILE" >/dev/null 2>&1 && echo TRACKED || echo UNTRACKED
        return 0
    fi
    rssh "cd $(rq "$P_DIR") || exit 1
if ! git rev-parse --git-dir >/dev/null 2>&1; then echo NOGIT
elif git ls-files --error-unmatch -- $(rq "$INSTR_FILE") >/dev/null 2>&1; then echo TRACKED
else echo UNTRACKED; fi" 2>/dev/null | tail -1 | grep -E '^(TRACKED|UNTRACKED|NOGIT)$' || echo UNKNOWN
}

# 远程 git: 把 /<INSTR_FILE> 写入 info/exclude(只影响远程仓库副本,不改 .gitignore)
remote_git_exclude() {
    rssh "cd $(rq "$P_DIR") && ex=\$(git rev-parse --git-path info/exclude) && mkdir -p \"\$(dirname \"\$ex\")\" && touch \"\$ex\" &&
{ grep -qxF $(rq "/$INSTR_FILE") \"\$ex\" || echo $(rq "/$INSTR_FILE") >> \"\$ex\"; }" >/dev/null 2>&1
}

# instr_legacy_cleanup  (inject 工具)处理旧版写入项目文件的标记段
instr_legacy_cleanup() {
    local f="${P_MOUNT}/${INSTR_FILE}"
    instr_markers
    [[ -f "$f" ]] && grep -qF -- "$MS" "$f" 2>/dev/null || return 0
    local gs; gs="$(instr_git_state)"
    case "$gs" in
        TRACKED|UNKNOWN)
            msg_warn "${INSTR_FILE} 含旧版工具写入的标记段,且$([[ $gs == TRACKED ]] && echo '已被项目 git 跟踪' || echo '无法确认是否被 git 跟踪'),工具不修改它。"
            echo "  本次说明已通过启动参数注入,并声明优先于该标记段;建议由维护者从仓库中删除 ${MS} … ${ME} 这一段。" >&2 ;;
        *)
            strip_marked_section "$f" && msg_info "已删除 ${INSTR_FILE} 中旧版工具写入的标记段(说明改为启动参数注入)" ;;
    esac
    return 0
}

# gen_instr_file <说明文件>  (file 工具)写入 INSTR_FILE 标记段。返回 0=已写入 3=因被 git 跟踪而跳过
gen_instr_file() {
    local rendered="$1" f="${P_MOUNT}/${INSTR_FILE}" gs
    if [[ "$P_MODE" == sync ]]; then
        local_dir_ready || { msg_err "本地工作区为空: ${P_MOUNT}(先 pull)"; return 1; }
    else
        mount_state "$P_MOUNT" || { msg_err "${HOST_ID}:${PROJECT} 未挂载"; return 1; }
    fi
    gs="$(instr_git_state)"
    if [[ "$gs" == TRACKED || "$gs" == UNKNOWN ]]; then
        msg_warn "${INSTR_FILE} $([[ $gs == TRACKED ]] && echo '已被项目 git 跟踪' || echo '无法确认 git 状态'),不写入开发说明(避免改动用户仓库)。"
        echo "  ${TOOL_LABEL} 没有启动参数注入机制,本次会话读不到最新的开发说明;请把 ${INSTR_FILE} 移出版本控制,或改用 Claude / Codex。" >&2
        return 3
    fi
    update_marked_section "$f" "$rendered" || return 1
    if [[ "$gs" == UNTRACKED ]]; then
        if [[ "$P_MODE" == sync ]]; then
            local ex; ex="$(cd "$P_MOUNT" && readlink -f "$(git rev-parse --git-path info/exclude)")"
            mkdir -p "$(dirname "$ex")"; touch "$ex"
            grep -qxF "/${INSTR_FILE}" "$ex" || echo "/${INSTR_FILE}" >> "$ex"
        else
            remote_git_exclude
        fi
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 真机安全: Bash 命令门禁(Claude Code PreToolUse hook)
# ---------------------------------------------------------------------------

# collect_robot_targets <主机清单文件> <规则文件>  -> 输出 0/1(1=有 conf 无法加载,按全部主机都是真机处理)
# 真机规则对所有会话生效: 只要 ssh 目标是 hosts.d 中任一 ROBOT=yes 主机,就应用
# 默认规则 + 所有 ROBOT=yes 主机的 DENY_REGEX_EXTRA。主机清单含: 主机名、ssh 目标、地址、别名、ssh -G 解析出的 hostname。
collect_robot_targets() {
    local hf="$1" rf="$2"
    (
        set +e
        cat "$RC_DENY_DEFAULT" > "$rf" || exit 1
        : > "$hf" || exit 1
        all=0
        for h in $(list_host_ids); do
            if ! load_host_config "$h" >/dev/null 2>&1; then all=1; continue; fi
            [[ "$ROBOT" == yes ]] || continue
            printf '%s\n' "$HOST_ID" "$SSH_DEST" "${SSH_DEST##*@}" "$REMOTE_HOST" >> "$hf"
            [[ -n "$SSH_ALIAS" ]] && printf '%s\n' "$SSH_ALIAS" >> "$hf"
            r="$(ssh -G -- "$SSH_DEST" 2>/dev/null </dev/null | awk '$1=="hostname"{print $2; exit}')"
            [[ -n "$r" ]] && printf '%s\n' "$r" >> "$hf"
            # 名字解析出的 IP: 让 ssh <IP> 或 /etc/hosts 中的其他名字也能识别为真机
            for x in "$REMOTE_HOST" "$r"; do
                [[ -n "$x" ]] && getent ahosts -- "$x" 2>/dev/null | awk '{print $1}' | sort -u >> "$hf"
            done
            for x in "${DENY_REGEX_EXTRA[@]}"; do printf '%s\n' "$x" >> "$rf"; done
        done
        echo "$all"
    )
}

# write_claude_settings -> 输出 settings JSON 路径;无需任何 hook 时输出空串
# 通过 claude --settings 加载,不写入远程或本地仓库。
#   PreToolUse(Bash):  ROBOT=yes 或 RC_REWRITE=yes 时启用 guard-bash.sh;改写与拦截在同一脚本内完成
#                      (同一 matcher 的多个 hook 并行执行,不能靠两个 hook 串联)
#   PostToolUse(Edit|Write|MultiEdit|NotebookEdit): sync 模式下回调 "<入口> sync <目标> --hook"
write_claude_settings() {
    local pre="" post=""
    if [[ "$ROBOT" == yes || "${RC_REWRITE:-no}" == yes ]]; then
        command -v jq >/dev/null 2>&1 || die "命令门禁/改写需要 jq: sudo apt install jq(fail closed,不启动)"
        [[ -r "$RC_DENY_DEFAULT" && -x "$RC_GUARD" ]] || die "门禁文件缺失: $RC_DENY_DEFAULT / $RC_GUARD(fail closed)"
        [[ -n "${G_SDIR:-}" && -r "${G_SDIR}/robot.regex" ]] || die "会话门禁未初始化(fail closed)"
        local rules="${G_SDIR}/empty.regex"
        if [[ "$ROBOT" == yes ]]; then rules="${G_SDIR}/robot.regex"; else : > "$rules" || return 1; fi
        pre="$(printf '%q %q' "$RC_GUARD" "$rules")"
        if [[ "$ROBOT" == yes && "${ROBOT_APPROVAL:-strict}" == guarded-auto ]]; then
            pre+=" --ask-high-risk"
        fi
        if [[ "${RC_REWRITE:-no}" == yes ]]; then
            local lre="$REWRITE_LOCAL_REGEX"
            [[ -z "$lre" && "$P_MODE" == sync ]] && lre='^git([[:space:]]|$)'
            pre+=" --rewrite $(printf '%q %q %q %q' "$SSH_DEST" "$P_DIR" "$P_MOUNT" "$lre")"
        fi
    fi
    if [[ "$P_MODE" == sync ]]; then
        post="$(printf '%q sync %q --hook' "$RC_ENTRY" "${HOST_ID}:${PROJECT}")"
    fi
    [[ -n "$pre" || -n "$post" ]] || { echo ""; return 0; }
    command -v jq >/dev/null 2>&1 || die "需要 jq: sudo apt install jq"
    # 每个会话一份,放会话目录;先写同目录临时文件再 mv,并发 open 互不覆盖
    local f="${G_SDIR}/claude-settings.json" tmpf
    tmpf="$(mktemp "${G_SDIR}/.settings.XXXXXX")" || return 1
    jq -n --arg pre "$pre" --arg post "$post" '
        {hooks: ({}
          + (if $pre  != "" then {PreToolUse:  [{matcher: "Bash", hooks: [{type: "command", command: $pre}]}]} else {} end)
          + (if $post != "" then {PostToolUse: [{matcher: "Edit|Write|MultiEdit|NotebookEdit", hooks: [{type: "command", command: $post, timeout: 120}]}]} else {} end))}
    ' > "$tmpf" || { rm -f "$tmpf"; return 1; }
    # 校验生成结果确实包含所需 hook,防止空文件或残缺 JSON 让 Claude 无门禁启动
    if [[ -n "$pre" ]]; then jq -e '.hooks.PreToolUse[0].hooks[0].command | length > 0' "$tmpf" >/dev/null 2>&1 || { rm -f "$tmpf"; return 1; }; fi
    if [[ -n "$post" ]]; then jq -e '.hooks.PostToolUse[0].hooks[0].command | length > 0' "$tmpf" >/dev/null 2>&1 || { rm -f "$tmpf"; return 1; }; fi
    mv -f "$tmpf" "$f" || return 1
    echo "$f"
}

# ---------------------------------------------------------------------------
# 会话门禁: PATH 前置 ssh / git 包装(lib/remote-guard.sh),不依赖 AI 工具
# ---------------------------------------------------------------------------
RC_REMOTE_GUARD="${RC_LIB_DIR}/remote-guard.sh"
RC_REPO_RULES="${RC_LIB_DIR}/repo-write.regex"
# 远程会话注册表目录(远程 shell 中展开);心跳超过 RC_SESSION_STALE 秒视为会话已结束
RC_REMOTE_REG="${REMOTE_AI_REMOTE_REG:-\$HOME/.cache/remote-ai/sessions}"
RC_SESSION_STALE="${RC_SESSION_STALE:-180}"
RC_HEARTBEAT="${RC_HEARTBEAT:-60}"

# real_cmd <名字>: PATH 中第一个不在会话 bin 目录下的可执行文件
real_cmd() {
    local p
    while IFS= read -r p; do
        [[ "$p" == "${STATE_DIR}/sessions/"* ]] && continue
        echo "$p"; return 0
    done < <(type -aP "$1")
    return 1
}

# 本机标识: /etc/machine-id(主机名可能重复,如多台默认 ubuntu)。RC_MACHINE_ID_FILE 供测试注入。
rc_machine_id() {
    local f id
    for f in "${RC_MACHINE_ID_FILE:-}" /etc/machine-id /var/lib/dbus/machine-id; do
        [[ -n "$f" && -r "$f" ]] || continue
        id="$(tr -dc 'a-f0-9' < "$f" | cut -c1-32)"
        [[ -n "$id" ]] && { echo "$id"; return 0; }
    done
    hostname 2>/dev/null | sha256sum | cut -c1-32
}

# guard_session_start: 生成会话目录、规则、env、包装脚本,在远程登记会话并记录改动基线
# 结果: G_SID G_SDIR G_MID
guard_session_start() {
    [[ -x "$RC_REMOTE_GUARD" && -r "$RC_REPO_RULES" && -r "${RC_LIB_DIR}/rules-match.sh" ]] \
        || { msg_err "门禁文件缺失: $RC_REMOTE_GUARD / $RC_REPO_RULES / rules-match.sh"; return 1; }
    local real_ssh real_git secret myhost dest_hn robot_all
    real_ssh="$(real_cmd ssh)" || { msg_err "找不到 ssh"; return 1; }
    real_git="$(real_cmd git)" || real_git="/usr/bin/git"
    secret="$(head -c 32 /dev/urandom | sha256sum | cut -c1-32)" || return 1
    myhost="$(hostname -s 2>/dev/null || echo local)"
    G_MID="$(rc_machine_id)"
    G_SID="${myhost}-${G_MID:0:8}-${TOOL_ID}-$$-$(date +%s)"
    G_SID="${G_SID//[^A-Za-z0-9._-]/_}"
    G_SDIR="${STATE_DIR}/sessions/${G_SID}"
    # 审计日志含完整命令与确认令牌: 目录 700,日志 600(remote-guard 追加时不改权限)
    mkdir -p "${G_SDIR}/bin" "${STATE_DIR}/audit" && chmod 700 "$G_SDIR" "${STATE_DIR}/audit" || return 1
    ( umask 077; : >> "${STATE_DIR}/audit/audit.log" ) && chmod 600 "${STATE_DIR}/audit/audit.log" || return 1
    robot_all="$(collect_robot_targets "${G_SDIR}/robot-hosts" "${G_SDIR}/robot.regex")" || { msg_err "生成真机规则失败"; return 1; }
    [[ "$robot_all" == 1 ]] && msg_warn "hosts.d 中有配置无法加载,无法确定哪些主机是真机: 真机规则对所有 ssh 目标生效(fail closed)"
    dest_hn="$(ssh -G -- "$SSH_DEST" 2>/dev/null </dev/null | awk '$1=="hostname"{print $2; exit}')"
    {
        local kv
        for kv in "G_REAL_SSH=$real_ssh" "G_REAL_GIT=$real_git" "G_DEST=$SSH_DEST" "G_DEST_HOSTNAME=$dest_hn" \
                  "G_RDIR=$P_DIR" "G_LMOUNT=$P_MOUNT" "G_MODE=$P_MODE" \
                  "G_RULES=${G_SDIR}/robot.regex" "G_ROBOT_HOSTS=${G_SDIR}/robot-hosts" "G_ROBOT_ALL=$robot_all" \
                  "G_REPO_RULES=$RC_REPO_RULES" "G_LIB=$RC_LIB_DIR" \
                  "G_SID=$G_SID" "G_MID=$G_MID" "G_SECRET=$secret" "G_SDIR=$G_SDIR" "G_STALE=$RC_SESSION_STALE" \
                  "G_AUDIT=${STATE_DIR}/audit/audit.log"; do
            printf '%s=%q\n' "${kv%%=*}" "${kv#*=}"
        done
        # 远程展开的路径原样写入(单引号),由 remote-guard 拼进远程脚本
        printf "G_REG_DIR='%s'\n" "$RC_REMOTE_REG"
    } > "${G_SDIR}/env" || return 1
    local w
    for w in ssh git; do
        [[ "$w" == git && "$P_MODE" != sshfs ]] && continue
        printf '#!/usr/bin/env bash\nRC_GUARD_ENV=%q exec %q %s "$@"\n' "${G_SDIR}/env" "$RC_REMOTE_GUARD" "$w" \
            > "${G_SDIR}/bin/${w}" && chmod +x "${G_SDIR}/bin/${w}" || return 1
    done
    # 远程登记: 一行 "远程目录<TAB>工具<TAB>本地主机名<TAB>pid<TAB>machine-id";基线: 当前未提交改动
    rssh "mkdir -p $RC_REMOTE_REG && printf '%s\t%s\t%s\t%s\t%s\n' $(rq "$P_DIR") $(rq "$TOOL_ID") $(rq "$myhost") $$ $(rq "$G_MID") > $RC_REMOTE_REG/$(rq "$G_SID")" \
        || { msg_err "无法在远程登记会话"; return 1; }
    rssh "cd $(rq "$P_DIR") && git -c core.quotePath=false status --porcelain=v1 -uall 2>/dev/null" > "${G_SDIR}/baseline" || : > "${G_SDIR}/baseline"
    # 清理本地已结束会话的目录(pid 不存在)
    local d pid
    for d in "${STATE_DIR}/sessions/"*/; do
        [[ -d "$d" ]] || continue
        pid="$(basename "$d" | sed -nE 's/.*-([0-9]+)-[0-9]+$/\1/p')"
        [[ -n "$pid" && "$d" != "${G_SDIR}/" ]] && ! kill -0 "$pid" 2>/dev/null && rm -rf "$d"
    done
    return 0
}

# guard_heartbeat_start: 后台每 RC_HEARTBEAT 秒刷新远程登记;本进程(exec 后即 AI CLI)退出时注销
guard_heartbeat_start() {
    # shellcheck disable=SC2155  # rq 是 printf %q,不会失败,没有被掩盖的返回值
    local pid=$$ reg="$RC_REMOTE_REG/$(rq "$G_SID")"
    (
        set +e   # 继承的 set -e 会让 (( )) 为假或 ssh 失败时整个心跳退出,会话永不注销
        trap '' HUP
        i=0
        while kill -0 "$pid" 2>/dev/null; do
            if (( i % RC_HEARTBEAT == 0 )); then rssh "touch $reg" >/dev/null 2>&1; fi
            i=$((i + 1))
            sleep 1
        done
        rssh "rm -f $reg" >/dev/null 2>&1
        rm -rf "$G_SDIR"
    ) </dev/null >/dev/null 2>&1 &
    disown 2>/dev/null || true
}

# sessions <主机> [--prune]: 列出远程登记的 AI 会话;--prune 清理过期/已退出/过期的异常登记
# 状态: 活跃 | 过期(心跳 >= RC_SESSION_STALE 秒) | 已退出(本机会话且 pid 不存在;本机按 machine-id 判断,
#       主机名相同的其他机器不算本机) | 格式异常
# 清理时在远程删除前重新检查心跳,避免误删查询后刚刷新的会话;"已退出"以本机 pid 为准直接删除。
# remote_session_scan: 远程会话登记,每行 "心跳距今秒数<TAB>会话ID<TAB>远程目录<TAB>工具<TAB>本地主机<TAB>pid<TAB>machine-id"
remote_session_scan() {
    rssh "now=\$(date +%s); for f in $RC_REMOTE_REG/*; do m=\$(stat -c %Y \"\$f\" 2>/dev/null) || continue; l=\$(head -1 \"\$f\" 2>/dev/null) || continue; printf '%s\t%s\t%s\n' \$((now - m)) \"\${f##*/}\" \"\$l\"; done; true"
}

# active_sessions_on <远程目录> <扫描结果>: 列出该目录上心跳未过期的会话(本机会话再按 pid 复核)
active_sessions_on() {
    local dir="$1" mymid age sid rdir tool host pid mid _rest
    mymid="$(rc_machine_id)"
    while IFS=$'\t' read -r age sid rdir tool host pid mid _rest; do
        [[ -n "$sid" && "$rdir" == "$dir" && "$age" =~ ^[0-9]+$ ]] && (( age < RC_SESSION_STALE )) || continue
        [[ -n "$mid" && "$mid" == "$mymid" && "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null && continue
        printf '    %s 会话 %s(本地主机 %s,pid %s,心跳 %ss 前)\n' "$tool" "$sid" "$host" "$pid" "$age"
    done <<<"$2"
}

cmd_sessions() {
    local spec="$1"; shift
    local prune=no a
    for a in "$@"; do
        case "$a" in --prune) prune=yes ;; *) die "未知参数: $a" ;; esac
    done
    parse_target "$spec" || exit 1
    load_host_config "$TGT_HOST" || exit 1
    local out
    out="$(remote_session_scan)" || die "无法读取 ${SSH_DEST} 的会话登记(ssh 失败)"
    echo -e "${BOLD}=== ${HOST_ID} 的 AI 会话(${SSH_DEST}:${RC_REMOTE_REG//\\/}) ===${NC}"
    if [[ -z "$out" ]]; then msg_info "没有登记的 AI 会话"; return 0; fi

    local mymid; mymid="$(rc_machine_id)"
    local -a by_age=() by_pid=()
    local age sid rest rdir tool host pid mid extra st label i n_bad=0
    printf "  %-8s %-28s %-7s %-14s %-8s %-8s %s\n" 状态 项目 工具 本地主机 pid 心跳 会话
    while IFS=$'\t' read -r age sid rest; do
        [[ -n "$sid" ]] || continue
        IFS=$'\t' read -r rdir tool host pid mid extra <<<"$rest"
        if [[ ! "$age" =~ ^[0-9]+$ || -z "$rdir" || -z "$tool" || -z "$host" || ! "$pid" =~ ^[0-9]+$ || -n "$extra" ]]; then
            n_bad=$((n_bad + 1))
            printf "  %-8s %s(心跳 %ss 前)\n" 格式异常 "$sid" "$age"
            [[ "$age" =~ ^[0-9]+$ && $age -ge $RC_SESSION_STALE && "$sid" =~ $NAME_RE ]] && by_age+=("$sid")
            continue
        fi
        label="$rdir"
        for i in "${!PROJ_DIRS[@]}"; do [[ "${PROJ_DIRS[$i]}" == "$rdir" ]] && label="${HOST_ID}:${PROJ_NAMES[$i]}"; done
        if (( age >= RC_SESSION_STALE )); then st=过期; [[ "$sid" =~ $NAME_RE ]] && by_age+=("$sid")
        elif [[ -n "$mid" && "$mid" == "$mymid" ]] && ! kill -0 "$pid" 2>/dev/null; then st=已退出; [[ "$sid" =~ $NAME_RE ]] && by_pid+=("$sid")
        else st=活跃; fi
        printf "  %-8s %-28s %-7s %-14s %-8s %-8s %s\n" "$st" "$label" "$tool" "$host" "$pid" "${age}s" "$sid"
    done <<<"$out"

    local n_stale=$(( ${#by_age[@]} + ${#by_pid[@]} ))
    if [[ "$prune" != yes ]]; then
        (( n_stale > 0 )) && msg_info "${n_stale} 条登记可清理: ${SCRIPT_NAME} sessions ${HOST_ID} --prune"
        return 0
    fi
    (( n_stale > 0 )) || { msg_ok "没有需要清理的登记"; return 0; }
    # RC_PRUNE 标记供测试桩识别;按心跳清理的项在远程复查 mtime
    local cmd="RC_PRUNE=1; now=\$(date +%s); "
    for sid in "${by_age[@]}"; do
        cmd+="f=$RC_REMOTE_REG/$(rq "$sid"); [ -f \"\$f\" ] && [ \$((now - \$(stat -c %Y \"\$f\"))) -ge $RC_SESSION_STALE ] && rm -f \"\$f\" && echo DEL; "
    done
    for sid in "${by_pid[@]}"; do
        cmd+="f=$RC_REMOTE_REG/$(rq "$sid"); [ -f \"\$f\" ] && rm -f \"\$f\" && echo DEL; "
    done
    cmd+="true"
    local res; res="$(rssh "$cmd")" || die "清理失败(ssh 失败)"
    local n_del; n_del="$(grep -c '^DEL$' <<<"$res" || true)"
    msg_ok "已清理 ${n_del} 条登记$( (( n_del < n_stale )) && echo "(其余 $((n_stale - n_del)) 条在复查时心跳已刷新或已不存在,保留)")"
}

# ---------------------------------------------------------------------------
# 子命令
# ---------------------------------------------------------------------------

print_host_line() {
    local i st label
    for i in "${!PROJ_NAMES[@]}"; do
        if [[ "${PROJ_MODES[$i]}" == sync ]]; then
            if [[ -n "$(ls -A "${PROJ_MOUNTS[$i]}" 2>/dev/null)" ]]; then
                label="sync 本地 ${PROJ_MOUNTS[$i]}"
            else
                label="${YELLOW}sync 本地为空,先 pull${NC}"
            fi
        else
            st=0; mount_state "${PROJ_MOUNTS[$i]}" || st=$?
            case $st in
                0) label="${GREEN}已挂载${NC}" ;;
                2) label="${RED}失效${NC}" ;;
                *) label="未挂载" ;;
            esac
        fi
        local mark=" "; [[ "${PROJ_NAMES[$i]}" == "$DEFAULT_PROJECT" ]] && mark="*"
        printf "  ${CYAN}%-28s${NC}%s %s:%s  [%b]\n" \
            "${HOST_ID}:${PROJ_NAMES[$i]}" "$mark" "$SSH_DEST" "${PROJ_DIRS[$i]}" "$label"
    done
}

cmd_list() {
    echo -e "${BOLD}已配置的远程主机/项目${NC} (* = 默认项目, 配置目录 ${CONF_DIR})"
    local h found=0
    for h in $(list_host_ids); do
        found=1
        # 子 shell 隔离 conf 变量
        ( load_host_config "$h" && print_host_line ) || echo "  ${h}: 配置无效"
    done
    [[ $found -eq 1 ]] || echo "  (暂无,添加: ${SCRIPT_NAME} add <主机>)"
}

cmd_status() {
    local spec="${1:-}"
    if [[ -z "$spec" ]]; then cmd_list; return 0; fi
    load_target "$spec" || exit 1
    echo -e "${BOLD}=== ${HOST_ID}:${PROJECT} ===${NC}"
    echo "  远程: ${SSH_DEST}:${P_DIR}"
    echo "  本地: ${P_MOUNT}"
    echo "  模式: ${P_MODE}   机器人主机: ${ROBOT}   跳过权限: ${SKIP_PERMISSIONS}"
    if [[ "$P_MODE" == sync ]]; then
        if local_dir_ready; then msg_ok "本地工作区就绪(预览差异: ${SCRIPT_NAME} sync ${HOST_ID}:${PROJECT} --dry-run)"
        else msg_warn "本地工作区为空(${SCRIPT_NAME} pull ${HOST_ID}:${PROJECT})"; fi
        return 0
    fi
    local st=0; mount_state "$P_MOUNT" || st=$?
    case $st in
        0) msg_ok "已挂载"; ls "$P_MOUNT" 2>/dev/null | head -20 | sed 's/^/    /' || true ;;
        2) msg_err "挂载已失效(重新 open/mount 会自动恢复)" ;;
        *) msg_info "未挂载" ;;
    esac
}

cmd_mount() {
    local spec="$1"
    parse_target "$spec" || exit 1
    load_host_config "$TGT_HOST" || exit 1
    if [[ -z "$TGT_PROJ" && ${#PROJ_NAMES[@]} -gt 1 ]]; then
        msg_info "${HOST_ID} 有多个项目,只挂载默认项目 ${DEFAULT_PROJECT}(全部挂载用 mount-all ${HOST_ID})"
    fi
    select_project "$TGT_PROJ" || exit 1
    [[ "$P_MODE" == sync ]] && { msg_info "${HOST_ID}:${PROJECT} 是 sync 模式,无需挂载"; return 0; }
    mount_selected || exit 1
}

# umount <host>          卸载该主机全部项目
# umount <host:project>  只卸载一个项目
cmd_umount() {
    local spec="$1" force="${2:-}" fail=0 i
    parse_target "$spec" || exit 1
    load_host_config "$TGT_HOST" || exit 1
    if [[ -n "$TGT_PROJ" ]]; then
        select_project "$TGT_PROJ" || exit 1
        umount_selected "$force" || exit 1
        return 0
    fi
    for i in "${!PROJ_NAMES[@]}"; do
        select_project "${PROJ_NAMES[$i]}"
        umount_selected "$force" || fail=1
    done
    return $fail
}

cmd_mount_all() {
    local only="${1:-}" h i ok=0 fail=0
    for h in $(list_host_ids); do
        [[ -z "$only" || "$h" == "$only" ]] || continue
        if ! load_host_config "$h"; then fail=$((fail+1)); continue; fi
        for i in "${!PROJ_NAMES[@]}"; do
            select_project "${PROJ_NAMES[$i]}"
            [[ "$P_MODE" == sync ]] && continue
            if mount_selected quiet; then ok=$((ok+1)); else fail=$((fail+1)); fi
        done
    done
    msg_info "挂载完成: 成功 ${ok}, 失败 ${fail}"
    [[ $fail -eq 0 ]]
}

cmd_umount_all() {
    local force="${1:-}" h i fail=0
    for h in $(list_host_ids); do
        # conf 无效时其挂载无法枚举: 计为失败,不能报告"全部已卸载"
        load_host_config "$h" || { fail=1; continue; }
        for i in "${!PROJ_NAMES[@]}"; do
            select_project "${PROJ_NAMES[$i]}"
            umount_selected "$force" || fail=1
        done
    done
    return $fail
}

cmd_gen_md() {
    load_target "$1" || exit 1
    local f; f="$(mktemp)"
    render_instructions "$f" || { rm -f "$f"; exit 1; }
    if [[ "$TOOL_INSTR" == inject ]]; then
        # 注入型工具: 不写项目文件,打印本次会注入的内容
        msg_info "${TOOL_LABEL} 的开发说明在启动时通过参数注入,不写项目文件。内容如下:" >&2
        cat "$f"; rm -f "$f"; return 0
    fi
    local rc=0; gen_instr_file "$f" || rc=$?
    rm -f "$f"
    [[ $rc -eq 0 ]] && msg_ok "已更新 ${P_MOUNT}/${INSTR_FILE}(标记段,其余内容保留;已加入 git info/exclude)"
    [[ $rc -eq 0 || $rc -eq 3 ]] || exit 1
}

# ROBOT=yes 默认(ROBOT_APPROVAL=strict)由启动脚本钉死逐次人工确认,覆盖全局 auto:
#   Claude --permission-mode manual(2.1.332 合法值无 default;manual = 逐次询问)
#   Codex  -a on-request
#   agy    --mode accept-edits + permissions.ask=["command(*)"]
# 显式 ROBOT_APPROVAL=guarded-auto 时各端启用带真机硬门禁的半自动档(见各 adapter 与 hosts.d/README.md)。
# 透传或 AGY_EXTRA_ARGS 中始终只允许同等或更严的模式:
RC_ROBOT_CLAUDE_MODES="manual default plan"
RC_ROBOT_AGY_MODES="accept-edits plan"

# cli_arg_violation <工具 claude|codex|agy> <ROBOT yes|no> <参数...>
#   找到第一个会跳过权限、预先批准工具、关闭 hook、替换门禁/开发说明,或(ROBOT=yes)弱于人工确认的参数:
#   输出该参数并返回 0;没有返回 1。透传参数(cmd_launch)与 conf 的 AGY_EXTRA_ARGS(load_host_config)共用。
#   黑名单按 claude 2.1.332 / codex 0.177.4 / agy 1.6.0 实测参数整理,CLI 新增同类参数时须补充。
cli_arg_violation() {
    local tool="$1" robot="$2" p prev="" val; shift 2
    for p in "$@"; do
        val=""
        case "$p" in
            # 跳过权限(ROBOT=no 需要时用 -y)
            *dangerously*|--yolo|--yolo=*|*bypassPermissions*|--full-auto) val="$p" ;;
            # 预先批准工具 = 对这些工具跳过询问
            --allowedTools|--allowedTools=*|--allowed-tools|--allowed-tools=*) val="$p" ;;
            # Claude: --bare / --safe-mode 会跳过 settings 中的全部 hook(PreToolUse 门禁、sync 推送);
            # 再传 --settings(agy Go flag 也认单横线 -settings)会替换门禁所在的 settings
            --bare|--safe-mode|--settings|--settings=*) [[ "$tool" == claude || "$robot" == yes ]] && val="$p" ;;
            -settings|-settings=*) [[ "$tool" == agy && "$robot" == yes ]] && val="$p" ;;
            # Codex(clap 支持粘连短参 -anever/-sdanger-full-access/-pfoo/-cfoo=bar 与隐藏别名 --not-so-yolo):
            --ask-for-approval|--ask-for-approval=*|--sandbox|--sandbox=*|--profile|--profile=*|--config|--config=*) [[ "$tool" == codex ]] && val="$p" ;;
            -a|-a?*|-s|-s?*|-p|-p?*|-c?*) [[ "$tool" == codex ]] && val="$p" ;;
            # 自动审批类: ROBOT=no 允许(与全局默认一致),ROBOT=yes 拒绝经 -- 透传
            --approve-for-me|--not-so-yolo) [[ "$robot" == yes ]] && val="$p" ;;
            --permission-mode=*) [[ "$robot" == yes && " $RC_ROBOT_CLAUDE_MODES " != *" ${p#*=} "* ]] && val="$p" ;;
            --mode=*|-mode=*) [[ "$tool" == agy && "$robot" == yes && " $RC_ROBOT_AGY_MODES " != *" ${p#*=} "* ]] && val="$p" ;;
        esac
        case "$prev" in
            --permission-mode) [[ "$robot" == yes && " $RC_ROBOT_CLAUDE_MODES " != *" $p "* ]] && val="$prev $p" ;;
            --mode|-mode) [[ "$tool" == agy && "$robot" == yes && " $RC_ROBOT_AGY_MODES " != *" $p "* ]] && val="$prev $p" ;;
            # codex 的 -c/--config 带 key=value;claude/agy 的 -c 是 --continue,不带值
            -c|--config) [[ "$tool" == codex && "$p" == *=* ]] && val="$prev $p" ;;
        esac
        [[ -n "$val" ]] && { printf '%s' "$val"; return 0; }
        prev="$p"
    done
    return 1
}

# 启动本地 AI CLI
cmd_launch() {
    local spec="$1"; shift
    local want_skip="" a
    local -a passthru=()
    # `--` 之后的参数原样传给 CLI(如 -- --continue / -- --resume <id>),恢复会话时仍带门禁与开发说明
    while [[ $# -gt 0 ]]; do
        a="$1"; shift
        case "$a" in
            -y|--skip-permissions) want_skip=yes ;;
            --rewrite) RC_REWRITE=yes ;;
            --) passthru=("$@"); break ;;
            *) die "未知参数: $a(要传给 ${TOOL_BIN} 的参数放在 -- 之后)" ;;
        esac
    done
    command -v "$TOOL_BIN" >/dev/null 2>&1 || die "${TOOL_LABEL} (${TOOL_BIN}) 未安装或不在 PATH"
    load_target "$spec" || exit 1
    local bad_arg
    if bad_arg="$(cli_arg_violation "$TOOL_ID" "$ROBOT" "${passthru[@]}")"; then
        if [[ "$ROBOT" == yes ]]; then
            die "${HOST_ID} 为真机主机(ROBOT=yes),不允许经 -- 透传跳过权限、弱于人工确认、预先批准工具或关闭 hook 的参数: ${bad_arg}"
        fi
        die "不允许经 -- 透传跳过权限、预先批准工具、关闭 hook 或替换门禁的参数: ${bad_arg}(ROBOT=no 的主机需要跳过权限时用 -y)"
    fi
    # 会话门禁的后台心跳与远程查询都是非交互 ssh: 没有免密别名时会在终端弹密码、与 AI CLI 抢键盘
    [[ "$NEED_PASSWORD" -eq 1 ]] && die "${HOST_ID} 没有免密 ssh 别名,无法启动(先运行: ${SCRIPT_NAME} setup-ssh ${HOST_ID})"

    local skip="$SKIP_PERMISSIONS"
    if [[ "$want_skip" == yes ]]; then
        if [[ "$ROBOT" == yes ]]; then
            die "${HOST_ID} 标记为机器人主机(ROBOT=yes),拒绝 -y 跳过权限。确认该机不连执行器后在 conf 中设 ROBOT=\"no\"。"
        fi
        skip=yes
    fi

    # conf 的 REWRITE_BASH 三个工具共用: 只对支持 hook 的工具(Claude)生效;命令行显式 --rewrite 才对其他工具报错
    [[ "$REWRITE_BASH" == yes && "${TOOL_SUPPORTS_HOOKS:-no}" == yes ]] && RC_REWRITE=yes
    if [[ "${RC_REWRITE:-no}" == yes && "${TOOL_SUPPORTS_HOOKS:-no}" != yes ]]; then
        die "${TOOL_LABEL} 不支持 --rewrite(依赖 Claude Code PreToolUse hook)"
    fi
    if [[ "$P_MODE" == sync ]]; then
        [[ "${TOOL_SUPPORTS_SYNC:-no}" == yes ]] || die "${TOOL_LABEL} 不支持 sync 模式(依赖 PostToolUse hook 自动推送);请用 claude 入口或改为 sshfs"
        sync_before_open || die "同步失败,未启动"
    else
        mount_selected quiet || exit 1
    fi
    cm_enabled || msg_warn "${SSH_DEST} 未启用 ControlMaster,每条远程命令都要重新握手(${SCRIPT_NAME} cm-setup ${HOST_ID})"

    guard_session_start || die "命令门禁初始化失败,未启动(fail closed)"
    # 远程已登记会话: 立即启动心跳(用真实 ssh,不依赖会话 env)。后续任一步失败退出时,
    # 心跳发现本进程结束会注销远程登记并删除会话目录,不会留下“活跃会话”挡住其他会话的确认流程
    guard_heartbeat_start

    # 开发说明: 注入型工具经启动参数送达(G_INSTR),file 型工具写入项目文件
    G_INSTR="${G_SDIR}/instructions.md"
    render_instructions "$G_INSTR" || die "生成开发说明失败,未启动"
    local instr_note
    if [[ "$TOOL_INSTR" == inject ]]; then
        instr_legacy_cleanup
        instr_note="启动参数注入(不写项目文件)"
    else
        local grc=0; gen_instr_file "$G_INSTR" || grc=$?
        case $grc in
            0) instr_note="写入 ${INSTR_FILE} 标记段" ;;
            3) instr_note="未送达(${INSTR_FILE} 被 git 跟踪,见上方警告)" ;;
            *) die "写入开发说明失败,未启动" ;;
        esac
    fi

    TOOL_ARGS=()
    tool_build_args "$skip"
    TOOL_ARGS+=("${passthru[@]}")

    echo -e "${BOLD}在 ${P_MOUNT} 启动 ${TOOL_LABEL}${NC}"
    echo "  目标: ${HOST_ID}:${PROJECT}  ->  ${SSH_DEST}:${P_DIR}"
    echo "  模式: ${P_MODE}$([[ $P_MODE == sync ]] && echo '(本地真源,Edit/Write 后自动 rsync 推送)')"
    [[ "${RC_REWRITE:-no}" == yes ]] && echo "  Bash 改写: 未用 ssh 包裹的命令自动改写为 ssh ${SSH_DEST} \"cd ${P_DIR} && …\""
    echo "  开发说明: ${instr_note}"
    [[ "$ROBOT" == yes ]] && echo "  真机主机: 已启用命令门禁(规则 ${RC_DENY_DEFAULT} + conf DENY_REGEX_EXTRA, 审批=${ROBOT_APPROVAL})"
    echo "  命令门禁: PATH 前置 ${G_SDIR}/bin(ssh$([[ $P_MODE == sshfs ]] && echo ' / git') 包装;ssh 到任一真机主机时应用真机规则;整仓库写操作需确认,有其他 AI 会话时拒绝)"
    [[ "$skip" == yes ]] && msg_warn "已跳过权限询问"
    export PATH="${G_SDIR}/bin:${PATH}" RC_SESSION_ID="$G_SID"
    cd "$P_MOUNT"
    exec "$TOOL_BIN" "${TOOL_ARGS[@]}"
}

cmd_ssh() {
    load_target "$1" || exit 1
    local -a args=()
    [[ "$NEED_PASSWORD" -eq 1 && "$SSH_PORT" != 22 ]] && args+=(-p "$SSH_PORT")
    msg_info "进入 ${SSH_DEST}:${P_DIR}"
    exec ssh "${args[@]}" -t "$SSH_DEST" "cd $(rq "$P_DIR") && exec \$SHELL -l"
}

cmd_check() {
    local spec="${1:-}" h
    if [[ -z "$spec" ]]; then
        for h in $(list_host_ids); do ( cmd_check "$h" ) || true; echo ""; done
        return 0
    fi
    parse_target "$spec" || exit 1
    load_host_config "$TGT_HOST" || exit 1
    echo -e "${BOLD}=== 诊断: ${HOST_ID} ===${NC}"
    echo "  配置: ${CONF_DIR}/${HOST_ID}.conf   机器人主机: ${ROBOT}"
    echo "  SSH:  ${SSH_DEST}$([[ $NEED_PASSWORD -eq 1 ]] && echo '(无免密别名,需要密码)')"
    if ! command -v sshfs >/dev/null 2>&1; then msg_err "sshfs 未安装"
    elif sshfs_version_ok; then msg_ok "sshfs: $(sshfs_version) ($(command -v sshfs))"
    else warn_sshfs_version; fi
    command -v "$TOOL_BIN" >/dev/null 2>&1 && msg_ok "${TOOL_BIN}: $(command -v "$TOOL_BIN")" || msg_warn "${TOOL_BIN} 未安装"
    if cm_enabled; then msg_ok "ControlMaster: 已启用"; else msg_warn "ControlMaster: 未启用(${SCRIPT_NAME} cm-setup ${HOST_ID})"; fi

    # 一次 SSH 检查全部项目目录
    local cmd="" i
    for i in "${!PROJ_NAMES[@]}"; do
        cmd+="test -d $(rq "${PROJ_DIRS[$i]}") && echo OK_$i || echo MISS_$i; "
    done
    cmd+="command -v rsync >/dev/null && echo RSYNC_OK; "
    local out=""
    if [[ "$NEED_PASSWORD" -eq 1 ]]; then
        msg_warn "无免密别名,跳过远程目录检查"
    elif out="$(rssh "$cmd" 2>/dev/null)"; then
        msg_ok "SSH: ${SSH_DEST} 可达"
    else
        msg_err "SSH: 无法连接 ${SSH_DEST}"; out=""
    fi
    for i in "${!PROJ_NAMES[@]}"; do
        local name="${PROJ_NAMES[$i]}" dstat="?" st=0
        grep -qx "OK_$i" <<<"$out" && dstat="目录存在"
        grep -qx "MISS_$i" <<<"$out" && dstat="目录不存在"
        local ms
        if [[ "${PROJ_MODES[$i]}" == sync ]]; then
            if [[ -n "$(ls -A "${PROJ_MOUNTS[$i]}" 2>/dev/null)" ]]; then ms="sync, 本地 ${PROJ_MOUNTS[$i]}"; else ms="sync, 本地为空(先 pull)"; fi
            [[ -n "$out" ]] && ! grep -qx RSYNC_OK <<<"$out" && ms+=", 远程缺少 rsync"
        else
            mount_state "${PROJ_MOUNTS[$i]}" || st=$?
            case $st in 0) ms="已挂载" ;; 2) ms="挂载失效" ;; *) ms="未挂载" ;; esac
        fi
        local inf=""
        [[ $st -eq 0 && -f "${PROJ_MOUNTS[$i]}/${INSTR_FILE}" ]] && inf=", ${INSTR_FILE} 存在"
        printf "  %-24s %s  [%s, %s%s]\n" "${HOST_ID}:${name}" "${PROJ_DIRS[$i]}" "$dstat" "$ms" "$inf"
    done
}

# cm-setup <host>: 为该主机的 SSH 别名追加 ControlMaster 配置(标记段,可重复执行)
cmd_cm_setup() {
    parse_target "$1" || exit 1
    load_host_config "$TGT_HOST" || exit 1
    [[ -n "$USE_ALIAS" ]] || die "${HOST_ID} 没有 SSH 别名,先运行: ${SCRIPT_NAME} setup-ssh ${HOST_ID}"
    if cm_enabled; then msg_ok "${USE_ALIAS} 已启用 ControlMaster,无需修改"; return 0; fi
    local ms="# >>> remote-ai-cm ${USE_ALIAS} >>>" me="# <<< remote-ai-cm ${USE_ALIAS} <<<"
    grep -qxF "$ms" "$RC_SSH_CONFIG" 2>/dev/null && { msg_info "已有标记段,未生效请检查 ${RC_SSH_CONFIG} 中更早的 ControlMaster no"; return 0; }
    cp -p "$RC_SSH_CONFIG" "${RC_SSH_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
    # 追加在文件末尾: ssh 取首个值,已显式设置的选项不受影响,只补未设置的 Control* 项
    cat >> "$RC_SSH_CONFIG" <<EOF

${ms}
Host ${USE_ALIAS}
    ControlMaster auto
    ControlPath ~/.ssh/cm-%C
    ControlPersist 10m
    ServerAliveInterval 15
    ServerAliveCountMax 3
${me}
EOF
    cm_enabled && msg_ok "已为 ${USE_ALIAS} 启用 ControlMaster(已备份 ${RC_SSH_CONFIG})" || \
        msg_warn "已写入但未生效,可能被更早的 Host * 段设为 no"
}

setup_ssh_key() {
    parse_target "$1" || exit 1
    load_host_config "$TGT_HOST" || exit 1
    if [[ -n "$SSH_ALIAS" ]]; then
        has_ssh_host "$SSH_ALIAS" && { msg_ok "复用已有 SSH 别名 ${SSH_ALIAS}"; return 0; }
        die "SSH_ALIAS='${SSH_ALIAS}' 在 ssh 配置中不存在;请先在 ~/.ssh/config 添加,或清空 SSH_ALIAS 后重试"
    fi
    local name="remote-ai_${HOST_ID}" key="$HOME/.ssh/remote-ai_${HOST_ID}_ed25519"
    # 别名已存在不代表公钥已拷上去(上次 ssh-copy-id 可能失败): 先验证免密,不通再补拷公钥
    local alias_exists=0
    if has_ssh_host "$name"; then
        alias_exists=1
        if ssh -o BatchMode=yes -o ConnectTimeout=8 "$name" true </dev/null >/dev/null 2>&1; then
            msg_ok "别名 ${name} 已存在且免密可用"; return 0
        fi
        msg_warn "别名 ${name} 已存在但免密登录失败,重新复制公钥"
    fi
    [[ -f "$key" ]] || ssh-keygen -t ed25519 -f "$key" -N "" -q -C "remote-ai ${HOST_ID}"
    msg_info "复制公钥到 ${REMOTE_USER}@${REMOTE_HOST}(需要输入一次远程密码)"
    ssh-copy-id -i "${key}.pub" -p "$SSH_PORT" "${REMOTE_USER}@${REMOTE_HOST}" || \
        die "ssh-copy-id 失败,未写入 ssh 别名。排查后重跑 setup-ssh,或手动执行: ssh-copy-id -i ${key}.pub -p ${SSH_PORT} ${REMOTE_USER}@${REMOTE_HOST}"
    (( alias_exists )) && { msg_ok "已复制公钥,沿用已有别名 ${name}"; return 0; }
    mkdir -p "$HOME/.ssh"; touch "$RC_SSH_CONFIG"; chmod 600 "$RC_SSH_CONFIG"
    cat >> "$RC_SSH_CONFIG" <<EOF

# >>> remote-ai ${HOST_ID} >>>
Host ${name}
    HostName ${REMOTE_HOST}
    User ${REMOTE_USER}
    Port ${SSH_PORT}
    IdentityFile ${key}
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
    ControlMaster auto
    ControlPath ~/.ssh/cm-%C
    ControlPersist 10m
    ServerAliveInterval 15
    ServerAliveCountMax 3
# <<< remote-ai ${HOST_ID} <<<
EOF
    msg_ok "已添加 SSH 别名 ${name}(首次连接校验并记录主机指纹)"
}

cmd_add() {
    local host="${1:-}"
    [[ -n "$host" ]] || read -rp "主机标识(如 nvidia-57-100): " host
    [[ "$host" =~ $NAME_RE ]] || die "主机标识只能含字母、数字、点、下划线、连字符"
    mkdir -p "$CONF_DIR"
    local conf="${CONF_DIR}/${host}.conf"
    [[ -f "$conf" ]] && die "${conf} 已存在;新增项目用: ${SCRIPT_NAME} add-project ${host} <名称> <远程目录>"
    local user addr port alias pname pdir robot
    read -rp "SSH 用户名: " user
    read -rp "IP/域名: " addr
    read -rp "SSH 端口 [22]: " port; port="${port:-22}"
    local def_alias=""; has_ssh_host "$host" && def_alias="$host"
    read -rp "复用 ~/.ssh/config 中的别名 [${def_alias:-留空}]: " alias; alias="${alias:-$def_alias}"
    read -rp "首个项目名(如 atom_robot_test): " pname
    read -rp "该项目远程绝对路径: " pdir
    read -rp "是否连接真实执行器的机器人主机? (Y/n): " robot
    [[ "$robot" =~ ^[Nn]$ ]] && robot=no || robot=yes
    [[ -n "$user" && -n "$addr" && "$pname" =~ $NAME_RE && "$pdir" == /* ]] || die "输入不完整或非法"
    # 先校验再写文件: 无效 conf 留在 hosts.d 会让所有会话把全部 ssh 目标按真机处理
    [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) || die "SSH 端口非法: ${port}"
    local v
    for v in "$user" "$addr" "$alias" "$pdir"; do
        [[ "$v" != *[\"\$\`\\]* && "$v" != *$'\n'* ]] || die "输入含 \" \$ \` \\ 或换行(conf 会被 source): ${v}"
    done
    cat > "$conf" <<EOF
# 主机: ${host}  (三个工具共用;此文件会被 source,只放可信内容)
REMOTE_USER="${user}"
REMOTE_HOST="${addr}"
SSH_PORT="${port}"
SSH_ALIAS="${alias}"

# 项目: "名称=远程绝对路径",挂载到 \${REMOTE_AI_MOUNT_BASE:-~/remote}/${host}/<名称>
PROJECTS=(
  "${pname}=${pdir}"
)
DEFAULT_PROJECT="${pname}"

# yes = 连接真实执行器: 禁止跳过权限,并启用命令门禁(lib/robot-deny.regex)
ROBOT="${robot}"
SKIP_PERMISSIONS="no"
# 项目专属的额外拦截规则(ERE,匹配整条 Bash 命令)
DENY_REGEX_EXTRA=()
EOF
    msg_ok "已写入 $conf"
    load_host_config "$host" || exit 1
    [[ -n "$USE_ALIAS" ]] || msg_info "尚无免密别名,可运行: ${SCRIPT_NAME} setup-ssh ${host}"
}

# add-project <host> <name> <remote_dir>
cmd_add_project() {
    local host="${1:-}" name="${2:-}" dir="${3:-}"
    [[ -n "$host" && -n "$name" && -n "$dir" ]] || die "用法: ${SCRIPT_NAME} add-project <主机> <名称> <远程绝对路径>"
    load_host_config "$host" || exit 1
    [[ "$name" =~ $NAME_RE && "$dir" == /* ]] || die "名称或路径非法"
    printf '%s\n' "${PROJ_NAMES[@]}" | grep -qxF -- "$name" && die "项目 ${name} 已存在"
    (( ${#PROJECTS[@]} > 0 )) || [[ -z "$REMOTE_DIR" ]] || die "旧格式配置(REMOTE_DIR)请先改为 PROJECTS 数组,见 hosts.d/README.md"
    [[ "$dir" != *$'\n'* && "$dir" != *$'\r'* ]] || die "路径不能含换行"
    local pf; pf="$(projects_file "$host")"
    # 新建时权限跟随 conf;只追加一行,不改动可执行的 conf
    if [[ ! -e "$pf" ]]; then
        : > "$pf" && chmod --reference="${CONF_DIR}/${host}.conf" "$pf" || die "无法创建 ${pf}"
    fi
    printf '%s=%s\n' "$name" "$dir" >> "$pf" || die "写入 ${pf} 失败"
    load_host_config "$host" || die "追加后配置无效,请检查 ${pf}"
    msg_ok "已添加 ${host}:${name} -> ${dir}"
}

# worktree <host:base> <name> [branch] [--from <ref>]: 在远程为并行 agent 建 git worktree 并登记为新项目
# 命名规范: 目录与本地挂载统一用下划线全称 <基础目录名>_worktree_<任务名>, 远程与本地挂载 1:1 对齐
# 默认分支按现代 Git 规范使用 feature/<任务名>
cmd_worktree() {
    local spec="" name="" branch="" from_ref=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --from)
                [[ -n "${2:-}" ]] || die "--from 需要基准引用参数(如 main、HEAD)"
                from_ref="$2"; shift 2 ;;
            -*) die "未知选项: $1" ;;
            *)
                if [[ -z "$spec" ]]; then spec="$1"
                elif [[ -z "$name" ]]; then name="$1"
                elif [[ -z "$branch" ]]; then branch="$1"
                else die "多余参数: $1"
                fi
                shift ;;
        esac
    done
    [[ -n "$spec" && -n "$name" ]] || die "用法: ${SCRIPT_NAME} worktree <主机[:基础项目]> <任务名> [分支名] [--from <基准引用>]"
    [[ "$name" =~ $NAME_RE ]] || die "任务名非法: ${name}"
    [[ "$from_ref" != -* ]] || die "--from 的值不能以 - 开头: ${from_ref}"
    [[ "$branch" != -* ]] || die "分支名不能以 - 开头: ${branch}"
    load_target "$spec" || exit 1
    [[ "$NEED_PASSWORD" -eq 0 ]] || die "需要免密 SSH"
    (( ${#PROJECTS[@]} > 0 )) || [[ -z "$REMOTE_DIR" ]] || die "旧格式配置(REMOTE_DIR)请先改为 PROJECTS 数组,见 hosts.d/README.md"

    local base_name norm_name task_name proj_name wdir
    base_name="$(basename "$P_DIR")"
    norm_name="${name//-/_}"
    if [[ "$norm_name" == "${base_name}_worktree_"* ]]; then
        proj_name="$norm_name"
        task_name="${norm_name#"${base_name}"_worktree_}"
    elif [[ "$norm_name" == "worktree_"* ]]; then
        task_name="${norm_name#worktree_}"
        proj_name="${base_name}_worktree_${task_name}"
    else
        task_name="$norm_name"
        proj_name="${base_name}_worktree_${task_name}"
    fi
    [[ "$proj_name" =~ $NAME_RE && -n "$task_name" ]] || die "合成项目名非法: ${proj_name}"
    branch="${branch:-feature/${task_name}}"
    wdir="$(dirname "$P_DIR")/${proj_name}"

    # 预检: 防止创建远程目录后因本地配置冲突留下孤立 worktree
    printf '%s\n' "${PROJ_NAMES[@]}" | grep -qxF -- "$proj_name" && die "项目 ${HOST_ID}:${proj_name} 已存在"

    local pre
    pre="$(rssh "
        test -d $(rq "$P_DIR") || { echo RC_NO_BASE; exit 0; }
        git -C $(rq "$P_DIR") rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo RC_NOT_GIT; exit 0; }
        test ! -e $(rq "$wdir") || { echo RC_DIR_EXISTS; exit 0; }
        git -C $(rq "$P_DIR") show-ref --verify --quiet $(rq "refs/heads/${branch}") && echo RC_BRANCH_EXISTS || echo RC_BRANCH_NEW
        [ -n \"\$(git -C $(rq "$P_DIR") status --porcelain 2>/dev/null)\" ] && echo RC_BASE_DIRTY || true
    ")" || die "远程预检失败"

    grep -qxF RC_NO_BASE <<<"$pre" && die "基础远程目录不存在: ${P_DIR}"
    grep -qxF RC_NOT_GIT <<<"$pre" && die "基础远程目录不是 Git 仓库: ${P_DIR}"
    grep -qxF RC_DIR_EXISTS <<<"$pre" && die "目标远程目录已存在: ${wdir}"
    if grep -qxF RC_BASE_DIRTY <<<"$pre"; then
        msg_warn "基础工作区(${P_DIR})存在未提交改动,不会被带入新 worktree(基于 ${from_ref:-HEAD})"
    fi

    if grep -qxF RC_BRANCH_EXISTS <<<"$pre"; then
        [[ -z "$from_ref" ]] || die "分支 ${branch} 已存在,不能同时指定 --from ${from_ref}"
        msg_info "远程挂接已有分支 ${branch} 到 worktree: ${wdir}"
        rssh "cd $(rq "$P_DIR") && git worktree add $(rq "$wdir") $(rq "$branch")" || die "git worktree add 失败"
    else
        local base_ref="${from_ref:-HEAD}"
        msg_info "远程创建 worktree: ${wdir} (新分支 ${branch}, 基准 ${base_ref})"
        rssh "cd $(rq "$P_DIR") && git worktree add -b $(rq "$branch") $(rq "$wdir") $(rq "$base_ref")" || die "git worktree add 失败"
    fi

    cmd_add_project "$HOST_ID" "$proj_name" "$wdir"
    echo "  远程目录: ${wdir}"
    echo "  本地挂载: ${MOUNT_BASE}/${HOST_ID}/${proj_name}"
    echo "  打开会话: ${SCRIPT_NAME} open ${HOST_ID}:${proj_name}"
}

# worktree-list <host[:base]>: 列出远程仓库所有 worktree 及其本地登记/挂载状态
cmd_worktree_ls() {
    local spec="${1:-}"
    [[ -n "$spec" ]] || die "用法: ${SCRIPT_NAME} worktree-list <主机[:基础项目]>"
    load_target "$spec" || exit 1
    [[ "$NEED_PASSWORD" -eq 0 ]] || die "需要免密 SSH"

    local out
    out="$(rssh "cd $(rq "$P_DIR") && git worktree list")" || die "获取远程 git worktree list 失败"
    echo "=== ${HOST_ID}:${PROJECT} 远程 worktree ==="
    local line wt_path i reg_name mnt_st
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        wt_path="${line%%[[:space:]]*}"
        reg_name="" mnt_st="未登记"
        for ((i = 0; i < ${#PROJ_DIRS[@]}; i++)); do
            if [[ "${PROJ_DIRS[$i]}" == "$wt_path" ]]; then
                reg_name="${PROJ_NAMES[$i]}"
                if in_mount_table "${PROJ_MOUNTS[$i]}"; then
                    mnt_st="已挂载(${HOST_ID}:${reg_name})"
                else
                    mnt_st="已登记未挂载(${HOST_ID}:${reg_name})"
                fi
                break
            fi
        done
        printf '  %s   [%s]\n' "$line" "$mnt_st"
    done <<<"$out"
}

# worktree-rm <host:proj> [--force] [--delete-branch]: 安全移除远程 linked worktree、卸载挂载并清理登记
cmd_worktree_rm() {
    local spec="" force="" del_branch=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --force|-f)      force=1; shift ;;
            --delete-branch) del_branch=1; shift ;;
            -*)              die "未知选项: $1" ;;
            *)
                [[ -z "$spec" ]] || die "多余参数: $1"
                spec="$1"; shift ;;
        esac
    done
    [[ -n "$spec" ]] || die "用法: ${SCRIPT_NAME} worktree-remove <主机:worktree项目名> [--force] [--delete-branch]"
    [[ "$spec" == *:* ]] || die "安全限制: worktree-remove 必须显式指定 <主机:项目名>,避免误删默认主仓"
    load_target "$spec" || exit 1
    [[ "$NEED_PASSWORD" -eq 0 ]] || die "需要免密 SSH"
    [[ "$PROJECT" != "${DEFAULT_PROJECT:-}" ]] || die "拒绝移除默认主项目 ${HOST_ID}:${PROJECT}"

    # 校验目标确为 linked worktree(.git 为文件而非目录)并读取 common git dir 与分支名
    local info cdir branch
    info="$(rssh "
        test -d $(rq "$P_DIR") || { echo RC_MISSING; exit 0; }
        test -f $(rq "$P_DIR/.git") || { echo RC_NOT_LINKED_WT; exit 0; }
        b=\$(git -C $(rq "$P_DIR") symbolic-ref --short HEAD 2>/dev/null || true)
        c=\$(cd $(rq "$P_DIR") && cd \"\$(git rev-parse --git-common-dir)\" && pwd)
        printf 'RC_OK\t%s\t%s\n' \"\$c\" \"\$b\"
    ")" || die "远程检查 worktree 失败"

    grep -qxF RC_MISSING <<<"$info" && die "远程 worktree 目录不存在: ${P_DIR}"
    grep -qxF RC_NOT_LINKED_WT <<<"$info" && die "拒绝移除: ${P_DIR} 不是 linked git worktree(可能是主仓)"
    IFS=$'\t' read -r _ cdir branch <<<"$(grep '^RC_OK' <<<"$info" | head -n1)"
    [[ -n "$cdir" ]] || die "未能解析 git common dir"

    # 其他机器上的 AI 会话 fuser 看不到: 查远程登记,有活跃会话时拒绝(--force 只放行未提交改动,不放行这里)
    local scan busy
    scan="$(remote_session_scan)" || die "无法读取远程会话登记,已中止(fail closed)"
    busy="$(active_sessions_on "$P_DIR" "$scan")"
    [[ -z "$busy" ]] || die "远程 ${P_DIR} 上还有活跃 AI 会话,拒绝移除:
${busy}  请等这些会话退出(或确认已结束后运行 ${SCRIPT_NAME} sessions ${HOST_ID} --prune)再试"

    # 能自动清理的登记: 数据文件中的 "名称=目录" 行,或旧版本写入 conf 的单行 PROJECTS+=(…);手写在 PROJECTS=( … ) 里的不自动改
    local conf pf data_line conf_line reg_file="" reg_line=""
    conf="${CONF_DIR}/${HOST_ID}.conf" pf="$(projects_file "$HOST_ID")"
    data_line="${PROJECT}=${P_DIR}"
    conf_line="$(printf 'PROJECTS+=(%q)' "${PROJECT}=${P_DIR}")"
    if [[ -f "$pf" ]] && grep -qxF -- "$data_line" "$pf"; then reg_file="$pf" reg_line="$data_line"
    elif grep -qxF -- "$conf_line" "$conf"; then reg_file="$conf" reg_line="$conf_line"; fi

    # 先卸载本地挂载(有活跃进程时拒绝,除非 --force)
    if in_mount_table "$P_MOUNT"; then
        ( cmd_umount "${HOST_ID}:${PROJECT}" ${force:+--force} ) || die "本地挂载卸载失败,已中止移除"
    fi

    msg_info "移除远程 worktree: ${P_DIR}"
    rssh "git --git-dir=$(rq "$cdir") worktree remove ${force:+--force} $(rq "$P_DIR") && git --git-dir=$(rq "$cdir") worktree prune" \
        || die "git worktree remove 失败(若有未提交改动可加 --force)"

    if [[ -n "$reg_file" ]]; then
        remove_line_exact "$reg_file" "$reg_line" || die "清理登记失败,请手动从 ${reg_file} 删除: ${reg_line}"
        load_host_config "$HOST_ID" || msg_warn "清理后配置校验异常,请检查 ${reg_file}"
        msg_ok "已移除 worktree 并清理登记: ${HOST_ID}:${PROJECT}(${reg_file##*/})"
    else
        msg_warn "已移除远程 worktree,但 ${pf##*/} 与 ${conf##*/} 中都没有可自动清理的登记行;请手动删除 ${PROJECT} 的登记"
    fi

    if [[ -n "$del_branch" && -n "$branch" ]]; then
        if rssh "git --git-dir=$(rq "$cdir") branch -d $(rq "$branch")"; then
            msg_ok "已删除已合并分支: ${branch}"
        else
            msg_warn "分支 ${branch} 未合并或删除失败,已保留(手动清理请用 git branch -D)"
        fi
    fi
}

cmd_remove() {
    parse_target "$1" || exit 1
    local conf="${CONF_DIR}/${TGT_HOST}.conf"
    [[ -f "$conf" ]] || die "主机 ${TGT_HOST} 不存在"
    read -rp "确认删除 ${conf}?(输入 ${TGT_HOST} 确认): " c
    [[ "$c" == "$TGT_HOST" ]] || { msg_info "已取消"; return 0; }
    # 配置无效时无法得知挂载点,跳过卸载(否则 cmd_umount 直接 exit,无效配置永远删不掉)
    if ( load_host_config "$TGT_HOST" ) >/dev/null 2>&1; then
        ( cmd_umount "$TGT_HOST" ) || die "仍有挂载在使用,未删除"
    else
        msg_warn "配置无效,跳过卸载;如仍有挂载请手动 fusermount -u ${MOUNT_BASE}/${TGT_HOST}/<项目>"
    fi
    rm -f "$conf" "$(projects_file "$TGT_HOST")"
    msg_ok "已删除 ${TGT_HOST}(含项目登记 ${TGT_HOST}.projects;SSH 密钥与 ~/.ssh/config 未改动)"
}

cmd_help() {
    cat <<EOF
多主机、多项目远程 ${TOOL_LABEL} 开发工具(SSHFS 挂载 + SSH 远程执行;远程只需 sshd)

用法: ${SCRIPT_NAME} <命令> [参数]      目标写法: <主机>[:<项目>],省略项目则用 DEFAULT_PROJECT

常用:
  open <目标> [-y] [--rewrite] [-- <${TOOL_BIN} 参数>]
                                挂载或同步 + 送达开发说明 + 启动 ${TOOL_LABEL}(ROBOT=yes 主机禁止 -y)
                                恢复会话: open <目标> -- --continue / -- --resume <id>(codex: -- resume --last)
                                --rewrite: 未用 ssh 包裹的 Bash 命令自动改写为远程执行(仅 Claude)
  list                          列出全部主机/项目与挂载状态
  check [主机]                  诊断 SSH / ControlMaster / 各项目目录与挂载
  umount <主机|目标> [--force]  卸载(主机=全部项目);有进程在用时拒绝
  sessions <主机> [--prune]     列出远程登记的 AI 会话;--prune 清理心跳过期/已退出的登记

管理:
  add <主机>                    交互式新增主机
  add-project <主机> <名> <路径> 给主机追加项目目录
  worktree <目标> <任务名> [分支] [--from <引用>]
                                在远程建 git worktree(<基础>_worktree_<任务名>)并 1:1 登记挂载(默认分支 feature/<任务名>)
  worktree-list <目标>          列出远程 git worktree 及本地登记/挂载状态
  worktree-remove <主机:项目> [--force] [--delete-branch]
                                安全卸载并移除远程 linked worktree、prune 并清理配置登记
  mount <目标> | mount-all [主机] | umount-all [--force]
  sync <目标> [--dry-run|--allow-delete]  sync 模式: 单向推送本地 -> 远程;会删除远程文件时默认拒绝
  pull <目标> [--force]         sync 模式: 初次从远程拉取到本地工作区(${SRC_BASE}/<主机>/<项目>)
  status [目标]  ssh <目标>  gen-md <目标>  setup-ssh <主机>  cm-setup <主机>  remove <主机>

配置目录: ${CONF_DIR}(claude/codex/antigravity 共用)
挂载位置: ${MOUNT_BASE}/<主机>/<项目>

示例:
  ${SCRIPT_NAME} open nvidia-57-100                    # 默认项目
  ${SCRIPT_NAME} open nvidia-57-100:atom_robot_test    # 指定项目
  ${SCRIPT_NAME} worktree nvidia-57-100 human_interaction   # 并行开发用 worktree
  ${SCRIPT_NAME} check nvidia-57-100
  ${SCRIPT_NAME} umount nvidia-57-100
EOF
}

rc_main() {
    local cmd="${1:-help}"; shift || true
    local c
    for c in $TOOL_CMDS; do [[ "$cmd" == "$c" ]] && cmd=open; done
    for c in $TOOL_GEN_CMDS; do [[ "$cmd" == "$c" ]] && cmd=gen-md; done
    need() { [[ -n "${1:-}" ]] || die "${cmd} 需要目标参数,可用主机: $(list_host_ids)"; }
    case "$cmd" in
        open|o)         need "${1:-}"; cmd_launch "$@" ;;
        list|ls)        cmd_list ;;
        status|st)      cmd_status "${1:-}" ;;
        check|ck|doctor) cmd_check "${1:-}" ;;
        mount|m)        need "${1:-}"; cmd_mount "$1" ;;
        umount|u)       need "${1:-}"; cmd_umount "$1" "${2:-}" ;;
        mount-all)      cmd_mount_all "${1:-}" ;;
        umount-all)     cmd_umount_all "${1:-}" ;;
        gen-md)         need "${1:-}"; cmd_gen_md "$1" ;;
        ssh)            need "${1:-}"; cmd_ssh "$1" ;;
        add)            cmd_add "${1:-}" ;;
        add-project)    cmd_add_project "$@" ;;
        worktree|wt)                      cmd_worktree "$@" ;;
        worktree-list|worktree-ls|wt-ls)  cmd_worktree_ls "$@" ;;
        worktree-remove|worktree-rm|wt-rm) cmd_worktree_rm "$@" ;;
        sync)           need "${1:-}"; cmd_sync "$@" ;;
        pull)           need "${1:-}"; cmd_pull "$1" "${2:-}" ;;
        setup-ssh)      need "${1:-}"; setup_ssh_key "$1" ;;
        cm-setup)       need "${1:-}"; cmd_cm_setup "$1" ;;
        sessions|se)    need "${1:-}"; cmd_sessions "$@" ;;
        remove|rm)      need "${1:-}"; cmd_remove "$1" ;;
        help|-h|--help) cmd_help ;;
        *)              msg_err "未知命令: ${cmd}"; cmd_help; exit 1 ;;
    esac
}
