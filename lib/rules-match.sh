# shellcheck shell=bash
# rules-match.sh - 命令规则匹配(guard-bash.sh 与 remote-guard.sh 共用,被 source)
#
# 规则文件: 每行一个 ERE,# 开头为注释。匹配前先规范化命令文本:
#   - 去掉反斜杠续行(\ + 换行),防止 "ros2 \<换行> launch" 绕过
#   - 去掉单双引号与反斜杠,防止 ros2 'launch'、ros2 l\aunch 绕过
# 然后把整段文本(可含多行,例如 heredoc / stdin 脚本)作为一条记录匹配(grep -z)。
# 宁可误拦: 规范化只会让匹配更宽,不会更窄。

# rules_normalize <文本>
rules_normalize() {
    local t="$1"
    t="${t//$'\\\n'/}"
    t="${t//\'/}"; t="${t//\"/}"; t="${t//\\/}"
    printf '%s' "$t"
}

# rules_match <规则文件> <文本>
#   0 命中(RULE_HIT=命中的规则)  1 未命中  2 错误(RULE_ERR=原因;调用方必须按拒绝处理)
rules_match() {
    local f="$1" text re rc
    RULE_HIT="" RULE_ERR=""
    [[ -n "$f" && -r "$f" ]] || { RULE_ERR="规则文件不可读(${f})"; return 2; }
    text="$(rules_normalize "$2")"
    while IFS= read -r re || [[ -n "$re" ]]; do
        [[ -z "${re//[[:space:]]/}" || "$re" =~ ^[[:space:]]*# ]] && continue
        rc=0
        printf '%s' "$text" | grep -zqE -- "$re" 2>/dev/null || rc=$?
        # shellcheck disable=SC2034  # RULE_HIT / RULE_ERR 是给调用方(guard-bash.sh、remote-guard.sh)的输出变量
        case $rc in
            0) RULE_HIT="$re"; return 0 ;;
            1) ;;
            *) RULE_ERR="规则 /${re}/ 非法"; return 2 ;;
        esac
    done < "$f"
    return 1
}
