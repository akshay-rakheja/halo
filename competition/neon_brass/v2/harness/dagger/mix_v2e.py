#!/usr/bin/env python3
"""Training set for the DAgger retrain (split v2e): takeover rows plus a replay sample of the league rows SFT v2d
learned, so the continued SFT keeps what v2d knows while it learns the student's states.

    python3 harness/dagger/mix_v2e.py --dagger exports/dagger_v2e_rows.jsonl \
        --league traces/league_v2d_run/sft_v2d_cmed --out-dir exports/sft_v2e \
        [--league-ratio 0.5] [--max-train 0] [--val-seeds 2] [--max-dagger-val 0] [--league-val 300] [--seed 0] \
        [--phase-weights 3000:3,9000:2] [--build-weight 2] [--keep-replay-waits]

- Validation is held out by seed: every takeover row of --val-seeds student seeds (all games on those seeds, all
  teachers) goes to val, never to train. Games on one seed share the map and opening, and branches of one game share
  states, so a hold-out by game or row would leak. --max-dagger-val keeps a random subset of those val rows (eval
  passes cost GPU time); the rest are simply unused, never moved to train.
- League replay: --league-ratio x the DAgger train rows from the league train split (sft_v2d_cmed train.jsonl, already
  split by game), drawn by weighted reservoir sampling. A row's weight is its phase weight (--phase-weights: tick
  bounds and weights, default x3 before tick 3,000 and x2 before 9,000; the student spends 38% of its turns before
  3,000 against 16.5% of league rows, and its games end around 8,000-9,000) times --build-weight for turns that build.
  Wait-only rows the prompt does not justify are never drawn (takeover_rows.wait_justified: brass under 100,
  population at max, or all production training with brass under 300; Fable's data review found 31% of league waits had brass and room,
  e.g. "Gather the army at the staging point" + wait); --keep-replay-waits turns that off. --league-val rows come from
  the league val split, drawn the same way. Rows are copied unchanged but for the metadata.
- --max-train caps the train rows (DAgger and league cut in the same proportion). The DAgger rows cut are the ones
  furthest from their takeover tick (largest dt): the rows at the takeover are the student's own states, later ones
  drift toward the teacher's.
- One metadata schema: the union of every row's metadata keys, each with one type, missing keys filled with a typed
  default ("" / -1 / -1.0 / false), so datasets/pyarrow read a single struct type for the column. metadata.mix is
  "dagger" or "league_replay".
- Checks (any failure exits non-zero, nothing written): no eval seed (harness/eval_split.json) and no dev seed
  (950000-959999, kept for checkpoint picks) in any row; DAgger and league seeds disjoint; train and val seeds
  disjoint; one system prompt and one tool list across every row; every row ends with an assistant turn that calls a
  tool.
Writes train.jsonl, val.jsonl (both shuffled), stats.json and SHA256SUMS. Stdlib only (plus harness/common.py).
"""
from __future__ import annotations

import argparse
import hashlib
import heapq
import json
import random
import sys
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE))
from common import is_eval_seed  # noqa: E402
sys.path.insert(0, str(HERE / "dagger"))
from takeover_rows import only_waits, wait_justified  # noqa: E402

DEV_SEEDS = (950000, 959999)   # dev games (checkpoint picks, temperature checks): never trained on


def is_dev_seed(s: int) -> bool:
    return DEV_SEEDS[0] <= int(s) <= DEV_SEEDS[1]


def calls(row: dict) -> list[str]:
    return [c.get("function", {}).get("name", "") for m in row["prompt"] if m.get("role") == "assistant"
            for c in m.get("tool_calls") or []]


def phase_weights(spec: str) -> list[tuple[int, float]]:
    out = sorted((int(b), float(w)) for b, w in (x.split(":") for x in spec.split(",") if x.strip()))
    return out


def weight(row: dict, a) -> float:
    t = int(row["metadata"].get("tick", 0))
    w = next((pw for bound, pw in a.phases if t < bound), 1.0)
    return w * (a.build_weight if "build" in calls(row) else 1.0)


def weighted_sample(path: Path, k: int, rng: random.Random, a, st: Counter) -> list[dict]:
    """k rows of a big JSONL file without replacement, P ~ weight (Efraimidis-Spirakis A-Res), one pass."""
    heap: list[tuple[float, int, dict]] = []
    if k <= 0:
        return []
    for i, line in enumerate(open(path)):
        if not line.strip():
            continue
        r = json.loads(line)
        st[f"{path.name}_rows"] += 1
        if only_waits(r) and not a.keep_replay_waits:
            why = wait_justified(r)
            if not why:
                st[f"{path.name}_wait_unjustified_skipped" if why == "" else f"{path.name}_wait_unparsed_skipped"] += 1
                continue
        key = rng.random() ** (1.0 / weight(r, a))
        if len(heap) < k:
            heapq.heappush(heap, (key, i, r))
        elif key > heap[0][0]:
            heapq.heapreplace(heap, (key, i, r))
    if len(heap) < k:
        raise SystemExit(f"{path}: asked for {k} rows, the file has {len(heap)}")
    return [r for _, _, r in sorted(heap, key=lambda x: x[1])]


