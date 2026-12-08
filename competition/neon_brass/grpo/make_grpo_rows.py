"""The GRPO state pool (the game repo's harness/grpo_env/build_pool.py output) to env-GRPO rows for nb_env.

python3 competition/neon_brass/grpo/make_grpo_rows.py POOL_DIR --out grpo.jsonl [--exclude eval.jsonl] [--n 0 --seed 0]

Each row is {"prompt": [user turn], "nb_system": <system prompt>, "nb_item": <item JSON>}: the trainer hands an
environment only the last user turn, so the system prompt rides in a context field. The item keeps what the branch
service needs (id, tick, player, prompt_opts, state, reference_intent) and carries its source match inline
(POOL_DIR/sources/<match>.source.json, ~1 KB: the match config and its hash checkpoints), so a row is self-contained;
its prompt messages are dropped, being in the row already. Pool states must come from training seeds: a row on a
reserved eval seed (eval_split.json, 900000-909999) stops the build, and items whose id is in an --exclude file are
dropped.
"""

import argparse
import json
import random
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "halo_task"))
sys.path.insert(0, str(HERE.parent))

from common import is_eval_seed  # noqa: E402
from items import read_jsonl, write_jsonl  # noqa: E402

# Local paths of the machine that recorded the match: the branch server ignores them.
SOURCE_DROP = ("trace", "trace_path", "replay_path")


def source(pool_dir: Path, item: dict, cache: dict) -> dict:
    rel = item["match"]
    if rel not in cache:
        src = json.loads((pool_dir / rel).read_text())
        cfg = {k: v for k, v in src.get("config", {}).items() if k not in SOURCE_DROP}
        cache[rel] = {**{k: v for k, v in src.items() if k not in SOURCE_DROP}, "config": cfg}
    src = cache[rel]
    seeds = {int(item["seed"]), int(src["seed"]), int(src["config"].get("seed", src["seed"]))}
    if len(seeds) != 1 or any(is_eval_seed(s) for s in seeds):
        raise SystemExit(f"{item['id']}: seeds {sorted(seeds)} disagree or are reserved for evaluation")
    return src


def row(item: dict, src: dict) -> dict:
    system, user = item["messages"][0], item["messages"][-1]
    if system["role"] != "system" or user["role"] != "user":
        raise ValueError(f"{item['id']}: expected [system, user] messages")
    nb_item = {k: v for k, v in item.items() if k != "messages"}
    nb_item["source"] = src
    return {"prompt": [user], "nb_system": system["content"], "nb_item": json.dumps(nb_item, separators=(",", ":"))}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("pool_dir", help="a build_pool.py output: pool.jsonl + sources/")
    ap.add_argument("--exclude", action="append", default=[], help="item files whose ids are dropped (the eval set)")
    ap.add_argument("--out", required=True)
    ap.add_argument("--n", type=int, default=0, help="rows to keep, drawn at random (0 = all)")
    ap.add_argument("--seed", type=int, default=0)
    args = ap.parse_args(argv)
    pool_dir = Path(args.pool_dir)
    excluded = {item["id"] for path in args.exclude for item in read_jsonl(path)}
    items = [item for item in read_jsonl(pool_dir / "pool.jsonl") if item["id"] not in excluded]
    if args.n:
        items = random.Random(args.seed).sample(items, min(args.n, len(items)))
    cache: dict = {}
    rows = [row(item, source(pool_dir, item, cache)) for item in items]
    seeds = sorted({json.loads(r["nb_item"])["seed"] for r in rows})
    sys.stdout.write(
        f"{write_jsonl(args.out, rows)} rows from {len(cache)} matches, seeds {seeds[0]}-{seeds[-1]} "
        f"({len(excluded)} ids excluded)\n"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
