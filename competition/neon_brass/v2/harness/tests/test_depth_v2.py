"""depth_report's ruleset v2 additions: end reasons, minutes per map, value of information, ruleset handling."""
import json
import tempfile
import unittest
from pathlib import Path

import helpers  # noqa: F401  (sets sys.path)
import depth_report as dr


def g(a, b, winner, ticks=6000, **extra):
    return {"names": [a, b], "groups": [a, b], "factions": ["hackers", "suits"], "winner": winner, "ticks": ticks, **extra}


def series(a, b, wa, wb, **extra):
    return [g(a, b, 0, **extra)] * wa + [g(a, b, 1, **extra)] * wb


OLD_KEYS = ("games", "min_games", "median_minutes", "suits_win_share", "nash_support", "nash_gap",
            "anchor_share_with_anchors", "nash_gap_with_anchors", "best_vs_field", "uncountered", "groups", "matrix")


class DepthV2Test(unittest.TestCase):
    def test_end_reasons_and_maps(self):
        games = [g("rush", "boom", 0, 2400, map="canal_cross", end_reason="hq"),
                 g("rush", "boom", 1, 3600, map="canal_cross", end_reason="mast"),
                 g("rush", "boom", 0, 12000, map="long_haul", end_reason="hq"),
                 g("rush", "boom", 2, 36000, map="long_haul", end_reason="tick_cap")]
        r = dr.report(games, min_games=1, ruleset="v2")
        self.assertEqual(r["ruleset"], "v2")
        self.assertEqual(r["end_reasons"], {"games": 4, "share": {"hq": 0.5, "elimination": 0.0, "mast": 0.25,
                                                                  "tick_cap": 0.25}})
        self.assertEqual(r["minutes_by_map"], {"canal_cross": {"games": 2, "median_minutes": 2.5},
                                               "long_haul": {"games": 2, "median_minutes": 20.0}})
        r1 = dr.report(series("rush", "boom", 3, 1))            # old-style game dicts: nothing recorded
        self.assertEqual((r1["ruleset"], r1["end_reasons"], r1["minutes_by_map"]), ("v1", None, None))
        self.assertEqual(r1["voi"], {"adaptive": None, "omniscient": None})

    def test_omniscient_games_only_feed_the_gap(self):
        base = series("rush", "boom", 30, 10) + series("boom", "turtle", 30, 10) + series("turtle", "rush", 30, 10)
        omni = [g("rush", "boom", 1, omni=True)] * 50
        a, b = dr.report(base), dr.report(base + omni)
        for k in OLD_KEYS:
            self.assertEqual(a[k], b[k], k)
        self.assertEqual((a["omniscient_games"], b["omniscient_games"]), (0, 50))

    def test_adaptive_edge(self):
        # adaptive: rush 70%, boom 60%, turtle 50% -> 60%. Fixed vs the other fixed: rush (65+55)/2 = 60%,
        # boom (35+50)/2, turtle (45+50)/2 -> best fixed rush 60%, edge 0
        games = (series("adaptive", "rush", 14, 6) + series("adaptive", "boom", 12, 8) + series("adaptive", "turtle", 10, 10)
                 + series("rush", "boom", 13, 7) + series("rush", "turtle", 11, 9) + series("boom", "turtle", 10, 10)
                 + series("hard", "rush", 20, 0))               # anchors are left out of both sides
        ad = dr.report(games, min_games=20)["voi"]["adaptive"]
        self.assertEqual(ad["vs_fixed"], 0.6)
        self.assertEqual(ad["fixed_covered"], 3)
        self.assertEqual(ad["best_fixed"], {"group": "rush", "vs_fixed": 0.6, "covered": 2})
        self.assertEqual(ad["edge"], 0.0)
        self.assertEqual(ad["by_archetype"], {"boom": 0.6, "rush": 0.7, "turtle": 0.5})
        games += series("adaptive", "rush", 20, 0)            # now 34/40 vs rush: mean (0.85 + 0.6 + 0.5) / 3 = 0.65
        ad = dr.report(games, min_games=20)["voi"]["adaptive"]
        self.assertEqual(ad["edge"], 0.05)
        thin = dr.report(games, min_games=100)["voi"]["adaptive"]   # every pair under min_games
        self.assertEqual((thin["vs_fixed"], thin["best_fixed"], thin["edge"]), (None, None, None))

    def test_omniscient_gap(self):
        def pair(k, twin_group, seat, fog_w, omni_w):
            names = ["t", "normal"] if seat == 0 else ["normal", "t"]
            groups = [twin_group, "normal"] if seat == 0 else ["normal", twin_group]
            mk = lambda kind, w: {"names": names, "groups": groups, "factions": ["hackers", "suits"], "winner": w,
                                  "ticks": 6000, "voi": {"kind": kind, "twin": "t", "seat": seat, "pair": f"0:{k}"},
                                  **({"omni": True} if kind == "omni" else {})}
            return [mk("fog", fog_w), mk("omni", omni_w)]
        games = (pair(0, "rush", 0, 1, 0)        # twin lost fogged, won omniscient: +1
                 + pair(1, "rush", 1, 1, 1)      # seat 1 won both: 0
                 + pair(2, "adaptive", 0, 2, 0)  # draw then win: +0.5
                 + pair(3, "boom", 1, 0, 1)[:1])  # omni game missing: not counted
        om = dr.report(games)["voi"]["omniscient"]
        self.assertEqual((om["pairs"], om["gap"]), (3, 0.5))
        self.assertEqual(om["fixed"], {"pairs": 2, "gap": 0.5, "fog": 0.5, "omni": 1.0})
        self.assertEqual(om["adaptive"], {"pairs": 1, "gap": 0.5, "fog": 0.5, "omni": 1.0})
        self.assertEqual(set(om["by_group"]), {"rush", "adaptive"})


