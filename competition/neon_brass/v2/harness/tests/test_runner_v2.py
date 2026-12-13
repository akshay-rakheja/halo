"""Ruleset v2 in the Godot runner (docs/spec-v2.md §1, §9, §10), headless; skipped without Godot.

The dev fake sim stands in for the v2 sim: it honours "ruleset", resolves "map": "pool" by seed, and has
win_reason() and observe_full(). The real-sim tests check the v1 defaults and the has_method guards, and
adapt once the sim lane's v2 sim (observe_full, win_reason) is merged.
"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import helpers  # noqa: F401
import run_batch
import validate_traces as vt
from common import GAME_DIR, find_godot, read_jsonl

GODOT = None if os.environ.get("NB_SKIP_GODOT") else find_godot()
SIM_SRC = (GAME_DIR / "sim" / "sim.gd").read_text() if (GAME_DIR / "sim" / "sim.gd").exists() else ""
SIM_HAS_FULL = "func observe_full(" in SIM_SRC
SIM_HAS_REASON = "func win_reason(" in SIM_SRC


def run(tmp: Path, name: str, *extra, ok: bool = True):
    trace, replay = tmp / f"{name}.jsonl", tmp / f"{name}.replay.json"
    p = subprocess.run(run_batch.godot_cmd(GODOT, ["--match=default", f"--trace={trace}", f"--replay-out={replay}", *extra]),
                       capture_output=True, text=True, timeout=600)
    s = run_batch.parse_summary(p.stdout)
    if ok:
        assert p.returncode == 0 and s and "winner" in s, (p.returncode, p.stdout[-2000:], p.stderr[-2000:])
    return p, s, trace, replay


@unittest.skipUnless(GODOT, "godot not available")
class RunnerV2Test(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        run_batch.ensure_imported(GODOT)
        cls.tmp = Path(tempfile.mkdtemp())

    def test_v2_pool_map_omniscient_end_reason_and_replay(self):
        omni = '--p1={"type":"dev_bot","omniscient":true}'
        _, s, trace, replay = run(self.tmp, "v2", "--dev", "--ruleset=v2", "--map=pool", "--seed=4", "--max-ticks=1500", omni)
        self.assertEqual((s["ruleset"], s["map"], s["end_reason"]), ("v2", "dev_pool_b", "tick_cap"))   # 4 % 3 = 1
        rows = list(read_jsonl(trace))
        start, end = rows[0], rows[-1]
        self.assertEqual(start["config"]["ruleset"], "v2")
        self.assertEqual(start["config"]["map"], "pool")                    # the config keeps what was asked
        self.assertEqual((start["ruleset"], start["map_name"]), ("v2", "dev_pool_b"))
        self.assertEqual(start["omniscient"], [False, True])
        self.assertTrue(start["controllers"][1]["omniscient"])
        self.assertEqual(end["end_reason"], "tick_cap")
        dec = [r for r in rows if r["type"] == "decision"]
        p0 = [d for d in dec if d["player"] == 0]
        p1 = [d for d in dec if d["player"] == 1]
        self.assertTrue(all(d.get("omniscient") is True for d in p1))
        self.assertFalse(any("omniscient" in d for d in p0))
        self.assertTrue(all(d["obs"].get("ruleset") == "v2" for d in dec))
        self.assertEqual(p0[0]["obs"]["visible_enemies"], [])                # fogged: the enemy base is far away
        self.assertGreater(len(p1[0]["obs"]["visible_enemies"]), 0)          # observe_full: everything
        self.assertEqual(vt.validate_trace(trace)[0], [])
        rep = json.loads(replay.read_text())
        self.assertEqual((rep["config"]["ruleset"], rep["map_name"]), ("v2", "dev_pool_b"))
        v = run_batch.verify_replay(GODOT, str(replay))
        self.assertTrue(v["ok"], v)
        self.assertEqual((v["ruleset"], v["map_name"], v["end_reason"]), ("v2", "dev_pool_b", "tick_cap"))

    def test_ruleset_override(self):
        cfg = self.tmp / "v2cfg.json"
        cfg.write_text(json.dumps({"seed": 3, "max_ticks": 300, "ruleset": "v2", "dev_fakes": True, "map": "pool",
                                   "players": [{"faction": "hackers", "controller": {"type": "dev_bot"}},
                                               {"faction": "suits", "controller": {"type": "dev_bot"}}]}))
        trace = self.tmp / "ov.jsonl"
        p = subprocess.run(run_batch.godot_cmd(GODOT, [f"--match={cfg}", "--ruleset=v1", f"--trace={trace}", "--replay-out="]),
                           capture_output=True, text=True, timeout=600)
        s = run_batch.parse_summary(p.stdout)
        self.assertEqual(s["ruleset"], "v1")
        start = next(read_jsonl(trace))
        self.assertNotIn("ruleset", start["config"])        # --ruleset=v1 leaves a plain v1 config
        _, bad, _, _ = run(self.tmp, "bad", "--dev", "--ruleset=v3", "--max-ticks=10", ok=False)
        self.assertIn("bad ruleset", bad["error"])

    def test_real_sim_v1_defaults(self):
        p, s, trace, _ = run(self.tmp, "real", "--max-ticks=400", "--seed=9")
        self.assertEqual((s["ruleset"], s["map"]), ("v1", "district_one"))
        start = next(read_jsonl(trace))
        self.assertEqual((start["ruleset"], start["map_name"], start["map"]),
                         ("v1", "district_one", "res://data/maps/district_one.json"))
        self.assertNotIn("ruleset", start["config"])
        self.assertNotIn("omniscient", start)
        # end_reason only when the sim reports it (spec-v2 §9; guarded with has_method)
        self.assertEqual("end_reason" in s, SIM_HAS_REASON)

    def test_real_sim_omniscient_needs_observe_full(self):
        p, s, _, _ = run(self.tmp, "omni_real", "--max-ticks=200", '--p1={"type":"scripted","omniscient":true}',
                         ok=SIM_HAS_FULL)
        if SIM_HAS_FULL:
            self.assertEqual(p.returncode, 0)
        else:
            self.assertEqual(p.returncode, 1)
            self.assertIn("observe_full", s["error"])


if __name__ == "__main__":
    unittest.main()
