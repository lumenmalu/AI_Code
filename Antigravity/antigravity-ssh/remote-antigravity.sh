#!/usr/bin/env bash
#
# remote-antigravity.sh - 多主机远程 Antigravity (agy) 开发管理工具
#
# 通过 SSHFS 将多台远程电脑的目录挂载到本地,在本地运行 Antigravity CLI (agy) 编辑远程代码。
# 远程电脑不需要安装 Antigravity,只需要开启 SSH 服务。
# 每台远程电脑使用独立的配置文件管理,支持不同目录、不同用户、不同端口。
#
# 用法见 ./remote-antigravity.sh help

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_DIR="${SCRIPT_DIR}/hosts.d"
GEMINI_TEMPLATE="${SCRIPT_DIR}/GEMINI-template.md"
DEFAULT_MOUNT_BASE="$HOME/remote"

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

msg_ok()   { echo -e "${GREEN}[OK]${NC}     $*"; }
msg_err()  { echo -e "${RED}[ERROR]${NC}  $*"; }
msg_warn() { echo -e "${YELLOW}[WARN]${NC}  $*"; }
msg_info() { echo -e "${BLUE}[INFO]${NC}   $*"; }

check_sshfs() {
    if ! command -v sshfs &>/dev/null; then
        msg_err "sshfs 未安装"
        echo "  请运行: sudo apt install sshfs"
        echo "  安装后可能需要: sudo modprobe fuse"
        exit 1
    fi
}

check_agy() {
    if ! command -v agy &>/dev/null; then
        msg_err "agy (Antigravity CLI) 未安装或不在 PATH 中"
        echo "  请先安装 Antigravity CLI: https://antigravity.google/docs/getting-started"
        exit 1
    fi
}

ensure_conf_dir() { mkdir -p "$CONF_DIR"; }

require_alias() {
    local alias="${1:-}"
    local cmd="${2:-命令}"
    if [[ -z "$alias" ]]; then
        msg_err "${cmd} 需要主机别名"
        echo "  用法: $0 ${cmd} <别名>"
        local avail
        avail="$(list_host_aliases)"
        [[ -n "$avail" ]] && echo "  可用主机: $avail"
        exit 1
    fi
}

# 检查 ~/.ssh/config 中是否存在某个 Host 别名
has_ssh_host() {
    local host="$1"
    [[ -z "$host" ]] && return 1
    [[ -f "$HOME/.ssh/config" ]] || return 1
    grep -qE "^Host[[:space:]]+${host}([[:space:]]|$)" "$HOME/.ssh/config" 2>/dev/null
}

# 加载指定主机的配置,变量加载到当前 shell
load_host_config() {
    local alias="$1"
    local conf="${CONF_DIR}/${alias}.conf"
    if [[ ! -f "$conf" ]]; then
        msg_err "主机 '${alias}' 不存在"
        local avail
        avail="$(list_host_aliases)"
        [[ -n "$avail" ]] && echo "  可用主机: $avail"
        return 1
    fi
    # 先置默认值(可选字段)
    REMOTE_USER="" REMOTE_HOST="" REMOTE_DIR="" LOCAL_MOUNT=""
    SSH_PORT="22" SSH_ALIAS="" SKIP_PERMISSIONS="no" AGY_EXTRA_ARGS=""
    # shellcheck disable=SC1090
    source "$conf"
    local ok=1
    [[ -n "$REMOTE_USER" && -n "$REMOTE_HOST" && -n "$REMOTE_DIR" && -n "$LOCAL_MOUNT" ]] && ok=0
    if [[ $ok -ne 0 ]]; then
        msg_err "配置不完整: $conf (需要 REMOTE_USER/REMOTE_HOST/REMOTE_DIR/LOCAL_MOUNT)"
        return 1
    fi
    return 0
}

# 解析实际使用的 SSH 别名与挂载目标
# 优先级: SSH_ALIAS > 同名 Host 别名 > agy_<alias> > user@host(需密码)
# 设置全局变量: USE_ALIAS(可能为空), SSH_TARGET, NEED_PASSWORD(0/1)
resolve_ssh_target() {
    local alias="$1"
    USE_ALIAS=""
    NEED_PASSWORD=0
    if [[ -n "${SSH_ALIAS:-}" ]] && has_ssh_host "$SSH_ALIAS"; then
        USE_ALIAS="$SSH_ALIAS"
        SSH_TARGET="${SSH_ALIAS}:${REMOTE_DIR}"
    elif has_ssh_host "$alias"; then
        USE_ALIAS="$alias"
        SSH_TARGET="${alias}:${REMOTE_DIR}"
    elif has_ssh_host "agy_${alias}"; then
        USE_ALIAS="agy_${alias}"
        SSH_TARGET="agy_${alias}:${REMOTE_DIR}"
    else
        USE_ALIAS=""
        SSH_TARGET="${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_DIR}"
        NEED_PASSWORD=1
    fi
}

