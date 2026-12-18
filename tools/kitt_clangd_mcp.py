#!/usr/bin/env python3
"""远程只读 clangd C++ 语义索引 MCP Server（零外部依赖，纯 Python 标准库）。

架构：
- 通过 SSH 长连接在远程主机上启动原生 `clangd`（直吃目标机 `compile_commands.json` 与 SDK 头文件，
  避免跨架构头文件错位，减少大量 grep/read token 消耗）；
- 自动双向映射本机 SSHFS 路径（~/remote/<host>/<project>/...）<-> 远程绝对路径；
- 只读语义查询，不修改源码、不触碰硬件。

配置优先级（零单项目硬编码）：
  1. 环境变量 `REMOTE_CLANGD_{SSH_HOST,LOCAL_ROOT,REMOTE_ROOT,BUILD_DIR}`
     （向后兼容旧变量名 `KITT_CLANGD_*`）；
  2. 若当前工作目录或传入文件路径位于 `~/remote/<host>/<project>`（或 `$REMOTE_AI_MOUNT_BASE`），
     自动结合 `hosts.d/<host>.{conf,projects}` 解析 SSH 主机与远程目录，并自动定位最近的 `compile_commands.json`。

提供 4 个精确 C++ 语义工具：
  1. cpp_definition(file, line, col)         跳转到定义/声明（1-based 行列号）
  2. cpp_references(file, line, col)         全仓精确语义引用
  3. cpp_hover(file, line, col)              推导类型、签名与注释
  4. cpp_workspace_symbols(query)            按名称检索全仓 C++ 类/函数/枚举
"""

from __future__ import annotations

import atexit
import json
import os
import posixpath
import re
import shlex
import subprocess
import sys
import threading
import time
from pathlib import Path
from urllib.parse import quote, unquote

SERVER_INFO = {"name": "kitt-clangd-remote", "version": "1.2.0"}
PROTOCOL_VERSION = "2024-11-05"
REPO_ROOT = Path(__file__).resolve().parents[1]

TOOLS = [
    {
        "name": "cpp_definition",
        "description": "使用远程原生 clangd 跳转到 C++ 符号定义/声明（行列均为 1-based）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "file": {"type": "string", "description": "本地 SSHFS 路径、远程绝对路径或仓库相对路径"},
                "line": {"type": "integer", "minimum": 1},
                "col": {"type": "integer", "minimum": 1},
            },
            "required": ["file", "line", "col"],
            "additionalProperties": False,
        },
    },
    {
        "name": "cpp_references",
        "description": "使用远程原生 clangd 查找 C++ 符号的全仓语义引用（比文本搜索更准确、更省 token）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "file": {"type": "string"},
                "line": {"type": "integer", "minimum": 1},
                "col": {"type": "integer", "minimum": 1},
                "limit": {"type": "integer", "default": 40, "minimum": 1, "maximum": 200},
            },
            "required": ["file", "line", "col"],
            "additionalProperties": False,
        },
    },
    {
        "name": "cpp_hover",
        "description": "使用远程原生 clangd 获取指定 C++ 符号的完整类型签名与文档注释。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "file": {"type": "string"},
                "line": {"type": "integer", "minimum": 1},
                "col": {"type": "integer", "minimum": 1},
            },
            "required": ["file", "line", "col"],
            "additionalProperties": False,
        },
    },
    {
        "name": "cpp_workspace_symbols",
        "description": "使用远程原生 clangd 按符号名搜索全仓 C++ 类/结构体/函数/枚举。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "符号关键字，如 MotionRuntime 或 SafetyMonitor"},
                "limit": {"type": "integer", "default": 30, "minimum": 1, "maximum": 100},
            },
            "required": ["query"],
            "additionalProperties": False,
        },
    },
]


def _env_first(*names: str) -> str:
    for name in names:
        val = os.environ.get(name, "").strip()
        if val:
            return val
    return ""


def _strip_shell_comment(line: str) -> str:
    """Strip unquoted `# ...` comment from a shell config line."""
    in_s = False
    in_d = False
    for idx, ch in enumerate(line):
        if ch == "'" and not in_d:
            in_s = not in_s
        elif ch == '"' and not in_s:
            in_d = not in_d
        elif ch == "#" and not in_s and not in_d:
            return line[:idx]
    return line


