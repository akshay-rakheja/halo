#!/usr/bin/env python3
"""Checks and distribution report for the league_v2d SFT split (docs/data-v2.md §4-5), on top of validate_sft.

usage: check_rows.py SHA TRAIN.jsonl VAL.jsonl BATCH_H1.json BATCH_H2.json [--min-opp-elo 1000] [--cap 150] [--json OUT]

Checks (exit 1 on any failure):
  every row: metadata git_sha == SHA, ruleset v2, won, opponent_elo >= --min-opp-elo, seed not in 900000-909999;
  the row's match is a pairing of one of the batches, its seed is that pairing's seed and its variant/opponent are
  that pairing's seats (variant on the row's player index); no match in both train and val; at most --cap rows per
  variant over train+val; as many Hackers rows as Suits rows over train+val; no duplicate (state + answer) over
  train+val; one system prompt; PLAN message then 1-12 calls.
Report: rows by archetype, faction, map, phase, decision interval, opponent archetype; calls per row; tools; wait-only
share; rows per variant; opponent rating quantiles; longest row.
"""
import argparse, collections, hashlib, json, statistics, sys


def phase(t: int) -> str:
    return "early (<2.5 min)" if t < 3000 else ("mid (2.5-7.5 min)" if t < 9000 else "late (>=7.5 min)")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("sha"); ap.add_argument("train"); ap.add_argument("val"); ap.add_argument("b1"); ap.add_argument("b2")
    ap.add_argument("--min-opp-elo", type=float, default=1000.0); ap.add_argument("--cap", type=int, default=150)
    ap.add_argument("--json", default=None)
    a = ap.parse_args()
    pair = {}
    for b in (a.b1, a.b2):
        for p in json.loads(open(b).read())["pairings"]:
            assert p["name"] not in pair, f"pairing {p['name']} in both batches"
            pair[p["name"]] = p
    bad = collections.Counter()
    eg = collections.defaultdict(list)
    def fail(k, msg):
        bad[k] += 1
        if len(eg[k]) < 3:
            eg[k].append(msg)

    split_matches = {"train": set(), "val": set()}
    per_var = collections.Counter(); fac = collections.Counter(); seen = set(); systems = set()
    rep = {s: collections.defaultdict(collections.Counter) for s in ("train", "val")}
    n = {"train": 0, "val": 0}; longest = (0, ""); opp_elo = []; games = {"train": set(), "val": set()}
    for split, path in (("train", a.train), ("val", a.val)):
        for line in open(path):
            if not line.strip():
                continue
            r = json.loads(line); m = r["metadata"]; p = r["prompt"]; n[split] += 1
            mid = m["match_id"]; pn = mid.split("__")[0]
            split_matches[split].add(mid); games[split].add(mid)
            if m.get("git_sha") != a.sha: fail("git_sha", f"{mid}: {m.get('git_sha')}")
            if m.get("ruleset") != "v2": fail("ruleset", f"{mid}: {m.get('ruleset')}")
            if m.get("won") is not True: fail("not_won", mid)
            if float(m.get("opponent_elo", -1)) < a.min_opp_elo: fail("weak_opponent", f"{mid}: {m.get('opponent_elo')}")
            if 900000 <= int(m["seed"]) <= 909999: fail("eval_seed", f"{mid}: {m['seed']}")
            pp = pair.get(pn)
            if pp is None:
                fail("unknown_pairing", mid)
            else:
                if int(m["seed"]) != int(pp["seeds"][0]): fail("seed_mismatch", f"{mid}: {m['seed']} vs {pp['seeds'][0]}")
                pl = int(m["player"])
                if pp["v"][pl] != m.get("variant") or pp["v"][1 - pl] != m.get("opponent"):
                    fail("seat_mismatch", f"{mid} p{pl}: {m.get('variant')} vs {pp['v']}")
            roles = [x["role"] for x in p]
            calls = p[-1].get("tool_calls") or []
            if roles != ["system", "user", "assistant", "assistant"] or not str(p[2].get("content", "")).startswith("PLAN:") \
                    or not 1 <= len(calls) <= 12:
                fail("shape", f"{mid} t{m.get('tick')}: roles {roles}, calls {len(calls)}")
            systems.add(hashlib.sha1(p[0]["content"].encode()).hexdigest())
            key = hashlib.sha1(json.dumps(p[1:], sort_keys=True).encode()).hexdigest()
            if key in seen: fail("duplicate", f"{mid} t{m.get('tick')}")
            seen.add(key)
            per_var[m.get("variant")] += 1; fac[m.get("faction")] += 1; opp_elo.append(float(m.get("opponent_elo", 0)))
            names = [c["function"]["name"] for c in calls]
            R = rep[split]
            R["archetype"][m.get("archetype")] += 1; R["faction"][m.get("faction")] += 1; R["map"][m.get("map")] += 1
            R["phase"][phase(int(m.get("tick", 0)))] += 1; R["every"][m.get("every")] += 1
            R["opponent_archetype"][m.get("opponent_archetype")] += 1; R["calls_per_row"][len(calls)] += 1
            R["wait_only"][set(names) == {"wait"}] += 1
            for x in names:
                R["tool"][x] += 1
            ln = sum(len(str(x.get("content") or "")) + len(json.dumps(x.get("tool_calls") or [])) for x in p)
            if ln > longest[0]: longest = (ln, f"{mid} t{m.get('tick')}")
    both = split_matches["train"] & split_matches["val"]
    if both: bad["match_in_both_splits"] += len(both); eg["match_in_both_splits"] = sorted(both)[:3]
    over = {v: c for v, c in per_var.items() if c > a.cap}
    if over: bad["over_cap"] += len(over); eg["over_cap"] = list(over.items())[:3]
    if fac.get("hackers", 0) != fac.get("suits", 0): bad["faction_imbalance"] += 1; eg["faction_imbalance"] = [dict(fac)]
    if len(systems) != 1: bad["system_prompts"] += 1; eg["system_prompts"] = [f"{len(systems)} distinct"]
    pv = sorted(per_var.values())
    q = statistics.quantiles(opp_elo, n=4) if len(opp_elo) > 1 else [0, 0, 0]
    out = {"rows": n, "games": {k: len(v) for k, v in games.items()}, "variants": len(per_var),
           "rows_per_variant": {"min": pv[0], "median": statistics.median(pv), "max": pv[-1],
                                "at_cap": sum(1 for x in pv if x == a.cap), "under_50": sum(1 for x in pv if x < 50)},
           "factions_all": dict(fac), "opponent_elo_quartiles": [round(x, 1) for x in q],
           "longest_row_chars": longest, "checks_failed": dict(bad), "examples": dict(eg),
           "train": {k: dict(sorted(v.items(), key=lambda kv: -kv[1])) for k, v in rep["train"].items()},
           "val": {k: dict(sorted(v.items(), key=lambda kv: -kv[1])) for k, v in rep["val"].items()}}
    for k in ("train", "val"):
        w = out[k].get("wait_only", {})
        out[k]["wait_only_share"] = round(w.get(True, 0) / max(1, n[k]), 4)
    s = json.dumps(out, indent=1, default=str)
    print(s)
    if a.json:
        open(a.json, "w").write(s + "\n")
    print("\nROWS CHECK " + ("PASS" if not bad else "FAIL: " + ", ".join(f"{k} {v}" for k, v in bad.items())), file=sys.stderr)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