# 返回用于 ssh 命令的目标(别名或 user@host)
ssh_connect_target() {
    if [[ -n "${USE_ALIAS:-}" ]]; then
        echo "$USE_ALIAS"
    else
        echo "${REMOTE_USER}@${REMOTE_HOST}"
    fi
}

# 带端口的 ssh 基础参数
ssh_base_args() {
    local args=()
    if [[ -z "${USE_ALIAS:-}" && "${SSH_PORT:-22}" != "22" ]]; then
        args+=(-p "$SSH_PORT")
    fi
    args+=(-o BatchMode=yes -o ConnectTimeout=8)
    printf '%s\n' "${args[@]}"
}

# 探测 SSH 是否可用,以及远程目录是否存在
# 返回: 0=通, 1=不通, 2=目录不存在
probe_ssh() {
    local target
    target="$(ssh_connect_target)"
    local -a args=()
    mapfile -t args < <(ssh_base_args)
    if ! ssh "${args[@]}" "$target" "true" 2>/dev/null; then
        return 1
    fi
    if ! ssh "${args[@]}" "$target" "test -d '${REMOTE_DIR}'" 2>/dev/null; then
        msg_warn "SSH 通,但远程目录不存在: ${REMOTE_DIR}"
        return 2
    fi
    return 0
}

