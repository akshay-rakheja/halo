"""variant_league for ruleset v2: the archetype table, gen/diverse/evolve/rematch, maps, faction pins, the --voi games,
and rate/select keeping rulesets apart. The v1 outputs are pinned by hash (computed from the pre-v2 code)."""
import argparse
import collections
import hashlib
import json
import random
import tempfile
import unittest
from pathlib import Path

import helpers  # noqa: F401  (sets sys.path)
import run_batch
import variant_league as vl
from common import is_eval_seed

V2_SPEC_ARCHETYPES = {"rush", "timing", "boom", "turtle", "tech_swarm", "tech_overclock", "tech_fortress",
                      "tech_drone_wing", "masts", "harass", "adaptive", "wild"}
DOCTRINES = {"hackers": {"auto", "none", "swarm", "overclock"}, "suits": {"auto", "none", "fortress", "drone_wing"}}


def gen_args(**kw):
    a = dict(variants=20, games=50, paced_frac=0.5, seed=3, seed_start=899990, max_ticks=36000, batch_id="lg", out="lg.json",
             anchor_frac=0.0, parent_batch="", parent_ratings="", keep=15, opp_top=15, prefix="w", fresh=0, paced_every="", diverse=False, candidates=50,
             rematch=False, rematch_up=50.0, rematch_width=200.0)
    a.update(kw)
    return argparse.Namespace(**a)


def v2_args(**kw):
    a = dict(ruleset="v2", maps="", voi=False, voi_twins=8, voi_adaptive_twins=3, voi_opps=4, voi_games=3,
             voi_adaptive_games=20, variants=24)
    a.update(kw)
    return gen_args(**a)


def h(obj):
    return hashlib.sha256(json.dumps(obj, sort_keys=True).encode()).hexdigest()


def by_name(b):
    return {v["name"]: v for v in b["variants"]}


class V1PinnedTest(unittest.TestCase):
    def test_v1_gen_is_unchanged(self):
        # hashes of the pre-v2 variant_league (cb1f526) for the same arguments
        self.assertEqual(h(vl.gen(gen_args())), "094e9db6c962b5dafad6b57722f5b835b1467722d4cdba666dd121fc7e4c1743")
        self.assertEqual(h(vl.gen(gen_args(diverse=True, variants=12, anchor_frac=0.3))),
                         "4d5bdef64019ae33c3e15c87a7eb73b8f031569096405f7d0a2e408eaa004a26")
        self.assertEqual(h(vl.gen(gen_args(paced_every="90,110", anchor_frac=0.5))),
                         "7c3577df96c29f73de35dafa8175c78e1b6ca73dec758b1dda9e4fe83e60ad14")
        # the new options at their defaults change nothing
        self.assertEqual(vl.gen(gen_args(ruleset="v1", maps="", voi=False)), vl.gen(gen_args()))

    def test_maps_is_v2_only(self):
        with self.assertRaises(SystemExit):
            vl.gen(gen_args(maps="canal_cross"))


