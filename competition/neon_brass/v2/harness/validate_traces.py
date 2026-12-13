#!/usr/bin/env python3
"""Validate Neon Brass JSONL traces against spec §11 (and replays against §13).

Usage:
    python3 harness/validate_traces.py traces/dev_smoke            # dirs are searched for *.jsonl
    python3 harness/validate_traces.py run.jsonl --replays recordings/
    python3 harness/validate_traces.py traces/x --strict           # also fail on warnings
Exit code 0 when every file is valid, 1 otherwise. Stdlib only; the schema is hand-coded below.
Ruleset v2 traces (match_start "ruleset", docs/spec-v2.md): the v2 tool set (adds `research`) and, for v2 only,
warnings for command enum values outside the v2 tool schema (tool_schema.tool_enums). end_reason, when present,
must be one of spec-v2 §9's values.
"""
from __future__ import annotations

import argparse
import gzip
import json
import math
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from common import RULESETS, iter_trace_files, trace_ruleset  # noqa: E402

NUM = (int, float)
TOOLS = {"move", "attack", "attack_move", "stop", "gather", "build", "train", "cancel", "set_rally",
         "use_ability", "group", "wait", "note"}
TOOLS_BY_RULESET = {"v1": TOOLS, "v2": TOOLS | {"research"}}
END_REASONS = {"hq", "elimination", "mast", "tick_cap", ""}
_ENUMS: dict[str, dict] = {}


def ruleset_enums(ruleset: str) -> dict:
    """{"tool.arg": allowed values} of the ruleset's tool schema; checked for v2 traces only (v1 output unchanged).
    An unknown ruleset has none (validate_trace reports the ruleset itself as an error)."""
    if ruleset not in RULESETS:
        return {}
    if ruleset not in _ENUMS:
        from tool_schema import tool_enums
        _ENUMS[ruleset] = tool_enums(ruleset)
    return _ENUMS[ruleset]

# field -> allowed python types (required fields)
MATCH_START = {"config": dict, "seed": int, "factions": list, "controllers": list, "git_sha": str, "map": str}
DECISION = {"player": int, "tick": int, "apply_tick": int, "obs": dict, "prompt_meta": dict, "thinking": str,
            "commands": list, "results": list, "latency_ms": int, "cost_ticks": int, "tokens": dict, "reward": dict}
MATCH_END = {"winner": int, "ticks": int, "stats": dict, "returns": list, "wall_ms": int}
OBS_KEYS = ("tick", "you", "resources", "own")


def _isnum(v) -> bool:
    return isinstance(v, NUM) and not isinstance(v, bool) and math.isfinite(v)


def _check_fields(obj: dict, spec: dict, where: str, errs: list) -> None:
    for k, t in spec.items():
        if k not in obj:
            errs.append(f"{where}: missing '{k}'")
        elif t is int and (isinstance(obj[k], bool) or not isinstance(obj[k], int)):
            errs.append(f"{where}: '{k}' must be int, got {type(obj[k]).__name__}")
        elif t is not int and not isinstance(obj[k], t):
            errs.append(f"{where}: '{k}' must be {t.__name__}, got {type(obj[k]).__name__}")


