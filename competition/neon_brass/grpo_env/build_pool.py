"""Build the GRPO state pool from scripted-vs-scripted traces on TRAINING seeds. Stdlib only.

Each row is one decision of a scripted seat that recorded the student's prompt (record_prompt): the
exact system + user messages an LLM in that seat gets (same as halo_task/items.py), the state index,
the teacher's reference commands, and where to restore it from. Games on the held-out eval seeds
(harness/eval_split.json) are refused, as are games with a non-scripted seat (they cannot be
restored by re-running) and unfinished traces.

The pool is self-contained: next to pool.jsonl it writes sources/<match_id>.source.json with the
match config and hash checkpoints (a few KB each; all the branch server needs), and each row's
"match" is that file relative to the pool directory. Mount the pool dir and the game/ dir in the
training container; nothing else.

    python3 harness/grpo_env/build_pool.py TRACE_DIR_OR_FILES... --out-dir DIR [--per-match 40] [--n 0] [--seed 0]
"""
from __future__ import annotations

import argparse
import json
import random
import sys
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "halo_task"))
sys.path.insert(0, str(HERE.parent))
import items as items_mod  # noqa: E402
from common import eval_seed_range  # noqa: E402

WAIT_SHARE = 0.15


class PoolError(ValueError):
    pass


def read_trace(path: Path) -> tuple[dict | None, list[dict], dict | None]:
    start, decs, end = None, [], None
    with open(path) as f:
        for line in f:
            if not line.strip():
                continue
            try:
                r = json.loads(line)
            except json.JSONDecodeError:
                continue   # a trace still being written can end in a partial line
            t = r.get("type")
            if t == "match_start":
                start = r
            elif t == "decision":
                decs.append(r)
            elif t == "match_end":
                end = r
    return start, decs, end


def find_replay(trace: Path, match_id: str, config: dict) -> Path | None:
    for c in (trace.parent / "replays" / f"{match_id}.replay.json", trace.parent / f"{match_id}.replay.json",
              Path(str(config.get("replay_path", "")))):
        if str(c) and c.is_file():
            return c
    return None


def check_source(start: dict, path: Path, eval_range: tuple[int, int]) -> None:
    seed = int(start.get("seed", start.get("config", {}).get("seed", 0)))
    if eval_range[0] <= seed <= eval_range[1]:
        raise PoolError(f"{path}: seed {seed} is a held-out eval seed {eval_range}; it must never enter the training pool")
    for i, p in enumerate(start.get("config", {}).get("players", [])):
        ctl = p.get("controller", {})
        if ctl.get("type", "scripted") != "scripted":
            raise PoolError(f"{path}: player {i} is {ctl.get('type')!r}, not scripted; it cannot be restored by re-running")


def phase_sample(rows: list[dict], n: int, rng: random.Random) -> list[dict]:
    """n rows round-robin over phases (early/mid/late), wait-only references capped at WAIT_SHARE."""
    by = defaultdict(list)
    for r in rows:
        by[r["phase"]].append(r)
    for v in by.values():
        rng.shuffle(v)
    out, n_wait, max_wait = [], 0, max(1, int(n * WAIT_SHARE))
    keys = sorted(by)
    while len(out) < n and any(by[k] for k in keys):
        for k in keys:
            if len(out) >= n:
                break
            while by[k]:
                r = by[k].pop()
                if r["reference_intent"] == ["wait"]:
                    if n_wait >= max_wait:
                        continue
                    n_wait += 1
                out.append(r)
                break
    return out


def build(paths: list[Path], out_dir: Path, per_match: int = 40, n: int = 0, seed: int = 0,
          eval_range: tuple[int, int] | None = None) -> dict:
    eval_range = eval_range or eval_seed_range()
    files = sorted({q for p in paths for q in ([p] if p.is_file() else p.rglob("*.jsonl"))})
    rng = random.Random(seed)
    (out_dir / "sources").mkdir(parents=True, exist_ok=True)
    rows, skipped = [], Counter()
    for f in files:
        if f.name.endswith(".thinking.jsonl"):
            continue
        start, decs, end = read_trace(f)
        if start is None:
            skipped["no_match_start"] += 1
            continue
        if end is None:
            skipped["unfinished"] += 1
            continue
        check_source(start, f, eval_range)
        cfg = start.get("config", {})
        mid = start.get("match_id") or cfg.get("match_id") or f.stem
        rep = find_replay(f, mid, cfg)
        cps = json.loads(rep.read_text()).get("checkpoints", {}) if rep else {}
        src = {"v": 1, "match_id": mid, "seed": int(start.get("seed", 0)), "config": cfg, "checkpoints": cps,
               "git_sha": start.get("git_sha", ""), "winner": end.get("winner"), "ticks": end.get("ticks"),
               "trace": str(f)}
        src_rel = f"sources/{mid}.source.json"
        (out_dir / src_rel).write_text(json.dumps(src, separators=(",", ":")) + "\n")
        mine = []
        for d in decs:
            pm = d.get("prompt_meta") or {}
            if not pm.get("teacher"):
                continue
            it = items_mod.item_from_decision(start, d)
            if not it:
                continue
            p = it["player"]
            it.update({"match": src_rel, "match_ticks": end.get("ticks"), "match_winner": end.get("winner"),
                       "won": end.get("winner") == p, "git_sha": start.get("git_sha", ""),
                       "level": cfg.get("players", [{}, {}])[p].get("controller", {}).get("level", ""),
                       "opponent_level": cfg.get("players", [{}, {}])[1 - p].get("controller", {}).get("level", "")})
            mine.append(it)
        if not mine:
            skipped["no_teacher_decisions"] += 1
            continue
        rows += phase_sample(mine, per_match, rng) if per_match > 0 else mine
    if n > 0:
        rows = phase_sample(rows, n, rng)
    rows.sort(key=lambda r: (r["match"], r["tick"], r["player"]))
    items_mod.write_jsonl(out_dir / "pool.jsonl", rows)
    summary = {"rows": len(rows), "games": len({r["match_id"] for r in rows}), "skipped": dict(skipped),
               "phases": dict(Counter(r["phase"] for r in rows)), "factions": dict(Counter(r["faction"] for r in rows)),
               "wait_only": sum(1 for r in rows if r["reference_intent"] == ["wait"]),
               "seeds": [min((r["seed"] for r in rows), default=None), max((r["seed"] for r in rows), default=None)],
               "out_dir": str(out_dir)}
    (out_dir / "pool_summary.json").write_text(json.dumps(summary, indent=1) + "\n")
    return summary


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+", help="trace files or directories (searched recursively for *.jsonl)")
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--per-match", type=int, default=40, help="decisions sampled per game, phase-stratified (0 = all)")
    ap.add_argument("--n", type=int, default=0, help="total rows, phase-stratified over all games (0 = no cap)")
    ap.add_argument("--seed", type=int, default=0)
    a = ap.parse_args(argv)
    try:
        s = build([Path(p) for p in a.paths], Path(a.out_dir), a.per_match, a.n, a.seed)
    except PoolError as e:
        print(json.dumps({"error": str(e)}))
        return 2
    print(json.dumps(s))
    return 0


if __name__ == "__main__":
    sys.exit(main())
