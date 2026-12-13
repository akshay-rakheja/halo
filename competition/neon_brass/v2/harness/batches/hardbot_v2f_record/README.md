# SFT v2f data record (#50): the scripted hard player's turns

SFT v2f continues LoRA SFT from v2e c540 on the scripted hard player's decisions. The hard player is the judged
decision eval's reference on 225 of its 300 items, and it beats every LLM checkpoint in game. The data files are
too big for git; they live under `traces/` (git-ignored) and on the Modal volume `nb-runs` at `/data/v2f/`. This
directory keeps their hashes and every report.

## Pipeline

1. **Games:** `harness/batches/hardbot_v2f_a.json` and `hardbot_v2f_b.json`, 100 games each, 200/200 ok.
   - Seeds 970000–970049 (training range, never eval 900000–909999 or dev 950000–959999), both faction orders,
     ruleset v2, map pool, `hard_vs_normal` and `hard_vs_hard`. Every hard seat records the rules-only prompt.
   - Played from a `git archive` export of e1848e0, checked file by file against the commit (2,910 files in
     `game/` and `harness/`, 0 differences). The traces say `git_sha: unknown` because the export has no `.git`;
     `rows_v2f.py --code-sha` fills it in.
   - Traces are gzipped in place; `traces_{a,b}_SHA256` hold the sha256 of each uncompressed trace (round trip
     checked, 0 mismatches).
2. **Rows:** `python3 harness/hardbot/rows_v2f.py traces/hardbot_v2f_a traces/hardbot_v2f_b --out
   traces/hardbot_v2f_rows/rows.jsonl --per-game 120 --code-sha e1848e0031da5a2d842fff9638cf2f0f15688bcf`
   gave 23,569 rows (`rows_stats.json`).
   - 52,852 exact repeats were dropped. On the same seed and faction order, the hard seat sees the same states in
     both pairings until the armies meet.
   - Wait-only turns are kept only when justified (poor / pop maxed / busy). 43,323 unjustified ones were dropped.
3. **Dedupe against the eval items:** `dedupe.py train --near` with the eval pool (`pool_clean.jsonl`) and
   `eval_v2.jsonl` dropped 2,352 rows, 1,561 of them exact (`dedupe_eval.json.gz`). That left 21,217 rows.
   - **Why so many:** scripted-vs-scripted games on different seeds can reach byte-identical states. Seeds that share
     a map replay the same way until something breaks the symmetry. For example, `hard_vs_hard__hs__s970000` p1 at
     tick 2163 equals the same seat and tick on seeds 900202, 900205, 900208, …
   - 30 of the exact hits were states in the judged `eval_v2.jsonl` itself. All of them are removed.
4. **Dedupe against the dev items:** the same check with the dev pool (`traces/dev_items_v2_build/items/pool_clean.jsonl`)
   and `dev_v2.jsonl` dropped 136 more (`dedupe_dev.json`), leaving 21,081 rows. The dev-items agreement of v2f is
   then not inflated by training on dev states.
5. **Mix:** `python3 harness/hardbot/mix_v2f.py --hard traces/hardbot_v2f_rows/clean_eval_dev/rows.jsonl --replay
   traces/dagger_v2e_rows/sft_v2e --out-dir traces/hardbot_v2f_rows/sft_v2f` (`mix_stats.json`).
   - Val is held out by seed (970024, 970048). Val rows whose user prompt also appears in train, exact or near,
     are dropped (14); holding out by seed alone does not make val disjoint, as step 3 shows.
   - Wait-only turns are capped at 15% of the hard rows, the eval sampler's `WAIT_SHARE`.
   - The replay is a uniform sample of split v2e: 0.35 × the hard train rows, and 200 from its val.
   - One metadata schema; `metadata.mix` is `hardbot` or `v2e_replay/<v2e mix>`.

| split | rows | hard | v2e replay | wait-only | sha256 |
|---|---|---|---|---|---|
| train | 23,490 | 17,400 | 6,090 | 3,455 | `a4061811…c9dc1e6b` |
| val | 586 | 388 | 198 | 79 | `74b9b586…09f27a24` |

## Checks

- **validate_sft** `--rules --ruleset v2 --allow-wait-only`: 0 error rows, 1 system prompt, 0 duplicates
  (`validate_{train,val}.log`).
- **Seeds:** none in the eval or dev ranges (the mixer refuses them). Hard train and val seeds are disjoint.
- **Prompts and tools:** one system prompt (sha256 `c2e832be…`), one tool list (canonical sha256 `dc641c28…`, the
  training and eval `tools_v2.json`), and every row ends with an assistant turn that calls a tool.
- **Final dedupe check:** train and val against the eval pool, `eval_v2.jsonl`, the dev pool and `dev_v2.jsonl`,
  exact and near: 0 hits (`final_dedupe_check.json`).
- **Token lengths** (Gemma tokenizer, full render with tools): max 7,286, under the 8,192 cap
  (`token_lengths.log`).
- **datasets:** `datasets.load_dataset('json')` loads both splits with one typed metadata schema.
- **Volume copies:** downloaded again from `nb-runs:/data/v2f/`; both sha256 match.

## Training

halo-private `competition/neon_brass/modal/sft-v2f-modal-e2b.yaml` (commit ef56c550 on `work`):
- Starts from `/mnt/nb/merged/neon-brass-e2b-sft-v2e-c540`, whose config and weight keys equal the v2d-merged model
  that v2e trained from, and whose chat template is byte-identical to the base model's.
- 8 × H100, 735 steps, checkpoints every 180 steps.

The checkpoint pick is fixed in `harness/batches/dev_v2f_ckpt.json` before any result.
