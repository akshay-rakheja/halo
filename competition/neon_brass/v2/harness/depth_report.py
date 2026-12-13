#!/usr/bin/env python3
"""Strategic-depth scorecard for a scripted-variant league (docs/depth.md section 5).

Groups the league's variants by archetype (the easy/normal/hard anchors are their own groups), builds the
group-vs-group win matrix from the batch manifests, and solves the zero-sum meta-game between the groups. A deep
game has several strategies in its equilibrium, no fixed strategy that beats the field, and a counter for every
strategy. A shallow one has a single dominant plan.

    python3 harness/depth_report.py harness/batches/league_v2a.json traces/league_v2a \
        harness/batches/league_v2b.json traces/league_v2b harness/batches/league_v2c.json traces/league_v2c \
        --matrix --out traces/depth_v1.json

Reads only manifest.json and the batch files (seconds for 9,000 games). Stdlib only.

Also reported (docs/spec-v2.md; empty or null when the games don't record them): the ruleset (batches of two
rulesets are refused), end_reason shares (hq / elimination / mast / tick_cap), median minutes per map, and the value
of information from `variant_league.py gen --voi` games:
- adaptive: the adaptive group's mean win rate against the fixed archetypes (each archetype weighs the same) minus the
  best fixed archetype's mean win rate against the other fixed archetypes (anchors and adaptive left out of both, so
  the schedule cannot tilt it); pairs under --min-games are skipped;
- omniscient: the same variant, same seed, map, seats and factions, played omniscient and fogged: its mean score
  omniscient minus fogged, over every pair with both games finished (overall, fixed vs adaptive twins, per group).
Omniscient games feed only that gap; every other metric uses fogged games.
"""
from __future__ import annotations

import argparse
import json
import math
import statistics
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import variant_league as vl  # noqa: E402
from common import batch_ruleset  # noqa: E402

ANCHORS = vl.ANCHORS
TICKS_PER_MIN = 1200
GAME_KEYS = ("names", "groups", "factions", "winner", "ticks")
END_REASONS = ("hq", "elimination", "mast", "tick_cap")


def load_games(pairs: list[str]) -> list[dict]:
    """One dict per finished fogged game: names, groups and factions per seat, winner (0/1/2) and length in ticks."""
    return [{k: g[k] for k in GAME_KEYS} for g in load_games_ex(pairs)[0] if not g.get("omni")]


def _v2_default_map() -> str:
    try:
        return str(json.loads(vl.V2_RULES.read_text())["default_map"])
    except (OSError, KeyError, json.JSONDecodeError):
        return vl.V2_POOL_DEFAULT[0]


def _map_of(summary: dict, pairing: dict, base_map, ruleset: str, seed) -> str:
    """The map a game was played on: the runner's summary, else the pairing's or batch's config (spec-v2 §1)."""
    if summary.get("map"):
        return str(summary["map"])
    mp = (pairing.get("config") or {}).get("map") or base_map
    if mp == "pool":
        pool = vl.v2_map_pool()
        return pool[int(seed) % len(pool)] if seed is not None else "pool"
    if mp:
        return Path(str(mp)).stem                       # res://data/maps/district_one.json -> district_one
    return "district_one" if ruleset == "v1" else _v2_default_map()


