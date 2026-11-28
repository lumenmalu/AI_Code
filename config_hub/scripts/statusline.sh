#!/usr/bin/env bash
# Universal SSHFS-safe statusLine for Antigravity CLI (agy) & Claude Code.
# Reads JSON payload on stdin; NEVER runs `git status` (avoids SSHFS stalls).
# Typical runtime: < 20 ms.

set -u

payload="$(cat 2>/dev/null || true)"

# Parse stdin JSON safely via jq if present, else fallback defaults
model=""
mode=""
ctx_pct=""
cwd="${PWD}"

if [[ -n "$payload" ]] && command -v jq >/dev/null 2>&1; then
    # 字段用 0x1f 分隔: tab 属于 IFS 空白,连续 tab(空字段)会被 read 合并导致字段错位
    parsed="$(printf '%s' "$payload" | jq -r '[
        (.model | if type == "object" then (.display_name // .id // "") else (. // "") end),
        (.agent_mode // .permission_mode // .mode // ""),
        (.context_window.used_percentage // .context.used_percent // .context_usage_percent // ""),
        (.workspace.current_dir // .cwd // "")
    ] | map(tostring | gsub("[\u0000-\u001f]"; " ")) | join("\u001f")' 2>/dev/null || true)"
    if [[ -n "$parsed" ]]; then
        IFS=$'\x1f' read -r model mode ctx_pct cwd_json <<<"$parsed"
        [[ -n "${cwd_json:-}" ]] && cwd="$cwd_json"
    fi
fi

# Resolve git branch & worktree status WITHOUT running git (pure file read, safe over SSHFS)
branch=""
repo_tag=""
if [[ -n "$cwd" && -d "$cwd" ]]; then
    dir="$cwd"
    while [[ "$dir" != "/" && -n "$dir" ]]; do
        if [[ -f "$dir/.git" ]]; then
            repo_tag="WT"
            gitdir_line="$(head -n 1 "$dir/.git" 2>/dev/null || true)"
            gitdir="${gitdir_line#gitdir: }"
            [[ "$gitdir" != /* ]] && gitdir="$dir/$gitdir"
            if [[ -f "$gitdir/HEAD" ]]; then
                head_line="$(head -n 1 "$gitdir/HEAD" 2>/dev/null || true)"
                if [[ "$head_line" == ref:\ refs/heads/* ]]; then
                    branch="${head_line#ref: refs/heads/}"
                else
                    branch="${head_line:0:7}"
                fi
            fi
            break
        elif [[ -d "$dir/.git" ]]; then
            repo_tag="MAIN"
            if [[ -f "$dir/.git/HEAD" ]]; then
                head_line="$(head -n 1 "$dir/.git/HEAD" 2>/dev/null || true)"
                if [[ "$head_line" == ref:\ refs/heads/* ]]; then
                    branch="${head_line#ref: refs/heads/}"
                else
                    branch="${head_line:0:7}"
                fi
            fi
            break
        fi
        dir="$(dirname "$dir")"
    done
fi

# Detect remote SSHFS mount dynamically from ~/remote/<host>/<project>
robot_badge=""
remote_root="${HOME}/remote/"
if [[ "$cwd" == "$remote_root"* ]]; then
    rel="${cwd#"$remote_root"}"
    host="${rel%%/*}"
    if [[ -n "$host" ]]; then
        script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
        hosts_conf="${REMOTE_AI_HOSTS_DIR:-${script_dir}/../../hosts.d}/${host}.conf"
        # 与 remote-common.sh 一致: 未写 ROBOT 时默认 yes;只有显式 ROBOT=no 才显示为普通主机,读不到 conf 按真机显示
        if [[ -r "$hosts_conf" ]] && grep -qE '(^|[;[:space:]])ROBOT=["'"'"']?no["'"'"']?([;[:space:]]|$)' "$hosts_conf" 2>/dev/null; then
            robot_badge="SSHFS:${host}"
        else
            robot_badge="ROBOT:${host}|GUARD"
        fi
    fi
fi

# Count unique active custom skills (deduplicated by skill directory name, local SSD only)
skill_names=""
for sdir in "${HOME}/.gemini/config/skills" "${HOME}/.claude/skills" "${HOME}/.agents/skills"; do
    if [[ -d "$sdir" ]]; then
        while IFS= read -r smd; do
            [[ -n "$smd" ]] || continue
            skill_names+="$(basename "$(dirname "$smd")")"$'\n'
        done < <(find -L "$sdir" -maxdepth 2 -name SKILL.md 2>/dev/null || true)
    fi
done
skill_count=0
if [[ -n "$skill_names" ]]; then
    skill_count="$(printf '%s' "$skill_names" | sort -u | wc -l | tr -d ' ')"
fi

# Format context percentage with /compact warning >= 70%
ctx_str=""
if [[ -n "$ctx_pct" && "$ctx_pct" != "null" ]]; then
    ctx_int="${ctx_pct%%.*}"
    if [[ "$ctx_int" =~ ^[0-9]+$ ]]; then
        if (( ctx_int >= 70 )); then
            ctx_str="CTX:${ctx_int}%(!/compact)"
        else
            ctx_str="CTX:${ctx_int}%"
        fi
    fi
fi

# Assemble compact single-line bar with proper multi-char " | " separator
parts=()
[[ -n "$model" && "$model" != "unknown" ]] && parts+=("$model")
[[ -n "$mode" ]] && parts+=("mode:$mode")
[[ -n "$ctx_str" ]] && parts+=("$ctx_str")
if [[ -n "$branch" ]]; then
    parts+=("${repo_tag}:${branch}")
fi
[[ -n "$robot_badge" ]] && parts+=("[${robot_badge}]")
(( skill_count > 0 )) && parts+=("skills:${skill_count}")

if (( ${#parts[@]} == 0 )); then
    echo "[AI_Code]"
else
    out="${parts[0]}"
    for (( idx = 1; idx < ${#parts[@]}; idx++ )); do
        out+=" | ${parts[idx]}"
    done
    echo "$out"
fi
