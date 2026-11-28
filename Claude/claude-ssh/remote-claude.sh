#!/usr/bin/env bash
#
# remote-claude.sh - 多主机、多项目远程 Claude Code 开发入口(逻辑在 ../../lib/remote-common.sh)
#
# 用法见 ./remote-claude.sh help

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TOOL_ID="claude"
TOOL_BIN="claude"
TOOL_LABEL="Claude Code"
TOOL_CMDS="claude c"
TOOL_GEN_CMDS="gen-claude-md"
INSTR_FILE="CLAUDE.local.md"
INSTR_MARKER="remote-claude-ssh"
TOOL_INSTR="inject"          # 开发说明经 --append-system-prompt-file 注入,不写项目文件
TOOL_SUPPORTS_SYNC="yes"     # 支持 sync 模式(PostToolUse 自动推送)
TOOL_SUPPORTS_HOOKS="yes"    # 支持 --rewrite / PreToolUse 命令门禁
SCRIPT_NAME="$0"

# shellcheck source=../../lib/remote-common.sh
source "${SCRIPT_DIR}/../../lib/remote-common.sh"

tool_build_args() {
    local skip="$1"
    # 门禁 / Bash 改写 / sync 推送 hook 都通过 --settings 加载,不写入任何仓库的 .claude/
    local f; f="$(write_claude_settings)" || die "生成 Claude settings 失败,拒绝启动(fail closed)"
    [[ -n "$f" ]] && TOOL_ARGS+=(--settings "$f")
    [[ -s "${G_INSTR:-}" ]] || die "开发说明缺失,拒绝启动"
    TOOL_ARGS+=(--append-system-prompt-file "$G_INSTR")
    [[ "$skip" == yes ]] && TOOL_ARGS+=(--dangerously-skip-permissions)
    return 0
}

rc_main "$@"