def load_games_ex(pairs: list[str]) -> tuple[list[dict], str]:
    """(games, ruleset): load_games' dicts plus "map", "end_reason" (when the summary has one), "omni" (a seat played
    omniscient) and "voi" (the pairing's --voi tag, with "seat" = the twin's seat and a pair id unique across batches).
    Groups of an omniscient seat are its variant's archetype."""
    if len(pairs) % 2:
        raise SystemExit("depth_report takes batch trace_dir pairs")
    games, rulesets = [], {}
    for bi, (bp, td) in enumerate(zip(pairs[::2], pairs[1::2])):
        batch = json.loads(Path(bp).read_text())
        rs = rulesets[bp] = batch_ruleset(batch)
        arch = {v["name"]: v.get("archetype", "?") for v in batch.get("variants", [])}
        by_pairing = {p["name"]: p for p in batch.get("pairings", [])}
        base_map = (batch.get("base_config") or {}).get("map")
        man = json.loads((Path(td) / "manifest.json").read_text())
        for m in man.get("matches", []):
            p = by_pairing.get(m.get("pairing")) or {}
            names = p.get("v") or vl.seat_names(m)
            s = m.get("summary") or {}
            if m.get("status") != "ok" or names is None or s.get("winner") is None:
                continue
            labels = list(m.get("labels") or []) + ["", ""]
            omni = [str(names[i]).endswith(vl.OMNI_SUFFIX) or bool((p.get(f"p{i}") or {}).get("omniscient"))
                    or str(labels[i]).endswith(vl.OMNI_SUFFIX) for i in (0, 1)]
            base = [str(n)[: -len(vl.OMNI_SUFFIX)] if str(n).endswith(vl.OMNI_SUFFIX) else n for n in names]
            g = {"names": list(names), "groups": [n if n in ANCHORS else arch.get(n, "?") for n in base],
                 "factions": list(m.get("factions") or ["?", "?"]), "winner": int(s["winner"]),
                 "ticks": int(s.get("ticks", 0)), "map": _map_of(s, p, base_map, rs, m.get("seed"))}
            if "end_reason" in s:
                g["end_reason"] = str(s["end_reason"])
            if any(omni):
                g["omni"] = True
            if isinstance(p.get("voi"), dict):
                v = dict(p["voi"])
                if v.get("kind") in ("fog", "omni") and v.get("twin") in base:
                    v["seat"] = base.index(v["twin"])
                    v["pair"] = f"{bi}:{v.get('pair')}"
                g["voi"] = v
            games.append(g)
    if len(set(rulesets.values())) > 1:
        raise SystemExit(f"depth_report: these batches mix rulesets ({rulesets}); a scorecard is for one ruleset")
    return games, next(iter(rulesets.values()), "v1")


def win_matrix(games: list[dict]) -> dict[tuple[str, str], list[float]]:
    """(a, b) -> [score of a vs b, games]; a draw scores 0.5. Mirrors (a == b) are kept but unused by the metrics."""
    m: dict[tuple[str, str], list[float]] = defaultdict(lambda: [0.0, 0.0])
    for g in games:
        a, b = g["groups"]
        s = 1.0 if g["winner"] == 0 else 0.0 if g["winner"] == 1 else 0.5
        m[(a, b)][0] += s
        m[(a, b)][1] += 1
        m[(b, a)][0] += 1.0 - s
        m[(b, a)][1] += 1
    return m


def rate(m, a: str, b: str, min_games: int) -> float | None:
    s, n = m.get((a, b), (0.0, 0.0))
    return s / n if n >= min_games else None


def solve_nash(names: list[str], m, min_games: int, iters: int = 20000, eta: float = 0.05) -> tuple[dict, float]:
    """Equilibrium of the symmetric zero-sum game with payoff win_rate - 0.5 (pairs under min_games count as even),
    by multiplicative-weights self-play; returns the average strategy and its exploitability (the best pure
    response's edge over 0.5 against it; 0 at an exact equilibrium)."""
    n = len(names)
    pay = [[(rate(m, r, c, min_games) or 0.5) - 0.5 if r != c else 0.0 for c in names] for r in names]
    x = [1.0 / n] * n
    avg = [0.0] * n
    for _ in range(iters):
        u = [sum(pay[i][j] * x[j] for j in range(n)) for i in range(n)]
        top = max(u)
        x = [x[i] * math.exp(eta * (u[i] - top)) for i in range(n)]
        z = sum(x)
        x = [v / z for v in x]
        avg = [a + v for a, v in zip(avg, x)]
    avg = [a / iters for a in avg]
    gap = max(sum(pay[i][j] * avg[j] for j in range(n)) for i in range(n))
    return {nm: avg[i] for i, nm in enumerate(names)}, gap


