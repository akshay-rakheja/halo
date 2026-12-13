"""Neon Brass decision environment for Halo's async environmental GRPO.

One episode is one decision of a Neon Brass match: the model reads the game's system prompt and the turn's
observation, writes a PLAN line and its commands as native tool calls, and the episode ends. Each executed call gets
one tool message (validated against the decision's state), and the reply is graded by the branch service
(../grpo_env/branch_service.py): headless Godot restores the match at the decision, applies the reply through the
game's own LLM path, plays on, and the reward is

    w_format * format_valid + w_agreement * agreement + w_game * sigmoid((D_reply - D_teacher) / sigma)

(defaults 0.2 / 0.5 / 0.3, sigma 150, horizon 600, takeover 100; set in ``reward_client_kwargs``). One service per
node owns the Godot processes, so the G replies to one state, spread over actors by the rollout manager's
round-robin, share one restore.

Dataset rows (make_grpo_rows.py writes them from eval-style items):

    {"prompt": [{"role": "user", "content": <observation>}],
     "nb_system": <the game's system prompt>, "nb_item": <the pool item as a JSON string, its source match inline>}

The trainer hands an environment only a list prompt's last user turn (halo/environments/episodes/messages.py
task_prompt), so the system prompt travels as a context field, and the training config names both:
``context_fields: [nb_system, nb_item]``.

The reward client is a module named by import path in ``reward_client`` (``reward_client_path`` goes on
``sys.path`` first; default: ../grpo_env). It exposes ``make_client(**reward_client_kwargs)`` returning an object with
``score(item, reply, latency_ticks) -> dict`` and ``reward(scored) -> float``, or those two functions itself; ``reply``
is the assistant message ``{"content", "tool_calls"}``. The fake client next to this file scores with the offline
decision scorer, so the environment runs without Godot.

Ruleset v2 (the game repo's docs/spec-v2.md; set ``ruleset: v2`` in ``environment_kwargs``): the model gets the v2 tool
list (halo_task/tools_v2.json, the game's game/ai/tools_v2.json: 14 tools, ``research`` new), and the reply's calls are
checked in order by the offline eval's v2 scorer (halo_task/score.py validate_calls): research startable at that lab
now, an ability its caster has ready (sweep: the Suits hq), and a build tile in the row's placement set, the exact
tiles the sim's placement rule accepts in that state (build_pool.py attaches it), listed in the state or not. Every row
must be a v2 row with its placement set: a row of another ruleset, or one without the set, stops the run at reset.
``ruleset: v1`` (the default) is the environment as it was.
"""

from __future__ import annotations

import asyncio
import contextlib
import importlib
import json
import math
import sys
import threading
from pathlib import Path
from typing import Any

from halo.environments.environment_base import AsyncEnvironmentBase
from halo.environments.episodes.episode_keys import (
    COMPLETED_KEY,
    CONTEXT_KEY,
    EPISODE_INVALID_KEY,
    EPISODE_INVALID_REASON_KEY,
)
from halo.environments.episodes.episode_scoring import EpisodeGrade
from halo.environments.episodes.messages import Message, StepOutcome, Trajectory
from halo.inference.response import ENGINE_CUT_FINISH_REASONS
from halo.rewards.samples import CUT_TOOL_CALLS_KEY

_HALO_TASK = Path(__file__).resolve().parent.parent / "halo_task"
if str(_HALO_TASK) not in sys.path:
    sys.path.insert(0, str(_HALO_TASK))

import items as nb_items  # noqa: E402  (halo_task/items.py: item checks)
import score as nb_score  # noqa: E402  (halo_task/score.py: the offline decision scorer)

