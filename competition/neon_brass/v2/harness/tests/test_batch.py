import json
import sys
import tempfile
import unittest
from pathlib import Path

import helpers  # noqa: F401  (sets sys.path)
import run_batch
from common import controller_label, endpoint_key

FAKE_CHILD = r'''
import json, sys, time, os
log = sys.argv[1]; mid = sys.argv[2]; dur = float(sys.argv[3])
with open(log, "a") as f: f.write(f"start {mid} {time.time()}\n")
time.sleep(dur)
with open(log, "a") as f: f.write(f"end {mid} {time.time()}\n")
print("noise line")
print(json.dumps({"winner": 0 if "s1" in mid else 1, "ticks": 1200, "wall_ms": 10,
                  "players": [{"decisions": 10, "avg_latency_ms": 100.0, "avg_cost_ticks": 2.0},
                              {"decisions": 10, "avg_latency_ms": 0.0, "avg_cost_ticks": 0.0}]}))
'''


class ExpandTest(unittest.TestCase):
    def test_matrix(self):
        batch = {"pairings": [{"name": "a", "p0": {"type": "scripted"}, "p1": {"type": "llm", "backend": "ollama", "model": "q"}}],
                 "seeds": {"start": 5, "count": 3}, "factions": [["hackers", "suits"], ["suits", "suits"]],
                 "base_config": {"max_ticks": 100}, "repeats": 2}
        jobs = run_batch.expand_jobs(batch, Path("/tmp/x"))
        self.assertEqual(len(jobs), 1 * 3 * 2 * 2)
        self.assertEqual(len({j["match_id"] for j in jobs}), len(jobs))
        j = jobs[0]
        self.assertEqual(j["config"]["max_ticks"], 100)
        self.assertEqual(j["config"]["seed"], 5)
        self.assertEqual(j["endpoints"], ["http://127.0.0.1:11434"])
        self.assertTrue(j["config"]["trace_path"].endswith(j["match_id"] + ".jsonl"))
        self.assertEqual(j["config"]["players"][1]["controller"]["model"], "q")

    def test_pairing_seeds_and_factions_override(self):
        batch = {"seeds": [1, 2, 3], "pairings": [
            {"name": "g0", "p0": {"type": "scripted"}, "p1": {"type": "scripted"}, "seeds": [77], "factions": [["suits", "hackers"]]},
            {"name": "g1", "p0": {"type": "scripted"}, "p1": {"type": "scripted"}, "seeds": [900001, 78]}]}
        jobs = run_batch.expand_jobs(batch, Path("/tmp/x"))
        g0 = [j for j in jobs if j["pairing"] == "g0"]
        self.assertEqual([(j["seed"], j["factions"]) for j in g0], [(77, ["suits", "hackers"])])
        g1 = [j for j in jobs if j["pairing"] == "g1"]
        self.assertEqual({j["seed"] for j in g1}, {78})   # the reserved eval seed is dropped
        self.assertEqual(len(g1), 4)                      # batch default: all four faction orders

    def test_default_factions_and_seeds(self):
        jobs = run_batch.expand_jobs({}, Path("/tmp/x"))
        self.assertEqual(len(jobs), 4)
        self.assertEqual(run_batch.expand_seeds([3, 4]), [3, 4])
        self.assertEqual(run_batch.expand_seeds(9), [9])

    def test_labels_and_endpoints(self):
        self.assertEqual(controller_label({"type": "scripted", "level": "hard"}), "scripted:hard")
        self.assertEqual(controller_label({"type": "llm", "backend": "ollama", "model": "gemma3:4b"}), "llm:ollama:gemma3:4b")
        self.assertEqual(endpoint_key({"type": "llm", "backend": "mlx", "base_url": "http://h:1/"}), "http://h:1")
        self.assertIsNone(endpoint_key({"type": "scripted"}))

    def test_parse_summary(self):
        out = "Godot Engine v4\nsome {not json}\n{\"winner\": 1, \"ticks\": 5}\n"
        self.assertEqual(run_batch.parse_summary(out)["winner"], 1)
        self.assertIsNone(run_batch.parse_summary("nothing"))


