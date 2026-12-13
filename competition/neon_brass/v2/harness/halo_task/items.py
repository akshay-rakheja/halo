"""Neon Brass decision-eval items: build them from held-out game traces, sample fresh ones from a pool.

An item is one decision state of a game played on a reserved eval seed: the exact prompt the student
model gets (system + user), an index of the ids, spots and options that are valid in that state, and
the commands a reference player issued there. Stdlib only.

    python items.py build TRACE_DIR... --out-dir DIR [--n-eval 300] [--seed 0] [--min-tick T] [--placements FILE]
    python items.py generate --pool pool.jsonl --exclude eval.jsonl --n 300 --seed 7 --out fresh.jsonl

Ruleset v2 (docs/spec-v2.md): an item from a v2 game carries "ruleset": "v2" and "map", and its state index
carries "ruleset": "v2" plus the v2 options (research, abilities, unfinished sites; state_index_v2). The rule facts
the scorer needs (doctrines, count limits, which buildings fire) are read from the game data (game/data/v2,
--data-dir) when the item is built and stored in the item, so score.py needs no game data. Valid build tiles come
from the sim: placements.py re-runs each game to every decision and records, per buildable type, every top-left
tile the placement rule accepts; build --placements stores that set in the item (state["placement"]) and checks the
reference's accepted builds against it. Build v2 items and their placements from the same commit the games were
played on. A v1 item has no ruleset key and is built exactly as before. One item file never mixes rulesets. A v2
item must carry the rules-only prompt: one whose messages hold any of validate_sft.BANNED_RULES (advisor, cheat
sheet, per-turn cost line) is refused.

build --min-tick T leaves out decisions before tick T (early prompts repeat across games with the same map, faction
and seat, so they also turn up in training data; dedupe.py drops the exact repeats). build writes report.json in
--out-dir: the tick distribution of the pool and the eval sample, by TICK_BANDS.

No two sampled items share a prompt. Scripted games on seeds that share a map replay identically for long stretches,
so the pool holds the same state, under different ids, from several games. sample (build and generate) skips a
candidate whose user prompt matches one already drawn, by dedupe.py's keys: the sha256 of the user message text, or
the same sha256 after every run of digits becomes "#" (near). generate --exclude leaves out the excluded files' ids
and every item whose prompt matches one of theirs by either key, so a fresh draw never repeats an eval prompt under
another id.
"""
from __future__ import annotations

import argparse
import base64
import gzip
import json
import random
import sys
import zlib
from collections import defaultdict
from functools import lru_cache
from pathlib import Path

SKIP_TOOLS = ("note", "group")
WAIT_SHARE = 0.15          # at most this share of sampled items has a wait-only reference
PHASE_TICKS = (3000, 9000)  # early < 2:30 <= mid < 7:30 <= late (20 ticks per second)
RULESETS = ("v1", "v2")
TICK_BANDS = (600, 1200, 3000)   # report bands (ticks); the share of prompts repeated across games falls band by band
HERE = Path(__file__).resolve().parent
# game/data/v2 in the repo (harness/halo_task/..) and in the Halo submission copy (halo_task/ beside game/)
DATA_DIRS_V2 = (HERE.parent.parent / "game" / "data" / "v2", HERE.parent / "game" / "data" / "v2")
_RULES_V2: dict[str, dict] = {}


def load_rules_v2(data_dir: str | Path | None = None) -> dict:
    """{"buildings", "tech"} from game/data/v2 (the first of DATA_DIRS_V2 that exists, or data_dir)."""
    dirs = [Path(data_dir)] if data_dir else list(DATA_DIRS_V2)
    for d in dirs:
        if (d / "buildings.json").exists() and (d / "tech.json").exists():
            key = str(d.resolve())
            if key not in _RULES_V2:
                _RULES_V2[key] = {"buildings": json.loads((d / "buildings.json").read_text()),
                                  "tech": json.loads((d / "tech.json").read_text())}
            return _RULES_V2[key]
    raise FileNotFoundError(f"v2 game data (buildings.json, tech.json) not found in {[str(d) for d in dirs]}; pass --data-dir")


def _entries(table: dict) -> dict:
    return {k: v for k, v in table.items() if not k.startswith("_") and isinstance(v, dict)}


def tick_band(tick: int) -> str:
    """"0-599", "600-1199", "1200-2999" or "3000+" (TICK_BANDS)."""
    lo = 0
    for hi in TICK_BANDS:
        if int(tick) < hi:
            return f"{lo}-{hi - 1}"
        lo = hi
    return f"{lo}+"


