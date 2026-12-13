#!/bin/bash
# usage: finish.sh CUT NAME -- after both halves are collected, audited and harvested (rows_h1/h2.jsonl.gz):
# ratings over all 20k games, select (opponent rated >= CUT, 150 rows per variant, factions balanced), whole-game val split
# (2.5%), validate_sft on train and val, check_rows (sha, splits, seats, caps, balance, duplicates) + distribution.
# select.log, split.log, validate_*.log, check_rows.log and report.json go in the output dir. Runs from `git archive e1848e0` (docs/data-v2.md: final validation on a copy at the exact final commit).
set -euo pipefail
SHA=e1848e0031da5a2d842fff9638cf2f0f15688bcf
SEED=1211
CUT=$1      # --min-opp-elo of the final select (the plan's 1000, or an alternative put to Akshay)
NAME=$2     # output dir under the run dir
REPO=$(cd "$(dirname "$0")/../../.." && pwd)
R=$REPO/traces/league_v2d_run
P=${FROZEN_DIR:-$R/frozen_e1848e0}   # git archive of the frozen commit (the run used a scratch dir)
O=$R/$NAME
cd $P
mkdir -p $O
echo "1. rate (20k games)"
[ -f $R/ratings.json ] || python3 harness/variant_league.py rate --out $R/ratings.json $R/league_v2d_h1.json $R/h1/league_v2d \
    $R/league_v2d_h2.json $R/h2/league_v2d > $R/rate.log 2>&1
python3 -c "import json;d=json.load(open('$R/ratings.json'));print('  games', d['games'], 'ruleset', d.get('ruleset'), 'rated', len(d['ratings']))"
echo "2. select"
[ -f $R/rows_all.jsonl.gz ] || { cat $R/rows_h1.jsonl.gz $R/rows_h2.jsonl.gz > $R/rows_all.jsonl.gz.tmp && mv $R/rows_all.jsonl.gz.tmp $R/rows_all.jsonl.gz; }
python3 harness/variant_league.py select --min-opp-elo $CUT --cap-per-variant 150 --balance-factions --keep-wait-only \
    --seed $SEED --out $O/selected.jsonl $R/league_v2d_h1.json,$R/league_v2d_h2.json $R/ratings.json $R/rows_all.jsonl.gz \
    > $O/select.log 2>&1
tail -1 $O/select.log
echo "3. split (whole games, 2.5% val; every row kept: cap 0, wait share 1)"
python3 harness/sft_mix.py --source league=$O/selected.jsonl:0:1 --wait-share 1 --val-frac 0.025 --seed $SEED \
    --out-dir $O > $O/split.log 2>&1
tail -1 $O/split.log
echo "4. validate_sft"
for s in train val; do
    python3 harness/validate_sft.py --ruleset v2 --rules --allow-wait-only $O/$s.jsonl > $O/validate_$s.log 2>&1 \
        || { echo "  $s: VALIDATION FAILED"; tail -5 $O/validate_$s.log; exit 1; }
    # (no "$(...)" with nested quotes here: macOS /bin/bash 3.2 brace-expands inside them)
    python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print("  "+sys.argv[2]+": valid",{k:d[k] for k in ("rows","ok","error_rows","distinct_system_prompts","wait_only_rows","duplicate_rows","sides","max_row_chars")})' $O/validate_$s.log $s
done
echo "5. check_rows"
python3 $REPO/harness/batches/league_v2d/check_rows.py $SHA $O/train.jsonl $O/val.jsonl $R/league_v2d_h1.json $R/league_v2d_h2.json \
    --min-opp-elo $CUT --cap 150 --json $O/report.json > $O/check_rows.log 2>&1 \
    && echo "  ROWS CHECK PASS" || { echo "  ROWS CHECK FAILED"; tail -3 $O/check_rows.log; exit 1; }
echo "6. hashes"
( cd $O && shasum -a 256 train.jsonl val.jsonl selected.jsonl ) | tee $O/SHA256SUMS
ls -la $O
