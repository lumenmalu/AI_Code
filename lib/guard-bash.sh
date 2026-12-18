#!/usr/bin/env bash
#
# guard-bash.sh - Claude Code PreToolUse(Bash) hook: 可选的远程改写 + 真机命令拦截
#
# 用法(由 remote-common.sh 生成的 --settings 调用):
#   guard-bash.sh <规则文件> [--ask-high-risk]
#   guard-bash.sh <规则文件> [--ask-high-risk] --rewrite <ssh目标> <远程目录> <本地目录> <本地执行正则>
#
# 改写(--rewrite):
#   - 已显式 ssh 的命令不改: 去掉开头的 VAR=值 赋值(如 RC_CONFIRM=…)和 env/timeout/nice/command 包装后以 ssh 开头
#   - 以 `LOCAL=1 ` 开头,或匹配 <本地执行正则>(如 sync 模式下的 ^git)的命令不改,在本地执行
#   - 其余命令: 本地目录路径(按路径边界,不误改 proj_b 这类相邻目录)替换为远程目录,再改写为 ssh <目标> 'cd <远程目录> && <命令>'
#   - 通过 hookSpecificOutput.updatedInput 返回;不设 permissionDecision,权限询问照常进行,
#     且 Claude Code 按改写后的命令判定权限(2.1.332 实测,见仓库 README「Bash 改写」)
# 拦截: 对最终执行的命令(去掉续行与引号后整段)匹配规则(lib/rules-match.sh),命中 exit 2,stderr 反馈给模型。
# 同一 matcher 的多个 hook 是并行执行的,所以改写和拦截必须放在同一个脚本里,按“先改写后拦截”的顺序处理。
# 任何异常(规则缺失、JSON 解析失败、正则非法、参数缺失)一律阻止(fail closed)。
# 拦截只是兜底,不是安全边界: 无法识别 python 脚本内部发出的动作指令。

set -u
# shellcheck source=rules-match.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/rules-match.sh" 2>/dev/null \
    || { echo "remote-ai guard: 缺少 rules-match.sh,已阻止" >&2; exit 2; }
# 单引号包裹,便于在权限询问中阅读: abc'd -> 'abc'\''d'
sq() { local s="${1//\'/\'\\\'\'}"; printf "'%s'" "$s"; }
block() { echo "remote-ai guard: $*。如确需执行,请用户在自己的终端手动运行。" >&2; exit 2; }

