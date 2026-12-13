#!/usr/bin/env python3
"""Balance report: win-rate tables from a run_batch.py batch.

Usage:
    python3 harness/balance_report.py traces/balance            # read an existing batch dir
    python3 harness/balance_report.py --run harness/batches/balance.json [--parallel 8] [--out traces]

Prints, per pairing (e.g. normal_vs_normal, hard_vs_hard):
  * Hackers vs Suits: faction win rate over both seat assignments (swapped start positions),
    and per seat so a start-position bias is visible;
  * mirror matches (hackers-hackers, suits-suits): player 0 vs player 1 win rate;
  * match length (mean / median / min / max, game minutes at 20 ticks/s) and draws.
A 95% Wilson interval is shown next to each rate so small samples are not over-read.
Targets (docs/sim.md, "Balance"): faction and seat rates within 45-55%, mean length 6-12 min.
"""
from __future__ import annotations

import argparse
import json
import math
import statistics
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TPS = 20


def wilson(k: int, n: int, z: float = 1.96) -> tuple[float, float]:
    if n == 0:
        return (0.0, 1.0)
    p = k / n
    d = 1 + z * z / n
    c = (p + z * z / (2 * n)) / d
    h = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / d
    return (max(0.0, c - h), min(1.0, c + h))


def rate(k: int, n: int) -> str:
    if n == 0:
        return "   -  "
    lo, hi = wilson(k, n)
    return f"{100 * k / n:5.1f}% ({k}/{n}, CI {100 * lo:.0f}-{100 * hi:.0f})"


def minutes(ticks: list[int]) -> str:
    if not ticks:
        return "-"
    m = [t / TPS / 60 for t in ticks]
    return f"mean {statistics.mean(m):4.1f}  median {statistics.median(m):4.1f}  min {min(m):4.1f}  max {max(m):4.1f}"


def report(matches: list[dict]) -> str:
    by_pair: dict[str, list[dict]] = defaultdict(list)
    bad = 0
    for r in matches:
        s = r.get("summary") or {}
        if r.get("status") != "ok" or "winner" not in s:
            bad += 1
            continue
        by_pair[r["pairing"]].append(r)
    out = []
    for pname in sorted(by_pair):
        rows = by_pair[pname]
        out.append(f"== {pname}  ({len(rows)} matches)")
        # faction matchup over both seat assignments
        fw = defaultdict(int)
        seat = defaultdict(lambda: [0, 0])  # (f0,f1) -> [p0 wins, decided]
        cross_n = draws = 0
        cross_ticks = []
        for r in rows:
            f0, f1 = r["factions"]
            w = int(r["summary"]["winner"])
            if f0 == f1:
                continue
            cross_n += 1
            cross_ticks.append(int(r["summary"].get("ticks", 0)))
            if w in (0, 1):
                fw[r["factions"][w]] += 1
                seat[(f0, f1)][0] += 1 if w == 0 else 0
                seat[(f0, f1)][1] += 1
            else:
                draws += 1
        dec = fw["hackers"] + fw["suits"]
        out.append(f"  Hackers vs Suits (seats swapped): Hackers {rate(fw['hackers'], dec)}   "
                   f"Suits {rate(fw['suits'], dec)}   draws {draws}")
        for (f0, f1), (p0w, n) in sorted(seat.items()):
            out.append(f"    seat P0={f0:7s} P1={f1:7s}: P0 wins {rate(p0w, n)}")
        out.append(f"    length: {minutes(cross_ticks)}")
        # mirrors
        for fac in ("hackers", "suits"):
            mr = [r for r in rows if r["factions"] == [fac, fac]]
            if not mr:
                continue
            w0 = sum(1 for r in mr if int(r["summary"]["winner"]) == 0)
            w1 = sum(1 for r in mr if int(r["summary"]["winner"]) == 1)
            out.append(f"  Mirror {fac:7s}: P0 {rate(w0, w0 + w1)}   P1 {rate(w1, w0 + w1)}   "
                       f"draws {len(mr) - w0 - w1}")
            out.append(f"    length: {minutes([int(r['summary'].get('ticks', 0)) for r in mr])}")
        allt = [int(r["summary"].get("ticks", 0)) for r in rows]
        out.append(f"  all matches length: {minutes(allt)}")
    if bad:
        out.append(f"({bad} matches failed or timed out and are excluded)")
    return "\n".join(out)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("batch_dir", nargs="?", help="traces/<batch_id> directory containing manifest.json")
    ap.add_argument("--run", metavar="BATCH_JSON", help="run this batch with run_batch.py first")
    ap.add_argument("--parallel", type=int, default=None)
    ap.add_argument("--out", default=None, help="output root passed to run_batch.py")
    a = ap.parse_args()
    d = Path(a.batch_dir) if a.batch_dir else None
    if a.run:
        cmd = [sys.executable, str(ROOT / "harness" / "run_batch.py"), a.run]
        if a.parallel:
            cmd += ["--parallel", str(a.parallel)]
        if a.out:
            cmd += ["--out", a.out]
        rc = subprocess.call(cmd, stdout=subprocess.DEVNULL)
        if rc != 0:
            print(f"run_batch.py exited {rc}", file=sys.stderr)
        bid = json.loads(Path(a.run).read_text()).get("batch_id", "batch")
        d = Path(a.out or ROOT / "traces") / bid
    if d is None:
        ap.error("give a batch dir or --run BATCH_JSON")
    man = json.loads((d / "manifest.json").read_text())
    print(f"batch {man.get('batch_id')}  git {str(man.get('git_sha', ''))[:10]}  created {man.get('created', '')}")
    print(report(man.get("matches", [])))
    return 0


if __name__ == "__main__":
    sys.exit(main())
