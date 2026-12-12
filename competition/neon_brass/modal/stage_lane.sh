#!/usr/bin/env bash
# Stages the game repo's code for nb_grpo_modal.py: `git archive <commit> game harness` of the neon-brass checkout,
# as a tarball on the nb-runs volume at /code/grpo_v2/lane-<sha12>.tar, and prints its volume path and sha256.
# The GRPO container unpacks it at /nb/lane (the v2 game, the branch service with the playback server, the v2 env).
#   bash competition/neon_brass/modal/stage_lane.sh /path/to/neon-brass-checkout [COMMIT]
# The commit must be clean in game/, harness/grpo_env/ and harness/grpo_halo/ (what the run executes), unless
# ALLOW_DIRTY=1, in which case those three folders are taken from the working tree on top of the archive (the tarball
# name then ends in -dirty, and the list of overlaid files is printed).
set -euo pipefail
lane="${1:?usage: stage_lane.sh NEON_BRASS_CHECKOUT [COMMIT]}"
commit="${2:-HEAD}"
sha="$(git -C "$lane" rev-parse "$commit")"
tmp="$(mktemp -d)"
git -C "$lane" archive "$sha" game harness | tar -x -C "$tmp"
dirty="$(git -C "$lane" status --porcelain -- game harness/grpo_env harness/grpo_halo | grep -v '__pycache__' || true)"
tag="${sha:0:12}"
if [ -n "$dirty" ]; then
    if [ "${ALLOW_DIRTY:-0}" != 1 ]; then
        echo "uncommitted changes in the run's code (commit them, or ALLOW_DIRTY=1):" >&2; echo "$dirty" >&2; exit 2
    fi
    echo "overlaying the working tree's files:"; echo "$dirty"
    (cd "$lane" && git ls-files -co --exclude-standard -- game harness/grpo_env harness/grpo_halo \
        | grep -v '__pycache__' | tar -cf - -T -) | tar -x -C "$tmp"
    tag="$tag-dirty"
fi
echo "$sha" > "$tmp/LANE_REVISION"
out="$(mktemp -d)/lane-$tag.tar"
tar -cf "$out" -C "$tmp" .
sum="$(shasum -a 256 "$out" | cut -d' ' -f1)"
MODAL_IMAGE_BUILDER_VERSION=2025.06 uvx modal volume put --force nb-runs "$out" "/code/grpo_v2/lane-$tag.tar" --profile rhdeck >/dev/null
echo "local_tar=$out"
echo "lane_tar=/mnt/nb/code/grpo_v2/lane-$tag.tar"
echo "lane_sha256=$sum"
