"""Final-day pick, the rule fixed in harness/batches/dev_grpo_v2_ckpt.json `_doc` (FINAL-DAY PICK RULE + COST RULES)
before any GRPO v2 / SFT v2g result:
(1) dev items (dev_v2.jsonl, 3 seeds): parse_rate and valid_call_rate each at most 0.01 below the incumbent's,
    agreement at most 0.02 below;
(2) 30 dev games (seeds 950010-950014, --latency mac: normal+hard 20, easy 10): wins >= incumbent's and LLM-seat mean
    return >= incumbent's;
(3) among candidates passing both: most wins, then highest mean return; it replaces the incumbent only with more wins,
    or equal wins and mean return >= incumbent's + 0.25. Otherwise the incumbent (SFT v2f c360) stays.
    python3 pick_final.py inc=ITEMS_JSON:GAMES_DIR[,GAMES_DIR...] cand=ITEMS_JSON:GAMES_DIR,... (first = incumbent;
    GAMES_DIR '-' = no games: failed gate 1)."""
import json
import statistics as S
import sys


def games(dirs):
    ms, n = [], 0
    for d in dirs:
        m = json.load(open(f"{d}/manifest.json"))
        n += len(m["matches"])
        ms += [x for x in m["matches"] if x.get("status") == "ok"]
    wins = sum(1 for x in ms if x["summary"].get("winner") == 0)
    return len(ms), n, wins, S.mean(x["summary"]["returns"][0] for x in ms)


rows = []
for arg in sys.argv[1:]:
    name, rest = arg.split("=", 1)
    items, gd = rest.split(":", 1)
    it = json.load(open(items))["mean"]
    g = games(gd.split(",")) if gd != "-" else None
    rows.append(dict(name=name, agr=it["agreement"], valid=it["valid_call_rate"], parse=it["parse_rate"], g=g))
inc = rows[0]
print(f"{'cand':<10} {'agree':>7} {'valid':>6} {'parse':>6} {'games':>7} {'wins':>4} {'ret':>7}  gate1 gate2")
for r in rows:
    r["g1"] = (r["parse"] >= inc["parse"] - 0.01 and r["valid"] >= inc["valid"] - 0.01
               and r["agr"] >= inc["agr"] - 0.02)
    r["g2"] = (bool(r["g"]) and r["g"][0] == r["g"][1] == 30 and r["g"][2] >= inc["g"][2] and r["g"][3] >= inc["g"][3])
    g = r["g"] or ("-", "-", "-", float("nan"))
    print(f"{r['name']:<10} {r['agr']:>7.4f} {r['valid']:>6.4f} {r['parse']:>6.4f} {str(g[0])+'/'+str(g[1]):>7} "
          f"{g[2]:>4} {g[3]:>7.3f}  {r['g1']!s:>5} {r['g2']!s:>5}")
ok = [r for r in rows[1:] if r["g1"] and r["g2"]]
pick = inc
if ok:
    best = max(ok, key=lambda r: (r["g"][2], r["g"][3]))
    if best["g"][2] > inc["g"][2] or best["g"][3] >= inc["g"][3] + 0.25:
        pick = best
print("pick:", pick["name"])
