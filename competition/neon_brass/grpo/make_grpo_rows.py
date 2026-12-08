"""Decision items (halo_task/items.py build or generate) to env-GRPO rows for nb_env.

python3 competition/neon_brass/grpo/make_grpo_rows.py pool.jsonl --exclude eval.jsonl --out grpo.jsonl

Each row is {"prompt": [user turn], "nb_system": <system prompt>, "nb_item": <item JSON>}: the trainer hands an
environment only the last user turn, so the system prompt rides in a context field. Items whose id is in an
--exclude file (the eval set) are dropped, and so are items on the reserved eval seeds, which build already skips.
"""

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "halo_task"))

from items import read_jsonl, write_jsonl  # noqa: E402


def row(item: dict) -> dict:
    system, user = item["messages"][0], item["messages"][-1]
    if system["role"] != "system" or user["role"] != "user":
        raise ValueError(f"{item['id']}: expected [system, user] messages")
    return {"prompt": [user], "nb_system": system["content"], "nb_item": json.dumps(item)}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("items")
    ap.add_argument("--exclude", action="append", default=[])
    ap.add_argument("--out", required=True)
    args = ap.parse_args(argv)
    excluded = {item["id"] for path in args.exclude for item in read_jsonl(path)}
    rows = [row(item) for item in read_jsonl(args.items) if item["id"] not in excluded]
    sys.stdout.write(f"{write_jsonl(args.out, rows)} rows ({len(excluded)} ids excluded)\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
