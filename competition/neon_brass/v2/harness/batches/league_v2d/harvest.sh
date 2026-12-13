#!/bin/bash
# usage: harvest.sh h1|h2 -- harvest one half's winning recorded-seat turns into rows_<half>.jsonl.gz
# Runs `variant_league.py harvest` from `git archive e1848e0` (the frozen tree; docs/data-v2.md "final validation ...
# on a copy of the repo at the exact final commit"). --min-opp-elo 0 here: the 1000 cut is applied once, by the final
# select over both halves with the ratings of all 20k games (select re-checks the opponent's rating and rewrites
# opponent_elo). Output goes through a FIFO into gzip: plain rows would be ~32 GB a half (~50x compressible: every row
# repeats the 9.7k-char system prompt). Writes .tmp first; the final name appears only if harvest and gzip both succeed.
set -euo pipefail
T=$1
SHA=e1848e0031da5a2d842fff9638cf2f0f15688bcf
REPO=$(cd "$(dirname "$0")/../../.." && pwd)
R=$REPO/traces/league_v2d_run
P=${FROZEN_DIR:-$R/frozen_e1848e0}   # git archive of the frozen commit (the run used a scratch dir)
[ -f $P/harness/variant_league.py ] || { mkdir -p $P; git -C $REPO archive $SHA game harness | tar -x -C $P; }
cd $P
python3 harness/variant_league.py rate --out $P/ratings_$T.json $R/league_v2d_$T.json $R/$T/league_v2d > $P/rate_$T.log 2>&1
OUT=$R/rows_$T.jsonl.gz
FIFO=$P/rows_$T.fifo
rm -f $FIFO $OUT.tmp; mkfifo $FIFO
gzip -6 < $FIFO > $OUT.tmp &
GZ=$!
python3 harness/variant_league.py harvest --min-opp-elo 0 --keep-wait-only --out $FIFO \
    $R/league_v2d_$T.json $P/ratings_$T.json $R/$T/league_v2d > $R/harvest_$T.log 2>&1
wait $GZ
rm -f $FIFO
gzip -t $OUT.tmp
mv $OUT.tmp $OUT
echo "harvest $T done: $(tail -1 $R/harvest_$T.log)"
ls -la $OUT
