#!/usr/bin/env bash
# Halo's weight-push exactness rows for Gemma 4 E2B (tests/gpu/trainers/grpo/test_weight_push_exact.py --family gemma4)
# on HF Jobs: a fresh vLLM server job and a 2-GPU trainer job in one network group. Runs the unchanged push, the scaled
# control and the real-step push, then the per-name --reach rounds. HF_TOKEN must be exported (never echoed).
#   bash competition/neon_brass/hf_jobs/launch_push_exact.sh
set -euo pipefail
: "${HF_TOKEN:?export HF_TOKEN first}"
GROUP="${GROUP:-nb-push-exact-$(date +%m%d%H%M)}"
mode=--detach
[ "${DRY_RUN:-0}" = 1 ] && mode=--dry-run
overlay="${OVERLAY:-$(mktemp -d)/overlay}"
bash "$(dirname "$0")/stage_overlay.sh" "$overlay"

hf jobs run "$mode" \
    --name "$GROUP-vllm" --flavor rtx-pro-6000 --timeout 50m \
    --network-group "$GROUP" --network-alias vllm \
    -e VLLM_SERVER_DEV_MODE=1 -e VLLM_ENFORCE_STRICT_TOOL_CALLING=0 \
    --secrets HF_TOKEN \
    public.ecr.aws/whitecircle/halo:vllm-0.32.0-1.3.0 -- \
    vllm serve google/gemma-4-E2B-it \
        --port 8000 --dtype auto --max-model-len 8192 --gpu-memory-utilization 0.7 \
        --weight-transfer-config '{"backend":"nccl"}' --moe-backend triton \
        --return-tokens-as-token-ids --logprobs-mode processed_logprobs --enable-prefix-caching

hf jobs run "$mode" \
    --name "$GROUP-trainer" --flavor rtx-pro-6000x2 --timeout 50m \
    --network-group "$GROUP" \
    --secrets HF_TOKEN \
    -e HALO_TEST_PUSH_EXACT_FRESH=1 -e NCCL_IB_DISABLE=1 -e NCCL_NET=Socket \
    -v "$overlay:/overlay:ro" \
    public.ecr.aws/whitecircle/halo:blackwell-1.3.0 -- \
    bash -lc 'export VLLM_SERVER_URL="http://${HF_NETWORK_GROUP_PREFIX}vllm:8000" VLLM_GROUP_HOST="$(hostname -i | cut -d" " -f1)";
        until python3 -c "import urllib.request,os; urllib.request.urlopen(os.environ[\"VLLM_SERVER_URL\"]+\"/health\", timeout=5)" 2>/dev/null; do sleep 10; done;
        bash /overlay/job_entry.sh bash -c "
            torchrun --nproc_per_node=2 tests/gpu/trainers/grpo/test_weight_push_exact.py --family gemma4 --backend vllm \
            && torchrun --nproc_per_node=2 tests/gpu/trainers/grpo/test_weight_push_exact.py --family gemma4 --backend vllm --reach"'
