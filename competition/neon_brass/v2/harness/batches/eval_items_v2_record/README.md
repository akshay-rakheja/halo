# Decision-eval items, ruleset v2: build record (2026-12-12, #50)

The held-out items for the ruleset v2 decision eval (`harness/halo_task`, docs/halo.md), built as docs/halo.md and
docs/submission-plan.md (R1, R3, R8) describe. The items and the pool are not in git (traces/ is ignored); this folder
holds what is needed to check them: hashes, counts and the dedupe audits (no prompt text).

## How they were built

All game-side steps ran from the frozen commit e1848e0 (`git archive` of game/ and harness/, so the manifests say
`git_sha: unknown`). `harness/halo_task` is unchanged between e1848e0 and this commit apart from `dedupe.py --near`.

1. `run_batch.py harness/batches/eval_items_v2.json`: 96 scripted games (hard vs normal and hard vs hard, both faction
   orders, eval seeds 900200-900223, map by seed % 3), 96 OK, 0 failed. Every seat records the v2 rules-only prompt
   (as in the v1 items batch), so 25% of the references are the scripted normal player (hard_vs_normal, seat 1).
   The traces were then gzipped in place; `traces_SHA256` holds the sha256 of each uncompressed trace (the gzip round
   trip was checked: 96/96 equal).
2. `placements.py` in 4 shards of 24 games: 122,208 decisions, all 1,234 replay hash checkpoints passed, every game
   had checkpoints, and every restored state matched the trace (`placements_stats.json`).
3. `items.py build --placements ... --min-tick 600`: pool 116,640 items from 96 games (5,568 decisions before tick 600
   left out). `report.json` has the tick bands.
4. `dedupe.py pool --near` against every file the v2 models trained on: sft_v2d_cmed train (54,931) and val (1,411),
   sft_v2e train (23,000) and val (640). 2,536 items dropped, all near matches (the same prompt after every digit run
   becomes `#`: same structure, different tick, brass or counts), 0 exact; 2,464 of them at ticks 600-1199, 72 at
   1200-2999, none from 3000. Clean pool 114,104 items (`dedupe_audit.json`).
5. `items.py generate --pool pool_clean.jsonl --n 300 --seed 0` -> `eval_v2.jsonl`. Redrawn the same way with the
   distinct-prompt sampler ("Distinct-prompt fix" below); the first draw had repeated prompts.
6. `dedupe.py train --near`: 0 of the 79,982 training rows has a prompt in the clean pool (`train_hits.json`).

## Checks on the first eval_v2.jsonl (sha256 d2c40637, superseded)

This revision is superseded by the distinct-prompt redraw ("Distinct-prompt fix" below): it had only 283 distinct
prompts. It is kept locally as `traces/eval_items_v2_build/items/eval_v2_dupes_d2c40637.jsonl`.


- 300 distinct ids from 92 games; seeds 900200-900223 only; first tick 672; every item has its placement set; all v2.
- Overlap with training, checked a second time outside dedupe.py on the user messages of sft_v2e, sft_v2d_cmed and
  sft_v2d_c1000 (train and val): 0 exact, 0 near. Training rows use seeds 60002-940014: none in 900000-909999
  (eval) or 950000+ (dev).
- The system prompt (1 distinct) and the 14-tool schema (`halo_task/tools_v2.json`) are byte-identical to those
  in every row of sft_v2e and sft_v2d_cmed.
- Balance: suits 158 / hackers 142; long_haul 108, district_two 106, canal_cross 86; early 93, mid 105, late 102;
  seat 0 148 / seat 1 152; reference from scripted hard 225, normal 75; wait-only references 35 (cap 45).
- Reference length: at most 5 commands (p50 2). In-game replies of v2e c540 are 161 tokens at p99 and 232 at most,
  so `--max-new-tokens 384` does not cut real replies (R8).
