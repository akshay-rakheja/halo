#!/usr/bin/env bash
# Env-GRPO smoke of Gemma 4 E2B on HF Jobs: a vLLM server job and a trainer job in one network group.
#   HF_TOKEN must be exported (never echoed). Optional: VLLM_FLAVOR, TRAIN_FLAVOR, GROUP, BUCKET, DRY_RUN=1,
#   SKIP_VLLM=1 (with GROUP set to a group whose server is up: relaunch the trainer alone).
#   bash competition/neon_brass/hf_jobs/launch_env_grpo_smoke.sh
set -euo pipefail
: "${HF_TOKEN:?export HF_TOKEN first}"
VLLM_FLAVOR="${VLLM_FLAVOR:-rtx-pro-6000}"
TRAIN_FLAVOR="${TRAIN_FLAVOR:-rtx-pro-6000}"
GROUP="${GROUP:-nb-env-smoke-$(date +%m%d%H%M)}"
BUCKET="${BUCKET:-akshayrakheja/halo-runs}"
MODEL=google/gemma-4-E2B-it
case "$TRAIN_FLAVOR" in
    h200*) TRAIN_IMAGE=public.ecr.aws/whitecircle/halo:hopper-1.3.0 ;;
    *) TRAIN_IMAGE=public.ecr.aws/whitecircle/halo:blackwell-1.3.0 ;;
esac
mode=--detach
[ "${DRY_RUN:-0}" = 1 ] && mode=--dry-run

overlay="${OVERLAY:-$(mktemp -d)/overlay}"
bash "$(dirname "$0")/stage_overlay.sh" "$overlay"

[ "${SKIP_VLLM:-0}" = 1 ] || hf jobs run "$mode" \
    --name "$GROUP-vllm" --flavor "$VLLM_FLAVOR" --timeout 75m \
    --network-group "$GROUP" --network-alias vllm \
    -e VLLM_SERVER_DEV_MODE=1 -e VLLM_ENFORCE_STRICT_TOOL_CALLING=0 \
    --secrets HF_TOKEN \
    public.ecr.aws/whitecircle/halo:vllm-0.32.0-1.3.0 -- \
    vllm serve "$MODEL" \
        --port 8000 --dtype auto --max-model-len 8192 --gpu-memory-utilization 0.7 \
        --weight-transfer-config '{"backend":"nccl"}' \
        --return-tokens-as-token-ids --logprobs-mode processed_logprobs --enable-prefix-caching \
        --enable-auto-tool-choice --tool-call-parser gemma4 --reasoning-parser gemma4

hf jobs run "$mode" \
    --name "$GROUP-trainer" --flavor "$TRAIN_FLAVOR" --timeout 75m \
    --network-group "$GROUP" \
    --secrets HF_TOKEN \
    -e PYTORCH_CUDA_ALLOC_CONF=expandable_segments:True \
    -e DIST_NCCL_TIMEOUT_MINUTES=30 \
    -v "$overlay:/overlay:ro" \
    -v "hf://buckets/$BUCKET:/outputs" \
    "$TRAIN_IMAGE" -- \
    bash -lc 'bash /overlay/job_entry.sh \
        torchrun --nproc_per_node=1 scripts/training/grpo/environmental.py \
        competition/neon_brass/hf_jobs/env-grpo-smoke-e2b.yaml \
        --rollout_server_url="http://${HF_NETWORK_GROUP_PREFIX}vllm:8000"'
