"""Offline decision eval (harness/halo_task) on ruleset v2, and v1 left as it was.

tests/fixtures/halo_v2_training_decisions.json holds ten recorded decisions of scripted v2 players from TRAINING
games (league_v2r_g1, training seeds; observations trimmed, system prompt replaced by a placeholder), each with its
placement set (placements.py on the full trace; the replay passed the trace's hash checkpoints). It is test data
only, never eval items. Rule facts are read from game/data/v2 here too, so balance changes do not break these
tests; no cost or effect is asserted.
"""
from __future__ import annotations

import base64
import contextlib
import copy
import gzip
import importlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

from helpers import HARNESS, write_rows

sys.path.insert(0, str(HARNESS / "halo_task"))
import dedupe  # noqa: E402
import items as it_mod  # noqa: E402
import placements  # noqa: E402
import run_batch  # noqa: E402
import score  # noqa: E402
import sync_to_halo  # noqa: E402
from common import GAME_DIR, eval_seed_range, find_godot, is_eval_seed  # noqa: E402
from test_halo_task import teacher_trace  # noqa: E402
from validate_sft import BANNED_RULES  # noqa: E402

eval_mod = importlib.import_module("eval")   # halo_task/eval.py
GODOT = None if os.environ.get("NB_SKIP_GODOT") else find_godot()

FIXTURE = json.loads((Path(__file__).resolve().parent / "fixtures" / "halo_v2_training_decisions.json").read_text())
TOOLS_V1 = score.tools_by_name(json.loads((HARNESS / "halo_task" / "tools.json").read_text()))
TOOLS_V2 = score.tools_by_name(json.loads((HARNESS / "halo_task" / "tools_v2.json").read_text()))
RULES = it_mod.load_rules_v2()
TECH = {k: v for k, v in RULES["tech"].items() if not k.startswith("_")}
METRICS = ("agreement", "valid_call_rate", "clean_rate", "parse_rate", "plan_rate")
V1_STATE_KEYS = {"map", "own_start", "enemy_start", "brass", "units", "idle_workers", "buildings", "trainable",
                 "build_types", "build_spots", "enemies", "enemy_buildings", "nodes", "threats_near_hq"}


def reply(*calls, plan="PLAN: hold."):
    return {"content": plan, "tool_calls": [{"function": {"name": n, "arguments": a}} for n, a in calls]}


def ref_reply(item):
    return reply(*[(c["tool"], {k: v for k, v in c.items() if k != "tool"}) for c in item["reference"]])


def placement_of(row: dict) -> dict:
    return {k: row["placement"][k] for k in ("w", "h", "types", "masks")}


def v2_items():
    return [it_mod.item_from_decision(r["match_start"], r["decision"], None, placement_of(r)) for r in FIXTURE["rows"]]


def item_for(cover: str) -> dict:
    row = next(r for r in FIXTURE["rows"] if cover in r["covers"])
    return it_mod.item_from_decision(row["match_start"], row["decision"], None, placement_of(row))


def check(state, name, args, tools=TOOLS_V2):
    ok, err, _ = score.validate({"name": name, "arguments": args}, state, tools)
    return err if not ok else "ok"


def valid_tiles(state: dict, building: str) -> set[tuple[int, int]]:
    w, h = state["map"]
    return {(x, y) for y in range(h) for x in range(w) if it_mod.placement_ok(state["placement"], building, x, y)}


def without_tile(placement: dict, building: str, x: int, y: int) -> dict:
    """A copy of a placement set with one tile of building's class cleared."""
    cls = placement["types"][building]
    bits = bytearray(zlib.decompress(base64.b64decode(placement["masks"][cls])))
    k = y * int(placement["w"]) + x
    bits[k >> 3] &= ~(1 << (k & 7)) & 0xFF
    return dict(placement, masks=dict(placement["masks"], **{cls: base64.b64encode(zlib.compress(bytes(bits))).decode()}))


def write_placements(path: Path) -> Path:
    """The fixture rows' placement lines as placements.py writes them."""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(r["placement"]) + "\n" for r in FIXTURE["rows"]))
    return path


def doctrines_of(faction: str) -> list[str]:
    return sorted(t for t, v in TECH.items() if v.get("doctrine") and v.get("faction", faction) == faction)


