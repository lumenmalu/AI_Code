#!/usr/bin/env bash
#
# ai-history.sh - 列出 / 查找 Claude Code、Codex、agy 的历史对话(只读,不修改任何记录)
#
# 用法:
#   tools/ai-history.sh                    三个工具各列最近 10 个对话
#   tools/ai-history.sh claude|codex|agy   只看一个工具
#   tools/ai-history.sh -k 关键词          只列内容里出现过关键词的对话(提示词、回复、命令输出都算)
#   tools/ai-history.sh -n 30              列更多
# 每个对话给出: 最后活动时间、对话 ID、项目目录、首条提示词,以及可直接复制的恢复命令。
# 查看完整内容: 复制恢复命令执行,在工具里翻看(Claude 还可 /export 导出成文本)。
#
# 只读取各工具记录里最稳定的字段(时间、ID、目录、首条提示);各工具内部格式变化时首条提示可能显示为空。
# 源目录可用环境变量覆盖(测试用): CLAUDE_CONFIG_DIR CODEX_HOME AGY_DIR

set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"
AGY_DIR="${AGY_DIR:-$HOME/.gemini/antigravity-cli}"
MOUNT_BASE="${REMOTE_AI_MOUNT_BASE:-$HOME/remote}"
SRC_BASE="${REMOTE_AI_SRC_BASE:-$HOME/remote-src}"
export LC_ALL="${LC_ALL:-C.UTF-8}"

tool=all n=10 kw=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        claude|codex|agy|all) tool="$1" ;;
        -n) n="${2:?}"; [[ "$n" =~ ^[1-9][0-9]{0,3}$ ]] || { echo "-n 需要 1-9999 的整数" >&2; exit 1; }; shift ;;
        -k) kw="${2:?}"; shift ;;
        -h|--help) sed -n '3,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "未知参数: $1(见 --help)" >&2; exit 1 ;;
    esac
    shift
done
command -v jq >/dev/null || { echo "需要 jq: sudo apt install jq" >&2; exit 1; }

