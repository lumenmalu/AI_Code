#!/usr/bin/env bash
# Dynamic terminal window/tab title for Antigravity CLI (agy).
# Pure ASCII + concise project/worktree name (zero emoji overlap, no ANSI codes per official spec).
set -u

payload="$(cat 2>/dev/null || true)"
state="" confirm="" cwd="${PWD}"
if [[ -n "$payload" ]] && command -v jq >/dev/null 2>&1; then
    parsed="$(printf '%s' "$payload" | jq -r '
        if type != "object" then empty else [
            (.agent_state // ""),
            (if .tool_confirmation_pending == true then "1" else "" end),
            ((if (.workspace | type) == "object" then .workspace.current_dir else null end) // .cwd // "")
        ] | map(tostring | gsub("[\u0000-\u001f\u007f-\u009f]"; " ")) | join("\u001f") end' 2>/dev/null || true)"
    if [[ -n "$parsed" ]]; then
        IFS=$'\x1f' read -r state confirm cwd_j <<<"$parsed"
        cwd_j="${cwd_j#"${cwd_j%%[![:space:]]*}"}"
        cwd_j="${cwd_j%"${cwd_j##*[![:space:]]}"}"
        [[ -n "${cwd_j:-}" ]] && cwd="$cwd_j"
    fi
fi

proj="$(basename -- "$cwd" 2>/dev/null || true)"
proj="${proj#"${proj%%[![:space:]]*}"}"
proj="${proj%"${proj##*[![:space:]]}"}"
# 通用剥离 <base>_worktree_<task> 前缀，只保留精简任务名（不含单项目硬编码）
if [[ "$proj" == *_worktree_* ]]; then
    proj="${proj##*_worktree_}"
fi
[[ -z "$proj" || "$proj" == "/" || "$proj" == "." ]] && proj="workspace"

if [[ "$confirm" == "1" ]]; then
    printf '[!CONFIRM!] %s - agy\n' "$proj"
else
    case "$state" in
        working)        printf '[THINK] %s - agy\n' "$proj" ;;
        tool_use)       printf '[TOOL] %s - agy\n' "$proj" ;;
        reviewing)      printf '[REVIEW] %s - agy\n' "$proj" ;;
        error)          printf '[ERROR] %s - agy\n' "$proj" ;;
        initializing)   printf '[INIT] %s - agy\n' "$proj" ;;
        authenticating) printf '[AUTH] %s - agy\n' "$proj" ;;
        *)              printf '[READY] %s - agy\n' "$proj" ;;
    esac
fi
