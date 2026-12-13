# Final-day pick (2026-12-13): SFT v2g c610

## Rule

The rule was fixed before any SFT v2g or GRPO v2 result. It lives in `harness/batches/dev_grpo_v2_ckpt.json` `_doc`: the FINAL-DAY PICK RULE (1399783), the COST RULE (e295d2c), COST RULE 2 (132406b) and the LATENCY RULE (0c691d8). `pick_final.py` implements it.

**Candidates.** The candidates were the incumbent SFT v2f c360, SFT v2g c300 and c610, and GRPO v2b s50. Two cost decisions, both made before any of their results, narrowed the set:

- v2g c150 and c450 were not evaluated, to save credits.
- GRPO stopped at checkpoint-50, so s70 was never trained.

**Gate 1, dev items.** Each candidate is scored on `dev_v2.jsonl` (300 items, 3 seeds). Its parse rate and valid-call rate may be at most 0.01 below the incumbent's, and its agreement at most 0.02 below. A candidate that fails gate 1 plays no games.

**Gate 2, dev games.** 30 games on dev seeds 950010-950014, both faction orders:

- `dev_grpo_v2_ckpt` / `dev_v2g_ckpt`: normal and hard, 20 games.
- `dev_easy_ckpt`: easy, 10 games.

The candidate's wins and LLM-seat mean return must both be at least the incumbent's.

**Ranking.** Candidates that pass both gates are ranked by most wins, then highest mean return. A challenger replaces the incumbent only with more wins, or with equal wins and a mean return at least 0.25 higher.

**Latency rule.** Akshay approved this at 14:38 ET, before any game result of c610 or s50. Pick games are played at real latency on a Modal L4 (`--latency real`). At Mac latency the model makes only about 70-110 decisions a game, against bots that act every tick. The incumbent replayed the same 30 games on an L4 at real latency. All three real-latency candidates ran at lane commit 0c691d8, with the same game and runner code.

## Result (`pick_final_result.txt`, `pick_by_opp.txt`, `dev_games.json`, `dev_items/`)

| Candidate | Agreement | Valid | Parse | Gate 1 | Wins / 30 (easy, normal, hard) | Mean return | Gate 2 |
|---|---|---|---|---|---|---|---|
| v2f c360 (incumbent) | 0.2841 | 0.9844 | 1.0 | | 2 (1, 1, 0) | 1.888 | |
| v2g c300 | 0.2487 | 0.9886 | 1.0 | fail | – | – | – |
| **v2g c610** | 0.2691 | 0.9893 | 1.0 | pass | **5 (4, 1, 0)** | **2.817** | pass |
| GRPO v2b s50 | 0.2854 | 0.9878 | 1.0 | pass | 4 (3, 1, 0) | 2.519 | pass |

**Pick: SFT v2g c610.** It has more wins than the incumbent (5 vs 2) and the most wins of any candidate.

**What the result shows:**

- **Normal.** All three models beat scripted normal once on these seeds. These are the first wins against normal by any of our models.
- **Hard.** No model beat scripted hard.
- **The agreement trade-off.** DAgger round 2 lowered agreement with the scripted reference: c610 is 0.015 below the incumbent, inside the gate. In return it raised wins.
- **GRPO.** GRPO s50 kept the incumbent's agreement and won 4.

**Secondary data, Mac latency.** The same 30 dev games were played at Mac latency. Those numbers did not enter the pick.

| Model | Wins / 30 | Mean return |
|---|---|---|
| v2f c360 | 1 | 0.930 |
| v2g c610 | 2 | 1.241 |

Turns at the population cap against easy fell from 168/1,019 (v2f c360) to 57/1,182 (v2g c610).

## The judged decision eval on H100 (`judged_eval_h100/`)

This is the judges' command, run after the pick: `eval_v2.jsonl` loaded by its `hf://` path, 300 items, seeds 0, 1 and 2, temperature 0.7, one H100 on Modal, image `halo:hopper-1.3.0` (the release of the submission's `base_commit`).