def validate_decision(d: dict, where: str, errs: list, warns: list, match_ticks: int | None = None,
                      ruleset: str = "v1", lean: bool = False) -> None:
    """lean: the match ran with config "trace_lean", so a decision that recorded no prompt (no
    prompt_meta.system_prompt) is written without its observation (game/runner/trace_writer.gd)."""
    tools = TOOLS_BY_RULESET.get(ruleset, TOOLS)
    enums = ruleset_enums(ruleset) if ruleset != "v1" else {}
    pm = d.get("prompt_meta")
    obs_dropped = lean and "obs" not in d and not (isinstance(pm, dict) and "system_prompt" in pm)
    spec = {k: t for k, t in DECISION.items() if k != "obs"} if obs_dropped else DECISION
    _check_fields(d, spec, where, errs)
    if errs and errs[-1].startswith(where + ": missing"):
        return
    if d.get("player") not in (0, 1):
        errs.append(f"{where}: player must be 0 or 1")
    if isinstance(d.get("tick"), int) and isinstance(d.get("apply_tick"), int):
        if d["tick"] < 0:
            errs.append(f"{where}: negative tick")
        if d["apply_tick"] < d["tick"]:
            errs.append(f"{where}: apply_tick {d['apply_tick']} < tick {d['tick']}")
    if isinstance(d.get("cost_ticks"), int) and d["cost_ticks"] < 0:
        errs.append(f"{where}: negative cost_ticks")
    if isinstance(d.get("latency_ms"), int) and d["latency_ms"] < 0:
        errs.append(f"{where}: negative latency_ms")
    cmds, res = d.get("commands", []), d.get("results", [])
    if isinstance(cmds, list) and isinstance(res, list):
        if len(cmds) != len(res):
            errs.append(f"{where}: {len(cmds)} commands but {len(res)} results")
        for i, c in enumerate(cmds):
            if not isinstance(c, dict) or not isinstance(c.get("tool"), str):
                errs.append(f"{where}: commands[{i}] must be an object with a string 'tool'")
            elif c["tool"] not in tools:
                warns.append(f"{where}: commands[{i}] unknown tool '{c['tool']}'" + (f" ({ruleset})" if ruleset != "v1" else ""))
            else:
                for k, v in c.items():
                    allowed = enums.get(f"{c['tool']}.{k}")
                    if allowed is not None and v not in allowed:
                        warns.append(f"{where}: commands[{i}] {c['tool']}.{k} {v!r} not in the {ruleset} schema")
        for i, r in enumerate(res):
            if not isinstance(r, dict) or not isinstance(r.get("ok"), bool):
                errs.append(f"{where}: results[{i}] must be an object with bool 'ok'")
            elif not r["ok"] and not isinstance(r.get("error"), str):
                errs.append(f"{where}: results[{i}] ok=false needs string 'error'")
            elif r.get("error") == "pending":
                errs.append(f"{where}: results[{i}] still pending (never applied/closed)")
    obs = d.get("obs", {})
    if d.get("controller") != "human" and isinstance(obs, dict) and not obs_dropped:
        for k in OBS_KEYS:
            if k not in obs:
                warns.append(f"{where}: obs missing '{k}'")
        if "last_decision" not in obs:
            errs.append(f"{where}: obs.last_decision missing (runner must inject it)")
    rw = d.get("reward", {})
    if isinstance(rw, dict):
        if not _isnum(rw.get("step")):
            errs.append(f"{where}: reward.step must be a finite number")
        if not isinstance(rw.get("shaping"), dict):
            errs.append(f"{where}: reward.shaping must be an object")
        if "terminal" in rw and rw["terminal"] not in (-1, 0, 1, -1.0, 0.0, 1.0):
            errs.append(f"{where}: reward.terminal must be -1, 0 or 1")
    if match_ticks is not None and isinstance(d.get("tick"), int) and d["tick"] > match_ticks:
        errs.append(f"{where}: tick {d['tick']} after match end {match_ticks}")


def validate_trace(path: str | Path) -> tuple[list[str], list[str], dict]:
    """Returns (errors, warnings, info). info: counts per line type, match_id, winner."""
    errs: list[str] = []
    warns: list[str] = []
    info = {"lines": 0, "decisions": 0, "match_id": None, "winner": None}
    rows = []
    with (gzip.open if str(path).endswith(".gz") else open)(path, "rt", encoding="utf-8") as f:   # finished leagues keep .jsonl.gz
        for n, line in enumerate(f, 1):
            if not line.strip():
                continue
            try:
                rows.append((n, json.loads(line)))
            except json.JSONDecodeError as e:
                errs.append(f"{path}:{n}: invalid JSON ({e})")
    info["lines"] = len(rows)
    if not rows:
        errs.append(f"{path}: empty trace")
        return errs, warns, info
    end_ticks = None
    if rows[-1][1].get("type") == "match_end":
        end_ticks = rows[-1][1].get("ticks")
    first = rows[0][1] if isinstance(rows[0][1], dict) else {}
    ruleset = trace_ruleset(first) if first.get("type") == "match_start" else "v1"
    lean = first.get("type") == "match_start" and bool((first.get("config") or {}).get("trace_lean"))
    if ruleset not in RULESETS:
        errs.append(f"{path}:{rows[0][0]}: unknown ruleset {ruleset!r}")
    mid = None
    decisions_per_player = [0, 0]
    sum_rewards = [0.0, 0.0]
    for idx, (n, d) in enumerate(rows):
        where = f"{path}:{n}"
        if not isinstance(d, dict):
            errs.append(f"{where}: line is not an object")
            continue
        if d.get("v") != 1:
            errs.append(f"{where}: v must be 1")
        if not isinstance(d.get("match_id"), str) or not d.get("match_id"):
            errs.append(f"{where}: match_id must be a non-empty string")
        elif mid is None:
            mid = d["match_id"]
        elif d["match_id"] != mid:
            errs.append(f"{where}: match_id changes ({d['match_id']} != {mid})")
        t = d.get("type")
        if idx == 0 and t != "match_start":
            errs.append(f"{where}: first line must be match_start")
        if idx == len(rows) - 1 and t != "match_end":
            errs.append(f"{where}: last line must be match_end (truncated trace?)")
        if t == "match_start":
            if idx != 0:
                errs.append(f"{where}: match_start not on first line")
            _check_fields(d, MATCH_START, where, errs)
            if isinstance(d.get("factions"), list) and len(d["factions"]) != 2:
                errs.append(f"{where}: factions must have 2 entries")
            if isinstance(d.get("controllers"), list) and len(d["controllers"]) != 2:
                errs.append(f"{where}: controllers must have 2 entries")
        elif t == "decision":
            info["decisions"] += 1
            validate_decision(d, where, errs, warns, end_ticks, ruleset, lean)
            if d.get("player") in (0, 1):
                decisions_per_player[d["player"]] += 1
                if isinstance(d.get("reward"), dict) and _isnum(d["reward"].get("step")):
                    sum_rewards[d["player"]] += d["reward"]["step"] + float(d["reward"].get("terminal", 0) or 0)
        elif t == "match_end":
            if idx != len(rows) - 1:
                errs.append(f"{where}: match_end not on last line")
            _check_fields(d, MATCH_END, where, errs)
            if d.get("winner") not in (0, 1, 2):
                errs.append(f"{where}: winner must be 0, 1 or 2")
            if "end_reason" in d and d["end_reason"] not in END_REASONS:
                errs.append(f"{where}: end_reason {d['end_reason']!r} not in {sorted(END_REASONS)}")
            elif "end_reason" not in d and ruleset != "v1":
                warns.append(f"{where}: {ruleset} match_end has no end_reason (sim without win_reason?)")
            rets = d.get("returns")
            if not (isinstance(rets, list) and len(rets) == 2 and all(_isnum(r) for r in rets)):
                errs.append(f"{where}: returns must be [r0, r1] numbers")
            else:
                for p in (0, 1):
                    if decisions_per_player[p] and abs(rets[p] - sum_rewards[p]) > 1e-6 * max(1.0, abs(rets[p])):
                        errs.append(f"{where}: returns[{p}]={rets[p]} != sum of step+terminal rewards {sum_rewards[p]}")
            info["winner"] = d.get("winner")
        else:
            errs.append(f"{where}: unknown line type {t!r}")
    info["match_id"] = mid
    return errs, warns, info