rules="${1:-}"; shift || true
ask_high_risk=0 rewrite=0 dest="" rdir="" ldir="" local_re=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ask-high-risk) ask_high_risk=1; shift ;;
        --rewrite)
            [[ $# -ge 4 ]] || block "改写参数不完整,已阻止"
            rewrite=1 dest="$2" rdir="$3" ldir="$4" local_re="${5:-}"
            shift 4; [[ $# -gt 0 ]] && shift || true
            ;;
        *) block "未知参数: $1,已阻止" ;;
    esac
done

[[ -n "$rules" && -r "$rules" ]] || block "规则文件不可读(${rules}),已阻止"
command -v jq >/dev/null 2>&1 || block "缺少 jq,无法解析命令,已阻止"
input="$(cat)"
cmd="$(jq -r '.tool_input.command // empty' <<<"$input" 2>/dev/null)" || block "无法解析 hook 输入,已阻止"
[[ -z "$cmd" ]] && exit 0

final="$cmd"
if [[ $rewrite -eq 1 ]]; then
    trimmed="${cmd#"${cmd%%[![:space:]]*}"}"
    keep=0
    [[ "$trimmed" == LOCAL=1[[:space:]]* ]] && keep=1
    # 剥掉开头的环境变量赋值与常见包装,看真正执行的是不是 ssh
    head_cmd="$trimmed"
    while :; do
        if [[ "$head_cmd" =~ ^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+(.*)$ ]]; then head_cmd="${BASH_REMATCH[1]}"
        elif [[ "$head_cmd" =~ ^(env|command|nice|nohup)[[:space:]]+(.*)$ ]]; then head_cmd="${BASH_REMATCH[2]}"
        elif [[ "$head_cmd" =~ ^timeout[[:space:]]+(-[^[:space:]]+[[:space:]]+)*[0-9.]+[smhd]?[[:space:]]+(.*)$ ]]; then head_cmd="${BASH_REMATCH[2]}"
        else break; fi
    done
    [[ "$head_cmd" == ssh[[:space:]]* ]] && keep=1
    if [[ $keep -eq 0 && -n "$local_re" ]]; then
        # -z: 整条命令作为一条记录,^ 只锚定命令开头;逐行匹配会让 "make\ngit status" 因第二行整段留在本地执行
        rc=0; printf '%s' "$trimmed" | grep -qzE -- "$local_re" 2>/dev/null || rc=$?
        [[ $rc -le 1 ]] || block "本地执行正则 /${local_re}/ 非法,已阻止"
        [[ $rc -eq 0 ]] && keep=1
    fi
    if [[ $keep -eq 0 ]]; then
        # 按路径边界替换: ldir 后面必须是 / 、空白、引号、; & | ) 或结尾
        body="" rest="$cmd"
        while [[ -n "$ldir" && "$rest" == *"$ldir"* ]]; do
            pre="${rest%%"$ldir"*}"; rest="${rest#*"$ldir"}"
            nx="${rest:0:1}"
            if [[ -z "$nx" || "$nx" == / || "$nx" =~ [[:space:]\'\"\;\&\|\)] ]]; then body+="${pre}${rdir}"
            else body+="${pre}${ldir}"; fi
        done
        body+="$rest"
        final="ssh $(printf '%q' "$dest") $(sq "cd $(printf '%q' "$rdir") && ${body}")"
    fi
fi

rc=0; rules_match "$rules" "$final" || rc=$?
case $rc in
    0) block "命令命中真机安全规则 /${RULE_HIT}/,已阻止" ;;
    1) ;;
    *) block "${RULE_ERR:-规则匹配失败},已阻止" ;;
esac

need_ask=0
if [[ $ask_high_risk -eq 1 ]]; then
    norm_final="$(rules_normalize "$final")"
    # guarded-auto 下仍强制人工确认的高危写操作(含 ssh 远程命令内部):
    # git commit/push/reset/clean/checkout/switch/restore/rebase/merge/cherry-pick/revert/branch -d|-D/tag -d/stash drop|clear|pop|apply
    # rm -rf / --recursive、以及包管理器安装/卸载/升级
    high_risk_re='(^|[;&|(!{[:space:]])(git([[:space:]]+(-[cC][[:space:]]+[^[:space:]]+|--(git-dir|work-tree|namespace|exec-path|config-env)(=|[[:space:]]+)[^[:space:]]+|-[^[:space:]]+))*[[:space:]]+(commit|push|reset|clean|checkout|switch|restore|rebase|merge|cherry-pick|revert|am|branch[[:space:]]+(-[dD]|--delete)|tag[[:space:]]+-[dD]|stash[[:space:]]+(drop|clear|pop|apply))([[:space:]]|$|[;&|)])|rm[[:space:]]+([^;&|]*[[:space:]])?(-[A-Za-z]*r[A-Za-z]*|--recursive)([[:space:]]|$|[;&|)])|(apt|apt-get|dpkg|pip|pip3|pipx|npm|pnpm|yarn)[[:space:]]+([^;&|]*[[:space:]])?(install|uninstall|remove|purge|upgrade|full-upgrade|autoremove)([[:space:]]|$|[;&|)]))'
    hrc=0
    printf '%s' "$norm_final" | grep -zqE -- "$high_risk_re" 2>/dev/null || hrc=$?
    case $hrc in
        0) need_ask=1 ;;
        1) ;;
        *) block "高危询问正则匹配失败,已阻止" ;;
    esac
fi

if [[ "$final" != "$cmd" && $need_ask -eq 1 ]]; then
    jq -c --arg c "$final" '{hookSpecificOutput: {hookEventName: "PreToolUse",
        permissionDecision: "ask",
        permissionDecisionReason: "guarded-auto: 高危写操作(git写/rm -r/包管理)需人工确认",
        updatedInput: (.tool_input + {command: $c})}}' <<<"$input" \
        || block "生成改写与询问结果失败,已阻止"
elif [[ $need_ask -eq 1 ]]; then
    jq -cn '{hookSpecificOutput: {hookEventName: "PreToolUse",
        permissionDecision: "ask",
        permissionDecisionReason: "guarded-auto: 高危写操作(git写/rm -r/包管理)需人工确认"}}' \
        || block "生成询问结果失败,已阻止"
elif [[ "$final" != "$cmd" ]]; then
    jq -c --arg c "$final" '{hookSpecificOutput: {hookEventName: "PreToolUse",
        updatedInput: (.tool_input + {command: $c})}}' <<<"$input" \
        || block "生成改写结果失败,已阻止"
fi
exit 0
