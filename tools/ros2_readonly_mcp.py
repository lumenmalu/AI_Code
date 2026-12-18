#!/usr/bin/env python3
"""严格只读白名单的 ROS 2 感知诊断 MCP Server（零外部依赖，仅用 Python 标准库 + 本机 rclpy/cv2）。

安全设计（fail closed by construction）：
- 全文件物理上不包含任何 publisher / service client / action client / param set 调用；
- 只允许本地开发机侧只读发现、测频、单帧采样与抓取相机图像 JPEG 供视觉诊断；
- 绝不在远程机器人宿主机安装任何依赖或修改机器人状态。

支持 5 个只读 MCP 工具：
  1. ros2_list_nodes()
  2. ros2_list_topics()
  3. ros2_topic_hz(topic, window_s=2.0)
  4. ros2_topic_echo_once(topic, timeout_s=3.0)
  5. ros2_capture_image(topic, out_path="/tmp/ros2_readonly_snap.jpg", timeout_s=4.0)
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path

SERVER_INFO = {"name": "kitt-ros2-readonly", "version": "1.2.0"}
PROTOCOL_VERSION = "2024-11-05"

TOOLS = [
    {
        "name": "ros2_list_nodes",
        "description": "只读列出当前 ROS 2 网络中的活跃节点（不发任何控制或修改指令）。",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "ros2_list_topics",
        "description": "只读列出当前 ROS 2 话题及消息类型（ros2 topic list -t）。",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "ros2_topic_hz",
        "description": "只读测量指定 ROS 2 话题的实时发布频率（默认采样 2 秒）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "topic": {"type": "string", "description": "话题全名，如 /joint_states 或 /camera/color/image_raw"},
                "window_s": {"type": "number", "default": 2.0, "minimum": 0.5, "maximum": 10.0},
            },
            "required": ["topic"],
            "additionalProperties": False,
        },
    },
    {
        "name": "ros2_topic_echo_once",
        "description": "只读抓取指定 ROS 2 话题的最新 1 帧文本内容（截断到 4000 字符防刷屏）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "topic": {"type": "string", "description": "话题全名"},
                "timeout_s": {"type": "number", "default": 3.0, "minimum": 0.5, "maximum": 10.0},
            },
            "required": ["topic"],
            "additionalProperties": False,
        },
    },
    {
        "name": "ros2_capture_image",
        "description": "只读订阅 1 帧 ROS 2 相机图像（sensor_msgs/Image 或 CompressedImage）并保存为本地 JPEG，供视觉模型直接查看。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "topic": {"type": "string", "description": "图像话题名"},
                "out_path": {"type": "string", "default": "/tmp/ros2_readonly_snap.jpg"},
                "timeout_s": {"type": "number", "default": 4.0, "minimum": 0.5, "maximum": 10.0},
            },
            "required": ["topic"],
            "additionalProperties": False,
        },
    },
]


def _valid_topic(topic: str) -> str:
    if not isinstance(topic, str) or not topic.startswith("/") or len(topic) < 2 or any(c.isspace() or c in ";|&`$()'\"" for c in topic):
        raise ValueError(f"非法话题名: {topic!r}")
    return topic


def _is_compressed_topic(topic: str) -> bool:
    low = topic.lower()
    return low.endswith("/compressed") or "/compressed/" in low


def _validate_out_path(out_path: str) -> Path:
    if not isinstance(out_path, str) or not out_path.strip():
        raise ValueError("输出路径不能为空")
    if out_path.endswith("/"):
        raise ValueError(f"输出路径不能是目录: {out_path!r}")
    raw = Path(out_path)
    if ".." in raw.parts:
        raise ValueError("输出路径不允许包含 ..")
    if raw.is_symlink():
        raise ValueError(f"安全拒绝：输出路径是符号链接: {raw}")
    tmp_root = Path("/tmp").resolve()
    parent_resolved = raw.parent.resolve()
    if not parent_resolved.is_relative_to(tmp_root):
        raise ValueError("为安全起见，快照输出路径只允许写在 /tmp/ 下")
    resolved = parent_resolved / raw.name
    if resolved == tmp_root or resolved.is_dir():
        raise ValueError(f"输出路径不能指向目录: {resolved}")
    if resolved.is_symlink():
        raise ValueError(f"安全拒绝：目标路径是符号链接: {resolved}")
    return resolved


def decode_raw_image_buffer(data: bytes | bytearray, height: int, width: int, step: int, encoding: str):
    """Decode sensor_msgs/Image buffer safely, handling row-stride padding (`step >= width * channels`)."""
    import numpy as np

    enc = encoding.lower()
    if enc in ("bgr8", "rgb8"):
        channels = 3
    elif enc in ("bgra8", "rgba8"):
        channels = 4
    elif enc == "mono8":
        channels = 1
    else:
        raise ValueError(f"暂不支持图像编码: {encoding}")

    if step < 0:
        raise ValueError(f"非法图像行步长 step={step}")
    min_row = width * channels
    row_bytes = step if step > 0 else min_row
    if height <= 0 or width <= 0 or row_bytes < min_row:
        raise ValueError(f"非法图像尺寸或步长: {width}x{height} step={step}")
    needed = height * row_bytes
    if len(data) < needed:
        raise ValueError(f"图像缓冲长度不足: {len(data)} < {needed}")

    rows = np.frombuffer(data, dtype=np.uint8, count=needed).reshape((height, row_bytes))
    trimmed = rows[:, :min_row]
    if channels == 1:
        return trimmed.reshape((height, width))
    mat = trimmed.reshape((height, width, channels))
    if enc == "rgb8":
        return mat[:, :, ::-1].copy()
    if enc == "rgba8":
        return mat[:, :, [2, 1, 0]].copy()
    if enc == "bgra8":
        return mat[:, :, :3].copy()
    return mat.copy()


def _decode_stream(val: str | bytes | None) -> str:
    if not val:
        return ""
    return val if isinstance(val, str) else val.decode("utf-8", "replace")


def _run_ros2_readonly(args: list[str], timeout_s: float) -> str:
    # 白名单硬门禁：只允许只读子命令
    allowed_prefixes = (
        ("node", "list"),
        ("topic", "list"),
        ("topic", "hz"),
        ("topic", "echo"),
        ("topic", "info"),
    )
    if len(args) < 2 or tuple(args[:2]) not in allowed_prefixes:
        raise ValueError(f"安全门禁拒绝非只读 ROS 2 命令: {args}")
    # 必须置 PYTHONUNBUFFERED=1：ros2 topic hz 在非 TTY 管道下默认 8KB 块缓冲，超时 SIGKILL 会丢失全部输出
    env = {**os.environ, "PYTHONUNBUFFERED": "1"}
    try:
        proc = subprocess.run(
            ["ros2", *args],
            capture_output=True,
            text=True,
            timeout=timeout_s,
            check=False,
            env=env,
        )
        out = (proc.stdout or "") + (("\n[stderr]\n" + proc.stderr) if proc.stderr else "")
        return out.strip()[:4000] or "(empty output)"
    except subprocess.TimeoutExpired as exc:
        stdout_s = _decode_stream(exc.stdout)
        stderr_s = _decode_stream(exc.stderr)
        combined = stdout_s + (("\n[stderr]\n" + stderr_s) if stderr_s else "")
        return combined.strip()[:4000] or f"(timeout after {timeout_s:.1f}s)"


def _capture_image(topic: str, out_path: str, timeout_s: float) -> str:
    topic = _valid_topic(topic)
    out = _validate_out_path(out_path)
    import cv2
    import numpy as np
    import rclpy
    from rclpy.context import Context
    from rclpy.executors import SingleThreadedExecutor
    from rclpy.node import Node
    from rclpy.qos import HistoryPolicy, QoSProfile, ReliabilityPolicy
    from sensor_msgs.msg import CompressedImage, Image

    is_compressed = _is_compressed_topic(topic)
    ctx = Context()
    inited = False
    node = None
    executor = None
    got: dict[str, object] = {"img": None, "encoding": "", "stamp": "", "err": ""}
    qos = QoSProfile(
        reliability=ReliabilityPolicy.BEST_EFFORT,
        history=HistoryPolicy.KEEP_LAST,
        depth=1,
    )

    def on_raw(msg) -> None:
        if got["img"] is not None or got["err"]:
            return
        try:
            mat = decode_raw_image_buffer(msg.data, msg.height, msg.width, msg.step, msg.encoding)
            got["img"] = mat
            got["encoding"] = msg.encoding
            got["stamp"] = f"{msg.header.stamp.sec}.{msg.header.stamp.nanosec:09d}"
        except Exception as exc:
            got["err"] = str(exc)

    def on_comp(msg) -> None:
        if got["img"] is not None or got["err"]:
            return
        if not msg.data:
            got["err"] = "压缩图像数据为空"
            return
        try:
            arr = np.frombuffer(msg.data, dtype=np.uint8)
            mat = cv2.imdecode(arr, cv2.IMREAD_COLOR)
            if mat is None:
                got["err"] = f"无法解码压缩图像: {msg.format}"
                return
            got["img"] = mat
            got["encoding"] = f"compressed:{msg.format}"
            got["stamp"] = f"{msg.header.stamp.sec}.{msg.header.stamp.nanosec:09d}"
        except Exception as exc:
            got["err"] = str(exc)

    try:
        rclpy.init(args=None, context=ctx)
        inited = True
        node = Node("ros2_readonly_image_snap", context=ctx)
        executor = SingleThreadedExecutor(context=ctx)
        executor.add_node(node)
        if is_compressed:
            node.create_subscription(CompressedImage, topic, on_comp, qos)
        else:
            node.create_subscription(Image, topic, on_raw, qos)
        deadline = time.monotonic() + timeout_s
        while got["img"] is None and not got["err"] and time.monotonic() < deadline:
            executor.spin_once(timeout_sec=0.1)
    finally:
        if executor is not None:
            if node is not None:
                try:
                    executor.remove_node(node)
                except Exception:
                    pass
            try:
                executor.shutdown()
            except Exception:
                pass
        if node is not None:
            try:
                node.destroy_node()
            except Exception:
                pass
        if inited:
            try:
                rclpy.shutdown(context=ctx)
            except Exception:
                pass

    if got["err"]:
        raise ValueError(str(got["err"]))
    if got["img"] is None:
        return f"超时 {timeout_s:.1f}s 未收到图像帧: {topic}"
    out.parent.mkdir(parents=True, exist_ok=True)
    if out.is_symlink() or out.is_dir():
        raise ValueError(f"安全拒绝：目标路径是符号链接或目录: {out}")
    tmp_out = out.with_name(f".{out.name}.tmp.{os.getpid()}.jpg")
    try:
        ok = cv2.imwrite(str(tmp_out), got["img"], [int(cv2.IMWRITE_JPEG_QUALITY), 88])
        if not ok:
            raise RuntimeError(f"写入 JPEG 失败: {out}")
        os.replace(tmp_out, out)
    finally:
        if tmp_out.exists():
            tmp_out.unlink(missing_ok=True)
    h, w = got["img"].shape[:2]
    return f"OK: 已保存快照 {out} ({w}x{h}, encoding={got['encoding']}, stamp={got['stamp']})"


def handle_tool_call(name: str, args: dict) -> str:
    if not isinstance(args, dict):
        raise ValueError("arguments 必须为 JSON 对象")
    if name == "ros2_list_nodes":
        return _run_ros2_readonly(["node", "list"], 4.0)
    if name == "ros2_list_topics":
        return _run_ros2_readonly(["topic", "list", "-t"], 4.0)
    if name == "ros2_topic_hz":
        topic = _valid_topic(args.get("topic", ""))
        win = max(0.5, min(10.0, float(args.get("window_s", 2.0))))
        return _run_ros2_readonly(["topic", "hz", topic], win + 0.5)
    if name == "ros2_topic_echo_once":
        topic = _valid_topic(args.get("topic", ""))
        to = max(0.5, min(10.0, float(args.get("timeout_s", 3.0))))
        return _run_ros2_readonly(["topic", "echo", "--once", topic], to)
    if name == "ros2_capture_image":
        topic = _valid_topic(args.get("topic", ""))
        out_path = str(args.get("out_path", "/tmp/ros2_readonly_snap.jpg"))
        to = max(0.5, min(10.0, float(args.get("timeout_s", 4.0))))
        return _capture_image(topic, out_path, to)
    raise ValueError(f"未知工具: {name}")


def _send(obj: dict) -> None:
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def main() -> int:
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
            _send({
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": f"Method not found: {method}"},
            })
    return 0


if __name__ == "__main__":
    sys.exit(main())