# resume_hint <工具名> <目录> <恢复参数...>: 目录在挂载点下时给出经 bin/ai_remote 恢复的命令
resume_hint() {
    local t="$1" dir="$2" base; shift 2
    for base in "$MOUNT_BASE" "$SRC_BASE"; do      # sshfs 挂载点或 sync 本地工作区
        [[ "$dir" == "$base"/*/* ]] && break
    done
    local rel="${dir#"$base"/}"
    if [[ "$dir" == "$base"/*/* && "$rel" != */*/* ]]; then
        echo "      恢复: $ROOT/bin/ai_remote $t open ${rel%%/*}:${rel#*/} -- $*"
    else
        local qdir; qdir="$(printf '%q' "$dir")"
        echo "      恢复: cd $qdir && $t $*"
    fi
}

# clip: 合并为一行并按字符(不是字节)截到 60 个字
clip() { local s; s="$(tr '\n\t' '  ')"; s="${s//  / }"; printf '%s' "${s:0:60}"; }

list_claude() {
    echo "== Claude Code(记录 ${CLAUDE_DIR/#$HOME/\~}/projects;默认 30 天后自动删除)"
    local files f i=0
    files="$(find "$CLAUDE_DIR/projects" -mindepth 2 -maxdepth 2 -name '*.jsonl' -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2-)"
    [[ -n "$files" ]] || { echo "   (没有记录)"; return; }
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        [[ -n "$kw" ]] && ! grep -qF -- "$kw" "$f" && continue
        local id cwd first
        id="$(basename "$f" .jsonl)"
        cwd="$(jq -r 'select(.cwd != null) | .cwd' "$f" 2>/dev/null | head -1)"
        first="$(jq -r 'select(.type == "user" and (.message.content | type) == "string") | .message.content
                       | select(startswith("<") | not)' "$f" 2>/dev/null | head -1 | clip)"
        printf '  %s  %s  %s\n      %s\n' "$(date -r "$f" '+%F %H:%M')" "$id" "${cwd:-?}" "${first:-(无文本提示)}"
        resume_hint claude "${cwd:-.}" --resume "$id"
        i=$((i + 1)); (( i >= n )) && break
    done <<<"$files"
    (( i > 0 )) || echo "   (没有匹配的对话)"
}

list_codex() {
    echo "== Codex(记录 ${CODEX_DIR/#$HOME/\~}/sessions;不自动删除)"
    local files f i=0 cat
    files=$(find "$CODEX_DIR/sessions" -name 'rollout-*.jsonl*' -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2-)
    [[ -n "$files" ]] || { echo "   (没有记录)"; return; }
    while IFS= read -r f; do
        # shellcheck disable=SC2209  # 变量保存的是命令名(cat 或 zstdcat),不是命令输出
        cat=cat; [[ "$f" == *.zst ]] && { command -v zstdcat >/dev/null || continue; cat=zstdcat; }
        [[ -n "$kw" ]] && ! $cat "$f" 2>/dev/null | grep -qF -- "$kw" && continue
        local meta id cwd first
        meta="$($cat "$f" 2>/dev/null | head -1)"
        id="$(jq -r '.payload.id // empty' <<<"$meta" 2>/dev/null)"
        cwd="$(jq -r '.payload.cwd // empty' <<<"$meta" 2>/dev/null)"
        first="$($cat "$f" 2>/dev/null | jq -r 'select(.type == "response_item" and .payload.type == "message" and .payload.role == "user")
                       | .payload.content[0].text // empty | ltrimstr("\n")
                       | select(startswith("<") or startswith("#") | not)' 2>/dev/null | head -1 | clip)"
        printf '  %s  %s  %s\n      %s\n' "$(date -r "$f" '+%F %H:%M')" "${id:-?}" "${cwd:-?}" "${first:-(无文本提示)}"
        resume_hint codex "${cwd:-.}" resume "${id:-}"
        i=$((i + 1)); (( i >= n )) && break
    done <<<"$files"
    (( i > 0 )) || echo "   (没有匹配的对话)"
}

list_agy() {
    echo "== agy(提示词记录 ${AGY_DIR/#$HOME/\~}/history.jsonl,对话库 conversations/*.db)"
    local h="$AGY_DIR/history.jsonl"
    [[ -r "$h" ]] || { echo "   (没有记录)"; return; }
    # 按对话分组: 最后时间、目录、首条提示;关键词只在提示词里查(回复在 SQLite 里)
    local rows
    # 逐行容错解析: 正在写入被截断的末行、缺字段的记录不能让整个列表为空
    rows="$(jq -R 'fromjson? // empty | select(type == "object")' "$h" 2>/dev/null | jq -rs --arg kw "$kw" '
        map(select(.conversationId != null) | .display = (.display // "" | tostring) | .timestamp = (.timestamp // 0))
        | group_by(.conversationId)
        | map(select($kw == "" or (map(.display) | join("\n") | contains($kw))))
        | map({id: .[0].conversationId, last: (map(.timestamp) | max), ws: (.[0].workspace // "?"),
               first: (map(select(.display != "" and ((.display | startswith("/")) and (.display | contains(" ") | not) | not))) | .[0].display // "(只有命令)")})
        | sort_by(-.last) | .[]
        | "\(.last / 1000 | strflocaltime("%F %H:%M"))\t\(.id)\t\(.ws)\t\(.first)"' 2>/dev/null | head -n "$n")"
    [[ -n "$rows" ]] || { echo "   (没有匹配的对话)"; return; }
    local t id ws first
    while IFS=$'\t' read -r t id ws first; do
        printf '  %s  %s  %s\n      %s\n' "$t" "$id" "$ws" "$(clip <<<"$first")"
        resume_hint agy "$ws" -r "$id"
    done <<<"$rows"
}

[[ -n "$kw" ]] && echo "关键词: $kw"
case "$tool" in
    claude) list_claude ;;
    codex)  list_codex ;;
    agy)    list_agy ;;
    all)    list_claude; echo; list_codex; echo; list_agy ;;
esac
