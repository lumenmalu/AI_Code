#!/usr/bin/env bash
#
# lib/adapters/codex.sh - OpenAI Codex 远程开发适配器(逻辑在 ../remote-common.sh)
# 推荐通过统一入口调用: ./bin/ai_remote codex <子命令...>

# shellcheck disable=SC2034  # 下面的 TOOL_* / INSTR_* / SCRIPT_NAME 由 source 的 lib/remote-common.sh 读取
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
SCRIPT_NAME="${AI_REMOTE_SCRIPT_NAME:-$0}"

# shellcheck source=../remote-common.sh
source "${SCRIPT_DIR}/../remote-common.sh"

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
    # codex-cli 0.177.4 实测: -a 仅接受 on-request/never(无 on-failure),
    # 且 --approve-for-me 与 --sandbox / -a 互斥(自动采用 workspace-write 沙箱并经自动审查)。
    if [[ "$ROBOT" == yes && "${ROBOT_APPROVAL:-strict}" == guarded-auto && "$SANDBOX_MODE" == workspace-write ]]; then
        TOOL_ARGS+=(--approve-for-me)
    else
        TOOL_ARGS+=(--sandbox "$SANDBOX_MODE")
        [[ "$ROBOT" == yes ]] && TOOL_ARGS+=(-a on-request)
    fi
    # workspace-write 默认禁网,ssh 远程执行会被挡住
    if [[ "$SANDBOX_MODE" == workspace-write && "$CODEX_NETWORK" == yes ]]; then
        TOOL_ARGS+=(-c sandbox_workspace_write.network_access=true)
    fi
    return 0
}

rc_main "$@"
