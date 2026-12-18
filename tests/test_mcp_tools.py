#!/usr/bin/env python3
"""Offline unit tests for tools/kitt_clangd_mcp.py and tools/ros2_readonly_mcp.py.
Uses strictly synthetic paths, buffers, and JSON-RPC stdio — zero network/ROS/hardware access.
"""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[1]


def _load_module(name: str, rel_path: str):
    spec = importlib.util.spec_from_file_location(name, REPO_ROOT / rel_path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


CLANGD_MOD = _load_module("kitt_clangd_mcp", "tools/kitt_clangd_mcp.py")
ROS2_MOD = _load_module("ros2_readonly_mcp", "tools/ros2_readonly_mcp.py")


class TestClangdMcp(unittest.TestCase):
    def test_path_mapping_respects_directory_boundaries_and_dotdirs(self) -> None:
        lr = "/home/u/remote/h1/proj"
        rr = "/remote/proj"
        self.assertEqual(CLANGD_MOD.to_remote_path(f"{lr}/src/a.cpp", lr, rr), f"{rr}/src/a.cpp")
        # Adjacent sibling directory and `..` traversal must NOT be mis-rewritten
        self.assertEqual(CLANGD_MOD.to_remote_path("/home/u/remote/h1/proj_other/a.cpp", lr, rr), "/home/u/remote/h1/proj_other/a.cpp")
        self.assertEqual(CLANGD_MOD.to_remote_path(f"{lr}/../proj_other/a.cpp", lr, rr), "/home/u/remote/h1/proj_other/a.cpp")
        self.assertEqual(CLANGD_MOD.to_local_path(f"{rr}/inc/b.hpp", lr, rr), f"{lr}/inc/b.hpp")
        self.assertEqual(CLANGD_MOD.to_local_path("/remote/proj_other/b.hpp", lr, rr), "/remote/proj_other/b.hpp")
        # Relative dotdir must preserve leading dot (regression: lstrip('./') ate '.hidden')
        self.assertEqual(CLANGD_MOD.to_remote_path(".hidden/c.cpp", lr, rr), f"{rr}/.hidden/c.cpp")
        self.assertEqual(CLANGD_MOD.to_remote_path("./src/c.cpp", lr, rr), f"{rr}/src/c.cpp")
        self.assertEqual(CLANGD_MOD.uri_to_display(f"file://{rr}/src/a.cpp", rr), "src/a.cpp")

    def test_auto_resolve_config_handles_conf_projects_arrays_semicolons_and_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mbase = root / "remote"
            hdir = root / "hosts.d"
            hdir.mkdir()
            real_proj = root / "real_storage" / "main"
            build_dir = real_proj / "sub" / "build" / "dev"
            build_dir.mkdir(parents=True)
            (build_dir / "compile_commands.json").write_text("[]", encoding="utf-8")
            (mbase / "robo1").mkdir(parents=True)
            proj_link = mbase / "robo1" / "main"
            proj_link.symlink_to(real_proj)
            # Single-line PROJECTS=(...), semicolon SSH_ALIAS, trailing comment, and PROJECTS+=(...)
            (hdir / "robo1.conf").write_text(
                'REMOTE_USER="u"; SSH_ALIAS="robo1-lan" # inline comment\n'
                'PROJECTS=("main=/opt/ws/main" "other=/opt/ws/other")\n'
                'PROJECTS+=(extra=/opt/ws/extra)\n',
                encoding="utf-8",
            )

            saved = {k: os.environ.pop(k, None) for k in (
                "REMOTE_CLANGD_SSH_HOST", "REMOTE_CLANGD_LOCAL_ROOT", "REMOTE_CLANGD_REMOTE_ROOT", "REMOTE_CLANGD_BUILD_DIR",
                "KITT_CLANGD_SSH_HOST", "KITT_CLANGD_LOCAL_ROOT", "KITT_CLANGD_REMOTE_ROOT", "KITT_CLANGD_BUILD_DIR",
            )}
            try:
                cfg = CLANGD_MOD.resolve_config(cwd=proj_link / "sub", hosts_dir=hdir, mount_base=mbase)
                alias_extra, rdir_extra = CLANGD_MOD._parse_hosts_project(hdir, "robo1", "extra")
            finally:
                for k, v in saved.items():
                    if v is not None:
                        os.environ[k] = v

            self.assertEqual(cfg["ssh_host"], "robo1-lan")
            self.assertEqual(cfg["local_root"], str(proj_link))
            self.assertEqual(cfg["remote_root"], "/opt/ws/main")
            self.assertEqual(cfg["compile_db_dir"], "/opt/ws/main/sub/build/dev")
            self.assertEqual((alias_extra, rdir_extra), ("robo1-lan", "/opt/ws/extra"))

    def test_missing_config_does_not_poison_subsequent_hint_resolution(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mbase = root / "remote"
            hdir = root / "hosts.d"
            hdir.mkdir()
            proj_local = mbase / "robo2" / "p1"
            (proj_local / "src").mkdir(parents=True)
            (hdir / "robo2.conf").write_text('PROJECTS=("p1=/opt/p1")\n', encoding="utf-8")

            cli = CLANGD_MOD.RemoteClangdClient()
            with mock.patch.dict(os.environ, {
                "REMOTE_AI_MOUNT_BASE": str(mbase),
                "REMOTE_AI_HOSTS_DIR": str(hdir),
            }, clear=False):
                # First call with no hint fails cleanly and must NOT cache empty dict
                with mock.patch.object(Path, "cwd", return_value=root):
                    with self.assertRaises(RuntimeError):
                        cli._get_cfg()
                    self.assertEqual(cli.cfg, {})
                    # Second call with SSHFS hint path succeeds
                    cfg = cli._get_cfg(hint_path=str(proj_local / "src" / "a.cpp"))
                    self.assertEqual(cfg["remote_root"], "/opt/p1")

    def test_lsp_error_surfaces_instead_of_fake_empty_and_invalid_args_rejected(self) -> None:
        with self.assertRaises(RuntimeError):
            CLANGD_MOD.RemoteClangdClient._check_resp_error("definition", {"error": {"code": -32602, "message": "bad"}})
        with self.assertRaises(ValueError):
            CLANGD_MOD.handle_tool_call("cpp_definition", {"file": "a.cpp", "line": 0, "col": 1})
        with self.assertRaises(ValueError):
            CLANGD_MOD.handle_tool_call("cpp_references", {"file": "a.cpp", "line": 1, "col": 1, "limit": -1})

    def test_jsonrpc_tolerates_non_object_frames_and_lists_tools(self) -> None:
        reqs = "\n".join([
            "[]",
            "null",
            json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": []}),
            json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}),
            json.dumps({"jsonrpc": "2.0", "id": 3, "method": "no/such", "params": {}}),
        ]) + "\n"
        proc = subprocess.run(
            [sys.executable, "-I", str(REPO_ROOT / "tools" / "kitt_clangd_mcp.py")],
            input=reqs,
            capture_output=True,
            text=True,
            check=True,
        )
        resps = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
        self.assertEqual(len(resps), 3)
        self.assertEqual(resps[0]["result"]["serverInfo"]["name"], "kitt-clangd-remote")
        tool_names = {t["name"] for t in resps[1]["result"]["tools"]}
        self.assertEqual(tool_names, {"cpp_definition", "cpp_references", "cpp_hover", "cpp_workspace_symbols"})
        self.assertEqual(resps[2]["error"]["code"], -32601)