SYSTEM_FIELD = "nb_system"
ITEM_FIELD = "nb_item"
_SCORED_KEY = "nb_scored"
_REWARD_KEY = "nb_reward"
_GRPO_ENV = Path(__file__).resolve().parent.parent / "grpo_env"
# The in-game latency of the Mac the evals run on (harness/cloud/latency_proxy.py MODELS["mac_2srv_v2d"]):
# latency_ms = a + b * processed prompt tokens + c * completion tokens. The game charges a model seat that time as
# ticks (time_mode fast: ceil(ms / 50)), so its commands apply that many ticks after the decision.
LATENCY_MODELS = {"mac": (83.6, 2.43, 47.5)}
# Processed prompt tokens per character of the user turn: llama-server's prompt cache holds the system prompt and the
# tools, so a turn processes about its user message (0.452 tokens per character over 1,027 decisions of
# traces/dagger_v2e_student, Gemma 4 tokenizer as llama-server counts it; median 827 tokens).
PROMPT_TOKENS_PER_CHAR = 0.452


def reply_text(content: str, tool_calls: list[dict[str, Any]] | None) -> str:
    """The reply as the game reads it: the visible text, then each parsed call as a <tool_call> block
    (game/ai/reasoning.gd accepts that form), so the branch server replays exactly the calls the trainer saw."""
    blocks = []
    for call in tool_calls or []:
        fn = call.get("function", call)
        args = fn.get("arguments", {})
        if isinstance(args, str):
            with contextlib.suppress(json.JSONDecodeError):
                args = json.loads(args) if args.strip() else {}
        blocks.append("<tool_call>" + json.dumps({"name": fn.get("name"), "arguments": args}) + "</tool_call>")
    return "\n".join([content.strip(), *blocks]).strip()