def default_of(v):
    if isinstance(v, bool):
        return False
    if isinstance(v, int):
        return -1
    if isinstance(v, float):
        return -1.0
    if isinstance(v, str):
        return ""
    raise SystemExit(f"metadata value of unsupported type {type(v).__name__}: {v!r}")


def schema(rows: list[dict]) -> dict:
    """metadata key -> typed default. One type per key (int and float together read as float); a key that is null
    in every row is an error, so no column comes out with the null type."""
    seen: dict[str, set] = defaultdict(set)
    for r in rows:
        for k, v in r["metadata"].items():
            seen[k].add(type(v))
    out = {}
    for k, ts in sorted(seen.items()):
        ts = ts - {type(None)}
        if ts == {int, float}:
            ts = {float}
        if len(ts) != 1:
            raise SystemExit(f"metadata.{k}: types {sorted(t.__name__ for t in ts) or ['null only']}")
        out[k] = default_of(next(iter(ts))())
    return out


def normalise(row: dict, sch: dict) -> dict:
    md = row["metadata"]
    out = {}
    for k, d in sch.items():
        v = md.get(k)
        if v is None:
            v = d
        elif isinstance(d, float) and not isinstance(v, bool):
            v = float(v)
        out[k] = v
    row["metadata"] = out
    return row


