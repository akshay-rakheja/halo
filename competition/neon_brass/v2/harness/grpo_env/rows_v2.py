"""GRPO v2 rows (#50): pools -> env-GRPO rows, merged, deduped against the eval and dev items, with a manifest.

    python3 harness/grpo_env/rows_v2.py --pool NAME=POOL_DIR [--pool NAME=POOL_DIR ...] --out-dir DIR \
        --against FILE [FILE ...] [--seed 0]

1. harness/grpo_halo/make_grpo_rows.py --ruleset v2 on each pool (rows_<NAME>.jsonl + its manifest: one rules-only
   system prompt, one game commit, every v2 row with its placement set, no eval seed).
2. Merge: one system prompt across pools; rows whose user prompt repeats an earlier row's (exact) are dropped (scripted
   games on seeds that share a map replay the same states); then shuffled with --seed.
3. halo_task/dedupe.py train --near against --against (the eval and dev item pools and item files): rows whose user
   prompt equals an item's, exactly or with every digit run as '#', are dropped (dedupe_report.json).
4. Checks: no eval seed (900000-909999) and no dev seed (950000-959999) in any row or its inline source.
Writes DIR/train.jsonl, DIR/manifest.json (counts after each step, per pool; sha256 of every input and output).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import random
import subprocess
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "halo_task"))
import dedupe  # noqa: E402

DEV = (950000, 959999)
EVAL = (900000, 909999)


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pool", action="append", required=True, help="NAME=POOL_DIR (build_pool.py / build_pool_pb.py)")
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--against", nargs="+", required=True, help="eval / dev item pools and item files")
    ap.add_argument("--seed", type=int, default=0)
    a = ap.parse_args(argv)
    out = Path(a.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    man: dict = {"pools": {}, "steps": {}}
    merged, systems = [], Counter()
    for spec in a.pool:
        name, pdir = spec.split("=", 1)
        rows_path = out / f"rows_{name}.jsonl"
        subprocess.run([sys.executable, str(HERE.parent / "grpo_halo" / "make_grpo_rows.py"), pdir, "--out",
                        str(rows_path), "--ruleset", "v2"], check=True)
        summ = json.loads((Path(pdir) / "pool_summary.json").read_text())
        rows = [json.loads(x) for x in rows_path.read_text().splitlines() if x.strip()]
        for r in rows:
            systems[hashlib.sha256(r["nb_system"].encode()).hexdigest()] += 1
            r["_pool"] = name
        man["pools"][name] = {"dir": pdir, "pool_rows": summ.get("rows"), "games": summ.get("games"),
                              "skipped": summ.get("skipped"), "rows": len(rows), "rows_sha256": sha256(rows_path),
                              "manifest": json.loads(Path(str(rows_path) + ".manifest.json").read_text())}
        merged += rows
    if len(systems) != 1:
        raise SystemExit(f"the pools carry {len(systems)} system prompts {dict(systems)}; one per run")
    man["system_sha256"] = next(iter(systems))
    man["steps"]["1_rows"] = dict(Counter(r["_pool"] for r in merged), total=len(merged))
    seen, kept, rep = set(), [], Counter()
    for r in merged:
        h = dedupe.prompt_hash(dedupe.user_text(r))
        if h in seen:
            rep[r["_pool"]] += 1
            continue
        seen.add(h)
        kept.append(r)
    random.Random(a.seed).shuffle(kept)
    man["steps"]["2_self_dedupe_exact"] = {"dropped": dict(rep), "kept": dict(Counter(r["_pool"] for r in kept)),
                                           "total": len(kept)}
    pools = {}
    merged_path = out / "merged.jsonl"
    with open(merged_path, "w") as f:
        for r in kept:
            pools[json.loads(r["nb_item"])["id"]] = r.pop("_pool")
            f.write(json.dumps(r, separators=(",", ":")) + "\n")
    rep_path = out / "dedupe_report.json"
    clean_dir = out / "clean"
    res = dedupe.train_hits([Path(p) for p in a.against], [merged_path], clean_dir, near=True)
    rep_path.write_text(json.dumps(res, indent=1) + "\n")
    final = clean_dir / "merged.jsonl"
    rows = [json.loads(x) for x in final.read_text().splitlines() if x.strip()]
    bad = []
    for r in rows:
        it = json.loads(r["nb_item"])
        for s in (int(it["seed"]), int(it["source"]["seed"]), int(it["source"]["config"].get("seed", it["seed"]))):
            if EVAL[0] <= s <= EVAL[1] or DEV[0] <= s <= DEV[1]:
                bad.append((it["id"], s))
    if bad:
        raise SystemExit(f"eval or dev seeds in the rows: {bad[:10]}")
    train = out / "train.jsonl"
    final.replace(train)
    by_pool = Counter(pools[json.loads(r["nb_item"])["id"]] for r in rows)
    items = [json.loads(r["nb_item"]) for r in rows]
    man["steps"]["3_dedupe_eval_dev_near"] = {"dropped": len(kept) - len(rows), "kept": dict(by_pool), "total": len(rows),
                                              "report": rep_path.name}
    man["against"] = [{"file": p, "sha256": sha256(Path(p))} for p in a.against]
    man["train"] = {"file": str(train), "rows": len(rows), "sha256": sha256(train), "bytes": train.stat().st_size,
                    "phases": dict(Counter(i.get("phase") for i in items)),
                    "factions": dict(Counter(i.get("faction") for i in items)),
                    "kinds": dict(Counter(i.get("source_kind", "scripted") for i in items)),
                    "wait_only": sum(1 for i in items if i.get("reference_intent") == ["wait"]),
                    "seeds": sorted({int(i["seed"]) for i in items})[:1] + sorted({int(i["seed"]) for i in items})[-1:],
                    "seed_ranges": sorted({f"{int(i['seed']) // 10000 * 10000}" for i in items}),
                    "min_tick": min(int(i["tick"]) for i in items)}
    (out / "manifest.json").write_text(json.dumps(man, indent=1) + "\n")
    merged_path.unlink()
    print(json.dumps({k: man["steps"][k] for k in man["steps"]} | {"train": man["train"]}, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
