"""Score one model reply on one Neon Brass decision item. Stdlib only.

A reply is the model's text plus any tool calls the server already parsed. Its calls are checked
against the tool schema and against the item's state (ids, spots and options that exist right now);
the valid ones are compared with the reference decision by intent (items.intent).

Per item: parsed (at least one call), n_calls, n_valid, plan (a PLAN line), agreement (F1 of the
reply's intent set against the reference's, invalid calls removed first; 0 when nothing parses).

Ruleset v2 (an item whose state index says "ruleset": "v2"): the same schema checks against the v2 tool list,
then the v2 state checks (_validate_v2): research must be startable now at that lab (the item's
available.research, updated call by call so a reply cannot start two doctrines or two researches at one lab);
use_ability needs a caster that has the ability ready and the target its ability takes; build accepts an own
unfinished site of that type (resume), or a type buildable now on a tile the game's placement rule accepts in that
state (the item's placement set, computed by the sim: placements.py), not covered by an earlier build of the same
reply and within the type's count limit. Brass is not checked (as in v1). Every value the game data defines
(placement, count limits, doctrines, which buildings fire, who has which ability) comes from the item, built from
that data; only the command interface (what each ability targets, ABILITY_TARGETS_V2) is written here.
"""
from __future__ import annotations

import json
import re

import items as _items
from items import class_size, intent, is_resume, placement_ok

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
    if state.get("ruleset", "v1") == "v2":
        return _validate_v2(name, cmd, state)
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


# What each ability targets. This is the game's command interface, not balance data (sim.gd _check_ability_v2,
# tools.gd validate, docs/spec-v2.md §5 C4): sweep a tile anywhere on the map, jam a visible enemy building that
# fires (which types fire comes from the item: armed_types), hijack a visible enemy worker. Casters and readiness
# come from the item (abilities).
ABILITY_TARGETS_V2 = {"sweep": "tile", "jam": "armed_building", "hijack": "worker"}


def _validate_v2(name: str, cmd: dict, state: dict) -> tuple[bool, str, dict]:
    """State checks of a schema-valid v2 command (see the module doc)."""
    units, blds = state["units"], state["buildings"]
    w, h = state["map"]
    if "x" in cmd and not (0 <= cmd["x"] < w) or "y" in cmd and not (0 <= cmd["y"] < h):
        return False, "off_map", cmd
    if any(str(u) not in units for u in cmd.get("units", [])):
        return False, "unknown_unit", cmd
    if name == "build" and str(cmd["unit"]) not in units:
        return False, "unknown_unit", cmd
    if name in ("train", "cancel", "set_rally", "research") and str(cmd["building"]) not in blds:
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
        return _check_build_v2(cmd, state)
    if name == "research":
        return _check_research_v2(cmd, state)
    if name == "use_ability":
        return _check_ability_v2(cmd, state)
    return True, "", cmd


def _footprint(state: dict, bt: str, x: int, y: int) -> tuple[int, int, int, int]:
    w, h = class_size(state["placement"]["types"][bt])
    return x, y, w, h


def _overlap(a: tuple[int, int, int, int], b: list[int]) -> bool:
    return a[0] < b[0] + b[2] and b[0] < a[0] + a[2] and a[1] < b[1] + b[3] and b[1] < a[1] + a[3]


def _check_build_v2(cmd: dict, state: dict) -> tuple[bool, str, dict]:
    """The sim's v2 build checks bar brass: a worker; a resume of an own unfinished site of that type (one builder
    per site), or a type buildable now (requirement and count limit: build_types, and limits as earlier calls of
    the reply used them) on a tile the placement rule accepts (the item's placement set from the sim) that no
    earlier build of the reply covers. A state without its placement set is refused (ValueError): no listed-spot
    approximation."""
    if not isinstance(state.get("placement"), dict):
        raise ValueError("a v2 state needs its valid build tiles (state.placement, placements.py) to check a build")
    if state["units"][str(cmd["unit"])] != "worker":
        return False, "not_a_worker", cmd
    bt, x, y = cmd["building"], int(cmd["x"]), int(cmd["y"])
    for b in state["buildings"].values():
        if not b["done"] and b["type"] == bt and b.get("tile") == [x, y]:
            # resume: free, without the requirement, limit and placement checks; one builder per site
            if b.get("builder") not in (None, cmd["unit"]):
                return False, "site_busy", cmd
            return True, "", cmd
    if bt not in state["build_types"] or bt not in state["placement"]["types"]:
        return False, "cannot_build", cmd
    if state.get("limits", {}).get(bt, 1) <= 0:
        return False, "limit_reached", cmd
    if not placement_ok(state["placement"], bt, x, y):
        return False, "bad_spot", cmd
    if any(_overlap(_footprint(state, bt, x, y), r) for r in state.get("reply_builds", [])):
        return False, "bad_spot", cmd
    return True, "", cmd


def _commit_build_v2(state: dict, cmd: dict) -> dict:
    """The state after a valid new build: its footprint is taken and its type's limit used, for the reply's later
    calls (the game checks a command against the ones queued before it)."""
    bt, x, y = cmd["building"], int(cmd["x"]), int(cmd["y"])
    if is_resume(state, bt, x, y):
        return state
    st = dict(state)
    st["reply_builds"] = list(state.get("reply_builds", [])) + [list(_footprint(state, bt, x, y))]
    if bt in state.get("limits", {}):
        st["limits"] = dict(state["limits"], **{bt: state["limits"][bt] - 1})
    return st