def validate_replay(path: str | Path) -> list[str]:
    errs = []
    try:
        r = json.loads(Path(path).read_text())
    except (OSError, json.JSONDecodeError) as e:
        return [f"{path}: unreadable ({e})"]
    if r.get("v") != 1:
        errs.append(f"{path}: v must be 1")
    for k, t in (("config", dict), ("actions", list), ("final_hash", int), ("ticks", int)):
        if not isinstance(r.get(k), t):
            errs.append(f"{path}: '{k}' must be {t.__name__}")
    last = -1
    for i, a in enumerate(r.get("actions", []) or []):
        if not (isinstance(a, dict) and isinstance(a.get("tick"), int) and a.get("player") in (0, 1) and isinstance(a.get("cmd"), dict)):
            errs.append(f"{path}: actions[{i}] must be {{tick:int, player:0|1, cmd:{{}}}}")
            continue
        if a["tick"] < last:
            errs.append(f"{path}: actions[{i}] out of tick order")
        last = a["tick"]
    return errs


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+", help="trace files or directories")
    ap.add_argument("--replays", nargs="*", default=[], help="replay files/dirs (*.replay.json) to validate too")
    ap.add_argument("--strict", action="store_true", help="treat warnings as errors")
    ap.add_argument("--max-print", type=int, default=20)
    a = ap.parse_args(argv)
    n_files = n_bad = n_dec = 0
    all_errs = []
    for f in iter_trace_files(a.paths):
        if f.name.endswith(".replay.json"):
            continue
        errs, warns, info = validate_trace(f)
        if a.strict:
            errs += warns
        n_files += 1
        n_dec += info["decisions"]
        if errs:
            n_bad += 1
            all_errs += errs
        elif warns:
            print(f"{f}: {len(warns)} warnings, e.g. {warns[0]}", file=sys.stderr)
    for rp in a.replays:
        p = Path(rp)
        files = sorted(p.rglob("*.replay.json")) if p.is_dir() else [p]
        for f in files:
            errs = validate_replay(f)
            n_files += 1
            if errs:
                n_bad += 1
                all_errs += errs
    for e in all_errs[: a.max_print]:
        print(e, file=sys.stderr)
    if len(all_errs) > a.max_print:
        print(f"... {len(all_errs) - a.max_print} more errors", file=sys.stderr)
    print(json.dumps({"files": n_files, "invalid": n_bad, "decisions": n_dec, "errors": len(all_errs)}))
    return 1 if n_bad or n_files == 0 else 0


if __name__ == "__main__":
    sys.exit(main())
