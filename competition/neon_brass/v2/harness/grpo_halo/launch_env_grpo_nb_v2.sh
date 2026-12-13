#!/usr/bin/env bash
# Env-GRPO of Gemma 4 E2B on Neon Brass ruleset v2 decisions on HF Jobs: a vLLM server job and a trainer job in one
# network group. Same as launch_env_grpo_nb.sh (v1) except: the v2 config, MODEL is the merged SFT v2 checkpoint
# (required, no default), longer default steps and timeout, and the branch selftest before training.
# The trainer job runs the Neon Brass env CPU tests, then the branch selftest (v1 + v2 bit-identical restores on this
# Linux build, a minute or two; it fails the job before any training if a restore drifts), then train_nb_env.py.
# The selftest's setup downloads Godot 4.7.2 Linux into /tmp/nb_branch and imports the game; at launch the env starts
# the branch service on the trainer node from that setup (12 Godot processes).
# The game copy in competition/neon_brass/game must be the frozen v2 commit the pool's traces were recorded on
# (sync_to_halo.py from that commit): the branch server checks every restore against the traces' hash checkpoints.
# When the trainer exits it copies the service logs next to the checkpoints and cancels the vLLM job.
#   HF_TOKEN must be exported (never echoed). MODEL: the merged SFT v2 checkpoint (full weights, private repo is fine;
#   merge_sft_adapter.sh makes it from the adapter).
#   Optional: CONFIG, MAX_STEPS, TIMEOUT, GROUP, BUCKET, DRY_RUN=1, SKIP_VLLM=1 (with GROUP of a live server).
#   Smoke first:  MODEL=<merged SFT v2 repo> MAX_STEPS=2 TIMEOUT=1h bash competition/neon_brass/hf_jobs/launch_env_grpo_nb_v2.sh
#   Then the run: MODEL=<merged SFT v2 repo> MAX_STEPS=150 bash competition/neon_brass/hf_jobs/launch_env_grpo_nb_v2.sh
#   The dataset (the yaml's akshayrakheja/neon-brass-grpo-v2) is make_grpo_rows.py --ruleset v2 output from the frozen
#   pool (the game repo's docs/grpo_env.md, "Ruleset v2"); check its .manifest.json git sha against the game copy.
set -euo pipefail
: "${HF_TOKEN:?export HF_TOKEN first}"
: "${MODEL:?set MODEL to the merged SFT v2 checkpoint (a HF repo id or path)}"
CONFIG="${CONFIG:-competition/neon_brass/grpo/env-grpo-nb-v2-e2b.yaml}"
MAX_STEPS="${MAX_STEPS:-150}"
TIMEOUT="${TIMEOUT:-9h}"
GROUP="${GROUP:-nb-grpo-v2-$(date +%m%d%H%M)}"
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
        python competition/neon_brass/grpo_env/branch_service.py selftest --work-dir /tmp/nb_branch &&
        torchrun --nproc_per_node=1 competition/neon_brass/grpo/train_nb_env.py $CONFIG \
            --model_name_or_path=$MODEL --max_steps=$MAX_STEPS --output_dir=$OUTPUT_DIR \
            --rollout_server_url=http://\${HF_NETWORK_GROUP_PREFIX}vllm:8000;
        rc=\$?; cp -r /tmp/nb_branch/service_8765.log /tmp/nb_branch/logs $OUTPUT_DIR/ 2>/dev/null;
        python competition/neon_brass/hf_jobs/cancel_job.py $GROUP-vllm; exit \$rc'"