def counter_pick_value(m, strategies: list[str], nash: dict, min_games: int) -> dict | None:
    """Value of knowing the opponent's strategy, from the win matrix alone (independent of how well any bot
    adapts): the opponent draws a strategy from the equilibrium mix, and a player who knows it picks the strategy
    with the highest observed rate against it. Returns that expected rate minus 0.5 (the equilibrium value) over
    the opponents with at least one counter of >= min_games. The max over noisy cells biases it upward a little."""
    num = den = 0.0
    picks = {}
    for i in strategies:
        q = nash.get(i, 0.0)
        best = max(((j, rate(m, j, i, min_games)) for j in strategies if j != i), key=lambda c: c[1] or -1.0,
                   default=(None, None))
        if q <= 0.0 or best[1] is None:
            continue
        num += q * best[1]
        den += q
        picks[i] = [best[0], round(best[1], 3)]
    if den <= 0.0:
        return None
    return {"value": round(num / den - 0.5, 3), "covered_weight": round(den, 3), "picks": picks}


def _score(g: dict, seat: int) -> float:
    return 1.0 if g["winner"] == seat else 0.0 if g["winner"] == 1 - seat else 0.5


def _mean(xs: list[float]) -> float | None:
    return sum(xs) / len(xs) if xs else None


def _r3(x: float | None) -> float | None:
    return round(x, 3) if x is not None else None


def adaptive_voi(m, strategies: list[str], min_games: int, adaptive: str = "adaptive") -> dict | None:
    """Adaptive group's mean rate vs the fixed archetypes minus the best fixed archetype's mean rate vs the others
    (equal weight per opponent archetype; pairs under min_games skipped). None without an adaptive group."""
    if adaptive not in strategies:
        return None
    fixed = [s for s in strategies if s != adaptive]
    vs = {x: rate(m, adaptive, x, min_games) for x in fixed}
    covered = {x: r for x, r in vs.items() if r is not None}
    a_rate = _mean(list(covered.values()))
    best = None
    for f in fixed:
        rs = [r for r in (rate(m, f, y, min_games) for y in fixed if y != f) if r is not None]
        if rs and (best is None or _mean(rs) > best[1]):
            best = (f, _mean(rs), len(rs))
    edge = a_rate - best[1] if a_rate is not None and best is not None else None
    return {"group": adaptive, "vs_fixed": _r3(a_rate), "fixed_covered": len(covered), "fixed_total": len(fixed),
            "by_archetype": {x: round(r, 3) for x, r in sorted(covered.items())},
            "best_fixed": {"group": best[0], "vs_fixed": _r3(best[1]), "covered": best[2]} if best else None,
            "edge": _r3(edge)}


def omniscient_voi(games: list[dict], adaptive: str = "adaptive") -> dict | None:
    """Mean score of the twin omniscient minus fogged over every --voi pair with both games finished."""
    pairs: dict = defaultdict(dict)
    for g in games:
        v = g.get("voi") or {}
        if v.get("kind") in ("fog", "omni") and "seat" in v:
            pairs[v["pair"]][v["kind"]] = (_score(g, v["seat"]), g["groups"][v["seat"]])
    done = [(d["omni"][0] - d["fog"][0], d["fog"][0], d["omni"][0], d["fog"][1]) for d in pairs.values()
            if "fog" in d and "omni" in d]
    if not done:
        return None

    def summ(rows):
        return {"pairs": len(rows), "gap": _r3(_mean([r[0] for r in rows])),
                "fog": _r3(_mean([r[1] for r in rows])), "omni": _r3(_mean([r[2] for r in rows]))} if rows else None
    by_group = defaultdict(list)
    for r in done:
        by_group[r[3]].append(r)
    return {**summ(done), "fixed": summ([r for r in done if r[3] != adaptive]),
            "adaptive": summ([r for r in done if r[3] == adaptive]),
            "by_group": {k: summ(v) for k, v in sorted(by_group.items())}}


