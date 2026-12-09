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
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import random
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from common import is_eval_seed, iter_trace_files, read_jsonl  # noqa: E402

ANCHORS = ("easy", "normal", "hard")
ORDERS = (["hackers", "suits"], ["suits", "hackers"])
RULES_PROMPT = {"rules": True, "native_tools": True, "plan": True, "max_commands": 12, "advisor": False}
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
    mind = [float("inf")] * len(cands)
    taken = {a: 0 for a in archs}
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
    out = []
    for k, i in enumerate(chosen):
        a, tune = cands[i]
        t = dict(tune)
        t["every"] = paced_every[sum(1 for c in chosen[:k] if cands[c][0] == a) % len(paced_every)]
        out.append({"name": f"{prefix}{k:03d}-{a}-p", "archetype": a, "paced": True, "tune": t})
    return out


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


def seat(v: dict) -> dict:
    """Controller config for one variant (anchors are the plain levels)."""
    if v["archetype"] == "anchor":
        return {"type": "scripted", "level": v["name"], "variant": v["name"]}
    c = {"type": "scripted", "level": "normal", "variant": v["name"], "tune": v["tune"]}
    if v["paced"]:
        c["record_prompt"] = dict(RULES_PROMPT)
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
        parents.update({v["name"]: v for v in json.loads(Path(bp).read_text())["variants"]})
    rated = json.loads(Path(a.parent_ratings).read_text())["ratings"]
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
    if a.rematch:
        return rematch(a, rng)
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
    return {"batch_id": a.batch_id or Path(a.out).stem,
            "_doc": f"Scripted-variant league (free, local): {how}; paced variants record the rules-only prompt. "
                    f"{len(pairings)} games, one training seed and a random side each. "
                    f"harness/variant_league.py gen --seed {a.seed} --seed-start {a.seed_start}.",
            "base_config": {"map": "res://data/maps/district_one.json", "max_ticks": a.max_ticks, "time_mode": "fast",
                            "trace_lean": True},
            "factions": [list(o) for o in ORDERS], "timeout_s": 900,
            "variants": variants, "pairings": pairings}


def rematch(a, rng: random.Random) -> dict:
    """Another round between the same variants (no mutation), opponents drawn near or a bit above each recording
    variant's rating so more games are between strong players; --anchor-frac of games against normal/hard."""
    parent = json.loads(Path(a.parent_batch).read_text())
    variants = parent["variants"]
    elo = {r["variant"]: r["elo"] for r in json.loads(Path(a.parent_ratings).read_text())["ratings"]}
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
    """(variant at p0, variant at p1, p0's score: 1 win / 0.5 draw / 0 loss) per finished game."""
    by_pairing = {p["name"]: p.get("v") for p in batch["pairings"]}
    man = json.loads((trace_dir / "manifest.json").read_text())
    out = []
    for m in man.get("matches", []):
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
    games, meta = [], {}
    for bp, td in zip(a.pairs[::2], a.pairs[1::2]):
        batch = json.loads(Path(bp).read_text())
        games += results(batch, Path(td))
        meta.update({v["name"]: v for v in batch.get("variants", [])})
    elo = bradley_terry(games)
    rec = defaultdict(lambda: [0, 0, 0])
    for x, y, s in games:
        for n, sc in ((x, s), (y, 1.0 - s)):
            rec[n][0 if sc == 1.0 else 1 if sc == 0.0 else 2] += 1
    table = sorted(({"variant": n, "elo": e, "wins": rec[n][0], "losses": rec[n][1], "draws": rec[n][2],
                     "archetype": meta.get(n, {}).get("archetype", "?"), "paced": meta.get(n, {}).get("paced", False),
                     "every": meta.get(n, {}).get("tune", {}).get("every")} for n, e in elo.items()),
                   key=lambda r: -r["elo"])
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
        by_pairing = {p["name"]: p.get("v") for p in batch["pairings"]}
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


def select(a) -> dict:
    """Winning turns of recording seats against opponents rated >= --min-opp-elo, wait() stripped. Then, so no
    style or side dominates: at most --cap-per-variant rows per variant and, with --balance-factions, as many
    Hackers rows as Suits rows (random, seeded). Two passes over the export; rows are never all held in memory."""
    elo = {r["variant"]: r["elo"] for r in json.loads(Path(a.ratings).read_text())["ratings"]}
    paced, every, by_pairing = set(), {}, {}
    for bp in a.batch.split(","):
        batch = json.loads(Path(bp).read_text())
        paced |= {v["name"] for v in batch.get("variants", []) if v.get("paced")}
        every.update({v["name"]: v.get("tune", {}).get("every") for v in batch.get("variants", [])})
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
        elif (sr := _strip_wait(row)) is None:
            stats["wait_only"] += 1
        else:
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
            r = _strip_wait(row)
            r["metadata"] = dict(md, source="league", variant=v[p], opponent=v[1 - p],
                                 opponent_elo=elo.get(v[1 - p], 0.0), every=every.get(v[p]))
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
                                           out=str(sel), cap_per_variant=0, balance_factions=False, batch_tag="", seed=0))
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
    s.add_argument("--out", required=True)
    a = ap.parse_args(argv)
    if a.cmd == "gen":
        b = gen(a)
        Path(a.out).write_text(json.dumps(b, indent=1))
        print(json.dumps({"out": a.out, "games": len(b["pairings"]), "variants": len(b["variants"]),
                          "paced": sum(v["paced"] for v in b["variants"])}))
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
