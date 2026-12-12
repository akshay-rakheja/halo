#!/usr/bin/env bash
# One command for the Neon Brass GRPO v2 run on Modal (#50): stages this branch's overlay (git archive of HEAD) and runs
# nb_grpo_modal.py::smoke or ::full detached on H100:2 with reward mix a (0.2 format / 0.1 agreement / 0.7 game) or
# b (0.2 / 0.5 / 0.3). The mix is required: the 2026-12-12 reward probe found the game term does not tell the
# teacher's move from a wait (the game repo's harness/batches/grpo_v2_record/README.md), so b is the probe's pick.
#   bash competition/neon_brass/modal/launch_grpo_v2.sh smoke b      # 3 steps, 50 min cap (~$8.8 at most, ~25 min expected)
#   bash competition/neon_brass/modal/launch_grpo_v2.sh full b       # 80 steps, 6 h cap (~$63 at most)
# Optional env: MODEL (a merged model dir on the volume; default the SFT v2e c540 merge), STEPS, OUT (the run's folder
# under /mnt/nb/outputs), LANE_TAR + LANE_SHA256 (the game repo export, stage_lane.sh), DATA + DATA_SHA256.
# The defaults below are the export and rows checked on Linux on 2026-12-12 (the game repo's
# harness/batches/grpo_v2_record/README.md). Commit this branch first: the overlay is HEAD.
set -euo pipefail
mode="${1:?usage: launch_grpo_v2.sh smoke|full a|b}"
mix="${2:?usage: launch_grpo_v2.sh smoke|full a|b (the reward mix)}"
case "$mode" in smoke|full) ;; *) echo "mode must be smoke or full" >&2; exit 2;; esac
case "$mix" in a|b) ;; *) echo "mix must be a or b" >&2; exit 2;; esac
root="$(git rev-parse --show-toplevel)"
cd "$root"
MODEL="${MODEL:-/mnt/nb/merged/neon-brass-e2b-sft-v2e-c540}"
LANE_TAR="${LANE_TAR:-/mnt/nb/code/grpo_v2/lane-fbffff1bbbe8-dirty.tar}"
LANE_SHA256="${LANE_SHA256:-e06bb4e60880e128a64181a623999aaf32b27f3087a5e4cd7c078b9f09083ee6}"
DATA="${DATA:-/mnt/nb/data/grpo_v2/train.jsonl}"
DATA_SHA256="${DATA_SHA256:-fa9da04fecb5c064bac1607c9b1acb0a9d7b8106ee8d15ac0a0ab55c1fbdbe42}"
suffix=""; [ "$mode" = smoke ] && suffix="-smoke"
OUT="${OUT:-grpo-v2$mix$suffix-$(date +%m%d%H%M)}"
if [ -n "$(git status --porcelain -- competition/neon_brass/modal competition/neon_brass/hf_jobs)" ]; then
    echo "uncommitted changes under competition/neon_brass/modal or hf_jobs: the overlay is HEAD; commit first" >&2
    exit 2
fi
overlay="$(mktemp -d)/overlay"
bash competition/neon_brass/hf_jobs/stage_overlay.sh "$overlay" >/dev/null
echo "[launch_grpo_v2] $mode mix $mix model $MODEL out /mnt/nb/outputs/$OUT overlay $(cat "$overlay/REVISION")"
NB_OVERLAY="$overlay" MODAL_IMAGE_BUILDER_VERSION=2025.06 uvx modal run --detach --profile rhdeck \
    "competition/neon_brass/modal/nb_grpo_modal.py::$mode" \
    --config "competition/neon_brass/modal/grpo-v2$mix-modal-e2b.yaml" --model "$MODEL" --out "$OUT" \
    --lane-tar "$LANE_TAR" --lane-sha256 "$LANE_SHA256" --data "$DATA" --data-sha256 "$DATA_SHA256" \
    ${STEPS:+--max-steps "$STEPS"}
