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

# strip_trailing_slash <路径>: 非根路径去掉尾斜杠
strip_trailing_slash() {
    local p="$1"
    while [[ "$p" != "/" && "$p" == */ ]]; do p="${p%/}"; done
    printf '%s' "$p"
}

# resume_hint <工具名> <目录> <恢复参数...>: 目录在挂载点下时给出经 bin/ai_remote 恢复的命令
resume_hint() {
    local t="$1" dir="$2" base rel host proj; shift 2
    dir="$(strip_trailing_slash "$dir")"
    [[ -z "$dir" || "$dir" == "?" ]] && dir="."
    for base in "$MOUNT_BASE" "$SRC_BASE"; do      # sshfs 挂载点或 sync 本地工作区
        base="$(strip_trailing_slash "$base")"
        [[ -n "$base" && "$dir" == "$base"/*/* ]] || continue
        rel="${dir#"$base"/}"
        if [[ "$rel" != */*/* ]]; then
            host="${rel%%/*}"
            proj="${rel#*/}"
            if [[ -n "$host" && -n "$proj" ]]; then
                echo "      恢复: $ROOT/bin/ai_remote $t open ${host}:${proj} -- $*"
                return
            fi
        fi
    done
    local qdir; qdir="$(printf '%q' "$dir")"
    echo "      恢复: cd $qdir && $t $*"
}

# clip: 合并为一行、去首尾空白并按字符(不是字节)截到 60 个字
clip() { local s; s="$(tr '\r\n\t' '   ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"; printf '%s' "${s:0:60}"; }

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
        first="$(jq -r 'select(.type == "user")
                       | (.message.content | if type == "string" then .
                          elif type == "array" then (.[] | select(type == "object" and .type == "text" and (.text | type) == "string") | .text)
                          else empty end)
                       | gsub("[\r\n\t]+"; " ") | sub("^ +"; "") | sub(" +$"; "")
                       | select(length > 0 and (startswith("<") | not))' "$f" 2>/dev/null | head -1 | clip)"
        printf '  %s  %s  %s\n      %s\n' "$(date -r "$f" '+%F %H:%M')" "$id" "${cwd:-?}" "${first:-(无文本提示)}"
        resume_hint claude "${cwd:-.}" --resume "$id"
        i=$((i + 1)); (( i >= n )) && break
    done <<<"$files"
    (( i > 0 )) || echo "   (没有匹配的对话)"
}

list_codex() {
    echo "== Codex(记录 ${CODEX_DIR/#$HOME/\~}/sessions 与 archived_sessions;不自动删除)"
    local files f i=0 cat
    files=$(find "$CODEX_DIR/sessions" "$CODEX_DIR/archived_sessions" -name 'rollout-*.jsonl*' -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2-)
    [[ -n "$files" ]] || { echo "   (没有记录)"; return; }
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        # shellcheck disable=SC2209  # 变量保存的是命令名(cat 或 zstdcat),不是命令输出
        cat=cat; [[ "$f" == *.zst ]] && { command -v zstdcat >/dev/null || continue; cat=zstdcat; }
        # 避免 pipefail 下 cat|grep -qF 对 >64KB 文件提前退出触发 SIGPIPE(141) 误过滤匹配对话
        if [[ -n "$kw" ]]; then
            if [[ "$f" == *.zst ]]; then
                (set +o pipefail; zstdcat "$f" 2>/dev/null | grep -qF -- "$kw") || continue
            else
                grep -qF -- "$kw" "$f" 2>/dev/null || continue
            fi
        fi
        local meta id cwd first
        meta="$($cat "$f" 2>/dev/null | head -1)"
        id="$(jq -r '.payload.id // empty' <<<"$meta" 2>/dev/null)"
        cwd="$(jq -r '.payload.cwd // empty' <<<"$meta" 2>/dev/null)"
        first="$($cat "$f" 2>/dev/null | jq -r 'select(.type == "response_item" and .payload.type == "message" and .payload.role == "user")
                       | (.payload.content[]? | select(type == "object" and (.text | type) == "string") | .text)
                       | gsub("[\r\n\t]+"; " ") | sub("^ +"; "") | sub(" +$"; "")
                       | select(length > 0 and ((startswith("<") or startswith("#")) | not))' 2>/dev/null | head -1 | clip)"
        printf '  %s  %s  %s\n      %s\n' "$(date -r "$f" '+%F %H:%M')" "${id:-?}" "${cwd:-?}" "${first:-(无文本提示)}"
        resume_hint codex "${cwd:-.}" resume "${id:-}"
        i=$((i + 1)); (( i >= n )) && break
    done <<<"$files"
    (( i > 0 )) || echo "   (没有匹配的对话)"
}

