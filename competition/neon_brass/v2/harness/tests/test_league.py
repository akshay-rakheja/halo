import argparse
import json
import tempfile
import unittest
from pathlib import Path

import helpers  # noqa: F401  (sets sys.path)
import run_batch
import variant_league as vl
from common import is_eval_seed


def gen_args(**kw):
    a = dict(variants=20, games=50, paced_frac=0.5, seed=3, seed_start=899990, max_ticks=36000, batch_id="lg", out="lg.json",
             anchor_frac=0.0, parent_batch="", parent_ratings="", keep=15, opp_top=15, prefix="w", fresh=0, paced_every="", diverse=False, candidates=50,
             rematch=False, rematch_up=50.0, rematch_width=200.0)
    a.update(kw)
    return argparse.Namespace(**a)


class LeagueGenTest(unittest.TestCase):
    def test_gen_batch(self):
        b = vl.gen(gen_args())
        self.assertEqual(len(b["variants"]), 23)                     # 20 sampled + 3 anchors
        self.assertEqual(sum(v["paced"] for v in b["variants"]), 10)
        self.assertTrue(b["base_config"]["trace_lean"])
        paced = {v["name"] for v in b["variants"] if v["paced"]}
        seeds = [p["seeds"][0] for p in b["pairings"]]
        self.assertEqual(len(seeds), 50)
        self.assertEqual(len(set(seeds)), 50)
        self.assertFalse(any(is_eval_seed(s) for s in seeds))       # the range crosses 900000; reserved seeds skipped
        for p in b["pairings"]:
            self.assertTrue(set(p["v"]) & paced)                     # someone records in every game
            self.assertNotEqual(p["v"][0], p["v"][1])
            for side, name in zip(("p0", "p1"), p["v"]):
                c = p[side]
                self.assertEqual(c["variant"], name)
                self.assertEqual("record_prompt" in c, name in paced)
                if name in paced:
                    self.assertTrue(c["record_prompt"]["rules"])
                    self.assertFalse(c["record_prompt"]["advisor"])
                    self.assertGreaterEqual(c["tune"]["every"], 60)
        jobs = run_batch.expand_jobs(b, Path("/tmp/x"))
        self.assertEqual(len(jobs), 50)                               # one seed and one side per pairing
        self.assertTrue(jobs[0]["labels"][0].startswith("scripted:"))
        self.assertEqual(vl.gen(gen_args())["pairings"], b["pairings"])   # deterministic for a seed

    def test_evolve(self):
        parent = vl.gen(gen_args())
        paced = [v for v in parent["variants"] if v["paced"]]
        fast = [v for v in parent["variants"] if not v["paced"] and v["archetype"] != "anchor"]
        ratings = {"ratings": [{"variant": v["name"], "elo": 1500 - i, "wins": 3, "losses": 1, "draws": 0,
                                "paced": v["paced"], "archetype": v["archetype"]} for i, v in enumerate(paced + fast)]}
        with tempfile.TemporaryDirectory() as td:
            (Path(td) / "b.json").write_text(json.dumps(parent))
            (Path(td) / "r.json").write_text(json.dumps(ratings))
            b = vl.gen(gen_args(parent_batch=str(Path(td) / "b.json"), parent_ratings=str(Path(td) / "r.json"),
                                keep=4, opp_top=3, anchor_frac=0.5, games=200, seed_start=50000, fresh=2,
                                paced_every="20,40"))
        names = [v["name"] for v in b["variants"]]
        self.assertEqual(len(names), len(set(names)))
        self.assertEqual(names[:4], [v["name"] for v in paced[:4]])          # survivors keep their names
        kids = [v for v in b["variants"] if v.get("parent")]
        self.assertEqual(len(kids), 10 - 4 - 2)
        self.assertTrue(all(k["paced"] and k["name"].startswith("w") for k in kids))
        fresh = [v for v in b["variants"] if v["paced"] and not v.get("parent") and v["name"].startswith("w")]
        self.assertEqual(len(fresh), 2)
        self.assertTrue(all(f["tune"]["every"] in (20, 40) for f in fresh))
        self.assertEqual({v["name"] for v in b["variants"] if not v["paced"]},
                         {v["name"] for v in fast[:3]} | {"easy", "normal", "hard"})
        vs_anchor = sum(1 for p in b["pairings"] if {"normal", "hard"} & set(p["v"]))
        self.assertGreater(vs_anchor, 70)                                     # ~half the games
        k = kids[0]
        self.assertEqual(set(k["tune"]), set(next(v for v in paced if v["name"] == k["parent"])["tune"]))

    def test_diverse_and_rematch(self):
        b = vl.gen(gen_args(diverse=True, variants=40, paced_every="20,60,100", games=120))
        rec = [v for v in b["variants"] if v["paced"]]
        self.assertEqual(len(rec), 40)
        self.assertEqual(len({v["archetype"] for v in rec}), len(vl.ARCHETYPES))      # every style present
        self.assertEqual({v["tune"]["every"] for v in rec}, {20, 60, 100})
        self.assertEqual(len({json.dumps(v["tune"], sort_keys=True) for v in rec}), 40)
        for v in rec:
            self.assertIn(v["tune"]["target"], ("hq", "economy", "army"))
        ratings = {"ratings": [{"variant": v["name"], "elo": 900 + 10 * i} for i, v in enumerate(b["variants"])]}
        with tempfile.TemporaryDirectory() as td:
            (Path(td) / "b.json").write_text(json.dumps(b))
            (Path(td) / "r.json").write_text(json.dumps(ratings))
            r = vl.gen(gen_args(rematch=True, parent_batch=str(Path(td) / "b.json"), parent_ratings=str(Path(td) / "r.json"),
                                games=200, seed_start=60000, anchor_frac=0.25))
        self.assertEqual(r["variants"], b["variants"])                                  # same variants, no mutation
        self.assertEqual(len(r["pairings"]), 200)
        self.assertTrue(40 < sum(1 for p in r["pairings"] if {"normal", "hard"} & set(p["v"])) < 80)

    def test_fingerprint(self):
        ds = [{"tick": 100, "commands": [{"tool": "build", "building": "barracks"}, {"tool": "train", "unit": "worker", "count": 2}],
               "results": [{"ok": True}, {"ok": True}], "thinking": "harass: 3 units -> (50,50)"},
              {"tick": 4000, "commands": [{"tool": "attack_move", "units": [1, 2, 3, 4]}, {"tool": "train", "unit": "tank"}],
               "results": [{"ok": True}, {"ok": True}], "thinking": "wave 1: x; raid economy at (50,50)"},
              {"tick": 4100, "commands": [{"tool": "build", "building": "factory"}], "results": [{"ok": False}]}]
        fp = vl.fingerprint(ds)
        self.assertEqual((fp["first_barracks"], fp["first_factory"], fp["workers_by_3min"]), (100, 36000, 2))
        self.assertEqual((fp["first_attack"], fp["first_wave"], fp["tank_share"]), (4000, 4, 1.0))
        self.assertEqual((fp["harass_orders"], fp["eco_raids"], fp["waves"]), (1, 1, 1))

    def test_anchor_seat_is_plain_level(self):
        self.assertEqual(vl.seat({"name": "hard", "archetype": "anchor", "paced": False, "tune": {}}),
                         {"type": "scripted", "level": "hard", "variant": "hard"})


