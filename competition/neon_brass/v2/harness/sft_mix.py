#!/usr/bin/env python3
"""Mix exported Halo SFT files (halo_export.py --format sft) into one training set.

    python3 harness/sft_mix.py --source scripted=exports/scripted.jsonl:30000:1 \
        --source sonnet=exports/sonnet.jsonl:0:2 --out-dir exports/sft_v1 [--wait-share 0.15] [--val-frac 0.02]

Each --source is NAME=PATH:CAP:REPEAT. CAP = max rows kept from that source after filtering
(0 = all), REPEAT = how many times each kept row appears (upweights a strong teacher).
Wait-only rows (every call is wait) are capped at --wait-share of each source's kept rows.
Rows with no tool call at all (a PLAN line alone, e.g. a teacher whose calls were all rejected) are
dropped: in the game a PLAN with no calls is a skipped turn, and SFT v1 learned to do exactly that.
Validation rows are whole matches (no match is in both splits). --system-from NAME gives every
row the system prompt that source's rows carry for the same faction (a remote teacher sees the
text-protocol prompt; the student plays with native tools). Writes train.jsonl, val.jsonl,
stats.json and a Halo data-section snippet. Stdlib only.
"""
from __future__ import annotations

import argparse
import json
import random
from collections import Counter, defaultdict
from pathlib import Path


def calls(row: dict) -> list[str]:
    return [t["function"]["name"] for m in row["prompt"] if m["role"] == "assistant" for t in (m.get("tool_calls") or [])]


def wait_only(row: dict) -> bool:
    c = calls(row)
    return bool(c) and set(c) <= {"wait"}


def parse_source(s: str) -> tuple[str, Path, int, int]:
    name, rest = s.split("=", 1)
    path, cap, rep = rest.rsplit(":", 2)
    return name, Path(path), int(cap), int(rep)


def select(rows: list[dict], cap: int, wait_share: float, rng: random.Random) -> list[dict]:
    act = [r for r in rows if not wait_only(r)]
    wait = [r for r in rows if wait_only(r)]
    rng.shuffle(act)
    rng.shuffle(wait)
    if cap:
        act = act[: int(cap * (1 - wait_share))]
    n_wait = int(len(act) * wait_share / (1 - wait_share)) if wait_share < 1 else len(wait)
    return act + wait[:n_wait]


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--source", action="append", required=True)
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--wait-share", type=float, default=0.15)
    ap.add_argument("--val-frac", type=float, default=0.02)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--system-from", default=None, help="source whose per-faction system prompt every row gets")
    a = ap.parse_args(argv)
    rng = random.Random(a.seed)
    out = Path(a.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    train, val, stats = [], [], {}
    specs = [parse_source(x) for x in a.source]
    sys_by_faction: dict[str, str] = {}
    if a.system_from:
        src = next(p for n, p, _, _ in specs if n == a.system_from)
        with open(src) as f:
            for line in f:
                r = json.loads(line)
                sys_by_faction.setdefault(r["metadata"].get("faction", ""), r["prompt"][0]["content"])
                if len(sys_by_faction) >= 2:
                    break
    for name, path, cap, rep in specs:
        rows = [json.loads(x) for x in open(path) if x.strip()]
        by_match = defaultdict(list)
        n_sys = 0
        n_nocall = sum(1 for r in rows if not calls(r))
        rows = [r for r in rows if calls(r)]
        for r in rows:
            r.setdefault("metadata", {})["source"] = name
            new_sys = sys_by_faction.get(r["metadata"].get("faction", ""))
            if new_sys and r["prompt"][0]["role"] == "system" and r["prompt"][0]["content"] != new_sys:
                r["prompt"][0]["content"] = new_sys
                n_sys += 1
            by_match[r["metadata"].get("match_id", "?")].append(r)
        matches = sorted(by_match)
        rng.shuffle(matches)
        n_val = max(1, int(len(matches) * a.val_frac)) if len(matches) > 10 else 0
        val_m = set(matches[:n_val])
        tr_rows = [r for m in matches if m not in val_m for r in by_match[m]]
        va_rows = [r for m in val_m for r in by_match[m]]
        kept = select(tr_rows, cap, a.wait_share, rng)
        kept_val = select(va_rows, max(1, int(cap * a.val_frac)) if cap else 0, a.wait_share, rng)
        train += kept * rep
        val += kept_val
        stats[name] = {"path": str(path), "rows_in": len(rows) + n_nocall, "no_call_dropped": n_nocall, "matches": len(matches), "val_matches": len(val_m),
                       "train_rows": len(kept), "repeat": rep, "train_rows_weighted": len(kept) * rep,
                       "val_rows": len(kept_val), "system_replaced": n_sys, "wait_only_train": sum(wait_only(r) for r in kept),
                       "factions": dict(Counter(r["metadata"].get("faction") for r in kept))}
    rng.shuffle(train)
    for fname, rows in (("train.jsonl", train), ("val.jsonl", val)):
        with open(out / fname, "w") as f:
            for r in rows:
                f.write(json.dumps(r, ensure_ascii=False, separators=(",", ":")) + "\n")
    stats["total"] = {"train": len(train), "val": len(val)}
    (out / "stats.json").write_text(json.dumps(stats, indent=1) + "\n")
    (out / "halo_data.yaml").write_text(
        "# data section for a Halo SFT config (PLAN and calls are two assistant messages: train on both)\n"
        "dataset: train.jsonl\neval_dataset: val.jsonl\nconversation_field: prompt\ntools_field: tools\n"
        "train_on_completions_only: true\ntrain_on_last_assistant_only: false\n")
    print(json.dumps(stats["total"] | {k: v["train_rows_weighted"] for k, v in stats.items() if k != "total"}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
