"""Score one model reply on one Neon Brass decision item. Stdlib only.

A reply is the model's text plus any tool calls the server already parsed. Its calls are checked
against the tool schema and against the item's state (ids, spots and options that exist right now);
the valid ones are compared with the reference decision by intent (items.intent).

Per item: parsed (at least one call), n_calls, n_valid, plan (a PLAN line), agreement (F1 of the
reply's intent set against the reference's, invalid calls removed first; 0 when nothing parses).
"""
from __future__ import annotations

import json
import re

from items import intent

# Text formats the game itself accepts (game/ai/reasoning.gd): <tool_call>/<function_call> blocks,
# then ```json fences, then bare JSON; trailing commas are tolerated.
TAG_RE = re.compile(r"<(tool_call|function_call)>\s*(.*?)\s*(?:</\1>|$)", re.S)
FENCE_RE = re.compile(r"```[a-zA-Z_]*\s*\n?(.*?)```", re.S)
TRAILING_COMMA_RE = re.compile(r",\s*([}\]])")
ARG_KEYS = ("arguments", "args", "parameters", "input")
PLAN_RE = re.compile(r"(?im)^[ \t>*#\-]*\**plan\**\s*:\s*\**\s*(.+)$")


def _load_args(a):
    if isinstance(a, str):
        try:
            a = json.loads(a) if a.strip() else {}
        except json.JSONDecodeError:
            return None
    return a if isinstance(a, dict) else None


def _json_values(text: str) -> list:
    """Top-level JSON objects/arrays in text, trailing commas tolerated."""
    text = TRAILING_COMMA_RE.sub(r"\1", text)
    out, dec, i = [], json.JSONDecoder(), 0
    while True:
        starts = [j for j in (text.find("{", i), text.find("[", i)) if j >= 0]
        if not starts:
            return out
        i = min(starts)
        try:
            obj, end = dec.raw_decode(text, i)
        except json.JSONDecodeError:
            i += 1
            continue
        out.append(obj)
        i = end


def _as_call(obj) -> tuple | None:
    """(name, args) from {"name", "arguments"|...} or the flat {"tool": name, **args}; None if not a call."""
    if not isinstance(obj, dict):
        return None
    if isinstance(obj.get("function"), dict):
        obj = obj["function"]
    if "tool" in obj:
        return obj["tool"], {k: v for k, v in obj.items() if k != "tool"}
    if "name" in obj:
        return obj["name"], next((obj[k] for k in ARG_KEYS if k in obj), {})
    return None


def _calls_in(values: list) -> list[tuple]:
    out = []
    for v in values:
        for o in (v if isinstance(v, list) else [v]):
            c = _as_call(o)
            if c:
                out.append(c)
    return out


def parse_reply(content: str, tool_calls: list | None = None) -> dict:
    """{"plan", "calls": [{"name", "arguments"}], "bad": n unparsable call blocks}.
    Parsed tool_calls (native, from the server or backend_hf) win; else the game's text formats."""
    content = content or ""
    m = PLAN_RE.search(content)
    plan = m.group(1).strip() if m else ""
    calls, bad = [], 0
    raw = []
    for tc in tool_calls or []:
        fn = tc.get("function", tc)
        raw.append((fn.get("name"), fn.get("arguments", {})))
    if not raw:
        blocks = [m.group(2) for m in TAG_RE.finditer(content)]
        for b in blocks:
            got = _calls_in(_json_values(b))
            raw += got
            bad += 0 if got else 1
        if not blocks:
            fences = FENCE_RE.findall(content)
            raw = _calls_in([v for f in fences for v in _json_values(f)]) or _calls_in(_json_values(content))
    for name, args in raw:
        a = _load_args(args)
        if not isinstance(name, str) or a is None:
            bad += 1
            continue
        calls.append({"name": name, "arguments": a})
    return {"plan": plan, "calls": calls, "bad": bad}


def _int(v):
    if isinstance(v, bool):
        return None
    if isinstance(v, int):
        return v
    if isinstance(v, float) and v.is_integer():
        return int(v)
    return None


def _num(v):
    return float(v) if isinstance(v, (int, float)) and not isinstance(v, bool) else None


def _check_type(v, schema: dict):
    t = schema.get("type")
    if t == "integer":
        x = _int(v)
        if x is None:
            return None
        if "minimum" in schema and x < schema["minimum"] or "maximum" in schema and x > schema["maximum"]:
            return None
        return x
    if t == "number":
        return _num(v)
    if t == "string":
        if not isinstance(v, str) or ("enum" in schema and v not in schema["enum"]):
            return None
        return v
    if t == "array":
        if not isinstance(v, list) or not v:
            return None
        xs = [_check_type(x, schema.get("items", {})) for x in v]
        return None if any(x is None for x in xs) else xs
    return v


