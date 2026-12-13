---
license: apache-2.0
tags: [tool-calling, strategy-game, halo-competition]
pretty_name: Neon Brass SFT v1
configs:
- config_name: v1
  data_files: [{split: train, path: v1/train.jsonl}, {split: test, path: v1/val.jsonl}]
- config_name: v2
  data_files: [{split: train, path: v2/train.jsonl}, {split: test, path: v2/val.jsonl}]
- config_name: v3
  data_files: [{split: train, path: v3/train.jsonl}, {split: test, path: v3/val.jsonl}]
- config_name: v2d
  data_files: [{split: train, path: v2d/train.jsonl}, {split: test, path: v2d/val.jsonl}]
- config_name: v2e
  data_files: [{split: train, path: v2e/train.jsonl}, {split: test, path: v2e/val.jsonl}]
- config_name: v2f
  data_files: [{split: train, path: v2f/train.jsonl}, {split: test, path: v2f/val.jsonl}]
- config_name: v2g
  data_files: [{split: train, path: v2g/train.jsonl}, {split: test, path: v2g/val.jsonl}]
- config_name: grpo_v2
  data_files: [{split: train, path: grpo_v2/train.jsonl}]
---
# Neon Brass training data (private until the final submission)

SFT rows for google/gemma-4-E2B-it commanding one side of Neon Brass, a 1v1 real-time strategy game played through tool calls. Made for the White Circle Halo Competition (track ft-gemma) and trained with Halo.

Each row is Halo SFT JSONL: `prompt` holds the system prompt, the game state, then two assistant messages (the PLAN line, then native tool calls), plus `tools` and `metadata`. Train on both assistant messages (`train_on_last_assistant_only: false`).

`v1/`: 40,002 train rows and 857 validation rows (held out by whole game).
- 30,000 rows from a scripted hard teacher (winner seats, training seeds 1100-1199, wait-only turns capped at 15%).
- 5,001 rows from Claude Sonnet 5.5 (via OpenRouter) in games it won: vs the scripted hard bot as Hackers, Sonnet vs Sonnet, and as Suits vs DeepSeek V4 Pro. Each appears twice. Their system prompt is replaced with the one the student sees (native tools).
- Only commands the game accepted are kept. Eval seeds 900000-909999 are never used.

`v2/`: 49,177 train rows and 891 validation rows. The v1 sources without rows that have a PLAN line and no tool call (432 Sonnet rows; SFT v1 learned to skip turns from them), plus 3,345 DAgger rows, each three times: SFT v1 (Q4_0 GGUF, local llama-server) played 40 games vs scripted normal and hard on training seeds 3000-3009, and Claude Sonnet 5.5 (OpenRouter, native tools) answered 3,528 of the positions it reached; 3,441 answers had a PLAN and at least one call valid in that state (\$18.84). `sources/relabel_v1.jsonl` holds them with the student's and teacher's intents.

`v3/`: 44,011 train rows and 1,089 validation rows, rules-only prompt (no advisor, no cheat sheet). Winning turns of scripted league variants (300 variants in 10 styles; 6,000 games over two rounds) against opponents rated >= 1000 (scripted normal = 1000), at most 1,000 rows per variant, Hackers/Suits balanced, duplicates dropped; validation is 12 other games.

`v2d/`: **game ruleset v2** (labs, research, doctrines, expansions, masts, sensors; 14 tools), not ruleset v1 like the splits above. 54,931 train rows and 1,411 validation rows (151 other games). Winning turns of 486 scripted variants (12 archetypes, deciding every 60-150 ticks like the student) from a 20,000-game league at frozen commit e1848e0, against opponents rated at or above the field's median (632.1; scripted normal = 1000). At most 150 rows per variant, Hackers/Suits rows equal, a wait-only turn kept as one wait(20) (16% of rows), targets naming ids the state doesn't list dropped, duplicates dropped. Every row carries the commit, seed, map, variant, archetype, opponent and its rating in `metadata`. Rows are ~6.4k tokens with the tool schemas (max 7.2k): train with `max_length` >= 8192. `report.json` has the distributions; `SHA256SUMS` the file hashes.

**Ruleset v2 lineage (the competition model).** Each stage is a fresh LoRA (r 32) trained with Halo on the merged weights of the stage before it: base google/gemma-4-E2B-it, then `v2d`, then `v2e` (from v2d), then `v2f` (from v2e checkpoint 540), and then `v2g` (SFT) and `grpo_v2` (GRPO), both from v2f checkpoint 360. The four splits below share v2d's row format, its rules-only system prompt and its 14 tool schemas. The v2f, v2g and grpo_v2 builds removed every row whose user prompt matches an item of the decision eval's pools (`akshayrakheja/neon-brass-decision-eval`: eval and dev, exact or with digits replaced by '#'). A final check of every split in this lineage (v2d, v2e, v2f and v2g train+val, and grpo_v2) against all four pools (eval pool, eval_v2, dev pool, dev_v2) found 0 shared prompts. Eval seeds 900000-909999 and dev seeds 950000-959999 are never played for training. Each folder's `SHA256SUMS` has the file hashes and `stats.json` the mix.

`v2e/`: 23,000 train rows and 640 validation rows. DAgger round 1. SFT v2d played 60 games against scripted bots on training seeds 940000-940014. Every few hundred ticks a game was restored, and strong scripted teachers played on from the student's state. Their turns became 15,333 rows: justified waits only, rally calls stripped at the takeover tick, and a passive label dropped where another teacher spends on the same prompt. They are mixed with 7,667 replay rows from v2d. Validation is held out by student seed (940001 and 940010).

`v2f/`: 23,490 train rows and 586 validation rows. Hard-bot imitation. The scripted hard player is the decision eval's reference on most items. These are its turns from 200 games (hard vs normal and hard vs hard, both faction orders) on training seeds 970000-970049: 17,400 rows, plus 6,090 replay rows from v2e. Validation is held out by seed (970024 and 970048).

`v2g/`: 19,500 train rows and 598 validation rows. DAgger round 2, on the v2f checkpoint 360 student. The student played 72 games against scripted easy, normal and hard on training seeds 941000-941011, at the latency of a Mac running the q4_0 GGUF. It won 2/24 against easy and 0/48 against normal and hard. The teachers took over every 200 ticks, giving 7,746 branches and 33,544 rows. The 13,000 rows nearest their takeover point are mixed with 6,500 replay rows from v2f. Validation is held out by seed (941006 and 941011).

`grpo_v2/`: 2,449 GRPO prompts, game states with the rules-only system prompt. 1,252 come from scripted hard-bot games (seeds 970000-970049). 1,197 are positions SFT v2d reached in its own games: the student games of DAgger round 1, seeds 940000-940014. All are at tick ≥ 600, exact duplicates were dropped, and prompts near any eval or dev item were dropped. `manifest.json` records the sources, and `dedupe_report.json` the dropped prompts. GRPO's reward mixes format validity, agreement with the reference teacher, and a short game rollout's score from the restored state.

`smoke/` was an earlier 30k scripted-only set for a pipeline test.