class V2TableTest(unittest.TestCase):
    def test_archetypes_cover_the_spec(self):
        self.assertEqual(set(vl.V2_ARCHETYPES), V2_SPEC_ARCHETYPES)
        for arch, spec in vl.V2_ARCHETYPES.items():
            self.assertEqual(set(spec) - set(vl.V2_COMMON), set(), f"{arch}: knob not in V2_COMMON (typo?)")
        for arch, fac in vl.V2_PINNED.items():
            self.assertIn(arch, vl.V2_ARCHETYPES)
            self.assertEqual(vl.V2_ARCHETYPES[arch][fac]["doctrine"], arch[len("tech_"):])
        self.assertEqual({vl.V2_ARCHETYPES[a][f]["doctrine"] for a, f in vl.V2_PINNED.items()},
                         {"swarm", "overclock", "fortress", "drone_wing"})

    def test_draws_are_legal(self):
        rng = random.Random(1)
        for arch in sorted(vl.V2_ARCHETYPES):
            for _ in range(30):
                t = vl._v2_tune(rng, arch)
                for f in ("hackers", "suits"):
                    if f in t:
                        self.assertLessEqual(set(t[f].values()), DOCTRINES[f], (arch, t[f]))
                if arch in vl.V2_PINNED:
                    self.assertEqual({k for k in ("hackers", "suits") if k in t}, {vl.V2_PINNED[arch]})
                self.assertTrue(any(w > 0 for w in t["comp"].values()))
                for k in vl.V2_MIN1:
                    self.assertGreaterEqual(t[k], 1)
                self.assertTrue(t["adaptive"] if arch == "adaptive" else not t["adaptive"])
                enc = vl.encode_v2(t)
                self.assertTrue(all(0.0 <= x <= 1.0 for x in enc))
                self.assertEqual(len(enc), len(vl.encode_v2({})))

    def test_mutate_keeps_shape_and_pins(self):
        rng = random.Random(2)
        v = vl.sample_v2(rng, 0, True, "tech_fortress")
        v["tune"]["comp"] = {k: 0 for k in v["tune"]["comp"]}
        v["tune"]["workers"] = 1
        for i in range(40):
            c = vl.mutate_v2(rng, v, f"w{i:03d}-tech_fortress-p")
            self.assertEqual(set(c["tune"]), set(v["tune"]))
            self.assertEqual((c["faction"], c["parent"], c["archetype"]), ("suits", v["name"], "tech_fortress"))
            self.assertNotIn("hackers", c["tune"])
            self.assertEqual(c["tune"]["suits"], {"doctrine": "fortress"})
            self.assertGreaterEqual(c["tune"]["workers"], 1)
            self.assertTrue(any(w > 0 for w in c["tune"]["comp"].values()))
        never = vl.sample_v2(rng, 1, True, "rush")
        self.assertEqual(never["tune"]["expand_at"], -1)
        kids = [vl.mutate_v2(random.Random(s), never, "x")["tune"]["expand_at"] for s in range(200)]
        self.assertGreater(kids.count(-1), 120)                      # "never" mostly stays never
        self.assertTrue(all(k == -1 or k >= 0 for k in kids))
        self.assertTrue(any(k >= 0 for k in kids))


