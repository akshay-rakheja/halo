"""CPU checks of the Neon Brass decision environment against the fake reward client (no Godot). Run in the Halo image:

python -m pytest competition/neon_brass/grpo/test_nb_env.py -q
"""

import asyncio
import json

import pytest

from competition.neon_brass.grpo import fake_branch_client
from competition.neon_brass.grpo.nb_env import ITEM_FIELD, SYSTEM_FIELD, NeonBrassDecisionEnvironment, reply_text
from halo.configs.grpo_environmental import EnvironmentConfig
from halo.environments.registry import build_environment, register_environment

STATE = {
    "map": [64, 64],
    "own_start": [8, 8],
    "enemy_start": [56, 56],
    "brass": 200,
    "units": {"7": "worker", "9": "infantry"},
    "idle_workers": [7],
    "buildings": {"1": {"type": "hq", "done": True}},
    "trainable": {"1": ["worker"]},
    "build_types": ["barracks"],
    "build_spots": [[10, 10]],
    "enemies": [],
    "enemy_buildings": [],
    "nodes": [3],
    "threats_near_hq": 0,
}
ITEM = {"id": "m:p0:t100", "state": STATE, "reference_intent": ["train:worker"]}
CONTEXT = {SYSTEM_FIELD: "You command the HACKERS.", ITEM_FIELD: json.dumps(ITEM)}
PROMPT = [{"role": "user", "content": "Tick 100. Your move: PLAN, then tool calls."}]
FAKE = {"reward_client": "competition.neon_brass.grpo.fake_branch_client", "reward_client_path": None}


def fake_env(**kwargs):
    return NeonBrassDecisionEnvironment(**FAKE, **kwargs)


def call(name, args, i=0):
    return {"id": f"call_{i}", "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}


def run(env, action, turn_ctx):
    async def episode():
        ids, _ = await env.reset_async([PROMPT], [CONTEXT])
        return (await env.step_async(ids, [action], [turn_ctx]))[0]

    return asyncio.run(episode())


def test_a_reply_matching_the_reference_scores_full_and_gets_one_tool_message_per_call():
    env = fake_env()
    calls = [call("train", {"building": 1, "unit": "worker", "count": 1}), call("wait", {"ticks": 10}, 1)]
    step = run(env, "PLAN: more workers.", {"tool_calls": calls, "finish_reason": "stop", "token_ids": [1] * 30})
    roles = [m.role for m in step.trajectory.messages]
    assert step.done and not step.truncated
    assert roles == ["system", "user", "assistant", "tool", "tool"]
    assert [m.content for m in step.trajectory.messages[3:]] == ["ok", "ok"]
    assert step.trajectory.messages[0].content == CONTEXT[SYSTEM_FIELD]
    assert step.trajectory.total_reward == pytest.approx(1.0)


def test_an_invalid_call_is_answered_with_its_error_and_lowers_the_reward():
    env = fake_env(invalid_call_penalty=0.1)
    calls = [
        call("train", {"building": 1, "unit": "worker", "count": 1}),
        call("move", {"units": [99], "x": 5, "y": 5}, 1),
    ]
    step = run(env, "PLAN: workers.", {"tool_calls": calls, "finish_reason": "stop"})
    assert step.trajectory.messages[-1].content == "error: unknown_unit"
    assert step.trajectory.total_reward == pytest.approx(0.7 + 0.2 * 0.5 + 0.1 - 0.1)


def test_latency_is_charged_from_sampled_tokens():
    env = fake_env(ms_per_token=10.0)
    calls = [call("train", {"building": 1, "unit": "worker", "count": 1})]
    step = run(env, "PLAN: w.", {"tool_calls": calls, "finish_reason": "stop", "token_ids": [1] * 51})
    assert step.trajectory.info["nb_latency_ticks"] == 11  # ceil(51 * 10 / 50)
    assert step.trajectory.total_reward == pytest.approx(1.0 - 11 * fake_branch_client.LATENCY_PRICE_PER_TICK)


def test_an_engine_cut_turn_ends_truncated_and_ungraded():
    env = fake_env()
    step = run(env, "PLAN: half a", {"finish_reason": "length"})
    assert step.done and step.truncated
    assert step.trajectory.total_reward == 0.0


def test_a_broken_reward_client_marks_the_episode_invalid(monkeypatch):
    env = fake_env()
    monkeypatch.setattr(fake_branch_client, "reward", lambda scored: float("nan"))
    step = run(env, "PLAN: w.", {"tool_calls": [call("wait", {"ticks": 5})], "finish_reason": "stop"})
    assert step.trajectory.info["episode_invalid"] is True


def test_a_row_without_the_context_fields_is_refused():
    env = fake_env()
    with pytest.raises(ValueError, match="context_fields"):
        asyncio.run(env.reset_async([PROMPT], [{}]))


def test_the_yaml_factory_binds_environment_kwargs_and_advertises_the_game_tools():
    register_environment("neon_brass", lambda c: NeonBrassDecisionEnvironment(**c))
    config = EnvironmentConfig(
        environment_type="neon_brass", environment_kwargs={"max_tool_calls_per_turn": 12, **FAKE}
    )
    env = build_environment("neon_brass", config.to_env_config())
    assert env.max_turns == 1 and env.max_tool_calls_per_turn == 12
    assert len(env.get_tools_schema()) == 13
    env.verify_backend()


def test_reply_text_renders_calls_as_the_game_reads_them():
    text = reply_text("PLAN: w.", [call("wait", {"ticks": 5})])
    assert text == 'PLAN: w.\n<tool_call>{"name": "wait", "arguments": {"ticks": 5}}</tool_call>'


def test_kwargs_for_a_client_without_make_client_are_refused():
    env = fake_env(reward_client_kwargs={"port": 1})
    with pytest.raises(TypeError, match="reward_client_kwargs"):
        env.verify_backend()


def test_the_reply_reaches_the_client_as_a_message_with_its_calls(monkeypatch):
    seen = {}
    real = fake_branch_client.score

    def spy(item, reply, latency_ticks):
        seen["reply"] = reply
        return real(item, reply, latency_ticks)

    monkeypatch.setattr(fake_branch_client, "score", spy)
    calls = [call("wait", {"ticks": 5})]
    step = run(fake_env(), "PLAN: w.", {"tool_calls": calls, "finish_reason": "stop"})
    assert seen["reply"] == {"content": "PLAN: w.", "tool_calls": calls}
    assert step.trajectory.info["final_response"] == reply_text("PLAN: w.", calls)
