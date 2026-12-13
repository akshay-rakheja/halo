# Lineage overlap check (2026-12-13)

Every split that trained the competition model was checked against all four pools of the decision eval: the eval pool, eval_v2, the dev pool and dev_v2 (`traces/{eval,dev}_items_v2_build/items/`). The check is `harness/halo_task/dedupe.py train --near`, which matches exact prompts and prompts with every digit replaced by '#'.

The splits checked:

- v2d (`traces/league_v2d_run/sft_v2d_cmed`, the same sha256 as `v2d/` on the HF dataset)
- v2e
- v2f
- v2g
- the GRPO v2 prompts

Each split has 0 hits.

The splits are in the private HF dataset `akshayrakheja/neon-brass-sft-v1`, under `v2d/`, `v2e/`, `v2f/`, `v2g/` and `grpo_v2/`. `../hf_dataset_card.md` is the dataset card as uploaded.
