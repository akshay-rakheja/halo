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
import json
import math
import random
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from common import is_eval_seed, read_jsonl  # noqa: E402

ANCHORS = ("easy", "normal", "hard")
ORDERS = (["hackers", "suits"], ["suits", "hackers"])
RULES_PROMPT = {"rules": True, "native_tools": True, "plan": True, "max_commands": 12, "advisor": False}
PACED_EVERY = (60, 80, 100, 100, 120, 150)   # ticks between decisions, weighted toward Gemma's local ~100
FAST_EVERY = (10, 20, 40)

# Knob ranges per archetype: (lo, hi) ints/floats are uniform, tuples of choices pick one, a bare value is fixed.
_COMMON = {"reissue": (40, 300), "queue_depth": (1, 3), "defend_radius": (8.0, 20.0), "retreat_frac": (0.0, 0.45),
           "regroup": [True, False], "value_compare": [True, False], "carry_scaled_workers": [True, False],
           "hijack": [True, False], "pull_workers": [False, False, True], "focus_hq": [True, True, False],
           "tank_pref": [False, False, True], "scout_at": [-1, 900, 1500, 2400, 4000]}
ARCHETYPES = {
    "rush": {"workers": (6, 9), "barracks_at": (4, 6), "max_barracks": (2, 3), "max_factory": 1,
             "factory_at": [9000, 99999], "first_wave": (4, 7), "wave_growth": (0, 2), "attack_after": (1200, 2400),
             "advantage": (0.0, 0.6), "retreat_frac": (0.0, 0.2), "focus_hq": True},
    "boom": {"workers": (14, 20), "barracks_at": (7, 10), "max_barracks": (2, 4), "max_factory": (1, 2),
             "factory_at": (2400, 4800), "first_wave": (12, 20), "wave_growth": (3, 6), "attack_after": (4800, 8400),
             "advantage": (0.8, 1.5), "retreat_frac": (0.2, 0.4), "regroup": True},
    "tank": {"workers": (10, 16), "barracks_at": (5, 7), "max_barracks": (1, 2), "max_factory": (2, 3),
             "factory_at": (1500, 3000), "tank_pref": True, "first_wave": (6, 12), "wave_growth": (2, 4),
             "attack_after": (3000, 6000), "advantage": (0.5, 1.3)},
    "turtle": {"workers": (12, 18), "barracks_at": (6, 8), "max_barracks": (2, 3), "max_factory": (1, 2),
               "factory_at": (2400, 6000), "defend_radius": (18.0, 24.0), "first_wave": (14, 22),
               "wave_growth": (2, 5), "attack_after": (7200, 12000), "advantage": (1.2, 2.0), "pull_workers": True},
    "raider": {"workers": (10, 14), "barracks_at": (5, 7), "max_barracks": (1, 3), "max_factory": 1,
               "factory_at": (3000, 7200), "hijack": True, "scout_at": [600, 900, 1500], "first_wave": (6, 10),
               "wave_growth": (1, 3), "attack_after": (2400, 4800), "advantage": (0.3, 1.0)},
    "wild": {"workers": (6, 20), "barracks_at": (4, 10), "max_barracks": (1, 4), "max_factory": (1, 3),
             "factory_at": (1200, 99999), "first_wave": (4, 22), "wave_growth": (0, 6), "attack_after": (1200, 12000),
             "advantage": (0.0, 2.0)},
}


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
    if a.parent_batch:
        paced, opponents = evolve_pool(a, rng)
        variants = paced + opponents
        how = (f"evolved from {a.parent_batch}: top {a.keep} paced variants + mutants + {a.fresh} fresh; "
               f"opponents the top {a.opp_top} fast variants and easy/normal/hard ({a.anchor_frac:.0%} of games vs normal/hard)")
    else:
        n_paced = round(a.variants * a.paced_frac)
        variants = [sample_variant(rng, i, i < n_paced, paced_every=paced_every(a)) for i in range(a.variants)]
        variants += [{"name": lv, "archetype": "anchor", "paced": False, "tune": {}} for lv in ANCHORS]
        paced = [v for v in variants if v["paced"]]
        opponents = variants
        how = f"{a.variants} sampled variants ({n_paced} paced) plus easy/normal/hard anchors"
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
    batch = json.loads(Path(a.batch).read_text())
    elo = {r["variant"]: r["elo"] for r in json.loads(Path(a.ratings).read_text())["ratings"]}
    paced = {v["name"] for v in batch.get("variants", []) if v.get("paced")}
    every = {v["name"]: v.get("tune", {}).get("every") for v in batch.get("variants", [])}
    by_pairing = {p["name"]: p["v"] for p in batch["pairings"]}
    stats = defaultdict(int)
    kept_games = set()
    with open(a.out, "w") as fo:
        for row in read_jsonl(Path(a.inp)):
            md = row.get("metadata") or {}
            v = by_pairing.get(str(md.get("match_id", "")).split("__")[0])
            p = int(md.get("player", -1))
            if v is None or p not in (0, 1):
                stats["not_league"] += 1
                continue
            if v[p] not in paced:
                stats["not_recorded_seat"] += 1
                continue
            if not md.get("won", False):
                stats["not_won"] += 1
                continue
            opp = elo.get(v[1 - p], 0.0)
            if opp < a.min_opp_elo:
                stats["weak_opponent"] += 1
                continue
            r = _strip_wait(row)
            if r is None:
                stats["wait_only"] += 1
                continue
            r["metadata"] = dict(md, source="league", variant=v[p], opponent=v[1 - p], opponent_elo=opp,
                                 every=every.get(v[p]))
            fo.write(json.dumps(r, ensure_ascii=False, separators=(",", ":")) + "\n")
            stats["kept"] += 1
            kept_games.add(md.get("match_id"))
    stats["games"] = len(kept_games)
    return dict(stats)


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
    g.add_argument("--out", required=True)
    r = sub.add_parser("rate", help="ratings over one or more leagues: batch trace_dir [batch trace_dir ...]")
    r.add_argument("pairs", nargs="+")
    r.add_argument("--out", required=True)
    s = sub.add_parser("select")
    s.add_argument("batch")
    s.add_argument("ratings")
    s.add_argument("inp")
    s.add_argument("--min-opp-elo", type=float, default=0.0)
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
    else:
        print(json.dumps(select(a)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
