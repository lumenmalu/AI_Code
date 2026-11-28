#!/usr/bin/env bash
#
# lib/adapters/antigravity.sh - Antigravity (agy) 远程开发适配器(逻辑在 ../remote-common.sh)
# 推荐通过统一入口调用: ./bin/ai_remote agy <子命令...>

# shellcheck disable=SC2034  # 下面的 TOOL_* / INSTR_* / SCRIPT_NAME 由 source 的 lib/remote-common.sh 读取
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
SCRIPT_NAME="${AI_REMOTE_SCRIPT_NAME:-$0}"

# shellcheck source=../remote-common.sh
source "${SCRIPT_DIR}/../remote-common.sh"

tool_build_args() {
    local skip="$1"
    [[ "$skip" == yes ]] && TOOL_ARGS+=(--dangerously-skip-permissions)
    # 真机主机钉 accept-edits(agy 没有逐次确认全部操作的模式,命令仍询问),覆盖全局 agentMode;
    # 放在 AGY_EXTRA_ARGS 与透传参数之前,后者只能是同等或更严的 plan(见 cli_arg_violation)
    if [[ "$ROBOT" == yes ]]; then
        TOOL_ARGS+=(--mode accept-edits)
        # 每条命令都询问: 会话专用 settings 注入 permissions.ask=command(*)(agy 1.5.19: ask 规则每次都要确认,
        # Auto 模式下也生效)。--settings 对 permissions 是覆盖还是合并未见文档,所以把全局已有的 allow/deny/ask
        # 一并带上,两种语义下都不丢规则。全局 settings 读不了或不是 JSON 对象时拒绝启动(fail closed)。
        local f="${G_SDIR:?}/agy-settings.json" user="${REMOTE_AI_AGY_SETTINGS:-$HOME/.gemini/antigravity-cli/settings.json}"
        command -v jq >/dev/null 2>&1 || die "注入 agy 命令询问规则需要 jq: sudo apt install jq"
        if [[ -e "$user" ]]; then
            jq -e 'type == "object"' "$user" >/dev/null 2>&1 || die "agy 全局 settings 不是合法 JSON 对象: ${user},拒绝启动(fail closed)"
        else
            user=/dev/null
        fi
        jq -n --slurpfile u <(if [[ "$user" == /dev/null ]]; then echo '{}'; else cat "$user"; fi) '
            ($u[0].permissions // {}) as $p
            | {permissions: {allow: ($p.allow // []), deny: ($p.deny // []),
                             ask: (($p.ask // []) + ["command(*)"] | unique)}}' > "$f" \
            || die "生成 agy 会话 settings 失败,拒绝启动(fail closed)"
        TOOL_ARGS+=(--settings "$f")
    fi
    # AGY_EXTRA_ARGS 已在 load_host_config 校验(ROBOT=yes 禁止跳过权限或弱于人工确认的参数)
    if [[ -n "${AGY_EXTRA_ARGS:-}" ]]; then
        local -a extra
        read -r -a extra <<<"$AGY_EXTRA_ARGS"
        TOOL_ARGS+=("${extra[@]}")
    fi
    return 0
}

rc_main "$@"
