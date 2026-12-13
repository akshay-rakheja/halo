"""The GRPO state pool (the game repo's harness/grpo_env/build_pool.py output) to env-GRPO rows for nb_env.

python3 competition/neon_brass/grpo/make_grpo_rows.py POOL_DIR --out grpo.jsonl [--exclude eval.jsonl] [--n 0 --seed 0]
    [--ruleset v2]

Each row is {"prompt": [user turn], "nb_system": <system prompt>, "nb_item": <item JSON>}: the trainer hands an
environment only the last user turn, so the system prompt rides in a context field. The item keeps what the branch
service needs (id, tick, player, prompt_opts, state, reference_intent) and carries its source match inline
(POOL_DIR/sources/<match>.source.json, ~1 KB: the match config and its hash checkpoints), so a row is self-contained;
its prompt messages are dropped, being in the row already. Pool states must come from training seeds: a row on a
reserved eval seed (eval_split.json, 900000-909999) stops the build, and items whose id is in an --exclude file are
dropped.

Ruleset v2 (--ruleset v2; the pool's rows say which ruleset they are): every row must be a v2 row recorded with the
rules-only prompt (prompt_opts rules on, advisor off: no procedure in the prompt), with one system prompt for the
whole set (the game's v2 rules prompt, byte for byte), from one game commit (a pool only restores on the game code
that recorded it), and with its exact valid build tiles (state.placement, which build_pool.py attaches from the sim;
the v2 scorer has no listed-spot fallback). The build stops on any of these. Next to --out it writes
OUT.manifest.json: rows, matches, seeds, ruleset, the system prompt's sha256, the pool's git shas and the tool list,
so the training config can be checked against the data.
"""

import argparse
import hashlib
import json
import random
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "halo_task"))
sys.path.insert(0, str(HERE.parent))

import score as nb_score  # noqa: E402
from common import is_eval_seed  # noqa: E402
import items as nb_items  # noqa: E402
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


def check_rules_only(items: list[dict], ruleset: str) -> dict:
    """The --ruleset checks: every item of that ruleset, rules-only prompt, one system prompt, one game commit.
    Returns the manifest fields they establish; raises SystemExit on the first violation."""
    systems, shas = Counter(), Counter()
    for it in items:
        rs = nb_score.item_ruleset(it)
        if rs != ruleset:
            raise SystemExit(f"{it['id']}: a ruleset {rs} row in a {ruleset} build")
        if ruleset == "v2":
            try:   # a v2 row carries its exact valid build tiles (state.placement, build_pool.py); none: refused
                nb_items.item_ruleset(it)
            except ValueError as e:
                raise SystemExit(str(e)) from None
        opts = it.get("prompt_opts") or {}
        if ruleset == "v2" and (not opts.get("rules") or opts.get("advisor")):
            raise SystemExit(f"{it['id']}: not the rules-only prompt (prompt_opts {opts}); v2 rows carry no advisor")
        systems[hashlib.sha256(it["messages"][0]["content"].encode()).hexdigest()] += 1
        shas[str(it.get("git_sha", ""))] += 1
    if len(systems) > 1:
        raise SystemExit(f"the rows carry {len(systems)} different system prompts {dict(systems)}; one prompt per set")
    known = {s for s in shas if s not in ("", "unknown")}
    if len(known) > 1:
        raise SystemExit(f"the pool mixes game commits {sorted(known)}; a pool only restores on the code that recorded it")
    return {"system_sha256": next(iter(systems), ""), "git_sha": dict(shas)}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("pool_dir", help="a build_pool.py output: pool.jsonl + sources/")
    ap.add_argument("--exclude", action="append", default=[], help="item files whose ids are dropped (the eval set)")
    ap.add_argument("--out", required=True)
    ap.add_argument("--n", type=int, default=0, help="rows to keep, drawn at random (0 = all)")
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--ruleset", choices=sorted(nb_score.TOOL_FILES), default=None,
                    help="require every row to be of this ruleset (v2: also rules-only, one system prompt, one commit)")
    args = ap.parse_args(argv)
    pool_dir = Path(args.pool_dir)
    excluded = {item["id"] for path in args.exclude for item in read_jsonl(path)}
    items = [item for item in read_jsonl(pool_dir / "pool.jsonl") if item["id"] not in excluded]
    if args.n:
        items = random.Random(args.seed).sample(items, min(args.n, len(items)))
    if not items:
        raise SystemExit(f"{pool_dir}: no rows")
    manifest = check_rules_only(items, args.ruleset) if args.ruleset else {}
    cache: dict = {}
    rows = [row(item, source(pool_dir, item, cache)) for item in items]
    seeds = sorted({json.loads(r["nb_item"])["seed"] for r in rows})
    n = write_jsonl(args.out, rows)
    if args.ruleset:
        tools = nb_score.load_tools(args.ruleset)
        manifest.update({"rows": n, "matches": len(cache), "seeds": [seeds[0], seeds[-1]], "ruleset": args.ruleset,
                         "excluded_ids": len(excluded), "pool_dir": str(pool_dir),
                         "tools": [t["function"]["name"] for t in tools],
                         "phases": dict(Counter(it.get("phase", "") for it in items)),
                         "factions": dict(Counter(it.get("faction", "") for it in items))})
        Path(str(args.out) + ".manifest.json").write_text(json.dumps(manifest, indent=1) + "\n")
    sys.stdout.write(
        f"{n} rows from {len(cache)} matches, seeds {seeds[0]}-{seeds[-1]} ({len(excluded)} ids excluded)"
        + (f", ruleset {args.ruleset}, system sha256 {manifest['system_sha256'][:12]}" if args.ruleset else "") + "\n"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
