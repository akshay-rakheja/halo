"""Neon Brass decision-eval items: build them from held-out game traces, sample fresh ones from a pool.

An item is one decision state of a game played on a reserved eval seed: the exact prompt the student
model gets (system + user), an index of the ids, spots and options that are valid in that state, and
the commands a reference player issued there. Stdlib only.

    python items.py build TRACE_DIR... --out-dir DIR [--n-eval 300] [--seed 0]
    python items.py generate --pool pool.jsonl --exclude eval.jsonl --n 300 --seed 7 --out fresh.jsonl
"""
from __future__ import annotations

import argparse
import json
import random
import sys
from collections import defaultdict
from pathlib import Path

SKIP_TOOLS = ("note", "group")
WAIT_SHARE = 0.15          # at most this share of sampled items has a wait-only reference
PHASE_TICKS = (3000, 9000)  # early < 2:30 <= mid < 7:30 <= late (20 ticks per second)


def own_units(obs: dict) -> list[dict]:
    """Own units one row per unit; groups (spec §9: {type, count, ids, states}) expand per id."""
    out = []
    for u in obs.get("own", {}).get("units", []):
        if "ids" not in u:
            out.append(u)
            continue
        states = [k for k, n in (u.get("states") or {}).items() for _ in range(int(n))]
        for i, uid in enumerate(u["ids"]):
            out.append({"id": int(uid), "type": u.get("type", ""), "state": states[i] if i < len(states) else "unknown"})
    return out


def state_index(obs: dict) -> dict:
    """What a command may reference in this state."""
    own = obs.get("own", {})
    units = own_units(obs)
    buildings = {}
    hq = own.get("hq") or {}
    if hq:
        buildings[str(int(hq["id"]))] = {"type": "hq", "done": True}
    for b in own.get("buildings", []):
        buildings[str(int(b["id"]))] = {"type": b.get("type", ""), "done": bool(b.get("done", True))}
    av = obs.get("available", {})
    spots = [list(map(int, s)) for ss in (av.get("build_spots") or {}).values() for s in ss]
    mp = obs.get("map", {})
    return {
        "map": [int(mp.get("w", 64)), int(mp.get("h", 64))],
        "own_start": mp.get("your_start"), "enemy_start": mp.get("enemy_start"),
        "brass": int(obs.get("resources", {}).get("brass", 0)),
        "units": {str(int(u["id"])): u.get("type", "") for u in units},
        "idle_workers": [int(u["id"]) for u in units if u.get("type") == "worker" and u.get("state") == "idle"],
        "buildings": buildings,
        "trainable": {str(k): list(v) for k, v in (av.get("train") or {}).items()},
        "build_types": list(av.get("build") or []),
        "build_spots": spots,
        "enemies": [int(e["id"]) for e in obs.get("visible_enemies", []) if "id" in e],
        "enemy_buildings": [int(e["id"]) for e in obs.get("known_enemy_buildings", [])],
        "nodes": [int(r["id"]) for r in obs.get("visible_resources", []) if int(r.get("amount", 1)) > 0],
        "threats_near_hq": int(obs.get("summary", {}).get("threats_near_hq", 0)),
    }


def _near_home(state: dict, x: float, y: float) -> bool:
    home, away = state.get("own_start"), state.get("enemy_start")
    if not home or not away:
        return True
    dh = (x - home[0]) ** 2 + (y - home[1]) ** 2
    da = (x - away[0]) ** 2 + (y - away[1]) ** 2
    return dh <= da


def category(cmd: dict, state: dict) -> str | None:
    """Coarse intent of a command, the unit of agreement: gather, train:<unit>, build:<type>,
    army:<engage|move>:<home|away>, workers:<...>, set_rally, cancel, ability:<name>, wait."""
    t = cmd.get("tool", "")
    if t in SKIP_TOOLS:
        return None
    if t == "train":
        return f"train:{cmd.get('unit', '')}"
    if t == "build":
        return f"build:{cmd.get('building', '')}"
    if t == "use_ability":
        return f"ability:{cmd.get('ability', '')}"
    if t in ("attack", "attack_move", "move", "stop"):
        types = {state["units"].get(str(u), "") for u in cmd.get("units", [])}
        who = "workers" if types == {"worker"} else "army"
        if t == "stop":
            return f"{who}:stop"
        if "x" in cmd and "y" in cmd:
            side = "home" if _near_home(state, float(cmd["x"]), float(cmd["y"])) else "away"
        else:
            side = "target"
        return f"{who}:{'move' if t == 'move' else 'engage'}:{side}"
    return t


def intent(cmds: list[dict], state: dict) -> set[str]:
    """Set of categories of a decision; {"wait"} when it issues nothing else."""
    cats = {c for c in (category(x, state) for x in cmds) if c}
    rest = cats - {"wait"}
    return rest if rest else ({"wait"} if "wait" in cats else set())


def without_advisor(messages: list[dict]) -> list[dict]:
    """The prompt as an LLM with advisor off gets it: the user message without its ADVISOR block
    (the game's system prompt does not change with the advisor)."""
    out = [dict(m) for m in messages]
    lines = out[-1]["content"].split("\n")
    keep, skipping = [], False
    for ln in lines:
        if ln.startswith("ADVISOR ("):
            skipping = True
        elif skipping and ln.startswith("Your move:"):
            skipping = False
        if not skipping:
            keep.append(ln)
    out[-1]["content"] = "\n".join(keep)
    return out