class ItemsV2Test(unittest.TestCase):
    def test_items_carry_ruleset_and_data_facts(self):
        bdata = {k: v for k, v in RULES["buildings"].items() if not k.startswith("_")}
        for it, row in zip(v2_items(), FIXTURE["rows"]):
            self.assertFalse(is_eval_seed(it["seed"]), "the fixture must hold training games only")
            self.assertEqual((it["ruleset"], it["state"]["ruleset"]), ("v2", "v2"))
            self.assertEqual(it["map"], row["decision"]["obs"]["map"]["name"])
            st = it["state"]
            self.assertTrue(V1_STATE_KEYS <= set(st))
            self.assertEqual(st["doctrines"], sorted(t for t, v in TECH.items() if v.get("doctrine")))
            have = [b["type"] for b in st["buildings"].values()]
            self.assertEqual(st["limits"], {k: v["max_count"] - have.count(k) for k, v in sorted(bdata.items())
                                            if v.get("buildable") and v.get("max_count", 0) > 0})
            self.assertTrue(st["armed_types"] and all(
                any(isinstance(fe, dict) and fe.get("dmg", 0) > 0 for fe in bdata[t].values()) for t in st["armed_types"]))
            # the placement set: a class per type buildable now, each class one footprint from the data
            pl = st["placement"]
            self.assertTrue(set(st["build_types"]) <= set(pl["types"]))
            for t, cls in pl["types"].items():
                self.assertEqual(it_mod.class_size(cls), (bdata[t]["w"], bdata[t]["h"]))
                self.assertEqual(cls.endswith(":" + t), bdata[t].get("anchor_radius", 0) > 0)
            self.assertEqual([pl["w"], pl["h"]], st["map"])
        # the decisions' observations say v2 too, so callers of state_index (relabel.py) get the v2 index
        self.assertEqual(it_mod.state_index(FIXTURE["rows"][0]["decision"]["obs"])["ruleset"], "v2")

    def test_placement_cross_check(self):
        # every build the game accepted for the reference is a tile of the item's placement set (the sim's own rule,
        # replayed to that tick), listed in the state or not
        n = unlisted = 0
        for it in v2_items():
            st = it["state"]
            for bt, x, y in st["accepted_builds"]:
                if it_mod.is_resume(st, bt, x, y):
                    continue
                self.assertTrue(it_mod.placement_ok(st["placement"], bt, x, y), (it["id"], bt, x, y))
                n += 1
                unlisted += [x, y] not in st["build_spots"]
        self.assertGreater(n, 0)
        self.assertGreater(unlisted, 0)      # the state lists only some of the valid tiles
        # a set that rejects a reference build, lacks a buildable type or has another map size is not that state's
        row = next(r for r in FIXTURE["rows"] if "build_sensor" in r["covers"])
        ref = next(c for c in row["decision"]["commands"] if c["tool"] == "build")
        pl = placement_of(row)
        for bad in (without_tile(pl, ref["building"], ref["x"], ref["y"]),
                    dict(pl, types={k: v for k, v in pl["types"].items() if k != ref["building"]}),
                    dict(pl, w=pl["w"] + 1)):
            with self.assertRaises(ValueError):
                it_mod.item_from_decision(row["match_start"], row["decision"], None, bad)
        # a v2 item without a placement set is refused by score and eval
        bare = it_mod.item_from_decision(row["match_start"], row["decision"])
        with self.assertRaises(ValueError):
            score.score_item(bare, ref_reply(bare), TOOLS_V2)
        with self.assertRaises(SystemExit):
            eval_mod.tools_for([bare])

    def test_reference_scores_full(self):
        items = v2_items()
        rows = [score.score_item(it, ref_reply(it), TOOLS_V2) for it in items]
        for it, r in zip(items, rows):
            self.assertEqual((r["agreement"], r["n_valid"], r["errors"]), (1.0, r["n_calls"], []), it["reference"])
        agg = score.aggregate(rows)
        self.assertEqual({m: agg[m] for m in METRICS}, {m: 1.0 for m in METRICS})
        self.assertEqual(agg["errors"], {})
        cats = {c for it in items for c in it["reference_intent"]}
        for want in ("ability:jam", "ability:hijack", "ability:sweep", "build:sensor", "build:turret", "build:depot",
                     "build:factory"):
            self.assertIn(want, cats)
        self.assertTrue(any(c.startswith("research:") for c in cats))
        self.assertEqual(item_for("research_doctrine")["reference_intent"],
                         sorted(["research:" + item_for("research_doctrine")["reference"][0]["tech"], "army:engage:home"]))

    def test_build_pool_reads_gz_traces_and_guards(self):
        tmp = Path(tempfile.mkdtemp())
        (tmp / "v2").mkdir()
        by_match = {}
        for r in FIXTURE["rows"]:
            by_match.setdefault(r["match_start"]["match_id"], [r["match_start"]]).append(r["decision"])
        for mid, rows in by_match.items():
            with gzip.open(tmp / "v2" / f"{mid}.jsonl.gz", "wt") as f:
                for row in rows:
                    f.write(json.dumps(row) + "\n")
        pls = it_mod.load_placements([write_placements(tmp / "placements.jsonl")])
        pool = it_mod.build_pool([tmp / "v2"], None, None, pls)
        self.assertEqual(len(pool), len(FIXTURE["rows"]))
        self.assertEqual(it_mod.items_ruleset(pool), "v2")
        self.assertEqual([it["state"]["placement"] for it in pool],
                         [pls[it_mod.placement_key(it["match_id"], it["player"], it["tick"])] for it in pool])
        with self.assertRaises(ValueError):   # v2 games need their placement sets
            it_mod.build_pool([tmp / "v2"], None)
        with self.assertRaises(ValueError):   # ... one for every recorded decision
            it_mod.build_pool([tmp / "v2"], None, None, dict(list(pls.items())[1:]))
        with self.assertRaises(ValueError):   # training seeds: never eval items
            it_mod.build_pool([tmp / "v2"], eval_seed_range(), None, pls)
        write_rows(tmp / "v1" / "g.jsonl", teacher_trace(eval_seed_range()[0]))
        with self.assertRaises(ValueError):   # one item file never mixes rulesets
            it_mod.build_pool([tmp / "v1", tmp / "v2"], None, None, pls)
        with self.assertRaises(ValueError):   # the trace and the decision disagree on the ruleset
            it_mod.ruleset_of({"config": {"ruleset": "v1"}}, FIXTURE["rows"][0]["decision"])