- Pool strata (phase x main intent): 26; the smallest is late/workers with 10 items. A fresh draw
  (`generate --exclude eval_v2.jsonl --seed 7`) gives 300 items, none in eval_v2.jsonl (by id: 33 of them share an
  exact prompt, and 39 a near prompt, with this revision's items; see below).

## Scores on the first eval_v2.jsonl (d2c40637; harness/cloud/modal_eval.py, public Halo image, L40S, transformers backend, 3 seeds, temperature 0.7)

| Model | agreement (std over seeds) | valid_call_rate | clean_rate | parse_rate | plan_rate | s/seed |
|---|---|---|---|---|---|---|
| google/gemma-4-E2B-it (base) | 0.0645 (0.004) | 0.647 | 0.247 | 0.754 | 0.950 | ~307 |
| SFT v2d (merged) | 0.2520 (0.018) | 0.984 | 0.972 | 1.000 | 0.958 | ~242 |
| SFT v2e c540 (merged) | 0.2363 (0.016) | 0.981 | 0.967 | 1.000 | 0.981 | ~239 |

Paired over the 300 items (mean of 3 seeds per item, bootstrap 95% CI): v2d - base +0.188 [+0.154, +0.223];
v2e - base +0.172 [+0.141, +0.204]; v2e - v2d -0.016 [-0.044, +0.012] (77 items better, 80 worse, 143 equal).
Base's most common error is `unknown_node` (176 calls on seed 0); the fine-tuned models have 5-14 call errors per
seed (base 222-265). Per-seed error counts are in the result JSON.

For comparison, the same three on the current judged v1 items (hf://akshayrakheja/neon-brass-decision-eval:eval.jsonl,
v1 prompts with the advisor, 13 tools): base 0.147, v2d 0.320, v2e c540 0.276 agreement.

Results: traces/decision_eval/{v2items_3seeds,v1items_3seeds}/ (JSON), replies on the nb-runs Volume
(/evals/<tag>/) and for v2 also in traces/decision_eval/v2items_3seeds/replies/.

## Distinct-prompt fix (2026-12-12)

The first eval_v2.jsonl (d2c40637) had 300 items but only 283 distinct user prompts (279 once digits are masked):
14 groups of 2-4 items were byte-identical states from different seeds, with identical references. Scripted games on
seeds that share a map replay identically for long stretches, so the pool holds the same state under several ids
(pool_clean.jsonl: 114,104 items, 76,448 distinct prompts, 73,795 near), and `items.py sample()` drew by id.
`generate --exclude` excluded by id only, so the seed-7 fresh draw shared 33 exact (39 near) prompts with the eval file.

Fix (`harness/halo_task/items.py`; `DistinctPromptSampleTest` in `harness/tests/test_halo_task_v2.py`; 196 tests pass):
- `sample()` skips a candidate whose exact key (sha256 of the user message) or near key (the same after every digit
  run becomes `#`) matches an item already drawn. The keys are dedupe.py's `user_text` / `prompt_hash` / `near_hash`,
  imported lazily from the same folder (dedupe.py imports items.py), so the Halo copy works standalone under
  `python3 -I`.
- `generate --exclude` also skips every item whose exact or near key matches an excluded item, and prints
  `skipped_excluded_prompt` and `skipped_repeat_prompt`.
- Strata, shuffles and the wait cap are unchanged: a pool without repeated prompts draws exactly as before.

Redraw: `items.py generate --pool pool_clean.jsonl --n 300 --seed 0` gives eval_v2.jsonl sha256 ff26cdee...dfc69.
It skipped 125 candidates as repeats: 73 in early/workers (80 pool items, 7 distinct prompts), 29 in early/ability,
18 in mid/workers and 5 elsewhere. It keeps 279 of the first revision's items (byte-identical lines) and replaces 21;
every dropped item repeated a kept prompt. early/workers now has 7 items (all its distinct prompts), and the 4 freed
slots went to early/army, early/train, mid/research and late/wait. The kept items' order shifts, because the
round-robin moves on within a stratum that skipped a repeat. The first revision is kept as
`eval_v2_dupes_d2c40637.jsonl` and its fresh draw as `fresh_seed7_dupes_62031f37.jsonl` (traces/, not in git).

Reproduction (`distinct_checks.json`, "reproduction"): items.py at 49f0f81 (pre-fix), run on a light index of
pool_clean.jsonl, gives the first revision and its fresh draw, id for id in order. An independent re-implementation of
the fixed sampler gives the new eval_v2.jsonl and the new fresh draw, id for id in order. The halo-private copy
(git archive, `python3 -I`) reproduces both hashes.

Checks (`distinct_checks.json`, all pass; `distinct_train_hits.json` and `distinct_dev_hits.json` are
`dedupe.py train --near` with the new file as the pool):
- 300 items, 300 distinct ids, 300 distinct exact and 300 distinct near prompts (also with Unicode `\d`), 93 games,
  seeds 900200-900223, all v2 with their placement sets, every line byte-identical to its pool_clean.jsonl line.
- One system prompt; it and `halo_task/tools_v2.json` are identical to those in every row of every training file below.
- Balance: suits 156 / hackers 144; long_haul 114, district_two 107, canal_cross 79; early 91, mid 106, late 103;
  seat 0 147 / seat 1 153; reference from scripted hard 224, normal 76; wait-only 36 (12.0%, cap 45); references at
  most 5 commands (p50 2); first tick 672.
- Training overlap: 0 exact, 0 near (dedupe.py and the independent check) against sft_v2d_cmed, sft_v2d_c1000,
  sft_v2e and sft_v2f, train and val (126,664 rows). Training seeds 60002-970049, none in 900000-909999.
- Dev overlap: 0 exact, 0 near with dev_v2.jsonl (300) and the dev pool_clean.jsonl (22,428).
- Fresh draw `generate --exclude eval_v2.jsonl --seed 7` (fresh_seed7.jsonl, 32d08370...): 300 items, 300 distinct
  prompts; 0 id, 0 exact and 0 near overlap with eval_v2.jsonl (277 candidates skipped for an excluded prompt, 17 as
  repeats).
- References fed back as replies score 1.0 on every metric: lane score.py, and eval.py from the halo-private archive
  on the local file and on the hf:// path.

Published: the private HF dataset akshayrakheja/neon-brass-decision-eval, commit 513ce68c (eval_v2.jsonl, the card's
ruleset-v2 section, v2/SHA256SUMS, v2/distinct_checks.json; eval.jsonl and pool_v2.jsonl unchanged; downloaded back:
ff26cdee). The nb-runs Volume `/eval_v2/eval_v2.jsonl` (downloaded back: ff26cdee). halo-private `work` 9191fda4
(items.py, whose diff with the lane copy is empty, and one README line; eval_command unchanged).

### Scores on the distinct-prompt eval_v2.jsonl (ff26cdee)

Same setup as above (modal_eval.py, public Halo image, L40S, transformers backend, 3 seeds, temperature 0.7), tag
`v2items_distinct_3seeds`.

| Model | agreement (std) | valid_call_rate (std) | clean_rate (std) | parse_rate (std) | plan_rate | s/seed |
|---|---|---|---|---|---|---|
| google/gemma-4-E2B-it (base) | 0.0641 (0.006) | 0.652 (0.009) | 0.240 (0.016) | 0.744 (0.023) | 0.950 | ~218 |
| SFT v2d (merged) | 0.2588 (0.009) | 0.981 (0.003) | 0.967 (0.005) | 1.000 (0) | 0.958 | ~261 |
| SFT v2e c540 (merged) | 0.2528 (0.016) | 0.987 (0.003) | 0.977 (0.005) | 1.000 (0) | 0.983 | ~240 |

Paired over the 300 items (mean of 3 seeds per item, 10,000 bootstrap resamples, 95% CI;
`scores/distinct_paired_bootstrap.json`): v2d - base +0.195 [+0.160, +0.230] (139 items better, 25 worse, 136 equal);
c540 - base +0.189 [+0.157, +0.222] (146 / 22 / 132); c540 - v2d -0.006 [-0.034, +0.023] (85 / 85 / 130). Call
errors per seed: base 222-263 (unknown_node 172-194), v2d 8-12, c540 5-9.

What moved: on the 279 shared items, base 0.0685 -> 0.0643, v2d 0.2616 -> 0.2662, c540 0.2471 -> 0.2572 (run-to-run
sampling; 255 / 202 / 186 of the 279 items have the same per-item score in both runs). The 21 dropped repeats scored
0.011 / 0.125 / 0.092 in the first run, the 21 added items 0.062 / 0.160 / 0.195. The picture is unchanged: both
fine-tunes are far above base, and v2d vs c540 is not significantly different.

Results: traces/decision_eval/v2items_distinct_3seeds/ (JSON and replies/), the Volume /evals/v2items_distinct_3seeds/,
and `scores/distinct_*.json`.

## Files

- `SHA256SUMS` (the same file as the dataset's v2/SHA256SUMS): eval_v2.jsonl and fresh_seed7.jsonl (the
  distinct-prompt revision), pool_clean.jsonl, pool.jsonl (kept gzipped), build's own pre-dedupe sample, the 4
  placement files, and the first revision and its fresh draw (eval_v2_dupes_d2c40637.jsonl,
  fresh_seed7_dupes_62031f37.jsonl).
- `traces_SHA256`, `placements_stats.json`, `report.json`, `dedupe_audit.json`, `train_hits.json`.
- `distinct_checks.json` (also on the dataset as v2/distinct_checks.json), `distinct_train_hits.json`,
  `distinct_dev_hits.json`: the checks of the distinct-prompt eval_v2.jsonl.
- `scores/`: first revision (`<model>.json`), v1 items (`v1items_*`), distinct-prompt revision (`distinct_*`, with
  `distinct_paired_bootstrap.json`).