list_host_aliases() {
    ensure_conf_dir
    local a=()
    local f
    for f in "$CONF_DIR"/*.conf; do
        [[ -f "$f" ]] || continue
        a+=("$(basename "$f" .conf)")
    done
    echo "${a[*]}"
}

is_mounted() { mountpoint -q "$1" 2>/dev/null; }

# list - 列出所有主机
cmd_list() {
    ensure_conf_dir
    echo -e "${BOLD}已配置的远程主机:${NC}"
    echo ""
    local found=0
    local f
    for f in "$CONF_DIR"/*.conf; do
        [[ -f "$f" ]] || continue
        local alias status_icon
        alias="$(basename "$f" .conf)"
        found=1
        REMOTE_USER="" REMOTE_HOST="" REMOTE_DIR="" LOCAL_MOUNT=""
        SSH_PORT="22" SSH_ALIAS="" SKIP_PERMISSIONS="no" AGY_EXTRA_ARGS=""
        # shellcheck disable=SC1090
        source "$f" 2>/dev/null || true
        if [[ -n "$LOCAL_MOUNT" ]] && is_mounted "$LOCAL_MOUNT"; then
            status_icon="${GREEN}已挂载${NC}"
        else
            status_icon="${RED}未挂载${NC}"
        fi
        local ssh_info="${SSH_ALIAS:-${REMOTE_USER:-?}@${REMOTE_HOST:-?}}"
        printf "  ${CYAN}%-16s${NC}  %s:%s  [%b]\n" \
            "$alias" "$ssh_info" "${REMOTE_DIR:-?}" "$status_icon"
    done
    if [[ $found -eq 0 ]]; then
        echo "  (暂无主机配置)"
        echo ""
        echo "  添加第一台主机: ./remote-antigravity.sh add <别名>"
    fi
    echo ""
}

# add - 交互式添加主机
cmd_add() {
    ensure_conf_dir
    local alias="${1:-}"
    if [[ -z "$alias" ]]; then
        read -rp "输入主机别名(英文,如 robot1): " alias
    fi
    if [[ ! "$alias" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        msg_err "别名只能包含字母、数字、下划线和连字符"
        exit 1
    fi
    local conf="${CONF_DIR}/${alias}.conf"
    if [[ -f "$conf" ]]; then
        msg_warn "主机 '${alias}' 已存在"
        read -rp "是否覆盖? (y/N): " overwrite
        [[ "$overwrite" =~ ^[Yy]$ ]] || exit 0
    fi

    echo -e "${BOLD}=== 添加主机: ${alias} ===${NC}"
    echo ""
    local remote_user remote_host remote_dir local_mount ssh_port ssh_alias skip_perm
    read -rp "SSH 用户名: " remote_user
    read -rp "IP 地址或域名: " remote_host
    read -rp "SSH 端口 [22]: " ssh_port
    ssh_port="${ssh_port:-22}"
    read -rp "远程项目目录(绝对路径): " remote_dir
    read -rp "本地挂载点 [${DEFAULT_MOUNT_BASE}/${alias}]: " local_mount
    local_mount="${local_mount:-${DEFAULT_MOUNT_BASE}/${alias}}"

    if [[ -z "$remote_user" || -z "$remote_host" || -z "$remote_dir" ]]; then
        msg_err "SSH 用户名、IP/域名、远程项目目录不能为空"
        exit 1
    fi

    echo ""
    echo "复用已有 SSH 别名(可选):"
    echo "  若该机器已用 claude-ssh / codex-ssh 或其他方式配过免密,填写其 SSH 别名可直接复用(免重新配密钥)。"
    echo "  例: ~/.ssh/config 里的 10.17.18.33 / nvidia-57-100 。留空则本工具会单独生成 agy_${alias} 别名。"
    # 若 ~/.ssh/config 已有同名 Host,默认建议复用
    local default_alias=""
    if has_ssh_host "$alias"; then
        default_alias="$alias"
        echo "  检测到 ~/.ssh/config 已有 Host ${alias},建议直接复用。"
    fi
    read -rp "复用的 SSH 别名[${default_alias:-留空跳过}]: " ssh_alias
    ssh_alias="${ssh_alias:-$default_alias}"

    echo ""
    echo "启动 Antigravity (agy) 时的权限模式:"
    echo "  1) 询问模式(默认,agy 执行命令前会询问,更安全)"
    echo "  2) 跳过权限(--dangerously-skip-permissions,不再询问,适合受信任的局域网机器)"
    read -rp "选择 [1]: " skip_choice
    case "${skip_choice:-1}" in
        2) skip_perm="yes" ;;
        *) skip_perm="no" ;;
    esac

    cat > "$conf" <<EOF
# 主机配置: ${alias}
# 由 remote-antigravity.sh add 生成,可手动编辑

REMOTE_USER="${remote_user}"
REMOTE_HOST="${remote_host}"
SSH_PORT="${ssh_port}"
REMOTE_DIR="${remote_dir}"
LOCAL_MOUNT="${local_mount}"
SSH_ALIAS="${ssh_alias}"
SKIP_PERMISSIONS="${skip_perm}"
# 可选: 传递给 agy 的额外参数,如 "--model ... --effort high"
AGY_EXTRA_ARGS=""
EOF

    echo ""
    msg_ok "配置已保存: $conf"
    echo ""

    # 若复用了已有别名且该别名已存在,则无需再配密钥
    if [[ -n "$ssh_alias" ]] && has_ssh_host "$ssh_alias"; then
        msg_ok "检测到 SSH 别名 '${ssh_alias}' 已存在,直接复用,无需配置免密"
    else
        read -rp "是否现在设置 SSH 免密登录? (y/N): " setup_ssh
        if [[ "$setup_ssh" =~ ^[Yy]$ ]]; then
            setup_ssh_key "$alias"
        fi
    fi
    echo ""
    echo "下一步(推荐一键):"
    echo "  ./remote-antigravity.sh open ${alias}"
    echo ""
    echo "或分步:"
    echo "  挂载:     ./remote-antigravity.sh mount ${alias}"
    echo "  生成说明: ./remote-antigravity.sh gen-gemini-md ${alias}"
    echo "  启动:     ./remote-antigravity.sh agy ${alias}"
    echo "  检查:     ./remote-antigravity.sh check ${alias}"
}

# setup-ssh - 为指定主机配置 SSH 密钥认证
setup_ssh_key() {
    local alias="$1"
    load_host_config "$alias" || return 1

    # 情况1: 复用已有别名
    if [[ -n "$SSH_ALIAS" ]]; then
        if has_ssh_host "$SSH_ALIAS"; then
            msg_ok "SSH 别名 '${SSH_ALIAS}' 已存在,直接复用"
            return 0
        else
            msg_err "配置中 SSH_ALIAS='${SSH_ALIAS}',但 ~/.ssh/config 未找到该别名"
            echo "  请先创建该别名(二选一):"
            echo "    1) 在 ~/.ssh/config 中添加 Host ${SSH_ALIAS}(Antigravity / Claude / Codex 填同一个别名,免密只配一次)"
            echo "    2) 或清空 ${CONF_DIR}/${alias}.conf 中的 SSH_ALIAS,再运行:"
            echo "         ./remote-antigravity.sh setup-ssh ${alias}"
            echo "       本工具将独立生成 agy_${alias} 别名"
            return 1
        fi
    fi

    # 情况2: 本工具单独生成 agy_<alias> 别名
    local host_name="agy_${alias}"
    local key_file="$HOME/.ssh/agy_${alias}_key"
    if has_ssh_host "$host_name"; then
        msg_info "SSH 别名 '${host_name}' 已存在,跳过"
        return 0
    fi
    if [[ ! -f "$key_file" ]]; then
        msg_info "生成 SSH 密钥: $key_file"
        ssh-keygen -t ed25519 -f "$key_file" -N "" -q
        msg_ok "密钥已生成"
    else
        msg_info "密钥已存在: $key_file"
    fi
    echo ""
    msg_info "复制公钥到 ${REMOTE_USER}@${REMOTE_HOST} (需要输入一次远程密码)"
    ssh-copy-id -i "${key_file}.pub" -p "${SSH_PORT}" "${REMOTE_USER}@${REMOTE_HOST}" || {
        msg_warn "ssh-copy-id 失败,请手动执行:"
        echo "  ssh-copy-id -i ${key_file}.pub -p ${SSH_PORT} ${REMOTE_USER}@${REMOTE_HOST}"
    }

    local ssh_config="$HOME/.ssh/config"
    local marker="# >>> agy-${alias} >>>"
    local marker_end="# <<< agy-${alias} <<<"
    mkdir -p "$HOME/.ssh"
    touch "$ssh_config"
    if ! grep -qF "$marker" "$ssh_config" 2>/dev/null; then
        msg_info "更新 ~/.ssh/config (添加别名 ${host_name})"
        cat >> "$ssh_config" <<EOF

${marker}
Host ${host_name}
    HostName ${REMOTE_HOST}
    User ${REMOTE_USER}
    Port ${SSH_PORT}
    IdentityFile ${key_file}
    StrictHostKeyChecking no
${marker_end}
EOF
        msg_ok "SSH 配置已更新,挂载与远程命令将使用别名 '${host_name}'"
    else
        msg_info "SSH config 中已有 ${host_name} 的配置"
    fi
}

# mount - 挂载指定主机
cmd_mount() {
    local alias="$1"
    local quiet="${2:-}"
    load_host_config "$alias" || exit 1
    check_sshfs
    mkdir -p "$LOCAL_MOUNT"
    if is_mounted "$LOCAL_MOUNT"; then
        [[ "$quiet" != "quiet" ]] && msg_info "${alias} 已挂载在 $LOCAL_MOUNT"
        return 0
    fi

    resolve_ssh_target "$alias"

    # 挂载前先探测连通性,失败时给出清晰原因
    local probe_rc=0
    probe_ssh || probe_rc=$?
    if [[ $probe_rc -eq 1 ]]; then
        msg_err "无法 SSH 连接到 $(ssh_connect_target)"
        echo "  1. 确认远程开机且网络可达: ping ${REMOTE_HOST}"
        echo "  2. 测试: ssh $(ssh_connect_target)"
        echo "  3. 免密: ./remote-antigravity.sh setup-ssh ${alias}"
        exit 1
    elif [[ $probe_rc -eq 2 ]]; then
        msg_err "远程目录不存在: ${REMOTE_DIR}"
        echo "  请先在远程创建该目录,或修改 ${CONF_DIR}/${alias}.conf 中的 REMOTE_DIR"
        exit 1
    fi

    [[ "$quiet" != "quiet" ]] && msg_info "正在挂载 -> $LOCAL_MOUNT"
    [[ "$quiet" != "quiet" ]] && msg_info "SSH 目标: $SSH_TARGET"

    local mount_opts=(
        -o reconnect
        -o ServerAliveInterval=15
        -o ServerAliveCountMax=3
        -o follow_symlinks
        -o cache=yes
        -o kernel_cache
        -o compression=yes
        -o noatime
        -o idmap=user
    )
    if [[ "$NEED_PASSWORD" -eq 1 ]]; then
        [[ "$SSH_PORT" != "22" ]] && mount_opts+=(-o "ssh_command=ssh -p ${SSH_PORT}")
        echo "  (未检测到 SSH 免密别名,可能需要输入密码;建议运行: ./remote-antigravity.sh setup-ssh ${alias})"
    else
        [[ "$quiet" != "quiet" ]] && msg_info "使用 SSH 别名 '${USE_ALIAS}' 免密连接"
    fi

    if ! sshfs "$SSH_TARGET" "$LOCAL_MOUNT" "${mount_opts[@]}" 2>&1 | sed 's/^/  /'; then
        :
    fi

    if is_mounted "$LOCAL_MOUNT"; then
        echo ""
        msg_ok "挂载成功: ${alias}"
        echo "  远程: ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_DIR}"
        echo "  本地: $LOCAL_MOUNT"
        echo "  SSH 别名: ${USE_ALIAS:-（无,使用密码）}"
        if [[ "$quiet" != "quiet" ]]; then
            echo ""
            echo "  一键启动: ./remote-antigravity.sh open ${alias}"
            echo "  或分步:   ./remote-antigravity.sh gen-gemini-md ${alias} && ./remote-antigravity.sh agy ${alias}"
        fi
    else
        msg_err "挂载失败,请检查:"
        echo "  1. 远程电脑是否开机且 SSH 服务正常"
        echo "  2. 用户名、IP、端口是否正确"
        echo "  3. 远程目录 ${REMOTE_DIR} 是否存在"
        echo "  4. 是否已设置免密(./remote-antigravity.sh setup-ssh ${alias})"
        echo "  5. 测试连接: ssh $(ssh_connect_target)"
        echo "  6. 诊断: ./remote-antigravity.sh check ${alias}"
        exit 1
    fi
}

# umount - 卸载指定主机
cmd_umount() {
    local alias="$1"
    load_host_config "$alias" || exit 1
    if ! is_mounted "$LOCAL_MOUNT"; then
        msg_info "${alias} 未挂载"
        return 0
    fi
    msg_info "正在卸载 ${alias} ($LOCAL_MOUNT) ..."
    fusermount -u "$LOCAL_MOUNT" 2>/dev/null || fusermount -uz "$LOCAL_MOUNT"
    msg_ok "已卸载 ${alias}"
}

# 确保已挂载;未挂载则自动挂载
ensure_mounted() {
    local alias="$1"
    load_host_config "$alias" || return 1
    if is_mounted "$LOCAL_MOUNT"; then
        return 0
    fi
    msg_info "${alias} 未挂载,自动挂载中..."
    cmd_mount "$alias" quiet
}

# 确保 GEMINI.md 中包含远程开发标记段(缺失则静默生成)
ensure_gemini_md() {
    local alias="$1"
    load_host_config "$alias" || return 1
    if [[ -f "${LOCAL_MOUNT}/GEMINI.md" ]] && \
       grep -qF "<!-- >>> remote-antigravity-ssh >>>" "${LOCAL_MOUNT}/GEMINI.md" 2>/dev/null; then
        return 0
    fi
    msg_info "未检测到远程开发说明,自动生成 GEMINI.md ..."
    cmd_gen_gemini_md "$alias" quiet
}

# agy - 在挂载目录启动 Antigravity CLI (未挂载则自动挂载)
cmd_agy() {
    local alias="$1"
    local skip="${2:-}"
    check_agy
    ensure_mounted "$alias" || exit 1
    load_host_config "$alias" || exit 1
    ensure_gemini_md "$alias" || true

    local skip_perm="$SKIP_PERMISSIONS"
    [[ "$skip" == "-y" || "$skip" == "--skip-permissions" ]] && skip_perm="yes"

    resolve_ssh_target "$alias"
    echo -e "${BOLD}在 $LOCAL_MOUNT 启动 Antigravity (agy)${NC}"
    echo "  远程: ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_DIR}"
    echo "  SSH:  $(ssh_connect_target)"

    local -a agy_args=()
    if [[ "$skip_perm" == "yes" ]]; then
        msg_warn "启用 --dangerously-skip-permissions,Antigravity 将不再询问命令执行权限"
        agy_args+=(--dangerously-skip-permissions)
    fi
    if [[ -n "${AGY_EXTRA_ARGS:-}" ]]; then
        # shellcheck disable=SC2206
        local -a extra=(${AGY_EXTRA_ARGS})
        agy_args+=("${extra[@]}")
    fi

    cd "$LOCAL_MOUNT"
    exec agy "${agy_args[@]}"
}

# open - 一键: 挂载 + 生成说明 + 启动 Antigravity
cmd_open() {
    local alias="$1"
    local skip="${2:-}"
    require_alias "$alias" "open"
    check_agy
    cmd_mount "$alias" quiet
    ensure_gemini_md "$alias"
    cmd_agy "$alias" "$skip"
}

# ssh - 进入远程项目目录的交互 shell
cmd_ssh() {
    local alias="$1"
    require_alias "$alias" "ssh"
    load_host_config "$alias" || exit 1
    resolve_ssh_target "$alias"
    local target
    target="$(ssh_connect_target)"
    msg_info "进入远程: ${target}:${REMOTE_DIR}"
    local -a extra=()
    if [[ -z "${USE_ALIAS:-}" && "${SSH_PORT:-22}" != "22" ]]; then
        extra+=(-p "$SSH_PORT")
    fi
    exec ssh "${extra[@]}" -t "$target" "cd '${REMOTE_DIR}' && exec \$SHELL -l"
}

# check/doctor - 诊断连通性、目录、挂载、指令文件
cmd_check() {
    local alias="${1:-}"
    ensure_conf_dir
    if [[ -z "$alias" ]]; then
        local a
        for a in $(list_host_aliases); do
            cmd_check "$a"
            echo ""
        done
        return 0
    fi

    load_host_config "$alias" || exit 1
    resolve_ssh_target "$alias"
    local target
    target="$(ssh_connect_target)"

    echo -e "${BOLD}=== 诊断: ${alias} ===${NC}"
    echo "  配置: ${CONF_DIR}/${alias}.conf"
    echo "  远程: ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_DIR} (端口 ${SSH_PORT})"
    echo "  本地: $LOCAL_MOUNT"
    echo "  SSH 别名: ${USE_ALIAS:-（无,将使用密码）}"
    echo "  跳过权限: ${SKIP_PERMISSIONS}"
    [[ -n "${AGY_EXTRA_ARGS:-}" ]] && echo "  额外参数: ${AGY_EXTRA_ARGS}"
    echo ""

    # 1. sshfs
    if command -v sshfs &>/dev/null; then
        msg_ok "sshfs: $(sshfs --version 2>&1 | head -1)"
    else
        msg_err "sshfs: 未安装"
    fi

    # 2. agy
    if command -v agy &>/dev/null; then
        msg_ok "agy: $(command -v agy)"
    else
        msg_warn "agy: 未安装或不在 PATH"
    fi

    # 3. SSH 连通
    local probe_rc=0
    set +e
    probe_ssh
    probe_rc=$?
    set -e
    case $probe_rc in
        0) msg_ok "SSH: ${target} 可达,远程目录存在" ;;
        1) msg_err "SSH: 无法连接 ${target}" ;;
        2) msg_err "SSH: 已连接,但目录不存在 ${REMOTE_DIR}" ;;
    esac

    # 4. 挂载
    if is_mounted "$LOCAL_MOUNT"; then
        msg_ok "挂载: 已挂载 -> $LOCAL_MOUNT"
        if [[ -f "${LOCAL_MOUNT}/GEMINI.md" ]] && \
           grep -qF "<!-- >>> remote-antigravity-ssh >>>" "${LOCAL_MOUNT}/GEMINI.md" 2>/dev/null; then
            msg_ok "指令文件: GEMINI.md (含远程开发标记段)"
        elif [[ -f "${LOCAL_MOUNT}/GEMINI.md" ]]; then
            msg_warn "指令文件: GEMINI.md 存在但缺少远程开发标记段 (运行 gen-gemini-md 或 open)"
        else
            msg_warn "指令文件: 缺少 GEMINI.md (运行 gen-gemini-md 或 open)"
        fi
        echo "  挂载点内容(前 15 项):"
        ls "$LOCAL_MOUNT" 2>/dev/null | head -15 | sed 's/^/    /' || true
    else
        msg_warn "挂载: 未挂载"
    fi
}

# status - 查看状态(单个或全部)
cmd_status() {
    ensure_conf_dir
    local alias="${1:-}"
    if [[ -n "$alias" ]]; then
        load_host_config "$alias" || exit 1
        resolve_ssh_target "$alias"
        echo -e "${BOLD}=== ${alias} ===${NC}"
        echo "  远程: ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_DIR} (端口 ${SSH_PORT})"
        echo "  本地: $LOCAL_MOUNT"
        echo "  SSH 别名: ${USE_ALIAS:-（无,将使用密码）}"
        echo "  跳过权限: ${SKIP_PERMISSIONS}"
        if is_mounted "$LOCAL_MOUNT"; then
            msg_ok "挂载状态: 已挂载"
            echo "  内容:"
            ls "$LOCAL_MOUNT" 2>/dev/null | head -20 | sed 's/^/    /'
        else
            msg_warn "挂载状态: 未挂载"
        fi
        return 0
    fi
    cmd_list
}

# 标记段管理:在 file 中幂等更新一段由 marker 包裹的内容。
# 标记段之外的用户内容原样保留,绝不覆盖。
# 用法: update_marked_section <file> <marker_start> <marker_end> <content_file>
update_marked_section() {
    local file="$1" ms="$2" me="$3" cf="$4"
    local tmp
    tmp=$(mktemp)
    if [[ -f "$file" ]]; then
        # 去掉旧标记段(含两行 marker),保留其余内容
        awk -v ms="$ms" -v me="$me" '
            BEGIN { in_sec = 0 }
            $0 == ms { in_sec = 1; next }
            $0 == me { in_sec = 0; next }
            in_sec { next }
            { print }
        ' "$file" > "$tmp"
    fi
    {
        if [[ -s "$tmp" ]]; then
            cat "$tmp"
            echo ""
        fi
        echo "$ms"
        cat "$cf"
        echo ""
        echo "$me"
    } > "$file"
    rm -f "$tmp"
}

# gen-gemini-md - 生成远程开发说明(标记段写入 GEMINI.md,保留用户原有内容)
cmd_gen_gemini_md() {
    local alias="$1"
    local quiet="${2:-}"
    load_host_config "$alias" || exit 1
    if ! is_mounted "$LOCAL_MOUNT"; then
        msg_err "${alias} 未挂载,请先挂载: ./remote-antigravity.sh mount ${alias}"
        exit 1
    fi
    resolve_ssh_target "$alias"
    local ssh_name
    ssh_name="$(ssh_connect_target)"

    if [[ ! -f "$GEMINI_TEMPLATE" ]]; then
        msg_err "模板文件不存在: $GEMINI_TEMPLATE"
        exit 1
    fi

    # 渲染模板到临时文件
    local rendered
    rendered=$(mktemp)
    sed \
        -e "s|{{ALIAS}}|${ssh_name}|g" \
        -e "s|{{REMOTE_HOST}}|${REMOTE_HOST}|g" \
        -e "s|{{REMOTE_USER}}|${REMOTE_USER}|g" \
        -e "s|{{SSH_PORT}}|${SSH_PORT}|g" \
        -e "s|{{REMOTE_DIR}}|${REMOTE_DIR}|g" \
        -e "s|{{LOCAL_MOUNT}}|${LOCAL_MOUNT}|g" \
        "$GEMINI_TEMPLATE" > "$rendered"

    # 标记段写入 GEMINI.md (Antigravity 自动加载,保留用户原有内容,与 CLAUDE.local.md / AGENTS.md 互不干扰)
    local target="${LOCAL_MOUNT}/GEMINI.md"
    local ms="<!-- >>> remote-antigravity-ssh >>>"
    local me="<!-- <<< remote-antigravity-ssh <<<"
    update_marked_section "$target" "$ms" "$me" "$rendered"
    rm -f "$rendered"

    msg_ok "已更新: $target"
    if [[ "$quiet" != "quiet" ]]; then
        echo "  -> 标记段方式,保留你在 GEMINI.md 中的其他内容(绝不覆盖)"
        echo "  -> Antigravity (agy) 自动加载 GEMINI.md,与 CLAUDE.local.md / AGENTS.md 共存互不干扰"
        echo "  -> 重复运行只更新标记段,安全幂等"
        echo "  -> 提示: 若不想把本文件提交到项目 git,可将 GEMINI.md 加入 .git/info/exclude 或 .gitignore"
        echo "  -> SSH 别名: ${ssh_name}"
    else
        echo "  -> SSH 别名: ${ssh_name}"
    fi
}

# remove - 删除主机配置
cmd_remove() {
    local alias="$1"
    local conf="${CONF_DIR}/${alias}.conf"
    if [[ ! -f "$conf" ]]; then
        msg_err "主机 '${alias}' 不存在"
        return 1
    fi
    msg_warn "即将删除配置: $conf"
    read -rp "确认删除? (输入 ${alias} 确认): " confirm
    if [[ "$confirm" != "$alias" ]]; then
        msg_info "已取消"
        return 0
    fi
    # 若已挂载先卸载
    if load_host_config "$alias" 2>/dev/null && is_mounted "$LOCAL_MOUNT"; then
        msg_info "检测到已挂载,先卸载..."
        fusermount -u "$LOCAL_MOUNT" 2>/dev/null || fusermount -uz "$LOCAL_MOUNT" || true
    fi
    rm -f "$conf"
    msg_ok "已删除 ${alias}"
    echo "  (SSH 密钥与 ~/.ssh/config 中的别名未删除,如需清理请手动处理)"
}

# mount-all - 挂载所有主机
cmd_mount_all() {
    local aliases
    aliases="$(list_host_aliases)"
    [[ -z "$aliases" ]] && { msg_warn "暂无主机配置"; return 0; }
    local ok=0 fail=0
    for a in $aliases; do
        if cmd_mount "$a"; then ok=$((ok+1)); else fail=$((fail+1)); fi
    done
    msg_info "完成: 成功 ${ok},失败 ${fail}"
}

# umount-all - 卸载所有主机
cmd_umount_all() {
    local aliases
    aliases="$(list_host_aliases)"
    [[ -z "$aliases" ]] && { msg_warn "暂无主机配置"; return 0; }
    for a in $aliases; do
        cmd_umount "$a"
    done
}

# help - 使用说明
cmd_help() {
    cat <<EOF
多主机远程 Antigravity (agy) 开发管理工具

通过 SSHFS 把多台远程电脑的目录挂载到本地,在本地运行 Antigravity CLI (agy) 编辑远程代码。
远程电脑无需安装 Antigravity,只需开启 SSH 服务。

用法: $0 <命令> [参数]

常用:
  open <别名> [-y]        一键: 挂载 + 生成 GEMINI.md + 启动 Antigravity
  check [别名]            诊断 SSH/目录/挂载/指令文件(不指定则全部)
  list                    列出所有已配置主机

命令:
  list                    列出所有已配置主机
  add <别名>              交互式添加新主机
  mount <别名>            挂载指定主机的远程目录
  umount <别名>           卸载指定主机
  open <别名> [-y]        一键挂载并启动 Antigravity (-y 跳过权限询问)
  agy <别名> [-y]         启动 Antigravity (未挂载则自动挂载;-y 跳过权限)
  ssh <别名>              进入远程项目目录的交互 shell
  status [别名]           查看状态(不指定则查看全部)
  check [别名]            诊断连通性与配置
  gen-gemini-md <别名>    生成 GEMINI.md (远程命令执行说明,标记段幂等更新)
  remove <别名>           删除主机配置
  setup-ssh <别名>        设置 SSH 密钥免密登录
  mount-all               挂载所有主机
  umount-all              卸载所有主机
  help                    显示本帮助

缩写: list=ls, mount=m, umount=u, open=o, agy=a/antigravity/c, status=st, check=ck/doctor, remove=rm

配置文件目录: ${CONF_DIR}
每个主机一个 .conf 文件,文件名即主机别名。

示例:
  $0 open nvidia-57-100           # 编辑 192.168.57.100 上的 atom_robot_test
  $0 open nvidia-57-100 -y        # 同上,跳过权限询问(更流畅)
  $0 check nvidia-57-100          # 诊断 SSH/目录/挂载
  $0 umount nvidia-57-100         # 用完后卸载
  $0 open 10.17.18.33             # 一键编辑 10.17.18.33 上的 atom_robot_test
  $0 ssh nvidia-57-100            # 远程进入项目目录
  $0 status                       # 查看所有主机状态
EOF
}

# 主入口
case "${1:-}" in
    list|ls)              cmd_list ;;
    add)                  cmd_add "${2:-}" ;;
    mount|m)
        require_alias "${2:-}" "mount"
        cmd_mount "${2}"
        ;;
    umount|u)
        require_alias "${2:-}" "umount"
        cmd_umount "${2}"
        ;;
    open|o)
        require_alias "${2:-}" "open"
        cmd_open "${2}" "${3:-}"
        ;;
    agy|antigravity|a|c)
        require_alias "${2:-}" "agy"
        cmd_agy "${2}" "${3:-}"
        ;;
    ssh)
        require_alias "${2:-}" "ssh"
        cmd_ssh "${2}"
        ;;
    status|st)            cmd_status "${2:-}" ;;
    check|ck|doctor)      cmd_check "${2:-}" ;;
    gen-gemini-md)
        require_alias "${2:-}" "gen-gemini-md"
        cmd_gen_gemini_md "${2}"
        ;;
    remove|rm)
        require_alias "${2:-}" "remove"
        cmd_remove "${2}"
        ;;
    setup-ssh)
        require_alias "${2:-}" "setup-ssh"
        setup_ssh_key "${2}"
        ;;
    mount-all)            cmd_mount_all ;;
    umount-all)           cmd_umount_all ;;
    help|--help|-h|"")    cmd_help ;;
    *)                    msg_err "未知命令: ${1}"; echo ""; cmd_help; exit 1 ;;
esac
