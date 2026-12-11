#!/usr/bin/env bash
# LoRA SFT of Gemma 4 E2B on HF Jobs. HF_TOKEN must be exported (never echoed).
#   CONFIG (default sft-smoke-e2b.yaml), TRAIN_ROWS / VAL_ROWS (0 = all), FLAVOR, TIMEOUT, SPLIT (smoke | v1 | v2 | v2d),
#   NPROC (default 1: one process; N > 1 is torchrun data parallel under FSDP2, so FLAVOR must carry N GPUs, e.g.
#   rtx-pro-6000x8, and the config's per-device batch x gradient accumulation x N is the rows per step), DRY_RUN=1
#   bash competition/neon_brass/hf_jobs/launch_sft_smoke.sh
set -euo pipefail
: "${HF_TOKEN:?export HF_TOKEN first}"
CONFIG="${CONFIG:-competition/neon_brass/hf_jobs/sft-smoke-e2b.yaml}"
FLAVOR="${FLAVOR:-rtx-pro-6000}"
TIMEOUT="${TIMEOUT:-60m}"
SPLIT="${SPLIT:-smoke}"
TRAIN_ROWS="${TRAIN_ROWS:-4000}"
VAL_ROWS="${VAL_ROWS:-200}"
BUCKET="${BUCKET:-akshayrakheja/halo-runs}"
NPROC="${NPROC:-1}"
case "$FLAVOR" in
    h200*) IMAGE=public.ecr.aws/whitecircle/halo:hopper-1.3.0 ;;
    *) IMAGE=public.ecr.aws/whitecircle/halo:blackwell-1.3.0 ;;
esac
mode=--detach
[ "${DRY_RUN:-0}" = 1 ] && mode=--dry-run

overlay="${OVERLAY:-$(mktemp -d)/overlay}"
bash "$(dirname "$0")/stage_overlay.sh" "$overlay"

take() { [ "$1" = 0 ] && echo cat || echo "head -n $1"; }
hf jobs run "$mode" \
    --name "nb-sft-$SPLIT-$(date +%m%d%H%M)" --flavor "$FLAVOR" --timeout "$TIMEOUT" \
    --secrets HF_TOKEN \
    -e PYTORCH_CUDA_ALLOC_CONF=expandable_segments:True \
    -v "$overlay:/overlay:ro" \
    -v "hf://datasets/akshayrakheja/neon-brass-sft-v1:/data:ro" \
    -v "hf://buckets/$BUCKET:/outputs" \
    "$IMAGE" -- \
    bash -lc "mkdir -p /tmp/nb && $(take "$TRAIN_ROWS") /data/$SPLIT/train.jsonl > /tmp/nb/train.jsonl \
        && $(take "$VAL_ROWS") /data/$SPLIT/val.jsonl > /tmp/nb/val.jsonl && wc -l /tmp/nb/*.jsonl \
        && python3 -c \"import datasets; datasets.load_dataset('json', data_files={'train': '/tmp/nb/train.jsonl', 'test': '/tmp/nb/val.jsonl'}).save_to_disk('/tmp/nb/ds')\" \
        && bash /overlay/job_entry.sh halo launch sft $CONFIG -n $NPROC"
