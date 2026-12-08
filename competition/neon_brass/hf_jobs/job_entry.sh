#!/usr/bin/env bash
# Runs inside a Halo training image on HF Jobs. The image holds the Halo 1.3.0 release at /workspace (an editable
# install on PYTHONPATH=/workspace); the competition branch carries fixes after it that E2B needs (#411's audio-tower
# load, #412's FlexAttention tiles on 99 KiB cards) and this branch's own changes. So the job copies the mounted
# overlay (a git archive of this branch at /overlay/src) over the image's copy, then runs the command it is given.
#
#   bash /overlay/src/competition/neon_brass/hf_jobs/job_entry.sh <command...>
set -euo pipefail

for d in halo scripts jinja-templates launcher-configs examples tests competition; do
    if [ -d "/overlay/src/$d" ]; then
        rm -rf "/workspace/$d"
        cp -r "/overlay/src/$d" "/workspace/$d"
    fi
done
cd /workspace
echo "[job_entry] overlay $(cat /overlay/src/REVISION 2>/dev/null || echo unknown) on $(hostname); nvidia-smi:"
nvidia-smi --query-gpu=name,memory.total --format=csv,noheader || true
echo "[job_entry] vCPUs: $(nproc)"
exec "$@"
