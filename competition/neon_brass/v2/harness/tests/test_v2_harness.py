"""Ruleset v2 in the shared harness files: run_batch, common, tool_schema, validate_traces, halo_export.
Each test also pins the v1 behaviour next to it (no new keys, no new warnings)."""
import json
import tempfile
import unittest
from pathlib import Path

from helpers import decision, make_trace, write_rows

import halo_export
import run_batch
import tool_schema
import validate_traces as vt
from common import batch_ruleset, controller_label, has_omniscient_seat, trace_ruleset

V1_MAP = "res://data/maps/district_one.json"


def v2_trace(match_id="m2", cmds=None, end_reason="hq", omniscient=False, map_name="canal_cross"):
    rows = make_trace(match_id=match_id)
    rows[0].update(ruleset="v2", map_name=map_name)
    rows[0]["config"]["ruleset"] = "v2"
    if omniscient:
        rows[0]["controllers"][1]["omniscient"] = True
        rows[0]["omniscient"] = [False, True]
    if cmds is not None:
        rows[1]["commands"] = cmds
        rows[1]["results"] = [{"ok": True}] * len(cmds)
    if end_reason is not None:
        rows[-1]["end_reason"] = end_reason
    return rows


class CommonV2Test(unittest.TestCase):
    def test_rulesets(self):
        self.assertEqual(batch_ruleset({}), "v1")
        self.assertEqual(batch_ruleset({"base_config": {"ruleset": "v2"}}), "v2")
        self.assertEqual(trace_ruleset({"config": {}}), "v1")
        self.assertEqual(trace_ruleset({"config": {"ruleset": "v2"}}), "v2")
        self.assertEqual(trace_ruleset({"ruleset": "v2", "config": {}}), "v2")

    def test_omniscient(self):
        self.assertFalse(has_omniscient_seat({"controllers": [{"type": "scripted"}, {}]}))
        self.assertTrue(has_omniscient_seat({"omniscient": [False, True]}))
        self.assertTrue(has_omniscient_seat({"controllers": [{"type": "scripted", "omniscient": True}, {}]}))
        self.assertEqual(controller_label({"type": "scripted", "level": "hard"}), "scripted:hard")
        self.assertEqual(controller_label({"type": "scripted", "level": "hard", "omniscient": True}), "scripted:hard+omni")


class ToolSchemaV2Test(unittest.TestCase):
    def setUp(self):
        self.missing = Path(tempfile.mkdtemp()) / "none.json"   # forces the spec mirrors

    def test_v2_adds_research_and_enums(self):
        v1 = tool_schema.tool_names("v1", self.missing)
        v2 = tool_schema.tool_names("v2", self.missing)
        self.assertNotIn("research", v1)
        self.assertEqual(v2, v1 | {"research"})
        e = tool_schema.tool_enums("v2", self.missing)
        self.assertEqual(e["build.building"], {"barracks", "factory", "depot", "turret", "lab", "sensor"})
        self.assertEqual(e["train.unit"], {"worker", "infantry", "antiarmor", "tank", "siege", "drone"})
        self.assertEqual(e["research.tech"], {"weapons", "armor", "logistics", "mobility", "swarm", "overclock",
                                              "fortress", "drone_wing"})
        self.assertEqual(e["use_ability.ability"], {"hijack", "jam", "sweep"})
        names = [t["function"]["name"] for t in tool_schema.FALLBACK_TOOLS_V2]
        self.assertEqual(names.index("research"), names.index("use_ability") + 1)

    def test_v1_unchanged_and_bad_ruleset(self):
        self.assertIs(tool_schema.load_tools(self.missing), tool_schema.FALLBACK_TOOLS)
        self.assertEqual(tool_schema.tool_enums("v1", self.missing)["build.building"], {"barracks", "factory"})
        with self.assertRaises(ValueError):
            tool_schema.load_tools(None, "v3")

    def test_v2_prefers_the_game_export(self):
        p = self.missing.with_name("tools_v2.json")
        p.write_text(json.dumps([{"type": "function", "function": {"name": "research", "parameters": {}}}]))
        self.assertEqual(tool_schema.tool_names("v2", p), {"research"})


