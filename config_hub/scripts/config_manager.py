#!/usr/bin/env python3
"""
AI_Code Config Hub Manager (`bin/ai_config`)
Zero-dependency Python 3.11+ engine for:
  - overview : Complete personal configuration inventory across all AI tools
  - status   : 1-screen dashboard (versions, models, modes, rules, skills, doctor)
  - doctor   : Anti-sabotage, scope-leakage, dead-path, and drift auditor
  - inspect  : Readable secret-masked details for selected target(s)
  - diff     : Read-only preview of symlinks and declarative overlays
  - apply    : Transactional symlink + declarative overlay merge (atomic + backed up)
  - backups  : List available transactional rollback snapshots
  - rollback : 1-click full restore to any previous backup (reversible!)
  - export   : Export complete secret-masked Markdown snapshot for review
"""

from __future__ import annotations

import argparse
import copy
import datetime as dt
import difflib
import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import stat
import sys
import tempfile
import tomllib
from pathlib import Path
from typing import Any

# ----------------------------- Manifest Loading (True SSOT) -----------------------------

REPO_ROOT = Path(__file__).resolve().parents[2]
HUB_ROOT = REPO_ROOT / "config_hub"
MANIFEST_PATH = HUB_ROOT / "manifest.toml"

LEAK_PATTERNS = [
    (r"\bIntel\s+Ultra\s+5\b|\b225H\b", "单台笔记本 CPU 型号泄漏"),
    (r"\barm_simulation\b|tools/ctest_safe\.sh", "单项目 arm_simulation 泄漏"),
    (r"\batom_robot_test\b|\b18_vision_servo\b|\b19_human_interaction\b", "单项目 atom_robot_test 泄漏"),
    (r"\bJ6\s*/\s*J7\b|除以\s*10|A-99|\bK15\b|Thor\s+AGX", "单机型/控制器常数泄漏"),
]

COT_SABOTAGE_PATTERNS = [
    (r"必须使用中文.{0,20}思考过程|包括思考过程|思考过程.{0,12}(必须|只能|全用)中文", "强制内部思考过程使用单一语言"),
]

RIGID_TEMPLATE_PATTERNS = [
    (r"^#\s*回复结构\b", "全局强制固定回复分段模板（容易抢占注意力并诱发凑字）"),
]

# 键名判定: 命中即遮盖其字符串值(长度 >= MASK_MIN_LEN)。(^|[_.-])key$ 覆盖 OPENAI_KEY / DEEPSEEK_KEY / key
SECRET_KEY_RE = re.compile(
    r"(api[_-]?key|(^|[_.-])key$|token|secret|passw|auth|bearer|cookie|credential|private|(^|[_.-])pat$|session[_-]?(id|key|token))",
    re.I,
)
# 值判定: 与键名无关的已知密钥形态
SECRET_VAL_RE = re.compile(
    r"(sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9_]{8,}|github_pat_[A-Za-z0-9_]{8,}|xox[abprs]-[A-Za-z0-9-]+"
    r"|AKIA[0-9A-Z]{12,}|AIza[0-9A-Za-z_-]{20,})"
)
# 带上下文的值: Bearer <x>、URL userinfo、URL 查询参数中的 key/token
_SECRET_CTX_RES = [
    (re.compile(r"(\bBearer\s+)[^\s\"',}]+", re.I), r"\g<1>***MASKED***"),
    (re.compile(r"(://[^/\s:@\"']+:)[^@\s\"']+(@)"), r"\g<1>***MASKED***\g<2>"),
    (re.compile(r"([?&](?:key|api_key|apikey|token|access_token|sig|signature|password)=)[^&\s\"']+", re.I), r"\g<1>***MASKED***"),
]
# key = value / key: value(JSON、TOML 含引号键与 inline table、shell 环境赋值)
_SECRET_PAIR_RE = re.compile(
    r"(?P<q>[\"']?)(?P<k>[A-Za-z0-9_.-]+)(?P=q)(?P<sep>\s*[=:]\s*)(?P<v>\"[^\"]*\"|'[^']*'|[^\s,}\]\"']+)"
)
# 命令行敏感参数: --token x、--api-key=x、"--token", "x"
_SECRET_FLAG_RE = re.compile(r"(?P<f>--?[A-Za-z][A-Za-z0-9_-]*)(?P<sep>=|[\"']?\s*,\s*[\"']?|\s+)(?P<v>[^\s\"',\]]+)")
MASK = "***MASKED***"
MASK_MIN_LEN = 6


def load_manifest() -> dict[str, Any]:
    if not MANIFEST_PATH.exists():
        raise SystemExit(f"Manifest missing: {MANIFEST_PATH}")
    return tomllib.loads(MANIFEST_PATH.read_text(encoding="utf-8"))


MANIFEST = load_manifest()
BUDGETS: dict[str, int] = dict(MANIFEST.get("budgets", {}))
GLOBAL_CORE_SOURCE = HUB_ROOT / MANIFEST["global"]["core_principles"]
STATUSLINE_SOURCE = HUB_ROOT / MANIFEST["global"]["statusline_source"]
TITLE_SOURCE = HUB_ROOT / MANIFEST["global"]["title_source"] if MANIFEST.get("global", {}).get("title_source") else None
LEGACY_CLAUDE_RULES: list[str] = list(MANIFEST.get("legacy", {}).get("claude_retired_rules", []))


def collect_domain_rules() -> list[Path]:
    rules: list[Path] = []
    for dcfg in MANIFEST.get("domains", {}).values():
        if isinstance(dcfg, dict) and dcfg.get("enabled", True):
            for rel in dcfg.get("rules", []):
                rules.append(HUB_ROOT / rel)
    return rules


def collect_skill_sources() -> list[Path]:
    skills: list[Path] = []
    for dcfg in MANIFEST.get("domains", {}).values():
        if isinstance(dcfg, dict) and dcfg.get("enabled", True):
            for rel in dcfg.get("skills", []):
                skills.append(HUB_ROOT / rel)
    for rel in MANIFEST.get("meta", {}).get("skills", []):
        skills.append(HUB_ROOT / rel)
    return skills


DOMAIN_RULE_SOURCES = collect_domain_rules()
SKILL_SOURCES = collect_skill_sources()


# ----------------------------- Utility Helpers -----------------------------

def get_home(override: str | None = None) -> Path:
    if override:
        return Path(override).expanduser().resolve()
    env_home = os.environ.get("AI_CONFIG_HOME")
    if env_home:
        return Path(env_home).expanduser().resolve()
    return Path.home()


def expand_target_path(raw: str, home: Path) -> Path:
    if raw.startswith("~/"):
        return home / raw[2:]
    if raw == "~":
        return home
    return Path(raw)


def backup_root(home: Path) -> Path:
    return home / ".local" / "state" / "ai_config" / "backups"


def export_dir(home: Path) -> Path:
    """Default export location: outside the repo (exports contain personal paths and security posture)."""
    return home / ".local" / "state" / "ai_config" / "exports"


