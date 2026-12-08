"""OpenAI-style tool schemas for the spec §5 action space (+ the §10 `note` tool).

The AI lane builds the in-game copy (game/ai/tools.gd). If it exports a JSON copy at
game/ai/tools.json (a list of {"type":"function","function":{...}}), `load_tools()` prefers it so
exported datasets always match what the model saw. This file is the fallback mirror of §5.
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


# The game's export, then the copy pinned next to the offline eval (used outside this repo, e.g. in
# the Halo submission folder, where game/ does not exist).
DEFAULT_TOOL_FILES = (GAME_DIR / "ai" / "tools.json", Path(__file__).resolve().parent / "halo_task" / "tools.json")


def load_tools(path: str | Path | None = None) -> list[dict]:
    for p in ([Path(path)] if path else DEFAULT_TOOL_FILES):
        if p.exists():
            try:
                tools = json.loads(p.read_text())
                if isinstance(tools, list) and tools:
                    return tools
            except (OSError, json.JSONDecodeError):
                pass
    return FALLBACK_TOOLS
