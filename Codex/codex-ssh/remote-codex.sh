#!/usr/bin/env bash
#
# remote-codex.sh - 多主机、多项目远程 Codex 开发入口(逻辑在 ../../lib/remote-common.sh)
#
# 用法见 ./remote-codex.sh help

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TOOL_ID="codex"
TOOL_BIN="codex"
TOOL_LABEL="Codex"
TOOL_CMDS="codex"
TOOL_GEN_CMDS="gen-agents"
INSTR_FILE="AGENTS.md"
INSTR_MARKER="remote-codex-ssh"
TOOL_INSTR="inject"          # 开发说明经 -c developer_instructions 注入,不写项目文件
SCRIPT_NAME="$0"

# shellcheck source=../../lib/remote-common.sh
source "${SCRIPT_DIR}/../../lib/remote-common.sh"

tool_build_args() {
    local skip="$1"
    # 开发说明: JSON 字符串同时是合法的 TOML 基本字符串
    command -v jq >/dev/null 2>&1 || die "注入开发说明需要 jq: sudo apt install jq"
    [[ -s "${G_INSTR:-}" ]] || die "开发说明缺失,拒绝启动"
    local instr; instr="$(jq -Rs . < "$G_INSTR")" || die "编码开发说明失败,拒绝启动"
    TOOL_ARGS+=(-c "developer_instructions=${instr}")
    if [[ "$skip" == yes ]]; then
        TOOL_ARGS+=(--dangerously-bypass-approvals-and-sandbox)
        return 0
    fi
    # SANDBOX_MODE 已在 load_host_config 校验(ROBOT=yes 禁止 danger-full-access)
    TOOL_ARGS+=(--sandbox "$SANDBOX_MODE")
    # workspace-write 默认禁网,ssh 远程执行会被挡住
    if [[ "$SANDBOX_MODE" == workspace-write && "$CODEX_NETWORK" == yes ]]; then
        TOOL_ARGS+=(-c sandbox_workspace_write.network_access=true)
    fi
    return 0
}

rc_main "$@"