def _fsync_dir(directory: Path) -> None:
    try:
        fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    except OSError:
        return
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def atomic_write_text(path: Path, content: str, mode: int | None = None) -> None:
    """Write via O_EXCL temp file + fsync + rename. Keeps the existing file mode (new files: 0600)
    unless `mode` is given; never follows a symlink at `path` (callers refuse symlinked targets)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    if mode is None:
        try:
            mode = stat.S_IMODE(path.lstat().st_mode) if not path.is_symlink() else 0o600
        except FileNotFoundError:
            mode = 0o600
    fd, tmpname = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    tmp = Path(tmpname)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise
    _fsync_dir(path.parent)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def is_secret_key(name: Any) -> bool:
    return bool(SECRET_KEY_RE.search(str(name).lstrip("-")))


def _mask_pair(m: re.Match[str]) -> str:
    v = m.group("v")
    inner = v[1:-1] if v[:1] in "\"'" and len(v) >= 2 else v
    if not is_secret_key(m.group("k")) or len(inner) < MASK_MIN_LEN or inner == MASK:
        return m.group(0)
    q = v[0] if v[:1] in "\"'" else ""
    return f"{m.group('q')}{m.group('k')}{m.group('q')}{m.group('sep')}{q}{MASK}{q}"


def _mask_flag(m: re.Match[str]) -> str:
    if not is_secret_key(m.group("f")) or len(m.group("v")) < MASK_MIN_LEN:
        return m.group(0)
    return f"{m.group('f')}{m.group('sep')}{MASK}"


def mask_text_secrets(text: str) -> str:
    """Line-oriented masking for raw config text / command strings (TOML, JSON, shell)."""
    out = []
    for line in text.split("\n"):
        # 先处理带上下文的形态(Bearer x 等),再按键名/参数名遮盖,避免键名规则先吃掉 "Bearer" 而漏掉真正的值
        for rx, repl in _SECRET_CTX_RES:
            line = rx.sub(repl, line)
        line = SECRET_VAL_RE.sub(MASK, line)
        line = _SECRET_PAIR_RE.sub(_mask_pair, line)
        line = _SECRET_FLAG_RE.sub(_mask_flag, line)
        out.append(line)
    return "\n".join(out)


def mask_secrets(obj: Any, secret: bool = False) -> Any:
    """Structural masking: values under secret-looking keys, the item following a secret flag
    in argument lists (["--api-key", "x"]), and known secret shapes anywhere. No plaintext prefix/suffix kept."""
    if isinstance(obj, dict):
        return {k: mask_secrets(v, secret or is_secret_key(k)) for k, v in obj.items()}
    if isinstance(obj, list):
        out: list[Any] = []
        flag = False
        for x in obj:
            if isinstance(x, str) and (secret or flag) and len(x) >= MASK_MIN_LEN:
                out.append(MASK)
            else:
                out.append(mask_secrets(x, secret))
            flag = isinstance(x, str) and x.startswith("-") and "=" not in x and is_secret_key(x)
        return out
    if isinstance(obj, str):
        if secret and len(obj) >= MASK_MIN_LEN:
            return MASK
        return mask_text_secrets(obj)
    return obj


def get_cli_version(cmd: str) -> str:
    exe = shutil.which(cmd)
    if not exe:
        return "not installed"
    try:
        proc = subprocess.run([exe, "--version"], capture_output=True, text=True, timeout=3)
        out = (proc.stdout or proc.stderr or "").strip().splitlines()
        return out[0] if out else "installed"
    except Exception:
        return "installed"


def read_text_safe(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except Exception:
        return ""


def load_json_safe(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


class ConfigError(Exception):
    """Live config cannot be safely parsed / edited: callers must fail closed."""


def load_json_strict(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ConfigError(f"{path} is not valid UTF-8 JSON ({exc}); fix it manually, refusing to merge") from exc
    if not isinstance(data, dict):
        raise ConfigError(f"{path} top-level is not a JSON object; refusing to merge")
    return data


def read_toml_text_strict(path: Path) -> str:
    if not path.exists():
        return ""
    try:
        raw = path.read_text(encoding="utf-8")
        tomllib.loads(raw)
    except (UnicodeDecodeError, tomllib.TOMLDecodeError) as exc:
        raise ConfigError(f"{path} is not valid UTF-8 TOML ({exc}); fix it manually, refusing to merge") from exc
    return raw


def load_toml_safe(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {}
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def file_metrics(path: Path) -> tuple[int, int]:
    if not path.exists():
        return (0, 0)
    raw = path.read_bytes()
    lines = len(raw.decode("utf-8", errors="replace").splitlines())
    return (lines, len(raw))


def symlink_state(target: Path, expected_src: Path) -> str:
    if target.is_symlink():
        if not target.exists():
            return "BROKEN_LINK"
        try:
            if target.resolve() == expected_src.resolve():
                return "SYNCED"
            return f"LINK_OTHER({os.readlink(target)})"
        except Exception:
            return "BROKEN_LINK"
    if target.exists():
        if target.is_file() and expected_src.is_file():
            if read_text_safe(target) == read_text_safe(expected_src):
                return "COPY_MATCH"
        return "DRIFTED"
    return "MISSING"


def list_skills_in(directory: Path) -> list[dict[str, str]]:
    items: list[dict[str, str]] = []
    if not directory.exists():
        return items
    for entry in sorted(directory.iterdir()):
        if entry.name.startswith("."):
            continue
        if entry.is_symlink() and not entry.exists():
            items.append({"name": entry.name, "path": str(entry), "origin": "BROKEN_LINK"})
            continue
        skill_md = entry / "SKILL.md"
        if skill_md.exists():
            if entry.is_symlink():
                resolved = str(entry.resolve())
                origin = "SSOT软链" if resolved.startswith(str(HUB_ROOT.resolve())) else f"外部软链({os.readlink(entry)})"
            else:
                origin = "本机未托管"
            items.append({"name": entry.name, "path": str(entry), "origin": origin})
    return items


# 这些数组是用户的安全/权限规则: overlay 只追加缺失条目(保持用户原有顺序),绝不整份替换
UNION_LIST_KEYS = {"permissions.allow", "permissions.deny", "permissions.ask", "permissions.additionalDirectories"}


def deep_merge_dict(base: dict[str, Any], patch: dict[str, Any], _prefix: str = "") -> dict[str, Any]:
    result = copy.deepcopy(base)
    for k, v in patch.items():
        kp = f"{_prefix}.{k}" if _prefix else str(k)
        if isinstance(v, dict) and isinstance(result.get(k), dict):
            result[k] = deep_merge_dict(result[k], v, kp)
        elif kp in UNION_LIST_KEYS and isinstance(v, list) and isinstance(result.get(k), list):
            merged = list(result[k])
            merged.extend(copy.deepcopy(x) for x in v if x not in merged)
            result[k] = merged
        else:
            result[k] = copy.deepcopy(v)
    return result


def unset_dotted_key(data: dict[str, Any], dotted: str) -> bool:
    parts = dotted.split(".")
    cur: Any = data
    parents: list[tuple[dict[str, Any], str]] = []
    for p in parts[:-1]:
        if isinstance(cur, dict) and p in cur:
            parents.append((cur, p))
            cur = cur[p]
        else:
            return False
    leaf = parts[-1]
    if isinstance(cur, dict) and leaf in cur:
        del cur[leaf]
        for parent, key in reversed(parents):
            if isinstance(parent.get(key), dict) and len(parent[key]) == 0:
                del parent[key]
            else:
                break
        return True
    return False


def expand_placeholders(obj: Any, home: Path) -> Any:
    """Expand portable ${HOME} and ${AI_CODE_ROOT} placeholders inside overlay templates."""
    if isinstance(obj, dict):
        return {k: expand_placeholders(v, home) for k, v in obj.items()}
    if isinstance(obj, list):
        return [expand_placeholders(x, home) for x in obj]
    if isinstance(obj, str):
        return obj.replace("${HOME}", str(home)).replace("${AI_CODE_ROOT}", str(REPO_ROOT))
    return obj


# ----------------------------- Target Definitions -----------------------------

def target_paths(home: Path) -> dict[str, dict[str, Path]]:
    out: dict[str, dict[str, Path]] = {}
    for tname, tcfg in MANIFEST.get("targets", {}).items():
        entry: dict[str, Path] = {}
        for k, v in tcfg.items():
            if k == "settings_overlay":
                entry["overlay"] = HUB_ROOT / v
            elif k == "settings_file":
                entry["settings"] = expand_target_path(v, home)
            else:
                entry[k] = expand_target_path(v, home)
        out[tname] = entry
    return out


def resolve_targets(arg: str) -> list[str]:
    aliases = {"agy": "antigravity", "antigravity": "antigravity", "claude": "claude", "codex": "codex"}
    if arg == "all":
        return ["antigravity", "claude", "codex"]
    if arg in aliases:
        return [aliases[arg]]
    raise SystemExit(f"Unknown target '{arg}'. Choose from: antigravity (agy), claude, codex, all.")


# ----------------------------- Overlay Computation -----------------------------

def compute_json_overlay_result(live: dict[str, Any], overlay_path: Path, home: Path) -> dict[str, Any]:
    overlay = expand_placeholders(load_json_strict(overlay_path), home)
    merged = copy.deepcopy(live)
    for key in overlay.get("unset", []):
        unset_dotted_key(merged, key)
    if isinstance(overlay.get("set"), dict):
        merged = deep_merge_dict(merged, overlay["set"])
    # Validate JSON serializability
    json.loads(json.dumps(merged, ensure_ascii=False))
    return merged


_TOML_BARE = r"[A-Za-z0-9_-]+"
_TOML_KEYPART = r'(?:[A-Za-z0-9_-]+|"[^"\n]*"|' + r"'[^'\n]*')"
_TOML_DOTTED = rf"{_TOML_KEYPART}(?:\s*\.\s*{_TOML_KEYPART})*"
_TOML_KEYLINE_RE = re.compile(rf"^\s*(?P<key>{_TOML_DOTTED})\s*=\s*(?P<val>.*)$")
_TOML_HEADER_RE = re.compile(rf"^\s*(?P<arr>\[\[|\[)\s*(?P<name>{_TOML_DOTTED})\s*\]\]?\s*(#.*)?$")
_TOML_ML_QUOTES = ('"' * 3, "'" * 3)


def _toml_key_parts(dotted: str) -> list[str]:
    parts = re.findall(_TOML_KEYPART, dotted)
    return [x[1:-1] if x[:1] in "\"'" else x for x in parts]


def _strip_toml_strings(v: str) -> str:
    """Remove single-line string literals and comments so bracket counting is not fooled."""
    v = re.sub(r'"(?:[^"\\\n]|\\.)*"', '""', v)
    v = re.sub(r"'[^'\n]*'", "''", v)
    return v.split("#", 1)[0]


def _bracket_delta(v: str) -> int:
    t = _strip_toml_strings(v)
    return t.count("[") + t.count("{") - t.count("]") - t.count("}")


def _toml_value_end(lines: list[str], i: int, val: str) -> int:
    """Index of the last line belonging to the value that starts on line i (multi-line strings/arrays/tables)."""
    v = val.strip()
    for q in _TOML_ML_QUOTES:
        if v.startswith(q):
            if v.count(q) >= 2:
                return i
            j = i + 1
            while j < len(lines) and q not in lines[j]:
                j += 1
            return j
    depth = _bracket_delta(v)
    j = i
    while depth > 0 and j + 1 < len(lines):
        j += 1
        depth += _bracket_delta(lines[j])
    return j


def _resolve_skill_path(raw: str, home: Path) -> Path:
    if raw == "~" or raw.startswith("~/"):
        return expand_target_path(raw, home)
    pth = Path(raw)
    return pth if pth.is_absolute() else home / ".codex" / pth


def _set_table_bool(text: str, table: list[str], key: str, value: bool, parsed: dict[str, Any]) -> str:
    """Set `key = true|false` inside [table] (header as bare / "double" / 'single' quoted keys).
    Appends a new table when absent; refuses (ConfigError) when the table exists in a form we cannot edit safely."""
    val = "true" if value else "false"
    lines = text.split("\n")
    hdr_idx = None
    for idx, line in enumerate(lines):
        m = _TOML_HEADER_RE.match(line)
        if m and m.group("arr") == "[" and _toml_key_parts(m.group("name")) == table:
            hdr_idx = idx
            break
    node: Any = parsed
    for part in table:
        node = node.get(part) if isinstance(node, dict) else None
    if hdr_idx is None:
        if node is not None:
            raise ConfigError(f"table {'.'.join(table)} is defined inline/dotted in config.toml; edit it manually")
        name = ".".join(x if re.fullmatch(_TOML_BARE, x) else json.dumps(x) for x in table)
        prefix = (text.rstrip("\n") + "\n\n") if text.strip() else ""
        return prefix + f"[{name}]\n{key} = {val}\n"
    j = hdr_idx + 1
    while j < len(lines):
        if _TOML_HEADER_RE.match(lines[j]):
            break
        km = _TOML_KEYLINE_RE.match(lines[j])
        if km:
            if _toml_key_parts(km.group("key")) == [key]:
                if km.group("val").split("#", 1)[0].strip() not in ("true", "false"):
                    raise ConfigError(f"{'.'.join(table)}.{key} is not a boolean in config.toml; edit it manually")
                lines[j] = re.sub(r"=\s*(true|false)", f"= {val}", lines[j], count=1)
                return "\n".join(lines)
            j = _toml_value_end(lines, j, km.group("val"))
        j += 1
    lines.insert(hdr_idx + 1, f"{key} = {val}")
    return "\n".join(lines)


def apply_codex_toml_overlay_text(raw_toml: str, overlay_path: Path, home: Path, notes: list[str] | None = None) -> str:
    """Surgically apply the Codex TOML overlay without destroying untouched tables/comments.
    Refuses (ConfigError) on constructs it cannot edit safely; validates the result with tomllib (fail closed).
    `notes` (optional) collects UNSET / PRUNE_DEAD_SKILL_PATH lines for user-visible output."""
    overlay = tomllib.loads(read_toml_text_strict(overlay_path))
    ov_meta = overlay.get("overlay", {})
    unset_keys: set[str] = set(ov_meta.get("unset_keys", []))
    prune_dead = bool(ov_meta.get("prune_dead_skill_paths", False))
    set_cfg = overlay.get("set", {})
    notes = notes if notes is not None else []

    if not (unset_keys or prune_dead or set_cfg):
        return raw_toml

    lines = raw_toml.split("\n")
    out_lines: list[str] = []
    i = 0
    current_section: list[str] = []
    while i < len(lines):
        line = lines[i]
        hm = _TOML_HEADER_RE.match(line)
        if hm:
            current_section = _toml_key_parts(hm.group("name"))
            if hm.group("arr") == "[[" and current_section == ["skills", "config"]:
                j = i + 1
                while j < len(lines) and not _TOML_HEADER_RE.match(lines[j]):
                    km = _TOML_KEYLINE_RE.match(lines[j])
                    j = (_toml_value_end(lines, j, km.group("val")) if km else j) + 1
                block = lines[i:j]
                # 块尾的空行/注释属于下一节,剪枝时保留
                body_end = len(block)
                while body_end > 1 and (not block[body_end - 1].strip() or block[body_end - 1].lstrip().startswith("#")):
                    body_end -= 1
                m = re.search(r"""^\s*path\s*=\s*(?:"([^"\n]+)"|'([^'\n]+)')""", "\n".join(block[:body_end]), re.M)
                if prune_dead and m:
                    raw_path = m.group(1) or m.group(2)
                    if not _resolve_skill_path(raw_path, home).exists():
                        notes.append(f"PRUNE_DEAD_SKILL_PATH {raw_path}")
                        out_lines.extend(block[body_end:])
                        i = j
                        continue
                out_lines.extend(block)
                i = j
                continue
            out_lines.append(line)
            i += 1
            continue

        km = _TOML_KEYLINE_RE.match(line)
        if km:
            end = _toml_value_end(lines, i, km.group("val"))
            full_key = ".".join(current_section + _toml_key_parts(km.group("key")))
            if full_key in unset_keys:
                if end != i:
                    raise ConfigError(f"refusing to unset multi-line value '{full_key}' in config.toml; remove it manually")
                notes.append(f"UNSET {full_key}")
                i += 1
                continue
            out_lines.extend(lines[i:end + 1])
            i = end + 1
            continue

        out_lines.append(line)
        i += 1

    text = "\n".join(out_lines)
    try:
        parsed = tomllib.loads(text)
    except tomllib.TOMLDecodeError as exc:
        raise ConfigError(f"config.toml became invalid after unset/prune ({exc}); refusing") from exc

    for section in ("plugins", "features"):
        overrides = set_cfg.get(section, {})
        if not isinstance(overrides, dict):
            continue
        for name, desired in overrides.items():
            table, key = ([section, name], "enabled") if section == "plugins" else ([section], name)
            text = _set_table_bool(text, table, key, bool(desired), parsed)
            parsed = tomllib.loads(text)

    # 只去掉末尾多余空行;不做全局空行压缩(会改动多行字符串内容);空原稿且无写入时保持空串避免新建空文件
    if not text.strip() and not raw_toml:
        return ""
    text = text.rstrip("\n") + "\n"
    try:
        tomllib.loads(text)
    except tomllib.TOMLDecodeError as exc:
        raise ConfigError(f"Generated Codex TOML failed validation: {exc}") from exc
    return text


