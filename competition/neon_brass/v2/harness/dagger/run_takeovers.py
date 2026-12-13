#!/usr/bin/env python3
"""Run harness/dagger/takeover_v2.gd over every finished student game of a batch dir, N Godot processes at a time.

    python3 harness/dagger/run_takeovers.py traces/dagger_v2e_student traces/dagger_v2e_takeover \
        [--parallel 6] [--every 200] [--first 600] [--window 400] [--tail 300] [--teachers harness/dagger/teachers_v2.json]

Only games whose trace has a match_end are used (a game cut off mid-run is skipped and listed). Each game's takeover
summary (the JSON line takeover_v2.gd prints) goes to <out>/takeovers.jsonl, its full output to <out>/logs/<match>.log.
Exits non-zero if any game failed (playback divergence, hash mismatch, a seat not due at a takeover tick).
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE))
from common import REPO_ROOT, find_godot  # noqa: E402


def finished(trace: Path) -> bool:
    with open(trace, "rb") as f:
        f.seek(0, 2)
        f.seek(max(0, f.tell() - 65536))
        return b'"type":"match_end"' in f.read()


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("student")
    ap.add_argument("out")
    ap.add_argument("--teachers", default="harness/dagger/teachers_v2.json")
    ap.add_argument("--parallel", type=int, default=6)
    ap.add_argument("--every", type=int, default=200)
    ap.add_argument("--first", type=int, default=600)
    ap.add_argument("--window", type=int, default=400)
    ap.add_argument("--tail", type=int, default=300)
    ap.add_argument("--seat", type=int, default=0)
    a = ap.parse_args(argv)
    godot = find_godot()
    if not godot:
        raise SystemExit("godot not found")
    out = Path(a.out).resolve()
    (out / "logs").mkdir(parents=True, exist_ok=True)
    traces = sorted(Path(a.student).resolve().glob("*.jsonl"))
    todo = [t for t in traces if finished(t)]
    skipped = [t.name for t in traces if t not in todo]

    def one(t: Path) -> dict:
        cmd = [godot, "--headless", "--path", str(REPO_ROOT / "game"), "--script", "res://../harness/dagger/takeover_v2.gd",
               "--", "--trace", str(t), "--teachers", str((REPO_ROOT / a.teachers).resolve()), "--out-dir", str(out),
               "--seat", str(a.seat), "--every", str(a.every), "--first", str(a.first), "--window", str(a.window),
               "--tail", str(a.tail)]
        p = subprocess.run(cmd, capture_output=True, text=True)
        (out / "logs" / f"{t.stem}.log").write_text(p.stdout + p.stderr)
        res = None
        for line in (p.stdout + p.stderr).splitlines():
            if line.startswith("{") and '"ok"' in line:
                try:
                    res = json.loads(line)
                except json.JSONDecodeError:
                    pass
        if res is None:
            res = {"ok": False, "error": f"no summary line (exit {p.returncode})"}
        res.setdefault("match", t.stem)
        if p.returncode != 0:
            res["ok"] = False
        return res

    with ThreadPoolExecutor(a.parallel) as ex:
        results = list(ex.map(one, todo))
    with open(out / "takeovers.jsonl", "w") as f:
        for r in results:
            f.write(json.dumps(r) + "\n")
    bad = [r for r in results if not r.get("ok")]
    print(json.dumps({"games": len(results), "ok": len(results) - len(bad), "failed": [r.get("match") for r in bad],
                      "branches": sum(int(r.get("branches", 0)) for r in results), "skipped_unfinished": skipped,
                      "args": vars(a)}))
    return 1 if bad else 0


if __name__ == "__main__":
    raise SystemExit(main())
