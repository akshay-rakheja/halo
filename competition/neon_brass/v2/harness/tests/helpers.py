"""Synthetic trace builders for unit tests (no Godot needed)."""
from __future__ import annotations

import json
import sys
from pathlib import Path

HARNESS = Path(__file__).resolve().parent.parent
if str(HARNESS) not in sys.path:
    sys.path.insert(0, str(HARNESS))


def decision(player, tick, cost=0, step=0.0, terminal=None, cmds=None, results=None, thinking="", controller="llm"):
    cmds = cmds if cmds is not None else [{"tool": "train", "building": 1, "unit": "worker", "count": 1},
                                          {"tool": "wait", "ticks": 10}]
    results = results if results is not None else [{"ok": True}] * len(cmds)
    rw = {"step": step, "shaping": {"brass": step, "value": 0.0, "think": 0.0}}
    if terminal is not None:
        rw["terminal"] = terminal
        rw["final"] = True
    return {"type": "decision", "player": player, "tick": tick, "apply_tick": tick + cost,
            "obs": {"tick": tick, "you": player, "resources": {"brass": 500}, "own": {"units": []},
                    "last_decision": {"cost_ticks": 0, "cost_ms": 0, "thinking_tokens": 0}},
            "prompt_meta": {"model": "m", "backend": "b", "system_hash": ""}, "thinking": thinking,
            "commands": cmds, "results": results, "latency_ms": cost * 50, "cost_ticks": cost,
            "tokens": {}, "reward": rw, "controller": controller}


def make_trace(winner=0, match_id="m1", n=3):
    """A valid 2-player trace: n decisions per player, step reward 0.1 each, terminal on the last."""
    rows = [{"type": "match_start", "config": {"seed": 7}, "seed": 7, "factions": ["hackers", "suits"],
             "controllers": [{"type": "llm"}, {"type": "scripted"}], "git_sha": "x", "map": "m"}]
    returns = [0.0, 0.0]
    for p in (0, 1):
        for i in range(n):
            last = i == n - 1
            term = None
            if last:
                term = 1.0 if winner == p else (-1.0 if winner in (0, 1) else 0.0)
            rows.append(decision(p, i * 10, cost=2, step=0.1, terminal=term,
                                 controller="llm" if p == 0 else "scripted", thinking=f"p{p} t{i}"))
            returns[p] += 0.1 + (term or 0.0)
    rows.append({"type": "match_end", "winner": winner, "ticks": n * 10 + 5, "stats": {}, "returns": returns, "wall_ms": 5})
    for r in rows:
        r["v"] = 1
        r["match_id"] = match_id
    return rows


def write_rows(path: Path, rows):
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w") as f:
        for r in rows:
            f.write(json.dumps(r) + "\n")
    return path
