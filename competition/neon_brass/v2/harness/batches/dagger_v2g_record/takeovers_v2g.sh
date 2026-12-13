#!/bin/bash
cd "${LANE:?set LANE to the neon-brass checkout}"
NB_CODE=$SCRATCH/code_ff3a0ed78ca94e8ec6a018096285bf46d41c56bd NB_GIT_SHA=ff3a0ed78ca94e8ec6a018096285bf46d41c56bd MODAL_IMAGE_BUILDER_VERSION=2025.06 uvx modal run --profile rhdeck harness/cloud/modal_takeovers.py   --run dagger_v2g_student --batch-id dagger_v2g_student --name dagger_v2g --parallel 60 < /dev/null 2>&1 > $SCRATCH/takeovers_v2g.log
echo "exit $?" >> $SCRATCH/takeovers_v2g.log
