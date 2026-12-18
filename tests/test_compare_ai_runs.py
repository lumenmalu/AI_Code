import json
import runpy
import tempfile
import unittest
from pathlib import Path

MODULE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "tools/compare_ai_runs.py"))
compare = MODULE["compare"]
read_runs = MODULE["read_runs"]


class TestComparison(unittest.TestCase):
    def test_failures_count_toward_cost(self):
        a = {("a", 1): {"passed": True, "input": 100}, ("b", 1): {"passed": True, "input": 80}}
        b = {("b", 1): {"passed": False, "input": 10}, ("a", 1): {"passed": True, "input": 90}}
        report = compare(a, b)
        self.assertEqual(report["退化"], [("b", 1)])
        self.assertEqual(report["候选"]["input"]["每通过一项"], 100)
        self.assertIsNone(report["候选"]["output"]["合计"])
        self.assertEqual(report["共同通过项差值中位数_候选减基线"]["input"], -10)
        with self.assertRaises(ValueError):
            compare(a, {})

    def test_input_validation(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "run.jsonl"
            row = {"case": "a", "trial": 1, "passed": False, "output": 0}
            line = json.dumps(row) + "\n"
            path.write_text(line)
            rows = read_runs(path)
            self.assertIsNone(compare(rows, rows)["基线"]["output"]["每通过一项"])
            for invalid in ("", line * 2, json.dumps(dict(row, seconds=float("nan"))),
                            json.dumps(dict(row, retries=-1)), json.dumps(dict(row, passed=1))):
                path.write_text(invalid)
                with self.assertRaises(ValueError):
                    read_runs(path)
            # Invalid JSON on line 2 reports line number 2
            path.write_text(line + "{bad json\n")
            with self.assertRaisesRegex(ValueError, "第 2 行"):
                read_runs(path)
