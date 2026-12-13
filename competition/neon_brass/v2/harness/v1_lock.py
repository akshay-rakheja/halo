#!/usr/bin/env python3
"""Ruleset v1 lock: proves that v2 work leaves v1 (sim + scripted bots) bit-for-bit unchanged.

    python3 harness/v1_lock.py record              # write harness/v1_lock.json from the current code
    python3 harness/v1_lock.py check               # rerun the same matches, compare final hashes, ticks, winners
    python3 harness/v1_lock.py check --replays traces/league_v2c/replays --n 40   # also re-verify recorded replays

The match set mixes the easy/normal/hard levels and six tuned league variants (one per archetype, from
harness/batches/league_v2c.json), both faction orders, on fixed seeds. A config with no "ruleset" key is v1. Any
difference in a final state hash means the v1 sim or a v1 bot changed behaviour. Stdlib only.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))
from common import find_godot  # noqa: E402

LOCK = HERE / "v1_lock.json"
SEEDS = (11, 23, 47)
LEVEL_PAIRS = (("hard", "normal"), ("normal", "easy"), ("hard", "hard"), ("normal", "normal"))
VARIANT_BATCH = HERE / "batches" / "league_v2c.json"
VARIANT_ARCHETYPES = ("rush", "boom", "tank", "turtle", "raider", "allin")


def matches() -> list[dict]:
    out = []
    for a, b in LEVEL_PAIRS:
        for order in (("hackers", "suits"), ("suits", "hackers")):
            for s in SEEDS:
                out.append({"id": f"{a}-{b}-{order[0][0]}{order[1][0]}-{s}", "seed": s, "factions": list(order),
                            "p": [{"type": "scripted", "level": a}, {"type": "scripted", "level": b}]})
    batch = json.loads(VARIANT_BATCH.read_text())
    picked = {}
    for v in batch["variants"]:
        if v.get("archetype") in VARIANT_ARCHETYPES and v["archetype"] not in picked:
            picked[v["archetype"]] = v
    for i, arch in enumerate(VARIANT_ARCHETYPES):
        v = picked[arch]
        for order in (("hackers", "suits"), ("suits", "hackers")):
            s = SEEDS[i % len(SEEDS)]
            out.append({"id": f"{v['name']}-normal-{order[0][0]}{order[1][0]}-{s}", "seed": s, "factions": list(order),
                        "p": [{"type": "scripted", "level": "normal", "variant": v["name"], "tune": v["tune"]},
                              {"type": "scripted", "level": "normal"}]})
    return out


def run_one(godot: str, m: dict, tmp: Path) -> dict:
    cfg = {"seed": m["seed"], "map": "res://data/maps/district_one.json", "max_ticks": 36000, "time_mode": "fast",
           "headless": True, "trace_lean": True,
           "players": [{"faction": f, "controller": c} for f, c in zip(m["factions"], m["p"])]}
    cp = tmp / f"{m['id']}.json"
    cp.write_text(json.dumps(cfg))
    r = subprocess.run([godot, "--headless", "--path", str(ROOT / "game"), "-s", "res://runner/cli_main.gd", "--",
                        f"--match={cp}", f"--trace={tmp / (m['id'] + '.jsonl')}", f"--match-id={m['id']}"],
                       capture_output=True, text=True, timeout=600)
    for line in reversed(r.stdout.splitlines()):
        if line.startswith("{") and "final_hash_hex" in line:
            s = json.loads(line)
            return {"hash": s["final_hash_hex"], "ticks": s["ticks"], "winner": s["winner"]}
    return {"error": (r.stdout + r.stderr)[-400:]}


def run_all(godot: str, parallel: int) -> dict:
    ms = matches()
    with tempfile.TemporaryDirectory() as d, ThreadPoolExecutor(parallel) as ex:
        res = list(ex.map(lambda m: run_one(godot, m, Path(d)), ms))
    return {m["id"]: r for m, r in zip(ms, res)}


def verify_replays(godot: str, rdir: Path, n: int, parallel: int) -> list[str]:
    files = sorted(rdir.glob("*.replay.json"))[:n]

    def one(f: Path) -> str | None:
        r = subprocess.run([godot, "--headless", "--path", str(ROOT / "game"), "-s", "res://runner/cli_main.gd", "--",
                            f"--verify-replay={f}"], capture_output=True, text=True, timeout=600)
        ok = r.returncode == 0 and '"ok":true' in r.stdout.replace(" ", "")
        return None if ok else f"{f.name}: {(r.stdout + r.stderr).strip()[-300:]}"

    with ThreadPoolExecutor(parallel) as ex:
        bad = [x for x in ex.map(one, files) if x]
    print(f"replays verified: {len(files) - len(bad)}/{len(files)}")
    return bad


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=("record", "check"))
    ap.add_argument("--godot", default=None)
    ap.add_argument("--parallel", type=int, default=6)
    ap.add_argument("--replays", default="", help="also verify *.replay.json files in this directory")
    ap.add_argument("--n", type=int, default=40, help="replays to verify")
    a = ap.parse_args(argv)
    godot = find_godot(a.godot)
    if not godot:
        raise SystemExit("godot not found")
    got = run_all(godot, a.parallel)
    errs = {k: v for k, v in got.items() if "error" in v}
    if errs:
        for k, v in errs.items():
            print(f"ERROR {k}: {v['error']}")
        return 2
    if a.cmd == "record":
        LOCK.write_text(json.dumps({"_doc": "harness/v1_lock.py record; final state per v1 match", "matches": got},
                                   indent=1, sort_keys=True) + "\n")
        print(f"recorded {len(got)} v1 matches -> {LOCK}")
        rc = 0
    else:
        want = json.loads(LOCK.read_text())["matches"]
        diff = [k for k in want if want[k] != got.get(k)]
        for k in diff:
            print(f"MISMATCH {k}: locked {want[k]} now {got.get(k)}")
        print(f"v1 lock: {len(want) - len(diff)}/{len(want)} matches identical")
        rc = 1 if diff else 0
    if a.replays:
        bad = verify_replays(godot, Path(a.replays), a.n, a.parallel)
        for b in bad:
            print("REPLAY FAIL", b)
        rc = rc or (1 if bad else 0)
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