class V2GenTest(unittest.TestCase):
    def test_gen(self):
        b = vl.gen(v2_args())
        self.assertEqual(b["base_config"], {"ruleset": "v2", "max_ticks": 36000, "time_mode": "fast", "trace_lean": True})
        vs = by_name(b)
        paced = [v for v in b["variants"] if v["paced"]]
        fast = [v for v in b["variants"] if not v["paced"] and v["archetype"] != "anchor"]
        self.assertEqual({v["archetype"] for v in paced}, V2_SPEC_ARCHETYPES)   # 12 paced: one per archetype
        self.assertEqual({v["archetype"] for v in fast}, V2_SPEC_ARCHETYPES)
        self.assertEqual({v["name"] for v in b["variants"] if v["archetype"] == "anchor"}, {"easy", "normal", "hard"})
        pool = vl.v2_map_pool()
        self.assertEqual(pool, ["district_two", "canal_cross", "long_haul"])
        seeds = [p["seeds"][0] for p in b["pairings"]]
        self.assertEqual(len(set(seeds)), 50)
        self.assertFalse(any(is_eval_seed(s) for s in seeds))
        for p in b["pairings"]:
            s = p["seeds"][0]
            self.assertEqual(p["config"], {"map": pool[s % 3]})
            self.assertTrue(any(vs[n]["paced"] for n in p["v"]))
            for i, side in enumerate(("p0", "p1")):
                v = vs[p["v"][i]]
                c = p[side]
                self.assertEqual(c["variant"], v["name"])
                if v["archetype"] == "anchor":
                    self.assertEqual(c, {"type": "scripted", "level": v["name"], "variant": v["name"]})
                else:
                    self.assertEqual(c["tune"], v["tune"])
                self.assertEqual("record_prompt" in c, v["paced"])
                if v["paced"]:
                    self.assertEqual(c["record_prompt"], {**vl.RULES_PROMPT, "ruleset": "v2"})
                if v.get("faction"):
                    self.assertEqual(p["factions"][0][i], v["faction"])
        jobs = run_batch.expand_jobs(b, Path("/tmp/x"))
        self.assertEqual(len(jobs), 50)
        self.assertEqual({j["config"]["ruleset"] for j in jobs}, {"v2"})
        self.assertEqual({j["config"]["map"] for j in jobs}, set(pool))
        self.assertEqual(vl.gen(v2_args()), b)                       # deterministic for a seed

    def test_maps_option(self):
        b = vl.gen(v2_args(maps="canal_cross"))
        self.assertEqual({p["config"]["map"] for p in b["pairings"]}, {"canal_cross"})
        b = vl.gen(v2_args(maps="pool"))
        self.assertEqual(b["base_config"]["map"], "pool")
        self.assertFalse(any("config" in p for p in b["pairings"]))
        self.assertEqual({j["config"]["map"] for j in run_batch.expand_jobs(b, Path("/tmp/x"))}, {"pool"})

    def test_diverse(self):
        b = vl.gen(v2_args(diverse=True, candidates=8))
        paced = [v for v in b["variants"] if v["paced"]]
        self.assertEqual(len(paced), 24)
        self.assertEqual(collections.Counter(v["archetype"] for v in paced), {a: 2 for a in V2_SPEC_ARCHETYPES})
        self.assertEqual(len({v["name"] for v in b["variants"]}), len(b["variants"]))

    def test_balanced(self):
        """--balanced: equal focus games per recording variant, each focus variant's sides and maps evenly covered,
        opponents spread over the archetypes, the anchor share, training seeds, and the default draws unchanged."""
        self.assertEqual(h(vl.gen(v2_args(diverse=True, candidates=8, games=60, anchor_frac=0.15))),
                         h(vl.gen(v2_args(diverse=True, candidates=8, games=60, anchor_frac=0.15, balanced=False))))
        b = vl.gen(v2_args(diverse=True, candidates=8, games=24 * 12, anchor_frac=0.15, balanced=True))
        V = by_name(b)
        focus = collections.Counter(p["focus"] for p in b["pairings"])
        self.assertEqual(set(focus.values()), {12})
        side, maps, opp_arch, anchors = (collections.defaultdict(collections.Counter) for _ in range(4))
        for p in b["pairings"]:
            x = p["focus"]
            me = p["v"].index(x)
            side[x][p["factions"][0][me]] += 1
            maps[x][p["config"]["map"]] += 1
            y = V[p["v"][1 - me]]
            (anchors if y["archetype"] == "anchor" else opp_arch)[x][y["name"] if y["archetype"] == "anchor" else y["archetype"]] += 1
            self.assertNotEqual(p["v"][0], p["v"][1])
            self.assertFalse(vl.is_eval_seed(p["seeds"][0]))
        pool = vl.v2_map_pool()
        for x, v in V.items():
            if not v.get("paced"):
                continue
            self.assertEqual(set(maps[x].values()), {12 // len(pool)}, (x, maps[x]))
            if v.get("faction"):
                self.assertEqual(dict(side[x]), {v["faction"]: 12})
            else:
                self.assertEqual(dict(side[x]), {"hackers": 6, "suits": 6})
            self.assertEqual(sum(anchors[x].values()), 12 // 7)   # round(1 / 0.15) = 7: the 7th focus game
            self.assertEqual(max(opp_arch[x].values()), 1)        # 10 non-anchor games over 12 archetypes: no repeat
        seats = [i for i in range(len(b["pairings"])) if b["pairings"][i]["v"][0] == b["pairings"][i]["focus"]]
        self.assertEqual(len(seats), len(b["pairings"]) // 2)

    def test_evolve_and_rematch(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            parent = vl.gen(v2_args())
            (td / "p.json").write_text(json.dumps(parent))
            rated = [{"variant": v["name"], "elo": 1100.0 - i, "wins": 3, "losses": 1, "draws": 0,
                      "archetype": v["archetype"], "paced": v["paced"]} for i, v in enumerate(parent["variants"])]
            (td / "r.json").write_text(json.dumps({"ruleset": "v2", "games": 50, "ratings": rated}))
            (td / "r1.json").write_text(json.dumps({"games": 50, "ratings": rated}))
            kw = dict(parent_batch=str(td / "p.json"), parent_ratings=str(td / "r.json"), keep=4, opp_top=3,
                      prefix="w", fresh=2, variants=20)
            b = vl.gen(v2_args(**kw))
            self.assertEqual(b["base_config"]["ruleset"], "v2")
            paced = [v for v in b["variants"] if v["paced"]]
            self.assertEqual(len(paced), 10)
            kids = [v for v in paced if "parent" in v]
            self.assertEqual(len(kids), 4)
            for k in kids:
                pv = by_name(parent)[k["parent"]]
                self.assertEqual((k["archetype"], k.get("faction")), (pv["archetype"], pv.get("faction")))
            vs = by_name(b)
            for p in b["pairings"]:
                for i in (0, 1):
                    if vs[p["v"][i]].get("faction"):
                        self.assertEqual(p["factions"][0][i], vs[p["v"][i]]["faction"])
            with self.assertRaises(SystemExit):                     # v1 ratings for a v2 league
                vl.gen(v2_args(**dict(kw, parent_ratings=str(td / "r1.json"))))
            with self.assertRaises(SystemExit):                     # a v1 league from a v2 parent
                vl.gen(gen_args(**kw))
            rm = vl.gen(v2_args(rematch=True, parent_batch=str(td / "p.json"), parent_ratings=str(td / "r.json"),
                                anchor_frac=0.3))
            self.assertEqual(rm["variants"], parent["variants"])
            self.assertEqual(rm["base_config"], parent["base_config"])
            self.assertEqual(len(rm["pairings"]), 50)
            with self.assertRaises(SystemExit):
                vl.gen(gen_args(rematch=True, parent_batch=str(td / "p.json"), parent_ratings=str(td / "r1.json")))


class VoiTest(unittest.TestCase):
    def setUp(self):
        self.b = vl.gen(v2_args(voi=True, voi_twins=4, voi_adaptive_twins=1, voi_opps=2, voi_games=2,
                                voi_adaptive_games=3))
        self.vs = by_name(self.b)

    def test_league_part_is_unchanged(self):
        plain = vl.gen(v2_args())
        n = len(plain["pairings"])
        self.assertEqual(self.b["pairings"][:n], plain["pairings"])
        self.assertTrue(all("voi" in p for p in self.b["pairings"][n:]))

    def test_twins(self):
        voi = [p for p in self.b["pairings"] if p.get("voi", {}).get("kind") in ("fog", "omni")]
        self.assertEqual(len(voi), 5 * 4 * 2 * 2)                   # 5 twins x (normal, hard + 2) x 2 seeds x fog/omni
        pairs = collections.defaultdict(dict)
        for p in voi:
            pairs[p["voi"]["pair"]][p["voi"]["kind"]] = p
        twins = set()
        for k, d in pairs.items():
            f, o = d["fog"], d["omni"]
            self.assertEqual((f["seeds"], f["factions"], f.get("config")), (o["seeds"], o["factions"], o.get("config")))
            t = f["voi"]["twin"]
            twins.add(t)
            i = f["v"].index(t)
            self.assertEqual(o["v"][i], t + vl.OMNI_SUFFIX)
            self.assertEqual(o["v"][1 - i], f["v"][1 - i])
            self.assertEqual(o[f"p{i}"], dict(f[f"p{i}"], omniscient=True))
            self.assertEqual(o[f"p{1 - i}"], f[f"p{1 - i}"])
            self.assertNotIn("omniscient", f[f"p{i}"])
            for side in ("p0", "p1"):
                self.assertNotIn("record_prompt", f[side])
                self.assertNotIn("record_prompt", o[side])
        archs = [self.vs[t]["archetype"] for t in twins]
        self.assertEqual(archs.count("adaptive"), 1)
        self.assertEqual(len(set(archs)), 5)                        # spread over archetypes
        self.assertEqual(vl.omniscient_pairings(self.b), {p["name"] for p in voi if p["voi"]["kind"] == "omni"})
        jobs = run_batch.expand_jobs(self.b, Path("/tmp/x"))
        self.assertTrue(any(lab.endswith("+omni") for j in jobs for lab in j["labels"]))

    def test_adaptive_sweep_and_seeds(self):
        ad = [p for p in self.b["pairings"] if p.get("voi", {}).get("kind") == "adaptive"]
        fixed = {v["archetype"] for v in self.b["variants"]} - {"anchor", "adaptive"}
        self.assertEqual(collections.Counter(p["voi"]["vs"] for p in ad), {a: 3 for a in fixed})
        for p in ad:
            archs = sorted(self.vs[n]["archetype"] for n in p["v"])
            self.assertIn("adaptive", archs)
            self.assertIn(p["voi"]["vs"], archs)
            self.assertFalse(any("record_prompt" in p[s] for s in ("p0", "p1")))
        league = [p["seeds"][0] for p in self.b["pairings"] if "voi" not in p]
        voi = [p["seeds"][0] for p in self.b["pairings"] if p.get("voi", {}).get("kind") != "omni" and "voi" in p]
        self.assertEqual(len(set(voi)), len(voi))
        self.assertGreater(min(voi), max(league))
        self.assertFalse(any(is_eval_seed(s) for s in voi))

    def test_v1_voi(self):
        b = vl.gen(gen_args(voi=True, voi_twins=2, voi_adaptive_twins=1, voi_opps=1, voi_games=1, voi_adaptive_games=2))
        kinds = collections.Counter(p.get("voi", {}).get("kind") for p in b["pairings"])
        self.assertEqual((kinds["fog"], kinds["omni"], kinds["adaptive"]), (2 * 3, 2 * 3, 0))   # no adaptive in v1
        self.assertEqual(b["base_config"]["map"], "res://data/maps/district_one.json")


class V2RateSelectTest(unittest.TestCase):
    def test_rate_skips_omniscient_and_never_mixes(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            batch = {"base_config": {"ruleset": "v2"},
                     "variants": [{"name": "p", "paced": True, "archetype": "rush", "tune": {"every": 100}},
                                  {"name": "normal", "paced": False, "archetype": "anchor", "tune": {}}],
                     "pairings": [{"name": "g00000", "v": ["p", "normal"], "p0": {}, "p1": {}},
                                  {"name": "voi_f00000", "v": ["p", "normal"], "p0": {}, "p1": {}},
                                  {"name": "voi_o00000", "v": ["p+omni", "normal"], "p0": {"omniscient": True}, "p1": {}}]}
            (td / "b.json").write_text(json.dumps(batch))
            (td / "manifest.json").write_text(json.dumps({"matches": [
                {"pairing": "g00000", "status": "ok", "summary": {"winner": 0}},
                {"pairing": "voi_f00000", "status": "ok", "summary": {"winner": 1}},
                {"pairing": "voi_o00000", "status": "ok", "summary": {"winner": 0}},
                {"pairing": "probe", "status": "ok", "labels": ["scripted:hard+omni", "scripted:normal"],
                 "summary": {"winner": 0}}]}))
            res = vl.rate(argparse.Namespace(pairs=[str(td / "b.json"), str(td)]))
            self.assertEqual((res["ruleset"], res["games"]), ("v2", 2))
            self.assertNotIn("p+omni", {r["variant"] for r in res["ratings"]})
            v1 = dict(batch, base_config={})
            (td / "b1.json").write_text(json.dumps(v1))
            self.assertNotIn("ruleset", vl.rate(argparse.Namespace(pairs=[str(td / "b1.json"), str(td)])))
            with self.assertRaises(SystemExit):
                vl.rate(argparse.Namespace(pairs=[str(td / "b.json"), str(td), str(td / "b1.json"), str(td)]))

    def test_select_keeps_one_ruleset(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            batch = {"base_config": {"ruleset": "v2"},
                     "variants": [{"name": "p", "paced": True, "archetype": "rush", "tune": {"every": 100}},
                                  {"name": "normal", "paced": False, "archetype": "anchor", "tune": {}}],
                     "pairings": [{"name": "g00000", "v": ["p", "normal"]},
                                  {"name": "voi_f00000", "v": ["p", "normal"], "voi": {"kind": "fog", "twin": "p"}}]}
            (td / "b.json").write_text(json.dumps(batch))
            ratings = {"ruleset": "v2", "games": 1, "ratings": [{"variant": "p", "elo": 1000.0}, {"variant": "normal", "elo": 1000.0}]}
            (td / "r.json").write_text(json.dumps(ratings))
            (td / "r1.json").write_text(json.dumps({k: v for k, v in ratings.items() if k != "ruleset"}))

            def row(i, mid="g00000__hs__s1", **md):
                return {"prompt": [{"role": "system", "content": "s"}, {"role": "user", "content": f"u{i}"},
                                   {"role": "assistant", "content": "", "tool_calls": [
                                       {"type": "function", "function": {"name": "research", "arguments": {}}}]}],
                        "metadata": {"match_id": mid, "player": 0, "won": True, "faction": "hackers", **md}}
            rows = [row(0, ruleset="v2", map="canal_cross"), row(1, ruleset="v2", map="long_haul"), row(2),
                    row(3, "voi_f00000__hs__s9", ruleset="v2")]   # a paced twin in a --voi game: no recorded prompt
            (td / "x.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
            ns = dict(batch=str(td / "b.json"), ratings=str(td / "r.json"), inp=str(td / "x.jsonl"), min_opp_elo=0.0,
                      out=str(td / "o.jsonl"), cap_per_variant=0, balance_factions=False, batch_tag="", seed=0)
            st = vl.select(argparse.Namespace(**ns))
            self.assertEqual((st["kept"], st["other_ruleset"], st["voi_game"]), (2, 1, 1))
            out = [json.loads(x)["metadata"] for x in (td / "o.jsonl").read_text().splitlines()]
            self.assertEqual({m["ruleset"] for m in out}, {"v2"})
            self.assertEqual({(m["variant"], m["archetype"], m["opponent"], m["opponent_archetype"], m["every"]) for m in out},
                             {("p", "rush", "normal", "anchor", 100)})
            with self.assertRaises(SystemExit):                     # v1 ratings with a v2 batch
                vl.select(argparse.Namespace(**dict(ns, ratings=str(td / "r1.json"))))

    def test_unlisted_ids(self):
        state = ("You play the HACKERS.\nYour recent notes: t100: did: attack | PLAN: hijack enemy worker 9.\nSTATE\n"
                 "Your hq: id 1 at (10,10), hp 2000/2000, queue 0.\n"
                 "Your buildings: barracks 54 at (14,6) queue 2.\n"
                 "Your infantry: 3 [ids 63,70,73] around (24,10); hijack ready: 63,70.\n"
                 "Visible enemies: 18 infantry [ids 101,107,...] near (72,63).\n"
                 "Brass nodes at hq 1: 15 at (5,5) 451 left (+6 more).\n"
                 "Recent events: infantry 160 ready at barracks 54.\n")

        def row(*calls):
            return {"prompt": [{"role": "system", "content": "s"}, {"role": "user", "content": state},
                               {"role": "assistant", "content": "PLAN: x"},
                               {"role": "assistant", "content": "", "tool_calls": [
                                   {"type": "function", "function": {"name": n, "arguments": a}} for n, a in calls]}]}
        ok = row(("attack", {"units": [63, 70, 160], "target": 107}), ("gather", {"units": [73], "node": 15}),
                 ("train", {"building": 54, "count": 1, "unit": "infantry"}), ("set_rally", {"building": 1, "node": 15}),
                 ("build", {"unit": 63, "building": "turret", "x": 44, "y": 56}))
        self.assertEqual(vl._unlisted_ids(ok), [])
        # an enemy past the cut list, a node in "(+6 more)", an id only in the notes, a string-encoded call
        bad = row(("attack", {"units": [63], "target": 150}), ("gather", {"units": [73], "node": 45}),
                  ("use_ability", {"unit": 63, "target": 9}), ("move", '{"units": [70, 999], "x": 5, "y": 5}'))
        self.assertEqual(vl._unlisted_ids(bad), [150, 45, 9, 999])


if __name__ == "__main__":
    unittest.main()