# ----------------------------- Transactional Snapshot & Rollback -----------------------------

class BackupTransaction:
    """Records exact pre-change state for every touched path (file, dir, symlink, or absent)
    so `rollback` can restore the filesystem cleanly and reversibly.
    Callers record ALL paths and call commit_manifest() BEFORE modifying anything (write-ahead)."""

    def __init__(self, home: Path, target: str, kind: str = "apply") -> None:
        self.home = home
        self.target = target
        self.kind = kind
        stamp = dt.datetime.now().strftime("%Y%m%d_%H%M%S_%f")
        self.backup_id = f"{stamp}_{target}" if kind == "apply" else f"{stamp}_{target}_{kind}"
        self.dir = backup_root(home) / self.backup_id
        self.items_dir = self.dir / "items"
        self.entries: list[dict[str, Any]] = []
        self._recorded: set[str] = set()

    def _ensure_dirs(self) -> None:
        self.items_dir.mkdir(parents=True, exist_ok=True)
        for d in (backup_root(self.home), self.dir, self.items_dir):
            os.chmod(d, 0o700)

    def record_before_touch(self, path: Path) -> None:
        key = str(path)
        if key in self._recorded:
            return
        self._recorded.add(key)
        self._ensure_dirs()
        idx = len(self.entries)
        if path.is_symlink():
            self.entries.append({"path": key, "kind": "symlink", "symlink_target": os.readlink(path)})
        elif path.is_file():
            rel = f"items/{idx:03d}_{path.name}"
            shutil.copy2(path, self.dir / rel)
            self.entries.append({"path": key, "kind": "file", "saved_rel": rel, "sha256": sha256_file(self.dir / rel)})
        elif path.is_dir():
            rel = f"items/{idx:03d}_{path.name}"
            shutil.copytree(path, self.dir / rel, symlinks=True)
            self.entries.append({"path": key, "kind": "dir", "saved_rel": rel})
        else:
            self.entries.append({"path": key, "kind": "absent"})

    def commit_manifest(self) -> Path:
        self._ensure_dirs()
        manifest = {
            "version": 1,
            "backup_id": self.backup_id,
            "target": self.target,
            "kind": self.kind,
            "created_at": dt.datetime.now().isoformat(timespec="seconds"),
            "entries": self.entries,
        }
        mpath = self.dir / "snapshot.json"
        atomic_write_text(mpath, json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", mode=0o600)
        return mpath

    def discard(self) -> None:
        shutil.rmtree(self.dir, ignore_errors=True)


def _is_future_snapshot(data: dict[str, Any], slack_s: int = 300) -> bool:
    try:
        created = dt.datetime.fromisoformat(str(data.get("created_at", "")))
    except ValueError:
        return True
    return created > dt.datetime.now() + dt.timedelta(seconds=slack_s)


def list_backups(home: Path, target_filter: str | None = None) -> list[dict[str, Any]]:
    broot = backup_root(home)
    if not broot.exists():
        return []
    out: list[dict[str, Any]] = []
    for entry in sorted(broot.iterdir(), reverse=True):
        if not entry.is_dir() or entry.is_symlink():
            continue
        snap = entry / "snapshot.json"
        if not snap.exists():
            continue
        data = load_json_safe(snap)
        if not data or not isinstance(data.get("entries"), list):
            continue
        if target_filter and data.get("target") != target_filter:
            continue
        data["_dir"] = str(entry)
        data["_future"] = _is_future_snapshot(data)
        out.append(data)
    return out


# ---- filesystem primitives: never "delete first, create later" for the final path ----

def _lexists(p: Path) -> bool:
    return os.path.lexists(p)


def _scratch_name(dst: Path, tag: str) -> Path:
    return dst.with_name(f".{dst.name}.ai_config_{tag}.{os.getpid()}.{dt.datetime.now().strftime('%H%M%S%f')}")


def _discard_path(p: Path | None) -> None:
    if p is None or not _lexists(p):
        return
    if p.is_dir() and not p.is_symlink():
        shutil.rmtree(p)
    else:
        p.unlink()


def _install(tmp: Path, dst: Path) -> None:
    """Atomically put `tmp` at `dst`. A real directory at dst is moved aside first (rename cannot replace it)."""
    trash = None
    if _lexists(dst) and (tmp.is_dir() and not tmp.is_symlink() or dst.is_dir() and not dst.is_symlink()):
        trash = _scratch_name(dst, "old")
        os.rename(dst, trash)
    try:
        os.replace(tmp, dst)
    except BaseException:
        if trash is not None and not _lexists(dst):
            os.rename(trash, dst)
        raise
    _discard_path(trash)
    _fsync_dir(dst.parent)


def replace_with_symlink(dst: Path, link_target: str | Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = _scratch_name(dst, "new")
    tmp.symlink_to(link_target)
    try:
        _install(tmp, dst)
    finally:
        if _lexists(tmp):
            tmp.unlink()


def remove_path(dst: Path) -> None:
    if not _lexists(dst):
        return
    trash = _scratch_name(dst, "old")
    os.rename(dst, trash)
    _discard_path(trash)


def _restore_entry(ent: dict[str, Any], snap_dir: Path) -> str:
    dst = Path(ent["path"])
    kind = ent["kind"]
    if kind == "absent":
        remove_path(dst)
        return f"REMOVED {dst} (restored to absent)"
    if kind == "symlink":
        replace_with_symlink(dst, ent["symlink_target"])
        return f"RESTORED_SYMLINK {dst} -> {ent['symlink_target']}"
    src = snap_dir / ent["saved_rel"]
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = _scratch_name(dst, "new")
    try:
        if kind == "file":
            shutil.copy2(src, tmp)
        else:
            shutil.copytree(src, tmp, symlinks=True)
        _install(tmp, dst)
    finally:
        _discard_path(tmp)
    return f"RESTORED_{kind.upper()} {dst}"


def restore_entries(entries: list[dict[str, Any]], snap_dir: Path) -> list[str]:
    return [_restore_entry(ent, snap_dir) for ent in entries]


def managed_paths(home: Path, target: str) -> tuple[set[Path], set[Path]]:
    """(exact paths, directories whose direct children are managed) that apply/rollback may touch for `target`."""
    p = target_paths(home)[target]
    exact = {p["global_rules"], p["settings"]}
    if "statusline" in p:
        exact.add(p["statusline"])
    if "title" in p:
        exact.add(p["title"])
    dirs = {p["skills_dir"]}
    if target == "claude":
        dirs.add(p["rules_dir"])
    return exact, dirs


def validate_snapshot(home: Path, snap_data: dict[str, Any]) -> tuple[str, Path, list[dict[str, Any]]]:
    """Full preflight before rollback touches anything. Raises ConfigError on any doubt."""
    target = str(snap_data.get("target", ""))
    if target not in MANIFEST.get("targets", {}):
        raise ConfigError(f"snapshot has unknown target '{target}'")
    snap_dir = Path(snap_data["_dir"]).resolve()
    items_root = snap_dir / "items"
    exact, dirs = managed_paths(home, target)
    entries = snap_data.get("entries")
    if not isinstance(entries, list):
        raise ConfigError("snapshot entries missing")
    for ent in entries:
        if not isinstance(ent, dict) or not isinstance(ent.get("path"), str):
            raise ConfigError(f"malformed snapshot entry: {ent!r}")
        dst = Path(ent["path"])
        if not dst.is_absolute() or ".." in dst.parts or not dst.is_relative_to(home) \
                or not (dst in exact or dst.parent in dirs):
            raise ConfigError(f"snapshot entry outside the managed set of '{target}': {dst}")
        kind = ent.get("kind")
        if kind == "absent":
            continue
        if kind == "symlink":
            if not isinstance(ent.get("symlink_target"), str):
                raise ConfigError(f"snapshot symlink entry without target: {dst}")
            continue
        if kind not in ("file", "dir") or not isinstance(ent.get("saved_rel"), str):
            raise ConfigError(f"malformed snapshot entry for {dst}")
        src = (snap_dir / ent["saved_rel"]).resolve()
        if not src.is_relative_to(items_root):
            raise ConfigError(f"snapshot item escapes the snapshot directory: {ent['saved_rel']}")
        if kind == "file":
            if not src.is_file() or src.is_symlink():
                raise ConfigError(f"snapshot item missing: {src}")
            if "sha256" in ent and sha256_file(src) != ent["sha256"]:
                raise ConfigError(f"snapshot item corrupted (sha256 mismatch): {src}")
        elif not src.is_dir() or src.is_symlink():
            raise ConfigError(f"snapshot item missing: {src}")
    return target, snap_dir, entries


def restore_from_snapshot(home: Path, snap_data: dict[str, Any], dry_run: bool) -> list[str]:
    """Preflight everything -> write the pre_rollback safety snapshot to disk -> restore atomically per path.
    On failure midway, the safety snapshot is replayed so the filesystem returns to its pre-rollback state."""
    target, snap_dir, entries = validate_snapshot(home, snap_data)
    if dry_run:
        verbs = {"absent": "WOULD_REMOVE {p} (was absent before apply)", "symlink": "WOULD_RESTORE_SYMLINK {p} -> {t}",
                 "file": "WOULD_RESTORE_FILE {p} <- {r}", "dir": "WOULD_RESTORE_DIR {p} <- {r}"}
        return [verbs[e["kind"]].format(p=e["path"], t=e.get("symlink_target"), r=e.get("saved_rel")) for e in entries]

    pre_tx = BackupTransaction(home, target, kind="pre_rollback")
    try:
        for ent in entries:
            pre_tx.record_before_touch(Path(ent["path"]))
        pre_tx.commit_manifest()
    except BaseException:
        pre_tx.discard()
        raise
    try:
        logs = restore_entries(entries, snap_dir)
    except BaseException:
        restore_entries(pre_tx.entries, pre_tx.dir)
        raise
    logs.append(f"SAFETY_BACKUP created: {pre_tx.backup_id}")
    return logs


# ----------------------------- Doctor (Health Auditor) -----------------------------

def run_doctor(home: Path) -> list[dict[str, str]]:
    findings: list[dict[str, str]] = []
    paths = target_paths(home)

    def add(severity: str, scope: str, message: str, fix: str = "") -> None:
        findings.append({"severity": severity, "scope": scope, "message": message, "fix": fix})

    # 0. Audit config_hub SSOT purity
    l1_lines, l1_bytes = file_metrics(GLOBAL_CORE_SOURCE)
    if not l1_bytes or l1_lines > BUDGETS["global_rules_fail_lines"] or l1_bytes > BUDGETS["global_rules_fail_bytes"]:
        add("FAIL", "config_hub", f"L1 为空或超过硬预算 ({l1_lines} 行 / {l1_bytes} B)")
    elif l1_lines > BUDGETS.get("global_rules_warn_lines", 60) or l1_bytes > BUDGETS.get("global_rules_warn_bytes", 2800):
        add("WARN", "config_hub", f"L1 core_principles.md 偏长 ({l1_lines} 行 / {l1_bytes} B)", "精简至 <= 60 行")
    else:
        add("PASS", "config_hub", f"L1 core_principles.md 精简达标 ({l1_lines} 行 / {l1_bytes} B)")

    ssot_leaks = 0
    prompt_files = sorted((HUB_ROOT / "prompts").glob("*.md")) if (HUB_ROOT / "prompts").is_dir() else []
    ssot_files = [
        GLOBAL_CORE_SOURCE,
        *DOMAIN_RULE_SOURCES,
        *(s / "SKILL.md" for s in SKILL_SOURCES),
        STATUSLINE_SOURCE,
        *([TITLE_SOURCE] if TITLE_SOURCE is not None else []),
        *prompt_files,
    ]
    if any("title" in p for p in paths.values()) and TITLE_SOURCE is None:
        ssot_leaks += 1
        add("FAIL", "config_hub", "manifest.toml 声明了 target title 但缺少 [global].title_source", "补充 global.title_source")
    for check_file in ssot_files:
        if not check_file.exists():
            ssot_leaks += 1
            add("FAIL", "config_hub", f"manifest.toml 声明的源文件不存在: {check_file}", "修正 manifest.toml 或补齐文件")
            continue
        txt = read_text_safe(check_file)
        for pat, desc in LEAK_PATTERNS:
            if re.search(pat, txt, re.I):
                ssot_leaks += 1
                add("FAIL", "config_hub", f"{check_file.relative_to(REPO_ROOT)} 检测到 {desc}", "移出全局/领域包与通用脚本，仅留在对应项目仓库 AGENTS.md")
        for pat, desc in COT_SABOTAGE_PATTERNS:
            if re.search(pat, txt, re.I):
                ssot_leaks += 1
                add("FAIL", "config_hub", f"{check_file.relative_to(REPO_ROOT)} 检测到 {desc}", "删除对内部思考语言的限制")
    if ssot_leaks == 0 and l1_bytes:
        add("PASS", "config_hub", "L1/L2 与通用脚本零已知单项目泄漏、零思考语言限制，已声明的规则与技能文件存在")

    broken_settings: set[str] = set()
    for target, p in paths.items():
        try:
            ApplyPlan(home, target)
        except (ConfigError, OSError) as exc:
            broken_settings.add(target)
            add("FAIL", target, f"配置预检失败 {exc}")
        if p["global_rules"].is_symlink() and not p["global_rules"].exists():
            add("FAIL", target, "全局规则软链失效")
        for ui_key in ("statusline", "title"):
            ui_path = p.get(ui_key)
            if ui_path is not None and ui_path.is_symlink() and not ui_path.exists():
                add("FAIL", target, f"{ui_key} 软链失效: {ui_path} -> {os.readlink(ui_path)}", f"重新执行 ./bin/ai_config apply {target}")
        dirs = [p["skills_dir"]]
        if "shared_skills_dir" in p:
            dirs.append(p["shared_skills_dir"])
        names = {
            item["name"]
            for directory in dirs
            for item in list_skills_in(directory)
            if item.get("origin") != "BROKEN_LINK"
        }
        if len(names) > BUDGETS["global_skills_warn_count"]:
            add("WARN", target, f"托管目录技能数 {len(names)} 超过本地盘点阈值")
        missing = [src.name for src in SKILL_SOURCES if src.name not in names]
        if missing:
            add("WARN", target, "托管目录缺少技能 " + ", ".join(missing), "核对 diff --rules-only")

    # Helper to flag broken symlinks inside skills/rules dirs
    def check_broken_links(scope: str, directory: Path) -> None:
        if not directory.exists():
            return
        for entry in sorted(directory.iterdir()):
            if entry.is_symlink() and not entry.exists():
                add("FAIL", scope, f"检测到失效软链: {entry} -> {os.readlink(entry)}", "重新执行 apply 或手动删除失效软链")

    def check_ui_command(scope: str, label: str, cfg_val: Any) -> bool:
        if not isinstance(cfg_val, dict) or not cfg_val.get("command"):
            return False
        raw_cmd = str(cfg_val["command"]).strip()
        masked = mask_text_secrets(raw_cmd)
        try:
            argv0 = shlex.split(raw_cmd)[0] if raw_cmd else ""
        except ValueError:
            argv0 = raw_cmd.split()[0] if raw_cmd.split() else ""
        if argv0 and ("/" in argv0 or argv0.startswith("~")):
            cmd_path = Path(argv0).expanduser()
            if not cmd_path.exists() or not os.access(cmd_path, os.X_OK):
                add("FAIL", scope, f"{label} 脚本缺失或不可执行: {masked}", f"运行 ./bin/ai_config apply {scope}")
                return True
        return True

    # 1. Audit Antigravity live config
    agy_p = paths["antigravity"]
    agy_cfg = load_json_safe(agy_p["settings"]) if "antigravity" not in broken_settings else {}
    check_broken_links("antigravity", agy_p["skills_dir"])
    agy_rule_state = symlink_state(agy_p["global_rules"], GLOBAL_CORE_SOURCE)
    if agy_rule_state == "SYNCED":
        add("PASS", "antigravity", "~/.gemini/GEMINI.md 已软链至 config_hub L1 真源")
    elif agy_rule_state == "MISSING":
        add("WARN", "antigravity", "~/.gemini/GEMINI.md 尚未配置", "运行 ./bin/ai_config apply antigravity")
    elif agy_rule_state != "BROKEN_LINK":
        add("WARN", "antigravity", f"~/.gemini/GEMINI.md 状态为 {agy_rule_state}", "运行 ./bin/ai_config diff antigravity 核对")

    if "antigravity" not in broken_settings:
        if agy_cfg.get("agentMode") != "accept-edits":
            add("WARN", "antigravity", f"agentMode={agy_cfg.get('agentMode', 'default')}（改文件可能频繁弹窗）", "应用 overlay 设为 accept-edits（或 --rules-only 保留本机偏好）")
        else:
            add("PASS", "antigravity", "agentMode=accept-edits（编辑免反复确认，命令仍走审批）")

        sl_cfg = agy_cfg.get("statusLine")
        if not isinstance(sl_cfg, dict) or not sl_cfg.get("command"):
            add("WARN", "antigravity", "未配置底部 statusLine 状态栏", "应用 overlay 启用 SSHFS 零阻塞底栏")
        else:
            prev_fails = sum(1 for f in findings if f["severity"] == "FAIL")
            check_ui_command("antigravity", "statusLine", sl_cfg)
            if sum(1 for f in findings if f["severity"] == "FAIL") == prev_fails:
                add("PASS", "antigravity", "已配置底部 statusLine")

        check_ui_command("antigravity", "title", agy_cfg.get("title"))

        tw_list = agy_cfg.get("trustedWorkspaces", [])
        if isinstance(tw_list, list):
            for tw in tw_list:
                if tw == str(home):
                    add("WARN", "antigravity", f"trustedWorkspaces 包含整个家目录 ({tw})，授权面偏宽", "按需收缩为具体工作根目录")
                elif not Path(tw).exists():
                    add("WARN", "antigravity", f"trustedWorkspaces 存在过期无效路径: {tw}", "手动从 settings.json 清理")

    # 2. Audit Claude Code live config
    cl_p = paths["claude"]
    cl_cfg = load_json_safe(cl_p["settings"]) if "claude" not in broken_settings else {}
    check_broken_links("claude", cl_p["skills_dir"])
    check_broken_links("claude", cl_p["rules_dir"])
    cl_lines, cl_bytes = file_metrics(cl_p["global_rules"])
    cl_text = read_text_safe(cl_p["global_rules"])
    if cl_lines > BUDGETS.get("global_rules_fail_lines", 120) or cl_bytes > BUDGETS.get("global_rules_fail_bytes", 5500):
        add("FAIL", "claude", f"~/.claude/CLAUDE.md 体积超标 ({cl_lines} 行 / {cl_bytes} B)，超过本项目静态预算", "对比 diff claude 后切换至精简 L1 真源")
    elif cl_lines > BUDGETS.get("global_rules_warn_lines", 60) or cl_bytes > BUDGETS.get("global_rules_warn_bytes", 2800):
        add("WARN", "claude", f"~/.claude/CLAUDE.md 偏长 ({cl_lines} 行 / {cl_bytes} B)", "考虑迁移至 config_hub L1")
    elif cl_p["global_rules"].exists():
        add("PASS", "claude", f"~/.claude/CLAUDE.md 体积健康 ({cl_lines} 行 / {cl_bytes} B)")
    elif not cl_p["global_rules"].is_symlink():
        add("WARN", "claude", "~/.claude/CLAUDE.md 尚未配置", "运行 ./bin/ai_config apply claude --rules-only")

    for pat, desc in LEAK_PATTERNS:
        if re.search(pat, cl_text, re.I):
            add("WARN", "claude", f"~/.claude/CLAUDE.md 存在 {desc}", "剥离单机/单项目内容")

    for pat, desc in RIGID_TEMPLATE_PATTERNS:
        if re.search(pat, cl_text, re.M):
            add("WARN", "claude", f"~/.claude/CLAUDE.md 存在 {desc}", "去掉固定模板，允许模型按任务伸缩")

    for pat, desc in COT_SABOTAGE_PATTERNS:
        if re.search(pat, cl_text, re.I):
            add("FAIL", "claude", f"~/.claude/CLAUDE.md 存在 {desc}", "改为仅限面向用户输出使用中文")

    if "claude" not in broken_settings:
        if isinstance(cl_cfg.get("permissions"), dict) and cl_cfg["permissions"].get("defaultMode") == "auto":
            add("FAIL", "claude", "permissions.defaultMode=auto（脱离 ai_remote claude 直接运行时会自动放行命令）", "应用 overlay 改为 acceptEdits（或仅远程使用时注意隔离）")
        if cl_cfg.get("skipDangerousModePermissionPrompt") is True:
            add("WARN", "claude", "skipDangerousModePermissionPrompt=true 跳过了危险模式二次确认", "从 settings.json 移除")

        check_ui_command("claude", "statusLine", cl_cfg.get("statusLine"))

        ms = cl_cfg.get("modelSettings", {})
        if isinstance(ms, dict):
            for mname, mcfg in ms.items():
                if isinstance(mcfg, dict) and mcfg.get("effortLevel") in ("low", "medium"):
                    add("FAIL", "claude", f"modelSettings.{mname}.effortLevel={mcfg['effortLevel']} 人为压低旗舰模型推理深度", "删除该锁定键恢复原生推理（或在确认需求后用 --rules-only 保留）")
                elif isinstance(mcfg, dict) and "effortLevel" in mcfg:
                    add("INFO", "claude", f"模型偏好 {mname} effortLevel={mcfg['effortLevel']}")

        env_cfg = cl_cfg.get("env", {})
        if isinstance(env_cfg, dict):
            disabled_flags = [k for k in ("DISABLE_UPDATES", "ENABLE_CLAUDEAI_MCP_SERVERS", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC") if k in env_cfg]
            if disabled_flags:
                add("WARN", "claude", f"settings.json env 禁用了官方更新/原生能力: {', '.join(disabled_flags)}", "核对来源，无刚需则移除")

    if cl_p["rules_dir"].exists():
        unmanaged = [f.name for f in sorted(cl_p["rules_dir"].glob("*.md")) if not f.is_symlink()]
        if unmanaged:
            add("WARN", "claude", f"~/.claude/rules/ 中有未纳入 Git 软链管理的宝贵规则: {', '.join(unmanaged)}", "用 ai_config apply claude 转为软链防丢失")
        else:
            add("PASS", "claude", "~/.claude/rules/ 已纳入软链管理")

    # 3. Audit Codex CLI live config
    cx_p = paths["codex"]
    cx_cfg = load_toml_safe(cx_p["settings"]) if "codex" not in broken_settings else {}
    check_broken_links("codex", cx_p["skills_dir"])
    cx_text = read_text_safe(cx_p["global_rules"])
    cx_lines, cx_bytes = file_metrics(cx_p["global_rules"])
    cot_hit = False
    for pat, desc in COT_SABOTAGE_PATTERNS:
        if re.search(pat, cx_text, re.I):
            cot_hit = True
            add("FAIL", "codex", f"~/.codex/AGENTS.md 存在 {desc}", "替换为 config_hub L1 规则（仅约束输出语言，不限制思考语言）")
    if not cot_hit and cx_p["global_rules"].exists():
        add("PASS", "codex", f"~/.codex/AGENTS.md 无思考语言限制 ({cx_lines} 行 / {cx_bytes} B)")
    elif not cx_p["global_rules"].exists() and not cx_p["global_rules"].is_symlink():
        add("WARN", "codex", "~/.codex/AGENTS.md 尚未配置", "运行 ./bin/ai_config apply codex --rules-only")

    if "codex" not in broken_settings:
        if cx_cfg.get("model") and cx_cfg.get("model_reasoning_effort") in ("low", "medium"):
            add("FAIL", "codex", f"config.toml 锁定旧模型/中等推理: model={cx_cfg.get('model')}, effort={cx_cfg.get('model_reasoning_effort')}", "解除 model 与 effort 锁定以恢复官方默认/最新模型")

        skills_cfg = cx_cfg.get("skills", {}).get("config", []) if isinstance(cx_cfg.get("skills"), dict) else []
        if isinstance(skills_cfg, list):
            dead_paths = [s.get("path", "") for s in skills_cfg if isinstance(s, dict) and s.get("path") and not _resolve_skill_path(str(s["path"]), home).exists()]
            if dead_paths:
                add("FAIL", "codex", f"config.toml 残留 {len(dead_paths)} 条失效的 [[skills.config]] 死路径（如 {dead_paths[0]}）", "清理死路径（ai_config apply codex 自动清理）")
            else:
                add("PASS", "codex", "config.toml 中无失效 skills 路径")

        plugins_cfg = cx_cfg.get("plugins", {})
        if isinstance(plugins_cfg, dict):
            enabled_plugins = [k for k, v in plugins_cfg.items() if isinstance(v, dict) and v.get("enabled") is True]
            if len(enabled_plugins) > BUDGETS.get("enabled_plugins_warn_count", 5):
                add("WARN", "codex", f"常开 {len(enabled_plugins)} 个插件（阈值 <= {BUDGETS.get('enabled_plugins_warn_count', 5)}），超过本地盘点阈值", "结合实际工具调用与上下文用量判断")
            else:
                add("PASS", "codex", f"常开插件数量健康 ({len(enabled_plugins)} 个)")

        projects_cfg = cx_cfg.get("projects", {})
        if isinstance(projects_cfg, dict):
            dead_proj = [p for p in projects_cfg if not Path(p).exists()]
            if isinstance(projects_cfg.get(str(home)), dict) and projects_cfg[str(home)].get("trust_level") == "trusted":
                add("WARN", "codex", f"[projects] 信任了整个家目录 ({home})", "建议缩小信任范围")
            if dead_proj:
                add("WARN", "codex", f"[projects] 存在 {len(dead_proj)} 个已删除的过期目录信任记录", "按需清理 config.toml")

    return findings


# ----------------------------- Overview & Status Formatting -----------------------------

def build_status_rows(home: Path) -> list[dict[str, str]]:
    paths = target_paths(home)
    findings = run_doctor(home)
    rows: list[dict[str, str]] = []

    def doc_summary(scope: str) -> str:
        fails = sum(1 for f in findings if f["scope"] == scope and f["severity"] == "FAIL")
        warns = sum(1 for f in findings if f["scope"] == scope and f["severity"] == "WARN")
        return f"FAIL:{fails} WARN:{warns}"

    # Antigravity
    ap = paths["antigravity"]
    acfg = load_json_safe(ap["settings"])
    al, ab = file_metrics(ap["global_rules"])
    askills = [s for s in (list_skills_in(ap["skills_dir"]) + list_skills_in(ap["shared_skills_dir"])) if s.get("origin") != "BROKEN_LINK"]
    ahooks = load_json_safe(ap["hooks_file"]) if ap["hooks_file"].exists() else {}
    ext_parts = []
    ext_parts.append("statusLine" if isinstance(acfg.get("statusLine"), dict) else "no-bar")
    if isinstance(acfg.get("title"), dict):
        ext_parts.append("title")
    ext_parts.append(f"{len(ahooks.get('hooks', ahooks)) if isinstance(ahooks, dict) else 0} hooks")
    rows.append({
        "tool": "antigravity",
        "version": get_cli_version("agy"),
        "model": str(acfg.get("model") or "(default)"),
        "mode": str(acfg.get("agentMode") or "(default)"),
        "rules": f"{al}L/{ab}B [{symlink_state(ap['global_rules'], GLOBAL_CORE_SOURCE)}]",
        "skills": str(len({s['name'] for s in askills})),
        "ext": ", ".join(ext_parts),
        "health": doc_summary("antigravity"),
    })

    # Claude
    cp = paths["claude"]
    ccfg = load_json_safe(cp["settings"])
    cl, cb = file_metrics(cp["global_rules"])
    cskills = [s for s in list_skills_in(cp["skills_dir"]) if s.get("origin") != "BROKEN_LINK"]
    crules = len(list(cp["rules_dir"].glob("*.md"))) if cp["rules_dir"].exists() else 0
    effort = ccfg.get("effortLevel") or "default"
    model = ccfg.get("model") or "default"
    overrides = ccfg.get("modelSettings")
    model_disp = f"{model} (effort:{effort})"
    if isinstance(overrides, dict):
        if isinstance(overrides.get(model), dict) and overrides[model].get("effortLevel"):
            model_disp = f"{model} (effort:{overrides[model]['effortLevel']})"
        else:
            ov_effs = [f"{m}:{v['effortLevel']}" for m, v in overrides.items() if isinstance(v, dict) and v.get("effortLevel")]
            if ov_effs:
                model_disp = f"{model} ({', '.join(ov_effs)})"
    chooks = len(ccfg.get("hooks", {})) if isinstance(ccfg.get("hooks"), dict) else 0
    cperms = ccfg.get("permissions") if isinstance(ccfg.get("permissions"), dict) else {}
    rows.append({
        "tool": "claude",
        "version": get_cli_version("claude"),
        "model": model_disp,
        "mode": str(cperms.get("defaultMode") or "(default)"),
        "rules": f"{cl}L/{cb}B + {crules} rules [{symlink_state(cp['global_rules'], GLOBAL_CORE_SOURCE)}]",
        "skills": str(len(cskills)),
        "ext": f"{'statusLine' if isinstance(ccfg.get('statusLine'), dict) else 'no-bar'}, {chooks} hooks",
        "health": doc_summary("claude"),
    })

    # Codex
    xp = paths["codex"]
    xcfg = load_toml_safe(xp["settings"])
    xl, xb = file_metrics(xp["global_rules"])
    xskills = [s for s in list_skills_in(xp["skills_dir"]) if s.get("origin") != "BROKEN_LINK"]
    xplugins = sum(1 for v in xcfg.get("plugins", {}).values() if isinstance(v, dict) and v.get("enabled") is True) if isinstance(xcfg.get("plugins"), dict) else 0
    xmcp = len(xcfg.get("mcp_servers", {})) if isinstance(xcfg.get("mcp_servers"), dict) else 0
    rows.append({
        "tool": "codex",
        "version": get_cli_version("codex"),
        "model": f"{xcfg.get('model', '(default)')} ({xcfg.get('model_reasoning_effort', 'default')})",
        "mode": "sandbox(cli)",
        "rules": f"{xl}L/{xb}B [{symlink_state(xp['global_rules'], GLOBAL_CORE_SOURCE)}]",
        "skills": str(len(xskills)),
        "ext": f"{xplugins} plugins, {xmcp} MCP",
        "health": doc_summary("codex"),
    })

    return rows


def format_status_md(home: Path) -> str:
    rows = build_status_rows(home)
    out = [
        "| Tool | Version | Model / Effort | Mode | Global Rules (L1) | Skills | Extensions | Doctor |",
        "|---|---|---|---|---|---|---|---|",
    ]
    for r in rows:
        out.append(
            f"| `{r['tool']}` | {r['version']} | {r['model']} | {r['mode']} | {r['rules']} | {r['skills']} | {r['ext']} | **{r['health']}** |"
        )
    return "\n".join(out)


def format_overview_md(home: Path, targets: list[str]) -> str:
    """Comprehensive human-friendly inventory answering:
    'What personal settings, rules, skills, hooks, MCPs, and plugins does each AI tool have?'"""
    paths = target_paths(home)
    out: list[str] = [
        "# 个人 AI 工具配置全景总览（Overview）",
        "",
        format_status_md(home),
        "",
    ]

    for t in targets:
        p = paths[t]
        out.append(f"## {t}")
        gl_l, gl_b = file_metrics(p["global_rules"])
        gl_st = symlink_state(p["global_rules"], GLOBAL_CORE_SOURCE)
        out.append(f"- **L1 全局规则**：`{p['global_rules']}` — {gl_l} 行 / {gl_b} B (`{gl_st}`)")

        if t == "antigravity":
            cfg = load_json_safe(p["settings"])
            out.append(f"- **模型与交互模式**：`model={cfg.get('model') or '(default)'}`，`agentMode={cfg.get('agentMode') or '(default)'}`")
            perms = cfg.get("permissions") if isinstance(cfg.get("permissions"), dict) else {}
            allow_l = perms.get("allow") if isinstance(perms.get("allow"), list) else []
            deny_l = perms.get("deny") if isinstance(perms.get("deny"), list) else []
            out.append(f"- **权限规则**：allow={len(allow_l)} 条，deny={len(deny_l)} 条")
            sl_d = cfg.get("statusLine") if isinstance(cfg.get("statusLine"), dict) else {}
            tl_d = cfg.get("title") if isinstance(cfg.get("title"), dict) else {}
            out.append(f"- **状态底栏**：`{mask_text_secrets(str(sl_d.get('command') or '(未配置)'))}`")
            out.append(f"- **窗口标题**：`{mask_text_secrets(str(tl_d.get('command') or '(未配置)'))}`")
            tw = cfg.get("trustedWorkspaces") if isinstance(cfg.get("trustedWorkspaces"), list) else []
            out.append(f"- **信任工作区**：{len(tw)} 个（{', '.join(f'`{x}`' for x in tw) if tw else '无'}）")
            s_own = list_skills_in(p["skills_dir"])
            s_shared = list_skills_in(p["shared_skills_dir"])
            all_s = [f"`{s['name']}`[{s['origin']}]" for s in s_own] + [f"`{s['name']}`[共享:{s['origin']}]" for s in s_shared]
            out.append(f"- **Skills**：{', '.join(all_s) if all_s else '(无)'}")
            hcfg = load_json_safe(p["hooks_file"]) if p["hooks_file"].exists() else {}
            out.append(f"- **Hooks**（`{p['hooks_file']}`）：{', '.join(hcfg.keys()) if hcfg else '(无)'}")
            mcp_keys: list[str] = []
            if isinstance(cfg.get("mcpServers"), dict):
                mcp_keys.extend(cfg["mcpServers"].keys())
            mcp_cfg_file = home / ".gemini" / "config" / "mcp_config.json"
            if mcp_cfg_file.exists():
                mdata = load_json_safe(mcp_cfg_file)
                if isinstance(mdata.get("mcpServers"), dict):
                    for k in mdata["mcpServers"]:
                        if k not in mcp_keys:
                            mcp_keys.append(k)
            out.append(f"- **MCP Servers**：{', '.join(f'`{m}`' for m in mcp_keys) if mcp_keys else '(无)'}")

        elif t == "claude":
            cfg = load_json_safe(p["settings"])
            ms = cfg.get("modelSettings") if isinstance(cfg.get("modelSettings"), dict) else {}
            out.append(f"- **模型与推理覆盖**：`{json.dumps(mask_secrets(ms), ensure_ascii=False) if ms else '(官方默认)'}`")
            perms = cfg.get("permissions") if isinstance(cfg.get("permissions"), dict) else {}
            out.append(f"- **权限模式**：`defaultMode={perms.get('defaultMode') or '(default)'}`，`skipDangerousModePermissionPrompt={cfg.get('skipDangerousModePermissionPrompt', False)}`")
            env_keys = sorted(cfg.get("env", {}).keys()) if isinstance(cfg.get("env"), dict) else []
            out.append(f"- **自定义 Env 开关**：{', '.join(f'`{k}`' for k in env_keys) if env_keys else '(无)'}")
            sl_d = cfg.get("statusLine") if isinstance(cfg.get("statusLine"), dict) else {}
            out.append(f"- **状态底栏**：`{mask_text_secrets(str(sl_d.get('command') or '(未配置)'))}`")
            # L2 conditional rules
            if p["rules_dir"].exists():
                r_items = []
                for rf in sorted(p["rules_dir"].glob("*.md")):
                    tag = "SSOT软链" if rf.is_symlink() else "本机未托管"
                    r_items.append(f"`{rf.name}`[{tag}]")
                out.append(f"- **L2 路径条件规则**（`~/.claude/rules/`）：{', '.join(r_items) if r_items else '(无)'}")
            else:
                out.append("- **L2 路径条件规则**：(无)")
            s_own = list_skills_in(p["skills_dir"])
            s_own_fmt = [f"`{s['name']}`[{s['origin']}]" for s in s_own]
            out.append(f"- **Skills**（`~/.claude/skills/`）：{', '.join(s_own_fmt) if s_own_fmt else '(无)'}")
            hooks = cfg.get("hooks", {})
            out.append(f"- **Hooks**：{', '.join(f'`{k}`' for k in hooks.keys()) if isinstance(hooks, dict) and hooks else '(无)'}")
            cl_state = load_json_safe(p["mcp_state_file"]) if "mcp_state_file" in p else {}
            global_mcps = sorted(cl_state.get("mcpServers", {}).keys()) if isinstance(cl_state.get("mcpServers"), dict) else []
            out.append(f"- **全局 MCP Servers**（`~/.claude.json`）：{', '.join(f'`{m}`' for m in global_mcps) if global_mcps else '(无)'}")

        elif t == "codex":
            cfg = load_toml_safe(p["settings"])
            out.append(f"- **模型与推理**：`model={cfg.get('model', '(官方默认)')}`，`effort={cfg.get('model_reasoning_effort', '(官方默认)')}`")
            ag = cfg.get("agents", {})
            out.append(f"- **子 Agent 与特性**：`multi_agent={cfg.get('features', {}).get('multi_agent', False)}`，`memories={cfg.get('features', {}).get('memories', False)}`，`subagent_model={ag.get('default_subagent_model', '(默认)')}`")
            s_shared = list_skills_in(p["skills_dir"])
            s_shared_fmt = [f"`{s['name']}`[{s['origin']}]" for s in s_shared]
            out.append(f"- **Skills**（`~/.agents/skills/`）：{', '.join(s_shared_fmt) if s_shared_fmt else '(无)'}")
            scfg = cfg.get("skills", {}).get("config", []) if isinstance(cfg.get("skills"), dict) else []
            dead_n = sum(1 for s in scfg if isinstance(s, dict) and s.get("path") and not _resolve_skill_path(str(s["path"]), home).exists())
            out.append(f"- **`[[skills.config]]` 覆盖条目**：共 {len(scfg)} 条（其中 **{dead_n} 条失效死路径**）")
            mcps = sorted(cfg.get("mcp_servers", {}).keys()) if isinstance(cfg.get("mcp_servers"), dict) else []
            out.append(f"- **MCP Servers**：{', '.join(f'`{m}`' for m in mcps) if mcps else '(无)'}")
            plugins = cfg.get("plugins", {})
            en_p = sorted(k for k, v in plugins.items() if isinstance(v, dict) and v.get("enabled") is True) if isinstance(plugins, dict) else []
            dis_p = sorted(k for k, v in plugins.items() if isinstance(v, dict) and v.get("enabled") is False) if isinstance(plugins, dict) else []
            out.append(f"- **启用插件 ({len(en_p)})**：{', '.join(f'`{k}`' for k in en_p) if en_p else '(无)'}")
            if dis_p:
                out.append(f"- **已关闭插件 ({len(dis_p)})**：{', '.join(f'`{k}`' for k in dis_p)}")
            hooks_st = cfg.get("hooks", {}).get("state", {}) if isinstance(cfg.get("hooks"), dict) else {}
            out.append(f"- **已信任项目 Hooks**：{len(hooks_st)} 条")
            projs = cfg.get("projects", {}) if isinstance(cfg.get("projects"), dict) else {}
            out.append(f"- **信任项目目录**：{len(projs)} 个")

        # Latest rollback snapshot for this tool
        bks = list_backups(home, target_filter=t)
        if bks:
            latest = bks[0]
            out.append(f"- **可一键还原备份**：共 {len(bks)} 份，最新 `{latest['backup_id']}`（{latest['created_at']}，还原命令：`./bin/ai_config rollback {t}`）")
        else:
            out.append("- **可一键还原备份**：尚无（首次 `apply` 时自动生成）")
        out.append("")

    return "\n".join(out).rstrip()


def format_doctor_md(home: Path) -> tuple[str, int]:
    findings = run_doctor(home)
    fails = sum(1 for f in findings if f["severity"] == "FAIL")
    warns = sum(1 for f in findings if f["severity"] == "WARN")
    passes = sum(1 for f in findings if f["severity"] == "PASS")
    lines = [f"Summary: **FAIL={fails}**, **WARN={warns}**, **PASS={passes}**\n"]
    for sev in ("FAIL", "WARN", "INFO", "PASS"):
        group = [f for f in findings if f["severity"] == sev]
        if not group:
            continue
        lines.append(f"### {sev} ({len(group)})")
        for f in group:
            fix = f" -> 建议: {f['fix']}" if f["fix"] else ""
            lines.append(f"- `[{f['scope']}]` {f['message']}{fix}")
        lines.append("")
    return ("\n".join(lines).rstrip(), fails)


def format_inspect_md(home: Path, targets: list[str]) -> str:
    paths = target_paths(home)
    sections: list[str] = []

    for t in targets:
        p = paths[t]
        sections.append(f"## {t}")
        gl_lines, gl_bytes = file_metrics(p["global_rules"])
        sections.append(f"- **Global Rules**: `{p['global_rules']}` ({gl_lines} lines / {gl_bytes} B, `{symlink_state(p['global_rules'], GLOBAL_CORE_SOURCE)}`)")

        if t == "claude" and p["rules_dir"].exists():
            rfiles = sorted(p["rules_dir"].glob("*.md"))
            rlist = ", ".join(f"`{f.name}`({'link' if f.is_symlink() else 'local'})" for f in rfiles) or "(none)"
            sections.append(f"- **Conditional Rules (`paths:`)**: {rlist}")

        skills = list_skills_in(p["skills_dir"])
        if t == "antigravity":
            skills = skills + list_skills_in(p["shared_skills_dir"])
        slist = ", ".join(f"`{s['name']}`[{s['origin']}]" for s in skills) or "(none)"
        sections.append(f"- **Skills**: {slist}")

        if p["settings"].exists():
            sections.append(f"- **Settings File**: `{p['settings']}`")
            if p["settings"].suffix == ".json":
                cfg = mask_secrets(load_json_safe(p["settings"]))
                sections.append("```json\n" + json.dumps(cfg, indent=2, ensure_ascii=False) + "\n```")
            else:
                cfg = load_toml_safe(p["settings"])
                summary = {
                    "model": cfg.get("model"),
                    "model_reasoning_effort": cfg.get("model_reasoning_effort"),
                    "features": cfg.get("features"),
                    "agents": cfg.get("agents"),
                    "mcp_servers": sorted(cfg.get("mcp_servers", {}).keys()) if isinstance(cfg.get("mcp_servers"), dict) else [],
                    "enabled_plugins": sorted(k for k, v in cfg.get("plugins", {}).items() if isinstance(v, dict) and v.get("enabled") is True) if isinstance(cfg.get("plugins"), dict) else [],
                    "skills_config_count": len(cfg.get("skills", {}).get("config", [])) if isinstance(cfg.get("skills"), dict) else 0,
                    "projects_count": len(cfg.get("projects", {})) if isinstance(cfg.get("projects"), dict) else 0,
                }
                sections.append("```json\n" + json.dumps(mask_secrets(summary), indent=2, ensure_ascii=False) + "\n```")
        else:
            sections.append(f"- **Settings File**: `{p['settings']}` (missing)")
        sections.append("")

    return "\n".join(sections).rstrip()


def format_diff_md(home: Path, targets: list[str], errors: list[str] | None = None, *, rules_only: bool = False) -> str:
    """Read-only preview of exactly what `apply` would do (same ApplyPlan code path). Problems that would make
    apply refuse are rendered as ERROR lines and appended to `errors`."""
    out: list[str] = []
    for t in targets:
        out.append(f"## Diff: {t}")
        try:
            plan = ApplyPlan(home, t, rules_only=rules_only)
        except ConfigError as exc:
            out.append(f"**ERROR**: {exc}")
            out.append("")
            if errors is not None:
                errors.append(f"{t}: {exc}")
            continue
        out.append("### File Symlinks")
        for dst, src, st in plan.links:
            out.append(f"- `{st}`: `{dst}` -> `{src}`")
        for lp in plan.legacy:
            out.append(f"- `RETIRE_LEGACY`: `{lp}` (先备份后移除，避免与下划线真源重复加载)")
        for note in plan.notes:
            out.append(f"- `{note}`")
        out.append("### Settings Overlay Diff")
        diff_lines = list(difflib.unified_diff(
            plan.before_view.splitlines(), plan.after_view.splitlines(),
            fromfile=f"live:{plan.settings.name}", tofile="after:overlay", lineterm="",
        ))
        out.append("```diff\n" + "\n".join(diff_lines) + "\n```" if diff_lines else "(no settings diff)")
        out.append("")
    return "\n".join(out).rstrip()


# ----------------------------- Subcommand Handlers -----------------------------

def cmd_overview(args: argparse.Namespace) -> int:
    home = get_home(args.home)
    print(format_overview_md(home, resolve_targets(args.target)))
    return 0


def cmd_status(args: argparse.Namespace) -> int:
    home = get_home(args.home)
    print(format_status_md(home))
    return 0


def cmd_doctor(args: argparse.Namespace) -> int:
    home = get_home(args.home)
    text, fails = format_doctor_md(home)
    print(text)
    return 1 if (args.strict and fails > 0) else 0


def cmd_inspect(args: argparse.Namespace) -> int:
    home = get_home(args.home)
    print(format_inspect_md(home, resolve_targets(args.target)))
    return 0


def cmd_diff(args: argparse.Namespace) -> int:
    home = get_home(args.home)
    errors: list[str] = []
    print(format_diff_md(home, resolve_targets(args.target), errors, rules_only=args.rules_only))
    return 1 if errors else 0


def ensure_symlink_desc(dst: Path, src: Path, state: str, dry_run: bool) -> str:
    if state == "SYNCED":
        return f"UNCHANGED {dst}"
    return f"{'WOULD_LINK' if dry_run else 'LINKED'} {dst} -> {src} (was {state})"


class ApplyPlan:
    """Everything `apply` will do for one target, computed up front with zero writes.
    Any parse / validation problem surfaces here (ConfigError) before a single file is touched."""

    def __init__(self, home: Path, target: str, *, rules_only: bool = False) -> None:
        p = target_paths(home)[target]
        self.target = target
        self.links = [(dst, src, symlink_state(dst, src)) for dst, src in target_link_ops(target, p)]
        self.legacy: list[Path] = []
        if target == "claude":
            for name in LEGACY_CLAUDE_RULES:
                lp = p["rules_dir"] / name
                if _lexists(lp):
                    self.legacy.append(lp)
        self.settings: Path = p["settings"]
        self.overlay: Path = p["overlay"]
        self.notes: list[str] = []
        if rules_only:
            skip_ui = {p.get("statusline"), p.get("title")}
            self.links = [op for op in self.links if op[0] not in skip_ui]
        for dst, src, _ in self.links:
            source = src / "SKILL.md" if dst.parent == p["skills_dir"] else src
            if not source.is_file() or not source.stat().st_size:
                raise ConfigError(f"源文件缺失或为空 {source}")
        if rules_only:
            self.new_text = None
            self.before_view = self.after_view = ""
            return
        if not self.overlay.is_file():
            raise ConfigError(f"补丁不存在 {self.overlay}")
        sfile = self.settings
        if sfile.is_symlink():
            raise ConfigError(
                f"{sfile} is a symlink (-> {os.readlink(sfile)}); apply refuses to replace it with a regular file. "
                "Apply the overlay to the link target manually, or replace the symlink with a regular file first."
            )
        if sfile.suffix == ".json":
            before_obj = load_json_strict(sfile)
            after_obj = compute_json_overlay_result(before_obj, self.overlay, home)
            changed = before_obj != after_obj or not sfile.exists()
            self.new_text = json.dumps(after_obj, indent=2, ensure_ascii=False) + "\n" if changed else None
            self.before_view = json.dumps(mask_secrets(before_obj), indent=2, ensure_ascii=False)
            self.after_view = json.dumps(mask_secrets(after_obj), indent=2, ensure_ascii=False)
        else:
            raw = read_toml_text_strict(sfile)
            after_raw = apply_codex_toml_overlay_text(raw, self.overlay, home, self.notes)
            self.new_text = after_raw if raw != after_raw else None
            self.before_view = mask_text_secrets(raw)
            self.after_view = mask_text_secrets(after_raw)

    def touched(self) -> list[Path]:
        out = [dst for dst, _src, st in self.links if st != "SYNCED"] + list(self.legacy)
        if self.new_text is not None:
            out.append(self.settings)
        return out

    def describe(self, dry_run: bool) -> list[str]:
        lines = [ensure_symlink_desc(dst, src, st, dry_run) for dst, src, st in self.links]
        lines += [f"{'WOULD_RETIRE_LEGACY' if dry_run else 'RETIRED_LEGACY'} {lp}" for lp in self.legacy]
        lines += list(self.notes)
        if self.new_text is None:
            lines.append(f"UNCHANGED {self.settings}")
        else:
            lines.append(f"{'WOULD_MERGE' if dry_run else 'MERGED'} {self.settings} via {self.overlay.name}")
        return lines

    def execute(self) -> None:
        for dst, src, st in self.links:
            if st != "SYNCED":
                replace_with_symlink(dst, src)
        for lp in self.legacy:
            remove_path(lp)
        if self.new_text is not None:
            atomic_write_text(self.settings, self.new_text)


def target_link_ops(t: str, p: dict[str, Path]) -> list[tuple[Path, Path]]:
    link_ops: list[tuple[Path, Path]] = [(p["global_rules"], GLOBAL_CORE_SOURCE)]
    if t == "claude":
        for rf in DOMAIN_RULE_SOURCES:
            link_ops.append((p["rules_dir"] / rf.name, rf))
    for sf in SKILL_SOURCES:
        link_ops.append((p["skills_dir"] / sf.name, sf))
    if "statusline" in p:
        link_ops.append((p["statusline"], STATUSLINE_SOURCE))
    if "title" in p:
        if TITLE_SOURCE is None:
            raise ConfigError(f"target '{t}' 声明了 title，但 manifest.toml 缺少 [global].title_source")
        link_ops.append((p["title"], TITLE_SOURCE))
    return link_ops


def cmd_apply(args: argparse.Namespace) -> int:
    home = get_home(args.home)
    if args.target == "all" and not args.yes_all:
        raise SystemExit("Refusing 'apply all' without --yes-all. Specify a single target: antigravity, claude, or codex.")

    # 1) Plan every target first (pure computation, zero writes): any problem aborts before touching anything
    plans: list[ApplyPlan] = []
    for t in resolve_targets(args.target):
        try:
            plans.append(ApplyPlan(home, t, rules_only=args.rules_only))
        except ConfigError as exc:
            raise SystemExit(f"ERROR [{t}]: {exc}") from None

    for plan in plans:
        t = plan.target
        print(f"=== Apply: {t} ({'DRY-RUN' if args.dry_run else 'LIVE'}) ===")
        if args.dry_run:
            for line in plan.describe(dry_run=True):
                print(" ", line)
            continue
        touched = plan.touched()
        if not touched:
            for line in plan.describe(dry_run=False):
                print(" ", line)
            print("  NO_CHANGES: nothing modified, no backup needed.")
            continue
        # 2) Write-ahead snapshot: record every path that will change and persist snapshot.json first
        tx = BackupTransaction(home, t, kind="apply")
        try:
            for pth in touched:
                tx.record_before_touch(pth)
            tx.commit_manifest()
        except BaseException:
            tx.discard()
            raise
        # 3) Execute; on any failure restore every touched path from the snapshot
        try:
            plan.execute()
        except Exception as exc:
            print(f"  APPLY_FAILED: {type(exc).__name__}: {exc}", file=sys.stderr)
            try:
                restore_entries(tx.entries, tx.dir)
            except Exception as exc2:
                print(f"  AUTO_RESTORE_FAILED: {exc2}. Run: ./bin/ai_config rollback {t} {tx.backup_id}", file=sys.stderr)
                return 1
            print(f"  AUTO_RESTORED: all {len(tx.entries)} touched paths restored from {tx.backup_id}", file=sys.stderr)
            return 1
        for line in plan.describe(dry_run=False):
            print(" ", line)
        print(f"  BACKUP_SNAPSHOT: {tx.backup_id} ({len(tx.entries)} paths recorded)")
        print(f"  一键还原命令: ./bin/ai_config rollback {t} {tx.backup_id}")

    return 0


def cmd_backups(args: argparse.Namespace) -> int:
    home = get_home(args.home)
    target_filter = None if args.target == "all" else resolve_targets(args.target)[0]
    bks = list_backups(home, target_filter=target_filter)
    if not bks:
        print("No rollback backups found yet (a transactional snapshot is created automatically on every `apply`).")
        return 0
    print("| Backup ID | Target | Kind | Created At | Recorded Paths | Restore Command |")
    print("|---|---|---|---|---|---|")
    for b in bks:
        bid = b["backup_id"]
        t = b["target"]
        k = b.get("kind", "apply")
        ts = b.get("created_at", "")
        cnt = len(b.get("entries", []))
        print(f"| `{bid}` | `{t}` | `{k}` | {ts} | {cnt} | `./bin/ai_config rollback {t} {bid}` |")
    return 0


def cmd_rollback(args: argparse.Namespace) -> int:
    home = get_home(args.home)
    if args.target == "all":
        raise SystemExit("rollback requires a single target (antigravity | claude | codex); 'all' is not supported.")
    target = resolve_targets(args.target)[0]
    bks = list_backups(home, target_filter=target)
    if not bks:
        raise SystemExit(f"No backups found for '{target}'. Run `./bin/ai_config backups` to check.")

    chosen = None
    if args.backup_id:
        for b in bks:
            if b["backup_id"] == args.backup_id:
                chosen = b
                break
        if chosen is None:
            raise SystemExit(f"Backup ID '{args.backup_id}' not found for '{target}'.")
    else:
        # Default: latest `apply` snapshot, else latest overall; future-dated (clock skew / forged) never auto-selected
        candidates = [b for b in bks if not b.get("_future")]
        if not candidates:
            raise SystemExit(f"No usable backups for '{target}' (all are future-dated). Pass an explicit backup ID.")
        chosen = next((b for b in candidates if b.get("kind", "apply") == "apply"), candidates[0])

    print(f"=== Rollback: {target} <- {chosen['backup_id']} ({'DRY-RUN' if args.dry_run else 'LIVE'}) ===")
    try:
        logs = restore_from_snapshot(home, chosen, dry_run=args.dry_run)
    except ConfigError as exc:
        raise SystemExit(f"ERROR: refusing rollback from {chosen['backup_id']}: {exc}") from None
    for line in logs:
        print(" ", line)
    return 0


def cmd_export(args: argparse.Namespace) -> int:
    home = get_home(args.home)
    out_path = Path(args.out).expanduser() if args.out else (export_dir(home) / "audit_snapshot_latest.md")
    now = dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S")

    git_rev = "unknown"
    try:
        git_rev = subprocess.check_output(["git", "-C", str(REPO_ROOT), "rev-parse", "--short", "HEAD"], text=True, timeout=3).strip()
    except Exception:
        pass

    doctor_md, _ = format_doctor_md(home)
    report = "\n".join([
        "# 多 AI 工程配置全景体检与审计快照（Secret-Masked）",
        "",
        f"- **生成时间**：{now}",
        f"- **AI_Code Git 基线**：`{git_rev}`",
        "- **用途**：① 本人全景排查各 AI 个人配置与查缺补漏；② 搭配 `config_hub/prompts/cross_ai_audit_prompt.md` 贴给另一家 AI 做盲审。",
        "- **脱敏说明**：所有疑似密钥/令牌字段均已自动替换为 `***MASKED***`。",
        "",
        "---",
        "",
        format_overview_md(home, ["antigravity", "claude", "codex"]),
        "",
        "---",
        "",
        "## 防削弱与漂移体检报告（`ai_config doctor`）",
        "",
        doctor_md,
        "",
        "---",
        "",
        "## 与 `config_hub/` 真源差异预览（`ai_config diff all`）",
        "",
        format_diff_md(home, ["antigravity", "claude", "codex"], []),
        "",
        "---",
        "",
        "## L1 通用个人基线真源全文（`config_hub/global/core_principles.md`）",
        "",
        "```markdown",
        read_text_safe(GLOBAL_CORE_SOURCE).rstrip(),
        "```",
        "",
    ])

    # 不在导出物里暴露本机用户名/家目录
    report = report.replace(str(home), "~")
    if args.stdout:
        print(report)
        return 0

    if not args.out:
        out_path.parent.mkdir(parents=True, exist_ok=True)
        os.chmod(out_path.parent, 0o700)
    atomic_write_text(out_path, report, mode=0o600)
    print(f"Exported audit snapshot to: {out_path}")
    return 0


# ----------------------------- CLI Entrypoint -----------------------------

def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="ai_config",
        description="Unified multi-AI configuration overview, auditor, differ, applier & 1-click rollback.",
    )
    p.add_argument("--home", help="Override user HOME directory (useful for isolated tests).")
    sub = p.add_subparsers(dest="command", required=True)

    p_ov = sub.add_parser("overview", aliases=["inventory"], help="Full personal config inventory across all AI tools.")
    p_ov.add_argument("target", nargs="?", default="all", help="antigravity (agy) | claude | codex | all")

    sub.add_parser("status", help="Show 1-screen status dashboard across Antigravity, Claude, Codex.")

    p_doc = sub.add_parser("doctor", help="Run anti-sabotage, leakage, and drift health checks.")
    p_doc.add_argument("--strict", action="store_true", help="Exit non-zero if any FAIL is reported.")

    p_ins = sub.add_parser("inspect", help="Show readable, secret-masked active config for target(s).")
    p_ins.add_argument("target", nargs="?", default="all", help="antigravity (agy) | claude | codex | all")

    p_dif = sub.add_parser("diff", help="Preview symlink and declarative overlay diffs without mutating anything.")
    p_dif.add_argument("target", nargs="?", default="all", help="antigravity (agy) | claude | codex | all")

    p_app = sub.add_parser("apply", help="Transactionally apply config_hub to ONE explicit AI tool (with rollback snapshot).")
    p_app.add_argument("target", help="antigravity (agy) | claude | codex (or 'all' with --yes-all)")
    p_app.add_argument("--dry-run", action="store_true", help="Preview operations without writing any files.")
    p_app.add_argument("--yes-all", action="store_true", help="Required confirmation when target is 'all'.")

    for command in (p_dif, p_app):
        command.add_argument("--rules-only", action="store_true", help="仅同步全局说明、领域规则及技能，保留设置与状态栏。")

    p_bk = sub.add_parser("backups", help="List available transactional rollback backups.")
    p_bk.add_argument("target", nargs="?", default="all", help="antigravity (agy) | claude | codex | all")

    p_rb = sub.add_parser("rollback", aliases=["restore"], help="1-click restore target AI config from a previous backup snapshot.")
    p_rb.add_argument("target", help="antigravity (agy) | claude | codex")
    p_rb.add_argument("backup_id", nargs="?", help="Optional specific backup ID (defaults to latest apply snapshot).")
    p_rb.add_argument("--dry-run", action="store_true", help="Preview restore steps without modifying files.")

    p_exp = sub.add_parser("export", help="Export secret-masked Markdown audit snapshot for self/cross-AI review.")
    p_exp.add_argument("--out", help="Output Markdown path (default: ~/.local/state/ai_config/exports/audit_snapshot_latest.md, mode 0600).")
    p_exp.add_argument("--stdout", action="store_true", help="Print Markdown snapshot to stdout instead of writing file.")

    return p


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    dispatch = {
        "overview": cmd_overview,
        "inventory": cmd_overview,
        "status": cmd_status,
        "doctor": cmd_doctor,
        "inspect": cmd_inspect,
        "diff": cmd_diff,
        "apply": cmd_apply,
        "backups": cmd_backups,
        "rollback": cmd_rollback,
        "restore": cmd_rollback,
        "export": cmd_export,
    }
    return dispatch[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
