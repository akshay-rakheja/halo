#!/bin/bash
# build_v2g.sh: split v2g from the Modal takeover rows (dagger_v2g) + split v2f replay. Every step checked; exits on failure.
set -euo pipefail
S=$SCRATCH
cd "${LANE:?set LANE to the neon-brass checkout}"
export MODAL_IMAGE_BUILDER_VERSION=2025.06
D=traces/dagger_v2g_rows
E=traces/eval_items_v2_build/items
V=traces/dev_items_v2_build/items
mkdir -p $D
log() { echo "[$(date +%H:%M:%S)] $*"; }
log "download rows"
rm -f $D/rows.jsonl.gz $D/result.json $D/takeovers.jsonl
uvx modal volume get --profile rhdeck nb-runs /takeovers/dagger_v2g/rows.jsonl.gz $D/ > /dev/null
uvx modal volume get --profile rhdeck nb-runs /takeovers/dagger_v2g/result.json $D/ > /dev/null
uvx modal volume get --profile rhdeck nb-runs /takeovers/dagger_v2g/takeovers.jsonl $D/ > /dev/null
gunzip -kf $D/rows.jsonl.gz
WANT=$(python3 -c "import json; print(json.load(open('$D/result.json'))['rows']['sha256'])")
GOT=$(shasum -a 256 $D/rows.jsonl | cut -d' ' -f1)
[ "$WANT" = "$GOT" ] || { log "rows sha256 mismatch $GOT != $WANT"; exit 1; }
log "rows ok: $(wc -l < $D/rows.jsonl) rows sha256 $GOT"
echo "$E/eval_v2.jsonl: $(shasum -a 256 $E/eval_v2.jsonl | cut -d' ' -f1)"
[ "$(shasum -a 256 $E/eval_v2.jsonl | cut -d' ' -f1)" = ff26cdee7f55e8636a32e61af865b2be0c4cbd87a46311abb2ef8981cb4dfc69 ]
[ "$(shasum -a 256 $V/dev_v2.jsonl | cut -d' ' -f1)" = ef6a778b8e5a73a00cf4aee17f454766d51d78da41589a52929f68ede753c6f7 ]
log "dedupe vs eval pool + eval_v2"
nice -n 5 python3 harness/halo_task/dedupe.py train --pool $E/pool_clean.jsonl $E/eval_v2.jsonl --train $D/rows.jsonl \
  --report $D/dedupe_eval.json --out-dir $D/clean_eval --near
log "dedupe vs dev pool + dev_v2"
nice -n 5 python3 harness/halo_task/dedupe.py train --pool $V/pool_clean.jsonl $V/dev_v2.jsonl --train $D/clean_eval/rows.jsonl \
  --report $D/dedupe_dev.json --out-dir $D/clean_eval_dev --near
log "mix"
python3 harness/hardbot/mix_v2f.py --hard $D/clean_eval_dev/rows.jsonl --replay traces/hardbot_v2f_rows/sft_v2f \
  --out-dir $D/sft_v2g --primary-tag dagger_v2g --replay-tag v2f_replay --replay-ratio 0.5 --max-hard-train 13000 \
  --val-seeds 2 --max-hard-val 400 --replay-val 200 --wait-share 0.15 --seed 0 > $D/mix.log
log "validate"
python3 harness/validate_sft.py --rules --ruleset v2 --allow-wait-only $D/sft_v2g/train.jsonl > $D/validate_train.log 2>&1
python3 harness/validate_sft.py --rules --ruleset v2 --allow-wait-only $D/sft_v2g/val.jsonl > $D/validate_val.log 2>&1
log "final dedupe check (train+val vs eval and dev pools, exact and near)"
python3 harness/halo_task/dedupe.py train --pool $E/pool_clean.jsonl $E/eval_v2.jsonl $V/pool_clean.jsonl $V/dev_v2.jsonl \
  --train $D/sft_v2g/train.jsonl $D/sft_v2g/val.jsonl --report $D/final_dedupe_check.json --near
python3 - <<'PY'
import json, sys
r = json.load(open("traces/dagger_v2g_rows/final_dedupe_check.json"))
print("final dedupe hits:", r["hits"], r["by_tick_band"])
sys.exit(1 if r["hits"] != 0 else 0)
PY
for f in train val; do python3 - $f <<'PY'
import json, sys
t = open(f"traces/dagger_v2g_rows/validate_{sys.argv[1]}.log").read()
print(sys.argv[1], t[:400].replace("\n", " "))
PY
done
log "token lengths"
uv run --no-project --with transformers --with jinja2 python3 $S/token_lengths.py $D/sft_v2g/train.jsonl $D/sft_v2g/val.jsonl > $D/token_lengths.log 2>/dev/null
cat $D/token_lengths.log
log "BUILD DONE"
