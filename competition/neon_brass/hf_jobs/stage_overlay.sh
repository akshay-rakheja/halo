#!/usr/bin/env bash
# Stages the overlay a job mounts at /overlay: a git archive of HEAD (committed code only) as src.tar, plus data/ and
# the entry script. One tarball, since a bucket mount reads each small file over the network.
#   bash competition/neon_brass/hf_jobs/stage_overlay.sh OUT_DIR
set -euo pipefail
out="${1:?usage: stage_overlay.sh OUT_DIR}"
root="$(git rev-parse --show-toplevel)"
rm -rf "$out" && mkdir -p "$out/data"
git -C "$root" archive -o "$out/src.tar" HEAD halo scripts jinja-templates launcher-configs examples tests competition
git -C "$root" rev-parse HEAD > "$out/REVISION"
cp "$root/competition/neon_brass/hf_jobs/job_entry.sh" "$out/job_entry.sh"
python3 "$root/competition/neon_brass/hf_jobs/make_math_smoke.py" "$out/data/math_smoke"
du -sh "$out"
