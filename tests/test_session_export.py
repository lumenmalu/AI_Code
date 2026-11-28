#!/usr/bin/env python3
"""Offline unit tests for bin/ai_session_export across Antigravity (agy), Claude Code, and Codex."""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
EXPORTER = REPO_ROOT / "bin" / "ai_session_export"


def run_export(env_dirs: dict[str, Path], *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    env = {
        **os.environ,
        "AGY_DIR": str(env_dirs["agy"]),
        "CLAUDE_CONFIG_DIR": str(env_dirs["claude"]),
        "CODEX_HOME": str(env_dirs["codex"]),
        "AI_SESSION_EXPORT_ROOT": str(env_dirs["exports"]),
    }
    return subprocess.run([str(EXPORTER), *args], capture_output=True, text=True, check=check, env=env)


class TestSessionExport(unittest.TestCase):
    def _seed_sessions(self, root: Path) -> dict[str, Path]:
        dirs = {
            "agy": root / "agy",
            "claude": root / "claude",
            "codex": root / "codex",
            "exports": root / "session_exports",
        }

        # 1. Antigravity session
        agy_id = "11111111-aaaa-bbbb-cccc-222222222222"
        agy_logs = dirs["agy"] / "brain" / agy_id / ".system_generated" / "logs"
        agy_logs.mkdir(parents=True)
        (dirs["agy"] / "history.jsonl").write_text(
            json.dumps({"conversationId": agy_id, "workspace": "/tmp/demo_ws", "display": "hello"}) + "\n",
            encoding="utf-8",
        )
        agy_records = [
            {
                "type": "USER_INPUT",
                "source": "USER_EXPLICIT",
                "created_at": "2026-11-28T08:00:00Z",
                "content": "<USER_REQUEST>\n导出本次会话测试 sk-proj-secret1234567890abcdef\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>",
            },
            {
                "type": "PLANNER_RESPONSE",
                "source": "MODEL",
                "created_at": "2026-11-28T08:00:05Z",
                "model": "gemini-4-neon-high",
                "thinking": "Internal chain of thought here.",
                "tool_calls": "[{'name': 'read_file', 'args': {'Path': '/tmp/a'}}]",
                "content": "这是 Antigravity 的完整回复。",
                "input_tokens": 100,
                "output_tokens": 50,
            },
            {
                "type": "GENERIC",
                "source": "MODEL",
                "created_at": "2026-11-28T08:00:06Z",
                "content": "tool stdout content",
            },
            {
                "type": "CHECKPOINT",
                "created_at": "2026-11-28T08:01:00Z",
            },
        ]
        (agy_logs / "transcript_full.jsonl").write_text(
            "\n".join(json.dumps(r, ensure_ascii=False) for r in agy_records) + "\n",
            encoding="utf-8",
        )

        # 2. Claude session
        cl_id = "aaaaaaaa-1111-2222-3333-bbbbbbbbbbbb"
        cl_proj = dirs["claude"] / "projects" / "demo-proj"
        cl_proj.mkdir(parents=True)
        cl_records = [
            {
                "type": "user",
                "timestamp": "2026-11-28T07:00:00Z",
                "cwd": "/tmp/claude_ws",
                "message": {"role": "user", "content": "Claude 提问 api_key=MYSECRETTOKEN9999"},
            },
            {
                "type": "assistant",
                "timestamp": "2026-11-28T07:00:03Z",
                "message": {
                    "role": "assistant",
                    "model": "claude-opus-5-5",
                    "content": [
                        {"type": "thinking", "thinking": "Claude reasoning step"},
                        {"type": "tool_use", "name": "Bash", "input": {"command": "ls"}},
                        {"type": "text", "text": "Claude 回复内容。"},
                    ],
                },
            },
        ]
        (cl_proj / f"{cl_id}.jsonl").write_text(
            "\n".join(json.dumps(r, ensure_ascii=False) for r in cl_records) + "\n",
            encoding="utf-8",
        )

        # 3. Codex session
        cx_id = "cccccccc-4444-5555-6666-dddddddddddd"
        cx_dir = dirs["codex"] / "sessions" / "2026" / "11" / "28"
        cx_dir.mkdir(parents=True)
        cx_records = [
            {"type": "session_meta", "timestamp": "2026-11-28T06:00:00Z", "payload": {"id": cx_id, "cwd": "/tmp/codex_ws"}},
            {"type": "turn_context", "timestamp": "2026-11-28T06:00:01Z", "payload": {"model": "gpt-6-astra"}},
            {
                "type": "response_item",
                "timestamp": "2026-11-28T06:00:02Z",
                "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "<environment_context>skip</environment_context>"}]},
            },
            {
                "type": "response_item",
                "timestamp": "2026-11-28T06:00:03Z",
                "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Codex 问题测试"}]},
            },
            {
                "type": "response_item",
                "timestamp": "2026-11-28T06:00:05Z",
                "payload": {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "Codex 回复测试。"}]},
            },
        ]
        (cx_dir / f"rollout-2026-11-28T06-00-00-{cx_id}.jsonl").write_text(
            "\n".join(json.dumps(r, ensure_ascii=False) for r in cx_records) + "\n",
            encoding="utf-8",
        )

        return dirs

    def test_two_bucket_exports_masking_and_permissions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dirs = self._seed_sessions(Path(tmp))

            # --list shows all 3
            ls = run_export(dirs, "--list").stdout
            self.assertIn("11111111-aaaa", ls)
            self.assertIn("aaaaaaaa-1111", ls)
            self.assertIn("cccccccc-4444", ls)

            # Default export -> local_only/, mode 0600, masked, clean mode
            res = run_export(dirs, "11111111", "--name", "demo_clean")
            self.assertIn("local_only/", res.stdout)
            local_files = sorted((dirs["exports"] / "local_only").glob("*.md"))
            self.assertEqual(len(local_files), 1)
            f0 = local_files[0]
            self.assertIn("_demo_clean.md", f0.name)
            self.assertEqual(stat.S_IMODE(f0.stat().st_mode), 0o600)
            txt = f0.read_text(encoding="utf-8")
            self.assertIn("这是 Antigravity 的完整回复。", txt)
            self.assertIn("***MASKED_KEY***", txt)
            self.assertNotIn("sk-proj-secret1234567890abcdef", txt)
            self.assertNotIn("Internal chain of thought here.", txt)

            # Full export adds _full suffix so it does not overwrite clean export
            run_export(dirs, "11111111", "--full", "--name", "demo_clean")
            local_files_after = sorted((dirs["exports"] / "local_only").glob("*.md"))
            self.assertEqual(len(local_files_after), 2)
            full_file = [p for p in local_files_after if p.name.endswith("_full.md")][0]
            full_txt = full_file.read_text(encoding="utf-8")
            self.assertIn("Internal chain of thought here.", full_txt)
            self.assertIn("tool stdout content", full_txt)
            self.assertIn("Context Compact Checkpoint", full_txt)

            # --shared / --commit exports to shared/, mode 0644, masked
            sh_res = run_export(dirs, "aaaaaaaa", "--shared", "--name", "claude_review")
            self.assertIn("shared/", sh_res.stdout)
            shared_files = sorted((dirs["exports"] / "shared").glob("*.md"))
            self.assertEqual(len(shared_files), 1)
            sf = shared_files[0]
            self.assertEqual(stat.S_IMODE(sf.stat().st_mode), 0o644)
            stxt = sf.read_text(encoding="utf-8")
            self.assertIn("Claude 回复内容。", stxt)
            self.assertIn("***MASKED***", stxt)
            self.assertNotIn("MYSECRETTOKEN9999", stxt)

            # Privacy guardrail: --shared --no-mask MUST be refused
            refused = run_export(dirs, "aaaaaaaa", "--shared", "--no-mask", check=False)
            self.assertNotEqual(refused.returncode, 0)

            # Codex export strips boilerplate & --latest works
            cx_md = run_export(dirs, "--latest", "--tool", "codex", "--stdout").stdout
            self.assertIn("Codex 问题测试", cx_md)
            self.assertIn("Codex 回复测试。", cx_md)
            self.assertNotIn("<environment_context>", cx_md)

    def test_repo_gitignore_isolates_local_only_and_tracks_shared(self) -> None:
        # Verify real AI_Code .gitignore rules via git check-ignore
        ig_local = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "check-ignore", "session_exports/local_only/sample.md"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(ig_local.returncode, 0)

        ig_shared = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "check-ignore", "session_exports/shared/sample.md"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(ig_shared.returncode, 1)

    def test_extended_secret_masking_and_bin_wrappers(self) -> None:
        # Import masking function directly for corpus verification
        import importlib.util
        spec = importlib.util.spec_from_file_location("ai_session_export", REPO_ROOT / "tools" / "ai_session_export.py")
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        corpus = [
            ("Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig", "eyJhbGciOiJIUzI1NiJ9"),
            ("https://alice:SuperPass123@git.example.com/repo.git", "SuperPass123"),
            ("https://api.example.com/v1?token=abcdef123456&x=1", "abcdef123456"),
            ("curl --token my_cli_secret_999 https://example.com", "my_cli_secret_999"),
            ("AKIAIOSFODNN7EXAMPLE", "AKIAIOSFODNN7EXAMPLE"),
            ("xoxb-1234567890-abcdef1234", "xoxb-1234567890"),
            ("github_pat_11ABCDEF1234567890", "github_pat_11ABCDEF"),
            ("RC_CONFIRM=0123456789ab ssh robo 'git reset --hard'", "0123456789ab"),
        ]
        for raw, secret in corpus:
            masked = mod.mask_secrets(raw)
            self.assertNotIn(secret, masked, msg=f"Failed to mask secret in: {raw} -> {masked}")

        # Smoke test top-level bin/ wrappers (help + dispatch)
        r_help = subprocess.run([str(REPO_ROOT / "bin" / "ai_remote"), "--help"], capture_output=True, text=True, check=True)
        self.assertIn("lib/adapters/antigravity.sh", r_help.stdout)
        h_help = subprocess.run([str(REPO_ROOT / "bin" / "ai_history"), "--help"], capture_output=True, text=True, check=True)
        self.assertIn("历史对话", h_help.stdout)

    def test_security_hardening_shared_home_scrub_symlink_and_isolated_python(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dirs = self._seed_sessions(root)

            # 1) 0-byte transcript_full.jsonl must fall back to transcript.jsonl
            fb_id = "99999999-aaaa-bbbb-cccc-888888888888"
            fb_logs = dirs["agy"] / "brain" / fb_id / ".system_generated" / "logs"
            fb_logs.mkdir(parents=True)
            (fb_logs / "transcript_full.jsonl").write_text("", encoding="utf-8")
            (fb_logs / "transcript.jsonl").write_text(
                json.dumps({
                    "type": "USER_INPUT",
                    "source": "USER_EXPLICIT",
                    "created_at": "2026-11-28T09:00:00Z",
                    "content": f"<USER_REQUEST>\npath in {Path.home()}/secret_proj\n</USER_REQUEST>",
                }) + "\n",
                encoding="utf-8",
            )
            shared_md = run_export(dirs, "99999999", "--shared", "--stdout").stdout
            self.assertIn("~/secret_proj", shared_md)
            self.assertNotIn(str(Path.home()), shared_md)

            # 2) Refuses symlink as explicit -o output target (fail closed)
            victim = root / "victim.txt"
            victim.write_text("do-not-overwrite", encoding="utf-8")
            link_out = root / "evil_link.md"
            link_out.symlink_to(victim)
            bad = run_export(dirs, "99999999", "-o", str(link_out), check=False)
            self.assertNotEqual(bad.returncode, 0)
            self.assertEqual(victim.read_text(encoding="utf-8"), "do-not-overwrite")

            # 3) python3 -I isolated mode: malicious json.py in CWD cannot hijack bin/ai_config or bin/ai_session_export
            evil_cwd = root / "untrusted_repo"
            evil_cwd.mkdir()
            (evil_cwd / "json.py").write_text("raise RuntimeError('HIJACKED_JSON')\n", encoding="utf-8")
            p1 = subprocess.run([str(REPO_ROOT / "bin" / "ai_config"), "--help"], cwd=str(evil_cwd), capture_output=True, text=True, check=True)
            self.assertIn("ai_config", p1.stdout)
            p2 = subprocess.run([str(REPO_ROOT / "bin" / "ai_session_export"), "--help"], cwd=str(evil_cwd), capture_output=True, text=True, check=True)
            self.assertIn("ai_session_export", p2.stdout)


if __name__ == "__main__":
    unittest.main()