class RunBatchV2Test(unittest.TestCase):
    def test_base_config(self):
        self.assertEqual(run_batch.base_config({"base_config": {"max_ticks": 5}})["map"], V1_MAP)
        bc = run_batch.base_config({"base_config": {"ruleset": "v2", "max_ticks": 5}})
        self.assertNotIn("map", bc)                     # the sim's rules.default_map
        self.assertEqual(bc["ruleset"], "v2")
        self.assertEqual(run_batch.base_config({"base_config": {"ruleset": "v2", "map": "pool"}})["map"], "pool")
        # a pairing override can name a map for a v2 batch that names none
        self.assertEqual(run_batch.base_config({"base_config": {"ruleset": "v2"}}, {"map": "long_haul"})["map"], "long_haul")

    def test_pairing_config_override(self):
        batch = {"base_config": {"ruleset": "v2", "max_ticks": 9}, "pairings": [
            {"name": "a", "p0": {"type": "scripted"}, "p1": {"type": "scripted"}, "seeds": [5],
             "factions": [["hackers", "suits"]], "config": {"map": "canal_cross"}},
            {"name": "b", "p0": {"type": "scripted"}, "p1": {"type": "scripted", "omniscient": True}, "seeds": [6],
             "factions": [["hackers", "suits"]]}]}
        jobs = {j["pairing"]: j for j in run_batch.expand_jobs(batch, Path("/tmp/x"))}
        self.assertEqual(jobs["a"]["config"]["map"], "canal_cross")
        self.assertEqual(jobs["a"]["config"]["ruleset"], "v2")
        self.assertEqual(jobs["a"]["config"]["max_ticks"], 9)
        self.assertNotIn("map", jobs["b"]["config"])     # the override stays with its pairing
        self.assertEqual(jobs["b"]["labels"], ["scripted:normal", "scripted:normal+omni"])
        self.assertTrue(jobs["b"]["config"]["players"][1]["controller"]["omniscient"])

    def test_v1_jobs_unchanged(self):
        batch = {"base_config": {"max_ticks": 9}, "pairings": [
            {"name": "a", "p0": {"type": "scripted"}, "p1": {"type": "scripted"}, "seeds": [5], "factions": [["hackers", "suits"]]}]}
        cfg = run_batch.expand_jobs(batch, Path("/tmp/x"))[0]["config"]
        self.assertNotIn("ruleset", cfg)
        self.assertEqual(cfg["map"], V1_MAP)

    def test_aggregate_v2_tallies(self):
        def res(pairing, winner, ticks, **extra):
            return {"status": "ok", "pairing": pairing, "labels": ["scripted:a", "scripted:b"],
                    "factions": ["hackers", "suits"], "summary": {"winner": winner, "ticks": ticks, **extra}}
        old = run_batch.aggregate([res("a", 0, 1200), res("a", 1, 2400)])
        for k in ("rulesets", "end_reasons", "by_map"):
            self.assertNotIn(k, old)                    # summaries without them: stats as before
        st = run_batch.aggregate([res("a", 0, 1200, ruleset="v2", map="canal_cross", end_reason="hq"),
                                  res("a", 1, 3600, ruleset="v2", map="canal_cross", end_reason="mast"),
                                  res("a", 2, 36000, ruleset="v2", map="long_haul", end_reason="tick_cap")])
        self.assertEqual(st["rulesets"], ["v2"])
        self.assertEqual(st["end_reasons"], {"hq": 1, "mast": 1, "tick_cap": 1})
        self.assertEqual(st["by_map"]["canal_cross"], {"matches": 2, "avg_minutes": 2.0})
        txt = run_batch.format_stats(st)
        self.assertIn("end reasons hq 1, mast 1, tick_cap 1", txt)
        self.assertIn("map long_haul", txt)


