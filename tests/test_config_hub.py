#!/usr/bin/env python3
"""Offline unit tests for AI_Code/config_hub and bin/ai_config.
All filesystem mutations happen strictly inside tempfile.TemporaryDirectory (fake HOME).
Never touches real ~/.claude, ~/.codex, or ~/.gemini.
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
AI_CONFIG = REPO_ROOT / "bin" / "ai_config"
STATUSLINE = REPO_ROOT / "config_hub" / "scripts" / "statusline.sh"


def run_cli(home: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    cmd = [str(AI_CONFIG), "--home", str(home), *args]
    return subprocess.run(cmd, capture_output=True, text=True, check=check)


class TestConfigHub(unittest.TestCase):
    def _seed_degraded_home(self, home: Path) -> None:
        # Antigravity bare config with user-chosen model + pre-existing local skill dir (to test dir backup/rollback!)
        agy_dir = home / ".gemini" / "antigravity-cli"
        agy_dir.mkdir(parents=True)
        (agy_dir / "settings.json").write_text(
            json.dumps({
                "model": "Gemini 4 Neon (High)",
                "trustedWorkspaces": [str(home / "work")],
                "api_token": "super_secret_token_123456",
            }, indent=2),
            encoding="utf-8",
        )
        (home / "work").mkdir()
        local_skill = home / ".gemini" / "config" / "skills" / "rt_control_review"
        local_skill.mkdir(parents=True)
        (local_skill / "SKILL.md").write_text("# my custom pre-existing local skill\n", encoding="utf-8")

        # Claude degraded config (bloated CLAUDE.md, medium effort, auto mode, legacy rules)
        cl_dir = home / ".claude"
        (cl_dir / "rules").mkdir(parents=True)
        (cl_dir / "CLAUDE.md").write_text(
            "# Old\n# 回复结构\n" + ("Intel Ultra 5 225H arm_simulation\n" * 200),
            encoding="utf-8",
        )
        (cl_dir / "rules" / "realtime-cpp.md").write_text("old legacy rule\n", encoding="utf-8")
        (cl_dir / "settings.json").write_text(
            json.dumps({
                "env": {
                    "DISABLE_UPDATES": "1",
                    "ENABLE_CLAUDEAI_MCP_SERVERS": "false",
                    "CUSTOM_KEEP": "yes",
                },
                "permissions": {"defaultMode": "auto"},
                "modelSettings": {"claude-opus-5-5": {"effortLevel": "medium"}},
                "skipDangerousModePermissionPrompt": True,
                "theme": "dark",
            }, indent=2),
            encoding="utf-8",
        )

        # Codex degraded config (CoT Chinese sabotage, pinned old model, dead skill path, 6 plugins)
        cx_dir = home / ".codex"
        cx_dir.mkdir(parents=True)
        (cx_dir / "AGENTS.md").write_text(
            "所有输出内容必须使用中文，包括思考过程、工具调用描述、状态更新\n",
            encoding="utf-8",
        )
        alive_skill = cx_dir / "alive_skill" / "SKILL.md"
        alive_skill.parent.mkdir(parents=True)
        alive_skill.write_text("# alive\n", encoding="utf-8")
        (cx_dir / "config.toml").write_text(
            f"""model = "gpt-5.6-terra"
model_reasoning_effort = "medium"

[mcp_servers.node_repl]
command = "/usr/bin/node"

[plugins."spreadsheets@openai-primary-runtime"]
enabled = true

[plugins."presentations@openai-primary-runtime"]
enabled = true

[plugins."documents@openai-primary-runtime"]
enabled = true

[plugins."template-creator@openai-primary-runtime"]
enabled = true

[plugins."code-review@openai-bundled"]
enabled = true

[plugins."browser@openai-bundled"]
enabled = true

[agents]
enabled = true
default_subagent_model = "gpt-5.6-terra"
default_subagent_reasoning_effort = "medium"

[[skills.config]]
path = "/nonexistent/superpowers/6.3.0/skills/dead/SKILL.md"
enabled = true

