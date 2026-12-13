"""Valid build tiles of ruleset v2 decision states, from the sim itself, so score.py can judge any build tile.

In v2 a building may stand on any tiles that meet the placement rule (whole footprint in the map, explored by the
player, no terrain, building or brass node on it; a turret near an own finished hq or depot), and the prompt says
so. The state lists only some of those tiles. So for every decision that becomes an item, this re-runs the game in
Godot to that tick and records, for each building type the player may build there, the set of top-left tiles
where the sim's placement_error is empty (harness/halo_task/placements.gd). items.py build --placements stores the
set in the item (state["placement"]) and checks every build the game accepted for the reference against it.

    python placements.py TRACE_DIR_OR_FILE... --out placements.jsonl [--godot PATH] [--game-dir DIR]

One line per decision with a recorded prompt:
    {"match_id", "player", "tick", "w", "h", "types": {building type: class}, "masks": {class: mask}}
class: "<w>x<h>" (":<type>" added for a type with an anchor rule); a mask is base64(zlib(bits)), bit k = y * w + x,
least significant bit first in each byte: set iff the tile is a valid top-left for that class.

Checks: the re-run must pass the source replay's hash checkpoints (replays/<match_id>.replay.json beside the trace,
when it exists), and the restored state must match the trace's observation at every listed tick (brass and the own
building ids). Any error stops the run: then the game code differs from the code that played the traces. Run it
from the commit the games were played on.

Both seats must be scripted (a re-run is deterministic only then); the eval-items batch uses scripted players.
Items come only from eval games, so the Godot process gets NB_ALLOW_EVAL_SEEDS=1: it re-runs them, nothing more.
One Godot process, one re-run per game (about 3,500 ticks a second on an M4). Stdlib only (plus Godot).
"""
from __future__ import annotations

import argparse
import base64
import gzip
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent))
from items import _decisions, ruleset_of, trace_files  # noqa: E402

GD_SCRIPT = HERE / "placements.gd"
# game/ beside harness/ in the repo, beside halo_task/ in the Halo submission copy
GAME_DIRS = (HERE.parent.parent / "game", HERE.parent / "game")


def find_godot(explicit: str | None = None) -> str:
    from common import find_godot as _find
    g = _find(explicit)
    if not g:
        raise SystemExit("placements: Godot not found (pass --godot or set GODOT)")
    return g


def game_dir(explicit: str | None = None) -> Path:
    for d in ([Path(explicit)] if explicit else list(GAME_DIRS)):
        if (d / "project.godot").is_file():
            return d.resolve()
    raise SystemExit(f"placements: no game/project.godot in {[str(d) for d in GAME_DIRS]} (pass --game-dir)")


def pack(raw_b64: str) -> str:
    """placements.gd's raw base64 bitmask -> the item form, base64(zlib(bits))."""
    return base64.b64encode(zlib.compress(base64.b64decode(raw_b64), 9)).decode("ascii")


def recorded(paths: list[Path]) -> list[tuple[Path, dict, list[dict]]]:
    """(trace, match_start, decisions with a recorded prompt) of every v2 trace under paths."""
    out = []
    for f in [q for p in paths for q in trace_files(p)]:
        start, decs = _decisions(f)
        if start is None or ruleset_of(start) != "v2":
            continue
        decs = [d for d in decs if (d.get("prompt_meta") or {}).get("user_prompt") and d.get("obs")]
        if decs:
            out.append((f, start, decs))
    return out


def _source(trace: Path, start: dict, tmp: Path) -> Path:
    """A path branch_core.load_source can read: the trace itself (.jsonl), a GRPO pool source (.source.json: the
    config and hash checkpoints, as grpo_env/build_pool.py writes them and the branch server restores from), or for
    a gzipped trace its match_start line in tmp with the replay (for the hash checkpoints) beside it."""
    if trace.name.endswith(".jsonl") or trace.name.endswith(".source.json"):
        return trace
    mid = str(start.get("match_id") or trace.name.split(".")[0])
    src = tmp / f"{mid}.jsonl"
    src.write_text(json.dumps(start) + "\n")
    for cand in (trace.parent / "replays" / f"{mid}.replay.json", trace.parent / f"{mid}.replay.json"):
        for c in (cand, cand.with_name(cand.name + ".gz")):
            if c.is_file():
                with (gzip.open(c, "rb") if c.name.endswith(".gz") else open(c, "rb")) as fi, \
                        open(tmp / f"{mid}.replay.json", "wb") as fo:
                    shutil.copyfileobj(fi, fo)
                return src
    return src