class ValidateV2Test(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())

    def check(self, rows):
        return vt.validate_trace(write_rows(self.tmp / "t.jsonl", rows))

    def test_v2_tools_and_enums(self):
        cmds = [{"tool": "research", "building": 3, "tech": "swarm"}, {"tool": "build", "unit": 1, "building": "lab", "x": 1, "y": 1}]
        errs, warns, _ = self.check(v2_trace(cmds=cmds))
        self.assertEqual((errs, warns), ([], []))
        bad = [{"tool": "research", "building": 3, "tech": "warp"}, {"tool": "build", "unit": 1, "building": "castle", "x": 1, "y": 1}]
        errs, warns, _ = self.check(v2_trace(cmds=bad))
        self.assertEqual(errs, [])
        self.assertTrue(any("research.tech 'warp'" in w for w in warns))
        self.assertTrue(any("build.building 'castle'" in w for w in warns))

    def test_v1_unchanged(self):
        rows = make_trace()
        rows[1]["commands"] = [{"tool": "research", "building": 3, "tech": "swarm"},
                               {"tool": "build", "unit": 1, "building": "lab", "x": 1, "y": 1}]
        rows[1]["results"] = [{"ok": True}] * 2
        errs, warns, info = self.check(rows)
        self.assertEqual(errs, [])
        self.assertEqual(len(warns), 1)                 # research is unknown in v1; enums are not checked in v1
        self.assertIn("unknown tool 'research'", warns[0])
        self.assertNotIn("ruleset", info)

    def test_end_reason(self):
        for r in ("hq", "elimination", "mast", "tick_cap"):
            errs, warns, _ = self.check(v2_trace(end_reason=r))
            self.assertEqual((errs, warns), ([], []), r)
        errs, _, _ = self.check(v2_trace(end_reason="boredom"))
        self.assertTrue(any("end_reason" in e for e in errs))
        errs, warns, _ = self.check(v2_trace(end_reason=None))
        self.assertEqual(errs, [])
        self.assertTrue(any("no end_reason" in w for w in warns))
        errs, warns, _ = self.check(make_trace())       # v1 without end_reason: nothing to say
        self.assertEqual((errs, warns), ([], []))
        rows = make_trace()
        rows[-1]["end_reason"] = "hq"
        self.assertEqual(self.check(rows)[:2], ([], []))

    def test_unknown_ruleset(self):
        rows = v2_trace()
        rows[0]["ruleset"] = "v9"
        errs, _, _ = self.check(rows)
        self.assertTrue(any("unknown ruleset" in e for e in errs))


class ExportV2Test(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())

    def export(self, traces, extra=()):
        d = self.tmp / "tr"
        for name, rows in traces.items():
            write_rows(d / f"{name}.jsonl", rows)
        out = self.tmp / "out.jsonl"
        args = halo_export.make_parser().parse_args([str(d), "--out", str(out), "--format", "neutral", *extra])
        info = halo_export.export([str(d)], args)
        return info, [json.loads(x) for x in out.read_text().splitlines()]

    def test_v2_rows(self):
        cmds = [{"tool": "research", "building": 3, "tech": "swarm"}]
        info, rows = self.export({"a": v2_trace(cmds=cmds)})
        self.assertEqual(info["ruleset"], "v2")
        self.assertEqual(info["matches"], 1)
        self.assertEqual({r["metadata"]["ruleset"] for r in rows}, {"v2"})
        self.assertEqual({r["metadata"]["map"] for r in rows}, {"canal_cross"})
        self.assertIn("research", {t["function"]["name"] for t in rows[0]["tools"]})
        first = [r for r in rows if r["metadata"]["player"] == 0][0]
        self.assertEqual(first["messages"][2]["tool_calls"][0]["function"]["name"], "research")

    def test_v1_rows_unchanged(self):
        info, rows = self.export({"a": make_trace()})
        for k in ("ruleset", "other_ruleset_matches", "omniscient_matches"):
            self.assertNotIn(k, info)
        self.assertFalse(any("ruleset" in r["metadata"] or "map" in r["metadata"] for r in rows))
        self.assertNotIn("research", {t["function"]["name"] for t in rows[0]["tools"]})

    def test_never_mix_rulesets(self):
        with self.assertRaises(SystemExit):
            self.export({"a": make_trace(match_id="m1"), "b": v2_trace()})
        info, rows = self.export({"a": make_trace(match_id="m1"), "b": v2_trace()}, ["--ruleset", "v2"])
        self.assertEqual((info["matches"], info["other_ruleset_matches"]), (1, 1))
        self.assertEqual({r["metadata"]["match_id"] for r in rows}, {"m2"})
        info, rows = self.export({"a": make_trace(match_id="m1"), "b": v2_trace()}, ["--ruleset", "v1"])
        self.assertEqual({r["metadata"]["match_id"] for r in rows}, {"m1"})

    def test_omniscient_matches_are_never_exported(self):
        info, rows = self.export({"a": v2_trace(match_id="fog"), "b": v2_trace(match_id="omni", omniscient=True)})
        self.assertEqual((info["matches"], info["omniscient_matches"]), (1, 1))
        self.assertEqual({r["metadata"]["match_id"] for r in rows}, {"fog"})


if __name__ == "__main__":
    unittest.main()
