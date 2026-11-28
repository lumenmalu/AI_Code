#!/usr/bin/env bash
#
# remote-antigravity.sh - 多主机、多项目远程 Antigravity (agy) 开发入口(逻辑在 ../../lib/remote-common.sh)
#
# 用法见 ./remote-antigravity.sh help

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TOOL_ID="agy"
TOOL_BIN="agy"
TOOL_LABEL="Antigravity (agy)"
TOOL_CMDS="agy antigravity a c"
TOOL_GEN_CMDS="gen-gemini-md"
INSTR_FILE="GEMINI.md"
INSTR_MARKER="remote-antigravity-ssh"
TOOL_INSTR="file"            # agy 没有注入参数: 写入 GEMINI.md 标记段(被 git 跟踪时不写)
SCRIPT_NAME="$0"

# shellcheck source=../../lib/remote-common.sh
source "${SCRIPT_DIR}/../../lib/remote-common.sh"

tool_build_args() {
    local skip="$1"
    [[ "$skip" == yes ]] && TOOL_ARGS+=(--dangerously-skip-permissions)
    # AGY_EXTRA_ARGS 已在 load_host_config 校验(ROBOT=yes 禁止跳过权限参数)
    if [[ -n "${AGY_EXTRA_ARGS:-}" ]]; then
        local -a extra
        read -r -a extra <<<"$AGY_EXTRA_ARGS"
        TOOL_ARGS+=("${extra[@]}")
    fi
    return 0
}

rc_main "$@"
