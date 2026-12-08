# Neon Brass environmental GRPO

| Path | What it does |
|---|---|
| `nb_env.py` | `NeonBrassDecisionEnvironment`: one decision per episode. The model writes a PLAN line and native tool calls; each executed call gets one tool message (validated against the decision's state); the episode ends and the reply is graded by the branch service. |
| `../grpo_env/branch_service.py` | The reward: one service per node owns the headless Godot branch servers (`../game/`) and the teacher-baseline cache. `0.2 * format_valid + 0.5 * agreement + 0.3 * sigmoid((D_reply - D_teacher) / 150)`; weights, sigma, horizon and takeover in `environment_kwargs.reward_client_kwargs`. |
| `../grpo_env/branch_client.py` | The Godot process pool, the reply split, `objective()` and `Scorer` (stdlib; synced from the game repo). |
| `fake_branch_client.py` | The reward-client contract without Godot (`score(item, reply, latency_ticks) -> dict`, `reward(scored) -> float`), for the CPU tests. |
| `train_nb_env.py` | Registers `neon_brass` and runs Halo's stock `scripts/training/grpo/environmental.py`. |
| `make_grpo_rows.py` | The game repo's state pool (`build_pool.py` output) to rows `{"prompt": [user], "nb_system", "nb_item"}`, each item carrying its source match inline; refuses eval seeds. Pushed as the private dataset `akshayrakheja/neon-brass-grpo-v1` (12,000 rows, seeds 1100-1199). |
| `env-grpo-nb-e2b.yaml` | The 50-step run: G=8, 16 prompts per step, `max_tool_calls_per_turn: 12`, `rollout_thinking: false`, `scale_rewards: batch`, `drop_degenerate_groups: true`. |
| `test_nb_env.py` | CPU tests, run in the Halo image (the trainer job runs them first): `python -m pytest competition/neon_brass/grpo/test_nb_env.py`. |

## Why a service and not a Godot process per actor

Halo's rollout manager round-robins episodes over the env actors, so the 8 replies of one group land on 8 different
actors. A Godot process per actor would restore each state 8 times (a replay restore, ~2 s on an M4, 2-3x that on the
job's CPUs). The service keeps one pool of Godot processes per node, routes a source match always to the same
process, and dedupes the baseline: a group costs one restore, then clones (measured locally: 20 groups of 8, 20
restores and 140 snapshot hits).

## The game in a job

Nothing is baked into the image. At launch, `verify_backend` (rank 0) starts the service, which downloads Godot 4.7.2
Linux into `/tmp/nb_branch/godot`, runs `godot --headless --path competition/neon_brass/game --import` once and starts
10 Godot processes. Actors that find no service start one themselves (a file lock makes it one per node). The
`rtx-pro-6000` flavor has 23 vCPUs (its cgroup quota; `nproc` reports the host's 192): the trainer, Ray, 16 actors and
10 Godot processes share them.

Cross-platform check (`python3 competition/neon_brass/grpo_env/branch_service.py selftest`, then `probe` on 20 pool
states with teacher / wait / blunder replies): on a Linux x86_64 job the selftest passes 25/25 and every D equals
the M4's (60 of 60).

## Smoke (2 steps, Dec 8)

`akshayrakheja/neon-brass-gemma4-e2b-sft-smoke` merged (`merge_sft_adapter.sh`, 93 s on `cpu-upgrade`), then
`launch_env_grpo_nb.sh` with `MAX_STEPS=2` (jobs `6b183c2f6c8590431151d799` vLLM, `6b183c316c8590431151d7ac` trainer):
the env tests pass in the image (10/10), the service starts, both steps train and save, the vLLM job is cancelled.

| step | reward (std) | format_valid | agreement | game | restore cache hits | invalid / degenerate | step time |
|---|---|---|---|---|---|---|---|
| 1 | 0.444 (0.229) | 0.768 | 0.268 | 0.519 | 0.875 | 0 / 0 | 84 s |
| 2 | 0.473 (0.258) | 0.827 | 0.336 | 0.465 | 0.875 | 0 / 0.0625 | 88 s |

A cache-hit rate of 0.875 is 7 of 8: each group restored its state once. At ~86 s a step, 50 steps take about 75
minutes plus startup and the two evals.

## Launch

```bash
ADAPTER=akshayrakheja/neon-brass-gemma4-e2b-sft-v1 OUT=akshayrakheja/neon-brass-gemma4-e2b-sft-v1-merged \
    bash competition/neon_brass/hf_jobs/merge_sft_adapter.sh
MODEL=akshayrakheja/neon-brass-gemma4-e2b-sft-v1-merged MAX_STEPS=50 bash competition/neon_brass/hf_jobs/launch_env_grpo_nb.sh
```