def phase(tick: int) -> str:
    return "early" if tick < PHASE_TICKS[0] else ("mid" if tick < PHASE_TICKS[1] else "late")


def _decisions(path: Path):
    start, rows = None, []
    with open(path) as f:
        for line in f:
            if not line.strip():
                continue
            r = json.loads(line)
            if r.get("type") == "match_start":
                start = r
            elif r.get("type") == "decision":
                rows.append(r)
    return start, rows


def item_from_decision(start: dict, d: dict) -> dict | None:
    pm = d.get("prompt_meta") or {}
    if not pm.get("user_prompt") or not pm.get("system_prompt"):
        return None
    state = state_index(d["obs"])
    ok = d.get("results") or [{}] * len(d.get("commands", []))
    ref = [c for c, r in zip(d.get("commands", []), ok) if c.get("tool") not in SKIP_TOOLS and r.get("ok", True)]
    if not ref:
        return None
    return {
        "id": f"{start.get('match_id', '?')}:p{d['player']}:t{d['tick']}",
        "seed": int(start.get("seed", 0)), "match_id": start.get("match_id", ""), "player": int(d["player"]),
        "tick": int(d["tick"]), "phase": phase(int(d["tick"])), "faction": d["obs"].get("faction", ""),
        "messages": [{"role": "system", "content": pm["system_prompt"]}, {"role": "user", "content": pm["user_prompt"]}],
        "prompt_opts": pm.get("prompt_opts", {}),
        "state": state,
        "reference": ref,
        "reference_intent": sorted(intent(ref, state)),
        "reference_source": str(d.get("controller", "")) + (":teacher" if pm.get("teacher") else ""),
    }


def build_pool(paths: list[Path], eval_seeds: tuple[int, int] | None) -> list[dict]:
    files = [q for p in paths for q in ([p] if p.is_file() else sorted(p.rglob("*.jsonl")))]
    pool = []
    for f in files:
        start, decs = _decisions(f)
        if start is None:
            continue
        seed = int(start.get("seed", 0))
        if eval_seeds and not (eval_seeds[0] <= seed <= eval_seeds[1]):
            raise ValueError(f"{f}: seed {seed} is not a reserved eval seed {eval_seeds}; items must come from held-out games")
        for d in decs:
            it = item_from_decision(start, d)
            if it:
                pool.append(it)
    return pool


def sample(pool: list[dict], n: int, seed: int, exclude: set[str] = frozenset()) -> list[dict]:
    """n items drawn round-robin over (phase, main intent) strata; wait-only items capped at WAIT_SHARE."""
    rng = random.Random(seed)
    strata = defaultdict(list)
    for it in pool:
        if it["id"] in exclude:
            continue
        main = sorted(it["reference_intent"])[0] if it["reference_intent"] else "none"
        strata[(it["phase"], main.split(":")[0])].append(it)
    for v in strata.values():
        rng.shuffle(v)
    keys = sorted(strata)
    rng.shuffle(keys)
    out, n_wait, max_wait = [], 0, int(n * WAIT_SHARE)
    while len(out) < n and any(strata[k] for k in keys):
        for k in keys:
            if len(out) >= n:
                break
            while strata[k]:
                it = strata[k].pop()
                if it["reference_intent"] == ["wait"]:
                    if n_wait >= max_wait:
                        continue
                    n_wait += 1
                out.append(it)
                break
    return out


def read_jsonl(path: str | Path) -> list[dict]:
    with open(path) as f:
        return [json.loads(x) for x in f if x.strip()]


def write_jsonl(path: str | Path, rows: list[dict]) -> int:
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False, separators=(",", ":")) + "\n")
    return len(rows)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build", help="traces of held-out games -> pool.jsonl + eval.jsonl")
    b.add_argument("paths", nargs="+")
    b.add_argument("--out-dir", required=True)
    b.add_argument("--n-eval", type=int, default=300)
    b.add_argument("--seed", type=int, default=0)
    b.add_argument("--eval-seeds", default="900000-909999", help="reserved seed range the games must use ('' = any)")
    g = sub.add_parser("generate", help="fresh items from the pool, disjoint from --exclude")
    g.add_argument("--pool", required=True)
    g.add_argument("--exclude", nargs="*", default=[])
    g.add_argument("--n", type=int, default=300)
    g.add_argument("--seed", type=int, required=True)
    g.add_argument("--out", required=True)
    a = ap.parse_args(argv)
    if a.cmd == "build":
        rng = tuple(int(x) for x in a.eval_seeds.split("-")) if a.eval_seeds else None
        pool = build_pool([Path(p) for p in a.paths], rng)
        out = Path(a.out_dir)
        write_jsonl(out / "pool.jsonl", pool)
        n = write_jsonl(out / "eval.jsonl", sample(pool, a.n_eval, a.seed))
        print(json.dumps({"pool": len(pool), "eval": n, "games": len({i["match_id"] for i in pool}), "out_dir": str(out)}))
    else:
        excl = {r["id"] for p in a.exclude for r in read_jsonl(p)}
        rows = sample(read_jsonl(a.pool), a.n, a.seed, excl)
        n = write_jsonl(a.out, rows)
        print(json.dumps({"fresh": n, "excluded": len(excl), "out": a.out}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
