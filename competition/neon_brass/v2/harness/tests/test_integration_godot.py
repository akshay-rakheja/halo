"""End-to-end tests that run the real Godot runner headless (skipped without Godot).

Set NB_SKIP_GODOT=1 to skip. Uses the runner's dev fakes unless NB_REAL=1 (then the real
SIM/AI lane code is used when present).
"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import helpers  # noqa: F401
import halo_export
import run_batch
import validate_traces as vt
from common import find_godot, read_jsonl

GODOT = None if os.environ.get("NB_SKIP_GODOT") else find_godot()
DEV = [] if os.environ.get("NB_REAL") else ["--dev"]


def run_match(tmp: Path, name: str, *extra) -> tuple[dict, Path, Path]:
    trace, replay = tmp / f"{name}.jsonl", tmp / f"{name}.replay.json"
    p = subprocess.run(run_batch.godot_cmd(GODOT, ["--match=default", *DEV, f"--trace={trace}",
                                                   f"--replay-out={replay}", *extra]),
                       capture_output=True, text=True, timeout=600)
    s = run_batch.parse_summary(p.stdout)
    assert p.returncode == 0 and s and "winner" in s, (p.returncode, p.stdout[-2000:], p.stderr[-2000:])
    return s, trace, replay


@unittest.skipUnless(GODOT, "godot not available")
class GodotRunnerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        run_batch.ensure_imported(GODOT)
        cls.tmp = Path(tempfile.mkdtemp())

    def test_match_trace_valid_and_replay_deterministic(self):
        s, trace, replay = run_match(self.tmp, "bot", "--max-ticks=1500", "--seed=11")
        self.assertEqual(s["ticks"], 1500)
        errs, warns, info = vt.validate_trace(trace)
        self.assertEqual(errs, [])
        self.assertGreater(info["decisions"], 100)
        self.assertEqual(vt.validate_replay(replay), [])
        v = run_batch.verify_replay(GODOT, str(replay))
        self.assertTrue(v["ok"], v)
        self.assertEqual(v["got"], s["final_hash_hex"])
        sidecar = Path(str(replay).replace(".replay.json", ".thinking.jsonl"))
        self.assertTrue(sidecar.exists())

    def test_replay_tamper_detected(self):
        s, trace, replay = run_match(self.tmp, "tamper", "--max-ticks=1200", "--seed=5")
        rep = json.loads(replay.read_text())
        self.assertTrue(rep["actions"])
        rep["actions"] = rep["actions"][1:]  # drop the first command
        bad = self.tmp / "tampered.replay.json"
        bad.write_text(json.dumps(rep))
        v = run_batch.verify_replay(GODOT, str(bad))
        self.assertFalse(v["ok"])
        self.assertEqual(v["exit_code"], 3)

    def test_same_seed_same_hash_fixed_mode(self):
        a, _, _ = run_match(self.tmp, "fx_a", "--max-ticks=800", "--seed=3", "--time-mode=fixed",
                            "--fixed-latency=5", "--p1=dev_llm:5")
        b, _, _ = run_match(self.tmp, "fx_b", "--max-ticks=800", "--seed=3", "--time-mode=fixed",
                            "--fixed-latency=5", "--p1=dev_llm:30")
        self.assertEqual(a["final_hash_hex"], b["final_hash_hex"])  # latency irrelevant in fixed mode

    def test_fixed_mode_scheduling_rules(self):
        s, trace, _ = run_match(self.tmp, "fx_rules", "--max-ticks=600", "--time-mode=fixed",
                                "--fixed-latency=7", "--p1=dev_llm:5")
        decs = [d for d in read_jsonl(trace) if d.get("type") == "decision"]
        p1 = [d for d in decs if d["player"] == 1]
        p0 = [d for d in decs if d["player"] == 0]
        self.assertTrue(p1 and p0)
        for d in p1:
            self.assertEqual(d["cost_ticks"], 7)
            self.assertEqual(d["apply_tick"], d["tick"] + 7)
        for a, b in zip(p1, p1[1:]):  # model seat: ready = max(apply + 1, T+1) + wait(10)
            self.assertEqual(b["tick"], a["apply_tick"] + 1 + 10)
            # its commands took effect in tick apply_tick's step, so the next observation already shows them
            self.assertGreater(b["tick"], a["apply_tick"])
            self.assertEqual(b["obs"]["last_decision"]["cost_ticks"], 7)
        for d in p0:  # scripted: cost 0
            self.assertEqual(d["cost_ticks"], 0)
        for a, b in zip(p0, p0[1:]):
            self.assertGreaterEqual(b["tick"] - a["tick"], 10)

    def test_fast_mode_charges_latency(self):
        s, trace, _ = run_match(self.tmp, "fast_lat", "--max-ticks=300", "--p1=dev_llm:150")
        p1 = [d for d in read_jsonl(trace) if d.get("type") == "decision" and d["player"] == 1]
        self.assertTrue(p1)
        for d in p1[1:]:
            self.assertEqual(d["cost_ticks"], -(-d["latency_ms"] // 50))
            self.assertGreaterEqual(d["cost_ticks"], 2)

    def test_timeout_charges_max_think(self):
        s, trace, _ = run_match(self.tmp, "tmo", "--max-ticks=60",
                                '--p1={"type":"dev_llm","latency_ms":400,"max_think_ms":100}')
        p1 = [d for d in read_jsonl(trace) if d.get("type") == "decision" and d["player"] == 1]
        self.assertTrue(p1)
        for d in p1:
            self.assertTrue(d["timed_out"])
            self.assertEqual(d["commands"], [])
            self.assertEqual(d["cost_ticks"], 2)

    def test_batch_end_to_end(self):
        out = self.tmp / "batches"
        batch = {"batch_id": "itest", "dev_fakes": True, "base_config": {"max_ticks": 600},
                 "pairings": [{"name": "bots", "p0": {"type": "scripted"}, "p1": {"type": "scripted"}},
                              {"name": "llm", "p0": {"type": "dev_llm", "latency_ms": 10}, "p1": {"type": "scripted"}}],
                 "seeds": [1], "factions": [["hackers", "suits"]], "verify_replays": True}
        bf = self.tmp / "b.json"
        bf.write_text(json.dumps(batch))
        rc = run_batch.main([str(bf), "--out", str(out), "--parallel", "2", "--no-import"])
        self.assertEqual(rc, 0)
        d = out / "itest"
        st = json.loads((d / "stats.json").read_text())
        self.assertEqual(st["ok"], 2)
        self.assertEqual(st["verify"], {"checked": 2, "passed": 2})
        self.assertEqual(vt.main([str(d)]), 0)
        exp = self.tmp / "sft.jsonl"
        args = halo_export.make_parser().parse_args([str(d), "--out", str(exp)])
        info = halo_export.export([str(d)], args)
        self.assertGreater(info["rows"], 0)


if __name__ == "__main__":
    unittest.main()
