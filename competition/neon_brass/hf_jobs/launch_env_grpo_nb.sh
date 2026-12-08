#!/usr/bin/env bash
# Env-GRPO of Gemma 4 E2B on Neon Brass decisions on HF Jobs: a vLLM server job and a trainer job in one network group.
# The trainer job runs the Neon Brass env CPU tests, then train_nb_env.py; at launch the env starts the branch service
# on the trainer node (Godot 4.7.2 Linux is downloaded into /tmp/nb_branch, the game imported, 10 Godot processes).
# When the trainer exits it copies the service logs next to the checkpoints and cancels the vLLM job.
#   HF_TOKEN must be exported (never echoed). MODEL: the merged SFT checkpoint (full weights, private repo is fine).
#   Optional: CONFIG, MAX_STEPS, TIMEOUT, GROUP, BUCKET, DRY_RUN=1, SKIP_VLLM=1 (with GROUP of a live server).
#   MODEL=akshayrakheja/neon-brass-gemma4-e2b-sft-v1-merged MAX_STEPS=50 bash competition/neon_brass/hf_jobs/launch_env_grpo_nb.sh
set -euo pipefail
: "${HF_TOKEN:?export HF_TOKEN first}"
: "${MODEL:?set MODEL to the merged checkpoint}"
CONFIG="${CONFIG:-competition/neon_brass/grpo/env-grpo-nb-e2b.yaml}"
MAX_STEPS="${MAX_STEPS:-50}"
TIMEOUT="${TIMEOUT:-6h}"
GROUP="${GROUP:-nb-grpo-$(date +%m%d%H%M)}"
BUCKET="${BUCKET:-akshayrakheja/halo-runs}"
OUTPUT_DIR="${OUTPUT_DIR:-/outputs/$GROUP}"
mode=--detach
[ "${DRY_RUN:-0}" = 1 ] && mode=--dry-run

overlay="${OVERLAY:-$(mktemp -d)/overlay}"
bash "$(dirname "$0")/stage_overlay.sh" "$overlay"

[ "${SKIP_VLLM:-0}" = 1 ] || hf jobs run "$mode" \
    --name "$GROUP-vllm" --flavor rtx-pro-6000 --timeout "$TIMEOUT" \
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
    --name "$GROUP-trainer" --flavor rtx-pro-6000 --timeout "$TIMEOUT" \
    --network-group "$GROUP" \
    --secrets HF_TOKEN \
    -e PYTORCH_CUDA_ALLOC_CONF=expandable_segments:True \
    -e DIST_NCCL_TIMEOUT_MINUTES=30 \
    -v "$overlay:/overlay:ro" \
    -v "hf://buckets/$BUCKET:/outputs" \
    public.ecr.aws/whitecircle/halo:blackwell-1.3.0 -- \
    bash -lc "bash /overlay/job_entry.sh bash -c '
        python -m pytest -q -p no:cacheprovider competition/neon_brass/grpo/test_nb_env.py &&
        torchrun --nproc_per_node=1 competition/neon_brass/grpo/train_nb_env.py $CONFIG \
            --model_name_or_path=$MODEL --max_steps=$MAX_STEPS --output_dir=$OUTPUT_DIR \
            --rollout_server_url=http://\${HF_NETWORK_GROUP_PREFIX}vllm:8000;
        rc=\$?; cp -r /tmp/nb_branch/service_8765.log /tmp/nb_branch/logs $OUTPUT_DIR/ 2>/dev/null;
        python competition/neon_brass/hf_jobs/cancel_job.py $GROUP-vllm; exit \$rc'"