def _check_research_v2(cmd: dict, state: dict) -> tuple[bool, str, dict]:
    """Valid iff the game lists the tech as startable now at that building (state["research"]); otherwise the
    most specific reason."""
    b, tech = str(cmd["building"]), cmd["tech"]
    if tech in state["research"].get(b, []):
        return True, "", cmd
    e, ts = state["buildings"][b], state["tech"]
    if not e["done"]:
        why = "unfinished"
    elif e.get("researching"):
        why = "busy"
    elif tech in ts["done"]:
        why = "tech_done"
    elif tech in ts["researching"]:
        why = "tech_busy"
    elif tech in state.get("doctrines", []) and ts.get("doctrine"):
        why = "doctrine_taken"
    else:
        why = "cannot_research"   # not a lab, the other faction's tech, or a requirement not met
    return False, why, cmd


def _commit_research_v2(state: dict, cmd: dict) -> dict:
    """The state after a valid research call: that lab is busy, that tech is in progress and, for a doctrine,
    the choice is made (the game refuses the others from then on)."""
    b, tech = str(cmd["building"]), cmd["tech"]
    docs = state.get("doctrines", [])
    doc = tech in docs
    st = dict(state)
    st["research"] = {k: [t for t in v if t != tech and not (doc and t in docs)]
                      for k, v in state["research"].items() if k != b}
    st["buildings"] = dict(state["buildings"])
    st["buildings"][b] = dict(state["buildings"][b], researching=tech)
    ts = state["tech"]
    st["tech"] = dict(ts, researching=list(ts["researching"]) + [tech], doctrine=tech if doc else ts.get("doctrine"))
    return st


def _check_ability_v2(cmd: dict, state: dict) -> tuple[bool, str, dict]:
    caster, ab = str(cmd["unit"]), cmd["ability"]
    if caster not in state["units"] and caster not in state["buildings"]:
        return False, "unknown_unit", cmd
    has = state.get("abilities", {}).get(caster)
    if not has or has["ability"] != ab:
        return False, "no_ability", cmd
    if not has["ready"]:
        return False, "not_ready", cmd
    if ("x" in cmd) != ("y" in cmd):
        return False, "missing:" + ("y" if "x" in cmd else "x"), cmd
    kind = ABILITY_TARGETS_V2.get(ab)
    if kind == "tile" and "x" not in cmd:
        return False, "missing:x", cmd
    if kind in ("worker", "armed_building"):
        if "target" not in cmd:
            return False, "missing:target", cmd
        t = state.get("enemy_types", {}).get(str(cmd["target"]))
        if t is None:
            return False, "unknown_target", cmd
        if (kind == "worker" and t != "worker") or (kind == "armed_building" and t not in state.get("armed_types", [])):
            return False, "bad_target", cmd
    return True, "", cmd


def validate_calls(calls: list[dict], state: dict, tools: dict[str, dict]) -> list[tuple[bool, str, dict]]:
    """validate() for each call of one reply, in order. v2: a valid research or build changes what later calls may
    research or build (the game applies them in order)."""
    if state.get("ruleset", "v1") != "v2":
        return [validate(c, state, tools) for c in calls]
    out = []
    for c in calls:
        r = validate(c, state, tools)
        out.append(r)
        if r[0] and r[2]["tool"] == "research":
            state = _commit_research_v2(state, r[2])
        elif r[0] and r[2]["tool"] == "build":
            state = _commit_build_v2(state, r[2])
    return out


def f1(a: set, b: set) -> float:
    if not a or not b:
        return 0.0
    tp = len(a & b)
    return 0.0 if tp == 0 else 2 * tp / (len(a) + len(b))


def score_item(item: dict, reply: dict, tools: dict[str, dict]) -> dict:
    """reply = {"content": str, "tool_calls": list|None}."""
    p = parse_reply(reply.get("content", ""), reply.get("tool_calls"))
    p["bad"] += int(reply.get("unparsed_native", 0))
    _items.item_ruleset(item)   # refuses a v2 item without its placement set, or one whose index disagrees
    checked = validate_calls(p["calls"], item["state"], tools)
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


TOOL_FILES = {"v1": "tools.json", "v2": "tools_v2.json"}   # v2: the game's tools_v2.json (14 tools, research)


def load_tools(ruleset: str = "v1") -> list[dict]:
    """The tool list a ruleset's prompt offers (OpenAI function format), from the file beside this module."""
    from pathlib import Path
    return json.loads((Path(__file__).resolve().parent / TOOL_FILES[ruleset]).read_text())


def item_ruleset(item: dict) -> str:
    """Routing only (which tool list a row gets, which environment it belongs to): an item's ruleset from its own
    field, else its state's, else its prompt options'; v1 when none says. It checks nothing: score_item checks every
    item with items.item_ruleset, which refuses a v2 item without its placement set."""
    for v in (item.get("ruleset"), (item.get("state") or {}).get("ruleset"),
              (item.get("prompt_opts") or {}).get("ruleset")):
        if v in TOOL_FILES:
            return v
    return "v1"