class SchedulerTest(unittest.TestCase):
    def test_parallel_and_endpoint_serialisation(self):
        tmp = Path(tempfile.mkdtemp())
        child = tmp / "child.py"
        child.write_text(FAKE_CHILD)
        events = tmp / "events.log"
        jobs = []
        for i in range(6):
            ep = ["http://llm:1"] if i < 3 else []
            jobs.append({"match_id": f"m{i}_s{1 + i % 2}", "pairing": "p", "factions": ["hackers", "suits"],
                         "labels": ["a", "b"], "endpoints": ep, "log_path": str(tmp / f"m{i}.log")})
        sched = run_batch.Scheduler(lambda j: [sys.executable, str(child), str(events), j["match_id"], "0.3"],
                                    parallel=4, poll_s=0.01)
        res = sched.run(jobs)
        self.assertEqual(len(res), 6)
        self.assertTrue(all(r["status"] == "ok" for r in res), [r["status"] for r in res])
        self.assertEqual(sched.max_seen_per_endpoint["http://llm:1"], 1)
        # the three LLM jobs never overlapped
        spans = {}
        for line in events.read_text().splitlines():
            kind, mid, t = line.split()
            spans.setdefault(mid, {})[kind] = float(t)
        llm = sorted((spans[j["match_id"]]["start"], spans[j["match_id"]]["end"]) for j in jobs[:3])
        for (s0, e0), (s1, e1) in zip(llm, llm[1:]):
            self.assertGreaterEqual(s1, e0)
        st = run_batch.aggregate(res)
        self.assertEqual(st["ok"], 6)
        self.assertEqual(st["by_controller"]["a"]["matches"], 6)
        self.assertAlmostEqual(st["by_controller"]["a"]["avg_think_ms"], 100.0)

    def test_failure_and_timeout(self):
        tmp = Path(tempfile.mkdtemp())
        jobs = [{"match_id": "bad", "endpoints": [], "log_path": str(tmp / "bad.log")},
                {"match_id": "slow", "endpoints": [], "log_path": str(tmp / "slow.log")}]
        cmds = {"bad": [sys.executable, "-c", "import sys; sys.exit(3)"],
                "slow": [sys.executable, "-c", "import time; time.sleep(5)"]}
        res = run_batch.Scheduler(lambda j: cmds[j["match_id"]], 2, timeout_s=0.5, poll_s=0.01).run(jobs)
        st = {r["match_id"]: r["status"] for r in res}
        self.assertEqual(st, {"bad": "failed", "slow": "timeout"})


if __name__ == "__main__":
    unittest.main()


class LongRunTest(unittest.TestCase):
    """--resume / --hours / --until support for unattended (overnight) runs."""

    def test_shift_seeds(self):
        self.assertEqual(run_batch.shift_seeds({"start": 1, "count": 4}, 0), {"start": 1, "count": 4})
        self.assertEqual(run_batch.shift_seeds({"start": 1, "count": 4}, 2), [9, 10, 11, 12])
        self.assertEqual(run_batch.shift_seeds([3, 5], 1), [6, 8])

    def test_trace_complete(self):
        d = Path(tempfile.mkdtemp())
        p = d / "t.jsonl"
        self.assertFalse(run_batch.trace_complete(p))
        p.write_text('{"type": "match_start"}\n{"type": "decision"}\n')
        self.assertFalse(run_batch.trace_complete(p))
        p.write_text(p.read_text() + '{"type": "match_end", "winner": 0}\n')
        self.assertTrue(run_batch.trace_complete(p))

    def test_parse_deadline(self):
        import time as _t
        now = _t.mktime((2026, 12, 7, 22, 0, 0, 0, 0, -1))
        self.assertEqual(run_batch.parse_deadline(2, None, now), now + 7200)
        self.assertEqual(run_batch.parse_deadline(None, "23:30", now), now + 5400)
        self.assertEqual(run_batch.parse_deadline(None, "07:00", now), now + 9 * 3600)   # next morning
        self.assertIsNone(run_batch.parse_deadline(None, None, now))

    def test_manifest_merges_across_runs(self):
        d = Path(tempfile.mkdtemp())
        (d / "manifest.json").write_text(json.dumps({"matches": [{"match_id": "a", "status": "ok"},
                                                                 {"match_id": "b", "status": "failed"}]}))
        merged = run_batch.merge_previous(d, [{"match_id": "b", "status": "ok"}, {"match_id": "c", "status": "ok"}])
        self.assertEqual([(m["match_id"], m["status"]) for m in merged], [("a", "ok"), ("b", "ok"), ("c", "ok")])

    def test_scheduler_deadline_starts_nothing_new(self):
        import time as _t
        sched = run_batch.Scheduler(lambda j: [sys.executable, "-c", "print(1)"], 1, deadline=_t.time() - 1)
        jobs = [{"match_id": "x", "log_path": str(Path(tempfile.mkdtemp()) / "x.log")}]
        self.assertEqual(sched.run(jobs), [])