def validate(call: dict, state: dict, tools: dict[str, dict]) -> tuple[bool, str, dict]:
    """(ok, error, cmd): schema first (known tool, known args, required args, types), then references
    to the item's state. cmd is {"tool": name, **args}."""
    name, args = call["name"], call["arguments"]
    spec = tools.get(name)
    if spec is None:
        return False, "unknown_tool", {}
    props, req = spec["parameters"].get("properties", {}), spec["parameters"].get("required", [])
    cmd = {"tool": name}
    for k, v in args.items():
        if k not in props:
            return False, f"unknown_arg:{k}", {}
        x = _check_type(v, props[k])
        if x is None:
            return False, f"bad_type:{k}", {}
        cmd[k] = x
    for k in req:
        if k not in cmd:
            return False, f"missing:{k}", {}
    units, blds = state["units"], state["buildings"]
    w, h = state["map"]
    if "x" in cmd and not (0 <= cmd["x"] < w) or "y" in cmd and not (0 <= cmd["y"] < h):
        return False, "off_map", cmd
    if any(str(u) not in units for u in cmd.get("units", [])):
        return False, "unknown_unit", cmd
    if name in ("build", "use_ability") and str(cmd["unit"]) not in units:
        return False, "unknown_unit", cmd
    if name in ("train", "cancel", "set_rally") and str(cmd["building"]) not in blds:
        return False, "unknown_building", cmd
    if name == "attack" and cmd["target"] not in state["enemies"] + state["enemy_buildings"]:
        return False, "unknown_target", cmd
    if name == "gather" and cmd["node"] not in state["nodes"]:
        return False, "unknown_node", cmd
    if name == "gather" and any(units[str(u)] != "worker" for u in cmd["units"]):
        return False, "not_a_worker", cmd
    if name == "train" and cmd["unit"] not in state["trainable"].get(str(cmd["building"]), []):
        return False, "cannot_train_here", cmd
    if name == "build":
        if units[str(cmd["unit"])] != "worker":
            return False, "not_a_worker", cmd
        if cmd["building"] not in state["build_types"]:
            return False, "cannot_build", cmd
        if [cmd["x"], cmd["y"]] not in state["build_spots"]:
            return False, "bad_spot", cmd
    return True, "", cmd


def f1(a: set, b: set) -> float:
    if not a or not b:
        return 0.0
    tp = len(a & b)
    return 0.0 if tp == 0 else 2 * tp / (len(a) + len(b))


def score_item(item: dict, reply: dict, tools: dict[str, dict]) -> dict:
    """reply = {"content": str, "tool_calls": list|None}."""
    p = parse_reply(reply.get("content", ""), reply.get("tool_calls"))
    p["bad"] += int(reply.get("unparsed_native", 0))
    checked = [validate(c, item["state"], tools) for c in p["calls"]]
    valid = [cmd for ok, _, cmd in checked if ok]
    errors = [e for ok, e, _ in checked if not ok]
    n = len(p["calls"]) + p["bad"]
    got = intent(valid, item["state"])
    return {
        "id": item["id"], "parsed": bool(p["calls"]), "n_calls": n, "n_valid": len(valid),
        "errors": errors + ["unparsable"] * p["bad"], "plan": bool(p["plan"]),
        "intent": sorted(got), "agreement": f1(got, set(item["reference_intent"])),
    }


def aggregate(rows: list[dict]) -> dict:
    """Headline: agreement (mean over items). Also valid_call_rate (valid / all calls), clean_rate
    (replies with >= 1 call, all valid), parse_rate, plan_rate."""
    n = max(len(rows), 1)
    calls = sum(r["n_calls"] for r in rows)
    errs: dict[str, int] = {}
    for r in rows:
        for e in r["errors"]:
            k = e.split(":")[0]
            errs[k] = errs.get(k, 0) + 1
    return {
        "items": len(rows),
        "agreement": round(sum(r["agreement"] for r in rows) / n, 4),
        "valid_call_rate": round(sum(r["n_valid"] for r in rows) / max(calls, 1), 4),
        "clean_rate": round(sum(1 for r in rows if r["parsed"] and r["n_valid"] == r["n_calls"]) / n, 4),
        "parse_rate": round(sum(1 for r in rows if r["parsed"]) / n, 4),
        "plan_rate": round(sum(1 for r in rows if r["plan"]) / n, 4),
        "errors": dict(sorted(errs.items(), key=lambda kv: -kv[1])),
    }


def tools_by_name(tools: list[dict]) -> dict[str, dict]:
    return {t["function"]["name"]: t["function"] for t in tools}