[[skills.config]]
path = "{alive_skill}"
enabled = true
""",
            encoding="utf-8",
        )

    def test_rules_only_preview_repeat_and_restore(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            self._seed_degraded_home(home)
            for target, directory in [("claude", ".claude"), ("agy", ".gemini"), ("codex", ".codex")]:
                root = home / directory
                before = _tree_state(root)
                before_agents = _tree_state(home / ".agents") if (home / ".agents").exists() else {}
                preview = run_cli(home, "diff", target, "--rules-only")
                self.assertNotIn("statusline.sh", preview.stdout)
                self.assertNotIn("title.sh", preview.stdout)
                self.assertIn("algorithm-eval", preview.stdout)
                self.assertEqual(before, _tree_state(root))
                settings = next(root.rglob("settings.json" if target != "codex" else "config.toml"))
                raw = settings.read_bytes()
                run_cli(home, "apply", target, "--rules-only")
                self.assertEqual(raw, settings.read_bytes())
                self.assertFalse(list(root.rglob("statusline.sh")))
                self.assertFalse(list(root.rglob("title.sh")))
                self.assertIn("NO_CHANGES", run_cli(home, "apply", target, "--rules-only").stdout)
                run_cli(home, "rollback", target)
                # Every pre-existing entry matches exactly, and zero newly created files/symlinks remain
                after_root = _tree_state(root)
                for path, state in before.items():
                    self.assertEqual(after_root.get(path), state)
                extra_non_dirs = {p: st for p, st in after_root.items() if p not in before and st[0] != "dir"}
                self.assertEqual(extra_non_dirs, {})
                after_agents = _tree_state(home / ".agents") if (home / ".agents").exists() else {}
                extra_agent_items = {p: st for p, st in after_agents.items() if p not in before_agents and st[0] != "dir"}
                self.assertEqual(extra_agent_items, {})

    def test_project_entry_and_budget(self):
        self.assertEqual((REPO_ROOT / "CLAUDE.md").read_text().strip(), "@AGENTS.md")
        self.assertTrue(0 < (REPO_ROOT / "AGENTS.md").stat().st_size <= 1600)
        with tempfile.TemporaryDirectory() as tmp:
            run_cli(Path(tmp), "doctor", "--strict")

    def test_ssot_has_zero_leaks_and_within_budget(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            res = run_cli(Path(tmp), "doctor")
            self.assertIn("[config_hub]", res.stdout)
            self.assertIn("零已知单项目泄漏", res.stdout)
            self.assertIn("已声明的规则与技能文件存在", res.stdout)

    def test_apply_and_one_click_rollback_exact_parity(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            self._seed_degraded_home(home)

            # Capture exact pre-apply contents for parity verification after rollback
            pre_agy_settings = (home / ".gemini" / "antigravity-cli" / "settings.json").read_text()
            pre_agy_local_skill = (home / ".gemini" / "config" / "skills" / "rt_control_review" / "SKILL.md").read_text()
            pre_cl_md = (home / ".claude" / "CLAUDE.md").read_text()
            pre_cl_settings = (home / ".claude" / "settings.json").read_text()
            pre_cl_legacy = (home / ".claude" / "rules" / "realtime-cpp.md").read_text()
            pre_cx_md = (home / ".codex" / "AGENTS.md").read_text()
            pre_cx_toml = (home / ".codex" / "config.toml").read_text()

            # Before apply: doctor --strict must fail and flag key defects
            before = run_cli(home, "doctor", "--strict", check=False)
            self.assertEqual(before.returncode, 1)
            self.assertIn("思考过程", before.stdout)
            self.assertIn("effortLevel=medium", before.stdout)
            self.assertIn("defaultMode=auto", before.stdout)
            self.assertIn("死路径", before.stdout)
            self.assertIn("固定回复分段模板", before.stdout)

            # Safety check: `apply all` without --yes-all must refuse
            refused = run_cli(home, "apply", "all", check=False)
            self.assertNotEqual(refused.returncode, 0)

            # Dry-run must not mutate anything
            run_cli(home, "apply", "antigravity", "--dry-run")
            self.assertFalse((home / ".gemini" / "GEMINI.md").exists())

            # Apply each target cleanly
            for target in ("antigravity", "claude", "codex"):
                res = run_cli(home, "apply", target)
                self.assertIn("一键还原命令:", res.stdout)

            # Verify portable placeholder expansion (uses temp home, NOT hardcoded /home/luchuang)
            agy_cfg = json.loads((home / ".gemini" / "antigravity-cli" / "settings.json").read_text())
            self.assertEqual(agy_cfg["model"], "Gemini 4 Neon (High)")
            self.assertEqual(agy_cfg["agentMode"], "accept-edits")
            self.assertEqual(agy_cfg["statusLine"]["command"], f"{home}/.gemini/antigravity-cli/statusline.sh")
            self.assertTrue(agy_cfg["statusLine"]["stack_with_default"])
            self.assertEqual(agy_cfg["title"]["command"], f"{home}/.gemini/antigravity-cli/title.sh")
            self.assertIn(f"read_file({home}/remote)", agy_cfg["permissions"]["allow"])
            self.assertIn(f"read_file({REPO_ROOT})", agy_cfg["permissions"]["allow"])
            self.assertTrue((home / ".gemini" / "GEMINI.md").is_symlink())
            self.assertTrue((home / ".gemini" / "antigravity-cli" / "title.sh").is_symlink())
            self.assertTrue((home / ".gemini" / "config" / "skills" / "rt_control_review").is_symlink())

            # Verify Claude overlay & legacy rule retirement
            cl_cfg = json.loads((home / ".claude" / "settings.json").read_text())
            self.assertEqual(cl_cfg["permissions"]["defaultMode"], "acceptEdits")
            self.assertNotIn("skipDangerousModePermissionPrompt", cl_cfg)
            self.assertNotIn("modelSettings", cl_cfg)
            self.assertEqual(cl_cfg["theme"], "dark")
            self.assertEqual(cl_cfg["env"].get("CUSTOM_KEEP"), "yes")
            self.assertNotIn("DISABLE_UPDATES", cl_cfg["env"])
            self.assertFalse((home / ".claude" / "rules" / "realtime-cpp.md").exists())
            self.assertTrue((home / ".claude" / "rules" / "realtime_cpp.md").is_symlink())

            # Verify Codex surgical TOML overlay
            cx_cfg = tomllib.loads((home / ".codex" / "config.toml").read_text())
            self.assertNotIn("model", cx_cfg)
            self.assertNotIn("model_reasoning_effort", cx_cfg)
            self.assertNotIn("default_subagent_model", cx_cfg.get("agents", {}))
            self.assertIn("node_repl", cx_cfg.get("mcp_servers", {}))
            self.assertFalse(cx_cfg["plugins"]["spreadsheets@openai-primary-runtime"]["enabled"])
            self.assertTrue(cx_cfg["plugins"]["code-review@openai-bundled"]["enabled"])
            self.assertEqual(len(cx_cfg["skills"]["config"]), 1)

            # Verify backup root permissions are restricted (0700)
            broot = home / ".local" / "state" / "ai_config" / "backups"
            self.assertEqual(stat.S_IMODE(broot.stat().st_mode), 0o700)

            # After apply: doctor --strict must pass with 0 FAIL
            after = run_cli(home, "doctor", "--strict", check=False)
            self.assertEqual(after.returncode, 0, msg=after.stdout)
            self.assertIn("FAIL=0", after.stdout)

            # Verify `backups` and `overview` show rollback snapshots
            bks_out = run_cli(home, "backups").stdout
            self.assertIn("antigravity", bks_out)
            self.assertIn("claude", bks_out)
            self.assertIn("codex", bks_out)

            ov_out = run_cli(home, "overview").stdout
            self.assertIn("个人 AI 工具配置全景总览", ov_out)
            self.assertIn("可一键还原备份", ov_out)
            self.assertIn("rt_control_review", ov_out)

            # Rollback dry-run must not mutate
            rb_dry = run_cli(home, "rollback", "antigravity", "--dry-run").stdout
            self.assertIn("WOULD_REMOVE", rb_dry)
            self.assertTrue((home / ".gemini" / "GEMINI.md").is_symlink())

            # 1-Click Rollback ALL 3 targets and verify exact pre-apply parity!
            for target in ("antigravity", "claude", "codex"):
                rb = run_cli(home, "rollback", target)
                self.assertIn("SAFETY_BACKUP created:", rb.stdout)

            # Antigravity: newly created GEMINI.md, statusline & title removed; original local skill dir & settings restored!
            self.assertFalse((home / ".gemini" / "GEMINI.md").exists())
            self.assertFalse((home / ".gemini" / "antigravity-cli" / "statusline.sh").exists())
            self.assertFalse((home / ".gemini" / "antigravity-cli" / "title.sh").exists())
            self.assertFalse((home / ".gemini" / "config" / "skills" / "rt_control_review").is_symlink())
            self.assertEqual(
                (home / ".gemini" / "config" / "skills" / "rt_control_review" / "SKILL.md").read_text(),
                pre_agy_local_skill,
            )
            self.assertEqual(
                (home / ".gemini" / "antigravity-cli" / "settings.json").read_text(),
                pre_agy_settings,
            )

            # Claude: original CLAUDE.md, settings.json, and retired legacy realtime-cpp.md restored; new symlinks removed!
            self.assertFalse((home / ".claude" / "CLAUDE.md").is_symlink())
            self.assertEqual((home / ".claude" / "CLAUDE.md").read_text(), pre_cl_md)
            self.assertEqual((home / ".claude" / "settings.json").read_text(), pre_cl_settings)
            self.assertEqual((home / ".claude" / "rules" / "realtime-cpp.md").read_text(), pre_cl_legacy)
            self.assertFalse((home / ".claude" / "rules" / "realtime_cpp.md").exists())

            # Codex: original AGENTS.md and config.toml restored byte-for-byte!
            self.assertEqual((home / ".codex" / "AGENTS.md").read_text(), pre_cx_md)
            self.assertEqual((home / ".codex" / "config.toml").read_text(), pre_cx_toml)

    def test_doctor_flags_broken_symlink(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            sdir = home / ".gemini" / "config" / "skills"
            sdir.mkdir(parents=True)
            (sdir / "dangling_skill").symlink_to("/nonexistent/target/dir")
            res = run_cli(home, "doctor", "--strict", check=False)
            self.assertEqual(res.returncode, 1)
            self.assertIn("失效软链", res.stdout)

    def test_inspect_and_export_mask_secrets(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            self._seed_degraded_home(home)
            ins = run_cli(home, "inspect", "antigravity")
            self.assertNotIn("super_secret_token_123456", ins.stdout)
            self.assertIn("***MASKED***", ins.stdout)

            exp_file = home / "snap.md"
            run_cli(home, "export", "--out", str(exp_file))
            content = exp_file.read_text(encoding="utf-8")
            self.assertIn("个人 AI 工具配置全景总览", content)
            self.assertIn("L1 通用个人基线真源全文", content)
            self.assertNotIn("super_secret_token_123456", content)

    def test_statusline_separator_and_deduplicated_skills(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            # Duplicate same skill name across two dirs -> must count as 1, not 2
            for d in (home / ".gemini" / "config" / "skills" / "demo_skill", home / ".agents" / "skills" / "demo_skill"):
                d.mkdir(parents=True)
                (d / "SKILL.md").write_text("# demo\n", encoding="utf-8")
            repo = home / "demo"
            (repo / ".git").mkdir(parents=True)
            (repo / ".git" / "HEAD").write_text("ref: refs/heads/feature/test_branch\n", encoding="utf-8")
            payload = json.dumps({
                "model": {"display_name": "Gemini 4 Neon"},
                "agent_mode": "accept-edits",
                "context_window": {"used_percentage": 75},
                "workspace": {"current_dir": str(repo)},
            })
            proc = subprocess.run(
                [str(STATUSLINE)],
                input=payload,
                capture_output=True,
                text=True,
                check=True,
                env={**os.environ, "HOME": str(home)},
            )
            out = proc.stdout.strip()
            self.assertEqual(
                out,
                "Gemini 4 Neon | mode:accept-edits | CTX:75%(!/compact) | MAIN:feature/test_branch | skills:1",
            )



def _tree_state(root: Path) -> dict[str, tuple]:
    """Full-tree fingerprint: type, mode, content hash / link target (for zero-write assertions)."""
    import hashlib
    state: dict[str, tuple] = {}
    for dirpath, dirnames, filenames in os.walk(root):
        for name in dirnames + filenames:
            fp = Path(dirpath) / name
            st = fp.lstat()
            if fp.is_symlink():
                state[str(fp)] = ("link", os.readlink(fp))
            elif fp.is_dir():
                state[str(fp)] = ("dir", stat.S_IMODE(st.st_mode))
            else:
                state[str(fp)] = ("file", stat.S_IMODE(st.st_mode), hashlib.sha256(fp.read_bytes()).hexdigest())
    return state


def _write(path: Path, text: str, mode: int | None = None) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    if mode is not None:
        os.chmod(path, mode)
    return path


class TestConfigHubHardening(unittest.TestCase):
    """Regression tests for review findings (merge semantics, atomicity, fail-closed, masking, TOML edits)."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.home = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _claude_settings(self, data: dict, mode: int = 0o600) -> Path:
        return _write(self.home / ".claude" / "settings.json", json.dumps(data, indent=2), mode)

    # ---- 1. permission lists are unioned, not replaced ----
    def test_apply_unions_permission_lists(self) -> None:
        user_deny = ["Bash(rm -rf:*)", "Read(~/.ssh/**)", "Edit(.env)"]
        self._claude_settings({"permissions": {"deny": user_deny, "allow": ["Bash(ls:*)"]}})
        run_cli(self.home, "apply", "claude")
        cfg = json.loads((self.home / ".claude" / "settings.json").read_text())
        deny = cfg["permissions"]["deny"]
        self.assertEqual(deny[: len(user_deny)], user_deny, "user entries must be kept first, in order")
        self.assertIn("Write(**/.env)", deny)
        self.assertEqual(len(deny), len(set(deny)), "no duplicates")
        self.assertEqual(cfg["permissions"]["allow"], ["Bash(ls:*)"])

    # ---- 2. file mode preserved; new files 0600 ----
    def test_apply_preserves_file_mode_and_creates_private_files(self) -> None:
        cl = self._claude_settings({"theme": "dark"}, mode=0o600)
        cx = _write(self.home / ".codex" / "config.toml", 'model = "x"\n', 0o640)
        for t in ("claude", "codex", "antigravity"):
            run_cli(self.home, "apply", t)
        self.assertEqual(stat.S_IMODE(cl.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(cx.stat().st_mode), 0o640)
        agy = self.home / ".gemini" / "antigravity-cli" / "settings.json"
        self.assertTrue(agy.exists())
        self.assertEqual(stat.S_IMODE(agy.stat().st_mode), 0o600)
        leftovers = [x for x in (self.home / ".claude").iterdir() if ".tmp" in x.name]
        self.assertEqual(leftovers, [])

    # ---- 3. invalid live config -> fail closed, zero writes ----
    def test_apply_and_diff_refuse_unparseable_settings(self) -> None:
        cases = [
            ("claude", ".claude/settings.json", b'{"theme": "dark",}\n'),
            ("claude", ".claude/settings.json", b"[1, 2]\n"),
            ("antigravity", ".gemini/antigravity-cli/settings.json", b"{not json\n"),
            ("codex", ".codex/config.toml", b"model = \n"),
            ("codex", ".codex/config.toml", b'model = "\xff\xfe"\n'),
        ]
        for target, rel, raw in cases:
            with self.subTest(target=target, raw=raw):
                with tempfile.TemporaryDirectory() as tmp:
                    home = Path(tmp)
                    f = home / rel
                    f.parent.mkdir(parents=True)
                    f.write_bytes(raw)
                    before = _tree_state(home)
                    res = run_cli(home, "apply", target, check=False)
                    self.assertNotEqual(res.returncode, 0, res.stdout)
                    self.assertEqual(_tree_state(home), before, "apply must not write anything")
                    self.assertEqual(f.read_bytes(), raw)
                    d = run_cli(home, "diff", target, check=False)
                    self.assertNotEqual(d.returncode, 0)
                    self.assertIn("ERROR", d.stdout + d.stderr)

    # ---- 4. symlinked settings -> refuse ----
    def test_apply_refuses_symlinked_settings(self) -> None:
        real = _write(self.home / "dotfiles" / "settings.json", '{"theme": "dark"}\n')
        link = self.home / ".claude" / "settings.json"
        link.parent.mkdir(parents=True)
        link.symlink_to("../dotfiles/settings.json")
        before = _tree_state(self.home)
        res = run_cli(self.home, "apply", "claude", check=False)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("symlink", (res.stdout + res.stderr).lower())
        self.assertEqual(_tree_state(self.home), before)
        self.assertTrue(link.is_symlink())
        self.assertEqual(real.read_text(), '{"theme": "dark"}\n')

    # ---- 5. failure in the middle of apply -> automatic restore, snapshot on disk ----
    def test_apply_midway_failure_auto_restores(self) -> None:
        md = _write(self.home / ".claude" / "CLAUDE.md", "# mine\n")
        self._claude_settings({"theme": "dark"})
        (self.home / ".claude" / "rules").write_text("I am a file, not a dir\n")  # rule links will fail
        before = {k: v for k, v in _tree_state(self.home).items()}
        res = run_cli(self.home, "apply", "claude", check=False)
        self.assertNotEqual(res.returncode, 0)
        self.assertFalse(md.is_symlink())
        self.assertEqual(md.read_text(), "# mine\n")
        after = {k: v for k, v in _tree_state(self.home).items() if f"{self.home}/.local" not in k}
        self.assertEqual(after, before, "every touched path must be restored")
        self.assertIn("AUTO_RESTORED", res.stdout + res.stderr)

    # ---- 6. rollback preflight & boundary ----
    def _apply_claude_once(self) -> Path:
        self._claude_settings({"theme": "dark", "permissions": {"defaultMode": "auto"}})
        _write(self.home / ".claude" / "CLAUDE.md", "# mine\n")
        run_cli(self.home, "apply", "claude")
        dirs = sorted((self.home / ".local" / "state" / "ai_config" / "backups").iterdir())
        self.assertEqual(len(dirs), 1)
        return dirs[0]

    def test_rollback_preflight_refuses_missing_or_corrupt_items(self) -> None:
        for mode in ("missing", "corrupt"):
            with self.subTest(mode=mode):
                self.tearDown(); self.setUp()
                bdir = self._apply_claude_once()
                item = next(p for p in (bdir / "items").iterdir() if p.name.endswith("settings.json"))
                if mode == "missing":
                    item.unlink()
                else:
                    item.write_text('{"theme": "evil"}\n')
                before = _tree_state(self.home)
                res = run_cli(self.home, "rollback", "claude", check=False)
                self.assertNotEqual(res.returncode, 0)
                self.assertEqual(_tree_state(self.home), before, "rollback preflight failure must write nothing")

    def test_rollback_refuses_entries_outside_managed_set(self) -> None:
        bdir = self._apply_claude_once()
        victim = _write(self.home / "victim.txt", "keep me\n")
        outside = Path(tempfile.mkdtemp()) / "victim2.txt"
        outside.write_text("keep me too\n")
        try:
            snap = json.loads((bdir / "snapshot.json").read_text())
            for p in (victim, outside):
                snap["entries"].append({"path": str(p), "kind": "absent"})
                (bdir / "snapshot.json").write_text(json.dumps(snap))
                res = run_cli(self.home, "rollback", "claude", check=False)
                self.assertNotEqual(res.returncode, 0)
                self.assertTrue(p.exists())
                snap["entries"].pop()
            snap["entries"].append({"path": str(self.home / ".claude" / "settings.json"), "kind": "file",
                                    "saved_rel": "../../../../victim.txt"})
            (bdir / "snapshot.json").write_text(json.dumps(snap))
            res = run_cli(self.home, "rollback", "claude", check=False)
            self.assertNotEqual(res.returncode, 0)
        finally:
            outside.unlink(missing_ok=True)

    def test_rollback_skips_future_dated_snapshot_as_latest(self) -> None:
        bdir = self._apply_claude_once()
        fake = bdir.parent / "20990101_000000_0000_claude"
        fake.mkdir()
        (fake / "snapshot.json").write_text(json.dumps({
            "version": 1, "backup_id": fake.name, "target": "claude", "kind": "apply",
            "created_at": "2099-01-01T00:00:00", "entries": []}))
        res = run_cli(self.home, "rollback", "claude", "--dry-run")
        self.assertIn(bdir.name, res.stdout)
        self.assertNotIn(fake.name + " (", res.stdout)

    def test_rollback_is_reversible(self) -> None:
        self._apply_claude_once()
        after_apply = {k: v for k, v in _tree_state(self.home).items() if "/.local/state/" not in k}
        res = run_cli(self.home, "rollback", "claude")
        safety_id = next(l.split(":", 1)[1].strip() for l in res.stdout.splitlines() if "SAFETY_BACKUP created" in l)
        self.assertFalse((self.home / ".claude" / "CLAUDE.md").is_symlink())
        run_cli(self.home, "rollback", "claude", safety_id)
        again = {k: v for k, v in _tree_state(self.home).items() if "/.local/state/" not in k}
        self.assertEqual(again, after_apply)

    def test_rollback_all_is_refused(self) -> None:
        res = run_cli(self.home, "rollback", "all", "--dry-run", check=False)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("single target", (res.stdout + res.stderr).lower())

    # ---- 8. secret masking across inspect / diff / export / overview ----
    def test_secret_masking_corpus(self) -> None:
        self._claude_settings({
            "env": {"OPENAI_KEY": "plainsecretA01", "ANTHROPIC_AUTH_TOKEN": "plainsecretA02", "MAX_TOKENS": "32000"},
            "mcpServers": {"x": {"command": "srv", "args": ["--api-key", "plainsecretA03", "--token=plainsecretA04"],
                                 "url": "https://bob:plainsecretA05@host.example/x?key=plainsecretA06"}},
            "privateKey": "plainsecretA07",
            "pat": "ghp_plainsecretA08xxxxxxxx",
            "modelSettings": {"m": {"apiKey": "plainsecretA09"}},
            "statusLine": {"type": "command", "command": "bar.sh --token plainsecretA10"},
            "note": "Authorization: Bearer plainsecretA11",
        })
        _write(self.home / ".codex" / "config.toml", "\n".join([
            '"api_key" = "plainsecretB01"',
            "[mcp_servers.x]",
            'command = "srv"',
            'http_headers = { "Authorization" = "Bearer plainsecretB02" }',
            'env = { DEEPSEEK_KEY = "plainsecretB03" }',
            'args = ["--token", "plainsecretB04"]',
            'url = "https://u:plainsecretB05@h/x"',
            "",
        ]))
        outs = {
            "inspect": run_cli(self.home, "inspect", "all").stdout,
            "diff": run_cli(self.home, "diff", "all", check=False).stdout,
            "export": run_cli(self.home, "export", "--stdout").stdout,
            "overview": run_cli(self.home, "overview").stdout,
        }
        for name, out in outs.items():
            with self.subTest(output=name):
                self.assertNotIn("plainsecret", out)
        self.assertIn("32000", outs["inspect"], "short non-secret numbers must stay readable")

    # ---- 9. TOML edge cases ----
    def test_codex_toml_edge_cases_are_handled(self) -> None:
        sk = _write(self.home / "sk" / "SKILL.md", "# a\n")
        _write(self.home / ".codex" / "rel" / "SKILL.md", "# b\n")
        cfg = self.home / ".codex" / "config.toml"
        _write(cfg, "\n".join([
            "# toggles live under [features] below",
            "",
            "[plugins.'spreadsheets@openai-primary-runtime']",
            "enabled = true",
            "",
            "[features]",
            "multi_agent = false",
            "",
            "[[skills.config]]",
            'path = "~/sk/SKILL.md"',
            "enabled = true",
            "",
            "[[skills.config]]",
            "path = 'rel/SKILL.md'",
            "enabled = true",
            "",
            "[[skills.config]]",
            'path = "/nonexistent/dead/SKILL.md"',
            "enabled = true",
            "",
        ]))
        d = run_cli(self.home, "diff", "codex").stdout
        self.assertIn("/nonexistent/dead/SKILL.md", d)
        self.assertIn("PRUNE", d)
        res = run_cli(self.home, "apply", "codex")
        self.assertIn("PRUNE", res.stdout)
        text = cfg.read_text()
        data = tomllib.loads(text)
        self.assertIs(data["plugins"]["spreadsheets@openai-primary-runtime"]["enabled"], False)
        self.assertIs(data["features"]["multi_agent"], True)
        self.assertIn("# toggles live under [features] below", text)
        self.assertEqual([s["path"] for s in data["skills"]["config"]], ["~/sk/SKILL.md", "rel/SKILL.md"])
        self.assertTrue(sk.exists())

    def test_codex_unset_multiline_value_is_refused(self) -> None:
        cfg = _write(self.home / ".codex" / "config.toml", 'model = """\nmulti\nline\n"""\n[features]\nx = true\n')
        before = _tree_state(self.home)
        res = run_cli(self.home, "apply", "codex", check=False)
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(_tree_state(self.home), before)
        self.assertTrue(cfg.read_text().startswith('model = """'))

    # ---- 10. export defaults outside the repo, private, home redacted ----
    def test_export_default_path_is_private_and_outside_repo(self) -> None:
        self._claude_settings({"theme": "dark"})
        res = run_cli(self.home, "export")
        out = self.home / ".local" / "state" / "ai_config" / "exports" / "audit_snapshot_latest.md"
        self.assertTrue(out.exists(), res.stdout)
        self.assertEqual(stat.S_IMODE(out.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(out.parent.stat().st_mode), 0o700)
        self.assertNotIn(str(self.home), out.read_text())
        self.assertIn("~/.claude", out.read_text())

    # ---- 11. status / doctor / overview edge cases & broken-config honesty ----
    def test_status_reports_claude_modelsettings_effort_override_and_null_safe(self) -> None:
        self._claude_settings({
            "model": None,
            "permissions": None,
            "statusLine": None,
            "modelSettings": {"claude-opus-5-5": {"effortLevel": "medium"}},
        })
        st = run_cli(self.home, "status").stdout
        self.assertIn("claude-opus-5-5:medium", st)
        ov = run_cli(self.home, "overview", "claude").stdout
        self.assertIn("claude-opus-5-5", ov)

    def test_doctor_flags_broken_ui_symlinks_and_no_false_pass_on_corrupt_toml(self) -> None:
        agy_dir = self.home / ".gemini" / "antigravity-cli"
        agy_dir.mkdir(parents=True)
        (agy_dir / "statusline.sh").symlink_to("/nonexistent/statusline.sh")
        (agy_dir / "title.sh").symlink_to("/nonexistent/title.sh")
        (agy_dir / "settings.json").write_text(json.dumps({
            "statusLine": {"type": "command", "command": str(agy_dir / "statusline.sh")},
            "title": {"type": "command", "command": str(agy_dir / "title.sh")},
        }), encoding="utf-8")
        _write(self.home / ".codex" / "config.toml", "model = [broken\n")
        doc = run_cli(self.home, "doctor", "--strict", check=False)
        self.assertEqual(doc.returncode, 1)
        self.assertIn("statusline 软链失效", doc.stdout)
        self.assertIn("title 软链失效", doc.stdout)
        self.assertNotIn("已配置底部 statusLine", doc.stdout)
        # Corrupted config.toml must NOT emit false PASS lines
        self.assertNotIn("config.toml 中无失效 skills 路径", doc.stdout)
        self.assertNotIn("常开插件数量健康", doc.stdout)

    def test_codex_apply_from_absent_config_has_no_leading_blank_lines(self) -> None:
        run_cli(self.home, "apply", "codex")
        text = (self.home / ".codex" / "config.toml").read_text(encoding="utf-8")
        self.assertFalse(text.startswith("\n"))
        data = tomllib.loads(text)
        self.assertIs(data["features"]["multi_agent"], True)

    def test_overview_reads_antigravity_mcp_config_and_title(self) -> None:
        mcp_cfg = self.home / ".gemini" / "config" / "mcp_config.json"
        mcp_cfg.parent.mkdir(parents=True, exist_ok=True)
        mcp_cfg.write_text(json.dumps({"mcpServers": {"demo-mcp": {"command": "python3"}}}), encoding="utf-8")
        run_cli(self.home, "apply", "antigravity")
        ov = run_cli(self.home, "overview", "antigravity").stdout
        self.assertIn("demo-mcp", ov)
        self.assertIn("title.sh", ov)


if __name__ == "__main__":
    unittest.main()
