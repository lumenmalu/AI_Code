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
    # 真机主机钉 accept-edits(agy 没有逐次确认全部操作的模式),覆盖全局 agentMode;
    # 放在 AGY_EXTRA_ARGS 与透传参数之前,后者只能是同等或更严的 plan(见 cli_arg_violation)
    if [[ "$ROBOT" == yes ]]; then
        TOOL_ARGS+=(--mode accept-edits)
        # --settings 对 permissions 是覆盖还是合并未见文档,因此把全局已有的 allow/deny/ask 一并带上;
        # 全局 settings 读不了或不是 JSON 对象时拒绝启动(fail closed)。
        local f="${G_SDIR:?}/agy-settings.json" user="${REMOTE_AI_AGY_SETTINGS:-$HOME/.gemini/antigravity-cli/settings.json}"
        command -v jq >/dev/null 2>&1 || die "注入 agy 权限规则需要 jq: sudo apt install jq"
        if [[ -e "$user" ]]; then
            jq -e 'type == "object"' "$user" >/dev/null 2>&1 || die "agy 全局 settings 不是合法 JSON 对象: ${user},拒绝启动(fail closed)"
        else
            user=/dev/null
        fi
        if [[ "${ROBOT_APPROVAL:-strict}" == guarded-auto ]]; then
            # 重要(agy 1.6.0 实测): command(regex:...) 按空白分词后逐 token 以 ^(?:patPart[i])$ 前缀匹配,
            # 且任一正则编译失败会静默返回 false(fail open)。因此:
            #   1. 任何单个 token 正则内绝对禁止含字面空格(多 token 用空格分隔,严格对应 argv[0] argv[1] ...);
            #   2. 禁止 /usr/bin/ssh 等绝对路径 ssh(迫使所有 ssh 走 PATH 前置的 remote-guard.sh 完整规则);
            #   3. 从会话真源 robot.regex 同步提取不含字面空格的单 token 规则(含 DENY_REGEX_EXTRA 专属脚本/二进制名),
            #      并做 RE2 兼容性校验(禁止反向引用与零宽断言)。
            local rules_file="${G_SDIR:?}/robot.regex" extra_deny_json
            [[ -r "$rules_file" ]] || die "缺少会话真机规则文件 ${rules_file},拒绝启动(fail closed)"
            extra_deny_json="$(jq -R -s '
                split("\n")
                | map(select((test("^[[:space:]]*$") | not) and (test("^[[:space:]]*#") | not)))
                | if any(test("\\\\[1-9]|\\(\\?[=!<]")) then error("RE2 unsupported construct in robot.regex") else . end
                | map(select((test("[[:space:]]") | not) and (test("\\[\\[:space:\\]\\]") | not)))
                | map("command(regex:.*(?:" + . + ").*)")
            ' "$rules_file")" || die "校验/转换真机规则为 agy RE2 失败,拒绝启动(fail closed)"
            jq -n \
                --slurpfile u <(if [[ "$user" == /dev/null ]]; then echo '{}'; else cat "$user"; fi) \
                --argjson edeny "$extra_deny_json" '
                ($u[0].permissions // {}) as $p
                | {
                    toolPermission: "always-proceed",
                    artifactReviewPolicy: "always-proceed",
                    permissions: {
                      allow: ($p.allow // []),
                      ask: (($p.ask // []) + [
                        "command(regex:^rm$)",
                        "command(regex:^git$ ^(commit|push|reset|clean|checkout|switch|restore|rebase|merge|cherry-pick|revert|branch|tag|stash|am|apply|read-tree|checkout-index|worktree)$)",
                        "command(regex:^git$ ^-.*)",
                        "command(regex:^(apt|apt-get|dpkg|pip|pip3|pipx|npm|pnpm|yarn|cargo)$)",
                        "command(regex:^(python|python3)$ ^-m$ ^pip$)",
                        "command(regex:^(docker|podman|nerdctl|docker-compose|podman-compose)$)",
                        "command(regex:^(ip|ifconfig)$)",
                        "command(regex:^systemctl$ ^-.*)"
                      ] | unique),
                      deny: (($p.deny // []) + [
                        "write_file(.env)",
                        "write_file(**/.env)",
                        "command(regex:^.*/ssh$)",
                        "command(regex:^(sudo|su|doas|pkexec|runuser|reboot|shutdown|poweroff|halt|init|telinit|kill|pkill|killall|cansend|cangen|canplayer|slcand|slcan_attach|gpioset|devmem|devmem2|i2cset|i2ctransfer|insmod|rmmod|modprobe|stty|ifup|ifdown|minicom|picocom|microcom|roslaunch|rosrun|rostopic|rosservice|rosbag|dfu-util|fastboot|st-flash|openocd|esptool(\\.py)?|avrdude|flash\\.sh|dd|nvpmodel)$)",
                        "command(regex:^ros2$ ^(launch|run|param|lifecycle|bag|component|control|action|service)$)",
                        "command(regex:^ros2$ ^topic$ ^pub$)",
                        "command(regex:^systemctl$ ^(start|stop|restart|try-restart|reload|reload-or-restart|try-reload-or-restart|enable|disable|mask|kill|isolate|reboot|poweroff|halt|kexec|suspend|hibernate)$)",
                        "command(regex:^service$ ^[^[:space:]]+$ ^(start|stop|restart|reload|force-reload)$)"
                      ] + $edeny | unique)
                    }
                  }' > "$f" || die "生成 agy 会话 settings 失败,拒绝启动(fail closed)"
        else
            # strict: 每条命令都询问(permissions.ask=["command(*)"] 在 Auto / always-proceed 模式下也生效)
            jq -n --slurpfile u <(if [[ "$user" == /dev/null ]]; then echo '{}'; else cat "$user"; fi) '
                ($u[0].permissions // {}) as $p
                | {permissions: {allow: ($p.allow // []), deny: ($p.deny // []),
                                 ask: (($p.ask // []) + ["command(*)"] | unique)}}' > "$f" \
                || die "生成 agy 会话 settings 失败,拒绝启动(fail closed)"
        fi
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
