"""validate_sft: v1 and v2 rows (tools list and metadata.ruleset must match --ruleset)."""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import validate_sft  # noqa: E402
from tool_schema import load_tools  # noqa: E402


def row(ruleset: str, call: dict, seed: int = 1234) -> dict:
    md = {"seed": seed, "faction": "hackers", "match_id": "m1", "player": 0}
    if ruleset != "v1":
        md["ruleset"] = ruleset
    return {"prompt": [
        {"role": "system", "content": "RULES"},
        {"role": "user", "content": "You play the HACKERS. Tick limit 36000.\nTick 100.\nSTATE\n...\nYour move: PLAN: then tools."},
        {"role": "assistant", "content": "PLAN: Research weapons to hit harder."},
        {"role": "assistant", "content": "", "tool_calls": [{"type": "function", "function": call}]},
    ], "tools": load_tools(ruleset=ruleset), "metadata": md}


RESEARCH = {"name": "research", "arguments": {"building": 9, "tech": "weapons"}}
TRAIN = {"name": "train", "arguments": {"building": 4, "unit": "infantry", "count": 1}}


class ValidateSftTest(unittest.TestCase):
    def run_rows(self, rows, **kw):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "rows.jsonl"
            p.write_text("".join(json.dumps(r) + "\n" for r in rows))
            return validate_sft.validate(p, True, 20, **kw)

    def test_v2_rows_pass_in_v2_mode(self):
        res = self.run_rows([row("v2", RESEARCH), row("v2", TRAIN)], ruleset="v2")
        self.assertEqual(res["error_rows"], 0, res["errors"])
        self.assertEqual(res["tools"], {"research": 1, "train": 1})

    def test_v2_rows_fail_in_v1_mode(self):
        res = self.run_rows([row("v2", TRAIN)])
        self.assertEqual(res["ok"], 0)
        self.assertTrue(any("tools list differs" in e for e in res["errors"]), res["errors"])

    def test_v1_row_fails_in_v2_mode(self):
        r = row("v1", TRAIN)
        r["tools"] = load_tools(ruleset="v2")
        res = self.run_rows([r], ruleset="v2")
        self.assertTrue(any("metadata ruleset 'v1'" in e for e in res["errors"]), res["errors"])

    def test_eval_seed_refused(self):
        res = self.run_rows([row("v2", TRAIN, seed=900003)], ruleset="v2")
        self.assertTrue(any("reserved eval seed" in e for e in res["errors"]), res["errors"])


if __name__ == "__main__":
    unittest.main()
