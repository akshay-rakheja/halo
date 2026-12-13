"""Model x opponent x machine table from batch manifests. Args: label=dir ... ; prints one row per (label, opponent).
LLM seat is player 0 in every pairing (checked)."""
import json, sys, statistics as S, collections
out = []
for arg in sys.argv[1:]:
    label, d = arg.split("=", 1)
    m = json.load(open(f"{d}/manifest.json"))
    by = collections.defaultdict(list)
    for x in m["matches"]:
        opp = x["labels"][1].split(":")[-1]
        assert x["labels"][0].startswith("llm"), x["labels"]
        by[opp].append(x)
    for opp, xs in sorted(by.items()):
        ok = [x for x in xs if x.get("status") == "ok"]
        p0 = [x["summary"]["players"][0] for x in ok]
        dec = sum(p["decisions"] for p in p0)
        lat = sum(p["avg_latency_ms"] * p["decisions"] for p in p0) / max(dec, 1)
        cmds = sum(p["commands"] for p in p0); rej = sum(p["rejected"] for p in p0)
        wins = sum(1 for x in ok if x["summary"]["winner"] == 0)
        rets = [x["summary"]["returns"][0] for x in ok]
        seeds = sorted({x["seed"] for x in ok})
        out.append(dict(dir=d, label=label, opp=opp, ok=len(ok), n=len(xs), wins=wins, ret=S.mean(rets) if rets else float('nan'),
                        lat=lat, dec=dec / max(len(ok), 1), rej=rej / max(cmds, 1), seeds=f"{seeds[0]}-{seeds[-1]}" if seeds else "-"))
print(f"{'label':<28} {'opp':<7} {'games':>6} {'wins':>4} {'ret':>7} {'lat_ms':>7} {'dec/g':>6} {'rej%':>5}  seeds")
for r in out:
    print(f"{r['label']:<28} {r['opp']:<7} {str(r['ok'])+'/'+str(r['n']):>6} {r['wins']:>4} {r['ret']:>7.3f} {r['lat']:>7.0f} {r['dec']:>6.0f} {100*r['rej']:>5.1f}  {r['seeds']}")
import os
if os.environ.get("OUT"): json.dump(out, open(os.environ["OUT"], "w"), indent=1)