class ScoreV2Test(unittest.TestCase):
    def test_invalid_research(self):
        it = item_for("research_doctrine")
        st, fac = it["state"], it["faction"]
        lab = next(k for k in st["research"])
        mine, theirs = doctrines_of(fac), [t for t in TECH if TECH[t].get("doctrine") and TECH[t].get("faction") not in (None, fac)]
        hq = next(k for k, v in st["buildings"].items() if v["type"] == "hq")
        cases = [
            ({"building": int(lab), "tech": "laser_beams"}, "bad_type:tech"),          # unknown tech
            ({"building": int(lab), "tech": theirs[0]}, "cannot_research"),           # the other faction's doctrine
            ({"building": int(hq), "tech": mine[0]}, "cannot_research"),              # not a lab
            ({"building": 4242, "tech": mine[0]}, "unknown_building"),
            ({"building": int(lab)}, "missing:tech"),
        ]
        for args, err in cases:
            self.assertEqual(check(st, "research", args), err, args)
        self.assertEqual(check(st, "research", {"building": int(lab), "tech": mine[0]}), "ok")
        # no finished lab: the lab is still under construction
        un = item_for("unfinished_lab")["state"]
        ulab = next(k for k, v in un["buildings"].items() if not v["done"] and k not in un["research"])
        self.assertEqual(check(un, "research", {"building": int(ulab), "tech": mine[0]}), "unfinished")
        # a second doctrine once one is chosen (done here), and a tech already done
        after = item_for("research_after_doctrine")["state"]
        chosen = after["tech"]["doctrine"]
        lab2 = next(k for k in after["research"])
        other = next(t for t in mine if t != chosen)
        self.assertEqual(check(after, "research", {"building": int(lab2), "tech": other}), "doctrine_taken")
        self.assertEqual(check(after, "research", {"building": int(lab2), "tech": chosen}), "tech_done")
        # in one reply: the game applies calls in order (one research per lab, one doctrine, each tech once)
        two = copy.deepcopy(st)
        two["buildings"]["999"] = {"type": "lab", "done": True}
        two["research"]["999"] = list(st["research"][lab])
        item2 = dict(it, state=two)
        cases = [
            ([("research", {"building": int(lab), "tech": mine[0]}), ("research", {"building": 999, "tech": mine[1]})], "doctrine_taken"),
            ([("research", {"building": int(lab), "tech": mine[0]}), ("research", {"building": int(lab), "tech": mine[1]})], "busy"),
            ([("research", {"building": int(lab), "tech": mine[0]}), ("research", {"building": 999, "tech": mine[0]})], "tech_busy"),
        ]
        for calls, err in cases:
            r = score.score_item(item2, reply(*calls), TOOLS_V2)
            self.assertEqual((r["n_calls"], r["n_valid"], r["errors"]), (2, 1, [err]), calls)
            agg = score.aggregate([r])
            self.assertEqual((agg["valid_call_rate"], agg["clean_rate"]), (0.5, 0.0))
        self.assertEqual(it["state"]["research"], st["research"])   # scoring never changes the item

    def test_abilities(self):
        st = item_for("ability_hijack")["state"]
        hij = next(k for k, v in st["abilities"].items() if v["ability"] == "hijack" and v["ready"])
        jam_wait = next(k for k, v in st["abilities"].items() if v["ability"] == "jam" and not v["ready"])
        worker = next(k for k, v in st["enemy_types"].items() if v == "worker")
        armed = next(k for k, v in st["enemy_types"].items() if v in st["armed_types"])
        u = int(hij)
        cases = [
            ({"unit": u, "ability": "hijack", "target": int(worker)}, "ok"),
            ({"unit": u, "ability": "hijack", "target": int(armed)}, "bad_target"),
            ({"unit": u, "ability": "hijack", "target": 4242}, "unknown_target"),
            ({"unit": u, "ability": "hijack"}, "missing:target"),
            ({"unit": u, "ability": "hijack", "target": int(worker), "x": 3}, "missing:y"),
            ({"unit": u, "ability": "jam", "target": int(armed)}, "no_ability"),
            ({"unit": u, "ability": "sweep", "x": 3, "y": 3}, "no_ability"),
            ({"unit": u, "ability": "emp", "target": int(worker)}, "bad_type:ability"),
            ({"unit": int(jam_wait), "ability": "jam", "target": int(armed)}, "not_ready"),
            ({"unit": 4242, "ability": "hijack", "target": int(worker)}, "unknown_unit"),
        ]
        for args, err in cases:
            self.assertEqual(check(st, "use_ability", args), err, args)
        jam = item_for("ability_jam")["state"]
        tank = next(k for k, v in jam["abilities"].items() if v["ability"] == "jam" and v["ready"])
        unarmed = next(k for k, v in jam["enemy_types"].items() if v not in jam["armed_types"])
        self.assertEqual(check(jam, "use_ability", {"unit": int(tank), "ability": "jam", "target": int(unarmed)}), "bad_target")
        sw = item_for("ability_sweep")["state"]
        hq = next(k for k, v in sw["abilities"].items() if v["ability"] == "sweep")
        w, h = sw["map"]
        self.assertEqual(check(sw, "use_ability", {"unit": int(hq), "ability": "sweep", "x": w - 1, "y": 0}), "ok")
        self.assertEqual(check(sw, "use_ability", {"unit": int(hq), "ability": "sweep"}), "missing:x")
        self.assertEqual(check(sw, "use_ability", {"unit": int(hq), "ability": "sweep", "x": w, "y": 1}), "off_map")

    def test_build(self):
        # resume: an unattended own site of that type is free to any worker; a site with a builder is not
        res = item_for("build_resume")["state"]
        workers = [int(k) for k, v in res["units"].items() if v == "worker"]
        free = next(v for v in res["buildings"].values() if not v["done"] and v["builder"] is None)
        busy = next(v for v in res["buildings"].values() if not v["done"] and v["builder"] is not None)
        other = next(w for w in workers if w != busy["builder"])
        self.assertEqual(check(res, "build", {"unit": other, "building": free["type"], "x": free["tile"][0], "y": free["tile"][1]}), "ok")
        self.assertEqual(check(res, "build", {"unit": other, "building": busy["type"], "x": busy["tile"][0], "y": busy["tile"][1]}), "site_busy")
        soldier = next(int(k) for k, v in res["units"].items() if v != "worker")
        self.assertEqual(check(res, "build", {"unit": soldier, "building": free["type"], "x": 1, "y": 1}), "not_a_worker")
        # any tile of the placement set is valid, listed in the state or not; every other tile is bad_spot
        buildable = sorted(k for k, v in RULES["buildings"].items() if not k.startswith("_") and v.get("buildable"))
        n_cannot = 0
        for cover in ("build_sensor", "build_turret", "build_expansion"):
            it = item_for(cover)
            st = it["state"]
            ref = next(c for c in it["reference"] if c["tool"] == "build")
            args = {k: v for k, v in ref.items() if k != "tool"}
            self.assertEqual(check(st, "build", args), "ok")
            w, h = st["map"]
            for bt in st["build_types"]:
                valid = valid_tiles(st, bt)
                unlisted = sorted(valid - {tuple(s) for s in st["build_spots"]})
                self.assertTrue(unlisted, (cover, bt))
                x, y = unlisted[len(unlisted) // 2]
                self.assertEqual(check(st, "build", dict(args, building=bt, x=x, y=y)), "ok", (cover, bt))
                x, y = next((x, y) for y in range(h) for x in range(w) if (x, y) not in valid)
                self.assertEqual(check(st, "build", dict(args, building=bt, x=x, y=y)), "bad_spot", (cover, bt))
            for t in buildable:
                if t not in st["build_types"]:   # the other faction's type, a requirement not met, a full limit
                    self.assertEqual(check(st, "build", dict(args, building=t)), "cannot_build")
                    n_cannot += 1
        self.assertGreater(n_cannot, 0)
        # one reply: a second build on tiles the first one takes is bad_spot; a type's count limit counts the reply's
        st = item_for("build_sensor")["state"]
        wk = next(int(k) for k, v in st["units"].items() if v == "worker")
        bt3 = next(t for t in st["build_types"] if it_mod.class_size(st["placement"]["types"][t])[0] > 1)
        v3 = valid_tiles(st, bt3)
        x, y = next((x, y) for x, y in sorted(v3) if (x + 1, y) in v3)
        calls = [{"name": "build", "arguments": {"unit": wk, "building": bt3, "x": x, "y": y}},
                 {"name": "build", "arguments": {"unit": wk, "building": bt3, "x": x + 1, "y": y}}]
        self.assertEqual([e for _, e, _ in score.validate_calls(calls, st, TOOLS_V2)], ["", "bad_spot"])
        lim = next(t for t in st["build_types"] if t in st["limits"])
        n = st["limits"][lim]
        tiles, taken = [], set()
        fw, fh = it_mod.class_size(st["placement"]["types"][lim])
        for x, y in sorted(valid_tiles(st, lim)):
            fp = {(x + i, y + j) for i in range(fw) for j in range(fh)}
            if not fp & taken:
                tiles.append((x, y))
                taken |= fp
            if len(tiles) > n:
                break
        calls = [{"name": "build", "arguments": {"unit": wk, "building": lim, "x": x, "y": y}} for x, y in tiles]
        self.assertEqual([e for _, e, _ in score.validate_calls(calls, st, TOOLS_V2)], [""] * n + ["limit_reached"])

    def test_v1_tools_and_index_unchanged(self):
        start, decs = {"match_id": "g", "seed": eval_seed_range()[0]}, teacher_trace(eval_seed_range()[0])[1:]
        v1 = [it_mod.item_from_decision(start, d) for d in decs]
        for it in v1:
            self.assertNotIn("ruleset", it)
            self.assertNotIn("map", it)
            self.assertEqual(set(it["state"]), V1_STATE_KEYS)
        st = v1[0]["state"]
        self.assertEqual(check(st, "research", {"building": 9, "tech": "weapons"}, TOOLS_V1), "unknown_tool")
        self.assertEqual(check(st, "build", {"unit": 22, "building": "turret", "x": 1, "y": 1}, TOOLS_V1), "bad_type:building")
        r = score.score_item(v1[2], reply(("train", {"building": 9, "unit": "infantry"}), ("gather", {"units": [22], "node": 55})), TOOLS_V1)
        self.assertEqual(r, {"id": v1[2]["id"], "parsed": True, "n_calls": 2, "n_valid": 2, "errors": [], "plan": True,
                             "intent": ["gather", "train:infantry"], "agreement": 2 / 3})


class EvalV2Test(unittest.TestCase):
    class Echo:
        """Backend stub: answers every prompt with its item's reference decision."""

        def __init__(self, items):
            self.items, self.tools = items, None

        def generate(self, prompts, tools, seed):
            self.tools = tools
            return [ref_reply(it) for it in self.items[: len(prompts)]]

    def run_eval(self, items):
        tmp = Path(tempfile.mkdtemp())
        it_mod.write_jsonl(tmp / "eval.jsonl", items)
        echo = self.Echo(items)
        orig = eval_mod.build_backend
        eval_mod.build_backend = lambda a: echo
        try:
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(io.StringIO()):
                eval_mod.main(["--items", str(tmp / "eval.jsonl"), "--seeds", "0", "--backend", "openai"])
        finally:
            eval_mod.build_backend = orig
        return json.loads(buf.getvalue()), echo.tools

    def test_eval_picks_tools_by_ruleset_and_refuses_mixed(self):
        v2 = v2_items()
        out, tools = self.run_eval(v2)
        self.assertEqual(out["ruleset"], "v2")
        self.assertEqual(tools, json.loads((HARNESS / "halo_task" / "tools_v2.json").read_text()))
        self.assertEqual({m: out["mean"][m] for m in METRICS}, {m: 1.0 for m in METRICS})
        start, decs = {"match_id": "g", "seed": eval_seed_range()[0]}, teacher_trace(eval_seed_range()[0])[1:]
        v1 = [it_mod.item_from_decision(start, d) for d in decs]
        out, tools = self.run_eval(v1)
        self.assertNotIn("ruleset", out)
        self.assertEqual(tools, json.loads((HARNESS / "halo_task" / "tools.json").read_text()))
        self.assertEqual(out["agreement"], 1.0)
        with self.assertRaises(SystemExit):
            self.run_eval(v1 + v2)
        bad = copy.deepcopy(v2[0])
        bad["state"].pop("ruleset")
        with self.assertRaises(ValueError):   # item and state index disagree
            score.score_item(bad, ref_reply(bad), TOOLS_V2)

    def test_tools_v2_copy_matches_game(self):
        self.assertEqual(json.loads((HARNESS / "halo_task" / "tools_v2.json").read_text()),
                         json.loads((GAME_DIR / "ai" / "tools_v2.json").read_text()))
        self.assertIn("research", TOOLS_V2)


def fixture_traces(tmp: Path) -> Path:
    """The fixture decisions as gzipped traces, one file per game (training seeds: test data only)."""
    by_match = {}
    for r in FIXTURE["rows"]:
        by_match.setdefault(r["match_start"]["match_id"], [r["match_start"]]).append(r["decision"])
    (tmp / "v2").mkdir(parents=True, exist_ok=True)
    for mid, rows in by_match.items():
        with gzip.open(tmp / "v2" / f"{mid}.jsonl.gz", "wt") as f:
            for row in rows:
                f.write(json.dumps(row) + "\n")
    return tmp / "v2"


def sft_row(user, system="SYSTEM", md=None, key="prompt"):
    """A Halo SFT row: [system, user, PLAN, tool calls] (rows of neutral exports use "messages")."""
    msgs = [{"role": "system", "content": system}, {"role": "user", "content": user},
            {"role": "assistant", "content": "PLAN: hold."},
            {"role": "assistant", "content": "", "tool_calls": [{"function": {"name": "wait", "arguments": {}}}]}]
    return {key: msgs, "tools": [], "metadata": md or {}}


def write_lines(path: Path, rows, gz=False) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    data = "".join(json.dumps(r) + "\n" for r in rows).encode()
    if gz:
        with gzip.open(path, "wb") as f:
            f.write(data)
    else:
        path.write_bytes(data)
    return path


def read_raw(path: Path) -> list[bytes]:
    with (gzip.open(path, "rb") if path.name.endswith(".gz") else open(path, "rb")) as f:
        return [ln for ln in f if ln.strip()]


def quiet(fn, *args):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        rc = fn(*args)
    return rc, out.getvalue(), err.getvalue()


class RulesOnlyTest(unittest.TestCase):
    """A v2 item must carry the rules-only prompt: no advisor, cheat sheet or per-turn cost line."""

    def test_fixture_prompts_are_rules_only(self):
        for it in v2_items():
            self.assertEqual(it_mod.rules_only_violation(it["messages"]), "")
        self.assertEqual(it_mod._banned_rules(), tuple(BANNED_RULES))

    def test_banned_strings_refused(self):
        for banned in BANNED_RULES:
            for field in ("user_prompt", "system_prompt"):
                row = copy.deepcopy(FIXTURE["rows"][0])
                pm = row["decision"]["prompt_meta"]
                pm[field] = pm[field] + f"\n{banned} (sample text)\n"
                with self.assertRaises(ValueError) as cm:
                    it_mod.item_from_decision(row["match_start"], row["decision"])
                self.assertIn(repr(banned), str(cm.exception))
        # an item file edited after build is refused by generate and eval too
        items = v2_items()
        items[3]["messages"][1]["content"] += "\nCHEAT SHEET\n"
        with self.assertRaises(ValueError):
            it_mod.check_rules_only(items)
        with self.assertRaises(SystemExit):
            eval_mod.tools_for(items)
        tmp = Path(tempfile.mkdtemp())
        it_mod.write_jsonl(tmp / "pool.jsonl", items)
        with self.assertRaises(ValueError):
            quiet(it_mod.main, ["generate", "--pool", str(tmp / "pool.jsonl"), "--seed", "1", "--out", str(tmp / "f.jsonl")])

    def test_v1_items_left_as_they_are(self):
        # v1 items (the published file holds the ADVISOR block) load and score as before
        start = {"match_id": "g", "seed": eval_seed_range()[0]}
        v1 = [it_mod.item_from_decision(start, d) for d in teacher_trace(eval_seed_range()[0])[1:]]
        for it in v1:
            it["messages"][1]["content"] += "\nADVISOR (old v1 items carry it)\nYour move:"
        it_mod.check_rules_only(v1)
        self.assertEqual(eval_mod.tools_for(v1)[0], "v1")


class BuildReportTest(unittest.TestCase):
    def test_tick_bands(self):
        self.assertEqual([it_mod.tick_band(t) for t in (0, 599, 600, 1199, 1200, 2999, 3000, 40000)],
                         ["0-599", "0-599", "600-1199", "600-1199", "1200-2999", "1200-2999", "3000+", "3000+"])
        self.assertEqual(it_mod.band_labels(), ["0-599", "600-1199", "1200-2999", "3000+"])

    def build(self, *extra):
        tmp = Path(tempfile.mkdtemp())
        traces = fixture_traces(tmp)
        out = tmp / "out"
        rc, stdout, stderr = quiet(it_mod.main, ["build", str(traces), "--out-dir", str(out), "--eval-seeds", "",
                                                 "--n-eval", "6", "--placements",
                                                 str(write_placements(tmp / "placements.jsonl")), *extra])
        self.assertEqual(rc, 0)
        return (json.loads(stdout), stderr, it_mod.read_jsonl(out / "pool.jsonl"), it_mod.read_jsonl(out / "eval.jsonl"),
                json.loads((out / "report.json").read_text()))

    def test_build_min_tick_and_report(self):
        ticks = sorted(r["decision"]["tick"] for r in FIXTURE["rows"])
        info, stderr, pool, ev, rep = self.build()
        self.assertEqual((info["pool"], info["ruleset"], rep["min_tick"], rep["below_min_tick"]), (len(ticks), "v2", 0, 0))
        min_tick = ticks[len(ticks) // 2]
        info, stderr, pool, ev, rep = self.build("--min-tick", str(min_tick))
        self.assertEqual(sorted(i["tick"] for i in pool), [t for t in ticks if t >= min_tick])
        self.assertEqual((rep["ruleset"], rep["min_tick"], rep["below_min_tick"]),
                         ("v2", min_tick, sum(t < min_tick for t in ticks)))
        self.assertEqual(info["pool"], len(pool))
        for name, rows in (("pool", pool), ("eval", ev)):
            r = rep[name]
            self.assertEqual(r["items"], len(rows))
            self.assertEqual(list(r["by_tick_band"]), it_mod.band_labels())
            for b, v in r["by_tick_band"].items():
                self.assertEqual(v["items"], sum(it_mod.tick_band(i["tick"]) == b for i in rows))
            self.assertEqual(r["min_tick"], min(i["tick"] for i in rows))
            self.assertIn(f"{name}: ", stderr)

    def test_v1_build_stdout_unchanged(self):
        tmp = Path(tempfile.mkdtemp())
        write_rows(tmp / "t" / "g.jsonl", teacher_trace(eval_seed_range()[0]))
        rc, stdout, _ = quiet(it_mod.main, ["build", str(tmp / "t"), "--out-dir", str(tmp / "o")])
        self.assertEqual(list(json.loads(stdout)), ["pool", "eval", "games", "out_dir"])
        self.assertEqual(json.loads((tmp / "o" / "report.json").read_text())["ruleset"], "v1")


class DedupeTest(unittest.TestCase):
    """dedupe.py: exact user-prompt matches between the eval pool and training rows, both ways."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.items = v2_items()
        # spread the items over every tick band, and give two pool items the same prompt
        for it, tick in zip(self.items, (0, 300, 700, 1500, 2000, 3500, 5000, 8000, 12000, 15000)):
            it["tick"] = tick
        dup = copy.deepcopy(self.items[8])
        dup["id"] += ":copy"
        self.items.append(dup)
        self.pool = self.tmp / "pool.jsonl"
        it_mod.write_jsonl(self.pool, self.items)

    def user(self, i):
        return self.items[i]["messages"][1]["content"]

    def train_files(self):
        a = write_lines(self.tmp / "train" / "sft_a.jsonl.gz", [
            sft_row(self.user(0), md={"match_id": "m0", "seed": 40000, "tick": 0, "player": 0}),
            sft_row(self.user(1), md={"tick": 300}),
            sft_row(self.user(2) + " "),                         # one trailing space: not the same prompt
            sft_row(self.user(3), system="ANOTHER SYSTEM PROMPT", md={"tick": 1500}),   # the key is the user message
            {"prompt": "a plain-text prompt", "completion": "x"},  # no user message: counted, never matched
        ], gz=True)
        b = write_lines(self.tmp / "train" / "neutral_b.jsonl", [
            sft_row([{"type": "text", "text": self.user(8)[:50]}, {"type": "text", "text": self.user(8)[50:]}],
                    key="messages"),                              # text parts, no tick in metadata
            sft_row("Tick 5. STATE", md={"tick": 5}),
        ])
        return a, b

    def test_user_text_and_hash(self):
        it = self.items[0]
        self.assertEqual(dedupe.user_text(it), it["messages"][1]["content"])
        self.assertEqual(dedupe.user_text(sft_row("u")), "u")
        self.assertIsNone(dedupe.user_text({"prompt": "text"}))
        self.assertEqual(dedupe.prompt_hash("u"), "0bfe935e70c321c7ca3afc75ce0d0ca2f98b5422e008bb31c00c6d7f1f1c0ad6")

    def test_pool_mode(self):
        a, b = self.train_files()
        out, audit_p = self.tmp / "clean" / "pool_clean.jsonl", self.tmp / "clean" / "audit.json"
        rc, stdout, _ = quiet(dedupe.main, ["pool", "--pool", str(self.pool), "--train", str(a), str(b),
                                            "--out", str(out), "--audit", str(audit_p)])
        self.assertEqual(rc, 0)
        audit = json.loads(audit_p.read_text())
        drop = {0, 1, 3, 8, 10}                                    # item 10 copies item 8's prompt
        raw = read_raw(self.pool)
        self.assertEqual(read_raw(out), [ln for i, ln in enumerate(raw) if i not in drop])   # byte for byte, in order
        self.assertEqual({d["id"] for d in audit["dropped_items"]}, {self.items[i]["id"] for i in drop})
        self.assertEqual((audit["dropped"], audit["kept"]), (len(drop), len(self.items) - len(drop)))
        self.assertEqual(audit["pool"], {"file": "pool.jsonl", "sha256": dedupe.file_sha256(self.pool),
                                         "items": len(self.items), "distinct_prompts": len(self.items) - 1,
                                         "items_sharing_a_prompt": 2})
        self.assertEqual(audit["out"]["sha256"], dedupe.file_sha256(out))
        self.assertEqual([(t["file"], t["rows"], t["rows_with_user"]) for t in audit["train"]],
                         [("sft_a.jsonl.gz", 5, 4), ("neutral_b.jsonl", 2, 2)])
        bands = audit["by_tick_band"]
        self.assertEqual(list(bands), it_mod.band_labels())
        for band, v in bands.items():
            in_band = {i for i, it in enumerate(self.items) if it_mod.tick_band(it["tick"]) == band}
            self.assertEqual((v["pool"], v["dropped"], v["kept"]),
                             (len(in_band), len(in_band & drop), len(in_band - drop)), band)
        self.assertEqual(bands["0-599"]["dropped_share"], 1.0)
        for band in it_mod.band_labels():
            self.assertIn(band, stdout)
        text = audit_p.read_text()
        self.assertTrue(all(self.user(i)[:200] not in text for i in range(len(self.items))))   # hashes, no prompts
        # inputs are never overwritten, and a broken line stops the run
        with self.assertRaises(SystemExit):
            quiet(dedupe.main, ["pool", "--pool", str(self.pool), "--train", str(a), "--out", str(self.pool),
                                "--audit", str(audit_p)])
        bad = self.tmp / "bad.jsonl"
        bad.write_text(json.dumps(sft_row("x")) + "\n{not json\n")
        with self.assertRaises(SystemExit):
            quiet(dedupe.main, ["pool", "--pool", str(self.pool), "--train", str(bad), "--out", str(out),
                                "--audit", str(audit_p)])

    def test_train_mode(self):
        a, b = self.train_files()
        rep_p, out_dir = self.tmp / "hits.json", self.tmp / "train_clean"
        rc, stdout, _ = quiet(dedupe.main, ["train", "--pool", str(self.pool), "--train", str(a), str(b),
                                            "--report", str(rep_p), "--out-dir", str(out_dir)])
        self.assertEqual(rc, 0)
        rep = json.loads(rep_p.read_text())
        self.assertEqual(rep["hits"], 4)
        hits = {(h["file"], h["line"]): h for h in rep["rows"]}
        self.assertEqual(set(hits), {("sft_a.jsonl.gz", 1), ("sft_a.jsonl.gz", 2), ("sft_a.jsonl.gz", 4),
                                     ("neutral_b.jsonl", 1)})
        h = hits[("sft_a.jsonl.gz", 1)]
        self.assertEqual((h["match_id"], h["seed"], h["tick"], h["player"], h["items"]),
                         ("m0", 40000, 0, 0, [self.items[0]["id"]]))
        self.assertEqual(hits[("neutral_b.jsonl", 1)]["items"], [self.items[8]["id"], self.items[10]["id"]])
        self.assertEqual(rep["by_tick_band"], {"0-599": 2, "600-1199": 0, "1200-2999": 1, "3000+": 0, "unknown": 1})
        self.assertEqual((rep["pool_items"], rep["pool_distinct_prompts"]), (len(self.items), len(self.items) - 1))
        # the training files without the hits: same names and compression, other lines byte for byte
        self.assertEqual(read_raw(out_dir / "sft_a.jsonl.gz"), [ln for i, ln in enumerate(read_raw(a)) if i in (2, 4)])
        self.assertEqual(read_raw(out_dir / "neutral_b.jsonl"), read_raw(b)[1:])
        self.assertEqual([(f["file"], f["rows"], f["hits"], f["out"]["rows"]) for f in rep["train"]],
                         [("sft_a.jsonl.gz", 5, 3, 2), ("neutral_b.jsonl", 2, 1, 1)])
        self.assertIn("training rows", stdout)
        with self.assertRaises(SystemExit):   # never writes over the inputs
            quiet(dedupe.main, ["train", "--pool", str(self.pool), "--train", str(a), "--report", str(rep_p),
                                "--out-dir", str(a.parent)])

    def test_near_mode(self):
        # --near also matches a prompt that differs only in its numbers; exact mode does not
        import re as _re
        renum = lambda t: _re.sub(r"[0-9]+", lambda m: str(int(m.group()) + 7), t)
        u5 = self.user(5)
        self.assertNotEqual(renum(u5), u5)
        a = write_lines(self.tmp / "train" / "near.jsonl", [
            sft_row(renum(u5), md={"tick": 3500}),     # item 5 with every number changed: near only
            sft_row(self.user(0)),                     # item 0 exactly
            sft_row(self.user(2) + " "),               # a trailing space is not a digit: never matched
        ])
        self.assertEqual(dedupe.near_hash(renum(u5)), dedupe.near_hash(u5))
        for near, drop in ((False, {0}), (True, {0, 5})):
            out, audit_p = self.tmp / f"clean{near}" / "pool.jsonl", self.tmp / f"clean{near}" / "audit.json"
            args = ["pool", "--pool", str(self.pool), "--train", str(a), "--out", str(out), "--audit", str(audit_p)]
            rc, _, _ = quiet(dedupe.main, args + (["--near"] if near else []))
            self.assertEqual(rc, 0)
            audit = json.loads(audit_p.read_text())
            self.assertEqual({d["id"] for d in audit["dropped_items"]}, {self.items[i]["id"] for i in drop})
            raw = read_raw(self.pool)
            self.assertEqual(read_raw(out), [ln for i, ln in enumerate(raw) if i not in drop])
            if near:
                self.assertEqual({d["id"]: d["match"] for d in audit["dropped_items"]},
                                 {self.items[0]["id"]: "exact", self.items[5]["id"]: "near"})
                self.assertEqual(audit["dropped_near_only"], 1)
                self.assertIn("near", audit["match"])
            else:
                self.assertNotIn("match", audit["dropped_items"][0])
                self.assertNotIn("dropped_near_only", audit)
        rep_p = self.tmp / "near_hits.json"
        quiet(dedupe.main, ["train", "--pool", str(self.pool), "--train", str(a), "--report", str(rep_p), "--near"])
        rep = json.loads(rep_p.read_text())
        self.assertEqual(sorted((h["line"], h["match"]) for h in rep["rows"]), [(1, "near"), (2, "exact")])

    def test_both_directions_agree(self):
        # once the pool is cleaned against the training files, no training row matches it
        a, b = self.train_files()
        clean = self.tmp / "pool_clean.jsonl"
        quiet(dedupe.main, ["pool", "--pool", str(self.pool), "--train", str(a), str(b), "--out", str(clean),
                            "--audit", str(self.tmp / "audit.json")])
        quiet(dedupe.main, ["train", "--pool", str(clean), "--train", str(a), str(b), "--report", str(self.tmp / "hits.json")])
        self.assertEqual(json.loads((self.tmp / "hits.json").read_text())["hits"], 0)
        # and generate draws from the cleaned pool as from any pool
        rc, stdout, _ = quiet(it_mod.main, ["generate", "--pool", str(clean), "--n", "3", "--seed", "0",
                                            "--out", str(self.tmp / "fresh.jsonl")])
        self.assertEqual(json.loads(stdout)["fresh"], 3)


class DistinctPromptSampleTest(unittest.TestCase):
    """items.sample draws each prompt once (exact or near, dedupe.py's keys), and generate --exclude also leaves out
    the excluded items' prompts under other ids (scripted games on seeds sharing a map repeat states across seeds)."""

    @staticmethod
    def synthetic(letter, tick, gid, brass=50, ph="early", intent=("gather",)):
        user = f"Tick {tick}. Brass {brass}.\nSTATE {letter}\nYour move:"
        return {"id": f"{gid}:p0:t{tick}", "phase": ph, "reference_intent": list(intent),
                "messages": [{"role": "system", "content": "SYS"}, {"role": "user", "content": user}]}

    def pool(self):
        return [self.synthetic("A", 700, "g1"),
                self.synthetic("A", 700, "g2"),                                   # g1's state, another id: exact
                self.synthetic("A", 9100, "g3", brass=75, ph="late", intent=("build:depot",)),   # near, other stratum
                *[self.synthetic(c, 700 + i, f"g{4 + i}") for i, c in enumerate("BCDEF")]]

    @staticmethod
    def keys(rows):
        return [it_mod.prompt_keys(r) for r in rows]

    def test_each_prompt_once(self):
        pool = self.pool()
        self.assertEqual(it_mod.prompt_keys(pool[0])[0], ("exact", dedupe.prompt_hash(dedupe.user_text(pool[0]))))
        self.assertEqual(it_mod.prompt_keys(pool[2])[1], it_mod.prompt_keys(pool[0])[1])
        self.assertNotEqual(it_mod.prompt_keys(pool[2])[0], it_mod.prompt_keys(pool[0])[0])
        self.assertIsNone(it_mod.prompt_keys({"id": "x"}))
        for seed in range(20):
            st = {}
            got = it_mod.sample(pool, len(pool), seed, stats=st)
            letters = sorted(dedupe.user_text(g).split("STATE ")[1][0] for g in got)
            self.assertEqual(letters, list("ABCDEF"), seed)
            exact, near = zip(*self.keys(got))
            self.assertEqual((len(set(exact)), len(set(near))), (6, 6))
            self.assertEqual(st, {"repeat_prompt": 2, "excluded_prompt": 0})
            self.assertEqual(got, it_mod.sample(pool, len(pool), seed))   # deterministic
        # a pool without repeats draws as before: nothing skipped
        st = {}
        distinct = [p for p in pool if not p["id"].startswith(("g2:", "g3:"))]
        self.assertEqual(len(it_mod.sample(distinct, 10, 3, stats=st)), 6)
        self.assertEqual(st["repeat_prompt"], 0)

    def test_exclude_by_prompt(self):
        pool, first = self.pool(), self.pool()[0]
        # by id alone, g1's state still comes back under g2 or g3
        got = it_mod.sample(pool, len(pool), 0, exclude={first["id"]})
        self.assertEqual(sum("STATE A" in dedupe.user_text(g) for g in got), 1)
        for seed in range(10):
            st = {}
            got = it_mod.sample(pool, len(pool), seed, exclude={first["id"]},
                                exclude_prompts=it_mod.prompt_key_set([first]), stats=st)
            self.assertEqual(sorted(dedupe.user_text(g).split("STATE ")[1][0] for g in got), list("BCDEF"))
            self.assertEqual(st, {"repeat_prompt": 0, "excluded_prompt": 2})

    def test_generate_exclude_cli(self):
        # real v2 items: an eval file, and a pool holding its states again under other ids (exact and near)
        import re as _re
        renum = lambda t: _re.sub(r"[0-9]+", lambda m: str(int(m.group()) + 3), t)
        items = v2_items()
        ev = items[:3]
        dups = []
        for i, src in enumerate(ev):
            d = copy.deepcopy(src)
            d["id"] = f"other_game_{i}:{src['id']}"
            if i == 2:
                d["messages"][1]["content"] = renum(d["messages"][1]["content"])
            dups.append(d)
        again = copy.deepcopy(items[5])
        again["id"] += ":again"
        pool = items + dups + [again]
        tmp = Path(tempfile.mkdtemp())
        it_mod.write_jsonl(tmp / "pool.jsonl", pool)
        it_mod.write_jsonl(tmp / "eval.jsonl", ev)
        rc, stdout, _ = quiet(it_mod.main, ["generate", "--pool", str(tmp / "pool.jsonl"), "--exclude",
                                            str(tmp / "eval.jsonl"), "--n", str(len(pool)), "--seed", "7",
                                            "--out", str(tmp / "fresh.jsonl")])
        self.assertEqual(rc, 0)
        info, fresh = json.loads(stdout), it_mod.read_jsonl(tmp / "fresh.jsonl")
        ev_keys = it_mod.prompt_key_set(ev)
        self.assertFalse({f["id"] for f in fresh} & {e["id"] for e in ev})
        self.assertFalse(it_mod.prompt_key_set(fresh) & ev_keys)
        exact, near = zip(*self.keys(fresh))
        self.assertEqual(len(set(exact)), len(fresh))
        self.assertEqual(len(set(near)), len(fresh))
        n_left = len({k for k in it_mod.prompt_key_set(items) if k[0] == "near"} - ev_keys)
        self.assertEqual(len(fresh), min(n_left, len(pool)))
        self.assertEqual((info["fresh"], info["excluded"], info["skipped_excluded_prompt"], info["skipped_repeat_prompt"]),
                         (len(fresh), 3, 3, 1))


class PlacementsTest(unittest.TestCase):
    def test_pack_and_check(self):
        raw = bytes([0b00000101, 0, 0b10000000])     # tiles 0, 2 and 23 of a 6x4 map
        pl = {"w": 6, "h": 4, "types": {"x": "1x1"}, "masks": {"1x1": placements.pack(base64.b64encode(raw).decode())}}
        self.assertEqual([(x, y) for y in range(4) for x in range(6) if it_mod.placement_ok(pl, "x", x, y)],
                         [(0, 0), (2, 0), (5, 3)])
        self.assertFalse(it_mod.placement_ok(pl, "x", 6, 0) or it_mod.placement_ok(pl, "y", 0, 0))
        obs = {"resources": {"brass": 40}, "own": {"hq": {"id": 1}, "buildings": [{"id": 9}, {"id": 4}]}}
        self.assertEqual(placements._check({"check": {"brass": 40, "buildings": [1, 4, 9]}}, obs), "")
        self.assertIn("brass 41 != trace 40", placements._check({"check": {"brass": 41, "buildings": [1, 4, 9]}}, obs))


@unittest.skipUnless(GODOT, "godot not available")
class PlacementsGodotTest(unittest.TestCase):
    """placements.py on a short real v2 match of scripted players recording the v2 prompt (eval_items_v2.json's
    players, a non-eval seed): the replay passes its hash checkpoint and matches the trace, the reference's accepted
    builds are all in the sets, and the reference scores 1.0."""

    def test_short_match(self):
        tmp = Path(tempfile.mkdtemp())
        job = run_batch.expand_jobs(json.loads((HARNESS / "batches" / "eval_items_v2.json").read_text()), tmp)[0]
        mid = "itest_placements"
        cfg = dict(job["config"], seed=41, max_ticks=1200, match_id=mid, trace_path=str(tmp / f"{mid}.jsonl"),
                   replay_path=str(tmp / "replays" / f"{mid}.replay.json"))
        (tmp / "replays").mkdir()
        (tmp / "cfg.json").write_text(json.dumps(cfg))
        p = subprocess.run(run_batch.godot_cmd(GODOT, [f"--match={tmp / 'cfg.json'}"]), capture_output=True, text=True,
                           timeout=600)
        self.assertEqual(p.returncode, 0, p.stderr[-2000:])
        rc, stdout, _ = quiet(placements.main, [str(tmp / f"{mid}.jsonl"), "--out", str(tmp / "placements.jsonl")])
        stats = json.loads(stdout)
        self.assertEqual((stats["games"], stats["games_without_checkpoints"]), (1, 0))
        self.assertGreater(stats["checkpoints_verified"], 0)
        pool = it_mod.build_pool([tmp / f"{mid}.jsonl"], None, None, it_mod.load_placements([tmp / "placements.jsonl"]))
        self.assertGreater(len(pool), 50)
        self.assertGreater(sum(len(it["state"]["accepted_builds"]) for it in pool), 0)
        rows = [score.score_item(it, ref_reply(it), TOOLS_V2) for it in pool]
        self.assertEqual({m: score.aggregate(rows)[m] for m in METRICS}, {m: 1.0 for m in METRICS})


class BatchAndSyncTest(unittest.TestCase):
    def test_eval_items_v2_batch(self):
        v1 = json.loads((HARNESS / "batches" / "eval_items.json").read_text())
        b = json.loads((HARNESS / "batches" / "eval_items_v2.json").read_text())
        self.assertEqual(b["purpose"], "eval")
        self.assertEqual((b["base_config"]["ruleset"], b["base_config"]["map"]), ("v2", "pool"))
        jobs = run_batch.expand_jobs(b, Path("/tmp/x"))
        seeds = sorted({j["seed"] for j in jobs})
        self.assertTrue(all(is_eval_seed(s) for s in seeds))
        v1_seeds = set(run_batch.expand_seeds(v1["seeds"]))
        self.assertFalse(v1_seeds & set(seeds))
        # same reference-player design as v1: same pairings and levels, every seat records the v2 rules-only prompt
        self.assertEqual([(p["name"], p["p0"]["level"], p["p1"]["level"]) for p in b["pairings"]],
                         [(p["name"], p["p0"]["level"], p["p1"]["level"]) for p in v1["pairings"]])
        self.assertEqual(b["factions"], v1["factions"])
        for j in jobs:
            self.assertEqual((j["config"]["ruleset"], j["config"]["map"]), ("v2", "pool"))
            for pl in j["config"]["players"]:
                rp = pl["controller"]["record_prompt"]
                self.assertEqual((pl["controller"]["type"], rp["ruleset"], rp["advisor"]), ("scripted", "v2", False))
        pool = json.loads((GAME_DIR / "data" / "v2" / "rules.json").read_text())["map_pool"]
        per_map = [sum(1 for s in seeds if s % len(pool) == i) for i in range(len(pool))]
        self.assertEqual(len(set(per_map)), 1, per_map)   # every pool map gets the same number of seeds

    def test_sync_lists_v2_files(self):
        for f in ("halo_task/tools_v2.json", "batches/eval_items_v2.json", "halo_task/dedupe.py",
                  "halo_task/placements.py", "halo_task/placements.gd"):
            self.assertIn(f, sync_to_halo.FILES)
        for f in sync_to_halo.FILES:
            self.assertTrue((HARNESS / f).exists(), f)


if __name__ == "__main__":
    unittest.main()
