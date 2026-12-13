"""Ruleset v2 in the GRPO environment: the gzipped-trace pool, the v2 state index and validator, the 14-tool list,
the agreement metric, the Halo-side copies (harness/grpo_halo: rows, env), the selftest gate and the Halo sync guard.
Godot is needed only for PoolPlacementsGodotTest (a short real v2 match through the pool's placement re-run; skipped
without Godot or with NB_SKIP_GODOT=1); the branch selftest covers the rest of the game side."""
from __future__ import annotations

import copy
import gzip
import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path

from helpers import HARNESS

sys.path.insert(0, str(HARNESS / "grpo_env"))
sys.path.insert(0, str(HARNESS / "halo_task"))
import branch_client as bc  # noqa: E402
import build_pool as bp  # noqa: E402
import items as nb_items  # noqa: E402
import score as nb_score  # noqa: E402
from common import GAME_DIR, find_godot  # noqa: E402

GODOT = None if os.environ.get("NB_SKIP_GODOT") else find_godot()

FIX = GAME_DIR / "ai" / "dev" / "fixtures"
OBS_V1 = json.loads((FIX / "under_attack.json").read_text())
OBS_V2 = json.loads((FIX / "v2_mid_game.json").read_text())
RECORD_V2 = {"rules": True, "native_tools": True, "plan": True, "max_commands": 12, "advisor": False, "ruleset": "v2"}


def v2_obs(**research) -> dict:
    o = copy.deepcopy(OBS_V2)
    if research:
        o["available"]["research"] = {str(k): v for k, v in research.items()}
    return o


def placement_set(valid: dict[str, list], w: int = 72, h: int = 72, types=None) -> dict:
    """A placement set in placements.py's item form for a w x h map: {"w", "h", "types", "masks"}. valid maps a
    building type to its valid top-left tiles; types sharing a class (footprint, plus the type for an anchor rule,
    from game/data/v2 as placements.gd names them) share one mask. types: the buildable types (default: valid's)."""
    import base64
    import zlib
    bdata = nb_items.load_rules_v2()["buildings"]

    def cls(t):
        bd = bdata[t]
        return f"{bd['w']}x{bd['h']}" + (f":{t}" if int(bd.get("anchor_radius", 0)) > 0 else "")
    types = sorted(set(types or valid) | set(valid))
    bits = {cls(t): bytearray((w * h + 7) // 8) for t in types}
    for t, tiles in valid.items():
        for x, y in tiles:
            k = y * w + x
            bits[cls(t)][k >> 3] |= 1 << (k & 7)
    return {"w": w, "h": h, "types": {t: cls(t) for t in types},
            "masks": {c: base64.b64encode(zlib.compress(bytes(b), 9)).decode("ascii") for c, b in bits.items()}}


# The fixture's valid tiles for the scorer tests: the listed spots, the two free expansion sites, and tiles the state
# does not list (50, 50 for a 3x3; 30, 31 for a sensor). The taken natural at 24, 12 is not valid (own depot 58).
FIXTURE_VALID = {"barracks": [[18, 3], [3, 21], [22, 22], [40, 10], [34, 33], [50, 50]],
                 "turret": [[12, 4], [5, 12], [24, 19]], "sensor": [[30, 31], [12, 4]]}


def v2_state(**research) -> dict:
    """The fixture's v2 state index with its placement set (as items.py build / build_pool attach it)."""
    s = nb_items.state_index(v2_obs(**research))
    s["placement"] = placement_set(FIXTURE_VALID, types=s["build_types"])
    return s


def v2_game(seed: int, omniscient=False, finished=True, sha="d04d009", system="RULES V2") -> list[dict]:
    """A v2 league-shaped trace: seat 0 recorded as the teacher (rules-only prompt), seat 1 unrecorded."""
    p0 = {"faction": "hackers", "controller": {"type": "scripted", "level": "hard", "variant": "hk_overclock",
                                               "record_prompt": RECORD_V2}}
    p1 = {"faction": "suits", "controller": {"type": "scripted", "level": "hard", "variant": "su_drone",
                                             **({"omniscient": True} if omniscient else {})}}
    cfg = {"seed": seed, "match_id": f"v{seed}", "map": "district_two", "players": [p0, p1]}
    rows = [{"type": "match_start", "match_id": f"v{seed}", "seed": seed, "ruleset": "v2", "config": cfg,
             "controllers": [p0["controller"], p1["controller"]], "git_sha": sha, "map_name": "district_two"}]
    cmds = [[{"tool": "research", "building": 61, "tech": "mobility"}],
            [{"tool": "build", "unit": 120, "building": "depot", "x": 40, "y": 10}],
            [{"tool": "attack_move", "units": [122, 123], "x": 30, "y": 30}]]
    for t, c in zip((1500, 4000, 9000), cmds):
        rows.append({"type": "decision", "player": 0, "tick": t, "obs": v2_obs(**{"61": ["mobility", "armor"]}),
                     "commands": c, "controller": "scripted", "results": [{"ok": True}] * len(c),
                     "prompt_meta": {"teacher": True, "system_prompt": system, "user_prompt": f"Tick {t}. STATE",
                                     "prompt_opts": RECORD_V2}})
        rows.append({"type": "decision", "player": 1, "tick": t, "commands": c, "controller": "scripted",
                     "results": [{"ok": True}] * len(c), "prompt_meta": {"model": "scripted:hard"}})
    if finished:
        rows.append({"type": "match_end", "winner": 0, "ticks": 12000})
    return rows


def write_gz(path: Path, rows: list[dict], truncate: int = 0) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    data = gzip.compress("".join(json.dumps(r) + "\n" for r in rows).encode())
    path.write_bytes(data[: len(data) - truncate] if truncate else data)
    return path


def write_v1(path: Path, seed: int) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    cfg = {"seed": seed, "match_id": f"g{seed}", "players": [
        {"faction": "hackers", "controller": {"type": "scripted", "level": "hard", "record_prompt": True}},
        {"faction": "suits", "controller": {"type": "scripted", "level": "normal"}}]}
    rows = [{"type": "match_start", "match_id": f"g{seed}", "seed": seed, "config": cfg, "git_sha": "abc"},
            {"type": "decision", "player": 0, "tick": 100, "obs": OBS_V1, "controller": "scripted",
             "commands": [{"tool": "wait", "ticks": 10}], "results": [{"ok": True}],
             "prompt_meta": {"teacher": True, "system_prompt": "SYS", "user_prompt": "Tick 100."}},
            {"type": "match_end", "winner": 0, "ticks": 9000}]
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))
    return path


