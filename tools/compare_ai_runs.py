"""离线配对比较任务验收与用量。输入只含计数，不读取客户端历史。"""
import argparse
import json
import math
from pathlib import Path
from statistics import median

METRICS = ("input", "output", "cache_read", "cache_write", "seconds", "retries")


def read_runs(path):
    rows = {}
    with path.open(encoding="utf-8") as stream:
        for number, line in enumerate(stream, 1):
            if not line.strip():
                continue
            try:
                row = json.loads(line)
            except json.JSONDecodeError as exc:
                raise ValueError(f"第 {number} 行 JSON 无效: {exc.msg}") from exc
            if not isinstance(row, dict):
                raise ValueError(f"第 {number} 行需要对象")
            key = row.get("case"), row.get("trial")
            if not isinstance(key[0], str) or not key[0].strip() or type(key[1]) is not int or key[1] < 1:
                raise ValueError(f"第 {number} 行任务名或轮次无效")
            if key in rows or type(row.get("passed")) is not bool:
                raise ValueError(f"第 {number} 行重复或缺少布尔验收结果")
            for name in METRICS:
                value = row.get(name)
                if value is None:
                    continue
                types = (int, float) if name == "seconds" else (int,)
                if type(value) not in types or not math.isfinite(value) or value < 0:
                    raise ValueError(f"第 {number} 行 {name} 无效")
            rows[key] = row
    if not rows:
        raise ValueError("输入为空")
    return rows


def compare(base, candidate):
    if base.keys() != candidate.keys():
        raise ValueError("两组任务和轮次必须完全配对")
    result = {"配对数": len(base)}
    for label, rows in (("基线", base), ("候选", candidate)):
        passed = sum(r["passed"] for r in rows.values())
        summary = {"通过数": passed}
        for name in METRICS:
            values = [r.get(name) for r in rows.values()]
            total = None if None in values else sum(values)
            summary[name] = {"合计": total, "每通过一项": total / passed if passed and total is not None else None}
        result[label] = summary
    result["退化"] = sorted(k for k in base if base[k]["passed"] and not candidate[k]["passed"])
    result["改善"] = sorted(k for k in base if not base[k]["passed"] and candidate[k]["passed"])
    both = [k for k in base if base[k]["passed"] and candidate[k]["passed"]]
    result["共同通过数"] = len(both)
    delta = {}
    for name in METRICS:
        if both and all(rows[k].get(name) is not None for k in both for rows in (base, candidate)):
            delta[name] = median(candidate[k][name] - base[k][name] for k in both)
        else:
            delta[name] = None
    result["共同通过项差值中位数_候选减基线"] = delta
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    try:
        report = compare(read_runs(args.baseline), read_runs(args.candidate))
        out = json.dumps(report, ensure_ascii=False, indent=2, allow_nan=False)
    except (OSError, ValueError, OverflowError) as exc:
        parser.error(str(exc))
    print(out)
