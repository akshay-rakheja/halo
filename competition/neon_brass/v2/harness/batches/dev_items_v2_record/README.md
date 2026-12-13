# Decision-eval DEV items, ruleset v2: build record (2026-12-12, #50)

The dev twin of the v2 decision-eval items (`eval_items_v2_record`): 300 items on dev seeds for picking training
checkpoints on the judged metric (agreement) without touching the real eval items. Dev seeds (950000-959999) are
never trained on. These items come from block 950100-950108; 950010-950014 were used for the in-game picks. The items and
pools are not in git (traces/ is ignored). This folder holds the hashes, counts, audits (no prompt text) and scores.

## How they were built

Game-side steps ran from the frozen commit e1848e0 (`git archive` of game/ and harness/, as for the eval items).
dedupe.py (`--near`) ran from the lane.

1. `run_batch.py harness/batches/dev_items_v2.json`: eval_items_v2.json with only `batch_id`, `_doc`, `seeds`
   (start 950100, count 9) and `purpose` changed. `purpose` is `"dev"` because run_batch.py refuses an `"eval"`
   batch on seeds outside 900000-909999. 36 scripted games (hard vs normal and hard vs hard, both faction orders,
   map = seed % 3, 12 games per map): 36 OK, 0 failed. The traces were then gzipped in place. `traces_SHA256` holds
   the sha256 of each uncompressed trace, and the gzip round trip matched 36/36.
2. `placements.py` in 4 shards of 9 games: 42,978 decisions (lines = decisions), 431 hash checkpoints passed, 0
   games without checkpoints (`placements_stats.json`).
3. `items.py build --placements ... --min-tick 600 --eval-seeds 950100-950108`: pool of 40,890 items from 36 games
   (2,088 decisions before tick 600 left out; `report.json`). The pool is kept as pool.jsonl.gz (round trip checked).
4. Three dedupe stages, each `--near` (exact sha256 of the user message, or the same after every digit run -> `#`):

   | stage | reference | in | dropped (exact / near-only) | 600-1199 | 1200-2999 | 3000+ | out |
   |---|---|---|---|---|---|---|---|
   | a. `dedupe.py pool` | sft_v2d_cmed train+val, sft_v2e train+val (sha256 = the files the eval items used) | 40,890 | 951 (0 / 951) | 924 of 2,088 | 27 of 6,120 | 0 of 32,682 | 39,939 |
   | b. `dedupe.py pool` | the eval pool: eval `pool_clean.jsonl` (ab95247d...) + `eval_v2.jsonl` (d2c40637...) | 39,939 | 17,357 (16,768 / 589) | 1,164 of 1,164 | 6,093 of 6,093 | 10,100 of 32,682 | 22,582 |
   | c. `self_dedupe.py` (within the dev pool, keep the first in pool order) | itself | 22,582 | 154 (17 / 137) | - | - | 154 | 22,428 = `pool_clean.jsonl` |

   Stage b matters. Scripted games on the same map replay byte for byte until the damage RNG makes them diverge, so
   every dev state before tick 3000, and 31% after it, is an exact copy of a state in the eval games. The eval pool
   from before its training dedupe is not needed as a reference: near-matching is an equivalence, so anything it
   would catch was already caught in stage a. Audits: `dedupe_audit.json`, `dedupe_eval_audit.json` (counts and
   per-game drops; the full 17,357-item list is in traces/, sha256 in `SHA256SUMS`), `dedupe_self_audit.json`.
5. `items.py generate --pool pool_clean.jsonl --n 300 --seed 0` -> `dev_v2.jsonl`.
6. `dedupe.py train --near`: 0 of the 79,982 training rows has a prompt in the dev clean pool (`train_hits.json`).

## Checks on dev_v2.jsonl (300 items; independent of dedupe.py, `checks.json`)

- 300 distinct ids and 300 distinct prompts (exact and near), from all 36 games. Seeds 950100-950108 only. Every
  item has `state.placement`. All are v2, rules-only, without the advisor. The system prompt is byte-identical to
  eval_v2's and to every training row's.
- Against the real eval items (eval_v2.jsonl) and the whole eval pool (114,104): 0 shared ids or matches, 0 exact
  and 0 near prompt overlaps. The same holds for the whole dev pool_clean.jsonl (22,428, all distinct exact and near).
- Against training user messages (sft_v2d_cmed, sft_v2d_c1000 and sft_v2e, train and val): 0 exact and 0 near.
  None of those rows is on a dev or eval seed.
- Balance: suits 156 / hackers 144. long_haul 140, district_two 90, canal_cross 70 (follows the pool; the longer
  long_haul games keep more distinct states). Phase: **early 0**, mid 149, late 151 (first tick 4956, median 9030).
  Seat 0 154 / seat 1 146. Reference from scripted hard 236 / normal 64. Wait-only references 36 (cap 45). Reference
  length p50 2, max 8. Pool strata (phase x main intent): 18; the smallest is mid/workers with 5 items.
- **Limitation:** stage b removes every early-game state, so the dev set cannot measure early-game decisions (31% of
  eval_v2 is early). Scripted games on new seeds cannot supply early items that are distinct from the eval set.

## Scores (harness/cloud/modal_eval.py, public Halo image, L40S, transformers backend, 3 seeds, temperature 0.7)

| Model | agreement (std over seeds) | valid_call_rate | clean_rate | parse_rate | plan_rate | s/seed |
|---|---|---|---|---|---|---|
| google/gemma-4-E2B-it (base) | 0.0669 (0.002) | 0.682 (0.016) | 0.268 (0.011) | 0.761 | 0.950 | ~225 |
| SFT v2d (merged) | 0.2076 (0.008) | 0.987 (0.006) | 0.973 (0.011) | 0.997 | 0.952 | ~184 |
| SFT v2e c540 (merged) | 0.2130 (0.011) | 0.986 (0.004) | 0.972 (0.009) | 0.999 | 0.973 | ~265 |

Paired over the 300 items (mean of 3 seeds per item; bootstrap 95% CI, 10,000 resamples): v2d - base +0.141
[+0.110, +0.172]; v2e - base +0.146 [+0.115, +0.177]; v2e - v2d +0.005 [-0.021, +0.031] (84 items better, 74 worse,
142 equal). The base model's most common error is `unknown_node` (177-219 calls per seed, 248-281 errors in all). The
fine-tuned models have 3-12 call errors per seed.

For comparison, on eval_v2 the same runs score base 0.0645, v2d 0.2520, v2e 0.2363. Restricted to its mid+late items
they score 0.062 / 0.233 / 0.225: v2d's lead over v2e on eval comes mostly from early items (0.295 vs 0.261), which
the dev set does not have.

Results: traces/decision_eval/dev_v2items_3seeds/ (JSON, copied to `scores/`; replies in `replies/`). They are also
on the nb-runs Volume (/evals/dev_v2items_3seeds/). Items on the Volume: /eval_v2/dev_v2.jsonl (sha256 checked after
upload).

## Files

- `SHA256SUMS`: dev_v2.jsonl, pool_clean.jsonl, pool.jsonl (kept gzipped) and pool.jsonl.gz, the two intermediate
  pools (gzipped by dedupe.py, mtime 0), build's own pre-dedupe sample, the full eval-stage audit, the 4 placement files.
- `traces_SHA256`, `placements_stats.json`, `report.json`, `dedupe_audit.json`, `dedupe_eval_audit.json`,
  `dedupe_self_audit.json`, `train_hits.json`, `checks.json`, `scores/`.
- `self_dedupe.py`: the stage c filter (stdlib; uses dedupe.py's hash functions).
