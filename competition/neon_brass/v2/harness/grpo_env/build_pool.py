"""Build the GRPO state pool from scripted-vs-scripted traces on TRAINING seeds. Stdlib only.

Each row is one decision of a scripted seat that recorded the student's prompt (record_prompt): the
exact system + user messages an LLM in that seat gets (same as halo_task/items.py), the state index,
the teacher's reference commands, and where to restore it from. Games on the held-out eval seeds
(harness/eval_split.json) are refused, as are games with a non-scripted seat (they cannot be
restored by re-running) and unfinished traces. Games with an omniscient seat (spec-v2 §10) are skipped.

Traces may be plain `.jsonl` or gzipped `.jsonl.gz` (finished league traces are kept compressed); hash
checkpoints come from the sibling `replays/<match_id>.replay.json` (or `.replay.json.gz`).

Rulesets: every row and source carries `ruleset` (v1 when the trace has none). One pool never mixes
rulesets: `--ruleset v1|v2` keeps that ruleset's games, and without it finding two is an error.

Ruleset v2 rows carry their exact valid build tiles (state["placement"]), as the offline eval's items do
(halo_task/placements.py, docs/halo.md): after sampling, every chosen decision's game is re-run in Godot from its
pool source (the config and hash checkpoints the branch server restores from) to that decision, and the sim's
placement rule is recorded for every buildable type. Three guards, any failure stops the build: the re-run passes
the source's hash checkpoints, the restored state matches the trace's observation (brass, own building ids), and
every build the game accepted for the reference is a tile of its set. `--placements FILE...` takes precomputed
placements.py lines instead (keyed by match_id, player, tick); a chosen v2 decision without one stops the build.
The v2 scorer, the row builder and the Halo env refuse a v2 row without its set (no listed-spot approximation).

The pool is self-contained: next to pool.jsonl it writes sources/<match_id>.source.json with the
match config and hash checkpoints (a few KB each; all the branch server needs), and each row's
"match" is that file relative to the pool directory. Mount the pool dir and the game/ dir in the
training container; nothing else.

A pool is pinned to the game code that recorded its traces (the branch server re-runs each source and
checks its hash checkpoints). Build it from traces recorded on the frozen commit the GRPO job ships,
and check it against this checkout's game with `--verify N` (N random sources restored by the real
branch server; any checkpoint mismatch fails the build):

    python3 harness/grpo_env/build_pool.py TRACE_DIR_OR_FILES... --out-dir DIR [--per-match 40] [--n 0] [--seed 0]
        [--ruleset v2] [--min-tick 600] [--verify 20 --procs 2] [--placements FILE... | --godot PATH --game-dir DIR]
"""
from __future__ import annotations

import argparse
import gzip
import json
import random
import sys
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "halo_task"))
sys.path.insert(0, str(HERE.parent))
import items as items_mod  # noqa: E402
from common import eval_seed_range, has_omniscient_seat, iter_trace_files, trace_ruleset  # noqa: E402

WAIT_SHARE = 0.15


class PoolError(ValueError):
    pass


def _open(path: Path):
    return gzip.open(path, "rt", encoding="utf-8") if str(path).endswith(".gz") else open(path, encoding="utf-8")


def read_trace(path: Path) -> tuple[dict | None, list[dict], dict | None]:
    start, decs, end = None, [], None
    try:
        with _open(path) as f:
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
    except (EOFError, OSError):
        pass   # a gzip still being written ends early: whatever was read stays (no match_end = unfinished)
    return start, decs, end


def trace_stem(path: Path) -> str:
    n = path.name
    for suf in (".jsonl.gz", ".jsonl"):
        if n.endswith(suf):
            return n[: -len(suf)]
    return path.stem


def find_replay(trace: Path, match_id: str, config: dict) -> Path | None:
    cands = []
    for name in (match_id, trace_stem(trace)):
        for d in (trace.parent / "replays", trace.parent):
            cands += [d / f"{name}.replay.json", d / f"{name}.replay.json.gz"]
    rp = str(config.get("replay_path", ""))
    if rp:
        cands.append(Path(rp))
    for c in cands:
        if c.is_file():
            return c
    return None


