"""Neon Brass decision eval: one command that scores a model on held-out game decisions.

    python eval.py --model google/gemma-4-E2B-it --items eval.jsonl --seeds 0 1 2
    python eval.py --backend openai --base-url http://127.0.0.1:18080 --items eval.jsonl --seeds 0

Items come from items.py (a local path, or hf://<dataset repo>/<file> for a public HuggingFace dataset).
For each seed every item's prompt is sent once with the game's tool schema; replies are scored by
score.py. Prints one JSON object: per-seed metrics, their mean and spread, and the headline
`agreement`. --out also writes every reply and its score.

The tool list follows the items' ruleset: tools.json (v1) or tools_v2.json (v2, game/ai/tools_v2.json). An item
file that mixes rulesets is refused. A v2 run adds "ruleset": "v2" to the printed JSON; v1 output is unchanged.
"""
from __future__ import annotations

import argparse
import importlib
import json
import statistics
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from items import check_rules_only, items_ruleset, read_jsonl, without_advisor  # noqa: E402
from score import aggregate, load_tools, score_item, tools_by_name  # noqa: E402

METRICS = ("agreement", "valid_call_rate", "clean_rate", "parse_rate", "plan_rate")


def tools_for(items: list[dict]) -> tuple[str, list[dict]]:
    """(ruleset, tool list) of an item file; a file that mixes rulesets, or holds a v2 item whose prompt is not
    rules-only, is refused."""
    try:
        rs = items_ruleset(items)
        check_rules_only(items)
    except ValueError as e:
        raise SystemExit(f"eval: {e}")
    return rs, load_tools(rs)


def load_items(spec: str) -> list[dict]:
    if spec.startswith("hf://"):
        repo, _, fname = spec[len("hf://"):].partition(":")
        hub = importlib.import_module("huggingface_hub")
        spec = hub.hf_hub_download(repo_id=repo, filename=fname or "eval.jsonl", repo_type="dataset")
    return read_jsonl(spec)


def build_backend(a):
    if a.backend == "openai":
        mod = importlib.import_module("backend_openai")
        return mod.Backend(a.base_url, a.model, a.temperature, a.max_new_tokens, a.parallel)
    mod = importlib.import_module("backend_hf")
    return mod.Backend(a.model, a.temperature, a.max_new_tokens, a.batch_size)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--model", default="google/gemma-4-E2B-it", help="HF model id or path (or the served model name)")
    ap.add_argument("--items", required=True)
    ap.add_argument("--seeds", type=int, nargs="+", default=[0, 1, 2])
    ap.add_argument("--backend", choices=("hf", "openai"), default="hf")
    ap.add_argument("--base-url", default="http://127.0.0.1:18080")
    ap.add_argument("--temperature", type=float, default=0.7)
    ap.add_argument("--max-new-tokens", type=int, default=384)
    ap.add_argument("--batch-size", type=int, default=16, help="hf backend")
    ap.add_argument("--parallel", type=int, default=1, help="openai backend: concurrent requests")
    ap.add_argument("--limit", type=int, default=None, help="score only the first N items")
    ap.add_argument("--out", default=None, help="write replies + per-item scores (JSONL)")
    ap.add_argument("--no-advisor", action="store_true", help="drop the ADVISOR block from each prompt (advisor off)")
    a = ap.parse_args(argv)

    items = load_items(a.items)
    ruleset, tools = tools_for(items)
    items = items[: a.limit]
    spec = tools_by_name(tools)
    backend = build_backend(a)
    per_seed, dump = {}, []
    for seed in a.seeds:
        t0 = time.time()
        prompts = [without_advisor(it["messages"]) if a.no_advisor else it["messages"] for it in items]
        replies = backend.generate(prompts, tools, seed)
        rows = [score_item(it, rp, spec) for it, rp in zip(items, replies)]
        per_seed[seed] = dict(aggregate(rows), seconds=round(time.time() - t0, 1))
        dump += [dict(r, seed=seed, reply=rp) for r, rp in zip(rows, replies)]
        print(f"seed {seed}: " + " ".join(f"{m}={per_seed[seed][m]}" for m in METRICS), file=sys.stderr)
    summary = {m: round(statistics.mean(s[m] for s in per_seed.values()), 4) for m in METRICS}
    spread = {m: round(statistics.pstdev([s[m] for s in per_seed.values()]), 4) for m in METRICS}
    out = {"model": a.model, "backend": a.backend, "advisor": not a.no_advisor, "items": len(items), "seeds": a.seeds,
           "agreement": summary["agreement"], "mean": summary, "std": spread, "per_seed": per_seed}
    if ruleset != "v1":
        out = {"ruleset": ruleset, **out}
    if a.out:
        Path(a.out).parent.mkdir(parents=True, exist_ok=True)
        with open(a.out, "w") as f:
            for r in dump:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
    print(json.dumps(out, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