def _unquote(val: str) -> str:
    val = val.strip()
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
        return val[1:-1]
    return val


def _parse_hosts_project(hosts_dir: Path, host: str, proj: str) -> tuple[str, str]:
    """Read SSH alias and remote dir for <host>:<proj> without sourcing shell files.
    Supports multi-line and single-line PROJECTS=(...), PROJECTS+=(...), `;`-separated vars, and legacy REMOTE_DIR."""
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", host) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", proj):
        return "", ""
    alias = host
    remote_dir = ""
    legacy_remote_dir = ""
    conf_file = hosts_dir / f"{host}.conf"
    if conf_file.is_file():
        cleaned_lines = [_strip_shell_comment(raw).strip() for raw in conf_file.read_text(encoding="utf-8", errors="replace").splitlines()]
        text = "\n".join(line for line in cleaned_lines if line)
        # Parse scalar assignments (handles `;` separated statements on one line)
        for m in re.finditer(r'(?:^|[;\s])SSH_ALIAS=("[^"]*"|\'[^\']*\'|[^;\s]+)', text, re.M):
            alias = _unquote(m.group(1))
        for m in re.finditer(r'(?:^|[;\s])REMOTE_DIR=("[^"]*"|\'[^\']*\'|[^;\s]+)', text, re.M):
            legacy_remote_dir = _unquote(m.group(1))
        # Parse all PROJECTS=(...) and PROJECTS+=(...) blocks
        for block_m in re.finditer(r'(?:^|[;\s])PROJECTS\+?=\(([^)]*)\)', text, re.M | re.S):
            body = block_m.group(1)
            try:
                tokens = shlex.split(body)
            except ValueError:
                tokens = body.split()
            for tok in tokens:
                if "=" in tok:
                    k, v = tok.split("=", 1)
                    if k.strip() == proj:
                        remote_dir = v.strip()
    proj_file = hosts_dir / f"{host}.projects"
    if not remote_dir and proj_file.is_file():
        for raw in proj_file.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            if k.strip() == proj:
                remote_dir = v.strip()
                break
    if not remote_dir and proj == "default" and legacy_remote_dir:
        remote_dir = legacy_remote_dir
    return alias, remote_dir


def _discover_compile_db_local(local_root: Path, max_depth: int = 5) -> Path | None:
    """Find newest compile_commands.json under local_root (bounded depth, skipping VCS/install)."""
    if not local_root.is_dir():
        return None
    skip_dirs = {".git", "install", "log", ".cache", "node_modules", "__pycache__"}
    candidates: list[tuple[float, Path]] = []
    root_depth = len(local_root.parts)
    for cur, dirs, files in os.walk(local_root):
        cur_p = Path(cur)
        depth = len(cur_p.parts) - root_depth
        dirs[:] = [d for d in dirs if d not in skip_dirs and depth < max_depth]
        if "compile_commands.json" in files:
            cc = cur_p / "compile_commands.json"
            try:
                candidates.append((cc.stat().st_mtime, cur_p))
            except OSError:
                continue
    if not candidates:
        return None
    candidates.sort(key=lambda item: item[0], reverse=True)
    return candidates[0][1]


def _normalize_local_dir(raw: str) -> str:
    if not raw:
        return ""
    return os.path.normpath(os.path.expanduser(raw))