def read_checkpoints(replay: Path | None) -> dict:
    if replay is None:
        return {}
    with _open(replay) as f:
        return json.load(f).get("checkpoints", {})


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


def compute_placements(games: list[tuple[Path, dict, list[dict]]], godot: str | None = None,
                       game_dir: str | None = None, procs: int = 2) -> tuple[dict, dict]:
    """placements.compute over (pool source, match_start, chosen decisions) per game, split over up to procs Godot
    processes. Returns ({(source path, tick, player): placement set}, stats). Any guard failure raises PoolError."""
    from concurrent.futures import ThreadPoolExecutor

    import placements as placements_mod   # halo_task/placements.py
    from common import find_godot
    exe = find_godot(godot)
    if not exe:
        raise PoolError("a ruleset v2 pool needs its placement sets: Godot not found (pass --godot or set GODOT, "
                        "or pass --placements from halo_task/placements.py)")
    try:
        gdir = placements_mod.game_dir(game_dir)
    except SystemExit as e:
        raise PoolError(str(e)) from None
    k = max(1, min(int(procs), len(games)))
    chunks = [games[i::k] for i in range(k)]

    def run(chunk):
        return placements_mod.compute(chunk, exe, gdir, keep_match=True)
    try:
        with ThreadPoolExecutor(k) as ex:
            got = list(ex.map(run, chunks))
    except RuntimeError as e:
        raise PoolError(f"placements: {e}") from None
    out, stats = {}, Counter()
    for lines, st in got:
        for ln in lines:
            out[(ln["match"], int(ln["tick"]), int(ln["player"]))] = {k2: ln[k2] for k2 in ("w", "h", "types", "masks")}
        for key in ("games", "decisions", "checkpoints_verified", "games_without_checkpoints"):
            stats[key] += int(st.get(key, 0))
    return out, dict(stats, procs=k)


def attach_placements(rows: list[dict], out_dir: Path, games: dict[str, tuple[Path, dict]],
                      placements: dict | None = None, godot: str | None = None, game_dir: str | None = None,
                      procs: int = 2) -> dict:
    """Give every v2 row its placement set (state["placement"]) and cross-check it: every build the game accepted
    for the reference must be a tile of the set (items.check_placement). placements: precomputed
    items.load_placements() lines; None re-runs the chosen decisions in Godot (compute_placements)."""
    if placements is not None:
        def lookup(r):
            return placements.get(items_mod.placement_key(r["match_id"], r["player"], r["tick"]))
        stats = {"precomputed": True, "decisions": len(rows)}
    else:
        want: dict[str, set] = defaultdict(set)
        for r in rows:
            want[r["match"]].add((int(r["tick"]), int(r["player"])))
        jobs = []
        for rel in sorted(want):
            trace, start = games[rel]
            _, decs, _ = read_trace(trace)
            chosen = [d for d in decs if (int(d.get("tick", -1)), int(d.get("player", -1))) in want[rel]
                      and (d.get("prompt_meta") or {}).get("user_prompt") and d.get("obs")]
            jobs.append(((out_dir / rel).resolve(), start, chosen))
        sets, stats = compute_placements(jobs, godot, game_dir, procs)

        def lookup(r):
            return sets.get((str((out_dir / r["match"]).resolve()), int(r["tick"]), int(r["player"])))
    for r in rows:
        pl = lookup(r)
        if pl is None:
            raise PoolError(f"{r['id']}: no placement set for this decision; a v2 row needs one")
        r["state"]["placement"] = pl
        try:
            items_mod.check_placement(r["id"], r["state"])
            items_mod.item_ruleset(r)
        except ValueError as e:
            raise PoolError(str(e)) from None
    return stats


