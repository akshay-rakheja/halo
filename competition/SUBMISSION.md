# Submission

<!-- One page at most. This file says in words what submission.yaml says in fields, so keep the two in step:
update this file in the same commit as the manifest, and state no number here that the manifest does not hold. -->

## Track

- Track: ft-gemma
- Model: google/gemma-4-E2B-it
- Category (optimization tracks): n/a (post-training)
- Reference row (optimization tracks): n/a (post-training)
- Best-use tracks: modal
- Team lead: @akshay-rakheja
- Branch of the public fork that holds the final code: work

## What changed and why

We post-trained Gemma 4 E2B with Halo to play Neon Brass, a deterministic 1v1 real-time strategy game. The model plays it through native tool calls. Each turn it gets a rules-only system prompt, the observable state and 14 tools, and answers with a PLAN line and up to 12 calls. Its own decision time is charged as game time.

Four LoRA SFT stages (`halo launch sft`) chain on merged weights:

1. **v2d:** winning turns from a 20,000-game scripted league.
2. **v2e:** DAgger by takeover. The model plays, the game is restored at the model's own states, and scripted teachers play on from there.
3. **v2f:** imitation of the scripted hard player.
4. **v2g:** a second DAgger round on v2f's games.

We submit SFT v2g step 610. A rule fixed before any result picked it, using 30 games on held-out dev seeds at real latency on an L4. It won 5 of them; the previous pick won 2. A GRPO challenger trained with game-rollout rewards won 4 and lost the pick.

The configs, the launchers, the game, its scripted players and the data builders are in `competition/neon_brass/`. Training data never overlaps the eval: every split was checked against the eval and dev item pools, exact and digit-normalized, with 0 shared prompts.

## Result

**The judged eval.** `eval_v2` has 300 held-out decision states and scores agreement with the scripted reference player: the F1 of intents, from 0 to 1.

| Model | Agreement |
|---|---|
| google/gemma-4-E2B-it | **0.08** |
| SFT v2g c610 | **0.2906** |

- Both scores are the mean of eval seeds 0, 1 and 2 (3 repeats), on one H100.
- Settings: temperature 0.7, max_new_tokens 384, batch 16, bf16. Training seed 42.
- A paired bootstrap over items puts the difference at +0.2106 (95% CI 0.1737 to 0.2482).

| Point | Base | c610 |
|---|---|---|
| Eval seed 0, agreement | 0.0663 | 0.2728 |
| Eval seed 1, agreement | 0.087 | 0.2981 |
| Eval seed 2, agreement | 0.0868 | 0.301 |
| Valid call rate | 0.6816 | 0.9897 |
| Parse rate | 0.7434 | 1.0 |
| Games vs scripted easy: wins / 10, mean return | 0, -1.765 | 2, 4.019 |
| Games vs scripted normal: wins / 10, mean return | 0, -1.956 | 0, 1.915 |
| Games vs scripted hard: wins / 10, mean return | 0, -2.056 | 0, 1.062 |

The games use held-out eval seeds 900000-900004 in both faction orders. The q4_0 GGUF runs in llama.cpp on one L4, at real latency.

## How to reproduce

```bash
python3 competition/neon_brass/halo_task/eval.py --model akshayrakheja/neon-brass-gemma4-e2b-sft-v2g-c610-merged --items hf://akshayrakheja/neon-brass-decision-eval:eval_v2.jsonl --seeds 0 1 2
```

It needs one H100 and takes about 10 minutes. The same command with `--model google/gemma-4-E2B-it` scores the base model.

We ran both commands once more with no Hugging Face token, from a clean export of this branch, on one H100 each in Halo's image. They scored 0.08 and 0.2906 again, seed for seed. The record is in `competition/neon_brass/v2/harness/batches/final_pick_record/repro_check/`.

## What it builds on

- **google/gemma-4-E2B-it**: the base model (Gemma terms).
- **Godot Engine 4.7.2**: the engine the game is built on (MIT).
- **llama.cpp**: GGUF conversion and the inference server for every game (MIT).
- **vLLM**: the rollout server of the GRPO challenger, from Halo's vLLM image (Apache-2.0).
- **DAgger** (Ross, Gordon and Bagnell, AISTATS 2011): the method behind DAgger by takeover.
- **GRPO** (Shao et al., DeepSeekMath, 2024): the method of the GRPO challenger.

Halo trained every stage. The game code, its scripted players, the data builders, the eval and the training data are ours. The game's art and audio credits are in the game repo's ASSETS.md and are not part of this branch.

## Limits

- **Games.** The scripted hard bot is unbeaten, and wins against normal are rare.
- **Two game sets that disagree.** On the dev seeds that made the pick, c610 won 5 and v2f c360 won 2. On the held-out eval seeds, played after the pick, c610 won 2 and v2f c360 won 3. Both gaps are within the noise of 10 games per cell.
- **The metric.** Agreement with one scripted player measures imitation, not strength. The pick chose more wins over higher dev agreement.
- **Hardware.** Game results depend on latency: at laptop speed the same model makes far fewer decisions per game and wins less.
- **GRPO.** Its 600-tick rollout reward barely moved in 50 steps.
- **Regressions.** We ran no general-capability regression eval.

## Platforms and agents

- **Modal** ran the SFT stages v2e to v2g, the GRPO challenger, every game behind the results, the takeovers, the decision evals and the reproduce check. The writeup's "Platforms used" section has the details and the cost.
- **Claude Code** was the coding agent: Opus 5.5 for the main sessions, with Fable 5.2 and Haiku 5.5 subagents. The trajectories, with secrets and email addresses removed, are at https://huggingface.co/datasets/akshayrakheja/neon-brass-halo-trajectories.

## Acknowledgment

<!-- Filled once per participant, after reading the Competition Terms and the README of this branch. -->

- Rules read and accepted by: @akshay-rakheja, 2026-12-08
- Rules read and accepted by: @rhdeck, 2026-12-13