class NeonBrassDecisionEnvironment(AsyncEnvironmentBase):
    """Single-turn: the first turn with content or calls ends the episode; an engine-cut or empty turn ends it
    truncated, ungraded (``max_turns: 1`` leaves no room to retry)."""

    DEFAULT_MAX_TURNS = 1
    DEFAULT_TOOL_SUCCESS_REWARD = 0.0
    DEFAULT_TOOL_ERROR_PENALTY = 0.0
    LENGTH_CUTOFF_NUDGE = "Your reply was cut off. Reply again: one PLAN line, then your commands as tool calls."
    EMPTY_TURN_NUDGE = "Your reply was empty. Reply with one PLAN line, then your commands as tool calls."
    SHAPING_COMPONENTS = ("invalid_calls",)

    def __init__(
        self,
        reward_client: str = "branch_service",
        reward_client_path: str | None = str(_GRPO_ENV),
        reward_client_kwargs: dict[str, Any] | None = None,
        reward_range: list[float] | None = None,
        tools_path: str | None = None,
        max_tool_calls_per_turn: int = 12,
        ms_per_token: float = 0.0,
        ms_per_tick: float = 50.0,
        invalid_call_penalty: float = 0.0,
        max_concurrent_scores: int = 8,
        ruleset: str = "v1",
        latency_model: str = "none",
        latency_coef: list[float] | None = None,
        prompt_tokens_per_char: float = PROMPT_TOKENS_PER_CHAR,
        **kwargs,
    ):
        """``reward_client_kwargs`` go to the client's ``make_client`` (for the branch service: port, procs, work_dir,
        horizon, takeover_ticks, sigma, k, w_format, w_agreement, w_game, score_timeout_s).
        ``reward_range`` [lo, hi] maps the client's reward onto the objective's [0, 1] (clipped). ``ms_per_token``
        prices a reply's sampled tokens as game latency (``latency_ticks = ceil(tokens * ms_per_token / ms_per_tick)``,
        the game's own cost_ticks rule); 0 replays at zero latency. ``invalid_call_penalty`` is charged per call the
        state refuses, under ``reward/invalid_calls``. ``ruleset`` (v1 | v2) picks the tool list when ``tools_path``
        is not given, and every row must carry it.

        ``latency_model: mac`` (the token-coupled clock the in-game evals charge) replaces ``ms_per_token``:
        ``latency_ms = a + b * processed_prompt_tokens + c * completion_tokens`` (``latency_coef`` [a, b, c], default
        LATENCY_MODELS["mac"]), ``latency_ticks = ceil(latency_ms / ms_per_tick)``, and the reply's commands apply that
        many ticks after the decision. processed_prompt_tokens: the item's ``latency_prompt_tokens`` when the row has it
        (a model game's recorded count), else ``prompt_tokens_per_char`` x the user turn's characters. ``none`` (the
        default) keeps ``ms_per_token``."""
        super().__init__(**kwargs)
        if max_tool_calls_per_turn < 1:
            raise ValueError(f"max_tool_calls_per_turn must be >= 1, got {max_tool_calls_per_turn}")
        if latency_model not in ("none", *LATENCY_MODELS):
            raise ValueError(f"latency_model must be 'none' or one of {sorted(LATENCY_MODELS)}, got {latency_model!r}")
        coef = tuple(float(x) for x in (latency_coef or LATENCY_MODELS.get(latency_model, (0.0, 0.0, 0.0))))
        if len(coef) != 3 or min(coef) < 0 or prompt_tokens_per_char < 0:
            raise ValueError(f"latency_coef is [a, b, c] >= 0 and prompt_tokens_per_char >= 0, got {coef}")
        if ruleset not in nb_score.TOOL_FILES:
            raise ValueError(f"ruleset must be one of {sorted(nb_score.TOOL_FILES)}, got {ruleset!r}")
        lo, hi = reward_range or (0.0, 1.0)
        if not hi > lo:
            raise ValueError(f"reward_range must be [lo, hi] with hi > lo, got {reward_range}")
        if min(ms_per_token, invalid_call_penalty) < 0 or ms_per_tick <= 0 or max_concurrent_scores < 1:
            raise ValueError(
                "ms_per_token and invalid_call_penalty are >= 0, ms_per_tick > 0, max_concurrent_scores >= 1"
            )
        self.max_tool_calls_per_turn = max_tool_calls_per_turn
        self.reward_client = reward_client
        self.reward_client_path = reward_client_path
        self.reward_client_kwargs = dict(reward_client_kwargs or {})
        self.reward_range = (float(lo), float(hi))
        self.ms_per_token = ms_per_token
        self.ms_per_tick = ms_per_tick
        self.invalid_call_penalty = invalid_call_penalty
        self.max_concurrent_scores = max_concurrent_scores
        self.ruleset = ruleset
        self.latency_model = latency_model
        self.latency_coef = coef
        self.prompt_tokens_per_char = float(prompt_tokens_per_char)
        self._tools = json.loads(Path(tools_path).read_text()) if tools_path else nb_score.load_tools(ruleset)
        self._tools_by_name = nb_score.tools_by_name(self._tools)
        self._client = None
        self._client_lock = threading.Lock()
        self._score_slots: asyncio.Semaphore | None = None

    # --- Protocol ---

    def get_tools_schema(self) -> list[dict[str, Any]]:
        return self._tools

    def verify_backend(self) -> None:
        self._reward_client()  # a bad import path fails the launch, not every episode
        super().verify_backend()

    def _reset_single(self, prompt, context: dict[str, Any] | None = None) -> Trajectory:
        ctx = context or {}
        system = ctx.get(SYSTEM_FIELD)
        if not system or ITEM_FIELD not in ctx:
            raise ValueError(
                f"a Neon Brass row needs the context fields {SYSTEM_FIELD!r} and {ITEM_FIELD!r}: set "
                f"context_fields: [{SYSTEM_FIELD}, {ITEM_FIELD}] in the training config"
            )
        raw = ctx[ITEM_FIELD]
        item = json.loads(raw) if isinstance(raw, str) else dict(raw or {})
        rs = nb_score.item_ruleset(item)
        if rs != self.ruleset:
            raise ValueError(
                f"row {item.get('id')!r} is a ruleset {rs} row but the environment plays {self.ruleset} (its tools and "
                f"prompt would disagree): set environment_kwargs.ruleset or use the {self.ruleset} dataset"
            )
        if rs == "v2":
            nb_items.item_ruleset(item)   # ValueError: a v2 row without its placement set (no listed-spot fallback)
        return self._init_trajectory(prompt, context, system_prompt=system)

    def _step_single(self, trajectory: Trajectory, action: str, context: dict[str, Any] | None = None) -> StepOutcome:
        """The synchronous path (an eval script's driver): scores on the calling thread."""
        turn = self._open_turn(trajectory, action, context)
        if isinstance(turn, StepOutcome):
            return turn
        return self._close_turn(trajectory, turn, self._score_reply(*turn))

    async def _step_single_async(
        self, trajectory: Trajectory, action: str, context: dict[str, Any] | None = None
    ) -> StepOutcome:
        """The actor's path: the branch replay runs off the event loop, at most ``max_concurrent_scores`` at once."""
        turn = self._open_turn(trajectory, action, context)
        if isinstance(turn, StepOutcome):
            return turn
        async with self._slots():
            result = await asyncio.to_thread(self._score_reply, *turn)
        return self._close_turn(trajectory, turn, result)

    def _open_turn(self, trajectory: Trajectory, action: str, context: dict[str, Any] | None):
        """A cut or empty turn's outcome (ending the episode truncated, ungraded), else the reply to score as
        ``(item, reply_text, latency_ticks)``, with one tool message per executed call appended."""
        ctx = context or {}
        if ctx.get("finish_reason") in ENGINE_CUT_FINISH_REASONS:
            return self._recover_length_cutoff(
                trajectory, in_tool_call=bool(ctx.get(CUT_TOOL_CALLS_KEY)), last_turn=True
            )
        calls = (ctx.get("tool_calls") or [])[: self.max_tool_calls_per_turn]
        if not action.strip() and not calls:
            return self._recover_empty_turn(trajectory, last_turn=True)

        item = self._item(trajectory)
        state = item.get("state") or {}
        # the scorer's own verdicts, call by call in order (v2: a build takes its tiles and a research its lab for
        # the reply's later calls, as the game applies them): the same checks score_item makes
        parsed = [nb_score.parse_reply("", [call])["calls"] for call in calls]
        verdicts = iter(nb_score.validate_calls([p[0] for p in parsed if p], state, self._tools_by_name))
        invalid = 0
        for call, p in zip(calls, parsed):
            ok, why = (False, "arguments are not a JSON object") if not p else next(verdicts)[:2]
            invalid += not ok
            name = call.get("function", {}).get("name") or ""
            trajectory.add_message(Message.tool("ok" if ok else f"error: {why}", call.get("id") or "", name))
        trajectory.info.update({"nb_invalid_calls": invalid, "step_tool_calls": len(calls)})
        tokens = len(ctx.get("token_ids") or [])
        latency_ms = self.latency_ms(item, trajectory, tokens)
        trajectory.info["nb_latency_ms"] = latency_ms
        return item, {"content": action, "tool_calls": calls}, math.ceil(latency_ms / self.ms_per_tick)

    def latency_ms(self, item: dict[str, Any], trajectory: Trajectory, completion_tokens: int) -> float:
        """The reply's game-time cost in ms (see __init__: latency_model)."""
        if self.latency_model == "none":
            return completion_tokens * self.ms_per_token
        a, b, c = self.latency_coef
        prompt = item.get("latency_prompt_tokens")
        if prompt is None:
            text = ""
            for m in trajectory.messages:
                role, content = (m.get("role"), m.get("content")) if isinstance(m, dict) else (
                    getattr(m, "role", None), getattr(m, "content", None))
                if role == "user":
                    text = content if isinstance(content, str) else ""
                    break
            prompt = math.ceil(self.prompt_tokens_per_char * len(text))
        return a + b * float(prompt) + c * float(completion_tokens)

    def _score_reply(
        self, item: dict[str, Any], reply: dict[str, Any], latency_ticks: int
    ) -> tuple[dict, float | None, str | None]:
        """``(scored, reward, error)``; a client failure is returned, not raised, so the episode is marked invalid."""
        try:
            client = self._reward_client()
            scored = client.score(item, reply, latency_ticks)
            reward = float(client.reward(scored))
            if not math.isfinite(reward):
                raise ValueError(f"reward() returned {reward}")
            return scored, reward, None
        except Exception as exc:
            return {}, None, f"reward client: {type(exc).__name__}: {exc}"[:500]

    def _close_turn(self, trajectory: Trajectory, turn: tuple, result: tuple) -> StepOutcome:
        _item, reply, latency_ticks = turn
        scored, reward, error = result
        if error is not None:  # a grader outage leaves the episode out of the group baseline
            trajectory.info[EPISODE_INVALID_KEY] = True
            trajectory.info[EPISODE_INVALID_REASON_KEY] = error
        trajectory.info.update(
            {
                COMPLETED_KEY: True,
                _SCORED_KEY: scored,
                _REWARD_KEY: reward,
                "nb_latency_ticks": latency_ticks,
                "final_response": reply_text(reply["content"], reply["tool_calls"]),
            }
        )
        calls = trajectory.info.pop("step_tool_calls", 0)
        return StepOutcome(
            trajectory=trajectory, reward=0.0, done=True, truncated=False, info={"step_tool_calls": calls}
        )

    def _grade_episode(self, trajectory: Trajectory, context: dict[str, Any] | None = None) -> EpisodeGrade:
        reward = trajectory.info.get(_REWARD_KEY)
        if not trajectory.info.get(COMPLETED_KEY) or reward is None:
            return EpisodeGrade(0.0)
        lo, hi = self.reward_range
        objective = min(1.0, max(0.0, (reward - lo) / (hi - lo)))
        shaping = -self.invalid_call_penalty * trajectory.info.get("nb_invalid_calls", 0)
        return EpisodeGrade(objective, {"invalid_calls": shaping})

    def _final_answer(self, trajectory: Trajectory) -> str | None:
        return trajectory.info.get("final_response") if trajectory.info.get(COMPLETED_KEY) else None

    def rollout_metrics(self, trajectory: Trajectory) -> dict[str, float]:
        metrics = super().rollout_metrics(trajectory)
        scored = trajectory.info.get(_SCORED_KEY) or {}
        for key, value in scored.items():
            if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value):
                metrics[f"outcome/{key}"] = float(value)
        if "restore" in scored:  # a group's first reply restores (advance / replay), the other G-1 should hit the cache
            metrics["outcome/restore_cache_hit"] = float(scored["restore"] == "cache_hit")
        if trajectory.info.get(COMPLETED_KEY):
            metrics["outcome/invalid_calls"] = float(trajectory.info.get("nb_invalid_calls", 0))
            metrics["outcome/latency_ticks"] = float(trajectory.info.get("nb_latency_ticks", 0))
            metrics["outcome/latency_ms"] = float(trajectory.info.get("nb_latency_ms", 0.0))
        return metrics

    # --- Helpers ---

    @staticmethod
    def _item(trajectory: Trajectory) -> dict[str, Any]:
        raw = (trajectory.info.get(CONTEXT_KEY) or {}).get(ITEM_FIELD)
        return json.loads(raw) if isinstance(raw, str) else dict(raw or {})

    def _reward_client(self):
        """Built once per actor (it holds a connection to the node's branch service, started on first use), never
        pickled."""
        with self._client_lock:
            if self._client is None:
                if self.reward_client_path and self.reward_client_path not in sys.path:
                    sys.path.insert(0, self.reward_client_path)
                client = importlib.import_module(self.reward_client)
                if callable(getattr(client, "make_client", None)):
                    client = client.make_client(**self.reward_client_kwargs)
                elif self.reward_client_kwargs:
                    raise TypeError(f"reward client {self.reward_client!r} takes no reward_client_kwargs")
                for name in ("score", "reward"):
                    if not callable(getattr(client, name, None)):
                        raise TypeError(f"reward client {self.reward_client!r} has no callable {name}()")
                self._client = client
            return self._client

    def _slots(self) -> asyncio.Semaphore:
        if self._score_slots is None:
            self._score_slots = asyncio.Semaphore(self.max_concurrent_scores)
        return self._score_slots

    def __getstate__(self):
        state = dict(self.__dict__)
        state.update(_client=None, _client_lock=None, _score_slots=None)
        return state

    def __setstate__(self, state):
        self.__dict__.update(state)
        self._client_lock = threading.Lock()
