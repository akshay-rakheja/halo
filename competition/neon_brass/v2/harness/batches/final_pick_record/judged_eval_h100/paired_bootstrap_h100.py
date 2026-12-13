"""Paired bootstrap over items for the H100 judged eval (same method as v2f_pick_matrix_record/judged_eval_v2):
per-item agreement averaged over seeds 0,1,2, then 10,000 item resamples, rng seed 0, 95% percentile CI."""
import hashlib, json, random, statistics, sys, collections, pathlib
d = pathlib.Path(sys.argv[1])
files = {"base": "gemma-4-E2B-it.replies.jsonl", "v2g_c610": "neon-brass-e2b-sft-v2g-c610.replies.jsonl"}
per = {}
for k, f in files.items():
    acc = collections.defaultdict(list)
    for ln in open(d / f):
        r = json.loads(ln); acc[r["id"]].append(r["agreement"])
    assert all(len(v) == 3 for v in acc.values()), k
    per[k] = {i: statistics.mean(v) for i, v in acc.items()}
ids = sorted(per["base"]); assert ids == sorted(per["v2g_c610"]) and len(ids) == 300
mean = {k: round(statistics.mean(per[k][i] for i in ids), 4) for k in per}
rng = random.Random(0); diffs = []
dlt = [per["v2g_c610"][i] - per["base"][i] for i in ids]
for _ in range(10000):
    s = [dlt[rng.randrange(300)] for _ in range(300)]; diffs.append(statistics.mean(s))
diffs.sort()
out = {"items": 300, "seeds": [0, 1, 2], "hardware": "H100 (Modal), halo:hopper-1.3.0 image",
       "bootstrap": "paired over items, 10000 resamples, rng seed 0, 95% percentile CI",
       "replies_sha256": {f: hashlib.sha256(open(d / f, "rb").read()).hexdigest() for f in files.values()},
       "mean": mean,
       "paired": {"v2g_c610-base": {"diff": round(statistics.mean(dlt), 4), "ci95": [round(diffs[249], 4), round(diffs[9749], 4)]}},
       "items_better_worse_equal": [sum(x > 0 for x in dlt), sum(x < 0 for x in dlt), sum(x == 0 for x in dlt)]}
print(json.dumps(out, indent=1))