V2_TICKS = (1500, 4000, 9000)   # v2_game's recorded decisions (seat 0)


def v2_placements(*seeds, valid=None) -> dict:
    """Precomputed placement sets (items.load_placements form) for v2_game's decisions: build_pool(placements=...)
    instead of re-running the synthetic games in Godot."""
    pl = placement_set(valid or FIXTURE_VALID, types=OBS_V2["available"]["build"])
    return {nb_items.placement_key(f"v{s}", 0, t): pl for s in seeds for t in V2_TICKS}


class PoolV2(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.tr = self.tmp / "tr"

    def test_gz_v2_pool(self):
        write_gz(self.tr / "v2001.jsonl.gz", v2_game(2001))
        write_gz(self.tr / "replays" / "v2001.replay.json.gz", [{"checkpoints": {"1200": "aa", "2400": "bb"}}])
        write_gz(self.tr / "v2002.jsonl.gz", v2_game(2002), truncate=40)       # still being written: unfinished
        write_gz(self.tr / "v2003.jsonl.gz", v2_game(2003, omniscient=True))   # unfogged seat: never training data
        pls = v2_placements(2001)
        s = bp.build([self.tr], self.tmp / "pool", per_match=0, ruleset="v2", placements=pls)
        self.assertEqual(s["rows"], 3)
        self.assertEqual(s["ruleset"], "v2")
        self.assertEqual(s["skipped"], {"unfinished": 1, "omniscient_seat": 1})
        self.assertEqual(s["git_sha"], {"d04d009": 1})
        self.assertEqual(s["placements"], {"precomputed": True, "decisions": 3})
        rows = [json.loads(x) for x in (self.tmp / "pool" / "pool.jsonl").read_text().splitlines()]
        self.assertEqual({r["ruleset"] for r in rows}, {"v2"})
        self.assertEqual({r["player"] for r in rows}, {0})
        self.assertEqual(rows[0]["reference_intent"], ["research:mobility"])
        self.assertEqual(rows[0]["prompt_opts"], RECORD_V2)
        self.assertEqual(rows[0]["state"]["research"], {"61": ["mobility", "armor"]})
        self.assertEqual(rows[0]["variant"], "hk_overclock")
        for r in rows:   # every v2 row carries its exact valid build tiles and passes the strict item check
            self.assertEqual(r["state"]["placement"], pls[nb_items.placement_key(r["match_id"], 0, r["tick"])])
            self.assertEqual(nb_items.item_ruleset(r), "v2")
        self.assertEqual(rows[1]["state"]["accepted_builds"], [["depot", 40, 10]])   # inside its set: checked
        src = json.loads((self.tmp / "pool" / rows[0]["match"]).read_text())
        self.assertEqual(src["ruleset"], "v2")
        self.assertEqual(src["config"]["ruleset"], "v2")   # the branch server re-runs the config as v2
        self.assertEqual(src["checkpoints"], {"1200": "aa", "2400": "bb"})

    def test_placement_guards(self):
        write_gz(self.tr / "v2001.jsonl.gz", v2_game(2001))
        pls = v2_placements(2001)
        with self.assertRaises(bp.PoolError):   # a chosen decision without its set
            bp.build([self.tr], self.tmp / "p1", per_match=0, ruleset="v2", placements=dict(list(pls.items())[1:]))
        # a set that rejects a build the game accepted for the reference (depot at 40, 10) is not that state's
        no_40_10 = {t: [xy for xy in v if xy != [40, 10]] for t, v in FIXTURE_VALID.items()}
        with self.assertRaises(bp.PoolError):
            bp.build([self.tr], self.tmp / "p2", per_match=0, ruleset="v2",
                     placements=v2_placements(2001, valid=no_40_10))
        bad_map = {k: dict(v, w=64) for k, v in pls.items()}   # another map size
        with self.assertRaises(bp.PoolError):
            bp.build([self.tr], self.tmp / "p3", per_match=0, ruleset="v2", placements=bad_map)

    def test_v1_pool_has_no_placements(self):
        write_v1(self.tr / "g1000.jsonl", 1000)
        s = bp.build([self.tr], self.tmp / "pool", per_match=0)
        self.assertNotIn("placements", s)
        rows = [json.loads(x) for x in (self.tmp / "pool" / "pool.jsonl").read_text().splitlines()]
        self.assertEqual(len(rows), 1)
        self.assertNotIn("placement", rows[0]["state"])

    def test_mixed_rulesets_refused_or_filtered(self):
        write_gz(self.tr / "v2001.jsonl.gz", v2_game(2001))
        write_v1(self.tr / "g1000.jsonl", 1000)
        with self.assertRaises(bp.PoolError):
            bp.build([self.tr], self.tmp / "pool", per_match=0, placements=v2_placements(2001))
        s = bp.build([self.tr], self.tmp / "pool2", per_match=0, ruleset="v2", placements=v2_placements(2001))
        self.assertEqual(s["skipped"].get("other_ruleset"), 1)
        self.assertEqual(s["games"], 1)

    def test_no_checkpoints_counted(self):
        write_gz(self.tr / "v2001.jsonl.gz", v2_game(2001))
        s = bp.build([self.tr], self.tmp / "pool", per_match=0, ruleset="v2", placements=v2_placements(2001))
        self.assertEqual(s["skipped"], {"no_checkpoints": 1})
        self.assertEqual(s["rows"], 3)


class ScorerV2(unittest.TestCase):
    TOOLS = nb_score.tools_by_name(nb_score.load_tools("v2"))

    def state(self, **research):
        return v2_state(**research)

    def ok(self, name, args, state=None, tools=None):
        return nb_score.validate({"name": name, "arguments": args}, state or self.state(), tools or self.TOOLS)[:2]

    def test_v1_state_unchanged(self):
        s = nb_items.state_index(OBS_V1)
        self.assertFalse({"ruleset", "research", "expansion_spots"} & set(s))

    def test_v2_state(self):
        s = nb_items.state_index(v2_obs())
        self.assertEqual(s["ruleset"], "v2")
        self.assertEqual(s["research"], {"61": []})
        self.assertEqual(s["expansion_spots"], [[40, 10], [34, 33]])   # untaken sites only (informational)
        self.assertNotIn("placement", s)    # valid build tiles come from the sim (placements.py), not the observation

    def test_research(self):
        s = self.state(**{"61": ["mobility"]})
        self.assertEqual(self.ok("research", {"building": 61, "tech": "mobility"}, s), (True, ""))
        # armor is not startable at 61: the lab is researching overclock (the fixture), so the reason is busy
        self.assertEqual(self.ok("research", {"building": 61, "tech": "armor"}, s), (False, "busy"))
        self.assertEqual(self.ok("research", {"building": 999, "tech": "mobility"}, s), (False, "unknown_building"))
        self.assertEqual(nb_items.category({"tool": "research", "tech": "mobility"}, s), "research:mobility")

    def test_sweep_only_from_the_suits_hq(self):
        # game/data/v2/buildings.json: only the Suits hq (Corporate Tower) has "ability": "sweep". The fixture is a
        # Hackers state (Signal Den, no ability), so its hq cannot sweep.
        self.assertEqual(self.ok("use_ability", {"unit": 1, "ability": "sweep", "x": 30.0, "y": 30.0}),
                         (False, "no_ability"))
        suits = v2_obs()
        suits["faction"] = "suits"
        suits["own"]["hq"].update({"ability": "sweep", "ability_ready_in": 0})
        st = nb_items.state_index(suits)
        self.assertEqual(st["abilities"]["1"], {"ability": "sweep", "ready": True})
        self.assertEqual(self.ok("use_ability", {"unit": 1, "ability": "sweep", "x": 30.0, "y": 30.0}, st), (True, ""))
        suits["own"]["hq"]["ability_ready_in"] = 120
        self.assertEqual(self.ok("use_ability", {"unit": 1, "ability": "sweep", "x": 30.0, "y": 30.0},
                                 nb_items.state_index(suits)), (False, "not_ready"))
        v1 = dict(self.state())
        del v1["ruleset"]
        self.assertEqual(self.ok("use_ability", {"unit": 1, "ability": "sweep", "x": 30.0, "y": 30.0}, v1),
                         (False, "unknown_unit"))

    def test_v2_build_spots(self):
        # build validity is the placement set (the sim's rule): listed or not, a valid tile is valid and any other
        # tile is bad_spot. No listed-spot rule: a 3x3 type may go on an expansion site, a sensor only where allowed.
        ok = self.ok
        self.assertEqual(ok("build", {"unit": 120, "building": "sensor", "x": 30, "y": 31}), (True, ""))   # unlisted
        self.assertEqual(ok("build", {"unit": 120, "building": "sensor", "x": 31, "y": 31}), (False, "bad_spot"))
        self.assertEqual(ok("build", {"unit": 120, "building": "depot", "x": 40, "y": 10}), (True, ""))
        self.assertEqual(ok("build", {"unit": 120, "building": "depot", "x": 34, "y": 33}), (True, ""))
        self.assertEqual(ok("build", {"unit": 120, "building": "depot", "x": 50, "y": 50}), (True, ""))    # unlisted
        self.assertEqual(ok("build", {"unit": 120, "building": "depot", "x": 24, "y": 12}), (False, "bad_spot"))
        self.assertEqual(ok("build", {"unit": 120, "building": "barracks", "x": 40, "y": 10}), (True, ""))  # same rule
        self.assertEqual(ok("build", {"unit": 120, "building": "turret", "x": 50, "y": 50}), (False, "bad_spot"))
        self.assertEqual(ok("build", {"unit": 122, "building": "depot", "x": 40, "y": 10}), (False, "not_a_worker"))
        # a v2 state without its placement set is refused, not approximated
        with self.assertRaises(ValueError):
            ok("build", {"unit": 120, "building": "depot", "x": 40, "y": 10}, nb_items.state_index(v2_obs()))

    def test_tools_v2_is_the_games(self):
        self.assertEqual((HARNESS / "halo_task" / "tools_v2.json").read_bytes(),
                         (GAME_DIR / "ai" / "tools_v2.json").read_bytes())
        names = [t["function"]["name"] for t in nb_score.load_tools("v2")]
        self.assertEqual(len(names), 14)
        self.assertIn("research", names)
        self.assertNotIn("research", [t["function"]["name"] for t in nb_score.load_tools("v1")])

    def test_item_ruleset(self):
        self.assertEqual(nb_score.item_ruleset({}), "v1")
        self.assertEqual(nb_score.item_ruleset({"state": {"ruleset": "v2"}}), "v2")
        self.assertEqual(nb_score.item_ruleset({"prompt_opts": {"ruleset": "v2"}}), "v2")
        self.assertEqual(nb_score.item_ruleset({"ruleset": "v9"}), "v1")

    def test_agreement_uses_the_v2_tools(self):
        s = self.state(**{"61": ["mobility"]})
        ref = [{"tool": "research", "building": 61, "tech": "mobility"}]
        item = {"id": "x", "ruleset": "v2", "state": s, "reference": ref,
                "reference_intent": sorted(nb_items.intent(ref, s))}
        call = {"name": "research", "arguments": {"building": 61, "tech": "mobility"}}
        self.assertEqual(bc.agreement(item, [call], "PLAN: tech up"), 1.0)
        wrong = {"name": "research", "arguments": {"building": 61, "tech": "armor"}}   # not offered: refused
        self.assertEqual(bc.agreement(item, [wrong], "PLAN: tech up"), 0.0)
        build = {"name": "build", "arguments": {"unit": 120, "building": "depot", "x": 50, "y": 50}}   # legal, unlisted
        self.assertEqual(bc.agreement(dict(item, reference=[], reference_intent=["build:depot"]), [build], "PLAN: x"),
                         1.0)
        bare = copy.deepcopy(item)
        del bare["state"]["placement"]
        with self.assertRaises(ValueError):   # a v2 item without its placement set is refused, never approximated
            bc.agreement(bare, [call], "PLAN: tech up")


def _load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class GrpoRowsV2(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mgr = _load("make_grpo_rows_v2", HARNESS / "grpo_halo" / "make_grpo_rows.py")

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        write_gz(self.tmp / "tr" / "v2001.jsonl.gz", v2_game(2001))
        write_gz(self.tmp / "tr" / "v2004.jsonl.gz", v2_game(2004))
        bp.build([self.tmp / "tr"], self.tmp / "pool", per_match=0, ruleset="v2", placements=v2_placements(2001, 2004))
        self.items = [json.loads(x) for x in (self.tmp / "pool" / "pool.jsonl").read_text().splitlines()]

    def test_rows_and_manifest(self):
        import contextlib
        import io
        out = self.tmp / "rows.jsonl"
        with contextlib.redirect_stdout(io.StringIO()) as said:
            self.assertEqual(self.mgr.main([str(self.tmp / "pool"), "--out", str(out), "--ruleset", "v2"]), 0)
        self.assertIn("6 rows from 2 matches", said.getvalue())
        rows = [json.loads(x) for x in out.read_text().splitlines()]
        self.assertEqual(len(rows), 6)
        self.assertEqual(rows[0]["nb_system"], "RULES V2")
        item = json.loads(rows[0]["nb_item"])
        self.assertEqual(item["source"]["ruleset"], "v2")
        self.assertNotIn("messages", item)
        self.assertEqual(nb_items.item_ruleset(item), "v2")   # the placement set travels with the row
        man = json.loads(Path(str(out) + ".manifest.json").read_text())
        self.assertEqual((man["rows"], man["matches"], man["ruleset"]), (6, 2, "v2"))
        self.assertEqual(len(man["tools"]), 14)
        self.assertEqual(man["git_sha"], {"d04d009": 6})

    def test_refusals(self):
        chk = self.mgr.check_rules_only
        self.assertEqual(chk(self.items, "v2")["git_sha"], {"d04d009": 6})
        with self.assertRaises(SystemExit):
            chk(self.items, "v1")
        adv = copy.deepcopy(self.items)
        adv[0]["prompt_opts"] = dict(RECORD_V2, advisor=True)
        with self.assertRaises(SystemExit):
            chk(adv, "v2")
        two = copy.deepcopy(self.items)
        two[0]["messages"][0]["content"] = "OTHER RULES"
        with self.assertRaises(SystemExit):
            chk(two, "v2")
        shas = copy.deepcopy(self.items)
        shas[0]["git_sha"] = "be0e4bb"
        with self.assertRaises(SystemExit):
            chk(shas, "v2")
        unknown = copy.deepcopy(self.items)
        unknown[0]["git_sha"] = "unknown"          # league traces may say "unknown": not a second commit
        self.assertIn("unknown", chk(unknown, "v2")["git_sha"])
        bare = copy.deepcopy(self.items)
        del bare[0]["state"]["placement"]          # a v2 row without its valid build tiles: refused
        with self.assertRaises(SystemExit):
            chk(bare, "v2")


def _halo_stubs() -> dict[str, types.ModuleType]:
    """Just enough of Halo's modules for nb_env to import: the constructor and reset are what is tested."""
    class Base:
        def __init__(self, **kwargs):
            self.kwargs = kwargs

        def _init_trajectory(self, prompt, context, system_prompt=None):
            return {"prompt": prompt, "system": system_prompt}

    def mod(name, **attrs):
        m = types.ModuleType(name)
        m.__dict__.update(attrs)
        return m

    names = ["halo", "halo.environments", "halo.environments.episodes", "halo.inference", "halo.rewards"]
    out = {n: mod(n) for n in names}
    out["halo.environments.environment_base"] = mod("halo.environments.environment_base", AsyncEnvironmentBase=Base)
    out["halo.environments.episodes.episode_keys"] = mod(
        "halo.environments.episodes.episode_keys", COMPLETED_KEY="completed", CONTEXT_KEY="context",
        EPISODE_INVALID_KEY="invalid", EPISODE_INVALID_REASON_KEY="invalid_reason")
    out["halo.environments.episodes.episode_scoring"] = mod("halo.environments.episodes.episode_scoring",
                                                            EpisodeGrade=dict)
    class Message(dict):
        @staticmethod
        def tool(content, call_id, name):
            return Message(role="tool", content=content, tool_call_id=call_id, name=name)

    class Trajectory:
        def __init__(self, context=None):
            self.info, self.messages = {"context": context or {}}, []

        def add_message(self, m):
            self.messages.append(m)

    out["halo.environments.episodes.messages"] = mod("halo.environments.episodes.messages", Message=Message,
                                                     StepOutcome=dict, Trajectory=Trajectory)
    out["halo.inference.response"] = mod("halo.inference.response", ENGINE_CUT_FINISH_REASONS=("length",))
    out["halo.rewards.samples"] = mod("halo.rewards.samples", CUT_TOOL_CALLS_KEY="cut_tool_calls")
    return out


def load_nb_env():
    """grpo_halo/nb_env.py imported over the Halo stubs (sys.modules restored afterwards)."""
    stubs = _halo_stubs()
    saved = {k: sys.modules.get(k) for k in stubs}
    sys.modules.update(stubs)
    try:
        return _load("nb_env_v2", HARNESS / "grpo_halo" / "nb_env.py")
    finally:
        for k, v in saved.items():
            if v is None:
                sys.modules.pop(k, None)
            else:
                sys.modules[k] = v


def env_ctx(item: dict) -> dict:
    return {"nb_system": "RULES V2", "nb_item": json.dumps(item)}


def open_turn(env_mod, env, item: dict, calls: list[tuple[str, dict]]) -> tuple[list[str], int]:
    """nb_env's _open_turn on one reply of native calls: (the tool messages' contents, nb_invalid_calls)."""
    traj = env_mod.Trajectory(context=env_ctx(item))   # the stub's (nb_env imported it from the stubs)
    tcs = [{"id": f"c{i}", "function": {"name": n, "arguments": json.dumps(a)}} for i, (n, a) in enumerate(calls)]
    out = env._open_turn(traj, "PLAN: expand", {"tool_calls": tcs})
    assert isinstance(out, tuple), out
    return [m["content"] for m in traj.messages], traj.info["nb_invalid_calls"]


class NbEnvV2(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.env_mod = load_nb_env()

    def ctx(self, item):
        return env_ctx(item)

    def test_tools_by_ruleset(self):
        E = self.env_mod.NeonBrassDecisionEnvironment
        self.assertEqual(len(E().get_tools_schema()), 13)
        self.assertEqual(len(E(ruleset="v2").get_tools_schema()), 14)
        with self.assertRaises(ValueError):
            E(ruleset="v3")

    def test_reset_refuses_the_other_ruleset(self):
        E = self.env_mod.NeonBrassDecisionEnvironment
        v2item = {"id": "a", "ruleset": "v2", "state": {"ruleset": "v2", "placement": {"w": 1, "h": 1}}}
        v1item = {"id": "b", "state": {}}
        self.assertEqual(E(ruleset="v2")._reset_single([{"role": "user"}], self.ctx(v2item))["system"], "RULES V2")
        self.assertEqual(E()._reset_single([{"role": "user"}], self.ctx(v1item))["system"], "RULES V2")
        with self.assertRaises(ValueError):
            E(ruleset="v2")._reset_single([{"role": "user"}], self.ctx(v1item))
        with self.assertRaises(ValueError):
            E()._reset_single([{"role": "user"}], self.ctx(v2item))
        with self.assertRaises(ValueError):   # a v2 row without its placement set: refused at reset
            E(ruleset="v2")._reset_single([{"role": "user"}], self.ctx({"id": "c", "ruleset": "v2",
                                                                        "state": {"ruleset": "v2"}}))

    def test_build_validity_is_the_placement_set(self):
        env = self.env_mod.NeonBrassDecisionEnvironment(ruleset="v2")
        item = {"id": "v", "ruleset": "v2", "state": v2_state()}
        self.assertNotIn([50, 50], item["state"]["build_spots"])
        said, bad = open_turn(self.env_mod, env, item, [
            ("build", {"unit": 120, "building": "depot", "x": 50, "y": 50}),      # legal, not listed: ok
            ("build", {"unit": 120, "building": "depot", "x": 24, "y": 12}),      # not in the set
            ("build", {"unit": 120, "building": "barracks", "x": 50, "y": 50}),   # in the set, but the depot took it
            ("build", {"unit": 120, "building": "sensor", "x": 30, "y": 31})])
        self.assertEqual(said, ["ok", "error: bad_spot", "error: bad_spot", "ok"])
        self.assertEqual(bad, 2)


@unittest.skipUnless(GODOT, "godot not available")
class PoolPlacementsGodotTest(unittest.TestCase):
    """A short real v2 match (eval_items_v2.json's scripted players recording the v2 rules-only prompt, a non-eval
    seed) through build_pool: every chosen decision is re-run from its pool source with the three guards, every row
    carries its placement set, make_grpo_rows takes the pool, and nb_env accepts a legal build on a tile the state
    does not list and refuses an illegal one."""

    def test_short_match(self):
        import contextlib
        import io

        import run_batch
        tmp = Path(tempfile.mkdtemp())
        tr = tmp / "tr"
        (tr / "replays").mkdir(parents=True)
        job = run_batch.expand_jobs(json.loads((HARNESS / "batches" / "eval_items_v2.json").read_text()), tmp)[0]
        mid = "itest_pool_placements"
        cfg = dict(job["config"], seed=41, max_ticks=1200, match_id=mid, trace_path=str(tr / f"{mid}.jsonl"),
                   replay_path=str(tr / "replays" / f"{mid}.replay.json"))
        (tmp / "cfg.json").write_text(json.dumps(cfg))
        p = subprocess.run(run_batch.godot_cmd(GODOT, [f"--match={tmp / 'cfg.json'}"]), capture_output=True,
                           text=True, timeout=600)
        self.assertEqual(p.returncode, 0, p.stderr[-2000:])

        s = bp.build([tr], tmp / "pool", per_match=0, ruleset="v2", godot=GODOT, procs=1)
        pl = s["placements"]
        self.assertEqual((pl["games"], pl["games_without_checkpoints"], pl["decisions"]), (1, 0, s["rows"]))
        self.assertGreater(pl["checkpoints_verified"], 0)
        rows = [json.loads(x) for x in (tmp / "pool" / "pool.jsonl").read_text().splitlines()]
        self.assertGreater(len(rows), 20)
        for r in rows:   # each has its set, for its own map, with the reference's accepted builds inside it
            self.assertEqual(nb_items.item_ruleset(r), "v2")
        self.assertGreater(sum(len(r["state"]["accepted_builds"]) for r in rows), 0)

        mgr = _load("make_grpo_rows_itest", HARNESS / "grpo_halo" / "make_grpo_rows.py")
        out = tmp / "rows.jsonl"
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(mgr.main([str(tmp / "pool"), "--out", str(out), "--ruleset", "v2"]), 0)
        items = [json.loads(json.loads(x)["nb_item"]) for x in out.read_text().splitlines()]

        def case(it):
            """(worker, type, a valid tile the state does not list, an invalid tile), or None."""
            st = it["state"]
            pset = st["placement"]
            worker = next((int(u) for u, t in sorted(st["units"].items()) if t == "worker"), None)
            types_ = [t for t in st["build_types"] if t in pset["types"] and st.get("limits", {}).get(t, 1) > 0]
            if worker is None or not types_:
                return None
            bt, listed = types_[0], {tuple(xy) for xy in st["build_spots"]}
            tiles = [(x, y) for y in range(pset["h"]) for x in range(pset["w"])]
            good = next((xy for xy in tiles if nb_items.placement_ok(pset, bt, *xy) and xy not in listed), None)
            bad = next((xy for xy in tiles if not nb_items.placement_ok(pset, bt, *xy)), None)
            return (worker, bt, good, bad) if good and bad else None

        it, (worker, bt, good, bad) = next((it, c) for it in items for c in [case(it)] if c)
        env_mod = load_nb_env()
        env = env_mod.NeonBrassDecisionEnvironment(ruleset="v2")
        env._reset_single([{"role": "user"}], env_ctx(it))   # a v2 row with its set: accepted
        self.assertEqual(open_turn(env_mod, env, it, [("build", {"unit": worker, "building": bt, "x": good[0],
                                                                 "y": good[1]})]), (["ok"], 0))
        self.assertEqual(open_turn(env_mod, env, it, [("build", {"unit": worker, "building": bt, "x": bad[0],
                                                                 "y": bad[1]})]), (["error: bad_spot"], 1))


FAKE_SELFTEST = """#!/bin/sh
echo "Godot Engine v4.7.2.stable"
echo "$NB_FAKE_SUMMARY"
exit ${NB_FAKE_EXIT:-0}
"""


class SelftestGate(unittest.TestCase):
    def run_fake(self, summary, code=0):
        import branch_service as bs
        tmp = Path(tempfile.mkdtemp())
        exe = tmp / "godot"
        exe.write_text(FAKE_SELFTEST)
        exe.chmod(exe.stat().st_mode | stat.S_IEXEC)
        with open(os.devnull, "w") as null:
            old = sys.stdout, sys.stderr
            sys.stdout = sys.stderr = null
            try:
                return bs.selftest(str(exe), tmp, {"NB_FAKE_SUMMARY": summary, "NB_FAKE_EXIT": str(code)})
            finally:
                sys.stdout, sys.stderr = old

    def test_gate(self):
        self.assertEqual(self.run_fake("branch selftest: 68 passed, 0 failed (69.7 s)"), 0)
        self.assertEqual(self.run_fake("branch selftest: 66 passed, 2 failed (60.0 s)"), 1)
        self.assertEqual(self.run_fake("SCRIPT ERROR: Parse Error"), 1)   # Godot exits 0 on a parse error
        self.assertEqual(self.run_fake("branch selftest: 68 passed, 0 failed (1 s)", code=1), 1)


class HaloSyncGuard(unittest.TestCase):
    def test_plan_and_clash(self):
        sync = _load("sync_to_halo_v2", HARNESS / "halo_task" / "sync_to_halo.py")
        dest = Path(tempfile.mkdtemp())
        self.assertEqual(len(sync.grpo_halo_plan(dest)), 4)          # nothing there yet: all four go
        (dest / "grpo").mkdir()
        (dest / "grpo" / "nb_env.py").write_bytes((HARNESS / "grpo_halo" / "nb_env.py").read_bytes())
        self.assertEqual(len(sync.grpo_halo_plan(dest)), 4)          # already ours: fine
        (dest / "grpo" / "make_grpo_rows.py").write_text("# edited on the Halo side\n")
        with self.assertRaises(SystemExit):
            sync.grpo_halo_plan(dest)


if __name__ == "__main__":
    unittest.main()
