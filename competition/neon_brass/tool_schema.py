"""OpenAI-style tool schemas for the spec §5 action space (+ the §10 `note` tool).

The AI lane builds the in-game copy (game/ai/tools.gd). If it exports a JSON copy at
game/ai/tools.json (a list of {"type":"function","function":{...}}), `load_tools()` prefers it so
exported datasets always match what the model saw. This file is the fallback mirror of §5.

Ruleset v2 (docs/spec-v2.md §8): `load_tools(path, "v2")` reads game/ai/tools_v2.json (the AI lane's export),
else FALLBACK_TOOLS_V2, the mirror of §8 (new `research` tool; v2 building, unit, tech and ability enums).
`tool_enums(ruleset)` lists the enum-typed arguments of whichever schema is loaded. v1 is unchanged.
"""
from __future__ import annotations

import json
from pathlib import Path

from common import GAME_DIR

_IDS = {"type": "array", "items": {"type": "integer"}, "description": "unit ids from the observation"}
_NUM = {"type": "number"}


def _fn(name: str, desc: str, props: dict, required: list[str]) -> dict:
    return {"type": "function", "function": {"name": name, "description": desc, "parameters": {
        "type": "object", "properties": props, "required": required}}}


FALLBACK_TOOLS = [
    _fn("move", "Move units to tile coordinates.", {"units": _IDS, "x": _NUM, "y": _NUM}, ["units", "x", "y"]),
    _fn("attack", "Units chase and attack a target.", {"units": _IDS, "target": {"type": "integer"}}, ["units", "target"]),
    _fn("attack_move", "Move, engaging anything visible en route.", {"units": _IDS, "x": _NUM, "y": _NUM}, ["units", "x", "y"]),
    _fn("stop", "Stop units.", {"units": _IDS}, ["units"]),
    _fn("gather", "Workers gather from a brass node and deposit at the nearest HQ, looping.",
        {"units": _IDS, "node": {"type": "integer"}}, ["units", "node"]),
    _fn("build", "A worker places and constructs a building (top-left tile x,y). Cost charged at placement.",
        {"unit": {"type": "integer"}, "building": {"type": "string", "enum": ["barracks", "factory"]},
         "x": {"type": "integer"}, "y": {"type": "integer"}}, ["unit", "building", "x", "y"]),
    _fn("train", "Queue units at a building (max queue 5).",
        {"building": {"type": "integer"}, "unit": {"type": "string", "enum": ["worker", "infantry", "tank"]},
         "count": {"type": "integer", "default": 1}}, ["building", "unit"]),
    _fn("cancel", "Cancel a queue slot (refund).", {"building": {"type": "integer"}, "index": {"type": "integer"}}, ["building", "index"]),
    _fn("set_rally", "Set a building's rally point (a brass node id makes workers auto-gather).",
        {"building": {"type": "integer"}, "x": _NUM, "y": _NUM, "node": {"type": "integer"}}, ["building", "x", "y"]),
    _fn("use_ability", "Use a unit ability.", {"unit": {"type": "integer"}, "ability": {"type": "string"},
                                              "target": {"type": "integer"}, "x": _NUM, "y": _NUM}, ["unit", "ability"]),
    _fn("group", "Set or recall a control group.", {"op": {"type": "string", "enum": ["set", "recall"]},
                                                    "slot": {"type": "integer", "minimum": 0, "maximum": 9}, "units": _IDS}, ["op", "slot"]),
    _fn("wait", "Do nothing; be called again in N ticks (20 ticks = 1 s).",
        {"ticks": {"type": "integer", "minimum": 1, "maximum": 200}}, ["ticks"]),
    _fn("note", "Leave yourself a short note (<=200 chars) shown in the next prompts.", {"text": {"type": "string"}}, ["text"]),
]


# docs/spec-v2.md §2 and §8 ids.
V2_BUILDINGS = ["barracks", "factory", "depot", "turret", "lab", "sensor"]
V2_UNITS = ["worker", "infantry", "antiarmor", "tank", "siege", "drone"]
V2_TECHS = ["weapons", "armor", "logistics", "mobility", "swarm", "overclock", "fortress", "drone_wing"]
V2_ABILITIES = ["hijack", "jam", "sweep"]


def _v2_tools() -> list[dict]:
    over = {
        "build": _fn("build", "A worker places and constructs a building (top-left tile x,y). Cost charged at placement.",
                     {"unit": {"type": "integer"}, "building": {"type": "string", "enum": V2_BUILDINGS},
                      "x": {"type": "integer"}, "y": {"type": "integer"}}, ["unit", "building", "x", "y"]),
        "train": _fn("train", "Queue units at a building (max queue 5).",
                     {"building": {"type": "integer"}, "unit": {"type": "string", "enum": V2_UNITS},
                      "count": {"type": "integer", "default": 1}}, ["building", "unit"]),
        "cancel": _fn("cancel", "Cancel a queue slot (refund); index 0 on a researching building stops the research.",
                      {"building": {"type": "integer"}, "index": {"type": "integer"}}, ["building", "index"]),
        "use_ability": _fn("use_ability", "Use an ability of a unit or building: target for hijack and jam, x,y for sweep.",
                           {"unit": {"type": "integer"}, "ability": {"type": "string", "enum": V2_ABILITIES},
                            "target": {"type": "integer"}, "x": _NUM, "y": _NUM}, ["unit", "ability"]),
    }
    out = [over.get(t["function"]["name"], t) for t in FALLBACK_TOOLS]
    research = _fn("research", "Start a research at an own, finished, idle building that offers it. Cost charged at start.",
                   {"building": {"type": "integer"}, "tech": {"type": "string", "enum": V2_TECHS}}, ["building", "tech"])
    out.insert(next(i for i, t in enumerate(out) if t["function"]["name"] == "use_ability") + 1, research)
    return out


FALLBACK_TOOLS_V2 = _v2_tools()

# The game's export, then the copy pinned next to the offline eval (used outside this repo, e.g. in
# the Halo submission folder, where game/ does not exist).
DEFAULT_TOOL_FILES = (GAME_DIR / "ai" / "tools.json", Path(__file__).resolve().parent / "halo_task" / "tools.json")
DEFAULT_TOOL_FILES_V2 = (GAME_DIR / "ai" / "tools_v2.json",)


def load_tools(path: str | Path | None = None, ruleset: str = "v1") -> list[dict]:
    if ruleset not in ("v1", "v2"):
        raise ValueError(f"unknown ruleset {ruleset!r}")
    for p in ([Path(path)] if path else DEFAULT_TOOL_FILES if ruleset == "v1" else DEFAULT_TOOL_FILES_V2):
        if p.exists():
            try:
                tools = json.loads(p.read_text())
                if isinstance(tools, list) and tools:
                    return tools
            except (OSError, json.JSONDecodeError):
                pass
    return FALLBACK_TOOLS if ruleset == "v1" else FALLBACK_TOOLS_V2


def tool_names(ruleset: str = "v1", path: str | Path | None = None) -> set[str]:
    return {t["function"]["name"] for t in load_tools(path, ruleset)}


def tool_enums(ruleset: str = "v1", path: str | Path | None = None) -> dict[str, set]:
    """{"tool.arg": allowed values} for every string-enum argument of the ruleset's tool schema."""
    out = {}
    for t in load_tools(path, ruleset):
        fn = t.get("function", {})
        for arg, spec in ((fn.get("parameters") or {}).get("properties") or {}).items():
            if isinstance(spec, dict) and isinstance(spec.get("enum"), list):
                out[f"{fn.get('name')}.{arg}"] = set(spec["enum"])
    return out
