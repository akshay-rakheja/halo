# How the Neon Brass datasets were built

Game data comes from headless Godot 4.7.2 matches (`run_batch.py`, game code in `game/`). Eval seeds 900000-909999 are never used for training.

## SFT v1 (HF dataset `akshayrakheja/neon-brass-sft-v1`, `v1/`; private until the final submission)

1. Scripted teacher games (free): `python3 run_batch.py batches/scripted_teacher_v2.json` (400 games, seeds 1100-1199, both faction orders; the hard bot records the exact prompt an LLM seat gets plus a PLAN line).
2. Claude Sonnet 5.5 games via OpenRouter (`OPENROUTER_API_KEY`): `batches/sonnet_main_hackers.json` (Hackers vs scripted hard, 40 games, 19 won), `batches/sonnet_main_mirror.json` (Sonnet vs Sonnet, 26 games), `batches/sonnet_main_suits_vs_ds.json` (Suits vs DeepSeek V4 Pro on Nebius, 10 games, 10 won). Cost: `python3 cost_report.py <trace dirs>`.
3. Export winner seats to Halo SFT rows (PLAN line, then native tool calls; thinking off):
   `python3 halo_export.py <traces> --format sft --plan-placement split --thinking-style none --winner-only --controller-type scripted|remote_api [--player 0] --out X.jsonl`
   (scripted: the first 200 games of step 1; Sonnet vs DeepSeek: `--player 0`).
4. Mix: `python3 sft_mix.py --source scripted=scripted.jsonl:30000:1 --source sonnet_hackers=...:0:2 --source sonnet_mirror=...:0:2 --source sonnet_suits_vs_ds=...:0:2 --system-from scripted --out-dir v1`
   keeps every action turn, caps wait-only turns at 15%, holds out validation by whole game, repeats Sonnet rows twice and gives them the student's native-tools system prompt. Result: 40,002 train / 857 validation rows.

Training: `hf_jobs/sft-v1-e2b.yaml` via `hf_jobs/launch_sft_smoke.sh` (see the header of the yaml).

## GRPO pool (`akshayrakheja/neon-brass-grpo-v1`)

`grpo_env/build_pool.py` over the step-1 traces; see `grpo/README.md`.
