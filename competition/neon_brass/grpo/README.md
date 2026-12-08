# Neon Brass environmental GRPO

| Path | What it does |
|---|---|
| `nb_env.py` | `NeonBrassDecisionEnvironment`: one decision per episode. The model writes a PLAN line and native tool calls; each executed call gets one tool message (validated against the decision's state); the episode ends and the reply is graded by a reward client. |
| `fake_branch_client.py` | The reward-client contract, `score(item, reply_text, latency_ticks) -> dict` and `reward(scored) -> float`, scored with the offline decision scorer. The real client is the game repo's `harness/grpo_env/branch_client.py` (headless Godot replays the match from the decision with the reply's commands). |
| `train_nb_env.py` | Registers `neon_brass` and runs Halo's stock `scripts/training/grpo/environmental.py`. |
| `make_grpo_rows.py` | Decision items to rows: `{"prompt": [user], "nb_system": ..., "nb_item": <item JSON>}`. Halo hands an environment only the last user turn, so the system prompt and the item travel as `context_fields`. |
| `env-grpo-nb-e2b.yaml` | Draft config: G=8, 16 prompts per step, `max_tool_calls_per_turn: 12`, `rollout_thinking: false`, `scale_rewards: batch`, `drop_degenerate_groups: true`. |
| `test_nb_env.py` | CPU tests, run in the Halo image: `python -m pytest competition/neon_brass/grpo/test_nb_env.py`. |

## The game in a job

The trainer job runs the environment actors, so it needs Godot and the game:

1. Godot 4.7.2 Linux, downloaded in the job command (the Linux editor binary runs `--headless`):
   `curl -fsSL -o /tmp/godot.zip https://github.com/godotengine/godot-builds/releases/download/4.7.2-stable/Godot_v4.7.2-stable_linux.x86_64.zip && unzip -q /tmp/godot.zip -d /tmp/godot && export GODOT=/tmp/godot/Godot_v4.7.2-stable_linux.x86_64`
   (`harness/common.py find_godot` reads `GODOT`).
2. The game repo's `game/` and `harness/` as one `git archive` tarball (68 MB tracked) in the job's overlay, extracted to `/tmp/game`. A bucket mount reads each small file over the network, so a tree of files is slow to copy.
3. `godot --headless --path /tmp/game/game --import` once before training, so the first replay does not import assets inside an episode's deadline.
4. `reward_client_path: /tmp/game/harness/grpo_env` in `environment_kwargs`.

The `rtx-pro-6000` flavor has 23 vCPUs (its cgroup quota; `nproc` reports the host's 192). The trainer, Ray and the actors share them, so `rollout_actor_budget: 16` with `max_concurrent_scores: 1` keeps at most 16 Godot replays at once.
