#!/usr/bin/env bash
# Runs the Neon Brass decision eval (halo_task/eval.py, HF transformers backend) for one or more models on one HF Jobs
# GPU and uploads every summary and per-reply dump to a PRIVATE dataset repo (RESULTS, default
# akshayrakheja/neon-brass-eval-runs) under RUN/. Items come from the private eval dataset via HF_TOKEN.
# HF_TOKEN must be exported (never echoed). MODELS is a space-separated list of Hub ids; SEEDS (default "0 1 2");
# FLAVOR (default rtx-pro-6000); DRY_RUN=1 prints the job.
#   MODELS="google/gemma-4-E2B-it akshayrakheja/neon-brass-gemma4-e2b-sft-v1-merged" \
#       bash competition/neon_brass/hf_jobs/launch_eval.sh
set -euo pipefail
: "${HF_TOKEN:?export HF_TOKEN first}"
: "${MODELS:?set MODELS to the Hub ids to score}"
SEEDS="${SEEDS:-0 1 2}"
ITEMS="${ITEMS:-hf://akshayrakheja/neon-brass-decision-eval:eval_v2.jsonl}"
RESULTS="${RESULTS:-akshayrakheja/neon-brass-eval-runs}"
RUN="${RUN:-eval-$(date -u +%m%d%H%M)}"
FLAVOR="${FLAVOR:-rtx-pro-6000}"
mode=--detach
[ "${DRY_RUN:-0}" = 1 ] && mode=--dry-run
overlay="${OVERLAY:-$(mktemp -d)/overlay}"
bash "$(dirname "$0")/stage_overlay.sh" "$overlay"

hf jobs run "$mode" \
    --name "nb-$RUN" --flavor "$FLAVOR" --timeout "${TIMEOUT:-2h}" \
    --secrets HF_TOKEN \
    -e MODELS="$MODELS" -e SEEDS="$SEEDS" -e ITEMS="$ITEMS" -e RESULTS="$RESULTS" -e RUN="$RUN" \
    -v "$overlay:/overlay:ro" \
    public.ecr.aws/whitecircle/halo:blackwell-1.3.0 -- \
    bash /overlay/job_entry.sh python competition/neon_brass/hf_jobs/run_eval_job.py
