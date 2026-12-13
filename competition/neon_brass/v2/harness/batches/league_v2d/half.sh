#!/bin/bash
# usage: half.sh h1|h2 RUN_ID -- local shard, wait for the cloud jobs, collect with the determinism gate
set -u
cd "$(dirname "$0")/../../.."
R=traces/league_v2d_run; T=$1; RUN=$2; L=$R/league_v2d_$T.ledger.json
hfb() { uv run --quiet --with huggingface_hub python3 harness/cloud/hf_batch.py "$@"; }
hfb run-local $L --run $RUN --parallel 8 > $R/${T}_local.log 2>&1
echo "local exit $?"; tail -2 $R/${T}_local.log
hfb status $L --run $RUN --wait > $R/${T}_status.log 2>&1
echo "status exit $?"; tail -3 $R/${T}_status.log
hfb collect $L --run $RUN --out $R/$T > $R/${T}_collect.log 2>&1
echo "collect exit $?"; grep -E "merged|determinism gate|cost|missing|failed|problem" $R/${T}_collect.log | tail -8
