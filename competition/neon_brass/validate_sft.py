#!/usr/bin/env python3
"""Check a Halo SFT JSONL (halo_export / variant_league select / sft_mix output) row by row before training.

    python3 harness/validate_sft.py exports/sft_v3/train.jsonl [--rules] [--max-errors 20]

Every row must be: prompt = [system, user, assistant "PLAN: ...", assistant with 1..MAX tool calls], tools = the game's
tool list, each call a known tool with a dict of arguments that fits its JSON schema (required keys, no unknown keys,
types, enums, ranges), no wait() call (with --allow-wait-only: a
row may be one wait() call alone, the student's "nothing to do now"), and metadata naming a training seed (never a reserved eval seed). With --rules
the prompts must be the rules-only style: one system prompt for every row, a user message that names the side and
holds the state, and no advisor, cheat sheet or per-turn cost line. With --ruleset v2 the tools list must be ruleset
v2's (game/ai/tools_v2.json, 14 tools) and every row's metadata.ruleset must say v2 (rows without it are v1). Also counts
duplicate rows. Exit 1 on any error. Stdlib only.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from common import is_eval_seed  # noqa: E402
from tool_schema import load_tools  # noqa: E402

MAX_CALLS = 12
BANNED_RULES = ("ADVISOR", "CHEAT SHEET", "Your last decision took")
SIDE = re.compile(r"^You play the (HACKERS|CORPORATE SUITS)\. Tick limit \d+\.\n")


def _type_ok(v, spec: dict) -> bool:
    t = spec.get("type")
    if t == "integer":
        ok = isinstance(v, int) and not isinstance(v, bool)
    elif t == "number":
        ok = isinstance(v, (int, float)) and not isinstance(v, bool)
    elif t == "string":
        ok = isinstance(v, str) and len(v) <= int(spec.get("maxLength", 10 ** 9))
    elif t == "boolean":
        ok = isinstance(v, bool)
    elif t == "array":
        ok = isinstance(v, list) and all(_type_ok(x, spec.get("items", {})) for x in v)
    else:
        ok = True
    if ok and "enum" in spec:
        ok = v in spec["enum"]
    if ok and isinstance(v, (int, float)) and not isinstance(v, bool):
        ok = spec.get("minimum", v) <= v <= spec.get("maximum", v)
    return ok


def check_call(c: dict, schemas: dict, allow_wait: bool = False) -> str:
    if c.get("type") != "function" or not isinstance(c.get("function"), dict):
        return "call is not {type: function, function: {...}}"
    name = c["function"].get("name")
    if name not in schemas:
        return f"unknown tool {name!r}"
    if name == "wait" and not allow_wait:
        return "wait() call in a target (league rows strip it)"
    args = c["function"].get("arguments")
    if not isinstance(args, dict):
        return f"{name}: arguments are {type(args).__name__}, not an object"
    params = schemas[name]
    props = params.get("properties", {})
    for k in params.get("required", []):
        if k not in args:
            return f"{name}: missing required {k!r}"
    for k, v in args.items():
        if k not in props:
            return f"{name}: unknown argument {k!r}"
        if not _type_ok(v, props[k]):
            return f"{name}: bad {k}={v!r}"
    return ""


def validate(path: Path, rules: bool, max_errors: int, wait_only: bool = False, ruleset: str = "v1") -> dict:
    tools = load_tools(ruleset=ruleset)
    schemas = {t["function"]["name"]: t["function"]["parameters"] for t in tools}
    tools_hash = hashlib.sha1(json.dumps(tools, sort_keys=True).encode()).hexdigest()
    errors: list[str] = []
    st = Counter()
    systems = Counter()
    seen = Counter()
    calls_per_row = Counter()
    tool_use = Counter()
    sides = Counter()
    max_chars = 0

    def err(n, msg):
        st["error_rows"] += 1
        if len(errors) < max_errors:
            errors.append(f"row {n}: {msg}")

    with open(path, encoding="utf-8") as f:
        for n, line in enumerate(f, 1):
            st["rows"] += 1
            try:
                r = json.loads(line)
            except json.JSONDecodeError as e:
                err(n, f"not JSON ({e})")
                continue
            p = r.get("prompt")
            if not isinstance(p, list) or [m.get("role") for m in p] != ["system", "user", "assistant", "assistant"]:
                err(n, f"roles {[m.get('role') for m in p] if isinstance(p, list) else type(p).__name__}")
                continue
            sysm, user, plan, act = p
            if not isinstance(sysm.get("content"), str) or not sysm["content"]:
                err(n, "empty system prompt")
                continue
            if not isinstance(user.get("content"), str) or "STATE" not in user["content"]:
                err(n, "user message has no STATE")
                continue
            pc = plan.get("content")
            if not (isinstance(pc, str) and pc.startswith("PLAN: ") and 10 <= len(pc) <= 600) or plan.get("tool_calls"):
                err(n, f"bad PLAN message {str(pc)[:80]!r}")
                continue
            tc = act.get("tool_calls")
            if act.get("content") not in ("", None) or not isinstance(tc, list) or not 1 <= len(tc) <= MAX_CALLS:
                err(n, f"bad tool-call message ({len(tc) if isinstance(tc, list) else 'none'} calls)")
                continue
            is_wait = [c.get("function", {}).get("name") == "wait" for c in tc]
            if any(is_wait) and not (wait_only and len(tc) == 1):
                err(n, "wait() mixed with other calls" if wait_only else "wait() call in a target (league rows strip it)")
                continue
            bad = next((m for m in (check_call(c, schemas, wait_only) for c in tc) if m), "")
            if bad:
                err(n, bad)
                continue
            if hashlib.sha1(json.dumps(r.get("tools"), sort_keys=True).encode()).hexdigest() != tools_hash:
                err(n, f"tools list differs from ruleset {ruleset}'s tool file")
                continue
            md = r.get("metadata") or {}
            if str(md.get("ruleset", "v1")) != ruleset:
                err(n, f"metadata ruleset {md.get('ruleset', 'v1')!r}, expected {ruleset!r}")
                continue
            if is_eval_seed(int(md.get("seed", 0))):
                err(n, f"reserved eval seed {md.get('seed')}")
                continue
            if rules:
                u = user["content"]
                m = SIDE.match(u)
                if not m:
                    err(n, f"user message does not open with the side: {u[:60]!r}")
                    continue
                side = "suits" if m.group(1) == "CORPORATE SUITS" else "hackers"
                if md.get("faction") and md["faction"] != side:
                    err(n, f"user says {side}, metadata says {md['faction']}")
                    continue
                hit = next((b for b in BANNED_RULES if b in u or b in sysm["content"]), "")
                if hit:
                    err(n, f"rules prompt contains {hit!r}")
                    continue
                if "Your move: PLAN:" not in u:
                    err(n, "user message does not ask for the PLAN line")
                    continue
                sides[side] += 1
            systems[hashlib.sha1(sysm["content"].encode()).hexdigest()] += 1
            seen[hashlib.sha1((user["content"] + json.dumps(p[2:], sort_keys=True)).encode()).hexdigest()] += 1
            calls_per_row[len(tc)] += 1
            st["wait_only_rows"] += all(is_wait)
            tool_use.update(c["function"]["name"] for c in tc)
            max_chars = max(max_chars, sum(len(m.get("content") or "") for m in p) + len(json.dumps(tc)))
            st["ok"] += 1
    if rules and len(systems) != 1:
        errors.append(f"{len(systems)} distinct system prompts (rules-only rows share one)")
        st["error_rows"] += 1
    return {"file": str(path), "ruleset": ruleset, "rows": st["rows"], "ok": st["ok"], "error_rows": st["error_rows"],
            "distinct_system_prompts": len(systems), "wait_only_rows": st["wait_only_rows"], "duplicate_rows": sum(v - 1 for v in seen.values() if v > 1),
            "sides": dict(sides), "calls_per_row": dict(sorted(calls_per_row.items())),
            "tools": dict(tool_use.most_common()), "max_row_chars": max_chars, "errors": errors}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("files", nargs="+")
    ap.add_argument("--rules", action="store_true", help="also require the rules-only prompt style")
    ap.add_argument("--max-errors", type=int, default=20)
    ap.add_argument("--allow-wait-only", action="store_true", help="accept rows whose only call is one wait()")
    ap.add_argument("--ruleset", choices=("v1", "v2"), default="v1", help="the rows' ruleset (tools list and metadata)")
    a = ap.parse_args(argv)
    bad = 0
    for f in a.files:
        res = validate(Path(f), a.rules, a.max_errors, a.allow_wait_only, a.ruleset)
        print(json.dumps(res, indent=1))
        bad += res["error_rows"]
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