list_agy() {
    echo "== agy(提示词记录 ${AGY_DIR/#$HOME/\~}/history.jsonl,索引 conversation_summaries.db)"
    local h="$AGY_DIR/history.jsonl" sdb="$AGY_DIR/conversation_summaries.db"
    [[ -r "$h" || -r "$sdb" ]] || { echo "   (没有记录)"; return; }
    local rows=""
    if command -v python3 >/dev/null 2>&1; then
        rows="$(python3 -I - "$AGY_DIR" "$n" "$kw" <<'PY' 2>/dev/null
import datetime as dt
import json
import pathlib
import re
import sqlite3
import sys
from urllib.parse import unquote

agy_dir = pathlib.Path(sys.argv[1])
limit = int(sys.argv[2])
kw = sys.argv[3]

def clean(text: str) -> str:
    return re.sub(r"[\r\n\t\s]+", " ", str(text or "")).strip()

def is_bare_slash(text: str) -> bool:
    s = text.strip()
    return bool(s) and s.startswith("/") and (" " not in s) and ("\n" not in s)

def parse_iso_ts(raw: str) -> float:
    s = str(raw or "").strip()
    if not s or s.startswith("0001-"):
        return 0.0
    s = re.sub(r"(\.\d{6})\d+", r"\1", s).replace("Z", "+00:00")
    try:
        d = dt.datetime.fromisoformat(s)
        if d.tzinfo is None:
            d = d.replace(tzinfo=dt.timezone.utc)
        return d.timestamp()
    except Exception:
        return 0.0

def parse_ws_uris(raw: str) -> str:
    s = str(raw or "").strip()
    if not s:
        return ""
    try:
        uris = json.loads(s)
    except Exception:
        return ""
    if not isinstance(uris, list):
        return ""
    for u in uris:
        if isinstance(u, str) and u.startswith("file://"):
            return unquote(u[len("file://"):])
        if isinstance(u, str) and u:
            return u
    return ""

def fmt_epoch(ts: float) -> str:
    if not ts or ts <= 0:
        return "0000-00-00 00:00"
    try:
        return dt.datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M")
    except (ValueError, OverflowError, OSError):
        return "0000-00-00 00:00"

convs: dict[str, dict] = {}
hist = agy_dir / "history.jsonl"
if hist.is_file():
    grouped: dict[str, list[tuple[float, str, str]]] = {}
    try:
        with hist.open("r", encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except Exception:
                    continue
                if not isinstance(obj, dict):
                    continue
                raw_cid = obj.get("conversationId")
                cid = clean(raw_cid) if isinstance(raw_cid, str) else ""
                if not cid:
                    continue
                ts_raw = obj.get("timestamp")
                if isinstance(ts_raw, (int, float)) and not isinstance(ts_raw, bool):
                    if ts_raw > 1e15:
                        ts = ts_raw / 1_000_000.0
                    elif ts_raw > 1e12:
                        ts = ts_raw / 1000.0
                    else:
                        ts = float(ts_raw)
                else:
                    ts = 0.0
                disp = str(obj.get("display") or "")
                ws = clean(obj.get("workspace") or "")
                grouped.setdefault(cid, []).append((ts, disp, ws))
    except OSError:
        pass
    for cid, items in grouped.items():
        items.sort(key=lambda x: x[0])
        last_ts = max(x[0] for x in items)
        ws = next((x[2] for x in items if x[2]), "")
        first = next((x[1] for x in items if clean(x[1]) and not is_bare_slash(x[1])), "")
        all_text = "\n".join(x[1] for x in items if x[1])
        convs[cid] = {
            "id": cid,
            "last": last_ts,
            "ws": ws,
            "first": first,
            "kw_hit": (kw in all_text) if kw else True,
            "from_hist": True,
        }

sdb = agy_dir / "conversation_summaries.db"
if sdb.is_file():
    try:
        uri = f"{sdb.resolve().as_uri()}?mode=ro"
        con = sqlite3.connect(uri, uri=True, timeout=1.0)
        cur = con.cursor()
        fts_hits: set[str] = set()
        if kw:
            try:
                for (cid,) in cur.execute(
                    "SELECT DISTINCT conversation_id FROM conversations_fts WHERE "
                    "instr(ifnull(title,''), ?) > 0 OR instr(ifnull(user_body,''), ?) > 0 OR instr(ifnull(agent_body,''), ?) > 0",
                    (kw, kw, kw),
                ):
                    c = clean(cid)
                    if c:
                        fts_hits.add(c)
            except sqlite3.Error:
                pass
        try:
            rows_db = cur.execute(
                "SELECT conversation_id, title, preview, last_modified_time, workspace_uris, nesting_depth, parent_conversation_id, step_count "
                "FROM conversation_summaries"
            ).fetchall()
        except sqlite3.Error:
            rows_db = []
        con.close()
        for raw_cid, title, preview, lmt, ws_uris, depth, parent_id, step_count in rows_db:
            cid = clean(raw_cid)
            if not cid:
                continue
            is_sub = bool(depth and depth > 0) or bool(parent_id)
            if is_sub and cid not in convs:
                continue
            title_c = clean(title)
            preview_c = clean(preview)
            ts = parse_iso_ts(lmt)
            if ts <= 0:
                db_file = agy_dir / "conversations" / f"{cid}.db"
                if db_file.is_file():
                    ts = db_file.stat().st_mtime
            ws = clean(parse_ws_uris(ws_uris))
            if cid not in convs:
                if (step_count or 0) <= 0 and not title_c and not preview_c:
                    continue
                summary = preview_c or title_c or "(无文本提示)"
                hit = (not kw) or (kw in title_c) or (kw in preview_c) or (cid in fts_hits)
                convs[cid] = {
                    "id": cid,
                    "last": ts,
                    "ws": ws,
                    "first": summary,
                    "kw_hit": hit,
                    "from_hist": False,
                }
            else:
                c = convs[cid]
                if ts > c["last"]:
                    c["last"] = ts
                if not c["ws"] and ws:
                    c["ws"] = ws
                if not c["first"]:
                    c["first"] = preview_c or title_c
                if kw and not c["kw_hit"]:
                    if (kw in title_c) or (kw in preview_c) or (cid in fts_hits):
                        c["kw_hit"] = True
    except (sqlite3.Error, OSError):
        pass

matched = [c for c in convs.values() if c["kw_hit"]]
matched.sort(key=lambda c: c["last"], reverse=True)
for c in matched[:limit]:
    tstr = fmt_epoch(c["last"])
    ws = clean(c["ws"]) or "?"
    first = clean(c["first"])
    if not first:
        first = "(只有命令)" if c["from_hist"] else "(无文本提示)"
    cid = clean(c["id"])
    print(f"{tstr}\t{cid}\t{ws}\t{first[:60]}")
PY
)"
    else
        # 降级路径(无 python3): 仅解析 history.jsonl;先压平字段、过滤空白 ID、再按对话数截取
        if [[ ! -r "$h" ]]; then
            echo "   (缺少 history.jsonl 且未安装 python3,无法读取 conversation_summaries.db)"
            return
        fi
        rows="$(jq -R 'fromjson? // empty | select(type == "object")' "$h" 2>/dev/null | jq -rs --arg kw "$kw" --argjson n "$n" '
            map(
                select((.conversationId | type) == "string")
                | .conversationId = (.conversationId | gsub("[\r\n\t ]+"; " ") | sub("^ +"; "") | sub(" +$"; ""))
                | select((.conversationId | length) > 0)
                | .display = (.display // "" | tostring)
                | .ts = (if (.timestamp | type) == "number" then (if .timestamp > 1e15 then (.timestamp / 1000000) elif .timestamp > 1e12 then (.timestamp / 1000) else .timestamp end) else 0 end)
            )
            | group_by(.conversationId)
            | map(sort_by(.ts))
            | map(select($kw == "" or (map(.display) | join("\n") | contains($kw))))
            | map({
                id: .[0].conversationId,
                last: (map(.ts) | max),
                ws: ((map(select((.workspace // "" | tostring | gsub("[\r\n\t ]+"; "") | length) > 0)) | .[0].workspace) // "?" | tostring | gsub("[\r\n\t]+"; " ")),
                first: ((map(.display | gsub("[\r\n\t]+"; " ") | sub("^ +"; "") | sub(" +$"; "")) | map(select(length > 0 and ((startswith("/") and (contains(" ") | not)) | not))) | .[0]) // "(只有命令)")
              })
            | sort_by(-.last) | .[:$n] | .[]
            | "\(.last | strflocaltime("%F %H:%M"))\t\(.id)\t\(.ws)\t\(.first)"' 2>/dev/null)"
    fi
    [[ -n "$rows" ]] || { echo "   (没有匹配的对话)"; return; }
    local t id ws first hint_ws
    while IFS=$'\t' read -r t id ws first; do
        [[ -n "$id" ]] || continue
        printf '  %s  %s  %s\n      %s\n' "$t" "$id" "$ws" "$(clip <<<"$first")"
        [[ -z "$ws" || "$ws" == "?" ]] && hint_ws="." || hint_ws="$ws"
        resume_hint agy "$hint_ws" -r "$id"
    done <<<"$rows"
}

[[ -n "$kw" ]] && echo "关键词: $kw"
case "$tool" in
    claude) list_claude ;;
    codex)  list_codex ;;
    agy)    list_agy ;;
    all)    list_claude; echo; list_codex; echo; list_agy ;;
esac
