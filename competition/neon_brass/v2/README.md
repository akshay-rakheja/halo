# Neon Brass ruleset v2: the game and data code behind the competition model

This folder is a snapshot of the game repo (statechangelabs/neon-brass) at commit `132406bfec428189305c05f6cfeea47965b45aed` (`LANE_REVISION`). It holds
`git archive <commit> game harness`, with two changes:

- `game/assets/` is left out. These are art and audio files, 67.5 MB, that headless play never loads. A scripted
  game played from this snapshot ends with the same final state hash as one played from the full repository: seed
  970000, ruleset v2, 3,000 ticks, hash 2782959664.
- The four league batch files over 1 MB, `harness/batches/league_v2*.json`, are gzipped (`gzip -n -9`).
  Run `gunzip -k` before using them.

The ruleset v1 game and the judged eval (`competition/neon_brass/game`, `halo_task`) are the copies one level up.
They are unchanged.

## What is here

- `game/`: the deterministic Godot 4.7.2 game, holding the simulation, scripted bots, runner and the LLM seat.
  Ruleset v2 is chosen with `"ruleset": "v2"` in a match config.
- `harness/run_batch.py`, `harness/batches/*.json`: batches of headless matches. The league, hard-bot, DAgger
  student and dev-checkpoint batches all use them.
- `harness/variant_league.py`, `harness/batches/league_v2d/`: the scripted variant league and split v2d.
- `harness/dagger/`: DAgger by takeover. `run_takeovers.py`, `takeover_v2.gd` and `teachers_v2.json` restore a
  student game and let the teachers play on, and `takeover_rows.py` turns the teacher turns into rows. Splits v2e and
  v2g come from here.
- `harness/hardbot/`: the hard-bot rows and the mixer for splits v2f and v2g (`rows_v2f.py`, `mix_v2f.py`).
- `harness/halo_task/dedupe.py`: the exact and near check of training rows against the eval and dev item pools.
- `harness/validate_sft.py`: the row validator.
- `harness/grpo_env/`, `harness/grpo_halo/`: GRPO v2's branch service and Halo environment.
  `../modal/nb_grpo_modal.py` unpacks a tarball of `game` and `harness` from the game repo.
- `harness/cloud/`: the Modal runners for games (`modal_games.py`, llama.cpp + Godot), takeovers, the dev and
  judged decision eval, and pushes to the Hub.
- `harness/batches/*_record/`: the build records of each split and pick (READMEs, stats, dedupe reports and
  SHA256SUMS).

The training splits themselves are in the dataset `akshayrakheja/neon-brass-sft-v1`, under `v2d/`, `v2e/`, `v2f/`,
`v2g/` and `grpo_v2/`.
