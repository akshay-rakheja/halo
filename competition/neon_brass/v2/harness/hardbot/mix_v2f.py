#!/usr/bin/env python3
"""Training set for SFT v2f (#50): the scripted hard player's rows (rows_v2f.py, deduped against the eval and dev
item pools) plus a replay sample of split v2e, so the continued SFT from v2e c540 keeps what it knows.

    python3 harness/hardbot/mix_v2f.py --hard exports/hardbot_v2f_rows.clean.jsonl \
        --replay traces/dagger_v2e_rows/sft_v2e --out-dir traces/hardbot_v2f/sft_v2f \
        [--replay-ratio 0.35] [--val-seeds 2] [--max-hard-val 400] [--replay-val 200] [--wait-share 0.15] [--seed 0]

- Validation is held out by seed: every hard row of --val-seeds seeds (all games on those seeds) goes to val, never
  to train (games on one seed share the map and opening). --max-hard-val keeps a random subset of them.
- Wait-only rows (one wait() call) are capped at --wait-share of the hard rows of each split; the excess is dropped
  at random. The judged eval caps wait-only references at 15% too (items.py WAIT_SHARE).
- Replay: --replay-ratio x the hard train rows, a uniform random sample of the replay dir's train.jsonl;
  --replay-val rows from its val.jsonl. Replay rows are copied unchanged but for the metadata.
- One metadata schema (mix_v2e.schema/normalise): the union of the keys, each with one type, typed defaults for
  missing keys. metadata.mix is --primary-tag ("hardbot") or --replay-tag/<the replay row's mix> ("v2e_replay/...").
- SFT v2g reuses this mixer: --hard is the DAgger takeover rows of the v2f c360 student (takeover_rows.py, deduped),
  --replay split v2f, --primary-tag dagger_v2g --replay-tag v2f_replay. --max-hard-train caps the primary train rows
  after the wait cap; the rows cut are the ones furthest from their takeover tick (largest metadata.dt, as mix_v2e),
  random among equal dt; rows without dt (the hard player's own games) are cut at random.
- Checks (any failure exits non-zero, nothing written): no eval seed (harness/eval_split.json) and no dev seed
  (950000-959999) in any row; hard train and val seeds disjoint; one system prompt and one tool list (canonical JSON)
  across every row; every row ends with an assistant turn that calls a tool. Val rows whose user prompt equals a train
  row's (exact or digit runs -> '#') are dropped: different seeds can reach the same state.
Writes train.jsonl, val.jsonl (both shuffled), stats.json and SHA256SUMS. Stdlib only (plus harness/).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import random
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE / "dagger"))
from common import is_eval_seed  # noqa: E402
from mix_v2e import normalise, schema  # noqa: E402
from takeover_rows import only_waits  # noqa: E402

DEV_SEEDS = (950000, 959999)


def read(path: Path):
    with open(path) as f:
        for line in f:
            if line.strip():
                yield json.loads(line)


def canon(x) -> str:
    return hashlib.sha256(json.dumps(x, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def pkeys(row: dict) -> tuple[str, str]:
    u = row["prompt"][1]["content"]
    return (hashlib.sha256(u.encode()).hexdigest(), "near:" + hashlib.sha256(re.sub(r"\d+", "#", u).encode()).hexdigest())


def cap_waits(rows: list[dict], share: float, rng: random.Random, st: Counter, tag: str) -> list[dict]:
    waits = [r for r in rows if only_waits(r)]
    other = [r for r in rows if not only_waits(r)]
    keep = int(share * len(other) / (1.0 - share)) if share < 1.0 else len(waits)
    rng.shuffle(waits)
    st[f"{tag}_wait_only_dropped"] += max(0, len(waits) - keep)
    return other + waits[:keep]


def sample_file(path: Path, k: int, rng: random.Random) -> list[dict]:
    res: list[dict] = []
    for i, row in enumerate(read(path)):
        if len(res) < k:
            res.append(row)
        else:
            j = rng.randrange(i + 1)
            if j < k:
                res[j] = row
    return res


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--hard", required=True)
    ap.add_argument("--replay", required=True, help="dir with train.jsonl and val.jsonl (split v2e)")
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--replay-ratio", type=float, default=0.35)
    ap.add_argument("--val-seeds", type=int, default=2)
    ap.add_argument("--max-hard-val", type=int, default=400)
    ap.add_argument("--replay-val", type=int, default=200)
    ap.add_argument("--wait-share", type=float, default=0.15)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--primary-tag", default="hardbot", help="metadata.mix of the --hard rows")
    ap.add_argument("--replay-tag", default="v2e_replay", help="metadata.mix prefix of the replay rows")
    ap.add_argument("--max-hard-train", type=int, default=0, help="cap on the primary train rows (0: none)")
    a = ap.parse_args(argv)
    rng = random.Random(a.seed)
    st: Counter = Counter()

    hard = list(read(Path(a.hard)))
    by_seed = defaultdict(list)
    for r in hard:
        by_seed[int(r["metadata"]["seed"])].append(r)
    seeds = sorted(by_seed)
    val_seeds = sorted(rng.sample(seeds, a.val_seeds))
    h_train = [r for s in seeds if s not in val_seeds for r in by_seed[s]]
    h_val = [r for s in val_seeds for r in by_seed[s]]
    st["hard_rows_in"] = len(hard)
    h_train = cap_waits(h_train, a.wait_share, rng, st, "hard_train")
    h_val = cap_waits(h_val, a.wait_share, rng, st, "hard_val")
    if a.max_hard_train and len(h_train) > a.max_hard_train:
        rng.shuffle(h_train)                                    # random among equal dt
        h_train.sort(key=lambda r: int(r["metadata"].get("dt", 0) or 0))
        st["hard_train_cut"] = len(h_train) - a.max_hard_train
        st["hard_train_cut_from_dt"] = int(h_train[a.max_hard_train]["metadata"].get("dt", 0) or 0)
        h_train = h_train[: a.max_hard_train]
    if a.max_hard_val and len(h_val) > a.max_hard_val:
        rng.shuffle(h_val)
        st["hard_val_unused"] = len(h_val) - a.max_hard_val
        h_val = h_val[: a.max_hard_val]
    rp = Path(a.replay)
    r_train = sample_file(rp / "train.jsonl", round(a.replay_ratio * len(h_train)), rng)
    r_val = sample_file(rp / "val.jsonl", a.replay_val, rng)

    for r in h_train + h_val:
        r["metadata"]["mix"] = a.primary_tag
    for r in r_train + r_val:
        r["metadata"]["mix"] = a.replay_tag + "/" + str(r["metadata"].get("mix", ""))
    train, val = h_train + r_train, h_val + r_val

    # checks
    systems, tools = Counter(), Counter()
    for split, rows in (("train", train), ("val", val)):
        for r in rows:
            s = int(r["metadata"].get("seed", -1))
            if s < 0 or is_eval_seed(s) or DEV_SEEDS[0] <= s <= DEV_SEEDS[1]:
                raise SystemExit(f"{split}: a row with seed {s} (eval, dev or missing)")
            systems[hashlib.sha256(r["prompt"][0]["content"].encode()).hexdigest()] += 1
            tools[canon(r["tools"])] += 1
            last = r["prompt"][-1]
            if last.get("role") != "assistant" or not last.get("tool_calls"):
                raise SystemExit(f"{split}: a row that does not end with an assistant tool call")
    if len(systems) != 1 or len(tools) != 1:
        raise SystemExit(f"expected one system prompt and one tool list, got {dict(systems)} {dict(tools)}")
    if {int(r["metadata"]["seed"]) for r in h_train} & {int(r["metadata"]["seed"]) for r in h_val}:
        raise SystemExit("hard train and val seeds overlap")

    # games on different seeds can reach the same state (same map, scripted players), so holding out by seed does not
    # make val disjoint: drop every val row whose user prompt equals a train row's, exact or with digit runs -> '#'
    tkeys = {k for r in train for k in pkeys(r)}
    n_val = len(val)
    val = [r for r in val if not (set(pkeys(r)) & tkeys)]
    st["val_dropped_prompt_in_train"] = n_val - len(val)

    sch = schema(train + val)
    train = [normalise(r, sch) for r in train]
    val = [normalise(r, sch) for r in val]
    rng.shuffle(train)
    rng.shuffle(val)
    out = Path(a.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    sums = []
    for name, rows in (("train.jsonl", train), ("val.jsonl", val)):
        p = out / name
        with open(p, "w") as f:
            for r in rows:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
        sums.append(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {name}")
    (out / "SHA256SUMS").write_text("\n".join(sums) + "\n")
    w = lambda rows: sum(1 for r in rows if only_waits(r))
    stats = dict(sorted(st.items()), train=len(train), val=len(val), hard_train=len(h_train), hard_val=len(h_val),
                 replay_train=len(r_train), replay_val=len(r_val), val_seeds=val_seeds,
                 hard_train_wait_only=w(h_train), hard_val_wait_only=w(h_val), train_wait_only=w(train),
                 system_sha256=next(iter(systems)), tools_sha256=next(iter(tools)),
                 args={k: v for k, v in vars(a).items()})
    (out / "stats.json").write_text(json.dumps(stats, indent=1) + "\n")
    print(json.dumps(stats))
    return 0


if __name__ == "__main__":
    sys.exit(main())
