import json
import tempfile
import unittest
from pathlib import Path

import helpers  # noqa: F401  (sets sys.path)
import depth_report as dr


def games(pairs):
    """[(group_a, group_b, a_wins, b_wins)] -> game dicts (archetype names stand in for variants)."""
    out = []
    for a, b, wa, wb in pairs:
        for w, k in ((0, wa), (1, wb)):
            out += [{"names": [a, b], "groups": [a, b], "factions": ["hackers", "suits"], "winner": w, "ticks": 6000}] * k
    return out


class DepthReportTest(unittest.TestCase):
    def test_rock_paper_scissors_is_deep(self):
        r = dr.report(games([("rush", "boom", 30, 10), ("boom", "turtle", 30, 10), ("turtle", "rush", 30, 10)]))
        self.assertEqual(sorted(r["nash_support"]), ["boom", "rush", "turtle"])
        for g in r["groups"]:
            self.assertAlmostEqual(g["nash"], 1 / 3, places=1)
            self.assertEqual(g["counter_rate"], 0.75)
        self.assertEqual(r["uncountered"], [])
        self.assertLess(r["nash_gap"], 0.01)

    def test_dominant_strategy_is_shallow(self):
        r = dr.report(games([("rush", "boom", 35, 5), ("rush", "turtle", 30, 10), ("boom", "turtle", 20, 20)]))
        self.assertEqual(r["nash_support"], ["rush"])
        self.assertEqual(r["best_vs_field"]["group"], "rush")
        self.assertIn("rush", r["uncountered"])

    def test_counter_pick_value(self):
        # rock-paper-scissors at 75%: knowing the opponent's draw and countering wins 75%, +25 points over even
        r = dr.report(games([("rush", "boom", 30, 10), ("boom", "turtle", 30, 10), ("turtle", "rush", 30, 10)]))
        self.assertAlmostEqual(r["counter_pick"]["value"], 0.25, places=2)
        self.assertEqual(r["counter_pick"]["picks"]["boom"], ["rush", 0.75])
        # a dominant strategy has no counter: the equilibrium is pure rush and its best counter wins 25%
        r = dr.report(games([("rush", "boom", 30, 10), ("rush", "turtle", 30, 10), ("boom", "turtle", 20, 20)]))
        self.assertAlmostEqual(r["counter_pick"]["value"], -0.25, places=2)

    def test_anchor_share(self):
        g = games([("rush", "boom", 20, 20), ("hard", "rush", 36, 4), ("hard", "boom", 38, 2)])
        r = dr.report(g, min_games=20)
        self.assertGreater(r["anchor_share_with_anchors"], 0.95)
        self.assertEqual(r["suits_win_share"], round(sum(x["winner"] == 1 for x in g) / len(g), 3))

    def test_thin_pairs_count_as_even(self):
        # tank's only pair has 3 games (< min_games): no measured counter, and it sits at 50% against everyone
        r = dr.report(games([("rush", "boom", 30, 10), ("rush", "tank", 2, 1)]), min_games=20)
        tank = next(g for g in r["groups"] if g["group"] == "tank")
        self.assertIsNone(tank["best_counter"])
        # rush is 75% vs boom; tank counts as even with both, so it shares the equilibrium with rush and boom drops out
        self.assertEqual(sorted(r["nash_support"]), ["rush", "tank"])
        self.assertIn("rush", r["uncountered"])

    def test_load_games_from_manifest(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            batch = {"variants": [{"name": "z1-rush", "archetype": "rush"}, {"name": "normal", "archetype": "anchor"}],
                     "pairings": [{"name": "g0", "v": ["z1-rush", "normal"]}]}
            (d / "b.json").write_text(json.dumps(batch))
            (d / "t").mkdir()
            man = {"matches": [{"pairing": "g0", "status": "ok", "factions": ["suits", "hackers"],
                                "summary": {"winner": 1, "ticks": 4800}},
                               {"pairing": "g0", "status": "failed", "summary": {}}]}
            (d / "t" / "manifest.json").write_text(json.dumps(man))
            got = dr.load_games([str(d / "b.json"), str(d / "t")])
        self.assertEqual(got, [{"names": ["z1-rush", "normal"], "groups": ["rush", "normal"],
                                "factions": ["suits", "hackers"], "winner": 1, "ticks": 4800}])


if __name__ == "__main__":
    unittest.main()