def v2_metrics(all_games: list[dict], games: list[dict], m, strategies: list[str], min_games: int,
               ruleset: str) -> dict:
    """Ruleset, end reasons, minutes per map and value of information (see the module doc)."""
    reasons = [g["end_reason"] for g in games if "end_reason" in g]
    share = None
    if reasons:
        keys = list(END_REASONS) + sorted({r for r in reasons if r not in END_REASONS})
        share = {k: round(reasons.count(k) / len(reasons), 3) for k in keys}
    by_map = defaultdict(list)
    for g in games:
        if g.get("map"):
            by_map[g["map"]].append(g["ticks"])
    return {
        "ruleset": ruleset,
        "end_reasons": {"games": len(reasons), "share": share} if reasons else None,
        "minutes_by_map": {k: {"games": len(t), "median_minutes": round(statistics.median(t) / TICKS_PER_MIN, 2)}
                           for k, t in sorted(by_map.items())} or None,
        "omniscient_games": len(all_games) - len(games),
        "voi": {"adaptive": adaptive_voi(m, strategies, min_games), "omniscient": omniscient_voi(all_games)},
    }


def report(games: list[dict], min_games: int = 20, support_min: float = 0.05, counter_min: float = 0.6,
           ruleset: str = "v1") -> dict:
    all_games = games
    games = [g for g in all_games if not g.get("omni")]      # omniscient games feed only the information gap
    m = win_matrix(games)
    groups = sorted({g for x in games for g in x["groups"]})
    strategies = [g for g in groups if g not in ANCHORS]
    anchors = [a for a in ("normal", "hard") if a in groups]
    nash_s, gap_s = solve_nash(strategies, m, min_games)
    nash_a, gap_a = solve_nash(strategies + anchors, m, min_games)
    rows = []
    for g in strategies + [a for a in ANCHORS if a in groups]:
        others = [o for o in groups if o != g]
        s = sum(m[(g, o)][0] for o in others)
        n = sum(m[(g, o)][1] for o in others)
        counters = [(o, rate(m, o, g, min_games)) for o in others]
        counters = [c for c in counters if c[1] is not None]
        best = max(counters, key=lambda c: c[1]) if counters else (None, None)
        rows.append({"group": g, "games": int(n), "vs_field": round(s / n, 3) if n else None,
                     "nash": round(nash_s.get(g, 0.0), 3), "nash_with_anchors": round(nash_a.get(g, 0.0), 3),
                     "best_counter": best[0], "counter_rate": round(best[1], 3) if best[1] is not None else None})
    ticks = sorted(g["ticks"] for g in games)
    suits = [g["factions"][g["winner"]] == "suits" for g in games
             if g["winner"] in (0, 1) and g["factions"][0] != g["factions"][1]]
    decisive = [r for r in rows if r["group"] in strategies or r["group"] in anchors]
    top = sorted(decisive, key=lambda r: -(r["vs_field"] or 0))
    out = {
        "games": len(games), "min_games": min_games,
        "median_minutes": round(statistics.median(ticks) / TICKS_PER_MIN, 2) if ticks else None,
        "suits_win_share": round(sum(suits) / len(suits), 3) if suits else None,
        "nash_support": sorted([g for g in strategies if nash_s[g] >= support_min], key=lambda g: -nash_s[g]),
        "nash_gap": round(gap_s, 4),
        "anchor_share_with_anchors": round(sum(nash_a.get(a, 0.0) for a in anchors), 3),
        "nash_gap_with_anchors": round(gap_a, 4),
        "best_vs_field": {"group": top[0]["group"], "rate": top[0]["vs_field"]} if top else None,
        "uncountered": [r["group"] for r in top[:10] if (r["counter_rate"] or 0) < counter_min],
        "counter_pick": counter_pick_value(m, strategies, nash_s, min_games),
        "groups": rows,
        "matrix": {f"{a}|{b}": [round(s, 1), int(n)] for (a, b), (s, n) in sorted(m.items())},
    }
    out.update(v2_metrics(all_games, games, m, strategies, min_games, ruleset))
    return out