def h(x) -> str:
    return hashlib.sha256(json.dumps(x, sort_keys=True, ensure_ascii=False).encode()).hexdigest()[:16]


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dagger", required=True, help="takeover_rows.py output")
    ap.add_argument("--league", required=True, help="dir with the league split's train.jsonl and val.jsonl")
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--league-ratio", type=float, default=0.5)
    ap.add_argument("--max-train", type=int, default=0)
    ap.add_argument("--val-seeds", type=int, default=2)
    ap.add_argument("--max-dagger-val", type=int, default=0, help="random subset of the held-out DAgger rows (0: all)")
    ap.add_argument("--league-val", type=int, default=300)
    ap.add_argument("--phase-weights", default="3000:3,9000:2", help="tick bound:weight pairs for the league replay")
    ap.add_argument("--build-weight", type=float, default=2.0)
    ap.add_argument("--keep-replay-waits", action="store_true", help="draw replay wait-only rows the prompt does not justify")
    ap.add_argument("--seed", type=int, default=0)
    a = ap.parse_args(argv)
    a.phases = phase_weights(a.phase_weights)
    rng = random.Random(a.seed)
    replay_st: Counter = Counter()

    by_seed: dict[int, list[dict]] = defaultdict(list)
    for line in open(a.dagger):
        if line.strip():
            r = json.loads(line)
            if r["metadata"].get("source") != "dagger_takeover":
                raise SystemExit(f"{a.dagger}: a row with metadata.source {r['metadata'].get('source')!r}")
            by_seed[int(r["metadata"]["seed"])].append(r)
    seeds = sorted(by_seed)
    if len(seeds) <= a.val_seeds:
        raise SystemExit(f"{len(seeds)} student seeds, cannot hold out {a.val_seeds}")
    rng.shuffle(seeds)
    val_seeds = sorted(seeds[: a.val_seeds])
    d_train = [r for s in sorted(seeds[a.val_seeds:]) for r in by_seed[s]]
    d_val = [r for s in val_seeds for r in by_seed[s]]
    d_val_held = len(d_val)
    if a.max_dagger_val and len(d_val) > a.max_dagger_val:
        d_val = rng.sample(d_val, a.max_dagger_val)

    n_league = int(round(len(d_train) * a.league_ratio))
    cut_dt = None
    if a.max_train and len(d_train) + n_league > a.max_train:
        f = a.max_train / (len(d_train) + n_league)
        keep = int(len(d_train) * f)
        rng.shuffle(d_train)                                        # random among equal dt
        d_train.sort(key=lambda r: int(r["metadata"].get("dt", 0)))
        cut_dt = int(d_train[keep]["metadata"].get("dt", 0)) if keep < len(d_train) else None
        d_train = d_train[:keep]
        n_league = a.max_train - len(d_train)
    lg = Path(a.league)
    l_train = weighted_sample(lg / "train.jsonl", n_league, rng, a, replay_st)
    l_val = weighted_sample(lg / "val.jsonl", a.league_val, rng, a, replay_st)

    for r in d_train + d_val:
        r["metadata"]["mix"] = "dagger"
    for r in l_train + l_val:
        r["metadata"]["mix"] = "league_replay"
    every = d_train + d_val + l_train + l_val

    # --- integrity ---
    errs: list[str] = []
    sys_h, tools_h = Counter(), Counter()
    for r in every:
        md = r["metadata"]
        s = int(md.get("seed", -1))
        if is_eval_seed(s):
            errs.append(f"eval seed {s} in {md.get('match_id')}")
        if is_dev_seed(s):
            errs.append(f"dev seed {s} in {md.get('match_id')}")
        if r["prompt"][0].get("role") != "system":
            errs.append(f"no system message first in {md.get('match_id')} t{md.get('tick')}")
        sys_h[h(r["prompt"][0].get("content", ""))] += 1
        tools_h[h(r["tools"])] += 1
        last = r["prompt"][-1]
        if last.get("role") != "assistant" or not last.get("tool_calls"):
            errs.append(f"last message is not an assistant tool call in {md.get('match_id')} t{md.get('tick')}")
    seeds_of = lambda rows: {int(r["metadata"]["seed"]) for r in rows}  # noqa: E731
    if seeds_of(d_train + d_val) & seeds_of(l_train + l_val):
        errs.append(f"DAgger and league share seeds {sorted(seeds_of(d_train + d_val) & seeds_of(l_train + l_val))[:5]}")
    if seeds_of(d_train + l_train) & seeds_of(d_val + l_val):
        errs.append(f"train and val share seeds {sorted(seeds_of(d_train + l_train) & seeds_of(d_val + l_val))[:5]}")
    if len(sys_h) != 1:
        errs.append(f"{len(sys_h)} different system prompts: {dict(sys_h)}")
    if len(tools_h) != 1:
        errs.append(f"{len(tools_h)} different tool lists: {dict(tools_h)}")
    if errs:
        for e in errs[:20]:
            print("ERROR", e, file=sys.stderr)
        print(f"{len(errs)} errors, nothing written", file=sys.stderr)
        return 1

    sch = schema(every)
    train = [normalise(r, sch) for r in d_train + l_train]
    val = [normalise(r, sch) for r in d_val + l_val]
    rng.shuffle(train)
    rng.shuffle(val)
    out = Path(a.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    sums = []
    for name, rows in (("train.jsonl", train), ("val.jsonl", val)):
        with open(out / name, "w") as f:
            for r in rows:
                f.write(json.dumps(r, ensure_ascii=False, separators=(",", ":")) + "\n")
        sums.append(f"{hashlib.sha256((out / name).read_bytes()).hexdigest()}  {name}")
    (out / "SHA256SUMS").write_text("\n".join(sums) + "\n")

    def facts(rows):
        c = Counter()
        for r in rows:
            md = r["metadata"]
            c[f"{md['mix']}/{md.get('faction')}"] += 1
        return dict(sorted(c.items()))

    def mix_facts(rows):
        c = Counter()
        for r in rows:
            md = r["metadata"]
            t = int(md.get("tick", 0))
            ph = "t<3000" if t < 3000 else ("t<9000" if t < 9000 else "late")
            c[f"{md['mix']}/{ph}/{'build' if 'build' in calls(r) else 'no_build'}"] += 1
            c[f"{md['mix']}/wait_only"] += all(n == "wait" for n in calls(r))
        return dict(sorted(c.items()))

    teachers = Counter(r["metadata"].get("teacher_name") for r in train + val if r["metadata"]["mix"] == "dagger")
    stats = {"student_seeds": sorted(by_seed), "val_seeds": val_seeds, "train": len(train), "val": len(val),
             "dagger_train": len(d_train), "league_train": len(l_train), "dagger_val": len(d_val),
             "league_val": len(l_val), "dagger_val_held_out": d_val_held, "dagger_cut_from_dt": cut_dt, "dagger_rows_by_teacher": dict(teachers),
             "train_by_mix_faction": facts(train), "val_by_mix_faction": facts(val),
             "train_phase_build": mix_facts(train), "metadata_keys": list(sch), "system_prompt": next(iter(sys_h)),
             "tools": next(iter(tools_h)), "replay_source": dict(replay_st),
             "args": {k: v for k, v in vars(a).items() if k != "phases"}}
    (out / "stats.json").write_text(json.dumps(stats, indent=1) + "\n")
    print(json.dumps({k: stats[k] for k in ("train", "val", "dagger_train", "league_train", "dagger_val", "league_val",
                                            "val_seeds", "dagger_cut_from_dt")}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
