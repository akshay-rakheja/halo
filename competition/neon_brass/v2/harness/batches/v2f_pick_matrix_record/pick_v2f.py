"""SFT v2f checkpoint pick, the rule fixed in harness/batches/dev_v2f_ckpt.json before any v2f result:
(1) dev items: parse_rate and valid_call_rate each at most 0.01 below c540's;
(2) dev games (seeds 950010-950014, 20 games, --latency mac): wins >= c540's, LLM-seat mean return >= c540's - 0.25;
(3) among candidates passing both (c540 included), the highest dev-items agreement; ties: higher mean return.
    python3 pick_v2f.py c540=ITEMS_JSON:GAMES_DIR c180=ITEMS_JSON:GAMES_DIR ...   (GAMES_DIR may be '-' = not run yet)
The first candidate is the incumbent (c540)."""
import json
import statistics as S
import sys


def games(d):
    m = json.load(open(f"{d}/manifest.json"))
    ms = [x for x in m["matches"] if x.get("status") == "ok"]
    return (len(ms), len(m["matches"]), sum(1 for x in ms if x["summary"].get("winner") == 0),
            S.mean(x["summary"]["returns"][0] for x in ms))


rows = []
for arg in sys.argv[1:]:
    name, rest = arg.split("=", 1)
    items, gdir = rest.split(":", 1)
    it = json.load(open(items))["mean"]
    g = games(gdir) if gdir != "-" else None
    rows.append(dict(name=name, agr=it["agreement"], valid=it["valid_call_rate"], parse=it["parse_rate"], g=g))
inc = rows[0]
print(f"{'cand':<6} {'agree':>7} {'valid':>6} {'parse':>6} {'games ok':>9} {'wins':>4} {'ret':>7}  gate1 gate2")
for r in rows:
    r["g1"] = r["parse"] >= inc["parse"] - 0.01 and r["valid"] >= inc["valid"] - 0.01
    if r["g"] and inc["g"]:
        r["g2"] = r["g"][2] >= inc["g"][2] and r["g"][3] >= inc["g"][3] - 0.25 and r["g"][0] == r["g"][1]
    else:
        r["g2"] = None
    g = r["g"] or ("-", "-", "-", float("nan"))
    print(f"{r['name']:<6} {r['agr']:>7.4f} {r['valid']:>6.3f} {r['parse']:>6.3f} {str(g[0])+'/'+str(g[1]):>9} {g[2]:>4} "
          f"{g[3]:>7.3f}  {r['g1']!s:>5} {r['g2']!s:>5}")
ok = [r for r in rows if r["g1"] and r["g2"]]
if any(r["g2"] is None and r["g1"] for r in rows):
    print("games missing for some gate-1 candidates; pick not final")
if ok:
    best = max(ok, key=lambda r: (r["agr"], r["g"][3]))
    print("pick:", best["name"])
