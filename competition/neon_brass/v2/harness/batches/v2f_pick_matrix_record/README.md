# SFT v2f: checkpoint pick, judged decision eval, and the game matrix (#50)

## Pick (rule fixed in `harness/batches/dev_v2f_ckpt.json` before any v2f result)

`pick.txt` (from `pick_v2f.py`) picks **v2f c360**. Gate 1 (dev-item parse and valid rates within 0.01 of the incumbent v2e c540): all
five saves pass. Gate 2 (20 dev games, seeds 950010-950014, Mac-latency proxy: wins >= c540's 0, mean return >= 0.770 - 0.25):
c360 passes with 0.697. c360 has the highest dev-items agreement of any candidate (0.284 vs c540 0.213), so no other save can
overtake it whatever its games would show; their games were not run (hence the script's "pick not final" line, which only checks for missing games).

The incumbent's line is its `dev_v2e_ckpt` run, as the rule says (0.770). c540 was also replayed under `dev_v2f_ckpt` (same
seeds, setup and game code): 0.723. The 0.05 gap is the run-to-run noise of the same model on the same seeds (llama.cpp on GPU
is not bit-deterministic). The pick is the same with either line.

## Judged decision eval (`eval_v2.jsonl`, 300 distinct prompts, 3 seeds; the judges' command)

| model | agreement | valid call rate | parse rate |
|---|---|---|---|
| base gemma-4-E2B-it | 0.064 | 0.652 | 0.744 |
| SFT v2d | 0.259 | 0.981 | 1.000 |
| SFT v2e c540 | 0.253 | 0.987 | 1.000 |
| **SFT v2f c360** | **0.306** | 0.988 | 0.999 |

Paired bootstrap over items (`judged_eval_v2/paired_bootstrap.json`): v2f c360 - base +0.242 [+0.205, +0.279];
v2f c360 - v2d +0.047 [+0.017, +0.077]; v2f c360 - v2e c540 +0.053 [+0.025, +0.082]. Checkpoint choice used dev items and
dev games only; the eval file was read after the pick.

## Game matrix (`matrix.txt`, `matrix.json`)

Eval seeds 900000-900004, both faction orders, ruleset v2, LLM seat = player 0 with the rules-only prompt; 10 games per cell.
Opponents are the scripted easy / normal / hard bots. Latency modes:

- **L4real / H100real**: llama-server on that Modal GPU; the real decision time is charged as game ticks.
- **L4mac**: llama-server on L4, but each decision is charged the Mac-measured cost model (83.6 + 2.43 x prompt tokens +
  47.5 x completion tokens ms), i.e. what the same model would get on the Mac.
- **MacReal**: llama-server on the Mac (M-series, Q4_0 GGUF), real time charged.

| model | opponent | L4real | L4mac | H100real | MacReal |
|---|---|---|---|---|---|
| base | easy | 0/10, -1.77 | 0/10, -2.63 | | |
| base | normal | 0/10, -1.96 | 0/10, -2.57 | | 0/10, -2.29 |
| base | hard | 0/10, -2.06 | 0/10, -2.37 | | 0/10, -2.13 |
| v2d | easy | 0/10, 1.45 | 0/10, 0.37 | | |
| v2d | normal | 0/10, 1.83 | 0/10, 0.68 | | 0/10, 0.69 |
| v2d | hard | 0/10, 1.21 | 0/10, 0.49 | | 0/10, 0.30 |
| v2e c540 | easy | 2/10, 2.96 | 1/10, 1.12 | | |
| v2e c540 | normal | 0/10, 1.63 | 0/10, 0.72 | | |
| v2e c540 | hard | 0/10, 0.99 | 0/10, 0.56 | | |
| **v2f c360** | easy | **3/10, 3.63** | 1/10, 1.38 | | |
| **v2f c360** | normal | 0/10, 1.88 | 0/10, **1.23** | 0/10, **2.14** | |
| **v2f c360** | hard | 0/10, 1.16 | 0/10, 0.45 | 0/10, **1.60** | |

Cells are wins / LLM-seat mean return. Mean decision latency and decisions per game: H100 ~460 ms, ~450 decisions;
L4 ~700-1,200 ms, ~230-570; Mac-latency ~4.2-5.5 s, ~70-110. The faster machine gives the model 4-6x more decisions per game
and raises returns for every model, but it does not on its own make wins against normal or hard: the gap there is play quality.

Game and runner code are identical across every run here (`git diff 820321d fd2d724 -- game/` is empty; harness changes in
between are the Modal launchers only). Traces live under `traces/matrix/`, `traces/gpu_real/`, `traces/mac_proxy/`,
`traces/runner_fix/`, `traces/dev_ckpt*/` (gitignored, gzipped with `TRACES_SHA256`).