def build(paths: list[Path], out_dir: Path, per_match: int = 40, n: int = 0, seed: int = 0,
          eval_range: tuple[int, int] | None = None, ruleset: str | None = None, placements: dict | None = None,
          godot: str | None = None, game_dir: str | None = None, procs: int = 2, min_tick: int = 0) -> dict:
    """placements, godot, game_dir, procs: ruleset v2 only (attach_placements). min_tick: decisions before this tick
    are left out (early states repeat across games and carry little signal)."""
    eval_range = eval_range or eval_seed_range()
    files = sorted({q for p in paths for q in iter_trace_files([p])})
    rng = random.Random(seed)
    (out_dir / "sources").mkdir(parents=True, exist_ok=True)
    rows, skipped, seen_rs, shas = [], Counter(), set(), Counter()
    games: dict[str, tuple[Path, dict]] = {}
    for f in files:
        start, decs, end = read_trace(f)
        if start is None:
            skipped["no_match_start"] += 1
            continue
        if end is None:
            skipped["unfinished"] += 1
            continue
        rs = trace_ruleset(start)
        if ruleset and rs != ruleset:
            skipped["other_ruleset"] += 1
            continue
        if has_omniscient_seat(start):
            skipped["omniscient_seat"] += 1   # spec-v2 §10: unfogged seats are never training data
            continue
        check_source(start, f, eval_range)
        seen_rs.add(rs)
        if len(seen_rs) > 1:
            raise PoolError(f"{f}: the traces mix rulesets {sorted(seen_rs)}; a pool never mixes them: pass --ruleset")
        cfg = dict(start.get("config", {}))
        if rs != "v1":
            cfg.setdefault("ruleset", rs)   # the branch server re-runs the config: it must name its ruleset
        mid = start.get("match_id") or cfg.get("match_id") or trace_stem(f)
        cps = read_checkpoints(find_replay(f, mid, cfg))
        if not cps:
            skipped["no_checkpoints"] += 1    # restorable, but nothing would catch a code mismatch
        sha = str(start.get("git_sha", ""))
        src = {"v": 1, "match_id": mid, "seed": int(start.get("seed", 0)), "ruleset": rs, "config": cfg,
               "checkpoints": cps, "git_sha": sha, "winner": end.get("winner"), "ticks": end.get("ticks"),
               "map": start.get("map_name") or cfg.get("map", ""), "trace": str(f)}
        src_rel = f"sources/{mid}.source.json"
        mine = []
        for d in decs:
            pm = d.get("prompt_meta") or {}
            if not pm.get("teacher"):
                continue
            if int(d.get("tick", 0)) < min_tick:
                skipped["before_min_tick"] += 1
                continue
            it = items_mod.item_from_decision(start, d)
            if not it:
                continue
            p = it["player"]
            ctl = cfg.get("players", [{}, {}])[p].get("controller", {})
            octl = cfg.get("players", [{}, {}])[1 - p].get("controller", {})
            it.update({"match": src_rel, "match_ticks": end.get("ticks"), "match_winner": end.get("winner"),
                       "won": end.get("winner") == p, "git_sha": sha, "ruleset": rs, "map": src["map"],
                       "level": ctl.get("level", ""), "opponent_level": octl.get("level", ""),
                       "variant": ctl.get("variant", ""), "opponent_variant": octl.get("variant", "")})
            mine.append(it)
        if not mine:
            skipped["no_teacher_decisions"] += 1
            continue
        (out_dir / src_rel).write_text(json.dumps(src, separators=(",", ":")) + "\n")
        shas[sha] += 1
        games[src_rel] = (f, start)
        rows += phase_sample(mine, per_match, rng) if per_match > 0 else mine
    if n > 0:
        rows = phase_sample(rows, n, rng)
    rows.sort(key=lambda r: (r["match"], r["tick"], r["player"]))
    pl_stats = None
    if "v2" in seen_rs and rows:
        pl_stats = attach_placements(rows, out_dir, games, placements, godot, game_dir, procs)
    items_mod.write_jsonl(out_dir / "pool.jsonl", rows)
    summary = {"rows": len(rows), "games": len({r["match_id"] for r in rows}), "skipped": dict(skipped),
               "ruleset": next(iter(seen_rs)) if len(seen_rs) == 1 else None,
               "git_sha": dict(shas),
               "phases": dict(Counter(r["phase"] for r in rows)), "factions": dict(Counter(r["faction"] for r in rows)),
               "maps": dict(Counter(r.get("map", "") for r in rows)),
               "wait_only": sum(1 for r in rows if r["reference_intent"] == ["wait"]),
               "seeds": [min((r["seed"] for r in rows), default=None), max((r["seed"] for r in rows), default=None)],
               "out_dir": str(out_dir)}
    if pl_stats is not None:
        summary["placements"] = pl_stats
    (out_dir / "pool_summary.json").write_text(json.dumps(summary, indent=1) + "\n")
    return summary


