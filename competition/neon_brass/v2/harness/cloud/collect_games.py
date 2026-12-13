"""Fetch a harness/cloud/modal_games.py run from volume nb-runs and merge its seed shards into one batch dir (#50).
Kept apart from modal_games.py so it runs with the system python: it needs only the `modal` CLI (via uvx), not the
modal package.

    python3 harness/cloud/collect_games.py <run_id> --batch harness/batches/X.json --out traces/<name> [--profile rhdeck]
"""
from __future__ import annotations

import json
import subprocess
import sys
import time
from pathlib import Path


def collect(argv: list[str]) -> int:
    """Download a run's shards from the volume and merge them into one batch dir (traces, replays, configs, logs,
    one manifest + stats), with each shard's provenance (GPU, Godot, code sha, latency mode, late calls)."""
    import argparse
    import shutil
    import tempfile
    ap = argparse.ArgumentParser(prog="collect_games.py")
    ap.add_argument("run_id")
    ap.add_argument("--batch", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--profile", default="rhdeck")
    a = ap.parse_args(argv)
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    import run_batch
    bt = json.loads(Path(a.batch).read_text())
    out = Path(a.out)
    if out.exists() and any(out.iterdir()):
        raise SystemExit(f"{out} exists and is not empty")
    out.mkdir(parents=True, exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix="nbgames_"))
    subprocess.run(["uvx", "modal", "volume", "get", "--profile", a.profile, "nb-runs", f"games/{a.run_id}", str(tmp)],
                   check=True)
    root = next((p for p in [tmp / a.run_id, tmp] if p.is_dir() and any(p.glob("*/shard_done.json"))), None)
    if root is None:
        raise SystemExit(f"no shards found under {tmp}")
    matches, shards = [], []
    for sd in sorted(p for p in root.iterdir() if p.is_dir()):
        done = json.loads((sd / "shard_done.json").read_text())
        bdirs = [p for p in sd.iterdir() if p.is_dir() and (p / "manifest.json").exists()]
        if len(bdirs) != 1:
            raise SystemExit(f"{sd}: expected one batch dir with a manifest, found {len(bdirs)}")
        man = json.loads((bdirs[0] / "manifest.json").read_text())
        for sub in ("replays", "configs", "logs"):
            if (bdirs[0] / sub).is_dir():
                shutil.copytree(bdirs[0] / sub, out / sub, dirs_exist_ok=True)
        for t in bdirs[0].glob("*.jsonl"):
            shutil.copy2(t, out / t.name)
        for p in sd.glob("proxy_*.jsonl"):
            (out / "proxy").mkdir(parents=True, exist_ok=True)
            shutil.copy2(p, out / "proxy" / f"{sd.name}_{p.name}")
        matches += man["matches"]
        shards.append(dict(done, shard=sd.name, n_matches=len(man["matches"])))
    stats = run_batch.aggregate(matches)
    manifest = {"batch_id": bt.get("batch_id"), "created": time.strftime("%Y-%m-%dT%H:%M:%S"), "git_sha": shards[0]["git_sha"],
                "batch": bt, "matches": matches, "modal_run": a.run_id, "shards": shards}
    (out / "manifest.json").write_text(json.dumps(manifest, indent=1))
    (out / "stats.json").write_text(json.dumps(stats, indent=1))
    shutil.rmtree(tmp)
    print(json.dumps({"out": str(out), "matches": len(matches), "shards": len(shards),
                      "late_calls": sum(s.get("late_calls", 0) for s in shards),
                      "proxied_calls": sum(s.get("proxied_calls", 0) for s in shards)}))
    return 0


if __name__ == "__main__":
    raise SystemExit(collect(sys.argv[1:]))