def resolve_config(cwd: Path | None = None, hosts_dir: Path | None = None, mount_base: Path | None = None) -> dict[str, str]:
    ssh_host = _env_first("REMOTE_CLANGD_SSH_HOST", "KITT_CLANGD_SSH_HOST")
    local_root = _normalize_local_dir(_env_first("REMOTE_CLANGD_LOCAL_ROOT", "KITT_CLANGD_LOCAL_ROOT"))
    remote_root = posixpath.normpath(_env_first("REMOTE_CLANGD_REMOTE_ROOT", "KITT_CLANGD_REMOTE_ROOT")) if _env_first("REMOTE_CLANGD_REMOTE_ROOT", "KITT_CLANGD_REMOTE_ROOT") else ""
    compile_db_dir = posixpath.normpath(_env_first("REMOTE_CLANGD_BUILD_DIR", "KITT_CLANGD_BUILD_DIR")) if _env_first("REMOTE_CLANGD_BUILD_DIR", "KITT_CLANGD_BUILD_DIR") else ""

    raw_cwd = cwd or Path.cwd()
    raw_mbase = mount_base or Path(os.environ.get("REMOTE_AI_MOUNT_BASE", str(Path.home() / "remote")))
    mbase_logical = Path(os.path.normpath(os.path.abspath(os.path.expanduser(str(raw_mbase)))))
    mbase_resolved = mbase_logical.resolve()
    cwd_logical = Path(os.path.normpath(os.path.abspath(os.path.expanduser(str(raw_cwd)))))
    cwd_resolved = cwd_logical.resolve()
    hdir = (hosts_dir or Path(os.environ.get("REMOTE_AI_HOSTS_DIR", str(REPO_ROOT / "hosts.d")))).expanduser()

    parts: tuple[str, ...] = ()
    matched_mbase = mbase_logical
    for cand_cwd, cand_base in ((cwd_logical, mbase_logical), (cwd_resolved, mbase_resolved), (cwd_logical, mbase_resolved)):
        try:
            parts = cand_cwd.relative_to(cand_base).parts
            matched_mbase = cand_base
            break
        except ValueError:
            continue

    if len(parts) >= 2:
        host_id, proj = parts[0], parts[1]
        inferred_local = str(matched_mbase / host_id / proj)
        alias, inferred_remote = _parse_hosts_project(hdir, host_id, proj)
        if not ssh_host and alias:
            ssh_host = alias
        if not local_root:
            local_root = inferred_local
        if not remote_root and inferred_remote:
            remote_root = posixpath.normpath(inferred_remote)

    if not compile_db_dir and local_root and remote_root:
        local_root_p = Path(local_root)
        found = _discover_compile_db_local(local_root_p)
        if found is not None:
            rel_build = found.relative_to(local_root_p).as_posix()
            compile_db_dir = remote_root if rel_build == "." else f"{remote_root}/{rel_build}"
        else:
            compile_db_dir = f"{remote_root}/build"

    return {
        "ssh_host": ssh_host,
        "local_root": local_root,
        "remote_root": remote_root,
        "compile_db_dir": compile_db_dir,
    }


def to_remote_path(p: str, local_root: str, remote_root: str) -> str:
    p = p.strip()
    lr = posixpath.normpath(local_root) if local_root else ""
    rr = posixpath.normpath(remote_root) if remote_root else ""
    if p.startswith("/"):
        norm_p = posixpath.normpath(p)
        if rr and (norm_p == rr or norm_p.startswith(rr + "/")):
            return norm_p
        if lr and (norm_p == lr or norm_p.startswith(lr + "/")):
            return rr + norm_p[len(lr):]
        return norm_p
    return posixpath.normpath(posixpath.join(rr, p))


def to_local_path(remote_p: str, local_root: str, remote_root: str) -> str:
    lr = posixpath.normpath(local_root) if local_root else ""
    rr = posixpath.normpath(remote_root) if remote_root else ""
    norm_p = posixpath.normpath(remote_p)
    if rr and (norm_p == rr or norm_p.startswith(rr + "/")):
        return lr + norm_p[len(rr):]
    return norm_p


def path_to_uri(remote_p: str) -> str:
    return "file://" + quote(remote_p, safe="/:")


def uri_to_display(uri: str, remote_root: str) -> str:
    p = unquote(uri[len("file://"):]) if uri.startswith("file://") else uri
    rr = posixpath.normpath(remote_root) if remote_root else ""
    if rr and p.startswith(rr + "/"):
        return p[len(rr) + 1:]
    return p


