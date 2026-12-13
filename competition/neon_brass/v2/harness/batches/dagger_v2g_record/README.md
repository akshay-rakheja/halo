# DAgger round v2g: data record (#50)

The v2g split teaches the SFT v2f c360 model what the teachers do in the states the model reaches. Built 2026-12-13.

## 1. Student games

- **Batch:** `harness/batches/dagger_v2g_student.json` (lane aa133f1).
- **Student:** SFT v2f c360 q4_0, with the rules-only prompt, plan, 12 commands and no advisor.
- **Opponents and seeds:** scripted easy, normal and hard on fresh training seeds 941000-941011, both faction orders.
- **Run:** 72 games on Modal L4 at Mac latency. All 72 were OK, with 0 late calls.
- **Results:**

| Opponent | Wins | Mean return |
|----------|------|-------------|
| easy     | 2/24 | 1.50        |
| normal   | 0/24 | 0.92        |
| hard     | 0/24 | 0.64        |

The traces are on the volume at `/games/dagger_v2g_student/` and locally in `traces/dagger_v2g_student/`.

## 2. Takeovers

The takeovers ran through `harness/cloud/modal_takeovers.py` (lane ff3a0ed) on one 64-CPU Modal container, using Godot 4.7.2, in 415 s. See `takeover_result.json` and `takeovers.jsonl`.

- The game code was unchanged between the student games and the takeovers: `git diff aa133f1 ff3a0ed -- game/ harness/dagger/` is empty.
- Every 200 ticks of each student game (first takeover at 600, window 400, tail 300), the game was restored. The teachers in `harness/dagger/teachers_v2.json` then played on.
- The run produced 7,746 branches from 72/72 games.
- `harness/dagger/takeover_rows.py` turned the teacher turns into **33,544 rows**, sha256 `b86de997aaa322dcae13a9277e3934dce032116aeebd62ef0ab91c274404289a`.
  - Rows kept by teacher: w005 14,125, w005r 10,306, w144 5,037, w328 4,076.
  - Rows dropped: 5,888 unjustified wait-only turns, 5,506 duplicates, 1,187 conflict-passive turns, 290 with unlisted ids.
  - 19,980 rally calls were stripped.
  - The identity check had 0 failures.
- The rows are on the volume at `/takeovers/dagger_v2g/rows.jsonl.gz`.

## 3. Split v2g

`build_v2g.sh` built the split. Every step is checked, and the script exits on any failure.

1. **Integrity.** The script checked the rows' sha256 against `takeover_result.json`. It also checked that eval_v2 is `ff26cdee…` and dev_v2 is `ef6a778b…`.
2. **Dedupe against the eval pool and eval_v2.** It ran `harness/halo_task/dedupe.py train --near`, which matches exact prompts and prompts with digits replaced by '#'. This removed **5 rows** (`dedupe_eval.json`).
3. **Dedupe against the dev pool and dev_v2.** This found **0 hits** (`dedupe_dev.json`).
4. **Mix.** `harness/hardbot/mix_v2f.py` combined the rows with split v2f as replay (`mix_stats.json`, `mix.log`):
   - `--primary-tag dagger_v2g --replay-tag v2f_replay --replay-ratio 0.5`
   - `--max-hard-train 13000` kept the 13,000 takeover rows nearest their takeover point, at dt ≤ 183 ticks, and cut 14,558 rows.
   - Wait-only turns were capped at 15%.
   - Val was held out by seed: 941006 and 941011. Two val rows whose prompt is also a train prompt were dropped.
5. **Validation.** `harness/validate_sft.py --rules --ruleset v2 --allow-wait-only` passed with 0 error rows and 0 duplicate rows. There is 1 system prompt, and it is the same as v2f's (sha256 `c2e832be…`). The tools sha256 is `dc641c28…`. See `validate_*.log`.
6. **Final check.** Train and val were checked against all four pools (eval pool, eval_v2, dev pool, dev_v2), exact and near: **0 hits** (`final_dedupe_check.json`).
7. **Token lengths.** The longest row is 7,202 tokens, and no row is over 8,192 (`token_lengths.log`).

The split's files:

| File        | Rows   | Mix                                | sha256 |
|-------------|--------|------------------------------------|--------|
| train.jsonl | 19,500 | 13,000 dagger_v2g + 6,500 v2f replay | `51b36a6b68e3d7e331eeeee278c792fee4e84f601cfd3707a7d6412c0f37dd1c` |
| val.jsonl   | 598    | 400 dagger_v2g + 198 v2f replay      | `10ae82499514204aefc5f3faf4da269930004bee5e85a0bf8471405c3dc2bd19` |

The split is on the volume at `/data/v2g/{train,val}.jsonl`. The upload was downloaded back and its hashes match.

## 4. Training

The SFT v2g config is halo-private `competition/neon_brass/modal/sft-v2g-modal-e2b.yaml` (commit 70f58dfb):

- A LoRA from the merged SFT v2f c360.
- r 32, lr 5e-5, 1 epoch, 32 rows per step, 610 steps.
- Saves at 150, 300, 450, 600 and 610.
- It runs on 8×H100 on Modal as app ap-AUTJ0b6NY0T7kQHichXR1J, and writes to `/outputs/sft-v2g`.

Saves 300, 450 and 610 go through the final-day pick rule (`harness/batches/dev_grpo_v2_ckpt.json` `_doc`):

- 30 dev games on seeds 950010-950014 at Mac latency: `dev_v2g_ckpt` normal and hard, plus `dev_easy_ckpt`.
- Dev items with 3 seeds.

Save 150 was dropped from evaluation before any result, to save credits.

`build_v2g.sh` and `takeovers_v2g.sh` are the exact scripts that ran. Their scratch paths are replaced by `$SCRATCH` and `$LANE`.