| Model | Agreement | Per seed (0, 1, 2) | Valid call rate | Parse rate | Wall time |
|---|---|---|---|---|---|
| google/gemma-4-E2B-it | 0.0800 | 0.0663, 0.0870, 0.0868 | 0.6816 | 0.7434 | 537 s |
| **SFT v2g c610** (volume copy) | **0.2906** | 0.2728, 0.2981, 0.3010 | 0.9897 | 1.0 | 458 s |
| **SFT v2g c610** (`akshayrakheja/neon-brass-gemma4-e2b-sft-v2g-c610-merged`, from the Hub) | **0.2906** | 0.2728, 0.2981, 0.3010 | 0.9897 | 1.0 | 694 s, including the GPU queue and the download |

The Hub copy gives the same scores as the volume copy, seed for seed.

`paired_bootstrap_h100.py` uses the method of `v2f_pick_matrix_record/judged_eval_v2`: per-item agreement averaged over the seeds, then 10,000 resamples of items with rng seed 0. It puts c610 − base at **+0.2106, 95% CI +0.1737 to +0.2482**. c610 is higher on 138 items, lower on 35 and equal on 127. The reply files stay on the volume (`evals/judged_h100/`); their sha256 are in `paired_bootstrap_h100.json`.

## Games on the held-out eval seeds (`eval_matrix/`)

These games were played after the pick, so they did not enter it. Batches `eval_v2_sftv2g` and `eval_v2_easy_sftv2g` use eval seeds 900000-900004, both faction orders and 10 games per opponent. The model is the q4_0 GGUF in llama.cpp on one Modal L4, with real latency charged as game ticks. All 30 games finished with 0 late calls. The v2f c360 and base rows come from `v2f_pick_matrix_record` (same seeds, setup and game code).

| Model | Easy | Normal | Hard |
|---|---|---|---|
| base | 0/10, −1.765 | 0/10, −1.956 | 0/10, −2.056 |
| v2f c360 | 3/10, 3.632 | 0/10, 1.875 | 0/10, 1.158 |
| **v2g c610** | **2/10, 4.019** | 0/10, 1.915 | 0/10, 1.062 |

Each cell is wins, then the LLM seat's mean return. Rejected commands: c610 25.5% / 23.0% / 30.1%, against v2f c360's 22.1% / 20.1% / 21.2%.

**The two game sets disagree.** On the dev seeds that made the pick, c610 beat v2f c360 on wins, 5 to 2. On the eval seeds it won one game fewer against easy (2 to 3), while its return was higher against easy and normal and lower against hard. Over all 60 games c610 won 7 and v2f c360 won 5. With 10 games per cell, these differences are within run-to-run noise. The honest reading is that DAgger round 2 plays at least as well as v2f c360, not clearly better. The pick stays c610 as the rule says: changing it now would be selecting on the eval seeds.

## Token-less reproduce check (`repro_check/`)

This check ran after the model, the eval data and the code were public. The judged command ran from a clean export of the private copy's `work` branch at `95e1adc2`: `git archive`, with its sha256 in `COMMIT`. Each model ran on one H100 on Modal, in `halo:hopper-1.3.0`. No Modal secret was attached: `huggingface_hub.get_token()` returned nothing (`hf_token_present: false`), and the Hub warned that the requests were unauthenticated. Both models scored exactly what the judged run above recorded:

| Model | Agreement | Per seed (0, 1, 2) | Valid call rate | Parse rate | Exit code | Wall time |
|---|---|---|---|---|---|---|
| google/gemma-4-E2B-it | 0.0800 | 0.0663, 0.0870, 0.0868 | 0.6816 | 0.7434 | 0 | 674 s |
| `akshayrakheja/neon-brass-gemma4-e2b-sft-v2g-c610-merged` | 0.2906 | 0.2728, 0.2981, 0.3010 | 0.9897 | 1.0 | 0 | 468 s |

The files:
- `repro_check_modal.py`: the Modal app.
- `repro_results.json`: each command with its exit code, the end of its stdout (the eval's JSON summary) and the end of its stderr.
- `repro_run.log`: the Modal run log.