class TestRos2ReadonlyMcp(unittest.TestCase):
    def test_topic_compressed_detection_and_command_whitelist_fail_closed(self) -> None:
        self.assertEqual(ROS2_MOD._valid_topic("/joint_states"), "/joint_states")
        self.assertTrue(ROS2_MOD._is_compressed_topic("/camera/image_raw/compressed"))
        self.assertFalse(ROS2_MOD._is_compressed_topic("/camera/uncompressed/image_raw"))
        for bad in ("", "/", "joint_states", "/a;rm -rf /", "/a $(id)", "/a b"):
            with self.assertRaises(ValueError):
                ROS2_MOD._valid_topic(bad)

        for forbidden in (
            ["topic", "pub", "/cmd_vel"],
            ["service", "call", "/enable"],
            ["action", "send_goal", "/move"],
            ["param", "set", "/ctrl", "kp", "1"],
            ["launch", "pkg", "x.launch.py"],
            ["run", "pkg", "node"],
            ["node"],
        ):
            with self.assertRaises(ValueError):
                ROS2_MOD._run_ros2_readonly(forbidden, 1.0)

    def test_run_ros2_readonly_sets_unbuffered_and_keeps_stderr_on_timeout(self) -> None:
        def fake_run(cmd, **kwargs):
            self.assertEqual(kwargs["env"]["PYTHONUNBUFFERED"], "1")
            raise subprocess.TimeoutExpired(cmd=cmd, timeout=1.0, output="average rate: 30.0\n", stderr="warn-line")

        with mock.patch.object(subprocess, "run", side_effect=fake_run):
            out = ROS2_MOD._run_ros2_readonly(["topic", "hz", "/joint_states"], 1.0)
        self.assertIn("average rate: 30.0", out)
        self.assertIn("warn-line", out)

    def test_out_path_restricts_to_tmp_and_rejects_symlinks_and_dirs(self) -> None:
        for bad in ("/etc/passwd", "/tmp/../etc/passwd", "/tmp", "/tmp/foo/"):
            with self.assertRaises(ValueError):
                ROS2_MOD._validate_out_path(bad)

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            with self.assertRaises(ValueError):
                ROS2_MOD._validate_out_path(tmp)
            target = Path(tmp) / "real.jpg"
            target.write_bytes(b"x")
            link = Path(tmp) / "link.jpg"
            link.symlink_to(target)
            with self.assertRaises(ValueError):
                ROS2_MOD._validate_out_path(str(link))
            ok = ROS2_MOD._validate_out_path(str(Path(tmp) / "snap.jpg"))
            self.assertTrue(str(ok).startswith(str(Path("/tmp").resolve())))

    def test_decode_raw_image_buffer_with_row_stride_padding_and_negative_step(self) -> None:
        try:
            import numpy as np  # noqa: F401
        except ImportError:
            self.skipTest("numpy not installed")
        row0 = bytes([10, 20, 30, 40, 50, 60, 0xFF, 0xFF])
        row1 = bytes([70, 80, 90, 100, 110, 120, 0xAA, 0xAA])
        mat = ROS2_MOD.decode_raw_image_buffer(row0 + row1, height=2, width=2, step=8, encoding="rgb8")
        self.assertEqual(mat.shape, (2, 2, 3))
        self.assertEqual(mat[0, 0].tolist(), [30, 20, 10])
        self.assertEqual(mat[1, 1].tolist(), [120, 110, 100])

        with self.assertRaises(ValueError):
            ROS2_MOD.decode_raw_image_buffer(row0 + row1, height=2, width=2, step=-8, encoding="rgb8")
        with self.assertRaises(ValueError):
            ROS2_MOD.decode_raw_image_buffer(b"\x00" * 4, height=2, width=2, step=2, encoding="bayer_rggb8")

    def test_jsonrpc_tolerates_non_object_frames_and_lists_tools(self) -> None:
        reqs = "\n".join([
            "[]",
            "null",
            json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": []}),
            json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}),
            json.dumps({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "ros2_topic_hz", "arguments": {"topic": "bad;cmd"}}}),
        ]) + "\n"
        proc = subprocess.run(
            [sys.executable, "-I", str(REPO_ROOT / "tools" / "ros2_readonly_mcp.py")],
            input=reqs,
            capture_output=True,
            text=True,
            check=True,
        )
        resps = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
        self.assertEqual(len(resps), 3)
        self.assertEqual(resps[0]["result"]["serverInfo"]["name"], "kitt-ros2-readonly")
        tool_names = {t["name"] for t in resps[1]["result"]["tools"]}
        self.assertEqual(
            tool_names,
            {"ros2_list_nodes", "ros2_list_topics", "ros2_topic_hz", "ros2_topic_echo_once", "ros2_capture_image"},
        )
        self.assertTrue(resps[2]["result"]["isError"])


if __name__ == "__main__":
    unittest.main()
