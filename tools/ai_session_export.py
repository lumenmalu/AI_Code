#!/usr/bin/env python3
"""
Universal Single-Session Markdown Exporter (`bin/ai_session_export`)
Exports any single conversation from Antigravity CLI (`agy`), Claude Code (`claude`),
or OpenAI Codex CLI (`codex`) into a clean, readable, secret-masked Markdown document.

Default destination:
  - <AI_Code>/session_exports/local_only/  (DEFAULT, git-ignored, mode 0700/0600)
  - <AI_Code>/session_exports/shared/      (--shared / --commit, git-tracked, mode 0755/0644, forces masking)

Zero third-party dependencies (Python 3.11+ stdlib; optional `zstdcat` for compressed Codex logs).
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[1]

# ----------------------------- Secret Masking -----------------------------

SECRET_PATTERNS = [
    # Key=value / JSON / TOML / header secrets
    (
        re.compile(r'((?:api[_-]?key|token|secret|password|passwd|authorization|access[_-]?token|private[_-]?key)\s*[=:]\s*["\']?)([A-Za-z0-9_\-\.+/]{8,})(["\']?)', re.I),
        r"\1***MASKED***\3",
    ),
    # Bearer tokens
    (re.compile(r"(\bBearer\s+)[^\s\"',}]+", re.I), r"\g<1>***MASKED***"),
    # URL userinfo (https://user:pass@host)
    (re.compile(r"(://[^/\s:@\"']+:)[^@\s\"']+(@)"), r"\g<1>***MASKED***\g<2>"),
    # URL query parameters (?key=..., &token=...)
    (re.compile(r"([?&](?:key|api_key|apikey|token|access_token|sig|signature|password)=)[^&\s\"']+", re.I), r"\g<1>***MASKED***"),
    # CLI flags (--token xxx, --api-key=xxx)
    (re.compile(r"(--?(?:api[_-]?key|token|secret|password|passwd|auth[_-]?token)(?:=|\s+))([^\s\"',\]}]+)", re.I), r"\g<1>***MASKED***"),
    # Known vendor token shapes
    (re.compile(r"\b(sk-(?:proj-|ant-)?[A-Za-z0-9_\-]{12,})\b"), "***MASKED_KEY***"),
    (re.compile(r"\b(gh[pousr]_[A-Za-z0-9_]{12,}|github_pat_[A-Za-z0-9_]{12,})\b"), "***MASKED_GH_TOKEN***"),
    (re.compile(r"\b(xox[abprs]-[A-Za-z0-9\-]{10,})\b"), "***MASKED_SLACK_TOKEN***"),
    (re.compile(r"\b(AKIA[0-9A-Z]{12,})\b"), "***MASKED_AWS_KEY***"),
    (re.compile(r"\b(AIza[0-9A-Za-z_\-]{20,})\b"), "***MASKED_GOOGLE_KEY***"),
    # remote-guard confirmation token
    (re.compile(r"\b(RC_CONFIRM=)[0-9a-f]{8,}\b"), r"\1***MASKED***"),
]


def mask_secrets(text: str) -> str:
    out = text
    for pat, repl in SECRET_PATTERNS:
        out = pat.sub(repl, out)
    return out


# ----------------------------- Path Resolution -----------------------------

def get_dirs() -> dict[str, Path]:
    home = Path.home()
    export_root = Path(os.environ.get("AI_SESSION_EXPORT_ROOT", str(REPO_ROOT / "session_exports"))).expanduser()
    return {
        "agy": Path(os.environ.get("AGY_DIR", str(home / ".gemini" / "antigravity-cli"))).expanduser(),
        "claude": Path(os.environ.get("CLAUDE_CONFIG_DIR", str(home / ".claude"))).expanduser(),
        "codex": Path(os.environ.get("CODEX_HOME", str(home / ".codex"))).expanduser(),
        "export_local": export_root / "local_only",
        "export_shared": export_root / "shared",
    }


def atomic_write_file(path: Path, content: str, private: bool = True) -> None:
    if path.is_symlink():
        raise SystemExit(f"安全拒绝：目标输出路径是符号链接，拒绝写入: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    dir_mode = 0o700 if private else 0o755
    file_mode = 0o600 if private else 0o644
    try:
        os.chmod(path.parent, dir_mode)
    except OSError:
        pass
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    try:
        fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, file_mode)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
        os.chmod(tmp, file_mode)
        os.replace(tmp, path)
    finally:
        if tmp.exists():
            tmp.unlink(missing_ok=True)


def slugify(text: str, max_len: int = 36) -> str:
    first_line = (text or "").strip().splitlines()[0] if (text or "").strip() else ""
    cleaned = re.sub(r"[^\w\u4e00-\u9fff\-]+", "_", first_line).strip("_")
    return cleaned[:max_len] or "session"


def fmt_ts(raw: Any) -> str:
    if raw is None:
        return ""
    if isinstance(raw, (int, float)):
        val = raw / 1000.0 if raw > 1e12 else float(raw)
        return dt.datetime.fromtimestamp(val).strftime("%Y-%m-%d %H:%M:%S")
    s = str(raw).strip()
    if not s:
        return ""
    try:
        parsed = dt.datetime.fromisoformat(s.replace("Z", "+00:00"))
        return parsed.astimezone().strftime("%Y-%m-%d %H:%M:%S")
    except Exception:
        return s[:19]


def read_jsonl(path: Path) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    if path.suffix == ".zst":
        if not shutil.which("zstdcat"):
            raise RuntimeError(f"Cannot read {path}: zstdcat not installed")
        proc = subprocess.run(["zstdcat", str(path)], capture_output=True, text=True, check=True)
        lines = proc.stdout.splitlines()
    else:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
            if isinstance(obj, dict):
                records.append(obj)
        except Exception:
            continue
    return records


# ----------------------------- Session Discovery -----------------------------

def discover_agy_sessions(agy_dir: Path) -> list[dict[str, Any]]:
    brain_dir = agy_dir / "brain"
    if not brain_dir.exists():
        return []
    ws_map: dict[str, str] = {}
    hist = agy_dir / "history.jsonl"
    if hist.exists():
        for rec in read_jsonl(hist):
            cid = rec.get("conversationId")
            ws = rec.get("workspace")
            if cid and ws:
                ws_map[cid] = ws

    sessions: list[dict[str, Any]] = []
    for entry in brain_dir.iterdir():
        if not entry.is_dir():
            continue
        logs_dir = entry / ".system_generated" / "logs"
        full_log = logs_dir / "transcript_full.jsonl"
        compact_log = logs_dir / "transcript.jsonl"
        log_path = (
            full_log
            if (full_log.exists() and full_log.stat().st_size > 0)
            else (compact_log if compact_log.exists() else None)
        )
        if not log_path:
            continue
        sessions.append({
            "tool": "agy",
            "id": entry.name,
            "path": log_path,
            "mtime": log_path.stat().st_mtime,
            "workspace": ws_map.get(entry.name, ""),
        })
    sessions.sort(key=lambda s: s["mtime"], reverse=True)
    return sessions


def discover_claude_sessions(claude_dir: Path) -> list[dict[str, Any]]:
    proj_dir = claude_dir / "projects"
    if not proj_dir.exists():
        return []
    sessions: list[dict[str, Any]] = []
    for f in proj_dir.glob("*/*.jsonl"):
        if not f.is_file():
            continue
        sessions.append({
            "tool": "claude",
            "id": f.stem,
            "path": f,
            "mtime": f.stat().st_mtime,
            "workspace": "",
        })
    sessions.sort(key=lambda s: s["mtime"], reverse=True)
    return sessions


def discover_codex_sessions(codex_dir: Path) -> list[dict[str, Any]]:
    sessions: list[dict[str, Any]] = []
    for sub in ("sessions", "archived_sessions"):
        root = codex_dir / sub
        if not root.exists():
            continue
        for f in root.rglob("rollout-*.jsonl*"):
            if not f.is_file():
                continue
            name = f.name
            if name.endswith(".jsonl.zst"):
                stem = name[:-10]
            elif name.endswith(".jsonl"):
                stem = name[:-6]
            else:
                continue
            m = re.search(r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$", stem, re.I)
            sid = m.group(1) if m else stem
            sessions.append({
                "tool": "codex",
                "id": sid,
                "path": f,
                "mtime": f.stat().st_mtime,
                "workspace": "",
            })
    sessions.sort(key=lambda s: s["mtime"], reverse=True)
    return sessions


def discover_all_sessions(dirs: dict[str, Path], tool_filter: str = "all") -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    if tool_filter in ("all", "agy", "antigravity"):
        out.extend(discover_agy_sessions(dirs["agy"]))
    if tool_filter in ("all", "claude"):
        out.extend(discover_claude_sessions(dirs["claude"]))
    if tool_filter in ("all", "codex"):
        out.extend(discover_codex_sessions(dirs["codex"]))
    out.sort(key=lambda s: s["mtime"], reverse=True)
    return out


# ----------------------------- Parsers -----------------------------

def extract_agy_user_text(raw: str) -> str:
    m = re.search(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", raw, re.S)
    if m:
        return m.group(1).strip()
    cleaned = re.sub(r"<ADDITIONAL_METADATA>.*?</ADDITIONAL_METADATA>", "", raw, flags=re.S)
    cleaned = re.sub(r"<CONTEXT_SUMMARY>.*?</CONTEXT_SUMMARY>", "", cleaned, flags=re.S)
    return cleaned.strip()


def parse_agy_session(meta: dict[str, Any]) -> dict[str, Any]:
    records = read_jsonl(meta["path"])
    events: list[dict[str, Any]] = []
    models: set[str] = set()
    total_in = 0
    total_out = 0
    first_ts = ""
    last_ts = ""

    for rec in records:
        ts = fmt_ts(rec.get("created_at"))
        if ts:
            if not first_ts:
                first_ts = ts
            last_ts = ts

        rtype = rec.get("type", "")
        src = rec.get("source", "")
        if rtype == "USER_INPUT" and src == "USER_EXPLICIT":
            text = extract_agy_user_text(str(rec.get("content", "")))
            if text:
                events.append({"kind": "user", "ts": ts, "text": text})
        elif rtype == "PLANNER_RESPONSE":
            if rec.get("model"):
                models.add(str(rec["model"]))
            total_in += int(rec.get("input_tokens") or 0)
            total_out += int(rec.get("output_tokens") or 0)
            content = str(rec.get("content") or "").strip()
            thinking = str(rec.get("thinking") or "").strip()
            tool_calls = rec.get("tool_calls")
            tool_summary = str(tool_calls).strip() if tool_calls else ""
            if content or thinking or tool_summary:
                events.append({
                    "kind": "assistant",
                    "ts": ts,
                    "model": str(rec.get("model") or ""),
                    "text": content,
                    "thinking": thinking,
                    "tools": tool_summary,
                })
        elif rtype == "GENERIC":
            out_txt = str(rec.get("content") or "").strip()
            if out_txt:
                events.append({"kind": "tool_output", "ts": ts, "text": out_txt})
        elif rtype == "CHECKPOINT":
            events.append({"kind": "checkpoint", "ts": ts, "text": "Context Compact Checkpoint"})

    return {
        "tool": "agy",
        "id": meta["id"],
        "source_path": str(meta["path"]),
        "workspace": meta.get("workspace", ""),
        "first_ts": first_ts,
        "last_ts": last_ts,
        "models": sorted(models),
        "tokens": {"input": total_in, "output": total_out},
        "events": events,
    }


def parse_claude_session(meta: dict[str, Any]) -> dict[str, Any]:
    records = read_jsonl(meta["path"])
    events: list[dict[str, Any]] = []
    models: set[str] = set()
    workspace = ""
    first_ts = ""
    last_ts = ""

    for rec in records:
        ts = fmt_ts(rec.get("timestamp"))
        if ts:
            if not first_ts:
                first_ts = ts
            last_ts = ts
        if not workspace and rec.get("cwd"):
            workspace = str(rec["cwd"])

        rtype = rec.get("type", "")
        msg = rec.get("message")
        if not isinstance(msg, dict):
            continue

        if rtype == "user":
            content = msg.get("content")
            if isinstance(content, str):
                txt = content.strip()
                if txt and not txt.startswith("<local-command") and not txt.startswith("<command-name>"):
                    events.append({"kind": "user", "ts": ts, "text": txt})
            elif isinstance(content, list):
                text_parts: list[str] = []
                tool_outs: list[str] = []
                for blk in content:
                    if not isinstance(blk, dict):
                        continue
                    btype = blk.get("type")
                    if btype == "text" and blk.get("text"):
                        t = str(blk["text"]).strip()
                        if t and not t.startswith("<"):
                            text_parts.append(t)
                    elif btype == "tool_result":
                        tr = blk.get("content", "")
                        if isinstance(tr, list):
                            tr = "\n".join(str(x.get("text", "")) for x in tr if isinstance(x, dict))
                        if str(tr).strip():
                            tool_outs.append(str(tr).strip())
                if text_parts:
                    events.append({"kind": "user", "ts": ts, "text": "\n\n".join(text_parts)})
                for to in tool_outs:
                    events.append({"kind": "tool_output", "ts": ts, "text": to})

        elif rtype == "assistant":
            model = str(msg.get("model") or "")
            if model:
                models.add(model)
            content = msg.get("content")
            if isinstance(content, str) and content.strip():
                events.append({"kind": "assistant", "ts": ts, "model": model, "text": content.strip(), "thinking": "", "tools": ""})
            elif isinstance(content, list):
                text_parts = []
                think_parts = []
                tool_parts = []
                for blk in content:
                    if not isinstance(blk, dict):
                        continue
                    btype = blk.get("type")
                    if btype == "text" and blk.get("text"):
                        text_parts.append(str(blk["text"]).strip())
                    elif btype == "thinking" and blk.get("thinking"):
                        think_parts.append(str(blk["thinking"]).strip())
                    elif btype == "tool_use":
                        tname = blk.get("name", "tool")
                        targs = json.dumps(blk.get("input", {}), ensure_ascii=False)
                        tool_parts.append(f"{tname}({targs[:300]})")
                if text_parts or think_parts or tool_parts:
                    events.append({
                        "kind": "assistant",
                        "ts": ts,
                        "model": model,
                        "text": "\n\n".join(text_parts),
                        "thinking": "\n\n".join(think_parts),
                        "tools": "\n".join(tool_parts),
                    })

    return {
        "tool": "claude",
        "id": meta["id"],
        "source_path": str(meta["path"]),
        "workspace": workspace,
        "first_ts": first_ts,
        "last_ts": last_ts,
        "models": sorted(models),
        "tokens": {},
        "events": events,
    }


def parse_codex_session(meta: dict[str, Any]) -> dict[str, Any]:
    records = read_jsonl(meta["path"])
    events: list[dict[str, Any]] = []
    models: set[str] = set()
    workspace = ""
    session_id = meta["id"]
    first_ts = ""
    last_ts = ""

    for rec in records:
        ts = fmt_ts(rec.get("timestamp"))
        if ts:
            if not first_ts:
                first_ts = ts
            last_ts = ts

        rtype = rec.get("type", "")
        payload = rec.get("payload")
        if not isinstance(payload, dict):
            continue

        if rtype == "session_meta":
            if payload.get("id"):
                session_id = str(payload["id"])
            if payload.get("cwd"):
                workspace = str(payload["cwd"])
            if payload.get("model"):
                models.add(str(payload["model"]))
        elif rtype == "turn_context":
            if payload.get("model"):
                models.add(str(payload["model"]))
            if not workspace and payload.get("cwd"):
                workspace = str(payload["cwd"])
        elif rtype == "response_item":
            ptype = payload.get("type", "")
            role = payload.get("role", "")
            if ptype == "message" and role in ("user", "assistant"):
                parts: list[str] = []
                for blk in payload.get("content", []) or []:
                    if isinstance(blk, dict) and blk.get("text"):
                        parts.append(str(blk["text"]).strip())
                txt = "\n\n".join(p for p in parts if p).strip()
                if not txt:
                    continue
                if role == "user":
                    if txt.startswith("<environment_context>") or txt.startswith("# AGENTS.md"):
                        continue
                    events.append({"kind": "user", "ts": ts, "text": txt})
                else:
                    events.append({"kind": "assistant", "ts": ts, "model": "", "text": txt, "thinking": "", "tools": ""})
            elif ptype == "reasoning":
                summary = payload.get("summary") or []
                rtext = "\n".join(str(x.get("text", "")) for x in summary if isinstance(x, dict)).strip()
                if rtext:
                    events.append({"kind": "assistant", "ts": ts, "model": "", "text": "", "thinking": rtext, "tools": ""})
            elif ptype in ("function_call", "custom_tool_call"):
                tname = payload.get("name", "tool")
                targs = str(payload.get("arguments") or payload.get("input") or "")[:300]
                events.append({"kind": "assistant", "ts": ts, "model": "", "text": "", "thinking": "", "tools": f"{tname}({targs})"})
            elif ptype in ("function_call_output", "custom_tool_call_output"):
                out_txt = str(payload.get("output") or "").strip()
                if out_txt:
                    events.append({"kind": "tool_output", "ts": ts, "text": out_txt})

    return {
        "tool": "codex",
        "id": session_id,
        "source_path": str(meta["path"]),
        "workspace": workspace,
        "first_ts": first_ts,
        "last_ts": last_ts,
        "models": sorted(models),
        "tokens": {},
        "events": events,
    }


# ----------------------------- Markdown Renderer -----------------------------

def render_markdown(
    parsed: dict[str, Any],
    include_thinking: bool = False,
    include_tools: bool = False,
    mask: bool = True,
    bucket: str = "local_only",
    max_tool_chars: int = 1200,
) -> str:
    events = parsed["events"]
    user_turns = sum(1 for e in events if e["kind"] == "user")
    asst_replies = sum(1 for e in events if e["kind"] == "assistant" and e.get("text"))

    lines: list[str] = [
        f"# AI 会话导出记录（`{parsed['tool']}` / `{parsed['id']}`）",
        "",
        "## 会话元信息",
        "",
        f"- **工具**：`{parsed['tool']}`",
        f"- **会话 ID**：`{parsed['id']}`",
        f"- **归档分区**：`{bucket}`（{'可提交区' if bucket == 'shared' else '仅本机不提交'}）",
        f"- **工作目录**：`{parsed['workspace'] or '(未知)'}`",
        f"- **时间范围**：{parsed['first_ts'] or '?'} → {parsed['last_ts'] or '?'}",
        f"- **使用模型**：{', '.join(f'`{m}`' for m in parsed['models']) if parsed['models'] else '(未记录)'}",
        f"- **轮次统计**：用户提问 {user_turns} 轮，AI 可见回复 {asst_replies} 段",
        f"- **导出模式**：{'含思考过程' if include_thinking else '不含思考过程'} / {'含工具调用与输出' if include_tools else '仅对话正文'} / {'已自动脱敏' if mask else '未脱敏'}",
        f"- **原始日志**：`{parsed['source_path']}`",
        "",
        "---",
        "",
    ]

    turn_no = 0
    for ev in events:
        kind = ev["kind"]
        ts_badge = f" · `{ev['ts']}`" if ev.get("ts") else ""

        if kind == "user":
            turn_no += 1
            body = mask_secrets(ev["text"]) if mask else ev["text"]
            lines.append(f"## Round {turn_no} — User{ts_badge}")
            lines.append("")
            lines.append(body)
            lines.append("")

        elif kind == "assistant":
            has_visible = bool(ev.get("text"))
            has_think = include_thinking and bool(ev.get("thinking"))
            has_tools = include_tools and bool(ev.get("tools"))
            if not (has_visible or has_think or has_tools):
                continue

            model_badge = f" (`{ev['model']}`)" if ev.get("model") else ""
            lines.append(f"### Assistant{model_badge}{ts_badge}")
            lines.append("")
            if has_think:
                think_txt = mask_secrets(ev["thinking"]) if mask else ev["thinking"]
                lines.append("<details><summary>Thinking（点击展开）</summary>\n")
                lines.append(think_txt)
                lines.append("\n</details>\n")
            if has_tools:
                tool_txt = mask_secrets(ev["tools"]) if mask else ev["tools"]
                if len(tool_txt) > max_tool_chars:
                    tool_txt = tool_txt[:max_tool_chars] + "\n... (truncated)"
                lines.append("<details><summary>Tool Calls（点击展开）</summary>\n\n```text")
                lines.append(tool_txt)
                lines.append("```\n</details>\n")
            if has_visible:
                body = mask_secrets(ev["text"]) if mask else ev["text"]
                lines.append(body)
                lines.append("")

        elif kind == "tool_output" and include_tools:
            txt = mask_secrets(ev["text"]) if mask else ev["text"]
            if len(txt) > max_tool_chars:
                txt = txt[:max_tool_chars] + "\n... (truncated)"
            lines.append("<details><summary>Tool Output（点击展开）</summary>\n\n```text")
            lines.append(txt)
            lines.append("```\n</details>\n")

        elif kind == "checkpoint":
            lines.append(f"> --- **{ev['text']}**{ts_badge} ---")
            lines.append("")

    return "\n".join(lines).rstrip() + "\n"


# ----------------------------- CLI Entrypoint -----------------------------

def find_matching_session(sessions: list[dict[str, Any]], query: str | None, latest: bool) -> dict[str, Any]:
    if not sessions:
        raise SystemExit("未找到任何会话记录。")
    if latest or not query:
        return sessions[0]
    exact = [s for s in sessions if s["id"] == query]
    if len(exact) == 1:
        return exact[0]
    prefix = [s for s in sessions if s["id"].startswith(query) or query in s["id"]]
    if len(prefix) == 1:
        return prefix[0]
    if len(prefix) > 1:
        opts = "\n".join(f"  - [{s['tool']}] {s['id']} ({dt.datetime.fromtimestamp(s['mtime']).strftime('%Y-%m-%d %H:%M')})" for s in prefix[:10])
        raise SystemExit(f"ID 前缀 '{query}' 匹配到多个会话，请提供更长前缀或加 --tool：\n{opts}")
    raise SystemExit(f"未找到匹配的会话 ID: '{query}'（可用 --list 查看所有会话）。")


def cmd_list(sessions: list[dict[str, Any]], limit: int) -> int:
    if not sessions:
        print("未找到任何会话记录。")
        return 0
    print("| Time | Tool | Session ID | Workspace / Source | Export Command (default: local_only) |")
    print("|---|---|---|---|---|")
    for s in sessions[:limit]:
        tstr = dt.datetime.fromtimestamp(s["mtime"]).strftime("%Y-%m-%d %H:%M")
        ws = (s.get("workspace") or Path(s["path"]).parent.name).replace("|", "\\|")
        short_id = s["id"][:12]
        print(f"| {tstr} | `{s['tool']}` | `{s['id']}` | `{ws}` | `./bin/ai_session_export {short_id}` |")
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="ai_session_export",
        description="Export any single Antigravity (agy) / Claude Code / Codex session to clean Markdown inside AI_Code/session_exports/.",
    )
    p.add_argument("session_id", nargs="?", help="Full conversation ID or unique prefix (omit with --latest or --list).")
    p.add_argument("--tool", choices=["all", "agy", "antigravity", "claude", "codex"], default="all", help="Filter by AI tool (default: all).")
    p.add_argument("--latest", action="store_true", help="Export the most recently active session.")
    p.add_argument("--list", action="store_true", help="List available sessions with copy-pasteable export commands.")
    p.add_argument("-n", "--limit", type=int, default=15, help="Max sessions shown by --list (default: 15).")
    p.add_argument("--shared", "--commit", dest="shared", action="store_true", help="Export to git-tracked session_exports/shared/ (default: git-ignored session_exports/local_only/).")
    p.add_argument("--name", help="Optional custom topic slug for filename (e.g. --name ai_config_hub_design).")
    p.add_argument("-o", "--out", help="Explicit output Markdown path (overrides default session_exports/{local_only,shared}/).")
    p.add_argument("--stdout", action="store_true", help="Print Markdown to stdout instead of writing a file.")
    p.add_argument("--include-thinking", action="store_true", help="Include collapsible thinking blocks.")
    p.add_argument("--include-tools", action="store_true", help="Include collapsible tool calls & outputs.")
    p.add_argument("--full", action="store_true", help="Shortcut for --include-thinking --include-tools.")
    p.add_argument("--no-mask", action="store_true", help="Disable automatic secret/token masking (refused with --shared).")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.shared and args.no_mask:
        raise SystemExit("安全拒绝：导出到可提交目录 session_exports/shared/ 时不允许使用 --no-mask。")

    dirs = get_dirs()
    sessions = discover_all_sessions(dirs, tool_filter=args.tool)

    if args.list:
        return cmd_list(sessions, args.limit)

    if not args.session_id and not args.latest:
        raise SystemExit("请提供会话 ID（支持前缀），或使用 --latest / --list。运行 --help 查看示例。")

    target = find_matching_session(sessions, args.session_id, args.latest)
    parsers = {
        "agy": parse_agy_session,
        "claude": parse_claude_session,
        "codex": parse_codex_session,
    }
    parsed = parsers[target["tool"]](target)

    inc_think = args.include_thinking or args.full
    inc_tools = args.include_tools or args.full
    bucket = "shared" if args.shared else "local_only"
    md = render_markdown(
        parsed,
        include_thinking=inc_think,
        include_tools=inc_tools,
        mask=not args.no_mask,
        bucket=bucket,
    )
    if args.shared:
        # 可提交区自动去除本机家目录绝对路径，避免泄露本机用户名
        home_str = str(Path.home())
        if home_str and home_str != "/":
            md = md.replace(home_str, "~")

    if args.stdout:
        sys.stdout.write(md)
        return 0

    if args.out:
        out_path = Path(args.out).expanduser()
        private = not args.shared
    else:
        first_user = next((e["text"] for e in parsed["events"] if e["kind"] == "user"), "session")
        slug = slugify(args.name if args.name else first_user)
        date_str = (parsed["first_ts"] or dt.datetime.now().strftime("%Y-%m-%d"))[:10]
        mode_suffix = "_full" if (inc_think and inc_tools) else ("_think" if inc_think else ("_tools" if inc_tools else ""))
        fname = f"{date_str}_{parsed['tool']}_{parsed['id'][:8]}_{slug}{mode_suffix}.md"
        base_dir = dirs["export_shared"] if args.shared else dirs["export_local"]
        out_path = base_dir / fname
        if not out_path.resolve().is_relative_to(base_dir.resolve()):
            raise SystemExit(f"安全拒绝：输出路径越界: {out_path}")
        private = not args.shared

    atomic_write_file(out_path, md, private=private)
    tag = "可提交区 shared/" if args.shared else "仅本机不提交 local_only/"
    print(f"Exported [{parsed['tool']}] ({tag}) {parsed['id']} -> {out_path}")
    if args.shared:
        print("提示：已自动脱敏密钥/Token，提交到 Git 前仍请人工核对是否含私密主机名或内网路径。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
