"""Offline decision eval (harness/halo_task) and the eval-seed hold-out."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

from helpers import HARNESS, make_trace, write_rows

sys.path.insert(0, str(HARNESS / "halo_task"))
import items as it_mod  # noqa: E402
import run_batch  # noqa: E402
import score  # noqa: E402
from common import GAME_DIR, eval_seed_range  # noqa: E402
from test_export import run_export  # noqa: E402

TOOLS = score.tools_by_name(json.loads((HARNESS / "halo_task" / "tools.json").read_text()))
OBS = json.loads((GAME_DIR / "ai" / "dev" / "fixtures" / "under_attack.json").read_text())
EVAL_SEED = eval_seed_range()[0]


def teacher_trace(seed: int, ticks=(0, 10, 20, 30)) -> list[dict]:
    rows = [{"type": "match_start", "match_id": f"g{seed}", "seed": seed}]
    cmds = [[{"tool": "gather", "units": [22], "node": 55}, {"tool": "wait", "ticks": 10}],
            [{"tool": "wait", "ticks": 10}],
            [{"tool": "train", "building": 9, "unit": "infantry", "count": 1}],
            [{"tool": "attack_move", "units": [30, 31], "x": 9, "y": 9}]]
    for t, c in zip(ticks, cmds):
        rows.append({"type": "decision", "player": 0, "tick": t, "obs": OBS, "commands": c, "controller": "scripted",
                     "results": [{"ok": True}] * len(c),
                     "prompt_meta": {"teacher": True, "system_prompt": "SYS", "user_prompt": f"Tick {t}. STATE"}})
    return rows


def reply(*calls, plan="PLAN: hold."):
    return {"content": plan, "tool_calls": [{"function": {"name": n, "arguments": a}} for n, a in calls]}


class ItemsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())

    def test_build_from_eval_seed_only(self):
        p = write_rows(self.tmp / "g.jsonl", teacher_trace(EVAL_SEED))
        pool = it_mod.build_pool([p], eval_seed_range())
        self.assertEqual(len(pool), 4)
        self.assertEqual(pool[0]["messages"][1]["content"], "Tick 0. STATE")
        self.assertEqual(pool[1]["reference_intent"], ["wait"])
        self.assertEqual(pool[3]["reference_intent"], ["army:engage:home"])
        bad = write_rows(self.tmp / "t.jsonl", teacher_trace(5))
        with self.assertRaises(ValueError):
            it_mod.build_pool([bad], eval_seed_range())

    def test_sample_excludes_and_caps_wait(self):
        pool = [dict(id=f"i{k}", phase="early", reference_intent=["wait"] if k % 2 else ["gather"]) for k in range(40)]
        got = it_mod.sample(pool, 20, seed=1, exclude={"i0", "i2"})
        ids = {g["id"] for g in got}
        self.assertNotIn("i0", ids)
        self.assertLessEqual(sum(g["reference_intent"] == ["wait"] for g in got), int(20 * it_mod.WAIT_SHARE))
        self.assertEqual(got, it_mod.sample(pool, 20, seed=1, exclude={"i0", "i2"}))


class ScoreTest(unittest.TestCase):
    def setUp(self):
        start, decs = {"match_id": "g", "seed": EVAL_SEED}, teacher_trace(EVAL_SEED)[1:]
        self.items = [it_mod.item_from_decision(start, d) for d in decs]

    def test_reference_scores_full(self):
        for item in self.items:
            r = score.score_item(item, reply(*[(c["tool"], {k: v for k, v in c.items() if k != "tool"}) for c in item["reference"]]), TOOLS)
            self.assertEqual((r["agreement"], r["n_valid"], r["errors"]), (1.0, r["n_calls"], []), item["reference"])

    def test_invalid_references_rejected(self):
        st = self.items[0]["state"]
        cases = [
            ("gather", {"units": [999], "node": 55}, "unknown_unit"),
            ("gather", {"units": [30], "node": 55}, "not_a_worker"),
            ("gather", {"units": [22], "node": 4242}, "unknown_node"),
            ("train", {"building": 9, "unit": "worker"}, "cannot_train_here"),
            ("train", {"building": 9}, "missing:unit"),
            ("train", {"building": 9, "unit": "infantry", "colour": 1}, "unknown_arg:colour"),
            ("wait", {"ticks": 900}, "bad_type:ticks"),
            ("move", {"units": [30], "x": 70, "y": 3}, "off_map"),
            ("build", {"unit": 22, "building": "barracks", "x": 1, "y": 1}, "bad_spot"),
            ("fly", {}, "unknown_tool"),
        ]
        for name, args, err in cases:
            ok, e, _ = score.validate({"name": name, "arguments": args}, st, TOOLS)
            self.assertEqual((ok, e), (False, err), (name, args))

    def test_text_formats_and_agreement(self):
        item = self.items[2]   # reference: train infantry
        text = 'PLAN: more army.\n<tool_call>{"name": "train", "arguments": {"building": 9, "unit": "infantry"}}</tool_call>'
        r = score.score_item(item, {"content": text}, TOOLS)
        self.assertEqual((r["agreement"], r["plan"]), (1.0, True))
        r = score.score_item(item, {"content": '<tool_call>train{building:9}</tool_call>'}, TOOLS)
        self.assertEqual((r["parsed"], r["errors"], r["agreement"]), (False, ["unparsable"], 0.0))
        r = score.score_item(item, reply(("train", {"building": 9, "unit": "infantry"}), ("gather", {"units": [22], "node": 55})), TOOLS)
        self.assertAlmostEqual(r["agreement"], 2 / 3)
        agg = score.aggregate([r])
        self.assertEqual(agg["valid_call_rate"], 1.0)

    def test_without_advisor(self):
        user = "Tick 5.\nSTATE\nBrass 5.\nADVISOR (valid now; reasons: eco):\n<tool_call>{}</tool_call>\nYour move: PLAN: <...>, then tool calls."
        got = it_mod.without_advisor([{"role": "system", "content": "S"}, {"role": "user", "content": user}])
        self.assertEqual(got[1]["content"], "Tick 5.\nSTATE\nBrass 5.\nYour move: PLAN: <...>, then tool calls.")
        self.assertEqual(got[0]["content"], "S")

    def test_tools_copy_matches_game(self):
        self.assertEqual(json.loads((HARNESS / "halo_task" / "tools.json").read_text()),
                         json.loads((GAME_DIR / "ai" / "tools.json").read_text()))


class EvalSeedHoldOutTest(unittest.TestCase):
    def test_batches(self):
        seeds = [1, EVAL_SEED, 2]
        self.assertEqual(run_batch.split_seeds({}, seeds), [1, 2])
        self.assertEqual(run_batch.split_seeds({"purpose": "eval"}, [EVAL_SEED]), [EVAL_SEED])
        with self.assertRaises(ValueError):
            run_batch.split_seeds({"purpose": "eval"}, seeds)

    def test_export_drops_eval_games(self):
        tmp = Path(tempfile.mkdtemp())
        held = make_trace(match_id="held")
        held[0]["seed"] = EVAL_SEED
        info, rows = run_export(tmp, ["--format", "neutral"], [make_trace(), held])
        self.assertEqual((info["matches"], info["held_out_eval_matches"]), (1, 1))
        self.assertTrue(all(r["metadata"]["match_id"] != "held" for r in rows))


if __name__ == "__main__":
    unittest.main()
