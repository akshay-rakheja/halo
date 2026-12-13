#!/usr/bin/env python3
"""Scripted-variant league: many differently tuned scripted bots play each other; the paced ones record the
rules-only prompt an LLM in their seat would see, so their winning turns become SFT rows with no strategy text.

    # 1. a batch of N games between sampled variants (random sides, training seeds only)
    python3 harness/variant_league.py gen --variants 100 --games 2000 --out harness/batches/league_v1.json
    python3 harness/run_batch.py harness/batches/league_v1.json --resume
    # 2. ratings (Bradley-Terry, Elo scale, scripted normal = 1000) from the finished games
    python3 harness/variant_league.py rate harness/batches/league_v1.json traces/league_v1 --out traces/league_v1/ratings.json
    # 2b. next generation: the best paced variants survive, mutants fill the pool, more games vs strong opponents
    python3 harness/variant_league.py gen --parent-batch harness/batches/league_v1.json \
        --parent-ratings traces/league_v1/ratings.json --keep 15 --opp-top 15 --anchor-frac 0.3 --prefix w \
        --seed-start 21000 --out harness/batches/league_v2.json
    #    (rate takes several "batch trace_dir" pairs to rate generations together)
    # 3. SFT rows: winning turns of recorded seats, against opponents at or above a rating
    python3 harness/halo_export.py traces/league_v1 --winner-only --controller-type scripted --plan-placement split \
        --thinking-style none --out exports/league_v1_raw.jsonl
    python3 harness/variant_league.py select harness/batches/league_v1.json traces/league_v1/ratings.json \
        exports/league_v1_raw.jsonl --min-opp-elo 900 --out exports/league_v1.jsonl

Variants are drawn from archetypes (rush, boom, tank, turtle, raider, wild) over the scripted bot's knobs
(game/ai/scripted_bot.gd LEVELS); the fixed easy/normal/hard levels join the pool as rating anchors. A "paced"
variant decides only every `every` ticks, like a local LLM (Gemma 4 E2B on a Mac: median ~100 ticks between
decisions), and records the prompt; fast variants (every 10-40) are opponents only. `select` strips wait() calls:
the student's pace comes from its own latency, not from waits copied from a bot. Stdlib only.

Ruleset v2 (docs/spec-v2.md §10): `gen --ruleset v2` draws variants from the v2 archetype table (V2_ARCHETYPES:
rush, timing, boom, turtle, one tech archetype per doctrine, masts, harass, adaptive, wild) over the v2 bot's knobs;
base_config says ruleset v2 and each game's map is maps[seed % len] (rules.map_pool unless --maps). --diverse,
--parent-batch (evolve) and --rematch work the same way. A league never mixes rulesets: rate refuses mixed batches and
writes "ruleset" into a v2 table; evolve, rematch and select refuse a parent, ratings or batch of another ruleset.
`--voi` (either ruleset) appends value-of-information games: omniscient vs fogged twins against common opponents and
adaptive variants vs each fixed archetype; omniscient games are never rated and record no prompt.

    python3 harness/variant_league.py gen --ruleset v2 --variants 120 --games 3000 --anchor-frac 0.2 --voi \
        --seed-start 40000 --out harness/batches/league_v2r_g1.json
"""
from __future__ import annotations

import argparse
import copy
import hashlib
import json
import math
import random
import re
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from common import GAME_DIR, batch_ruleset, is_eval_seed, iter_trace_files, read_jsonl  # noqa: E402

ANCHORS = ("easy", "normal", "hard")
ORDERS = (["hackers", "suits"], ["suits", "hackers"])
RULES_PROMPT = {"rules": True, "native_tools": True, "plan": True, "max_commands": 12, "advisor": False}
# Ruleset v2's rules-only prompt for recording seats: v1's options plus the ruleset (the AI lane's prompt builder reads
# obs.ruleset; the option makes the trace's prompt_opts say which rules text was recorded).
RULES_PROMPT_V2 = {**RULES_PROMPT, "ruleset": "v2"}
OMNI_SUFFIX = "+omni"   # seat name of a variant's omniscient twin in value-of-information games (spec-v2 §10)
PACED_EVERY = (60, 80, 100, 100, 120, 150)   # ticks between decisions, weighted toward Gemma's local ~100
FAST_EVERY = (10, 20, 40)

# Knob ranges per archetype: (lo, hi) ints/floats are uniform, lists pick one, a bare value is fixed. The last five
# knobs (target, harass, tank_ratio, stage_fwd, all_in) are the scripted bot's strategy options beyond its levels.
_COMMON = {"reissue": (40, 300), "queue_depth": (1, 3), "defend_radius": (8.0, 20.0), "retreat_frac": (0.0, 0.45),
           "regroup": [True, False], "value_compare": [True, False], "carry_scaled_workers": [True, False],
           "hijack": [True, False], "pull_workers": [False, False, True], "focus_hq": [True, True, False],
           "tank_pref": [False, False, True], "scout_at": [-1, 900, 1500, 2400, 4000],
           "target": ["hq", "hq", "economy", "army"], "harass": [0, 0, 0, 2, 3], "harass_at": (1200, 4800),
           "tank_ratio": [-1.0, -1.0, 0.2, 0.4], "stage_fwd": (5.0, 12.0), "all_in": [False, False, False, True]}
ARCHETYPES = {
    "rush": {"workers": (6, 9), "barracks_at": (4, 6), "max_barracks": (2, 3), "max_factory": 1,
             "factory_at": [9000, 99999], "first_wave": (4, 7), "wave_growth": (0, 2), "attack_after": (1200, 2400),
             "advantage": (0.0, 0.6), "retreat_frac": (0.0, 0.2), "focus_hq": True, "tank_ratio": -1.0},
    "boom": {"workers": (14, 20), "barracks_at": (7, 10), "max_barracks": (2, 4), "max_factory": (1, 2),
             "factory_at": (2400, 4800), "first_wave": (12, 20), "wave_growth": (3, 6), "attack_after": (4800, 8400),
             "advantage": (0.8, 1.5), "retreat_frac": (0.2, 0.4), "regroup": True, "all_in": False},
    "tank": {"workers": (10, 16), "barracks_at": (5, 7), "max_barracks": 1, "max_factory": (2, 4),
             "factory_at": (1200, 2400), "tank_pref": True, "tank_ratio": (0.6, 1.0), "first_wave": (5, 10),
             "wave_growth": (1, 3), "attack_after": (3000, 6000), "advantage": (0.5, 1.3)},
    "turtle": {"workers": (12, 18), "barracks_at": (6, 8), "max_barracks": (2, 3), "max_factory": (1, 2),
               "factory_at": (2400, 6000), "defend_radius": (18.0, 24.0), "first_wave": (14, 22), "stage_fwd": (3.0, 6.0),
               "wave_growth": (2, 5), "attack_after": (7200, 12000), "advantage": (1.2, 2.0), "pull_workers": True},
    "raider": {"workers": (10, 14), "barracks_at": (5, 7), "max_barracks": (1, 3), "max_factory": 1,
               "factory_at": (3000, 7200), "hijack": True, "scout_at": [600, 900, 1500], "first_wave": (6, 10),
               "wave_growth": (1, 3), "attack_after": (2400, 4800), "advantage": (0.3, 1.0), "target": "economy"},
    "harasser": {"workers": (10, 16), "barracks_at": (4, 7), "max_barracks": (2, 3), "max_factory": (1, 2),
                 "factory_at": (2400, 9000), "harass": (2, 6), "harass_at": (900, 3000), "hijack": True,
                 "first_wave": (8, 16), "wave_growth": (2, 4), "attack_after": (4200, 9000), "advantage": (0.6, 1.5)},
    "hunter": {"workers": (10, 16), "barracks_at": (5, 8), "max_barracks": (2, 3), "max_factory": (1, 2),
               "factory_at": (1800, 5000), "target": "army", "first_wave": (8, 14), "wave_growth": (1, 4),
               "attack_after": (2400, 6000), "advantage": (0.8, 1.6), "regroup": True, "retreat_frac": (0.2, 0.45)},
    "allin": {"workers": (5, 9), "barracks_at": (3, 6), "max_barracks": (2, 4), "max_factory": [1, 1, 2],
              "factory_at": [3600, 99999], "all_in": True, "first_wave": (6, 14), "wave_growth": (0, 2),
              "attack_after": (1500, 3600), "advantage": (0.0, 0.8), "retreat_frac": 0.0, "stage_fwd": (10.0, 18.0)},
    "forward": {"workers": (10, 16), "barracks_at": (5, 8), "max_barracks": (2, 3), "max_factory": (1, 2),
                "factory_at": (2400, 6000), "stage_fwd": (14.0, 22.0), "first_wave": (6, 12), "wave_growth": (1, 3),
                "attack_after": (2400, 5400), "advantage": (0.4, 1.2), "defend_radius": (8.0, 12.0)},
    "wild": {"workers": (5, 20), "barracks_at": (3, 10), "max_barracks": (1, 4), "max_factory": (1, 4),
             "factory_at": (1200, 99999), "first_wave": (4, 22), "wave_growth": (0, 6), "attack_after": (1200, 12000),
             "advantage": (0.0, 2.0), "harass": (0, 6), "tank_ratio": [-1.0, 0.0, 0.3, 0.6, 0.9],
             "stage_fwd": (3.0, 22.0), "target": ["hq", "economy", "army"]},
}
# Encoding for the diversity pick: numeric knobs scaled to [0,1] over these spans, booleans 0/1, target one-hot.
_SPAN = {"reissue": (40, 300), "queue_depth": (1, 3), "defend_radius": (8, 24), "retreat_frac": (0, 0.45),
         "workers": (5, 20), "barracks_at": (3, 10), "max_barracks": (1, 4), "max_factory": (1, 4),
         "first_wave": (4, 22), "wave_growth": (0, 6), "attack_after": (1200, 12000), "advantage": (0, 2),
         "harass": (0, 6), "harass_at": (900, 4800), "stage_fwd": (3, 22)}


def encode(tune: dict) -> list[float]:
    v = []
    for k, (lo, hi) in _SPAN.items():
        v.append((min(hi, max(lo, float(tune.get(k, lo)))) - lo) / (hi - lo))
    fa = float(tune.get("factory_at", 99999))
    v += [0.0 if fa >= 9000 else 1.0, min(1.0, fa / 9000.0)]                 # whether / when a factory comes
    sa = float(tune.get("scout_at", -1))
    v += [0.0 if sa < 0 else 1.0, 0.0 if sa < 0 else min(1.0, sa / 4000.0)]
    tr = float(tune.get("tank_ratio", -1.0))
    v += [0.0 if tr < 0 else 1.0, max(0.0, tr)]
    for b in ("regroup", "value_compare", "carry_scaled_workers", "hijack", "pull_workers", "focus_hq", "tank_pref", "all_in"):
        v.append(1.0 if tune.get(b) else 0.0)
    v += [1.0 if tune.get("target", "hq") == t else 0.0 for t in ("hq", "economy", "army")]
    return v


