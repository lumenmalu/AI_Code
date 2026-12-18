#!/usr/bin/env bash
# Universal SSHFS-safe statusLine for Antigravity CLI (agy) & Claude Code.
# - Reads JSON payload on stdin; NEVER runs blocking `git status` over SSHFS.
# - For Antigravity CLI (product=="antigravity"): renders a zero-overlap pure-ASCII
#   Dracula-Purple engineering bar (no emojis or ambiguous-width Unicode glyphs, no
#   duplication with built-in model/quota/ctx indicators).
# - For Claude Code / unit tests: keeps exact plain-text format (test_config_hub compatible).
# Typical runtime: < 20 ms (with async 30s cache + failure backoff for SSHFS worktree branch).

set -u

payload="$(cat 2>/dev/null || true)"

product=""
model=""
mode=""
ctx_pct=""
cwd="${PWD}"
agent_state=""
confirm_pending=""
task_count=""
pending_input=""
running_subagents=""
term_width="120"

if [[ -n "$payload" ]] && command -v jq >/dev/null 2>&1; then
    parsed="$(printf '%s' "$payload" | jq -r '
        if type != "object" then empty else [
            (.product // ""),
            (.model | if type == "object" then (.display_name // .id // "") else (. // "") end),
            (.agent_mode // .cycle_mode // .permission_mode // .mode // ""),
            ((if (.context_window | type) == "object" then .context_window.used_percentage else null end)
             // (if (.context | type) == "object" then .context.used_percent else null end)
             // .context_usage_percent // ""),
            ((if (.workspace | type) == "object" then .workspace.current_dir else null end) // .cwd // ""),
            (.agent_state // ""),
            (if .tool_confirmation_pending == true then "1" else "" end),
            (.task_count // ""),
            (.pending_input_count // ""),
            (if (.subagents | type) == "array" then ([.subagents[] | select(type == "object" and .status == "running")] | length) else 0 end),
            (.terminal_width // 120)
        ] | map(tostring | gsub("[\u0000-\u001f\u007f-\u009f]"; " ")) | join("\u001f") end' 2>/dev/null || true)"
    if [[ -n "$parsed" ]]; then
        IFS=$'\x1f' read -r product model mode ctx_pct cwd_json agent_state confirm_pending task_count pending_input running_subagents term_width <<<"$parsed"
        [[ -n "${cwd_json:-}" ]] && cwd="$cwd_json"
    fi
fi

# Helper: extract last non-comment value of a shell variable assignment from hosts.d/<host>.conf
conf_last_var() {
    local file="$1" var="$2"
    awk -v key="$var" '
        {
            sub(/#.*$/, "")
            n = split($0, stmts, ";")
            for (i = 1; i <= n; i++) {
                s = stmts[i]
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
                if (index(s, key "=") == 1) {
                    v = substr(s, length(key) + 2)
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
                    if ((substr(v,1,1) == "\"" && substr(v,length(v),1) == "\"") ||
                        (substr(v,1,1) == "\x27" && substr(v,length(v),1) == "\x27")) {
                        v = substr(v, 2, length(v) - 2)
                    }
                    val = v
                }
            }
        }
        END { print val }
    ' "$file" 2>/dev/null || true
}

# Helper: extract project remote dir from hosts.d/<host>.conf (supports multi-line, single-line, +=, single/double/unquoted)
conf_project_dir() {
    local file="$1" proj="$2"
    awk -v p="$proj" '
        {
            sub(/#.*$/, "")
            gsub(/^[[:space:]]+|[[:space:]]+$/, "")
            if ($0 == "") next
            sub(/^PROJECTS\+=\(/, "")
            sub(/^PROJECTS=\(/, "")
            sub(/\)$/, "")
            line = $0
            while (length(line) > 0) {
                sub(/^[[:space:]]+/, "", line)
                if (line == "") break
                q = substr(line, 1, 1)
                if (q == "\"" || q == "\x27") {
                    rest = substr(line, 2)
                    pos = index(rest, q)
                    if (pos == 0) break
                    tok = substr(rest, 1, pos - 1)
                    line = substr(rest, pos + 1)
                } else {
                    if (match(line, /[[:space:]]/)) {
                        tok = substr(line, 1, RSTART - 1)
                        line = substr(line, RSTART + 1)
                    } else {
                        tok = line
                        line = ""
                    }
                }
                if (index(tok, p "=") == 1) {
                    print substr(tok, length(p) + 2)
                    exit
                }
            }
        }
    ' "$file" 2>/dev/null || true
}

# Detect remote SSHFS mount dynamically from ~/remote/<host>/<project>
robot_badge=""
robot_mode=""   # auto | strict | sshfs | ""
remote_host=""
remote_proj=""
ssh_dest=""
remote_root="${HOME}/remote/"
if [[ "$cwd" == "$remote_root"* ]]; then
    rel="${cwd#"$remote_root"}"
    remote_host="${rel%%/*}"
    rest="${rel#*/}"
    [[ "$rest" != "$rel" ]] && remote_proj="${rest%%/*}"
    if [[ -n "$remote_host" && "$remote_host" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
        hosts_conf="${REMOTE_AI_HOSTS_DIR:-${script_dir}/../../hosts.d}/${remote_host}.conf"
        conf_robot=""
        conf_approval=""
        if [[ -r "$hosts_conf" ]]; then
            conf_robot="$(conf_last_var "$hosts_conf" "ROBOT")"
            conf_approval="$(conf_last_var "$hosts_conf" "ROBOT_APPROVAL")"
            ssh_dest="$(conf_last_var "$hosts_conf" "SSH_ALIAS")"
        fi
        [[ -z "$ssh_dest" ]] && ssh_dest="$remote_host"
        if [[ "$conf_robot" == "no" ]]; then
            robot_badge="SSHFS:${remote_host}"
            robot_mode="sshfs"
        elif [[ "$conf_approval" == "guarded-auto" ]]; then
            robot_badge="ROBOT:${remote_host}|GUARD-AUTO"
            robot_mode="auto"
        else
            robot_badge="ROBOT:${remote_host}|GUARD"
            robot_mode="strict"
        fi
    else
        remote_host=""
        remote_proj=""
    fi
fi

# Resolve git branch & worktree status WITHOUT blocking git calls
branch=""
repo_tag=""
if [[ -n "$cwd" && -d "$cwd" ]]; then
    dir="$cwd"
    [[ "$dir" != /* ]] && dir="$(cd -- "$dir" 2>/dev/null && pwd || printf '%s' "$dir")"
    while [[ -n "$dir" ]]; do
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
            elif [[ -n "$remote_host" && -n "$remote_proj" && "$remote_proj" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
                cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/remote-ai/branch-cache"
                cache_file="${cache_dir}/${remote_host}__${remote_proj}"
                now_ts="$(date +%s)"
                need_refresh=1
                if [[ -r "$cache_file" ]]; then
                    cached_branch="$(head -n 1 "$cache_file" 2>/dev/null || true)"
                    mtime="$(stat -c %Y "$cache_file" 2>/dev/null || echo 0)"
                    [[ -n "$cached_branch" ]] && branch="$cached_branch"
                    (( now_ts - mtime < 30 )) && need_refresh=0
                fi
                if (( need_refresh == 1 )) && [[ "${REMOTE_AI_STATUSLINE_NO_SSH:-0}" != "1" ]] && [[ "$ssh_dest" =~ ^[A-Za-z0-9@][A-Za-z0-9._@:-]*$ ]]; then
                    mkdir -p "$cache_dir" 2>/dev/null || true
                    script_dir="${script_dir:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)}"
                    hdir="${REMOTE_AI_HOSTS_DIR:-${script_dir}/../../hosts.d}"
                    rdir=""
                    if [[ -r "${hdir}/${remote_host}.projects" ]]; then
                        rdir="$(awk -F= -v p="$remote_proj" '$1==p{print substr($0, index($0,"=")+1); exit}' "${hdir}/${remote_host}.projects" 2>/dev/null || true)"
                    fi
                    if [[ -z "$rdir" && -r "${hdir}/${remote_host}.conf" ]]; then
                        rdir="$(conf_project_dir "${hdir}/${remote_host}.conf" "$remote_proj")"
                    fi
                    if [[ -n "$rdir" ]]; then
                        lock_dir="${cache_file}.lockdir"
                        if [[ -d "$lock_dir" ]]; then
                            lmtime="$(stat -c %Y "$lock_dir" 2>/dev/null || echo 0)"
                            (( now_ts - lmtime > 20 )) && rmdir "$lock_dir" 2>/dev/null || true
                        fi
                        if mkdir "$lock_dir" 2>/dev/null; then
                            # shellcheck disable=SC2016
                            setsid bash -c '
                                qdir="$(printf "%q" "$2")"
                                b="$(/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=2 -- "$1" \
                                    "git -C ${qdir} symbolic-ref --short HEAD 2>/dev/null || git -C ${qdir} rev-parse --short HEAD 2>/dev/null" 2>/dev/null || true)"
                                if [[ -n "$b" ]]; then
                                    tmp="${3}.tmp.$$"
                                    printf "%s\n" "$b" > "$tmp" && mv -f "$tmp" "$3"
                                else
                                    # 失败时也刷新 mtime 做 30s 退避，保留上次缓存内容避免重复 fork+ssh 风暴
                                    touch "$3" 2>/dev/null || true
                                fi
                                rmdir "$4" 2>/dev/null || true
                            ' _ "$ssh_dest" "$rdir" "$cache_file" "$lock_dir" >/dev/null 2>&1 </dev/null &
                        fi
                    fi
                fi
                [[ -z "$branch" ]] && branch="${remote_proj##*_worktree_}"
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
        [[ "$dir" == "/" ]] && break
        parent="$(dirname -- "$dir")"
        [[ "$parent" == "$dir" ]] && break
        dir="$parent"
    done
fi

# ---------------------------------------------------------------------------
# Crisp Zero-Overlap Pure-ASCII Dracula-Purple Bar for Antigravity CLI
# - Built-in line already shows mode, model, effort, quota, reset & ctx%.
# - This line adds ONLY non-duplicate high-value engineering context:
#   live state | robot safety mode | branch/worktree | active alerts/tasks.
# ---------------------------------------------------------------------------
if [[ "$product" == "antigravity" ]]; then
    RST=$'\033[0m'
    BOLD=$'\033[1m'
    DIM=$'\033[38;2;154;150;184m'        # Crisp lavender-silver (no muddy blue)
    SEP="${DIM}  |  ${RST}"
    C_GREEN=$'\033[38;2;110;231;157m'    # Mint green
    C_CYAN=$'\033[38;2;124;232;240m'     # Crisp aqua
    C_PURPLE=$'\033[38;2;203;185;255m'   # Soft Dracula lilac
    C_GOLD=$'\033[38;2;244;226;133m'     # Warm champagne gold
    C_RED=$'\033[38;2;255;117;143m'      # Coral red
    C_WARN_BG=$'\033[1;38;2;27;28;36;48;2;244;226;133m'

    segs=()

    # 1. Live agent state (pure ASCII, zero width ambiguity)
    if [[ "$confirm_pending" == "1" ]]; then
        segs+=("${C_WARN_BG} !CONFIRM! ${RST}")
    else
        case "$agent_state" in
            working)         segs+=("${C_PURPLE}${BOLD}[THINK]${RST}") ;;
            tool_use)        segs+=("${C_CYAN}${BOLD}[TOOL]${RST}") ;;
            reviewing)       segs+=("${C_GOLD}${BOLD}[REVIEW]${RST}") ;;
            error)           segs+=("${C_RED}${BOLD}[ERROR]${RST}") ;;
            initializing)    segs+=("${DIM}[INIT]${RST}") ;;
            authenticating)  segs+=("${C_GOLD}[AUTH]${RST}") ;;
            *)               segs+=("${C_GREEN}${BOLD}[READY]${RST}") ;;
        esac
    fi

    # 2. Robot / Guarded-Auto badge
    case "$robot_mode" in
        auto)   segs+=("${C_CYAN}ROBOT:${remote_host}${RST} ${C_GREEN}${BOLD}AUTO${RST}") ;;
        strict) segs+=("${C_GOLD}ROBOT:${remote_host}${RST} ${C_GOLD}${BOLD}STRICT${RST}") ;;
        sshfs)  segs+=("${C_PURPLE}SSHFS:${remote_host}${RST}") ;;
    esac

    # 3. Git branch / worktree
    if [[ -n "$branch" ]]; then
        b_disp="$branch"
        if [[ "$term_width" =~ ^[0-9]+$ ]] && (( 10#$term_width < 100 && ${#b_disp} > 26 )); then
            b_disp="${b_disp:0:23}..."
        fi
        segs+=("${C_PURPLE}${repo_tag}:${b_disp}${RST}")
    fi

    # 4. Compact alert ONLY when context >= 75% (built-in divider already shows normal ctx%)
    if [[ -n "$ctx_pct" && "$ctx_pct" != "null" ]]; then
        ctx_int="${ctx_pct%%.*}"
        if [[ "$ctx_int" =~ ^[0-9]+$ ]]; then
            if (( 10#$ctx_int >= 85 )); then
                segs+=("${C_RED}${BOLD}CTX:$((10#$ctx_int))% !/compact${RST}")
            elif (( 10#$ctx_int >= 75 )); then
                segs+=("${C_GOLD}CTX:$((10#$ctx_int))% /compact${RST}")
            fi
        fi
    fi

    # 5. Dynamic activity counters (shown ONLY when active)
    act=()
    [[ "${task_count:-0}" =~ ^[1-9][0-9]*$ ]] && act+=("${C_CYAN}tasks:${task_count}${RST}")
    [[ "${running_subagents:-0}" =~ ^[1-9][0-9]*$ ]] && act+=("${C_PURPLE}agents:${running_subagents}${RST}")
    [[ "${pending_input:-0}" =~ ^[1-9][0-9]*$ ]] && act+=("${C_GOLD}queued:${pending_input}${RST}")
    if (( ${#act[@]} > 0 )); then
        a_str="${act[0]}"
        for (( idx = 1; idx < ${#act[@]}; idx++ )); do a_str+=" ${act[idx]}"; done
        segs+=("$a_str")
    fi

    out="${segs[0]}"
    for (( idx = 1; idx < ${#segs[@]}; idx++ )); do
        out+="${SEP}${segs[idx]}"
    done
    printf '%s\n' "$out"
    exit 0
fi

# ---------------------------------------------------------------------------
# Plain-text format for Claude Code & unit tests (test_config_hub.py compatible)
# ---------------------------------------------------------------------------
skill_names=""
for sdir in "${HOME}/.gemini/config/skills" "${HOME}/.claude/skills" "${HOME}/.agents/skills"; do
    if [[ -d "$sdir" ]]; then
        for d in "$sdir"/*/; do
            [[ -f "${d}SKILL.md" ]] && skill_names+="$(basename -- "$d")"$'\n'
        done
    fi
done
skill_count=0
if [[ -n "$skill_names" ]]; then
    skill_count="$(printf '%s' "$skill_names" | sort -u | wc -l | tr -d ' ')"
fi

ctx_str=""
if [[ -n "$ctx_pct" && "$ctx_pct" != "null" ]]; then
    ctx_int="${ctx_pct%%.*}"
    if [[ "$ctx_int" =~ ^[0-9]+$ ]]; then
        ctx_num=$((10#$ctx_int))
        if (( ctx_num >= 70 )); then
            ctx_str="CTX:${ctx_num}%(!/compact)"
        else
            ctx_str="CTX:${ctx_num}%"
        fi
    else
        ctx_str="CTX:${ctx_pct}%"
    fi
fi

parts=()
[[ -n "$model" && "$model" != "unknown" ]] && parts+=("$model")
[[ -n "$mode" ]] && parts+=("mode:$mode")
[[ -n "$ctx_str" ]] && parts+=("$ctx_str")
[[ -n "$branch" ]] && parts+=("${repo_tag}:${branch}")
(( skill_count > 0 )) && parts+=("skills:${skill_count}")
[[ -n "$robot_badge" ]] && parts+=("[${robot_badge}]")

if (( ${#parts[@]} == 0 )); then
    printf 'AI ready\n'
else
    out="${parts[0]}"
    for (( i = 1; i < ${#parts[@]}; i++ )); do
        out+=" | ${parts[i]}"
    done
    printf '%s\n' "$out"
fi