class DepthLoadV2Test(unittest.TestCase):
    def setUp(self):
        self.d = Path(tempfile.mkdtemp())

    def write(self, name, batch, matches):
        (self.d / f"{name}.json").write_text(json.dumps(batch))
        (self.d / name).mkdir()
        (self.d / name / "manifest.json").write_text(json.dumps({"matches": matches}))
        return [str(self.d / f"{name}.json"), str(self.d / name)]

    def test_load_v2_batch(self):
        batch = {"base_config": {"ruleset": "v2", "map": "pool"},
                 "variants": [{"name": "z-rush", "archetype": "rush"}, {"name": "normal", "archetype": "anchor"}],
                 "pairings": [{"name": "g0", "v": ["z-rush", "normal"]},
                              {"name": "g1", "v": ["normal", "z-rush"], "config": {"map": "canal_cross"}},
                              {"name": "voi_f00000", "v": ["normal", "z-rush"], "p0": {}, "p1": {},
                               "voi": {"kind": "fog", "twin": "z-rush", "opp": "normal", "pair": 0}},
                              {"name": "voi_o00000", "v": ["normal", "z-rush+omni"], "p0": {}, "p1": {"omniscient": True},
                               "voi": {"kind": "omni", "twin": "z-rush", "opp": "normal", "pair": 0}}]}
        ok = {"status": "ok", "factions": ["hackers", "suits"]}
        pairs = self.write("b", batch, [
            dict(ok, pairing="g0", seed=4, summary={"winner": 0, "ticks": 2400, "map": "long_haul", "end_reason": "hq"}),
            dict(ok, pairing="g1", seed=5, summary={"winner": 1, "ticks": 2400}),
            dict(ok, pairing="voi_f00000", seed=7, summary={"winner": 0, "ticks": 2400, "end_reason": "mast"}),
            dict(ok, pairing="voi_o00000", seed=7, summary={"winner": 1, "ticks": 2400, "end_reason": "hq"})])
        games, rs = dr.load_games_ex(pairs)
        self.assertEqual(rs, "v2")
        self.assertEqual([x["map"] for x in games], ["long_haul", "canal_cross", "canal_cross", "canal_cross"])
        self.assertEqual(games[0]["end_reason"], "hq")
        self.assertNotIn("end_reason", games[1])
        omni = games[3]
        self.assertTrue(omni["omni"])
        self.assertEqual(omni["groups"], ["normal", "rush"])
        self.assertEqual((omni["voi"]["seat"], omni["voi"]["pair"]), (1, "0:0"))
        self.assertEqual(games[2]["voi"]["seat"], 1)
        self.assertEqual(len(dr.load_games(pairs)), 3)         # the old projection: fogged games, old keys
        self.assertEqual(set(dr.load_games(pairs)[0]), set(dr.GAME_KEYS))
        r = dr.report(games, min_games=1, ruleset=rs)
        self.assertEqual(r["voi"]["omniscient"]["gap"], 1.0)  # lost fogged (winner 0 = normal), won omniscient
        self.assertEqual(r["end_reasons"]["games"], 2)

    def test_v1_default_map_and_mixing(self):
        v1 = self.write("a", {"variants": [{"name": "z", "archetype": "rush"}], "pairings": [{"name": "g0", "v": ["z", "normal"]}]},
                        [{"status": "ok", "pairing": "g0", "factions": ["hackers", "suits"], "summary": {"winner": 0, "ticks": 1}}])
        games, rs = dr.load_games_ex(v1)
        self.assertEqual((rs, games[0]["map"]), ("v1", "district_one"))
        v2 = self.write("b", {"base_config": {"ruleset": "v2"}, "variants": [], "pairings": [{"name": "g0", "v": ["normal", "hard"]}]},
                        [{"status": "ok", "pairing": "g0", "factions": ["hackers", "suits"], "summary": {"winner": 0, "ticks": 1}}])
        self.assertEqual(dr.load_games_ex(v2)[0][0]["map"], "district_two")   # rules.default_map
        with self.assertRaises(SystemExit):
            dr.load_games_ex(v1 + v2)


if __name__ == "__main__":
    unittest.main()
