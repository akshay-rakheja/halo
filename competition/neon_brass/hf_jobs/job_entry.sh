#!/usr/bin/env bash
# Runs inside a Halo training image on HF Jobs. The image holds the Halo 1.3.0 release at /workspace (an editable
# install on PYTHONPATH=/workspace); the competition branch carries fixes after it that E2B needs (#411's audio-tower
# load, #412's FlexAttention tiles on 99 KiB cards) and this branch's own changes. So the job copies the mounted
# overlay (a git archive of this branch, /overlay/src.tar) over the image's copy, then runs the command it is given.
#
#   bash /overlay/job_entry.sh <command...>
set -euo pipefail

src=$(mktemp -d)
cp /overlay/src.tar "$src/src.tar" && tar -xf "$src/src.tar" -C "$src" && rm "$src/src.tar"
for d in "$src"/*/; do
    d=$(basename "$d")
    rm -rf "/workspace/$d"
    mv "$src/$d" "/workspace/$d"
done
cd /workspace
echo "[job_entry] overlay $(cat /overlay/REVISION) on $(hostname); nvidia-smi:"
nvidia-smi --query-gpu=name,memory.total --format=csv,noheader || true
echo "[job_entry] vCPUs: $(nproc)"
exec "$@"
