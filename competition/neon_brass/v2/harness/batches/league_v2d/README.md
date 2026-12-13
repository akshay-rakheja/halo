# league_v2d production run (2026-12-11, frozen commit e1848e0)

The record of the 20,000-game ruleset v2 data run (docs/data-v2.md §7). The games and rows are not committed: the
batch is 66 MB, the traces are ~11 GB and the rows are ~1 GB. They live under `traces/league_v2d_run/` (gitignored)
and are pinned by the sha256 sums here. The cloud shards' outputs are also kept in the HF dataset repo
`akshayrakheja/neon-brass-cloud-runs` under `runs/<run_id>/`.

## Reproduce

```bash
# 1. the batch (byte-identical at the frozen commit: sha256 24d4192a...)
python3 harness/variant_league.py gen --ruleset v2 --diverse --balanced --variants 500 --games 20000 --anchor-frac 0.15 \
    --seed 61 --seed-start 60000 --batch-id league_v2d --out traces/league_v2d_run/league_v2d.json
python3 harness/batches/league_v2d/split_halves.py traces/league_v2d_run/league_v2d.json traces/league_v2d_run
# 2. per half: split into shards, launch, play the local shard, wait, collect (determinism-gated), audit
uv run --with huggingface_hub python3 harness/cloud/hf_batch.py split traces/league_v2d_run/league_v2d_h1.json \
    --cloud-shards 8 --local-rate 41 --canaries 48 --sha e1848e0031da5a2d842fff9638cf2f0f15688bcf
uv run --with huggingface_hub python3 harness/cloud/hf_batch.py launch traces/league_v2d_run/league_v2d_h1.ledger.json \
    --run <run_id> --flavor cpu-xl --max-cost 9
bash harness/batches/league_v2d/half.sh h1 <run_id>
python3 harness/batches/league_v2d/audit.py traces/league_v2d_run/league_v2d_h1.json traces/league_v2d_run/h1/league_v2d \
    e1848e0031da5a2d842fff9638cf2f0f15688bcf --replays 40
#    (h2: --cloud-shards 10 --local-rate 0, launch --timeout 50m; audit --seed 2)
# 3. rows: harvest each half (no rating cut), then build a set at a chosen opponent cut
bash harness/batches/league_v2d/harvest.sh h1; bash harness/batches/league_v2d/harvest.sh h2
bash harness/batches/league_v2d/finish.sh 632.1 sft_v2d_cmed
```

The scripts in the run used the same code, with absolute paths and the frozen `git archive` copy in a scratch dir.
Here they take paths relative to the repo, and `FROZEN_DIR` (default `traces/league_v2d_run/frozen_e1848e0`).

## Files

| File | What |
|---|---|
| `split_halves.py` | Cuts the batch into h1 (g00000–g09999) and h2 (g10000–g19999); checks all three sha256 sums |
| `league_v2d_h1/h2.ledger.json` | Cloud runner ledgers: runs league_v2d-1211-1516 and league_v2d-1211-1552, every job, cost, event and collect result (`collect.out` made repo-relative here) |
| `h1/h2_collect_summary.log`, `h1/h2_determinism_gate.json` | Collect output and the canary comparison (48/48 identical each) |
| `h1/h2_audit.log` | `audit.py`: both AUDIT PASS |
| `harvest_h1/h2.log` | Harvest progress and filter counts |
| `ratings.json` | Bradley–Terry ratings over all 20,000 games (scripted normal = 1000) |
| `rows_SHA256SUMS` | sha256 of rows_h1/h2/all.jsonl.gz and ratings.json |
| `sft_v2d_c1000/`, `sft_v2d_cmed/` | The two candidate sets (opponent rated ≥ 1000, and ≥ 632.1, the paced field's median): select/split stats, validate_sft output, check_rows report, SHA256SUMS of train/val/selected |
| `template_parity.log`, `token_lengths.log` | HF template vs llama-server GGUF render (identical); tokens per row (Gemma tokenizer) |
| `half.sh`, `audit.py`, `harvest.sh`, `finish.sh`, `check_rows.py` | The pipeline scripts |
