"""GRPO state pool from the model's OWN games (#50): decisions of an LLM seat, restored by playing that seat back.

    python3 harness/grpo_env/build_pool_pb.py traces/dagger_v2e_student --out-dir DIR [--per-match 20] [--min-tick 600]
        [--procs 8] [--seed 0] [--teacher '{"type": "scripted", "level": "hard"}'] [--godot PATH] [--game-dir DIR]
        [--code-sha SHA]

Why: the scripted-vs-scripted pool (build_pool.py) only holds states the scripted bots reach. The model plays
differently (SFT v2d was pop-capped on ~39% of its turns), so RL on bot states alone never sees the positions the model
actually gets itself into. These rows are those positions.

How a row is made (branch_playback.gd, served by branch_server_pb.gd; the same restore as harness/dagger/takeover_v2.gd):
- The game is restored to the student's decision at tick T by playing the student seat back from its trace (each
  recorded decision's commands and latency, so every command lands on its recorded tick at its recorded cost) while
  the opponent's scripted bot plays live. The replay's hash checkpoints are checked on the way, every playback decision
  must fall on its recorded tick, and the seat must be due at T.
- The row's prompt is the student's own prompt at T (system and user turn exactly as the model saw them; the system
  prompt must be the rules-only v2 prompt the scripted pool records), its state index the student's observation at T.
- Its reference is a fresh scripted teacher's decision at T (default hard, the judged eval's main reference; no
  memory of the game before T), and the branch server's GRPO baseline is that same teacher at the same state.
- Its placement set is computed from the restored sim at T (halo_task/placements.gd's rule), and the restored state is
  checked against the student's observation (brass, own building ids) as placements.py does.
- latency_prompt_tokens: the student's processed prompt tokens at T (llama-server's count), for the env's latency clock.

Pool layout as build_pool.py (pool.jsonl + sources/<match_id>.source.json + pool_summary.json), so make_grpo_rows.py
turns it into rows; a source here is a playback source (config, checkpoints and the student's recorded decisions).
Refuses eval seeds (900000-909999) and dev seeds (950000-959999), unfinished games, and games without checkpoints.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import random
import sys
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "halo_task"))
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE))
import branch_client as bc  # noqa: E402
import build_pool as bp  # noqa: E402
import items as items_mod  # noqa: E402
import placements as placements_mod  # noqa: E402
from common import eval_seed_range  # noqa: E402

DEV_SEEDS = (950000, 959999)
DEFAULT_TEACHER = {"type": "scripted", "level": "hard"}
# The prompt options of the scripted pool's recordings (hardbot_v2f record_prompt), which the student's LLM seat matches
PROMPT_OPTS = {"native_tools": True, "plan": True, "max_commands": 12, "rules": True, "advisor": False, "ruleset": "v2"}


def _open(path: Path):
    return gzip.open(path, "rt", encoding="utf-8") if str(path).endswith(".gz") else open(path, encoding="utf-8")


def llm_seat(start: dict) -> int | None:
    seats = [i for i, p in enumerate((start.get("config") or {}).get("players", []))
             if (p.get("controller") or {}).get("type", "scripted") != "scripted"]
    return seats[0] if len(seats) == 1 else None


def check_student_seat(start: dict, seat: int) -> None:
    c = start["config"]["players"][seat]["controller"]
    want = {"prompt": "rules", "plan": True, "max_commands": 12, "advisor": False}
    bad = {k: c.get(k) for k, v in want.items() if c.get(k) != v}
    if bad:
        raise bp.PoolError(f"{start.get('match_id')}: the student seat is not the rules-only v2 seat ({bad})")


def playback_source(start: dict, decs: list[dict], end: dict, seat: int, trace: Path, teacher: dict) -> dict:
    cfg = {k: v for k, v in (start.get("config") or {}).items() if k not in ("trace_path", "replay_path")}
    cfg.setdefault("ruleset", start.get("ruleset", "v1"))
    mid = start.get("match_id") or cfg.get("match_id")
    cps = bp.read_checkpoints(bp.find_replay(trace, mid, start.get("config") or {}))
    if not cps:
        raise bp.PoolError(f"{mid}: no replay checkpoints; a playback restore must be checked against them")
    recs = []
    for d in decs:
        if int(d.get("player", -1)) != seat:
            continue
        tk = d.get("tokens") or {}
        recs.append({"tick": int(d["tick"]), "commands": d.get("commands", []), "latency_ms": int(d.get("latency_ms", 0)),
                     "tokens": {"reasoning": int(tk.get("reasoning", 0) or 0)}})
    return {"v": 1, "match_id": mid, "seed": int(start.get("seed", 0)), "ruleset": cfg["ruleset"], "config": cfg,
            "checkpoints": cps, "git_sha": str(start.get("git_sha", "")), "winner": end.get("winner"),
            "ticks": end.get("ticks"), "map": start.get("map_name") or cfg.get("map", ""),
            "playback": {"seat": seat, "teacher": teacher, "recs": recs}}


def build(paths: list[Path], out_dir: Path, per_match: int = 20, min_tick: int = 600, seed: int = 0, procs: int = 4,
          teacher: dict | None = None, godot: str | None = None, game_dir: str | None = None,
          oversample: float = 1.6, code_sha: str = "") -> dict:
    """code_sha: the game commit the pool restores on, recorded as every row's and source's git_sha (the trace's own
    value is kept as trace_git_sha); make_grpo_rows.py refuses a pool that names two commits."""
    teacher = dict(teacher or DEFAULT_TEACHER)
    ev = eval_seed_range()
    rng = random.Random(seed)
    files = sorted({q for p in paths for q in bp.iter_trace_files([p])})
    (out_dir / "sources").mkdir(parents=True, exist_ok=True)
    skipped, jobs = Counter(), []
    rules = items_mod.load_rules_v2(Path(game_dir) / "data" if game_dir else None)
    for f in files:
        start, decs, end = bp.read_trace(f)
        if start is None or end is None:
            skipped["unfinished"] += 1
            continue
        s = int(start.get("seed", 0))
        if ev[0] <= s <= ev[1] or DEV_SEEDS[0] <= s <= DEV_SEEDS[1]:
            raise bp.PoolError(f"{f}: seed {s} is an eval or dev seed; it must never enter the training pool")
        if bp.trace_ruleset(start) != "v2":
            skipped["not_v2"] += 1
            continue
        seat = llm_seat(start)
        if seat is None:
            skipped["no_single_llm_seat"] += 1
            continue
        check_student_seat(start, seat)
        src = playback_source(start, decs, end, seat, f, teacher)
        if code_sha:
            src["trace_git_sha"], src["git_sha"] = src["git_sha"], code_sha
        mine = [d for d in decs if int(d.get("player", -1)) == seat and d.get("controller") == "llm"
                and int(d.get("tick", 0)) >= min_tick and d.get("obs")
                and (d.get("prompt_meta") or {}).get("user_prompt") and (d.get("prompt_meta") or {}).get("system_prompt")]
        skipped["before_min_tick"] += sum(1 for d in decs if int(d.get("player", -1)) == seat and int(d.get("tick", 0)) < min_tick)
        if not mine:
            skipped["no_student_decisions"] += 1
            continue
        rel = f"sources/{src['match_id']}.source.json"
        (out_dir / rel).write_text(json.dumps(src, separators=(",", ":")) + "\n")
        # candidates: phase-stratified, more than per_match (a teacher answer with nothing to do is no row)
        by = defaultdict(list)
        for d in mine:
            by[items_mod.phase(int(d["tick"]))].append(d)
        for v in by.values():
            rng.shuffle(v)
        cand, want = [], int(per_match * oversample) if per_match > 0 else len(mine)
        while len(cand) < want and any(by.values()):
            for k in sorted(by):
                if by[k] and len(cand) < want:
                    cand.append(by[k].pop())
        cand.sort(key=lambda d: int(d["tick"]))
        jobs.append((f, start, src, rel, cand))
    pool = bc.BranchPool(max(1, procs), godot=godot, game_dir=game_dir, timeout_s=600,
                         script=bc.PLAYBACK_SERVER_SCRIPT)
    pl_stats = Counter()

    def run(job):
        f, start, src, rel, cand = job
        out = []
        path = str((out_dir / rel).resolve())
        for d in cand:   # increasing ticks: each restore advances from the previous snapshot
            resp = pool.request({"cmd": "state", "match": path, "tick": int(d["tick"]), "player": int(d["player"])},
                                timeout_s=900)
            out.append((d, resp))
        return job, out

    rows, sys_hashes, errors = [], Counter(), []
    try:
        with ThreadPoolExecutor(max(1, procs)) as ex:
            for (f, start, src, rel, cand), got in ex.map(run, jobs):
                mine = []
                for d, resp in got:
                    if "error" in resp:
                        errors.append(f"{src['match_id']} t{d['tick']}: {resp['error']}")
                        continue
                    pl = resp["placement"]
                    why = placements_mod._check(pl, d["obs"])
                    if why:
                        errors.append(f"{src['match_id']} t{d['tick']}: {why}")
                        continue
                    pl_stats["decisions"] += 1
                    pl_stats["checkpoints_verified"] += len(resp.get("verified_ticks") or [])
                    pl_stats["restore_" + str(resp.get("restore", "?"))] += 1
                    placement = {"w": int(pl["w"]), "h": int(pl["h"]), "types": pl["types"],
                                 "masks": {k: placements_mod.pack(v) for k, v in pl["masks"].items()}}
                    t = resp["teacher"]
                    pm = dict(d["prompt_meta"], teacher=True, prompt_opts=dict(PROMPT_OPTS))
                    dd = dict(d, commands=t["commands"], results=t["results"], prompt_meta=pm, controller="scripted")
                    try:
                        it = items_mod.item_from_decision(start, dd, rules, placement)
                    except ValueError as e:
                        errors.append(f"{src['match_id']} t{d['tick']}: {e}")
                        continue
                    if not it:
                        skipped["teacher_reference_empty"] += 1
                        continue
                    sys_hashes[hashlib.sha256(it["messages"][0]["content"].encode()).hexdigest()] += 1
                    seat = int(src["playback"]["seat"])
                    octl = start["config"]["players"][1 - seat].get("controller", {})
                    tk = d.get("tokens") or {}
                    it.update({"match": rel, "match_ticks": src["ticks"], "match_winner": src["winner"],
                               "won": src["winner"] == seat, "git_sha": src["git_sha"],
                               "trace_git_sha": src.get("trace_git_sha", src["git_sha"]), "ruleset": "v2",
                               "map": src["map"], "level": teacher.get("level", ""),
                               "opponent_level": octl.get("level", ""), "variant": teacher.get("variant", ""),
                               "opponent_variant": octl.get("variant", ""), "source_kind": "student_playback",
                               "latency_prompt_tokens": int(tk.get("prompt", 0) or 0),
                               "student": {"commands": d.get("commands", []), "latency_ms": int(d.get("latency_ms", 0)),
                                           "completion_tokens": int(tk.get("completion", 0) or 0)}})
                    mine.append(it)
                rows += bp.phase_sample(mine, per_match, rng) if per_match > 0 else mine
    finally:
        pool.close()
    if errors:
        raise bp.PoolError(f"{len(errors)} playback states failed: {json.dumps(errors[:20])}")
    if len(sys_hashes) > 1:
        raise bp.PoolError(f"the student prompts carry {len(sys_hashes)} system prompts; one per pool")
    rows.sort(key=lambda r: (r["match"], r["tick"], r["player"]))
    items_mod.write_jsonl(out_dir / "pool.jsonl", rows)
    summary = {"rows": len(rows), "games": len({r["match_id"] for r in rows}), "skipped": dict(skipped),
               "kind": "student_playback", "teacher": teacher, "ruleset": "v2", "min_tick": min_tick,
               "per_match": per_match, "system_sha256": next(iter(sys_hashes), ""),
               "git_sha": dict(Counter(r["git_sha"] for r in rows)),
               "phases": dict(Counter(r["phase"] for r in rows)), "factions": dict(Counter(r["faction"] for r in rows)),
               "maps": dict(Counter(r.get("map", "") for r in rows)),
               "wait_only": sum(1 for r in rows if r["reference_intent"] == ["wait"]),
               "seeds": [min((r["seed"] for r in rows), default=None), max((r["seed"] for r in rows), default=None)],
               "playback_states": dict(pl_stats), "out_dir": str(out_dir)}
    (out_dir / "pool_summary.json").write_text(json.dumps(summary, indent=1) + "\n")
    return summary


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+", help="student trace files or directories (*.jsonl, *.jsonl.gz)")
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--per-match", type=int, default=20)
    ap.add_argument("--min-tick", type=int, default=600)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--procs", type=int, default=4)
    ap.add_argument("--teacher", default=json.dumps(DEFAULT_TEACHER), help="the teacher's controller config (JSON)")
    ap.add_argument("--godot", default=None)
    ap.add_argument("--game-dir", default=None)
    ap.add_argument("--code-sha", default="", help="the game commit the pool restores on (recorded as git_sha)")
    a = ap.parse_args(argv)
    try:
        s = build([Path(p) for p in a.paths], Path(a.out_dir), a.per_match, a.min_tick, a.seed, a.procs,
                  json.loads(a.teacher), a.godot, a.game_dir, code_sha=a.code_sha)
    except bp.PoolError as e:
        print(json.dumps({"error": str(e)}))
        return 2
    print(json.dumps(s))
    return 0


if __name__ == "__main__":
    sys.exit(main())