class LeagueRateTest(unittest.TestCase):
    def test_probe_seat_names(self):
        self.assertEqual(vl.seat_names({"pairing": "sonnet_rules_vs_hard", "labels": ["remote_api:anthropic/x", "scripted:hard"]}),
                         ["sonnet_rules", "hard"])
        self.assertIsNone(vl.seat_names({"pairing": "x", "labels": []}))

    def test_bradley_terry_orders_and_anchors(self):
        games = [("strong", "normal", 1.0)] * 8 + [("strong", "normal", 0.0)] * 2 \
            + [("normal", "weak", 1.0)] * 8 + [("normal", "weak", 0.0)] * 2 + [("strong", "weak", 0.5)]
        elo = vl.bradley_terry(games)
        self.assertEqual(elo["normal"], 1000.0)
        self.assertGreater(elo["strong"], elo["normal"] + 100)
        self.assertLess(elo["weak"], elo["normal"] - 100)
        unbeaten = vl.bradley_terry([("a", "b", 1.0)] * 5)
        self.assertTrue(all(abs(v) < 5000 for v in unbeaten.values()))   # finite with the prior

    def test_rate_and_select(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            batch = {"variants": [{"name": "p", "paced": True, "archetype": "rush", "tune": {"every": 100}},
                                  {"name": "normal", "paced": False, "archetype": "anchor", "tune": {}}],
                     "pairings": [{"name": "g00000", "v": ["p", "normal"]}, {"name": "g00001", "v": ["normal", "p"]}]}
            (td / "b.json").write_text(json.dumps(batch))
            (td / "manifest.json").write_text(json.dumps({"matches": [
                {"pairing": "g00000", "status": "ok", "summary": {"winner": 0}},
                {"pairing": "g00001", "status": "ok", "summary": {"winner": -1}}]}))
            res = vl.rate(argparse.Namespace(pairs=[str(td / "b.json"), str(td)]))
            self.assertEqual(res["games"], 2)
            rec = {r["variant"]: r for r in res["ratings"]}
            self.assertEqual((rec["p"]["wins"], rec["p"]["draws"]), (1, 1))
            (td / "r.json").write_text(json.dumps(res))

            def row(mid, player, won, calls):
                return {"prompt": [{"role": "system", "content": "s"}, {"role": "user", "content": "u"},
                                   {"role": "assistant", "content": "PLAN: x"},
                                   {"role": "assistant", "content": "", "tool_calls": [
                                       {"id": f"call_{i}", "type": "function", "function": {"name": n, "arguments": {}}}
                                       for i, n in enumerate(calls)]}],
                        "metadata": {"match_id": mid, "player": player, "won": won, "faction": "suits" if player else "hackers"}}
            rows = [row("g00000__hs__s1", 0, True, ["train", "wait"]),   # kept, wait stripped
                    row("g00000__hs__s1", 0, True, ["wait"]),            # wait only
                    row("g00000__hs__s1", 1, False, ["train"]),          # anchor seat
                    row("g00001__sh__s2", 1, False, ["train"]),          # draw: not won
                    row("other__hs__s3", 0, True, ["train"])]            # not a league game
            (td / "x.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
            st = vl.select(argparse.Namespace(batch=str(td / "b.json"), ratings=str(td / "r.json"),
                                              inp=str(td / "x.jsonl"), min_opp_elo=0.0, out=str(td / "o.jsonl"),
                                              cap_per_variant=0, balance_factions=False, batch_tag="", seed=0))
            self.assertEqual(st["kept"], 1)
            self.assertEqual((st["wait_only"], st["not_recorded_seat"], st["not_won"], st["not_league"]), (1, 1, 1, 1))
            out = [json.loads(x) for x in (td / "o.jsonl").read_text().splitlines()]
            names = [c["function"]["name"] for m in out[0]["prompt"] for c in m.get("tool_calls", [])]
            self.assertEqual(names, ["train"])
            self.assertEqual(out[0]["metadata"]["opponent"], "normal")
            # --keep-wait-only: the wait-only turn stays, as one wait(20) call; mixed turns still lose their wait
            st = vl.select(argparse.Namespace(batch=str(td / "b.json"), ratings=str(td / "r.json"),
                                              inp=str(td / "x.jsonl"), min_opp_elo=0.0, out=str(td / "o.jsonl"),
                                              cap_per_variant=0, balance_factions=False, batch_tag="", seed=0,
                                              keep_wait_only=True, wait_ticks=20))
            self.assertEqual((st["kept"], st["wait_only_kept"], st.get("wait_only", 0)), (2, 1, 0))
            calls = [[(c["function"]["name"], c["function"]["arguments"]) for m in json.loads(x)["prompt"]
                      for c in m.get("tool_calls", [])] for x in (td / "o.jsonl").read_text().splitlines()]
            self.assertEqual(sorted(calls), [[("train", {})], [("wait", {"ticks": 20})]])
            st = vl.select(argparse.Namespace(batch=str(td / "b.json"), ratings=str(td / "r.json"),
                                              inp=str(td / "x.jsonl"), min_opp_elo=5000.0, out=str(td / "o.jsonl"),
                                              cap_per_variant=0, balance_factions=False, batch_tag="", seed=0))
            self.assertEqual(st.get("kept", 0), 0)
            self.assertEqual(st["weak_opponent"], 2)   # both won rows of the recorded seat
            many = [row("g00000__hs__s1", 0, True, ["train"]) for _ in range(5)] + [row("g00001__sh__s2", 1, True, ["build"]) for _ in range(2)]
            for i, r in enumerate(many):
                r["prompt"][1]["content"] = f"u{i}"          # distinct states (identical rows are dropped as duplicates)
            many.append(json.loads(json.dumps(many[0])))
            (td / "m.jsonl").write_text("".join(json.dumps(r) + "\n" for r in many))
            ns = dict(batch=str(td / "b.json"), ratings=str(td / "r.json"), inp=str(td / "m.jsonl"), min_opp_elo=0.0,
                      out=str(td / "o.jsonl"), batch_tag="", seed=0)
            st = vl.select(argparse.Namespace(**ns, cap_per_variant=3, balance_factions=False))
            self.assertEqual((st["kept"], st["duplicate"]), (3, 1))
            st = vl.select(argparse.Namespace(**ns, cap_per_variant=0, balance_factions=True))
            self.assertEqual((st["kept"], st["faction_balance_dropped"]), (4, 3))   # 2 hackers + 2 suits
            # selected rows carry their seats, so a second select (another league's batch, new ratings) still reads them
            ns2 = dict(ns, inp=str(td / "o.jsonl"), out=str(td / "o2.jsonl"))
            self.assertEqual(vl.select(argparse.Namespace(**ns2, cap_per_variant=0, balance_factions=False))["kept"], 4)


if __name__ == "__main__":
    unittest.main()