class RemoteClangdClient:
    def __init__(self, config: dict[str, str] | None = None) -> None:
        self._explicit_cfg = config
        self.cfg: dict[str, str] = {}
        self.proc: subprocess.Popen | None = None
        self.lock = threading.Lock()
        self._pending_lock = threading.Lock()
        self.next_id = 1
        self.pending: dict[int, tuple[threading.Event, dict]] = {}
        self.opened: dict[str, int] = {}
        self.ready = False

    def _get_cfg(self, hint_path: str = "") -> dict[str, str]:
        if self.cfg:
            return self.cfg
        if self._explicit_cfg is not None:
            cfg = dict(self._explicit_cfg)
        else:
            hint_dir = Path(hint_path).parent if hint_path and hint_path.startswith("/") else None
            cfg = resolve_config()
            if hint_dir is not None and not cfg.get("remote_root"):
                cfg = resolve_config(cwd=hint_dir)
        missing = [k for k in ("ssh_host", "local_root", "remote_root", "compile_db_dir") if not cfg.get(k)]
        if missing:
            raise RuntimeError(
                f"缺少远程 clangd 配置 ({', '.join(missing)})。"
                "请在 ~/remote/<host>/<project> 下启动，或设置 REMOTE_CLANGD_SSH_HOST / "
                "REMOTE_CLANGD_LOCAL_ROOT / REMOTE_CLANGD_REMOTE_ROOT / REMOTE_CLANGD_BUILD_DIR。"
            )
        # 仅在完整校验通过后才缓存，避免首次调用无路径时永久污染配置
        self.cfg = cfg
        return self.cfg

    def close(self) -> None:
        proc = self.proc
        self.proc = None
        self.ready = False
        self._fail_all("client closed")
        if proc is not None and proc.poll() is None:
            try:
                proc.terminate()
                proc.wait(timeout=2.0)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass

    def ensure_started(self, hint_path: str = "") -> None:
        cfg = self._get_cfg(hint_path=hint_path)
        if self.proc is not None and self.proc.poll() is None and self.ready:
            return
        self.close()
        remote_cmd = (
            f"nice -n 10 clangd --compile-commands-dir={shlex.quote(cfg['compile_db_dir'])} "
            f"--background-index --clang-tidy=false --pch-storage=memory -j=2 --log=error"
        )
        proc = subprocess.Popen(
            ["/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "--", cfg["ssh_host"], remote_cmd],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        self.proc = proc
        self.opened.clear()
        t = threading.Thread(target=self._reader_loop, args=(proc,), daemon=True)
        t.start()
        try:
            resp = self._request(
                "initialize",
                {
                    "processId": None,
                    "rootUri": path_to_uri(cfg["remote_root"]),
                    "capabilities": {
                        "textDocument": {
                            "hover": {"contentFormat": ["markdown", "plaintext"]},
                            "definition": {"linkSupport": False},
                            "references": {},
                        },
                        "workspace": {"symbol": {}},
                    },
                },
                timeout=15.0,
            )
            if "error" in resp:
                raise RuntimeError(f"clangd initialize failed: {resp['error']}")
            self._notify("initialized", {})
            self.ready = True
        except Exception:
            self.close()
            raise

    def _write_lsp(self, obj: dict) -> None:
        if not (self.proc and self.proc.stdin):
            raise RuntimeError("remote clangd stdin unavailable")
        body = json.dumps(obj, separators=(",", ":")).encode("utf-8")
        header = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
        self.proc.stdin.write(header + body)
        self.proc.stdin.flush()

    def _reader_loop(self, proc: subprocess.Popen) -> None:
        stream = proc.stdout
        if stream is None:
            self._fail_all("remote clangd stdout unavailable", proc=proc)
            return
        while True:
            headers: dict[str, str] = {}
            while True:
                line = stream.readline()
                if not line:
                    self._fail_all("remote clangd exited", proc=proc)
                    return
                s = line.decode("ascii", errors="ignore").strip()
                if not s:
                    break
                if ":" in s:
                    k, v = s.split(":", 1)
                    headers[k.lower().strip()] = v.strip()
            try:
                clen = int(headers.get("content-length", "0"))
            except ValueError:
                clen = 0
            if clen <= 0:
                continue
            body = stream.read(clen)
            if not body:
                self._fail_all("remote clangd EOF", proc=proc)
                return
            try:
                msg = json.loads(body.decode("utf-8"))
            except json.JSONDecodeError:
                continue
            if not isinstance(msg, dict):
                continue
            mid = msg.get("id")
            # 排除 server-to-client 请求（带 method 字段），避免与客户端请求 ID 碰撞
            if mid is not None and "method" not in msg and proc is self.proc:
                with self._pending_lock:
                    entry = self.pending.pop(mid, None)
                if entry is not None:
                    ev, box = entry
                    box["msg"] = msg
                    ev.set()

    def _fail_all(self, reason: str, proc: subprocess.Popen | None = None) -> None:
        if proc is not None and proc is not self.proc:
            return
        self.ready = False
        with self._pending_lock:
            items = list(self.pending.items())
            self.pending.clear()
        for _mid, (ev, box) in items:
            box["msg"] = {"error": {"message": reason}}
            ev.set()

    def _notify(self, method: str, params: dict) -> None:
        self._write_lsp({"jsonrpc": "2.0", "method": method, "params": params})

    def _request(self, method: str, params: dict, timeout: float = 12.0) -> dict:
        ev = threading.Event()
        box: dict = {}
        with self._pending_lock:
            rid = self.next_id
            self.next_id += 1
            self.pending[rid] = (ev, box)
        try:
            self._write_lsp({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        except Exception:
            with self._pending_lock:
                self.pending.pop(rid, None)
            raise
        if not ev.wait(timeout):
            with self._pending_lock:
                self.pending.pop(rid, None)
            raise TimeoutError(f"clangd {method} timed out after {timeout}s")
        return box.get("msg", {})

    def _ensure_open(self, remote_p: str) -> str:
        cfg = self._get_cfg()
        uri = path_to_uri(remote_p)
        local_p = Path(to_local_path(remote_p, cfg["local_root"], cfg["remote_root"]))
        if not local_p.is_file():
            raise FileNotFoundError(f"本地 SSHFS 未找到文件: {local_p}")
        mtime_ns = local_p.stat().st_mtime_ns
        prev = self.opened.get(uri)
        if prev == mtime_ns:
            return uri
        text = local_p.read_text(encoding="utf-8", errors="replace")
        if prev is not None:
            self._notify("textDocument/didClose", {"textDocument": {"uri": uri}})
        self._notify(
            "textDocument/didOpen",
            {
                "textDocument": {
                    "uri": uri,
                    "languageId": "cpp",
                    "version": int(time.time()),
                    "text": text,
                }
            },
        )
        self.opened[uri] = mtime_ns
        return uri

    @staticmethod
    def _check_resp_error(method: str, resp: dict) -> None:
        if "error" in resp:
            raise RuntimeError(f"clangd {method} error: {resp['error']}")

    def definition(self, file_p: str, line: int, col: int) -> str:
        with self.lock:
            self.ensure_started(hint_path=file_p)
            cfg = self._get_cfg()
            uri = self._ensure_open(to_remote_path(file_p, cfg["local_root"], cfg["remote_root"]))
            resp = self._request(
                "textDocument/definition",
                {"textDocument": {"uri": uri}, "position": {"line": line - 1, "character": col - 1}},
            )
        self._check_resp_error("definition", resp)
        res = resp.get("result")
        if not res:
            return "(no definition found)"
        locs = res if isinstance(res, list) else [res]
        lines = []
        for loc in locs:
            u = loc.get("uri") or loc.get("targetUri", "")
            rng = loc.get("range") or loc.get("targetSelectionRange", {})
            st = rng.get("start", {})
            lines.append(f"{uri_to_display(u, cfg['remote_root'])}:{st.get('line', 0) + 1}:{st.get('character', 0) + 1}")
        return "\n".join(lines)

    def references(self, file_p: str, line: int, col: int, limit: int = 40) -> str:
        with self.lock:
            self.ensure_started(hint_path=file_p)
            cfg = self._get_cfg()
            uri = self._ensure_open(to_remote_path(file_p, cfg["local_root"], cfg["remote_root"]))
            resp = self._request(
                "textDocument/references",
                {
                    "textDocument": {"uri": uri},
                    "position": {"line": line - 1, "character": col - 1},
                    "context": {"includeDeclaration": True},
                },
                timeout=20.0,
            )
        self._check_resp_error("references", resp)
        res = resp.get("result") or []
        if not res:
            return "(no references found; background index may still be warming up)"
        out = []
        for loc in res[:limit]:
            st = loc.get("range", {}).get("start", {})
            out.append(f"{uri_to_display(loc.get('uri', ''), cfg['remote_root'])}:{st.get('line', 0) + 1}:{st.get('character', 0) + 1}")
        if len(res) > limit:
            out.append(f"... ({len(res) - limit} more)")
        return "\n".join(out)

    def hover(self, file_p: str, line: int, col: int) -> str:
        with self.lock:
            self.ensure_started(hint_path=file_p)
            cfg = self._get_cfg()
            uri = self._ensure_open(to_remote_path(file_p, cfg["local_root"], cfg["remote_root"]))
            resp = self._request(
                "textDocument/hover",
                {"textDocument": {"uri": uri}, "position": {"line": line - 1, "character": col - 1}},
            )
        self._check_resp_error("hover", resp)
        res = resp.get("result")
        if not res:
            return "(no hover info)"
        c = res.get("contents")
        if isinstance(c, dict):
            return str(c.get("value", ""))[:4000]
        if isinstance(c, list):
            return "\n".join(x.get("value", str(x)) if isinstance(x, dict) else str(x) for x in c)[:4000]
        return str(c)[:4000]

    def workspace_symbols(self, query: str, limit: int = 30) -> str:
        with self.lock:
            self.ensure_started()
            cfg = self._get_cfg()
            resp = self._request("workspace/symbol", {"query": query}, timeout=15.0)
        self._check_resp_error("workspace/symbol", resp)
        res = resp.get("result") or []
        if not res:
            return f"(no symbols matching {query!r}; background index may still be warming up)"
        out = []
        for sym in res[:limit]:
            loc = sym.get("location", {})
            st = loc.get("range", {}).get("start", {})
            container = sym.get("containerName")
            name = f"{container}::{sym.get('name')}" if container else sym.get("name", "")
            out.append(f"{name}  ->  {uri_to_display(loc.get('uri', ''), cfg['remote_root'])}:{st.get('line', 0) + 1}")
        return "\n".join(out)


CLIENT = RemoteClangdClient()
atexit.register(CLIENT.close)


def _pos_int(val: object, name: str, minimum: int = 1, maximum: int | None = None) -> int:
    if isinstance(val, bool) or not isinstance(val, int):
        try:
            if isinstance(val, bool):
                raise ValueError
            iv = int(val)  # type: ignore[arg-type]
        except Exception:
            raise ValueError(f"{name} 必须为整数") from None
    else:
        iv = val
    if iv < minimum:
        raise ValueError(f"{name} 必须 >= {minimum}")
    if maximum is not None and iv > maximum:
        iv = maximum
    return iv


def handle_tool_call(name: str, args: dict, client: RemoteClangdClient | None = None) -> str:
    if not isinstance(args, dict):
        raise ValueError("arguments 必须为 JSON 对象")
    cli = client or CLIENT
    if name == "cpp_definition":
        return cli.definition(str(args["file"]), _pos_int(args["line"], "line"), _pos_int(args["col"], "col"))
    if name == "cpp_references":
        lim = _pos_int(args.get("limit", 40), "limit", 1, 200)
        return cli.references(str(args["file"]), _pos_int(args["line"], "line"), _pos_int(args["col"], "col"), lim)
    if name == "cpp_hover":
        return cli.hover(str(args["file"]), _pos_int(args["line"], "line"), _pos_int(args["col"], "col"))
    if name == "cpp_workspace_symbols":
        lim = _pos_int(args.get("limit", 30), "limit", 1, 100)
        return cli.workspace_symbols(str(args["query"]), lim)
    raise ValueError(f"未知工具: {name}")


def _send(obj: dict) -> None:
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def main() -> int:
    try:
        for raw in sys.stdin:
            line = raw.strip()
            if not line:
                continue
            try:
                req = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(req, dict):
                continue
            req_id = req.get("id")
            method = req.get("method", "")
            raw_params = req.get("params")
            params = raw_params if isinstance(raw_params, dict) else {}
            if method == "notifications/initialized":
                continue
            if method == "initialize":
                _send({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "protocolVersion": PROTOCOL_VERSION,
                        "capabilities": {"tools": {}},
                        "serverInfo": SERVER_INFO,
                    },
                })
            elif method == "tools/list":
                _send({"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}})
            elif method == "tools/call":
                tname = params.get("name", "") if isinstance(params.get("name"), str) else ""
                raw_args = params.get("arguments")
                targs = raw_args if isinstance(raw_args, dict) else {}
                try:
                    text = handle_tool_call(tname, targs)
                    _send({
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {"content": [{"type": "text", "text": text}], "isError": False},
                    })
                except Exception as exc:
                    _send({
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {"content": [{"type": "text", "text": f"ERROR: {exc}"}], "isError": True},
                    })
            elif req_id is not None:
                _send({"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": f"Method not found: {method}"}})
    finally:
        CLIENT.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