def band_labels() -> list[str]:
    return [tick_band(lo) for lo in (0,) + TICK_BANDS]


def tick_report(items: list[dict]) -> dict:
    """Item count by tick band (and phase), with each band's share."""
    bands = {b: 0 for b in band_labels()}
    phases: dict[str, int] = {}
    for it in items:
        bands[tick_band(it["tick"])] += 1
        phases[it["phase"]] = phases.get(it["phase"], 0) + 1
    n = len(items)
    ticks = sorted(int(it["tick"]) for it in items)
    return {"items": n, "min_tick": ticks[0] if ticks else None, "median_tick": ticks[n // 2] if ticks else None,
            "by_tick_band": {b: {"items": c, "share": round(c / n, 4) if n else 0.0} for b, c in bands.items()},
            "by_phase": dict(sorted(phases.items()))}


def _banned_rules() -> tuple[str, ...]:
    """validate_sft.BANNED_RULES: strings a rules-only prompt never holds (validate_sft.py sits beside halo_task/
    in the repo and in the Halo submission copy)."""
    if str(HERE.parent) not in sys.path:
        sys.path.insert(0, str(HERE.parent))
    from validate_sft import BANNED_RULES
    return tuple(BANNED_RULES)


def rules_only_violation(messages: list[dict]) -> str:
    """The first banned string in the prompt's messages, or "" for a rules-only prompt."""
    banned = _banned_rules()
    for m in messages:
        text = m.get("content") if isinstance(m.get("content"), str) else json.dumps(m.get("content"))
        hit = next((b for b in banned if b in text), "")
        if hit:
            return hit
    return ""


def check_rules_only(items: list[dict]) -> None:
    """Refuse v2 items whose prompt is not rules-only (v1 items, advisor and all, are left as they are)."""
    for it in items:
        if it.get("ruleset", "v1") != "v1":
            hit = rules_only_violation(it["messages"])
            if hit:
                raise ValueError(f"item {it.get('id')}: a {it['ruleset']} item must use the rules-only prompt, "
                                 f"and this one contains {hit!r}")


def own_units(obs: dict) -> list[dict]:
    """Own units one row per unit; groups (spec §9: {type, count, ids, states}) expand per id."""
    out = []
    for u in obs.get("own", {}).get("units", []):
        if "ids" not in u:
            out.append(u)
            continue
        states = [k for k, n in (u.get("states") or {}).items() for _ in range(int(n))]
        for i, uid in enumerate(u["ids"]):
            out.append({"id": int(uid), "type": u.get("type", ""), "state": states[i] if i < len(states) else "unknown"})
    return out


def state_index(obs: dict) -> dict:
    """What a command may reference in this state. A v2 observation (it carries "ruleset": "v2"; a v1 one has
    no such key) gets state_index_v2."""
    if obs.get("ruleset") == "v2":
        return state_index_v2(obs)
    own = obs.get("own", {})
    units = own_units(obs)
    buildings = {}
    hq = own.get("hq") or {}
    if hq:
        buildings[str(int(hq["id"]))] = {"type": "hq", "done": True}
    for b in own.get("buildings", []):
        buildings[str(int(b["id"]))] = {"type": b.get("type", ""), "done": bool(b.get("done", True))}
    av = obs.get("available", {})
    spots = [list(map(int, s)) for ss in (av.get("build_spots") or {}).values() for s in ss]
    mp = obs.get("map", {})
    return {
        "map": [int(mp.get("w", 64)), int(mp.get("h", 64))],
        "own_start": mp.get("your_start"), "enemy_start": mp.get("enemy_start"),
        "brass": int(obs.get("resources", {}).get("brass", 0)),
        "units": {str(int(u["id"])): u.get("type", "") for u in units},
        "idle_workers": [int(u["id"]) for u in units if u.get("type") == "worker" and u.get("state") == "idle"],
        "buildings": buildings,
        "trainable": {str(k): list(v) for k, v in (av.get("train") or {}).items()},
        "build_types": list(av.get("build") or []),
        "build_spots": spots,
        "enemies": [int(e["id"]) for e in obs.get("visible_enemies", []) if "id" in e],
        "enemy_buildings": [int(e["id"]) for e in obs.get("known_enemy_buildings", [])],
        "nodes": [int(r["id"]) for r in obs.get("visible_resources", []) if int(r.get("amount", 1)) > 0],
        "threats_near_hq": int(obs.get("summary", {}).get("threats_near_hq", 0)),
    }


def state_index_v2(obs: dict, rules: dict | None = None, enemy_faction: str | None = None) -> dict:
    """The v1 index plus what v2 commands may reference (docs/spec-v2.md §5, §7, §8). From the observation:
    - buildings: also the top-left tile and builder of an unfinished one (resume) and a lab's running research;
    - build_spots: the flat list of listed spots as in v1 (informational: the placement set decides validity);
    - expansion_spots: top-left x,y of the free expansion sites the observation lists (informational);
    - research: available.research, {lab id: techs startable now (every rule but brass, as the sim lists it)};
    - tech: done, researching and the chosen doctrine;
    - abilities: {id: {ability, ready}} for own units and buildings (the hq for sweep) that have one now;
    - enemy_types: {id: type} of visible enemies.
    From the game data (rules = load_rules_v2() when not given):
    - limits: {building type: how many more may be started} for buildable types with a count limit;
    - doctrines: the exclusive techs;
    - armed_types: building types of the enemy's faction that fire (jam targets; both factions when not known).
    Valid build tiles are not in the observation; item_from_decision adds them from the sim (placements.py)."""
    rules = rules or load_rules_v2()
    bdata, tdata = _entries(rules["buildings"]), _entries(rules["tech"])
    obs1 = {k: v for k, v in obs.items() if k != "ruleset"}
    st = {"ruleset": "v2"}
    st.update(state_index(obs1))
    own = obs.get("own", {})
    hq = own.get("hq") or {}
    for b in own.get("buildings", []):
        e = st["buildings"][str(int(b["id"]))]
        if not e["done"] and isinstance(b.get("tile"), list) and len(b["tile"]) == 2:
            e["tile"] = [int(b["tile"][0]), int(b["tile"][1])]
            e["builder"] = int(b["builder"]) if b.get("builder") is not None else None
        if isinstance(b.get("researching"), dict):
            e["researching"] = str(b["researching"].get("tech", ""))
    av = obs.get("available", {})
    # the sim counts own buildings of the type alive, finished or not (and commands queued before, as in one reply)
    have = defaultdict(int)
    for b in st["buildings"].values():
        have[b["type"]] += 1
    st["limits"] = {k: int(v["max_count"]) - have[k] for k, v in sorted(bdata.items())
                    if v.get("buildable") and int(v.get("max_count", 0)) > 0}
    st["research"] = {str(k): list(v) for k, v in (av.get("research") or {}).items()}
    # free expansion sites (a drop-off's top-left), as the observation lists them; informational only: whether a
    # build tile is valid is decided by the placement set
    st["expansion_spots"] = [[int(e["x"]), int(e["y"])] for e in av.get("expansions") or []
                             if e.get("taken") in (None, "", "none")]
    tech = obs.get("tech") or {}
    st["tech"] = {"done": list(tech.get("done") or []),
                  "researching": [str(r.get("tech", "")) for r in tech.get("researching") or []],
                  "doctrine": tech.get("doctrine")}
    st["doctrines"] = sorted(k for k, v in tdata.items() if v.get("doctrine"))
    abil = {}
    for e in ([hq] if hq else []) + list(own.get("buildings", [])) + own_units(obs):
        if e.get("ability"):
            abil[str(int(e["id"]))] = {"ability": str(e["ability"]), "ready": int(e.get("ability_ready_in", 0)) <= 0}
    st["abilities"] = abil
    st["enemy_types"] = {str(int(e["id"])): str(e.get("type", "")) for e in obs.get("visible_enemies", []) if "id" in e}
    st["armed_types"] = sorted(k for k, v in bdata.items() if any(
        float(fe.get("dmg", v.get("dmg", 0)) or 0) > 0 for f, fe in v.items()
        if isinstance(fe, dict) and (enemy_faction is None or f == enemy_faction)))
    return st


def _near_home(state: dict, x: float, y: float) -> bool:
    home, away = state.get("own_start"), state.get("enemy_start")
    if not home or not away:
        return True
    dh = (x - home[0]) ** 2 + (y - home[1]) ** 2
    da = (x - away[0]) ** 2 + (y - away[1]) ** 2
    return dh <= da


def category(cmd: dict, state: dict) -> str | None:
    """Coarse intent of a command, the unit of agreement: gather, train:<unit>, build:<type>,
    army:<engage|move>:<home|away>, workers:<...>, set_rally, cancel, ability:<name>, wait;
    v2 adds research:<tech> (an upgrade or the doctrine, like train:<unit>) and ability:jam / ability:sweep."""
    t = cmd.get("tool", "")
    if t in SKIP_TOOLS:
        return None
    if t == "train":
        return f"train:{cmd.get('unit', '')}"
    if t == "build":
        return f"build:{cmd.get('building', '')}"
    if t == "research":
        return f"research:{cmd.get('tech', '')}"
    if t == "use_ability":
        return f"ability:{cmd.get('ability', '')}"
    if t in ("attack", "attack_move", "move", "stop"):
        types = {state["units"].get(str(u), "") for u in cmd.get("units", [])}
        who = "workers" if types == {"worker"} else "army"
        if t == "stop":
            return f"{who}:stop"
        if "x" in cmd and "y" in cmd:
            side = "home" if _near_home(state, float(cmd["x"]), float(cmd["y"])) else "away"
        else:
            side = "target"
        return f"{who}:{'move' if t == 'move' else 'engage'}:{side}"
    return t


def intent(cmds: list[dict], state: dict) -> set[str]:
    """Set of categories of a decision; {"wait"} when it issues nothing else."""
    cats = {c for c in (category(x, state) for x in cmds) if c}
    rest = cats - {"wait"}
    return rest if rest else ({"wait"} if "wait" in cats else set())


def without_advisor(messages: list[dict]) -> list[dict]:
    """The prompt as an LLM with advisor off gets it: the user message without its ADVISOR block
    (the game's system prompt does not change with the advisor)."""
    out = [dict(m) for m in messages]
    lines = out[-1]["content"].split("\n")
    keep, skipping = [], False
    for ln in lines:
        if ln.startswith("ADVISOR ("):
            skipping = True
        elif skipping and ln.startswith("Your move:"):
            skipping = False
        if not skipping:
            keep.append(ln)
    out[-1]["content"] = "\n".join(keep)
    return out


def phase(tick: int) -> str:
    return "early" if tick < PHASE_TICKS[0] else ("mid" if tick < PHASE_TICKS[1] else "late")


def _decisions(path: Path):
    start, rows = None, []
    with (gzip.open(path, "rt") if path.name.endswith(".gz") else open(path)) as f:
        for line in f:
            if not line.strip():
                continue
            r = json.loads(line)
            if r.get("type") == "match_start":
                start = r
            elif r.get("type") == "decision":
                rows.append(r)
    return start, rows


def ruleset_of(start: dict, d: dict | None = None) -> str:
    """The game's ruleset: match_start config, the decision's observation and prompt_meta must agree; none says
    it means v1."""
    d = d or {}
    said = {str(r) for r in ((start.get("config") or {}).get("ruleset"), (d.get("obs") or {}).get("ruleset"),
                             (d.get("prompt_meta") or {}).get("ruleset")) if r}
    if len(said) > 1 or not said <= set(RULESETS):
        raise ValueError(f"{start.get('match_id', '?')}: conflicting or unknown ruleset {sorted(said)}")
    return said.pop() if said else "v1"


def enemy_faction_of(start: dict, player: int) -> str | None:
    facs = start.get("factions") or [(p or {}).get("faction") for p in (start.get("config") or {}).get("players") or []]
    return str(facs[1 - player]) if len(facs) == 2 and player in (0, 1) and facs[1 - player] else None


def placement_key(match_id: str, player: int, tick: int) -> tuple[str, int, int]:
    return str(match_id), int(player), int(tick)


def load_placements(paths: list[str | Path]) -> dict[tuple[str, int, int], dict]:
    """placements.py output lines by (match_id, player, tick)."""
    out = {}
    for p in paths:
        for r in read_jsonl(p):
            out[placement_key(r["match_id"], r["player"], r["tick"])] = {k: r[k] for k in ("w", "h", "types", "masks")}
    return out


@lru_cache(maxsize=4096)
def _mask_bits(mask: str) -> bytes:
    return zlib.decompress(base64.b64decode(mask))


def class_size(cls: str) -> tuple[int, int]:
    """A placement class's footprint: "3x3" or "2x2:turret" -> (w, h)."""
    w, _, h = cls.split(":")[0].partition("x")
    return int(w), int(h)


def placement_ok(placement: dict, building: str, x: int, y: int) -> bool:
    """Whether the sim's placement rule accepts building's top-left at tile x, y in this state."""
    cls = placement["types"].get(building)
    w, h = int(placement["w"]), int(placement["h"])
    if cls is None or not (0 <= x < w and 0 <= y < h):
        return False
    k = y * w + x
    return bool(_mask_bits(placement["masks"][cls])[k >> 3] >> (k & 7) & 1)


def is_resume(state: dict, building: str, x: int, y: int) -> bool:
    """A build at the top-left tile of an own unfinished building of that type resumes it."""
    return any(not b["done"] and b["type"] == building and b.get("tile") == [x, y] for b in state["buildings"].values())


def check_placement(item_id: str, state: dict) -> None:
    """Cross-check of a v2 item's placement set against the observation and the game's own verdicts: every type the
    observation lists as buildable has a class, and every build the game accepted for the reference in this state
    (a resumed site aside) is a valid tile of the set. A failure means the set is not this state's."""
    pl = state["placement"]
    missing = [t for t in state["build_types"] if t not in pl["types"]]
    if missing:
        raise ValueError(f"item {item_id}: buildable {missing} but the placement set has no class for them")
    if [int(pl["w"]), int(pl["h"])] != state["map"]:
        raise ValueError(f"item {item_id}: placement set for a {pl['w']}x{pl['h']} map, the state's map is {state['map']}")
    bad = [b for b in state["accepted_builds"] if not is_resume(state, *b) and not placement_ok(pl, *b)]
    if bad:
        raise ValueError(f"item {item_id}: the game accepted the reference's builds {bad}, but the placement set "
                         f"rejects them: it was not computed from this state")


def item_from_decision(start: dict, d: dict, rules: dict | None = None, placement: dict | None = None) -> dict | None:
    """rules: the v2 game data (load_rules_v2), read from the default data folder when None. placement: the
    decision's valid build tiles (placements.py); a v2 item needs it (item_ruleset refuses one without)."""
    pm = d.get("prompt_meta") or {}
    if not pm.get("user_prompt") or not pm.get("system_prompt"):
        return None
    ruleset = ruleset_of(start, d)
    if ruleset == "v2":
        state = state_index_v2(d["obs"], rules, enemy_faction_of(start, int(d["player"])))
    else:
        state = state_index(d["obs"])
    ok = d.get("results") or [{}] * len(d.get("commands", []))
    ref = [c for c, r in zip(d.get("commands", []), ok) if c.get("tool") not in SKIP_TOOLS and r.get("ok", True)]
    if not ref:
        return None
    if ruleset == "v2":
        # The builds the game accepted for the reference in this very state: the cross-check of the placement set.
        state["accepted_builds"] = [[c["building"], int(c["x"]), int(c["y"])] for c, r in zip(d.get("commands", []), ok)
                                    if c.get("tool") == "build" and r.get("ok") is True]
        if placement is not None:
            state["placement"] = placement
            check_placement(f"{start.get('match_id', '?')}:p{d['player']}:t{d['tick']}", state)
    item = {
        "id": f"{start.get('match_id', '?')}:p{d['player']}:t{d['tick']}",
        "seed": int(start.get("seed", 0)), "match_id": start.get("match_id", ""), "player": int(d["player"]),
        "tick": int(d["tick"]), "phase": phase(int(d["tick"])), "faction": d["obs"].get("faction", ""),
        "messages": [{"role": "system", "content": pm["system_prompt"]}, {"role": "user", "content": pm["user_prompt"]}],
        "prompt_opts": pm.get("prompt_opts", {}),
        "state": state,
        "reference": ref,
        "reference_intent": sorted(intent(ref, state)),
        "reference_source": str(d.get("controller", "")) + (":teacher" if pm.get("teacher") else ""),
    }
    if ruleset != "v1":
        item["ruleset"] = ruleset
        item["map"] = str((d["obs"].get("map") or {}).get("name") or (start.get("config") or {}).get("map") or "")
        check_rules_only([item])
    return item


def item_ruleset(item: dict) -> str:
    """An item's ruleset (no key: v1). Its state index must say the same, and a v2 item must carry its valid build
    tiles (state["placement"], placements.py)."""
    rs = item.get("ruleset", "v1")
    if (item.get("state") or {}).get("ruleset", "v1") != rs:
        raise ValueError(f"item {item.get('id')}: ruleset {rs} but its state index says {item['state'].get('ruleset', 'v1')}")
    if rs == "v2" and not isinstance(item["state"].get("placement"), dict):
        raise ValueError(f"item {item.get('id')}: a v2 item needs its valid build tiles (state.placement); build items "
                         f"with placements.py and items.py build --placements")
    return rs


def items_ruleset(items: list[dict]) -> str:
    """The one ruleset of a list of items; a mixed list is refused."""
    rs = sorted({item_ruleset(it) for it in items})
    if len(rs) > 1:
        raise ValueError(f"items mix rulesets {rs}; build and score one ruleset per item file")
    return rs[0] if rs else "v1"


def trace_files(p: Path) -> list[Path]:
    """A trace file, or every trace under a folder (.jsonl, and .jsonl.gz as in compressed folders such as
    traces/league_v2r_g1)."""
    return [p] if p.is_file() else sorted(list(p.rglob("*.jsonl")) + list(p.rglob("*.jsonl.gz")))


def build_pool(paths: list[Path], eval_seeds: tuple[int, int] | None, data_dir: str | Path | None = None,
               placements: dict | None = None) -> list[dict]:
    """Items from every recorded decision of the traces. data_dir: the v2 game data (default: game/data/v2).
    placements: load_placements() of placements.py run on the same traces (required for v2 games)."""
    files = [q for p in paths for q in trace_files(p)]
    pool, rules = [], (load_rules_v2(data_dir) if data_dir else None)
    for f in files:
        start, decs = _decisions(f)
        if start is None:
            continue
        seed = int(start.get("seed", 0))
        if eval_seeds and not (eval_seeds[0] <= seed <= eval_seeds[1]):
            raise ValueError(f"{f}: seed {seed} is not a reserved eval seed {eval_seeds}; items must come from held-out games")
        v2 = ruleset_of(start) == "v2"
        if v2 and rules is None:
            rules = load_rules_v2()
        if v2 and placements is None:
            raise ValueError(f"{f}: a v2 game; run placements.py on these traces and pass --placements")
        for d in decs:
            pl = None
            if v2:
                key = placement_key(start.get("match_id", ""), d["player"], d["tick"])
                pl = placements.get(key)
                if pl is None and (d.get("prompt_meta") or {}).get("user_prompt"):
                    raise ValueError(f"{f}: no placement line for {key}; run placements.py on these traces")
            it = item_from_decision(start, d, rules, pl)
            if it:
                pool.append(it)
    items_ruleset(pool)
    return pool


def prompt_keys(item: dict) -> tuple[tuple[str, str], tuple[str, str]] | None:
    """The item's user-prompt keys as dedupe.py matches prompts: ("exact", sha256 of the user message text) and
    ("near", the sha256 after every run of digits becomes "#"); None for an item without a user message. dedupe.py
    sits beside items.py in the repo and in the Halo submission copy (it imports items, so it is loaded here)."""
    if str(HERE) not in sys.path:
        sys.path.insert(0, str(HERE))
    from dedupe import near_hash, prompt_hash, user_text
    text = user_text(item)
    return None if text is None else (("exact", prompt_hash(text)), ("near", near_hash(text)))


def prompt_key_set(items: list[dict]) -> set[tuple[str, str]]:
    """Every exact and near prompt key of the items (sample's exclude_prompts)."""
    return {k for it in items for k in (prompt_keys(it) or ())}


def sample(pool: list[dict], n: int, seed: int, exclude: set[str] = frozenset(),
           exclude_prompts: set[tuple[str, str]] = frozenset(), stats: dict | None = None) -> list[dict]:
    """n items drawn round-robin over (phase, main intent) strata; wait-only items capped at WAIT_SHARE.
    A candidate is skipped when its exact or near prompt key (prompt_keys) is in exclude_prompts or belongs to an item
    already drawn, so no two drawn items share a prompt. Items in exclude (ids) never enter the strata. stats, when
    given, gets the number of candidates skipped as repeats of a drawn prompt and as excluded prompts."""
    rng = random.Random(seed)
    strata = defaultdict(list)
    for it in pool:
        if it["id"] in exclude:
            continue
        main = sorted(it["reference_intent"])[0] if it["reference_intent"] else "none"
        strata[(it["phase"], main.split(":")[0])].append(it)
    for v in strata.values():
        rng.shuffle(v)
    keys = sorted(strata)
    rng.shuffle(keys)
    out, n_wait, max_wait = [], 0, int(n * WAIT_SHARE)
    drawn: set[tuple[str, str]] = set()
    skipped = {"repeat_prompt": 0, "excluded_prompt": 0}
    while len(out) < n and any(strata[k] for k in keys):
        for k in keys:
            if len(out) >= n:
                break
            while strata[k]:
                it = strata[k].pop()
                wait_only = it["reference_intent"] == ["wait"]
                if wait_only and n_wait >= max_wait:
                    continue
                pk = prompt_keys(it) or ()
                if any(x in exclude_prompts for x in pk):
                    skipped["excluded_prompt"] += 1
                    continue
                if any(x in drawn for x in pk):
                    skipped["repeat_prompt"] += 1
                    continue
                if wait_only:
                    n_wait += 1
                out.append(it)
                drawn.update(pk)
                break
    if stats is not None:
        stats.update(skipped)
    return out


def read_jsonl(path: str | Path) -> list[dict]:
    with open(path) as f:
        return [json.loads(x) for x in f if x.strip()]


def write_jsonl(path: str | Path, rows: list[dict]) -> int:
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False, separators=(",", ":")) + "\n")
    return len(rows)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build", help="traces of held-out games -> pool.jsonl + eval.jsonl")
    b.add_argument("paths", nargs="+")
    b.add_argument("--out-dir", required=True)
    b.add_argument("--n-eval", type=int, default=300)
    b.add_argument("--seed", type=int, default=0)
    b.add_argument("--eval-seeds", default="900000-909999", help="reserved seed range the games must use ('' = any)")
    b.add_argument("--data-dir", default=None, help="v2 game data folder (default: game/data/v2 of this checkout); "
                                                    "use the commit the games were played on")
    b.add_argument("--min-tick", type=int, default=0, help="leave out decisions before this tick (default 0: keep all)")
    b.add_argument("--placements", nargs="*", default=None, help="placements.py output for these traces (v2 games)")
    g = sub.add_parser("generate", help="fresh items from the pool, disjoint from --exclude by id and by prompt "
                                        "(exact or near)")
    g.add_argument("--pool", required=True)
    g.add_argument("--exclude", nargs="*", default=[])
    g.add_argument("--n", type=int, default=300)
    g.add_argument("--seed", type=int, required=True)
    g.add_argument("--out", required=True)
    a = ap.parse_args(argv)
    if a.cmd == "build":
        rng = tuple(int(x) for x in a.eval_seeds.split("-")) if a.eval_seeds else None
        pool = build_pool([Path(p) for p in a.paths], rng, a.data_dir,
                          load_placements(a.placements) if a.placements else None)
        below = 0
        if a.min_tick > 0:
            kept = [it for it in pool if it["tick"] >= a.min_tick]
            below, pool = len(pool) - len(kept), kept
        out = Path(a.out_dir)
        write_jsonl(out / "pool.jsonl", pool)
        rows = sample(pool, a.n_eval, a.seed)
        n = write_jsonl(out / "eval.jsonl", rows)
        ruleset = items_ruleset(pool)
        report = {"ruleset": ruleset, "min_tick": a.min_tick, "below_min_tick": below,
                  "pool": tick_report(pool), "eval": tick_report(rows)}
        (out / "report.json").write_text(json.dumps(report, indent=2) + "\n")
        for name in ("pool", "eval"):
            bands = report[name]["by_tick_band"]
            print(f"{name}: " + ", ".join(f"{b} {v['items']} ({v['share']:.0%})" for b, v in bands.items()), file=sys.stderr)
        info = {"pool": len(pool), "eval": n, "games": len({i["match_id"] for i in pool}), "out_dir": str(out)}
        if ruleset != "v1":
            info["ruleset"] = ruleset
        print(json.dumps(info))
    else:
        excl_rows = [r for p in a.exclude for r in read_jsonl(p)]
        excl, excl_prompts = {r["id"] for r in excl_rows}, prompt_key_set(excl_rows)
        pool = read_jsonl(a.pool)
        items_ruleset(pool)
        check_rules_only(pool)
        st: dict = {}
        rows = sample(pool, a.n, a.seed, excl, excl_prompts, st)
        n = write_jsonl(a.out, rows)
        print(json.dumps({"fresh": n, "excluded": len(excl), "skipped_excluded_prompt": st["excluded_prompt"],
                          "skipped_repeat_prompt": st["repeat_prompt"], "out": a.out}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
