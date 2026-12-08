"""A stand-in for the branch service (../grpo_env/branch_service.py), with its contract and no Godot.

score(item, reply, latency_ticks) -> dict scores the reply with the offline decision scorer
(halo_task/score.py: intent agreement with the reference decision, invalid calls removed first);
reward(scored) -> float turns that into one number in [0, 1]. The real client replays the match from the decision
with the reply's commands and scores the outcome; this one lets nb_env run end to end without the game.
"""

from __future__ import annotations

import sys
from pathlib import Path

_HALO_TASK = Path(__file__).resolve().parent.parent / "halo_task"
if str(_HALO_TASK) not in sys.path:
    sys.path.insert(0, str(_HALO_TASK))

import json  # noqa: E402

import score as nb_score  # noqa: E402

_TOOLS = nb_score.tools_by_name(json.loads((_HALO_TASK / "tools.json").read_text()))
# A tick of latency costs this much of the reward, so a faster reply of the same quality scores higher.
LATENCY_PRICE_PER_TICK = 0.005


def score(item: dict, reply, latency_ticks: int) -> dict:
    """``reply`` is the assistant message {"content", "tool_calls"} (or its text)."""
    message = reply if isinstance(reply, dict) else {"content": reply, "tool_calls": None}
    scored = nb_score.score_item(item, message, _TOOLS)
    return {**scored, "latency_ticks": latency_ticks}


def reward(scored: dict) -> float:
    if not scored.get("parsed"):
        return 0.0
    validity = scored["n_valid"] / max(1, scored["n_calls"])
    base = 0.7 * scored["agreement"] + 0.2 * validity + 0.1 * float(bool(scored.get("plan")))
    return max(0.0, base - LATENCY_PRICE_PER_TICK * scored.get("latency_ticks", 0))
