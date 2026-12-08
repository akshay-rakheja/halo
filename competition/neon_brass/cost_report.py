#!/usr/bin/env python3
"""API cost of LLM players in traces, from the token counts each decision records.

Usage:
    python3 harness/cost_report.py traces/overnight_claude            # dir(s) or .jsonl files
    python3 harness/cost_report.py traces/x --json

Per match and in total: decisions, input / cache read / cache write / output tokens, dollars,
dollars per decision and per wall-clock hour. Output tokens include thinking. Prices are USD per
million tokens (Anthropic list prices; cache writes at the 5-minute rate, 1.25x input). Local
models cost $0. Edit PRICES when prices change.
"""
from __future__ import annotations

import argparse
import json
import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from common import iter_trace_files, read_jsonl  # noqa: E402

# model id prefix -> (input, output, cache_read, cache_write_5m), USD per 1M tokens
PRICES = {
    "claude-sonnet-5-5": (2.00, 10.00, 0.10, 2.50),
    "claude-sonnet-5": (2.00, 10.00, 0.20, 2.50),
    "claude-opus-5-5": (4.00, 20.00, 0.20, 5.00),
    "claude-haiku-5-5": (0.10, 0.50, 0.01, 0.125),
    "claude-fable-5-2": (8.00, 40.00, 0.20, 10.00),
    # OpenRouter (its models API, 2026-12-08: same as Anthropic list prices). Decisions also record
    # OpenRouter's own charge (tokens.cost_usd), reported as "billed".
    "anthropic/claude-sonnet-5.5": (2.00, 10.00, 0.10, 2.50),
    "anthropic/claude-opus-5.5": (4.00, 20.00, 0.20, 5.00),
    "anthropic/claude-haiku-5.5": (0.10, 0.50, 0.01, 0.125),
    # Nebius Token Factory (third-party read of its public price list, 2026-11-16; no cache-write charge)
    "deepseek-ai/DeepSeek-V4.1-Flash-1017-fast": (0.60, 2.40, 0.012, 0.0),
    "deepseek-ai/DeepSeek-V4.1-Flash-1017": (0.30, 1.20, 0.006, 0.0),
    "deepseek-ai/DeepSeek-V4-Pro-0813": (1.32, 3.96, 0.04, 0.0),
    "zai-org/GLM-5.4": (1.40, 4.40, 0.26, 0.0),
    "openai/gpt-oss-120b": (0.15, 0.60, 0.10, 0.0),
    "Qwen/Qwen3.8-27B": (0.45, 3.00, 0.10, 0.0),
}


def price_for(model: str):
    for k in sorted(PRICES, key=len, reverse=True):
        if model.startswith(k):
            return PRICES[k]
    return None


def match_costs(path: Path) -> dict | None:
    start, end, per = None, None, defaultdict(lambda: defaultdict(float))
    for d in read_jsonl(path):
        t = d.get("type")
        if t == "match_start":
            start = d
        elif t == "match_end":
            end = d
        elif t == "decision" and d.get("controller") in ("llm", "remote_api"):
            pm = d.get("prompt_meta") or {}
            key = (int(d.get("player", 0)), str(pm.get("model", "?")))
            tk = d.get("tokens") or {}
            a = per[key]
            a["decisions"] += 1
            a["input"] += tk.get("prompt", 0)
            a["output"] += tk.get("completion", 0)
            a["cache_read"] += tk.get("cache_read", 0)
            a["cache_write"] += tk.get("cache_write", 0)
            a["billed"] += tk.get("cost_usd", 0.0)
            a["errors"] += 1 if (d.get("raw") or {}).get("error") else 0
    if start is None:
        return None
    seats = []
    for (p, model), a in sorted(per.items()):
        pr = price_for(model)
        usd = None
        if pr:
            usd = (a["input"] * pr[0] + a["output"] * pr[1] + a["cache_read"] * pr[2] + a["cache_write"] * pr[3]) / 1e6
        billed = a.pop("billed", 0.0)
        seats.append({"player": p, "model": model, **{k: int(v) for k, v in a.items()},
                      "billed_usd": round(billed, 4) if billed else None,
                      "usd": None if usd is None else round(usd, 4),
                      "usd_per_decision": None if usd is None or not a["decisions"] else round(usd / a["decisions"], 5)})
    wall_s = (end or {}).get("wall_ms", 0) / 1000.0
    total = sum(s["usd"] or 0 for s in seats)
    return {"match_id": start.get("match_id", path.stem), "finished": end is not None,
            "winner": (end or {}).get("winner"), "ticks": (end or {}).get("ticks"), "wall_s": round(wall_s, 1),
            "usd": round(total, 4), "usd_per_hour": round(total / wall_s * 3600, 2) if wall_s else None, "seats": seats}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    rows = [r for r in (match_costs(f) for f in iter_trace_files(a.paths)) if r]
    tot = {"matches": len(rows), "usd": round(sum(r["usd"] for r in rows), 4),
           "decisions": sum(s["decisions"] for r in rows for s in r["seats"]),
           "wall_s": round(sum(r["wall_s"] for r in rows), 1)}
    tot["usd_per_match"] = round(tot["usd"] / len(rows), 4) if rows else 0
    tot["usd_per_decision"] = round(tot["usd"] / tot["decisions"], 5) if tot["decisions"] else 0
    if a.json:
        print(json.dumps({"matches": rows, "total": tot}, indent=1))
        return 0
    for r in rows:
        print(f"{r['match_id']}: winner={r['winner']} ticks={r['ticks']} wall={r['wall_s']}s  ${r['usd']:.3f}"
              + (f"  (${r['usd_per_hour']}/h)" if r['usd_per_hour'] else ""))
        for s in r["seats"]:
            print(f"   P{s['player']} {s['model']}: {s['decisions']} decisions, in {s['input']} + cache read {s['cache_read']}"
                  f" + cache write {s['cache_write']}, out {s['output']} tokens, errors {s['errors']}"
                  f" -> ${s['usd'] if s['usd'] is not None else 0:.3f} (${s['usd_per_decision'] or 0:.4f}/decision)"
                  + (f", billed ${s['billed_usd']:.3f}" if s.get("billed_usd") else ""))
    print(f"TOTAL {tot['matches']} matches, {tot['decisions']} decisions: ${tot['usd']:.3f}"
          f" (${tot['usd_per_match']:.3f}/match, ${tot['usd_per_decision']:.4f}/decision)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