def _check(line: dict, obs: dict) -> str:
    """"" when the restored state matches the trace's observation, else what differs."""
    own = obs.get("own") or {}
    ids = sorted(([int(own["hq"]["id"])] if own.get("hq") else []) + [int(b["id"]) for b in own.get("buildings", [])])
    want = {"brass": int((obs.get("resources") or {}).get("brass", 0)), "buildings": ids}
    got = line.get("check") or {}
    diff = [k for k in want if got.get(k) != want[k]]
    return "" if not diff else f"restored {', '.join(f'{k} {got.get(k)} != trace {want[k]}' for k in diff)}"


def compute(games: list[tuple[Path, dict, list[dict]]], godot: str, gdir: Path,
            keep_match: bool = False) -> tuple[list[dict], dict]:
    """Run placements.gd over the games' decisions; returns (lines in item form, stats). keep_match: each line
    also carries "match", the source path it was computed from (grpo_env/build_pool.py keys by it)."""
    t0 = time.time()
    with tempfile.TemporaryDirectory(prefix="nb_placements_") as td:
        tmp = Path(td)
        jobs, obs_of = [], {}
        for i, (trace, start, decs) in enumerate(games):
            (tmp / str(i)).mkdir()
            src = _source(trace, start, tmp / str(i))
            jobs.append({"match": str(src), "decisions": sorted({(int(d["tick"]), int(d["player"])) for d in decs})})
            for d in decs:
                obs_of[(str(src), int(d["tick"]), int(d["player"]))] = d["obs"]
        req, out = tmp / "request.json", tmp / "out.jsonl"
        req.write_text(json.dumps({"jobs": jobs}))
        env = dict(os.environ, NB_ALLOW_EVAL_SEEDS="1")
        p = subprocess.run([godot, "--headless", "--path", str(gdir), "-s", str(GD_SCRIPT), "--", str(req), str(out)],
                           env=env, capture_output=True, text=True)
        if p.returncode != 0 or not out.is_file():
            raise RuntimeError(f"placements.gd failed (exit {p.returncode}): {p.stderr[-2000:]}")
        raw = [json.loads(x) for x in out.read_text().splitlines() if x.strip()]
    lines, verified = [], {}
    for r in raw:
        if "error" in r:
            raise RuntimeError(f"{r['match']}: {r['error']}")
        key = (r["match"], int(r["tick"]), int(r["player"]))
        why = _check(r, obs_of.pop(key))
        if why:
            raise RuntimeError(f"{r['match_id']} p{r['player']} t{r['tick']}: {why}; the game code differs from the "
                               f"code that played this trace")
        verified[r["match_id"]] = int(r.get("checkpoints_verified", 0))
        lines.append({"match_id": r["match_id"], "player": int(r["player"]), "tick": int(r["tick"]), "w": int(r["w"]),
                      "h": int(r["h"]), "types": r["types"], "masks": {k: pack(v) for k, v in r["masks"].items()}})
        if keep_match:
            lines[-1]["match"] = r["match"]
    if obs_of:
        raise RuntimeError(f"placements.gd answered no line for {len(obs_of)} decisions, e.g. {next(iter(obs_of))}")
    lines.sort(key=lambda x: (x["match_id"], x["player"], x["tick"]))
    return lines, {"games": len(games), "decisions": len(lines), "checkpoints_verified": sum(verified.values()),
                   "games_without_checkpoints": sum(1 for v in verified.values() if v == 0),
                   "seconds": round(time.time() - t0, 1)}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+")
    ap.add_argument("--out", required=True)
    ap.add_argument("--godot", default=None)
    ap.add_argument("--game-dir", default=None)
    a = ap.parse_args(argv)
    games = recorded([Path(p) for p in a.paths])
    if not games:
        raise SystemExit("placements: no ruleset v2 trace with recorded prompts under the given paths")
    try:
        lines, stats = compute(games, find_godot(a.godot), game_dir(a.game_dir))
    except RuntimeError as e:
        raise SystemExit(f"placements: {e}")
    Path(a.out).parent.mkdir(parents=True, exist_ok=True)
    with open(a.out, "w") as f:
        for ln in lines:
            f.write(json.dumps(ln, separators=(",", ":")) + "\n")
    print(json.dumps(dict(stats, out=a.out)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