def verify(out_dir: Path, n: int, procs: int = 2, seed: int = 0, pool=None) -> dict:
    """Restore one row of each of n random sources in the real branch server (baseline, horizon 1): every hash
    checkpoint up to the row's tick must match, i.e. this checkout's game plays the pool's games identically."""
    from concurrent.futures import ThreadPoolExecutor

    import branch_client as bc
    rows = [json.loads(x) for x in (out_dir / "pool.jsonl").read_text().splitlines() if x.strip()]
    by_match: dict = defaultdict(list)
    for r in rows:
        by_match[r["match"]].append(r)
    rng = random.Random(seed)
    picks = [max(by_match[m], key=lambda r: r["tick"]) for m in rng.sample(sorted(by_match), min(n, len(by_match)))]
    own = pool is None
    pool = pool or bc.BranchPool(procs)
    try:
        def one(r):
            resp = pool.request({"match": bc.resolve_match(r, out_dir), "tick": r["tick"], "player": r["player"],
                                 "baseline": True, "horizon": 1, "restore": "replay"}, timeout_s=600)
            return r["id"], resp
        with ThreadPoolExecutor(max(1, procs)) as ex:
            got = list(ex.map(one, picks))
    finally:
        if own:
            pool.close()
    errors = {i: resp["error"] for i, resp in got if "error" in resp}
    out = {"verified_sources": len(got) - len(errors), "checked": len(got), "errors": errors,
           "checkpoints_verified": sum(len(resp.get("verified_ticks", [])) for _, resp in got)}
    if errors:
        raise PoolError(f"pool {out_dir}: {len(errors)} of {len(got)} sources do not restore on this game: "
                        f"{json.dumps(errors)[:2000]}")
    return out


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+", help="trace files or directories (searched recursively for *.jsonl, *.jsonl.gz)")
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--per-match", type=int, default=40, help="decisions sampled per game, phase-stratified (0 = all)")
    ap.add_argument("--n", type=int, default=0, help="total rows, phase-stratified over all games (0 = no cap)")
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--min-tick", type=int, default=0, help="leave out decisions before this tick")
    ap.add_argument("--ruleset", choices=("v1", "v2"), default=None,
                    help="keep only this ruleset's games (default: all, which must share one ruleset)")
    ap.add_argument("--verify", type=int, default=0,
                    help="restore one row of N random sources in the real branch server (needs Godot); 0 = skip")
    ap.add_argument("--procs", type=int, default=2,
                    help="Godot processes: --verify branch servers, and v2 placement re-runs")
    ap.add_argument("--placements", nargs="+", default=None,
                    help="v2: precomputed halo_task/placements.py output for these traces (default: re-run in Godot)")
    ap.add_argument("--godot", default=None, help="Godot binary for the v2 placement re-runs (default: GODOT, PATH)")
    ap.add_argument("--game-dir", default=None,
                    help="game/ folder for the v2 placement re-runs (default: this checkout)")
    a = ap.parse_args(argv)
    try:
        pls = items_mod.load_placements(a.placements) if a.placements else None
        s = build([Path(p) for p in a.paths], Path(a.out_dir), a.per_match, a.n, a.seed, ruleset=a.ruleset,
                  placements=pls, godot=a.godot, game_dir=a.game_dir, procs=a.procs, min_tick=a.min_tick)
        if a.verify:
            s["verify"] = verify(Path(a.out_dir), a.verify, a.procs, a.seed)
            (Path(a.out_dir) / "pool_summary.json").write_text(json.dumps(s, indent=1) + "\n")
    except PoolError as e:
        print(json.dumps({"error": str(e)}))
        return 2
    print(json.dumps(s))
    return 0


if __name__ == "__main__":
    sys.exit(main())
