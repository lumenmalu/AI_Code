#!/usr/bin/env bash
#
# lib/adapters/claude.sh - Claude Code 远程开发适配器(逻辑在 ../remote-common.sh)
# 推荐通过统一入口调用: ./bin/ai_remote claude <子命令...>

# shellcheck disable=SC2034  # 下面的 TOOL_* / INSTR_* / SCRIPT_NAME 由 source 的 lib/remote-common.sh 读取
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
SCRIPT_NAME="${AI_REMOTE_SCRIPT_NAME:-$0}"

# shellcheck source=../remote-common.sh
source "${SCRIPT_DIR}/../remote-common.sh"

tool_build_args() {
    local skip="$1"
    # 门禁 / Bash 改写 / sync 推送 hook 都通过 --settings 加载,不写入任何仓库的 .claude/
    local f; f="$(write_claude_settings)" || die "生成 Claude settings 失败,拒绝启动(fail closed)"
    [[ -n "$f" ]] && TOOL_ARGS+=(--settings "$f")
    [[ -s "${G_INSTR:-}" ]] || die "开发说明缺失,拒绝启动"
    TOOL_ARGS+=(--append-system-prompt-file "$G_INSTR")
    [[ "$skip" == yes ]] && TOOL_ARGS+=(--dangerously-skip-permissions)
    # 真机主机默认(strict)钉逐次人工确认,覆盖全局 defaultMode(如 auto);
    # guarded-auto 下切 auto 但仍完整保留 PreToolUse(guard-bash.sh --ask-high-risk) + remote-guard.sh 双重门禁。
    if [[ "$ROBOT" == yes ]]; then
        [[ "${ROBOT_APPROVAL:-strict}" == guarded-auto ]] && TOOL_ARGS+=(--permission-mode auto) || TOOL_ARGS+=(--permission-mode manual)
    fi
    return 0
}

rc_main "$@"