def print_report(r: dict, matrix: bool, m=None, min_games: int = 20) -> None:
    print(f"games {r['games']}  median {r['median_minutes']} min  suits win {r['suits_win_share']}")
    print(f"equilibrium support (strategies only, weight >= 5%): {', '.join(r['nash_support'])}  (gap {r['nash_gap']})")
    print(f"default scripts' share of the equilibrium when they join: {r['anchor_share_with_anchors']}  "
          f"(gap {r['nash_gap_with_anchors']})")
    print(f"best vs field: {r['best_vs_field']}   no counter >= 60% among the top 10: {r['uncountered']}")
    cp = r.get("counter_pick")
    if cp:
        print(f"counter-pick value (knowing the opponent's equilibrium draw and picking its best counter): "
              f"{100 * cp['value']:+.1f} points over 50% (opponent weight covered {cp['covered_weight']:.0%})")
    print(f"\n{'group':10} {'games':>6} {'vs field':>8} {'nash':>6} {'+anchors':>8}  best counter")
    for g in sorted(r["groups"], key=lambda g: -(g["vs_field"] or 0)):
        c = f"{g['best_counter']} {g['counter_rate']:.0%}" if g["best_counter"] else "-"
        print(f"{g['group']:10} {g['games']:6d} {g['vs_field'] or 0:8.0%} {g['nash']:6.2f} {g['nash_with_anchors']:8.2f}  {c}")
    print_v2(r)
    if matrix and m is not None:
        names = [g["group"] for g in r["groups"]]
        print("\nrow's win rate vs column (blank: fewer than min_games)")
        print(" " * 10 + "".join(f"{n[:7]:>8}" for n in names))
        for a in names:
            cells = "".join(f"{rate(m, a, b, min_games):8.0%}" if a != b and rate(m, a, b, min_games) is not None
                            else f"{'':8}" for b in names)
            print(f"{a[:10]:10}{cells}")


def _pct(x) -> str:
    return "-" if x is None else f"{x:.0%}"


def print_v2(r: dict) -> None:
    if "ruleset" not in r:
        return
    er = r.get("end_reasons")
    ends = ", ".join(f"{k} {v:.0%}" for k, v in er["share"].items()) + f" ({er['games']} games)" if er else "not recorded"
    print(f"\nruleset {r['ruleset']}   end reasons: {ends}")
    if r.get("minutes_by_map"):
        print("median minutes by map: " + ", ".join(f"{k} {d['median_minutes']} ({d['games']})"
                                                    for k, d in r["minutes_by_map"].items()))
    ad = (r.get("voi") or {}).get("adaptive")
    if ad:
        bf = ad["best_fixed"] or {}
        edge = "-" if ad["edge"] is None else f"{100 * ad['edge']:+.1f} points"
        print(f"value of information, adaptive: {_pct(ad['vs_fixed'])} vs the fixed archetypes "
              f"({ad['fixed_covered']}/{ad['fixed_total']} with >= min_games) minus best fixed "
              f"{bf.get('group')} {_pct(bf.get('vs_fixed'))} = {edge}")
    else:
        print("value of information, adaptive: no adaptive group")
    om = (r.get("voi") or {}).get("omniscient")
    if om:
        parts = [f"{k} {100 * om[k]['gap']:+.1f} points ({om[k]['pairs']} pairs)" for k in ("fixed", "adaptive") if om.get(k)]
        print(f"value of information, omniscient - fogged: {100 * om['gap']:+.1f} points over {om['pairs']} pairs "
              f"(fog {_pct(om['fog'])}, omniscient {_pct(om['omni'])}); " + "; ".join(parts))
    else:
        print(f"value of information, omniscient - fogged: no paired games ({r.get('omniscient_games', 0)} omniscient)")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("pairs", nargs="+", help="batch.json trace_dir [batch.json trace_dir ...]")
    ap.add_argument("--min-games", type=int, default=20, help="games a pair needs before its rate counts")
    ap.add_argument("--matrix", action="store_true", help="print the group-vs-group matrix")
    ap.add_argument("--out", default="", help="write the scorecard as JSON")
    a = ap.parse_args(argv)
    games, ruleset = load_games_ex(a.pairs)
    r = report(games, a.min_games, ruleset=ruleset)
    print_report(r, a.matrix, win_matrix([g for g in games if not g.get("omni")]), a.min_games)
    if a.out:
        Path(a.out).write_text(json.dumps(r, indent=1))
        print(f"\nwrote {a.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
