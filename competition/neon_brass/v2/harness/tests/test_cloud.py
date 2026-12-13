"""harness/cloud: shard planning, the determinism digest and gate, and the merge (no Godot, no network)."""
import copy
import gzip
import json
import sys
import tempfile
import unittest
from pathlib import Path

import helpers
from helpers import make_trace, write_rows

sys.path.insert(0, str(helpers.HARNESS / "cloud"))
import shards as sh  # noqa: E402


def league(n=40):
    return {"batch_id": "lg", "base_config": {"ruleset": "v2", "max_ticks": 100}, "factions": [["hackers", "suits"]],
            "pairings": [{"name": f"g{i:03d}", "p0": {"type": "scripted", "variant": f"v{i % 7}"},
                          "p1": {"type": "scripted"}, "seeds": [1000 + i], "factions": [["suits", "hackers"]],
                          "config": {"map": ["a", "b", "c"][i % 3]}} for i in range(n)]}


def matrix():
    return {"batch_id": "mx", "pairings": [{"name": "nh", "p0": {"type": "scripted"}, "p1": {"type": "scripted", "level": "hard"}}],
            "seeds": {"start": 1, "count": 25}, "factions": [["hackers", "suits"], ["suits", "hackers"]], "repeats": 2}


class SplitTest(unittest.TestCase):
    def check(self, batch, k, lr, cr, can):
        plan = sh.split(batch, k, lr, cr, 4.0, can, "r1")
        sbs = [sh.shard_batch(batch, plan["units"], s, "r1", "x") for s in plan["shards"]]
        canary_ids = set()
        for i in plan["canary_index"]:
            canary_ids.update(sh.unit_match_ids(batch, plan["units"][i]))
        sh.check_split(batch, sbs, canary_ids)   # every game exactly once, canaries once local + once cloud
        return plan, sbs, canary_ids

    def test_league_split_is_complete_and_deterministic(self):
        b = league(40)
        p1, sbs, can = self.check(b, 3, 40.0, 10.0, 6)
        p2, _, _ = self.check(copy.deepcopy(b), 3, 40.0, 10.0, 6)
        self.assertEqual([s["unit_index"] for s in p1["shards"]], [s["unit_index"] for s in p2["shards"]])
        self.assertEqual(len(can), 6)
        self.assertEqual([s["name"] for s in p1["shards"]], ["local", "c000", "c001", "c002"])
        self.assertEqual(sbs[1]["batch_id"], "lg__c000")
        self.assertEqual(sbs[0]["shard"]["kind"], "local")
        self.assertNotIn("variants", sbs[0])
        # sizes: local ~ 40/(40+30) of the work, cloud shards within one game of each other
        games = [s["games"] for s in p1["shards"]]
        self.assertEqual(sum(games), 40 + 6)
        self.assertLessEqual(max(games[1:]) - min(games[1:]), 1)
        self.assertGreater(games[0], games[1])

    def test_matrix_batch_units_keep_match_ids(self):
        b = matrix()
        plan, sbs, _ = self.check(b, 2, 0.0, 10.0, 0)
        self.assertEqual(len(plan["units"]), 50)          # 25 seeds x 2 orders; repeats stay in one unit
        self.assertEqual([s["name"] for s in plan["shards"]], ["c000", "c001"])
        ids = sh.expected_match_ids(sbs[0])
        self.assertTrue(all(i.startswith("nh__") and i.endswith(("_r0", "_r1")) for i in ids))

    def test_local_canaries_only(self):
        plan, _, can = self.check(league(12), 2, 0.0, 10.0, 4)
        self.assertEqual(plan["shards"][0]["games"], 4)
        self.assertEqual(len(can), 4)

    def test_llm_batches_rejected(self):
        b = league(2)
        b["pairings"][0]["p1"] = {"type": "llm", "backend": "ollama", "model": "q"}
        with self.assertRaises(ValueError):
            sh.check_cloud_batch(b)