def diverse_pick(rng: random.Random, n: int, candidates_per: int, paced_every: tuple, prefix: str) -> list[dict]:
    """n variants spread over the strategy space: candidates_per random draws per archetype, then farthest-point
    selection (each pick maximises its distance to every earlier pick) with an equal quota per archetype. Paces are
    dealt round-robin inside each archetype, so every style plays at every pace."""
    archs = sorted(ARCHETYPES)
    quota = {a: n // len(archs) + (1 if i < n % len(archs) else 0) for i, a in enumerate(archs)}
    cands = [(a, {k: _draw(rng, v) for k, v in sorted({**_COMMON, **ARCHETYPES[a]}.items())})
             for a in archs for _ in range(candidates_per)]
    vecs = [encode(t) for _, t in cands]
    chosen = _farthest_point(rng, cands, vecs, quota, n)
    out = []
    for k, i in enumerate(chosen):
        a, tune = cands[i]
        t = dict(tune)
        t["every"] = paced_every[sum(1 for c in chosen[:k] if cands[c][0] == a) % len(paced_every)]
        out.append({"name": f"{prefix}{k:03d}-{a}-p", "archetype": a, "paced": True, "tune": t})
    return out


def _farthest_point(rng: random.Random, cands: list, vecs: list, quota: dict, n: int) -> list[int]:
    """Indices of n candidates ((archetype, tune) pairs): a random first pick, then each pick maximises its distance
    to every earlier pick, within an equal quota per archetype."""
    mind = [float("inf")] * len(cands)
    taken = {a: 0 for a in quota}
    chosen = []
    first = rng.randrange(len(cands))
    while len(chosen) < n:
        if not chosen:
            i = first
        else:
            i = max((j for j in range(len(cands)) if taken[cands[j][0]] < quota[cands[j][0]] and mind[j] > 0),
                    key=lambda j: mind[j])
        a, tune = cands[i]
        taken[a] += 1
        chosen.append(i)
        vi = vecs[i]
        for j, vj in enumerate(vecs):
            d = sum((x - y) ** 2 for x, y in zip(vi, vj))
            if d < mind[j]:
                mind[j] = d
    return chosen


def _draw(rng: random.Random, spec):
    if isinstance(spec, list):
        return rng.choice(spec)
    if isinstance(spec, tuple):
        lo, hi = spec
        return round(rng.uniform(lo, hi), 2) if isinstance(lo, float) else rng.randint(lo, hi)
    return spec


def sample_variant(rng: random.Random, idx: int, paced: bool, archetype: str | None = None,
                   paced_every: tuple = PACED_EVERY, prefix: str = "v") -> dict:
    arch = archetype or rng.choice(sorted(ARCHETYPES))
    knobs = dict(_COMMON)
    knobs.update(ARCHETYPES[arch])
    tune = {k: _draw(rng, v) for k, v in sorted(knobs.items())}
    tune["every"] = rng.choice(paced_every if paced else FAST_EVERY)
    return {"name": f"{prefix}{idx:03d}-{arch}{'-p' if paced else ''}", "archetype": arch, "paced": paced, "tune": tune}


def seat(v: dict, ruleset: str = "v1") -> dict:
    """Controller config for one variant (anchors are the plain levels; the bot plays the ruleset of the match)."""
    if v["archetype"] == "anchor":
        return {"type": "scripted", "level": v["name"], "variant": v["name"]}
    c = {"type": "scripted", "level": "normal", "variant": v["name"], "tune": v["tune"]}
    if v["paced"]:
        c["record_prompt"] = dict(RULES_PROMPT if ruleset == "v1" else RULES_PROMPT_V2)
    return c


def mutate(rng: random.Random, v: dict, name: str, paced_every: tuple = PACED_EVERY) -> dict:
    """A child of a variant: numeric knobs scaled by 0.8-1.25, booleans flipped with p 0.15, pace kept mostly."""
    tune = {}
    for k, x in v["tune"].items():
        if k == "every":
            tune[k] = x if rng.random() < 0.7 else rng.choice(paced_every if v["paced"] else FAST_EVERY)
        elif isinstance(x, bool):
            tune[k] = (not x) if rng.random() < 0.15 else x
        elif k == "scout_at" and x < 0:
            tune[k] = x if rng.random() < 0.85 else rng.choice([900, 1500, 2400])
        elif isinstance(x, int):
            tune[k] = min(99999, max(1 if k in ("workers", "max_barracks", "max_factory", "queue_depth") else 0,
                                     round(x * rng.uniform(0.8, 1.25))))
        elif isinstance(x, float):
            tune[k] = round(x * rng.uniform(0.8, 1.25), 2)
        else:
            tune[k] = x
    return {"name": name, "archetype": v["archetype"], "paced": v["paced"], "tune": tune, "parent": v["name"]}


def _training_seeds(start: int, n: int) -> list[int]:
    seeds, s = [], start
    while len(seeds) < n:            # training seeds only: the reserved eval block is stepped over
        if not is_eval_seed(s):
            seeds.append(s)
        s += 1
    return seeds


def evolve_pool(a, rng: random.Random) -> tuple[list[dict], list[dict]]:
    """(recording pool, opponent pool) from a rated parent league: the top --keep paced variants survive, mutants of
    them fill the paced slots, and the top --opp-top fast variants plus the anchors are the opponents."""
    parents = {}
    for bp in a.parent_batch.split(","):
        b = json.loads(Path(bp).read_text())
        _require_ruleset(f"parent batch {bp}", batch_ruleset(b), "v1")
        parents.update({v["name"]: v for v in b["variants"]})
    rj = json.loads(Path(a.parent_ratings).read_text())
    _require_ruleset(f"ratings {a.parent_ratings}", rj.get("ruleset", "v1"), "v1")
    rated = rj["ratings"]
    min_games = 3
    top_paced = [parents[r["variant"]] for r in rated
                 if r["paced"] and r["wins"] + r["losses"] + r["draws"] >= min_games][: a.keep]
    top_fast = [parents[r["variant"]] for r in rated if not r["paced"] and r["archetype"] != "anchor"][: a.opp_top]
    n_paced = round(a.variants * a.paced_frac)
    pe = paced_every(a)
    n_kids = max(0, n_paced - len(top_paced) - a.fresh)
    children = [mutate(rng, top_paced[i % len(top_paced)], f"{a.prefix}{i:03d}-{top_paced[i % len(top_paced)]['archetype']}-p", pe)
                for i in range(n_kids)]
    fresh = [sample_variant(rng, n_kids + i, True, paced_every=pe, prefix=a.prefix) for i in range(a.fresh)]
    anchors = [{"name": lv, "archetype": "anchor", "paced": False, "tune": {}} for lv in ANCHORS]
    return top_paced + children + fresh, top_fast + anchors


def paced_every(a) -> tuple:
    return tuple(int(x) for x in a.paced_every.split(",")) if getattr(a, "paced_every", "") else PACED_EVERY


def gen(a) -> dict:
    rng = random.Random(a.seed)
    if getattr(a, "ruleset", "v1") != "v1":
        return gen_v2(a, rng)
    if getattr(a, "maps", ""):
        raise SystemExit("--maps is for --ruleset v2 (v1 leagues play district_one)")
    if a.rematch:
        return _add_voi(a, rematch(a, rng), "v1", None)
    if a.diverse:
        paced = diverse_pick(rng, a.variants, a.candidates, paced_every(a), a.prefix)
        opponents = [{"name": lv, "archetype": "anchor", "paced": False, "tune": {}} for lv in ANCHORS]
        variants = paced + opponents
        how = (f"{len(paced)} variants picked for spread over the strategy space ({len(ARCHETYPES)} archetypes x "
               f"{a.candidates} candidates, farthest-point), every one recording, plus easy/normal/hard")
        opponents = variants
    elif a.parent_batch:
        paced, opponents = evolve_pool(a, rng)
        variants = paced + opponents
        how = (f"evolved from {a.parent_batch}: top {a.keep} paced variants + mutants + {a.fresh} fresh; "
               f"opponents the top {a.opp_top} fast variants and easy/normal/hard ({a.anchor_frac:.0%} of games vs normal/hard)")
    else:
        n_paced = round(a.variants * a.paced_frac)
        variants = [sample_variant(rng, i, i < n_paced, paced_every=paced_every(a)) for i in range(a.variants)]
        variants += [{"name": lv, "archetype": "anchor", "paced": False, "tune": {}} for lv in ANCHORS]
        paced = [v for v in variants if v["paced"]]
        how = f"{a.variants} sampled variants ({n_paced} paced) plus easy/normal/hard anchors"
        opponents = variants
    if not paced:
        raise SystemExit("no paced variants: nothing would record a prompt")
    strong_anchors = [v for v in variants if v["archetype"] == "anchor" and v["name"] in ("normal", "hard")]
    pairings = []
    for k, s in enumerate(_training_seeds(a.seed_start, a.games)):
        x = rng.choice(paced)                                    # every game has at least one recording seat
        if strong_anchors and rng.random() < a.anchor_frac:
            y = rng.choice(strong_anchors)
        else:
            y = rng.choice([v for v in opponents + (paced if a.parent_batch else []) if v is not x])
        p0, p1 = (x, y) if rng.random() < 0.5 else (y, x)        # random seat, random faction order
        pairings.append({"name": f"g{k:05d}", "v": [p0["name"], p1["name"]], "p0": seat(p0), "p1": seat(p1),
                         "seeds": [s], "factions": [list(rng.choice(ORDERS))]})
    return _add_voi(a, {"batch_id": a.batch_id or Path(a.out).stem,
            "_doc": f"Scripted-variant league (free, local): {how}; paced variants record the rules-only prompt. "
                    f"{len(pairings)} games, one training seed and a random side each. "
                    f"harness/variant_league.py gen --seed {a.seed} --seed-start {a.seed_start}.",
            "base_config": {"map": "res://data/maps/district_one.json", "max_ticks": a.max_ticks, "time_mode": "fast",
                            "trace_lean": True},
            "factions": [list(o) for o in ORDERS], "timeout_s": 900,
            "variants": variants, "pairings": pairings}, "v1", None)


def rematch(a, rng: random.Random) -> dict:
    """Another round between the same variants (no mutation), opponents drawn near or a bit above each recording
    variant's rating so more games are between strong players; --anchor-frac of games against normal/hard."""
    parent = json.loads(Path(a.parent_batch).read_text())
    _require_ruleset(f"parent batch {a.parent_batch}", batch_ruleset(parent), "v1")
    rj = json.loads(Path(a.parent_ratings).read_text())
    _require_ruleset(f"ratings {a.parent_ratings}", rj.get("ruleset", "v1"), "v1")
    variants = parent["variants"]
    elo = {r["variant"]: r["elo"] for r in rj["ratings"]}
    paced = [v for v in variants if v["paced"]]
    strong = [v for v in variants if v["name"] in ("normal", "hard")]
    pairings = []
    for k, s in enumerate(_training_seeds(a.seed_start, a.games)):
        x = rng.choice(paced)
        if strong and rng.random() < a.anchor_frac:
            y = rng.choice(strong)
        else:
            ex = elo.get(x["name"], 1000.0) + a.rematch_up
            others = [v for v in variants if v is not x]
            w = [math.exp(-((elo.get(v["name"], 1000.0) - ex) / a.rematch_width) ** 2) + 1e-6 for v in others]
            y = rng.choices(others, weights=w)[0]
        p0, p1 = (x, y) if rng.random() < 0.5 else (y, x)
        pairings.append({"name": f"g{k:05d}", "v": [p0["name"], p1["name"]], "p0": seat(p0), "p1": seat(p1),
                         "seeds": [s], "factions": [list(rng.choice(ORDERS))]})
    return {"batch_id": a.batch_id or Path(a.out).stem,
            "_doc": f"Scripted-variant league rematch (free, local): the variants of {Path(a.parent_batch).stem} again, "
                    f"opponents drawn by rating (centre +{a.rematch_up}, width {a.rematch_width}), {a.anchor_frac:.0%} vs "
                    f"normal/hard; {len(pairings)} games. harass/target/tank_ratio/stage_fwd/all_in are bot knobs.",
            "base_config": dict(parent["base_config"]), "factions": [list(o) for o in ORDERS], "timeout_s": 900,
            "variants": variants, "pairings": pairings}


# ============================================================================= ruleset v2
# >>> V2 ARCHETYPE TABLE (docs/spec-v2.md §10 knobs; names, meanings and defaults are the v2 bot's authoritative knob table
# >>> in docs/ai.md "Ruleset v2 > Knobs"). Ranges sit around the bot's normal level and its presets. Nothing else in this
# >>> file names a v2 knob except the -1 "never" sentinel handling in mutate_v2 (V2_MIN1 lists the knobs that must stay >= 1).
# Spec format as v1's: (lo, hi) uniform (float if lo is a float), [a, b, ...] one of (an element may itself be a list,
# e.g. an upgrade order), {k: spec} a dict knob drawn key by key, a bare value fixed. *_at and expand_at are ticks
# (1200 per game minute), -1 = never. Variants play level "normal" with the drawn tune on top (a nested dict such as comp
# replaces the default whole, so comp always has all five weights). "hackers" / "suits" hold per-faction overrides that
# the bot merges at its first decision; doctrines are faction-locked (swarm, overclock: Hackers; fortress, drone_wing:
# Suits), so they live there ("auto" = the bot picks from its comp and turrets). An archetype in V2_PINNED only ever
# plays that faction (league seats are assigned to match) and keeps only that faction's overrides. The bot ignores
# the v1 knobs carry_scaled_workers and pull_workers in v2, so they are not drawn.
V2_COMMON = {
    "reissue": (60, 200), "queue_depth": (1, 3),
    # economy
    "workers": (16, 26), "workers_per_node": (1.5, 2.5), "depot_slack": (3, 6), "expand_at": [-1, 2400, 3000, 4800, 7200],
    "expand_sat": (0.6, 0.9), "max_bases": (1, 3),
    # production and army mix
    "barracks_at": (5, 9), "max_barracks": (1, 3), "factory_at": (2400, 6000), "max_factory": (1, 2),
    "comp": {"infantry": (1, 5), "antiarmor": (0, 3), "tank": (0, 4), "siege": (0, 2), "drone": (0, 2)},
    "counter": (0.0, 0.8),
    # defence
    "turrets": [0, 1, 1, 2], "turret_at": (2400, 7200), "defend_radius": (10.0, 18.0), "home_guard": [0, 0, 0, 2, 4],
    # tech
    "lab_at": [-1, 3600, 4800, 7200],
    "upgrades": [[], ["weapons"], ["armor"], ["weapons", "armor"], ["logistics", "weapons"], ["mobility", "weapons"]],
    "doctrine_at": (3600, 9000), "jam": [True, True, False],
    "hackers": {"doctrine": ["auto", "none", "swarm", "overclock"]},
    "suits": {"doctrine": ["auto", "none", "fortress", "drone_wing"]},
    # map
    "mast_squad": [0, 2, 3, 4], "mast_at": (3000, 7200),
    # information
    "scout_at": [-1, 1200, 2400, 3600], "rescout": (2400, 6000), "sweeps": [True, False], "sensors": [0, 1, 2],
    # adaptive
    "adaptive": False,
    # army (the v1 wave knobs) and micro
    "attack_after": (3600, 8400), "first_wave": (10, 18), "wave_growth": (1, 4), "advantage": (0.8, 1.6),
    "retreat_frac": (0.1, 0.4), "regroup": [True, True, False], "focus_hq": [True, True, False], "stage_fwd": (5.0, 10.0),
    "all_in": [False, False, False, True], "hijack": [True, False], "value_compare": [True, True, False],
    "target": ["hq", "hq", "economy", "army", "masts"], "harass": [0, 0, 0, 2, 3], "harass_at": (1800, 4800),
    "focus_fire": [False, False, True], "counter_attack": [False, True],
    "hold_home": [True, True, False], "safe_expand": [False, True],
}
_NO_DOCTRINE = {"hackers": {"doctrine": "none"}, "suits": {"doctrine": "none"}}
V2_ARCHETYPES = {
    # one base, three barracks, infantry at their economy early; no factory, lab, expansion or turrets
    "rush": {"workers": (10, 14), "barracks_at": (4, 6), "max_barracks": (2, 3), "factory_at": -1, "max_factory": 1,
             "expand_at": -1, "max_bases": 1, "depot_slack": (2, 4), "turrets": 0, "home_guard": 0, "lab_at": -1,
             "upgrades": [[]], **_NO_DOCTRINE, "mast_squad": 0, "sweeps": False, "sensors": 0, "harass": 0,
             "comp": {"infantry": (3, 5), "antiarmor": (0, 2), "tank": 0, "siege": 0, "drone": 0},
             "first_wave": (5, 8), "wave_growth": (1, 3), "attack_after": (1200, 2400), "advantage": (0.0, 0.6),
             "retreat_frac": (0.0, 0.2), "target": ["economy", "hq"], "all_in": [False, True]},
    # early factories and lab, a doctrine, one strong tank/siege wave, expands after
    "timing": {"expand_at": [-1, 6000, 7200], "max_bases": (1, 2), "factory_at": (1500, 2400), "max_factory": 2,
               "lab_at": (2000, 3000), "doctrine_at": (3000, 4200),
               "upgrades": [["weapons", "armor"], ["weapons"], ["armor", "weapons"]],
               "hackers": {"doctrine": ["swarm", "overclock"]}, "suits": {"doctrine": ["fortress", "drone_wing"]},
               "turrets": [0, 1], "mast_squad": 0,
               "comp": {"infantry": (1, 3), "antiarmor": (1, 2), "tank": (2, 4), "siege": (0, 2), "drone": (0, 1)},
               "first_wave": (14, 18), "wave_growth": (3, 5), "attack_after": (5400, 7200), "advantage": (0.0, 0.8)},
    # fast expansions, more workers than normal (past ~2 saturated bases extra workers only shrink the maxed army
    # under the 60 pop cap, docs/ai.md), logistics, a late big army
    "boom": {"workers": (24, 34), "expand_at": (1200, 2400), "expand_sat": (0.5, 0.7), "max_bases": (2, 3),
             "depot_slack": (5, 8), "turrets": [0, 1, 1], "turret_at": (2400, 4000), "lab_at": (3000, 6000),
             "upgrades": [["logistics", "weapons", "armor"], ["logistics", "weapons"], ["logistics"]],
             "max_barracks": (2, 3), "max_factory": (1, 2), "factory_at": (3600, 6000), "first_wave": (18, 24),
             "attack_after": (9000, 12000), "advantage": (1.0, 1.6), "all_in": False, "mast_squad": [0, 2]},
    # turrets at home, Fortress (Overclock or none for Hackers), siege to break out late
    "turtle": {"turrets": (2, 4), "turret_at": (1800, 3000), "expand_at": [-1, 6000, 9000], "max_bases": [1, 2],
               "lab_at": (2400, 3600), "doctrine_at": (3000, 4800), "upgrades": [["armor", "weapons"], ["armor"]],
               "hackers": {"doctrine": ["overclock", "none"]}, "suits": {"doctrine": "fortress"},
               "defend_radius": (16.0, 22.0), "home_guard": (0, 3), "stage_fwd": (3.0, 6.0), "mast_squad": [0, 2, 3],
               "mast_at": (2400, 4800),
               "harass": 0, "comp": {"infantry": (1, 3), "antiarmor": (1, 3), "tank": (1, 3), "siege": (2, 4), "drone": 0},
               "first_wave": (18, 24), "attack_after": (10800, 14400), "advantage": (1.3, 2.0), "all_in": False,
               "counter_attack": True, "hold_home": True},
    # tech: one archetype per doctrine (each pinned to the doctrine's faction)
    "tech_swarm": {"hackers": {"doctrine": "swarm"}, "lab_at": (1800, 2400), "doctrine_at": (2400, 3000),
                   "upgrades": [["weapons", "mobility"], ["weapons"], ["weapons", "armor"]], "max_barracks": (3, 4),
                   "max_factory": 1, "hijack": True,
                   "comp": {"infantry": (3, 5), "antiarmor": (1, 3), "tank": (0, 1), "siege": 0, "drone": 0},
                   "first_wave": (14, 18), "attack_after": (4200, 6000)},
    "tech_overclock": {"hackers": {"doctrine": "overclock"}, "lab_at": (2000, 3000), "doctrine_at": (2400, 3600),
                       "upgrades": [["weapons", "armor"], ["weapons"]], "factory_at": (1500, 2400), "max_factory": (2, 3),
                       "max_barracks": 1, "jam": True,
                       "comp": {"infantry": (1, 3), "antiarmor": (0, 2), "tank": (3, 5), "siege": (0, 1), "drone": 0},
                       "first_wave": (8, 12), "attack_after": (4800, 7200)},
    "tech_fortress": {"suits": {"doctrine": "fortress"}, "lab_at": (2000, 3000), "doctrine_at": (2400, 3600),
                      "turrets": (2, 3), "turret_at": (2000, 3600), "upgrades": [["armor", "weapons"], ["armor"]],
                      "expand_at": [3600, 4800, 6000], "max_bases": (2, 3),
                      "comp": {"infantry": (3, 5), "antiarmor": (0, 2), "tank": (0, 2), "siege": (1, 3), "drone": 0},
                      "first_wave": (14, 18), "attack_after": (6000, 8400)},
    "tech_drone_wing": {"suits": {"doctrine": "drone_wing"}, "lab_at": (1800, 2400), "doctrine_at": (2400, 3000),
                        "upgrades": [["mobility", "weapons"], ["weapons"]], "harass": (3, 6), "harass_at": (3600, 5400),
                        "target": ["economy", "economy", "hq"], "scout_at": [900, 1200],
                        "comp": {"infantry": (2, 4), "antiarmor": (0, 2), "tank": (0, 2), "siege": 0, "drone": (2, 4)}},
    # map control: a big squad on the masts early, waves go for masts
    "masts": {"mast_squad": (4, 8), "mast_at": (1500, 3000), "target": ["masts", "masts", "hq"],
              "upgrades": [["mobility", "weapons"], ["mobility"]], "expand_at": [3600, 4800, 6000],
              "scout_at": [900, 1200, 2400], "sensors": (1, 3), "attack_after": (7200, 10800),
              "comp": {"infantry": (3, 5), "antiarmor": (1, 2), "tank": (0, 2), "siege": 0, "drone": (0, 2)}},
    # raids on workers and expansions
    "harass": {"harass": (4, 7), "harass_at": (1800, 3000), "target": ["economy", "economy", "army"], "hijack": True,
               "upgrades": [["mobility", "weapons"], ["mobility"]], "scout_at": [900, 1200, 1500],
               "comp": {"infantry": (3, 5), "antiarmor": (0, 2), "tank": (0, 2), "siege": 0, "drone": (1, 3)}},
    # scouts, infers the enemy's plan and switches (the bot picks its own doctrine: no per-faction overrides)
    "adaptive": {"adaptive": True, "counter": (0.5, 0.9), "scout_at": [900, 1200, 1500], "rescout": (1500, 2400),
                 "sweeps": True, "sensors": (1, 3), "counter_attack": [True, True, False], "hackers": {}, "suits": {}},
    "wild": {"workers": (8, 44), "workers_per_node": (1.0, 3.0), "barracks_at": (3, 12), "max_barracks": (1, 4),
             "max_factory": (1, 3), "factory_at": [-1, 1200, 3600, 6000, 9000], "first_wave": (4, 24),
             "wave_growth": (0, 6), "attack_after": (1200, 14400), "advantage": (0.0, 2.0), "harass": (0, 6),
             "stage_fwd": (3.0, 14.0), "depot_slack": (2, 8), "expand_at": [-1, 1200, 3600, 6000, 9000],
             "max_bases": (1, 4), "turrets": (0, 4), "turret_at": (1200, 9600), "home_guard": (0, 4),
             "lab_at": [-1, 1800, 4800, 9000], "doctrine_at": (2400, 12000), "mast_squad": (0, 8),
             "mast_at": (1200, 12000), "sensors": (0, 4), "counter": (0.0, 1.0),
             "comp": {"infantry": (0, 6), "antiarmor": (0, 4), "tank": (0, 6), "siege": (0, 4), "drone": (0, 4)}},
}
V2_PINNED = {"tech_swarm": "hackers", "tech_overclock": "hackers", "tech_fortress": "suits", "tech_drone_wing": "suits"}
V2_MIN1 = ("workers", "max_barracks", "max_factory", "queue_depth", "max_bases")
# <<< end of the v2 table
FACTIONS = ("hackers", "suits")
V2_RULES = GAME_DIR / "data" / "v2" / "rules.json"
V2_POOL_DEFAULT = ["district_two", "canal_cross", "long_haul"]   # spec-v2 §A3, if data/v2/rules.json is missing


def v2_map_pool() -> list[str]:
    """rules.map_pool of ruleset v2 (game/data/v2/rules.json)."""
    try:
        return [str(m) for m in json.loads(V2_RULES.read_text())["map_pool"]]
    except (OSError, KeyError, json.JSONDecodeError):
        return list(V2_POOL_DEFAULT)


def _draw_v2(rng: random.Random, spec):
    if isinstance(spec, dict):
        return {k: _draw_v2(rng, spec[k]) for k in sorted(spec)}
    if isinstance(spec, list):
        return copy.deepcopy(rng.choice(spec))
    if isinstance(spec, tuple):
        lo, hi = spec
        return round(rng.uniform(lo, hi), 2) if isinstance(lo, float) else rng.randint(lo, hi)
    return copy.deepcopy(spec)


def _v2_tune(rng: random.Random, arch: str) -> dict:
    spec = {**V2_COMMON, **V2_ARCHETYPES[arch]}
    tune = {k: _draw_v2(rng, spec[k]) for k in sorted(spec)}
    _v2_fix(tune, V2_PINNED.get(arch))
    return tune


def _v2_fix(tune: dict, pin: str | None) -> None:
    """A pinned variant keeps only its faction's overrides; an army composition keeps one positive weight."""
    if pin:
        for f in FACTIONS:
            if f != pin:
                tune.pop(f, None)
    comp = tune.get("comp")
    if isinstance(comp, dict) and not any(w > 0 for w in comp.values()):
        comp["infantry"] = 1


def _v2_variant(name: str, arch: str, paced: bool, tune: dict, **extra) -> dict:
    v = {"name": name, "archetype": arch, "paced": paced, "tune": tune}
    if arch in V2_PINNED:
        v["faction"] = V2_PINNED[arch]
    v.update(extra)
    return v


def sample_v2(rng: random.Random, idx: int, paced: bool, archetype: str, paced_every: tuple = PACED_EVERY,
              prefix: str = "v") -> dict:
    tune = _v2_tune(rng, archetype)
    tune["every"] = rng.choice(paced_every if paced else FAST_EVERY)
    return _v2_variant(f"{prefix}{idx:03d}-{archetype}{'-p' if paced else ''}", archetype, paced, tune)


def _v2_space() -> dict:
    """Value space of every knob path over the whole v2 table: ["num", lo, hi, has_never] or ["cat", [values]]."""
    space: dict = {}

    def walk(path, spec):
        if isinstance(spec, dict):
            for k in sorted(spec):
                walk(path + (k,), spec[k])
            return
        for v in (list(spec) if isinstance(spec, (tuple, list)) else [spec]):
            if isinstance(v, (int, float)) and not isinstance(v, bool):
                sp = space.setdefault(path, ["num", None, None, False])
                if v < 0:
                    sp[3] = True
                else:
                    sp[1] = v if sp[1] is None else min(sp[1], v)
                    sp[2] = v if sp[2] is None else max(sp[2], v)
            else:
                sp = space.setdefault(path, ["cat", []])
                if json.dumps(v) not in sp[1]:
                    sp[1].append(json.dumps(v))
    for arch in sorted(V2_ARCHETYPES):
        walk((), {**V2_COMMON, **V2_ARCHETYPES[arch]})
    return dict(sorted(space.items()))


_V2_SPACE: dict = {}


def encode_v2(tune: dict) -> list[float]:
    """encode() for v2 tunes: numbers scaled to [0,1] over the table's range (-1 "never" = a flag and the top of the
    range), categorical knobs one-hot, per-faction and comp knobs by path; a knob the tune lacks encodes as zeros."""
    if not _V2_SPACE:
        _V2_SPACE.update(_v2_space())
    vec = []
    for path, sp in _V2_SPACE.items():
        x = tune
        for k in path:
            x = x.get(k) if isinstance(x, dict) else None
        if sp[0] == "num":
            lo, hi, never = sp[1] or 0, sp[2] or 0, sp[3]
            ok = isinstance(x, (int, float)) and not isinstance(x, bool)
            if never:
                vec.append(1.0 if ok and x < 0 else 0.0)
            val = hi if ok and x < 0 else (x if ok else lo)
            vec.append(min(1.0, max(0.0, (val - lo) / (hi - lo))) if hi > lo else 0.0)
        else:
            vec += [1.0 if x is not None and json.dumps(x) == c else 0.0 for c in sp[1]]
    return vec


def diverse_pick_v2(rng: random.Random, n: int, candidates_per: int, paced_every: tuple, prefix: str) -> list[dict]:
    """diverse_pick() over the v2 archetypes and knobs."""
    archs = sorted(V2_ARCHETYPES)
    quota = {a: n // len(archs) + (1 if i < n % len(archs) else 0) for i, a in enumerate(archs)}
    cands = [(a, _v2_tune(rng, a)) for a in archs for _ in range(candidates_per)]
    chosen = _farthest_point(rng, cands, [encode_v2(t) for _, t in cands], quota, n)
    out = []
    for k, i in enumerate(chosen):
        a, tune = cands[i]
        t = dict(tune)
        t["every"] = paced_every[sum(1 for c in chosen[:k] if cands[c][0] == a) % len(paced_every)]
        out.append(_v2_variant(f"{prefix}{k:03d}-{a}-p", a, True, t))
    return out


def mutate_v2(rng: random.Random, v: dict, name: str, paced_every: tuple = PACED_EVERY) -> dict:
    """mutate() for v2 tunes: numbers scaled by 0.8-1.25 (a -1 "never" stays with p 0.85, else takes a draw from the
    archetype's range, or V2_COMMON's when the archetype fixes -1), booleans flipped with p 0.15, dict knobs (comp, per-faction) mutated key by key, an upgrade
    order shuffled with p 0.15, strings (doctrine, target) kept."""
    spec = {**V2_COMMON, **V2_ARCHETYPES.get(v["archetype"], {})}

    def mut(k, x, sp):
        if isinstance(x, bool):
            return (not x) if rng.random() < 0.15 else x
        if isinstance(x, int):
            if x < 0:
                if rng.random() < 0.85:
                    return x
                for s in (sp, V2_COMMON.get(k)):        # the archetype's range, else the common one (rush: -1 fixed)
                    if isinstance(s, tuple) and isinstance(s[0], int) and s[0] >= 0:
                        return rng.randint(s[0], s[1])
                    opts = [o for o in (s if isinstance(s, list) else [])
                            if isinstance(o, int) and not isinstance(o, bool) and o >= 0]
                    if opts:
                        return rng.choice(opts)
                return x
            return min(99999, max(1 if k in V2_MIN1 else 0, round(x * rng.uniform(0.8, 1.25))))
        if isinstance(x, float):
            return round(x * rng.uniform(0.8, 1.25), 2)
        if isinstance(x, dict):
            return {kk: mut(kk, xx, sp.get(kk) if isinstance(sp, dict) else None) for kk, xx in sorted(x.items())}
        if isinstance(x, list):
            y = list(x)
            if len(y) > 1 and rng.random() < 0.15:
                rng.shuffle(y)
            return y
        return x
    tune = {}
    for k, x in v["tune"].items():
        if k == "every":
            tune[k] = x if rng.random() < 0.7 else rng.choice(paced_every if v["paced"] else FAST_EVERY)
        else:
            tune[k] = mut(k, x, spec.get(k))
    _v2_fix(tune, v.get("faction"))
    out = {"name": name, "archetype": v["archetype"], "paced": v["paced"], "tune": tune, "parent": v["name"]}
    if v.get("faction"):
        out["faction"] = v["faction"]
    return out


def _seed_stream(start: int):
    """Training seeds from `start` on (the reserved eval block is stepped over)."""
    s = start
    while True:
        if not is_eval_seed(s):
            yield s
        s += 1


def _other(f: str) -> str:
    return "suits" if f == "hackers" else "hackers"


def _pin_order(p0: dict, p1: dict, order) -> list[str]:
    """Faction order for a game: pinned variants (V2_PINNED archetypes) get their faction; two variants pinned to
    the same faction play a mirror."""
    f0, f1 = p0.get("faction"), p1.get("faction")
    if f0 and f1:
        return [f0, f1]
    if f0:
        return [f0, _other(f0)]
    if f1:
        return [_other(f1), f1]
    return list(order)


def _game(rng: random.Random, name: str, seed: int, x: dict, y: dict, ruleset: str, maps: list | None,
          quiet: bool = False, **extra) -> dict:
    """One league game: random seat, random faction order (pins respected), the map from `maps` by seed. A quiet
    game records no prompt (seat() without record_prompt)."""
    p0, p1 = (x, y) if rng.random() < 0.5 else (y, x)
    sf = _quiet_seat if quiet else seat
    p = {"name": name, "v": [p0["name"], p1["name"]], "p0": sf(p0, ruleset), "p1": sf(p1, ruleset),
         "seeds": [seed], "factions": [_pin_order(p0, p1, rng.choice(ORDERS))]}
    if maps:
        p["config"] = {"map": maps[seed % len(maps)]}
    p.update(extra)
    return p


def _v2_maps(a) -> tuple[str | None, list | None]:
    """(base_config map, per-game map list): --maps pool lets the sim draw rules.map_pool[seed % len]; otherwise each
    game's config names its map, maps[seed % len] (the same draw, written down), from --maps or rules.map_pool."""
    m = str(getattr(a, "maps", "") or "")
    if m == "pool":
        return "pool", None
    return None, ([x.strip() for x in m.split(",") if x.strip()] if m else v2_map_pool())


def _v2_anchors() -> list[dict]:
    return [{"name": lv, "archetype": "anchor", "paced": False, "tune": {}} for lv in ANCHORS]


def _require_ruleset(what: str, got: str, want: str) -> None:
    if got != want:
        raise SystemExit(f"{what} is ruleset {got}, this league is {want}: leagues never mix rulesets "
                         f"(pass --ruleset {got} to continue that league)")


def evolve_pool_v2(a, rng: random.Random) -> tuple[list[dict], list[dict]]:
    """evolve_pool() for a v2 league: survivors, mutate_v2 children, fresh sample_v2 variants (archetypes in turn)."""
    parents = {}
    for bp in a.parent_batch.split(","):
        b = json.loads(Path(bp).read_text())
        _require_ruleset(f"parent batch {bp}", batch_ruleset(b), "v2")
        parents.update({v["name"]: v for v in b["variants"]})
    rj = json.loads(Path(a.parent_ratings).read_text())
    _require_ruleset(f"ratings {a.parent_ratings}", rj.get("ruleset", "v1"), "v2")
    rated = rj["ratings"]
    top_paced = [parents[r["variant"]] for r in rated
                 if r["paced"] and r["wins"] + r["losses"] + r["draws"] >= 3 and r["variant"] in parents][: a.keep]
    top_fast = [parents[r["variant"]] for r in rated
                if not r["paced"] and r["archetype"] != "anchor" and r["variant"] in parents][: a.opp_top]
    if not top_paced:
        raise SystemExit("evolve: no rated paced variant with 3+ games in the parent league")
    n_paced = round(a.variants * a.paced_frac)
    pe = paced_every(a)
    n_kids = max(0, n_paced - len(top_paced) - a.fresh)
    children = [mutate_v2(rng, top_paced[i % len(top_paced)],
                          f"{a.prefix}{i:03d}-{top_paced[i % len(top_paced)]['archetype']}-p", pe) for i in range(n_kids)]
    archs = sorted(V2_ARCHETYPES)
    fresh = [sample_v2(rng, n_kids + i, True, archs[i % len(archs)], pe, a.prefix) for i in range(a.fresh)]
    return top_paced + children + fresh, top_fast + _v2_anchors()


def gen_v2(a, rng: random.Random) -> dict:
    """A ruleset v2 league batch (base_config ruleset v2; each game's map from the pool by seed, or the sim's pool)."""
    base_map, maps = _v2_maps(a)
    pe = paced_every(a)
    if a.rematch:
        return rematch_v2(a, rng, base_map, maps)
    if a.diverse:
        paced = diverse_pick_v2(rng, a.variants, a.candidates, pe, a.prefix)
        variants = paced + _v2_anchors()
        opponents = variants
        how = (f"{len(paced)} v2 variants picked for spread over the strategy space ({len(V2_ARCHETYPES)} archetypes x "
               f"{a.candidates} candidates, farthest-point), every one recording, plus easy/normal/hard")
    elif a.parent_batch:
        paced, opponents = evolve_pool_v2(a, rng)
        variants = paced + opponents
        how = (f"evolved from {a.parent_batch}: top {a.keep} paced variants + mutants + {a.fresh} fresh; "
               f"opponents the top {a.opp_top} fast variants and easy/normal/hard ({a.anchor_frac:.0%} of games vs normal/hard)")
    else:
        n_paced = round(a.variants * a.paced_frac)
        archs = sorted(V2_ARCHETYPES)
        # archetypes in turn within the paced and within the fast variants, so both sets cover every archetype
        variants = [sample_v2(rng, i, i < n_paced, archs[(i if i < n_paced else i - n_paced) % len(archs)], pe)
                    for i in range(a.variants)] + _v2_anchors()
        paced = [v for v in variants if v["paced"]]
        opponents = variants
        how = (f"{a.variants} sampled v2 variants ({n_paced} paced; paced and fast each take the archetypes in turn) "
               f"plus easy/normal/hard anchors")
    if not paced:
        raise SystemExit("no paced variants: nothing would record a prompt")
    strong = [v for v in variants if v["archetype"] == "anchor" and v["name"] in ("normal", "hard")]
    seeds = _seed_stream(a.seed_start)
    if getattr(a, "balanced", False):
        pairings = _balanced_pairings_v2(a, rng, paced, opponents, strong, seeds, maps)
        how += ("; balanced schedule: every recording variant is the focus seat of an equal share of the games, its "
                "focus games alternate its side (pinned archetypes keep theirs) and rotate the maps, and its opponents "
                "go archetype by archetype")
    else:
        pairings = []
        for k in range(a.games):
            s = next(seeds)
            x = rng.choice(paced)
            if strong and rng.random() < a.anchor_frac:
                y = rng.choice(strong)
            else:
                y = rng.choice([v for v in opponents + (paced if a.parent_batch else []) if v is not x])
            pairings.append(_game(rng, f"g{k:05d}", s, x, y, "v2", maps))
    return _add_voi(a, {
        "batch_id": a.batch_id or Path(a.out).stem,
        "_doc": f"Scripted-variant league, ruleset v2 (free, local): {how}; paced variants record the v2 rules-only "
                f"prompt. {len(pairings)} games, one training seed and a random side each (pinned tech archetypes "
                f"play their doctrine's faction); maps {('by the sim from rules.map_pool' if base_map else ', '.join(maps) + ' by seed')}. "
                f"harass/target/comp/doctrine/... are v2 bot knobs. harness/variant_league.py gen --ruleset v2 --seed "
                f"{a.seed} --seed-start {a.seed_start}.",
        "base_config": _v2_base(a.max_ticks, base_map),
        "factions": [list(o) for o in ORDERS], "timeout_s": 900,
        "variants": variants, "pairings": pairings}, "v2", maps)


def _balanced_pairings_v2(a, rng: random.Random, paced: list, opponents: list, strong: list, seeds, maps) -> list:
    """--balanced: the recording variants take turns as the focus seat (shuffled rounds, so each is the focus of
    games // n or one more). A variant's j-th focus game is on map (m0 + j) % len(maps) and on the side it has played
    less so far (a tie alternates from f0; pinned archetypes keep theirs). Every round(1 / anchor_frac)-th focus game
    is against normal and hard in turn; the rest take an opponent archetype from a shuffled cycle over all
    archetypes (a random variant of it, never the focus itself), the first one in the cycle whose pin lets the focus
    play its side (a pinned opponent fixes both sides). Seat order alternates game by game. Each pairing names its
    focus variant ("focus")."""
    if not maps:
        raise SystemExit("--balanced writes each game's map: not with --maps pool")
    by_arch = defaultdict(list)
    for v in opponents:
        if v["archetype"] != "anchor":
            by_arch[v["archetype"]].append(v)
    archs = sorted(by_arch)
    order: list = []
    while len(order) < a.games:
        rnd = list(paced)
        rng.shuffle(rnd)
        order.extend(rnd)
    every_anchor = round(1 / a.anchor_frac) if strong and a.anchor_frac > 0 else 0
    state: dict = {}
    pairings = []
    for k, x in enumerate(order[:a.games]):
        st = state.setdefault(x["name"], {"n": 0, "arch": [], "m0": rng.randrange(len(maps)),
                                          "f0": rng.randrange(2), "anchor": 0, "side": {f: 0 for f in FACTIONS}})
        j = st["n"]
        st["n"] += 1
        sd = st["side"]
        fx = x.get("faction") or (FACTIONS[(st["f0"] + j) % 2] if sd["hackers"] == sd["suits"]
                                  else min(FACTIONS, key=lambda f: sd[f]))
        if every_anchor and j % every_anchor == every_anchor - 1:
            y = strong[st["anchor"] % len(strong)]
            st["anchor"] += 1
        else:
            if not st["arch"]:
                st["arch"] = list(archs)
                rng.shuffle(st["arch"])
            ok = [i for i, ar in enumerate(st["arch"]) if x.get("faction") or V2_PINNED.get(ar) in (None, _other(fx))]
            arch = st["arch"].pop(ok[-1] if ok else -1)
            pool = [v for v in by_arch[arch] if v is not x] or \
                [v for v in opponents if v is not x and v["archetype"] != "anchor"]
            y = rng.choice(pool)
        p0, p1 = (x, y) if k % 2 == 0 else (y, x)
        want = [fx, _other(fx)] if p0 is x else [_other(fx), fx]
        facs = _pin_order(p0, p1, want)
        sd[facs[0 if p0 is x else 1]] += 1
        pairings.append({"name": f"g{k:05d}", "v": [p0["name"], p1["name"]], "p0": seat(p0, "v2"),
                         "p1": seat(p1, "v2"), "seeds": [next(seeds)], "factions": [facs],
                         "config": {"map": maps[(st["m0"] + j) % len(maps)]}, "focus": x["name"]})
    return pairings


def _v2_base(max_ticks: int, base_map: str | None) -> dict:
    bc = {"ruleset": "v2", "max_ticks": max_ticks, "time_mode": "fast", "trace_lean": True}
    if base_map:
        bc["map"] = base_map
    return bc


def rematch_v2(a, rng: random.Random, base_map: str | None, maps: list | None) -> dict:
    """rematch() for a v2 league (opponents by rating, maps and faction pins as in gen_v2)."""
    parent = json.loads(Path(a.parent_batch).read_text())
    _require_ruleset(f"parent batch {a.parent_batch}", batch_ruleset(parent), "v2")
    rj = json.loads(Path(a.parent_ratings).read_text())
    _require_ruleset(f"ratings {a.parent_ratings}", rj.get("ruleset", "v1"), "v2")
    variants = parent["variants"]
    elo = {r["variant"]: r["elo"] for r in rj["ratings"]}
    paced = [v for v in variants if v["paced"]]
    strong = [v for v in variants if v["name"] in ("normal", "hard")]
    seeds = _seed_stream(a.seed_start)
    pairings = []
    for k in range(a.games):
        s = next(seeds)
        x = rng.choice(paced)
        if strong and rng.random() < a.anchor_frac:
            y = rng.choice(strong)
        else:
            ex = elo.get(x["name"], 1000.0) + a.rematch_up
            others = [v for v in variants if v is not x]
            w = [math.exp(-((elo.get(v["name"], 1000.0) - ex) / a.rematch_width) ** 2) + 1e-6 for v in others]
            y = rng.choices(others, weights=w)[0]
        pairings.append(_game(rng, f"g{k:05d}", s, x, y, "v2", maps))
    bc = {k: v for k, v in parent["base_config"].items() if k != "map"}
    bc.update(_v2_base(bc.get("max_ticks", a.max_ticks), base_map))
    return _add_voi(a, {
        "batch_id": a.batch_id or Path(a.out).stem,
        "_doc": f"Scripted-variant league rematch, ruleset v2 (free, local): the variants of {Path(a.parent_batch).stem} "
                f"again, opponents drawn by rating (centre +{a.rematch_up}, width {a.rematch_width}), {a.anchor_frac:.0%} "
                f"vs normal/hard; {len(pairings)} games.",
        "base_config": bc, "factions": [list(o) for o in ORDERS], "timeout_s": 900,
        "variants": variants, "pairings": pairings}, "v2", maps)


# ----------------------------------------------------------------------------- value of information (--voi)
def _spread(rng: random.Random, pool: list[dict], n: int) -> list[dict]:
    """Up to n variants of pool spread over its archetypes (each archetype's variants shuffled, taken in turn)."""
    by = defaultdict(list)
    for v in pool:
        by[v["archetype"]].append(v)
    for k in sorted(by):
        rng.shuffle(by[k])
    out, i = [], 0
    while len(out) < min(n, len(pool)):
        for k in sorted(by):
            if i < len(by[k]) and len(out) < n:
                out.append(by[k][i])
        i += 1
    return out


def _quiet_seat(v: dict, ruleset: str) -> dict:
    """A seat that records no prompt (value-of-information games are measurements, never training data)."""
    c = seat(v, ruleset)
    c.pop("record_prompt", None)
    return c


def voi_pairings(a, variants: list[dict], ruleset: str, seeds, maps: list | None) -> tuple[list[dict], str]:
    """Value-of-information games (docs/depth.md §5), on fresh training seeds after the league's.

    - Omniscient twins: --voi-twins fixed variants and --voi-adaptive-twins adaptive ones (spread over archetypes),
      each against common opponents (normal, hard and --voi-opps other fixed variants), --voi-games seeds per pair.
      Each game is played twice on the same seed, map, seats and factions: once by the variant with "omniscient": true
      (seat name <variant>+omni, pairing voi_o*), once fogged (voi_f*); "voi": {"kind", "twin", "opp", "pair"} ties
      them together. No seat records a prompt in these games.
    - Adaptive vs each fixed archetype: --voi-adaptive-games games per archetype between a random adaptive variant and
      a random variant of that archetype (fogged games, rated like league games, pairing voi_a*,
      "voi": {"kind": "adaptive", "vs"}).
    All of them are measurements: no seat records a prompt, so the league alone decides what the SFT data holds."""
    rng = random.Random(f"voi:{a.seed}")
    fixed = [v for v in variants if v["archetype"] not in ("anchor", "adaptive")]
    adaptive = [v for v in variants if v["archetype"] == "adaptive"]
    anchors = [v for v in variants if v["archetype"] == "anchor" and v["name"] in ("normal", "hard")]
    twins = _spread(rng, fixed, a.voi_twins) + _spread(rng, adaptive, a.voi_adaptive_twins)
    common = anchors + _spread(rng, [v for v in fixed if v not in twins], a.voi_opps)
    out, pair = [], 0
    for t in twins:
        for o in common:
            for g in range(a.voi_games):
                seed = next(seeds)
                t_at = g % 2                                  # the twin alternates seats, the order every two games
                for kind in ("fog", "omni"):
                    ts = _quiet_seat(t, ruleset)
                    if kind == "omni":
                        ts["omniscient"] = True
                    tn = t["name"] + (OMNI_SUFFIX if kind == "omni" else "")
                    seats = [(tn, ts, t), (o["name"], _quiet_seat(o, ruleset), o)]
                    if t_at:
                        seats.reverse()
                    p = {"name": f"voi_{kind[0]}{pair:05d}", "v": [seats[0][0], seats[1][0]], "p0": seats[0][1],
                         "p1": seats[1][1], "seeds": [seed],
                         "factions": [_pin_order(seats[0][2], seats[1][2], ORDERS[(g // 2) % 2])],
                         "voi": {"kind": kind, "twin": t["name"], "opp": o["name"], "pair": pair}}
                    if maps:
                        p["config"] = {"map": maps[seed % len(maps)]}
                    out.append(p)
                pair += 1
    n_twin = len(out)
    archs = sorted({v["archetype"] for v in fixed})
    if adaptive:
        k = 0
        for arch in archs:
            pool = [v for v in fixed if v["archetype"] == arch]
            for _ in range(a.voi_adaptive_games):
                x, y = rng.choice(adaptive), rng.choice(pool)
                out.append(_game(rng, f"voi_a{k:05d}", next(seeds), x, y, ruleset, maps, quiet=True,
                                 voi={"kind": "adaptive", "vs": arch}))
                k += 1
    doc = (f"Value of information (--voi): {len(twins)} variants x {len(common)} common opponents x {a.voi_games} seeds, "
           f"each game played omniscient and fogged ({n_twin} games, no prompts recorded); "
           + (f"adaptive vs each of {len(archs)} fixed archetypes, {a.voi_adaptive_games} games each "
              f"({len(out) - n_twin} games, no prompts recorded)." if adaptive else "no adaptive variants in the pool."))
    return out, doc


def _add_voi(a, b: dict, ruleset: str, maps: list | None) -> dict:
    """Append the --voi games (if asked) on seeds after the league's last one."""
    if not getattr(a, "voi", False):
        return b
    last = max((p["seeds"][0] for p in b["pairings"]), default=a.seed_start - 1)
    vp, doc = voi_pairings(a, b["variants"], ruleset, _seed_stream(last + 1), maps)
    b["pairings"] += vp
    b["_doc"] += " " + doc
    return b


def omniscient_pairings(batch: dict) -> set[str]:
    """Names of the batch's pairings with an omniscient seat (left out of ratings and of training data)."""
    return {p["name"] for p in batch.get("pairings", [])
            if any(isinstance(p.get(s), dict) and p[s].get("omniscient") for s in ("p0", "p1"))}


# ----------------------------------------------------------------------------- ratings
def seat_names(m: dict) -> list[str] | None:
    """Leaderboard names for a non-league game (a probe batch): scripted levels by level, an LLM seat by its pairing's
    name before "_vs_" (e.g. pairing sonnet_rules_vs_hard -> "sonnet_rules"), since two local GGUFs share one label."""
    labels = m.get("labels") or []
    if len(labels) != 2:
        return None
    me = str(m.get("pairing", "")).split("_vs_")[0]
    return [lab.split(":", 1)[1] if lab.startswith("scripted:") else me for lab in labels]


def results(batch: dict, trace_dir: Path) -> list[tuple[str, str, float]]:
    """(variant at p0, variant at p1, p0's score: 1 win / 0.5 draw / 0 loss) per finished game. Games with an
    omniscient seat (value-of-information twins) are measurements, not rated games, and are left out."""
    omni = omniscient_pairings(batch)
    by_pairing = {p["name"]: p.get("v") for p in batch["pairings"]}
    man = json.loads((trace_dir / "manifest.json").read_text())
    out = []
    for m in man.get("matches", []):
        if m.get("pairing") in omni or any(str(lab).endswith(OMNI_SUFFIX) for lab in m.get("labels") or []):
            continue
        v = by_pairing.get(m.get("pairing")) or seat_names(m)
        w = (m.get("summary") or {}).get("winner")
        if m.get("status") != "ok" or v is None or w is None:
            continue
        out.append((v[0], v[1], 1.0 if w == 0 else 0.0 if w == 1 else 0.5))
    return out


def bradley_terry(games: list[tuple[str, str, float]], iters: int = 500, prior: float = 1.0) -> dict[str, float]:
    """Elo-scale ratings by the MM algorithm; each player gets `prior` virtual draws against a 1000-rated
    phantom so unbeaten or winless variants stay finite. Anchored so scripted normal = 1000 when present."""
    names = sorted({x for g in games for x in g[:2]})
    wins = defaultdict(float)
    pair_n = defaultdict(float)
    for a, b, s in games:
        wins[a] += s
        wins[b] += 1.0 - s
        pair_n[(a, b)] += 1.0
        pair_n[(b, a)] += 1.0
    st = {n: 1.0 for n in names}
    for _ in range(iters):
        new = {}
        for n in names:
            den = prior * 2.0 / (st[n] + 1.0)
            for (a, b), k in pair_n.items():
                if a == n:
                    den += k / (st[a] + st[b])
            new[n] = (wins[n] + prior) / den
        g = math.exp(sum(math.log(v) for v in new.values()) / len(new))
        st = {n: v / g for n, v in new.items()}
    elo = {n: 400.0 * math.log10(v) for n, v in st.items()}
    shift = 1000.0 - elo.get("normal", 0.0) if "normal" in elo else 1000.0
    return {n: round(e + shift, 1) for n, e in elo.items()}


def rate(a) -> dict:
    if len(a.pairs) % 2:
        raise SystemExit("rate takes batch trace_dir pairs")
    games, meta, rulesets = [], {}, {}
    for bp, td in zip(a.pairs[::2], a.pairs[1::2]):
        batch = json.loads(Path(bp).read_text())
        rulesets[bp] = batch_ruleset(batch)
        games += results(batch, Path(td))
        meta.update({v["name"]: v for v in batch.get("variants", [])})
    if len(set(rulesets.values())) > 1:
        raise SystemExit(f"rate: these batches mix rulesets ({rulesets}); a rating table is for one ruleset")
    ruleset = next(iter(rulesets.values()), "v1")
    elo = bradley_terry(games)
    rec = defaultdict(lambda: [0, 0, 0])
    for x, y, s in games:
        for n, sc in ((x, s), (y, 1.0 - s)):
            rec[n][0 if sc == 1.0 else 1 if sc == 0.0 else 2] += 1
    table = sorted(({"variant": n, "elo": e, "wins": rec[n][0], "losses": rec[n][1], "draws": rec[n][2],
                     "archetype": meta.get(n, {}).get("archetype", "?"), "paced": meta.get(n, {}).get("paced", False),
                     "every": meta.get(n, {}).get("tune", {}).get("every")} for n, e in elo.items()),
                   key=lambda r: -r["elo"])
    if ruleset != "v1":   # v1 tables stay as they were; evolve/rematch/select read "ruleset" (missing = v1)
        return {"ruleset": ruleset, "games": len(games), "ratings": table}
    return {"games": len(games), "ratings": table}


# ----------------------------------------------------------------------------- behaviour diversity
FP_KEYS = ("first_barracks", "first_factory", "prod_buildings", "workers_by_3min", "first_attack", "first_wave",
           "tank_share", "hijacks", "retreats", "waves", "harass_orders", "eco_raids", "army_hunts", "workers_total")


def fingerprint(decisions: list[dict], horizon: int = 36000) -> dict:
    """What one seat did in one game, from its accepted commands and the bot's reasons (trace 'thinking')."""
    fp = {"first_barracks": horizon, "first_factory": horizon, "prod_buildings": 0, "workers_by_3min": 0,
          "first_attack": horizon, "first_wave": 0, "hijacks": 0, "retreats": 0, "waves": 0,
          "harass_orders": 0, "eco_raids": 0, "army_hunts": 0, "workers_total": 0}
    inf = tanks = 0
    for d in decisions:
        t = int(d.get("tick", 0))
        res = d.get("results") or []
        th = str(d.get("thinking", ""))
        fp["retreats"] += th.count("retreat:")
        fp["waves"] += th.count("wave ")
        fp["harass_orders"] += th.count("harass:")
        fp["eco_raids"] += th.count("raid economy")
        fp["army_hunts"] += th.count("hunt army")
        for i, c in enumerate(d.get("commands") or []):
            if i < len(res) and isinstance(res[i], dict) and not res[i].get("ok", True):
                continue
            tool = c.get("tool")
            if tool == "build":
                fp["prod_buildings"] += 1
                b = c.get("building") or c.get("type")
                if b == "barracks":
                    fp["first_barracks"] = min(fp["first_barracks"], t)
                elif b == "factory":
                    fp["first_factory"] = min(fp["first_factory"], t)
            elif tool == "train":
                n = int(c.get("count", 1))
                if c.get("unit") == "worker":
                    fp["workers_total"] += n
                    if t < 3600:
                        fp["workers_by_3min"] += n
                elif c.get("unit") == "infantry":
                    inf += n
                elif c.get("unit") == "tank":
                    tanks += n
            elif tool in ("attack_move", "attack") and len(c.get("units") or []) >= 3 and fp["first_attack"] == horizon:
                fp["first_attack"], fp["first_wave"] = t, len(c["units"])
            elif tool == "use_ability":
                fp["hijacks"] += 1
    fp["tank_share"] = round(tanks / (inf + tanks), 3) if inf + tanks else 0.0
    return fp


def diversity(a) -> dict:
    """Median fingerprint per variant, z-scored; nearest-neighbour distances and a greedy count of distinct styles."""
    per = defaultdict(list)
    for bp, td in zip(a.pairs[::2], a.pairs[1::2]):
        batch = json.loads(Path(bp).read_text())
        omni = omniscient_pairings(batch)       # an omniscient twin's play is not its variant's style
        by_pairing = {p["name"]: p.get("v") for p in batch["pairings"] if p["name"] not in omni}
        for f in iter_trace_files([td]):
            seats = defaultdict(list)
            v = None
            for d in read_jsonl(f):
                if d.get("type") == "match_start":
                    v = by_pairing.get(str(d.get("match_id", "")).split("__")[0])
                elif d.get("type") == "decision":
                    seats[int(d.get("player", 0))].append(d)
            if not v:
                continue
            for p, ds in seats.items():
                if v[p] not in ANCHORS:
                    per[v[p]].append(fingerprint(ds))
    names = sorted(n for n, fps in per.items() if len(fps) >= a.min_games)
    med = {n: [sorted(fp[k] for fp in per[n])[len(per[n]) // 2] for k in FP_KEYS] for n in names}
    cols = list(zip(*med.values()))
    mu = [sum(c) / len(c) for c in cols]
    sd = [max(1e-9, (sum((x - m) ** 2 for x in c) / len(c)) ** 0.5) for c, m in zip(cols, mu)]
    z = {n: [(x - m) / s for x, m, s in zip(med[n], mu, sd)] for n in names}

    def dist(p, q):
        return sum((x - y) ** 2 for x, y in zip(z[p], z[q])) ** 0.5
    nn = {n: min((dist(n, m), m) for m in names if m != n) for n in names}
    styles = []                       # greedy: a variant starts a new style unless it is within radius of one
    for n in names:
        if not any(dist(n, c) < a.radius for c in styles):
            styles.append(n)
    close = sorted((round(d, 2), n, m) for n, (d, m) in nn.items() if d < a.radius)
    return {"variants": len(names), "distinct_styles": len(styles), "radius": a.radius,
            "nn_distance_median": round(sorted(d for d, _ in nn.values())[len(nn) // 2], 2),
            "near_duplicates": close[:40], "fingerprints": {n: dict(zip(FP_KEYS, med[n])) for n in names}}


# ----------------------------------------------------------------------------- SFT selection
def _strip_wait(row: dict) -> dict | None:
    """Drop wait() calls from the assistant turn (the student's pace is its own latency); None if nothing is left."""
    msgs = []
    for m in row["prompt"]:
        if m.get("role") == "assistant" and m.get("tool_calls"):
            calls = [c for c in m["tool_calls"] if (c.get("function") or {}).get("name") != "wait"]
            if not calls:
                continue
            m = dict(m, tool_calls=calls)
        msgs.append(m)
    if not any(m.get("role") == "assistant" and m.get("tool_calls") for m in msgs):
        return None
    return dict(row, prompt=msgs)


def _wait_row(row: dict, ticks: int) -> dict | None:
    """A turn whose only call was wait(): keep it as one wait(ticks) call, the student's way of saying "nothing to do
    now" (the teacher's own wait length is just its pace). None if the row has no wait call to keep."""
    msgs, found = [], False
    for m in row["prompt"]:
        if m.get("role") == "assistant" and m.get("tool_calls"):
            calls = m["tool_calls"]
            if not calls or any((c.get("function") or {}).get("name") != "wait" for c in calls):
                return None
            m = dict(m, tool_calls=[{"type": "function", "function": {"name": "wait", "arguments": {"ticks": int(ticks)}}}])
            found = True
        msgs.append(m)
    return dict(row, prompt=msgs) if found else None


_ID_ARGS = ("units", "target", "node", "building", "unit")   # v2 tool arguments that name an entity (x, y: tiles)
_STATE_ID_RES = [re.compile(p) for p in (
    r"\bid (\d+)",                        # "Your hq: id 1 at (10,10)"
    r"\b(\d+) at \(",                     # buildings, known enemy buildings, brass nodes, masts
    r"\[ids ([\d,]+)",                    # unit lists (a cut list ends in "...")
    r"ready: ([\d,]+)",                   # ability-ready lists
    r"\b(?:building|lab|barracks|factory|hq|depot|turret|sensor|mast|worker|infantry|antiarmor|tank|siege|drone)"
    r" (\d+)\b")]                         # "Can train: building 54:", events "infantry 160 ready", "worker 9 under attack"


def _unlisted_ids(row: dict) -> list[int]:
    """Entity ids the row's tool calls name that its v2 state text does not show. The state cuts long lists ("...",
    "(+6 more)") and the scripted teacher sees the whole game, so a few of its targets are ids the student cannot
    know. Such a target contradicts the rules ("Use only the ids and brass nodes it lists"). The notes before STATE
    do not count: ids must be in the current state."""
    users = [m for m in row.get("prompt", []) if m.get("role") == "user"]
    if not users:
        return []
    state = str(users[-1].get("content", "")).split("\nSTATE\n", 1)[-1]
    shown = {int(x) for r in _STATE_ID_RES for m in r.findall(state) for x in m.split(",") if x}
    out = []
    for m in row["prompt"]:
        if m.get("role") != "assistant":
            continue
        for c in m.get("tool_calls") or []:
            args = (c.get("function") or {}).get("arguments") or {}
            if isinstance(args, str):
                args = json.loads(args or "{}")
            for k in _ID_ARGS:
                v = args.get(k)
                out += [x for x in (v if isinstance(v, list) else [v]) if isinstance(x, int) and x not in shown]
    return out


def select(a) -> dict:
    """Winning turns of recording seats against opponents rated >= --min-opp-elo, wait() stripped. Then, so no
    style or side dominates: at most --cap-per-variant rows per variant and, with --balance-factions, as many
    Hackers rows as Suits rows (random, seeded). Two passes over the export; rows are never all held in memory."""
    rj = json.loads(Path(a.ratings).read_text())
    elo = {r["variant"]: r["elo"] for r in rj["ratings"]}
    ruleset = str(rj.get("ruleset", "v1"))
    paced, every, by_pairing, arch = set(), {}, {}, {}
    voi = set()     # --voi games record no prompt: a paced twin's rows there would carry the wrong prompt
    for bp in a.batch.split(","):
        batch = json.loads(Path(bp).read_text())
        _require_ruleset(f"batch {bp}", batch_ruleset(batch), ruleset)
        voi |= {p["name"] for p in batch["pairings"] if "voi" in p}
        paced |= {v["name"] for v in batch.get("variants", []) if v.get("paced")}
        every.update({v["name"]: v.get("tune", {}).get("every") for v in batch.get("variants", [])})
        arch.update({v["name"]: v.get("archetype") for v in batch.get("variants", [])})
        tag = batch.get("batch_id", "")
        by_pairing.update({(tag, p["name"]): p["v"] for p in batch["pairings"]})
    stats = defaultdict(int)

    def league_seat(md):
        if md.get("variant") and md.get("opponent"):   # a row select() already kept: it names both seats
            p = int(md.get("player", 0))
            return [md["variant"], md["opponent"]] if p == 0 else [md["opponent"], md["variant"]]
        mid = str(md.get("match_id", ""))
        tag = str(md.get("batch_id", "")) or a.batch_tag
        v = by_pairing.get((tag, mid.split("__")[0]))
        if v is None and len({t for t, _ in by_pairing}) == 1:   # one league: match ids alone are unique
            v = by_pairing.get((next(iter(by_pairing))[0], mid.split("__")[0]))
        return v

    eligible = []                       # (row index, variant, faction)
    seen_rows: set[str] = set()
    for i, row in enumerate(read_jsonl(Path(a.inp))):
        md = row.get("metadata") or {}
        if str(md.get("ruleset", "v1")) != ruleset:   # halo_export writes metadata.ruleset for non-v1 rows
            stats["other_ruleset"] += 1
            continue
        if voi and str(md.get("match_id", "")).split("__")[0] in voi:
            stats["voi_game"] += 1
            continue
        v = league_seat(md)
        p = int(md.get("player", -1))
        if v is None or p not in (0, 1):
            stats["not_league"] += 1
        elif v[p] not in paced:
            stats["not_recorded_seat"] += 1
        elif not md.get("won", False):
            stats["not_won"] += 1
        elif elo.get(v[1 - p], 0.0) < a.min_opp_elo:
            stats["weak_opponent"] += 1
        elif (sr := _strip_wait(row) or (_wait_row(row, a.wait_ticks) if getattr(a, "keep_wait_only", False) else None)) is None:
            stats["wait_only"] += 1
        elif ruleset == "v2" and _unlisted_ids(sr):
            stats["unlisted_id"] += 1       # the target names an id the state cut from its lists
        else:
            if not any(c.get("function", {}).get("name") != "wait" for m in sr["prompt"] for c in m.get("tool_calls") or []):
                stats["wait_only_kept"] += 1
            key = hashlib.sha1(json.dumps(sr["prompt"][1:], sort_keys=True).encode()).hexdigest()
            if key in seen_rows:            # same state text and same answer (e.g. an opening two games share)
                stats["duplicate"] += 1
                continue
            seen_rows.add(key)
            eligible.append((i, v[p], str(md.get("faction", "?"))))
    rng = random.Random(a.seed)
    rng.shuffle(eligible)
    if a.cap_per_variant:
        seen = defaultdict(int)
        capped = []
        for e in eligible:
            seen[e[1]] += 1
            if seen[e[1]] <= a.cap_per_variant:
                capped.append(e)
        stats["over_variant_cap"] = len(eligible) - len(capped)
        eligible = capped
    if a.balance_factions:
        by_f = defaultdict(list)
        for e in eligible:
            by_f[e[2]].append(e)
        n = min(len(by_f.get("hackers", [])), len(by_f.get("suits", [])))
        eligible = by_f.get("hackers", [])[:n] + by_f.get("suits", [])[:n]
        stats["faction_balance_dropped"] = sum(len(x) for x in by_f.values()) - len(eligible)
    keep = {e[0] for e in eligible}
    kept_games, kept_variants = set(), set()
    with open(a.out, "w") as fo:
        for i, row in enumerate(read_jsonl(Path(a.inp))):
            if i not in keep:
                continue
            md = row.get("metadata") or {}
            v = league_seat(md)
            p = int(md["player"])
            r = _strip_wait(row) or _wait_row(row, a.wait_ticks)
            r["metadata"] = dict(md, source="league", variant=v[p], opponent=v[1 - p],
                                 opponent_elo=elo.get(v[1 - p], 0.0), every=every.get(v[p]),
                                 archetype=arch.get(v[p]), opponent_archetype=arch.get(v[1 - p]))
            fo.write(json.dumps(r, ensure_ascii=False, separators=(",", ":")) + "\n")
            stats["kept"] += 1
            kept_games.add(md.get("match_id"))
            kept_variants.add(v[p])
    stats["games"] = len(kept_games)
    stats["variants"] = len(kept_variants)
    return dict(stats)


def harvest(a) -> dict:
    """Export a league's winning turns in chunks of trace files (the exporter holds a whole export in memory) and
    keep only the rows select() would take before its caps: recorded seat, won, opponent >= --min-opp-elo, more
    than a wait. Run select (with --cap-per-variant / --balance-factions) on the result."""
    import contextlib
    import io
    import halo_export
    files = [str(f) for f in iter_trace_files([a.trace_dir])]
    out = Path(a.out)
    tmp = out.with_name(out.stem + ".chunk.jsonl")
    sel = out.with_name(out.stem + ".chunk.sel.jsonl")
    total = defaultdict(int)
    with open(out, "w") as fo:
        for i in range(0, len(files), a.chunk):
            with contextlib.redirect_stdout(io.StringIO()):
                halo_export.main([*files[i:i + a.chunk], "--winner-only", "--controller-type", "scripted",
                                  "--plan-placement", "split", "--thinking-style", "none", "--out", str(tmp)])
            st = select(argparse.Namespace(batch=a.batch, ratings=a.ratings, inp=str(tmp), min_opp_elo=a.min_opp_elo,
                                           out=str(sel), cap_per_variant=0, balance_factions=False, batch_tag="", seed=0,
                                           keep_wait_only=a.keep_wait_only, wait_ticks=a.wait_ticks))
            for k, v in st.items():
                if k not in ("games", "variants"):
                    total[k] += v
            total["games"] += st.get("games", 0)
            with open(sel) as fs:
                for line in fs:
                    fo.write(line)
            for f in (tmp, sel, Path(str(tmp) + ".halo.yaml")):
                f.unlink(missing_ok=True)
            print(json.dumps({"files": min(i + a.chunk, len(files)), "of": len(files), "kept": total["kept"]}), flush=True)
    return dict(total)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("gen")
    g.add_argument("--variants", type=int, default=100)
    g.add_argument("--games", type=int, default=2000)
    g.add_argument("--paced-frac", type=float, default=0.5, help="share of variants that play at LLM pace and record")
    g.add_argument("--seed", type=int, default=0)
    g.add_argument("--seed-start", type=int, default=20000)
    g.add_argument("--max-ticks", type=int, default=36000)
    g.add_argument("--batch-id", default="")
    g.add_argument("--anchor-frac", type=float, default=0.0, help="share of games against scripted normal/hard")
    g.add_argument("--parent-batch", default="", help="evolve from this rated league batch")
    g.add_argument("--parent-ratings", default="")
    g.add_argument("--keep", type=int, default=15, help="evolve: paced variants that survive")
    g.add_argument("--opp-top", type=int, default=15, help="evolve: top fast variants kept as opponents")
    g.add_argument("--prefix", default="w", help="evolve: name prefix of the mutants (unique per generation)")
    g.add_argument("--fresh", type=int, default=0, help="evolve: new random paced variants added for diversity")
    g.add_argument("--paced-every", default="", help="comma list of decision intervals (ticks) for paced variants")
    g.add_argument("--diverse", action="store_true", help="pick --variants recording variants by farthest-point spread")
    g.add_argument("--candidates", type=int, default=800, help="diverse: random candidates per archetype")
    g.add_argument("--rematch", action="store_true", help="replay --parent-batch's variants, opponents by rating")
    g.add_argument("--rematch-up", type=float, default=50.0, help="rematch: opponents centred this far above")
    g.add_argument("--rematch-width", type=float, default=200.0)
    g.add_argument("--ruleset", choices=("v1", "v2"), default="v1",
                   help="v2: variants from the v2 archetype table, base_config ruleset v2 (a league never mixes rulesets)")
    g.add_argument("--maps", default="", help="v2: comma list of maps, each game's map = maps[seed %% len] written into "
                                              "its pairing (default rules.map_pool); 'pool' leaves the draw to the sim")
    g.add_argument("--balanced", action="store_true",
                   help="v2: equal focus games per recording variant, sides alternated, maps rotated, opponents by "
                        "archetype (default: random draws)")
    g.add_argument("--voi", action="store_true", help="add value-of-information games (omniscient vs fogged twins, "
                                                      "adaptive vs each fixed archetype; docs/depth.md §5)")
    g.add_argument("--voi-twins", type=int, default=8, help="voi: fixed variants played omniscient and fogged")
    g.add_argument("--voi-adaptive-twins", type=int, default=3, help="voi: adaptive variants played omniscient and fogged")
    g.add_argument("--voi-opps", type=int, default=4, help="voi: common fixed opponents besides normal and hard")
    g.add_argument("--voi-games", type=int, default=3, help="voi: seeds per twin and opponent (each played twice)")
    g.add_argument("--voi-adaptive-games", type=int, default=20, help="voi: adaptive games per fixed archetype")
    g.add_argument("--out", required=True)
    r = sub.add_parser("rate", help="ratings over one or more leagues: batch trace_dir [batch trace_dir ...]")
    r.add_argument("pairs", nargs="+")
    r.add_argument("--out", required=True)
    dv = sub.add_parser("diversity", help="behaviour fingerprints: batch trace_dir [batch trace_dir ...]")
    dv.add_argument("pairs", nargs="+")
    dv.add_argument("--radius", type=float, default=1.0, help="z-space distance under which two variants count as one style")
    dv.add_argument("--min-games", type=int, default=3)
    dv.add_argument("--out", required=True)
    hv = sub.add_parser("harvest", help="chunked export + select filters: batch ratings trace_dir --out")
    hv.add_argument("batch")
    hv.add_argument("ratings")
    hv.add_argument("trace_dir")
    hv.add_argument("--min-opp-elo", type=float, default=0.0)
    hv.add_argument("--chunk", type=int, default=200, help="trace files per export chunk")
    for x in (hv,):
        x.add_argument("--keep-wait-only", action="store_true", help="keep turns whose only call is wait() as one wait call")
        x.add_argument("--wait-ticks", type=int, default=20, help="ticks of that kept wait() call")
    hv.add_argument("--out", required=True)
    s = sub.add_parser("select")
    s.add_argument("batch")
    s.add_argument("ratings")
    s.add_argument("inp")
    s.add_argument("--min-opp-elo", type=float, default=0.0)
    s.add_argument("--cap-per-variant", type=int, default=0, help="max rows per variant (0 = no cap)")
    s.add_argument("--balance-factions", action="store_true", help="as many Hackers rows as Suits rows")
    s.add_argument("--batch-tag", default="", help="batch_id of the export when several batches are passed")
    s.add_argument("--seed", type=int, default=0)
    s.add_argument("--keep-wait-only", action="store_true", help="keep turns whose only call is wait() as one wait call")
    s.add_argument("--wait-ticks", type=int, default=20, help="ticks of that kept wait() call")
    s.add_argument("--out", required=True)
    a = ap.parse_args(argv)
    if a.cmd == "gen":
        b = gen(a)
        Path(a.out).write_text(json.dumps(b, indent=1))
        info = {"out": a.out, "games": len(b["pairings"]), "variants": len(b["variants"]),
                "paced": sum(v["paced"] for v in b["variants"])}
        if a.ruleset != "v1":
            info["ruleset"] = a.ruleset
        if a.voi:
            info["voi_games"] = sum(1 for p in b["pairings"] if "voi" in p)
        print(json.dumps(info))
    elif a.cmd == "rate":
        res = rate(a)
        Path(a.out).write_text(json.dumps(res, indent=1))
        print(json.dumps({"games": res["games"], "top": res["ratings"][:5],
                          "anchors": [x for x in res["ratings"] if x["archetype"] == "anchor"]}, indent=1))
    elif a.cmd == "harvest":
        print(json.dumps(harvest(a)))
    elif a.cmd == "diversity":
        res = diversity(a)
        Path(a.out).write_text(json.dumps(res, indent=1))
        print(json.dumps({k: v for k, v in res.items() if k != "fingerprints"}, indent=1))
    else:
        print(json.dumps(select(a)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
