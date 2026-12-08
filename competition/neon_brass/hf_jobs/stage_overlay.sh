#!/usr/bin/env bash
# Stages the overlay a job mounts at /overlay: a git archive of HEAD (committed code only) under src/, plus data/.
#   bash competition/neon_brass/hf_jobs/stage_overlay.sh OUT_DIR
set -euo pipefail
out="${1:?usage: stage_overlay.sh OUT_DIR}"
root="$(git rev-parse --show-toplevel)"
rm -rf "$out" && mkdir -p "$out/src" "$out/data"
git -C "$root" archive HEAD halo scripts jinja-templates launcher-configs examples tests competition \
    | tar -x -C "$out/src"
git -C "$root" rev-parse HEAD > "$out/src/REVISION"
python3 "$root/competition/neon_brass/hf_jobs/make_math_smoke.py" "$out/data/math_smoke"
du -sh "$out"
