#!/usr/bin/env bash
# Merges a LoRA SFT adapter into its base (Halo's scripts/after_training/merge_peft_adapters.py) on HF Jobs and pushes
# the full weights to a PRIVATE model repo: the GRPO vLLM server needs full weights. HF_TOKEN must be exported (never
# echoed). ADAPTER and OUT are Hub ids; FLAVOR (default cpu-upgrade: 32 GB RAM holds E2B in bf16), DRY_RUN=1.
#   ADAPTER=akshayrakheja/neon-brass-gemma4-e2b-sft-v1 OUT=akshayrakheja/neon-brass-gemma4-e2b-sft-v1-merged \
#       bash competition/neon_brass/hf_jobs/merge_sft_adapter.sh
set -euo pipefail
: "${HF_TOKEN:?export HF_TOKEN first}"
: "${ADAPTER:?set ADAPTER to the adapter repo}"
: "${OUT:?set OUT to the merged repo}"
FLAVOR="${FLAVOR:-cpu-upgrade}"
mode=--detach
[ "${DRY_RUN:-0}" = 1 ] && mode=--dry-run
overlay="${OVERLAY:-$(mktemp -d)/overlay}"
bash "$(dirname "$0")/stage_overlay.sh" "$overlay"

hf jobs run "$mode" \
    --name "nb-merge-$(basename "$OUT")" --flavor "$FLAVOR" --timeout 60m \
    --secrets HF_TOKEN \
    -e ADAPTER="$ADAPTER" -e OUT="$OUT" \
    -v "$overlay:/overlay:ro" \
    public.ecr.aws/whitecircle/halo:blackwell-1.3.0 -- \
    bash /overlay/job_entry.sh python competition/neon_brass/hf_jobs/merge_and_push.py