def shard_dir(root: Path, name: str, mids: dict, gz: bool, git="abc", winner_flip=()):
    d = root / name
    matches = []
    for mid, w in mids.items():
        rows = make_trace(winner=(1 - w) if mid in winner_flip else w, match_id=mid)
        rows[0]["git_sha"] = git
        p = write_rows(d / f"{mid}.jsonl", rows)
        if gz:
            with open(p, "rb") as fi, gzip.open(str(p) + ".gz", "wb") as fo:
                fo.write(fi.read())
            p.unlink()
        end = rows[-1]
        matches.append({"match_id": mid, "pairing": mid.split("__")[0], "factions": ["hackers", "suits"], "seed": 1,
                        "labels": ["scripted:a", "scripted:b"], "status": "ok",
                        "summary": {"winner": end["winner"], "ticks": end["ticks"], "trace": str(p)}})
    man = {"batch_id": f"lg__{name}", "git_sha": git, "matches": matches}
    (d / "manifest.json").write_text(json.dumps(man))
    return {"name": name, "kind": "local" if name == "local" else "cloud", "dir": d, "manifest": man, "provenance": {}}


class MergeTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.batch = league(6)
        self.ids = sh.expected_match_ids(self.batch)   # g000__sh__s1000 ...

    def test_digest_and_compare(self):
        a = write_rows(self.tmp / "a.jsonl", make_trace(0, "m"))
        b = write_rows(self.tmp / "b.jsonl", make_trace(0, "m"))
        c = write_rows(self.tmp / "c.jsonl", make_trace(1, "m"))
        da, db, dc = sh.trace_digest(a), sh.trace_digest(b), sh.trace_digest(c)
        self.assertTrue(sh.compare_digests(da, db)["identical"])
        r = sh.compare_digests(da, dc)
        self.assertFalse(r["identical"])
        self.assertIn("winner", r["diff"])

    def test_gate_pass_merges_everything_once(self):
        loc = shard_dir(self.tmp, "local", {self.ids[0]: 0, self.ids[1]: 1, self.ids[2]: 0}, gz=False)
        cl = shard_dir(self.tmp, "c000", {self.ids[2]: 0, self.ids[3]: 1, self.ids[4]: 0, self.ids[5]: 1}, gz=True)
        out = self.tmp / "out" / "lg"
        res = sh.merge(self.batch, [loc, cl], out, {self.ids[2]}, self.tmp / "q")
        self.assertEqual(res["determinism_gate"]["status"], "pass")
        self.assertEqual(sorted(m["match_id"] for m in res["matches"]), sorted(self.ids))
        self.assertEqual(res["missing"], [])
        canary = next(m for m in res["matches"] if m["match_id"] == self.ids[2])
        self.assertEqual(canary["shard"], "local")      # the local copy of a canary is the one kept
        self.assertTrue((out / f"{self.ids[0]}.jsonl.gz").exists())   # local traces are gzipped on merge
        self.assertEqual(sh.check_shard_dir(out, {"matches": res["matches"]}, "abc"), [])

    def test_gate_fail_quarantines_cloud_games(self):
        loc = shard_dir(self.tmp, "local", {self.ids[0]: 0, self.ids[2]: 0}, gz=False)
        cl = shard_dir(self.tmp, "c000", {self.ids[2]: 0, self.ids[3]: 1}, gz=True, winner_flip={self.ids[2]})
        res = sh.merge(self.batch, [loc, cl], self.tmp / "out" / "lg", {self.ids[2]}, self.tmp / "q")
        self.assertEqual(res["determinism_gate"]["status"], "fail")
        self.assertEqual(sorted(m["match_id"] for m in res["matches"]), sorted([self.ids[0], self.ids[2]]))
        self.assertIn(self.ids[3], res["missing"])
        self.assertEqual(sorted(res["quarantined"]), sorted([self.ids[2], self.ids[3]]))
        self.assertTrue((self.tmp / "q" / "manifest.json").exists())

    def test_gate_without_local_copies_is_incomplete(self):
        cl = shard_dir(self.tmp, "c000", {i: 0 for i in self.ids}, gz=True)
        res = sh.merge(self.batch, [cl], self.tmp / "out" / "lg", set(), self.tmp / "q")
        self.assertEqual(res["determinism_gate"]["status"], "incomplete")
        self.assertEqual(res["matches"], [])

    def test_check_shard_dir_catches_wrong_sha_and_outcome(self):
        cl = shard_dir(self.tmp, "c000", {self.ids[0]: 0}, gz=True, git="other")
        cl["manifest"]["matches"][0]["summary"]["winner"] = 1
        probs = sh.check_shard_dir(cl["dir"], cl["manifest"], "abc")
        self.assertTrue(any("git_sha" in p for p in probs))
        self.assertTrue(any("trace end" in p for p in probs))


if __name__ == "__main__":
    unittest.main()
