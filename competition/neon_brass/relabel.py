#!/usr/bin/env python3
"""DAgger relabel: a strong teacher answers the positions a student model reached in its own games.

The student (e.g. Gemma 4 E2B after SFT v1) plays matches; every decision it made records the exact
prompt it saw. This script sends that same prompt to a teacher (Claude Sonnet via OpenRouter, native
tool calls, no time pressure), keeps the teacher's calls that are valid in that state (schema + ids,
spots and options from the observation), and writes Halo SFT rows in the student's format: the
student's system and user messages, then the PLAN line and the native tool calls as two assistant
messages (--plan-placement split).

    python3 harness/relabel.py traces/dagger_v1 --out exports/relabel_v1.jsonl \
        [--per-game 150] [--workers 8] [--budget-usd 20] [--limit N] [--dry-run]

Needs OPENROUTER_API_KEY in the environment (set -a; . ~/.config/neon-brass/openrouter.env; set +a).
Resumable: ids already in --out are skipped. Eval seeds are refused. Stdlib only.
"""
from __future__ import annotations

import argparse
import json
import os
import random
import sys
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE / "halo_task"))
import halo_adapter  # noqa: E402
from common import is_eval_seed, iter_trace_files, read_jsonl  # noqa: E402
from tool_schema import load_tools  # noqa: E402
from items import intent, state_index  # noqa: E402
from score import parse_reply, tools_by_name, validate  # noqa: E402

API = "https://openrouter.ai/api/v1/chat/completions"
MAX_CMDS = 12


def positions(paths: list[str], controller_types: set[str], per_game: int, seed: int) -> list[dict]:
    """Student decisions that recorded their prompt, at most per_game per (match, seat)."""
    rng = random.Random(seed)
    out = []
    for f in iter_trace_files(paths):
        start, decs = None, []
        for d in read_jsonl(f):
            if d.get("type") == "match_start":
                start = d
            elif d.get("type") == "decision" and str(d.get("controller", "")) in controller_types:
                pm = d.get("prompt_meta") or {}
                if pm.get("system_prompt") and pm.get("user_prompt"):
                    decs.append(d)
        if start is None or not decs:
            continue
        seed_ = int(start.get("seed", 0))
        if is_eval_seed(seed_):
            raise SystemExit(f"{f}: seed {seed_} is reserved for eval; relabel only training-seed games")
        factions = start.get("factions", ["?", "?"])
        by_seat: dict[int, list] = {}
        for d in decs:
            by_seat.setdefault(int(d["player"]), []).append(d)
        for p, ds in by_seat.items():
            if len(ds) > per_game:
                ds = sorted(rng.sample(ds, per_game), key=lambda d: d["tick"])
            for d in ds:
                out.append({"id": f"{start.get('match_id', f.stem)}:p{p}:t{d['tick']}", "match_id": start.get("match_id", ""),
                            "seed": seed_, "player": p, "faction": factions[p] if p < len(factions) else "?",
                            "tick": int(d["tick"]), "obs": d["obs"], "system": d["prompt_meta"]["system_prompt"],
                            "user": d["prompt_meta"]["user_prompt"], "student_commands": d.get("commands", []),
                            "student_error": str((d.get("raw") or {}).get("error", "") or "")})
    return out


def ask(pos: dict, tools: list[dict], model: str, key: str, max_tokens: int, timeout: int) -> dict:
    body = {"model": model, "max_tokens": max_tokens, "tools": tools, "tool_choice": "auto",
            "messages": [{"role": "system", "content": [{"type": "text", "text": pos["system"],
                                                         "cache_control": {"type": "ephemeral"}}]},
                         {"role": "user", "content": pos["user"]}]}
    req = urllib.request.Request(API, data=json.dumps(body).encode(), method="POST",
                                 headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
    last = ""
    for attempt in range(4):
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return json.loads(r.read())
        except urllib.error.HTTPError as e:
            last = f"http {e.code}: {e.read()[:200]!r}"
            if e.code not in (408, 429, 500, 502, 503, 504):
                break
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            last = str(e)
        time.sleep(2 ** attempt)
    return {"error": last}


def label(pos: dict, resp: dict, tools: list[dict], by_name: dict) -> dict:
    """The teacher's reply -> a Halo SFT row, or a reason it was not kept."""
    if "error" in resp:
        return {"kept": False, "why": "api_error", "detail": str(resp["error"])[:200]}
    msg = ((resp.get("choices") or [{}])[0]).get("message") or {}
    reply = parse_reply(msg.get("content") or "", msg.get("tool_calls") or None)
    state = state_index(pos["obs"])
    cmds, seen, invalid = [], set(), 0
    for c in reply["calls"]:
        ok, _err, cmd = validate(c, state, by_name)
        if not ok:
            invalid += 1
            continue
        k = json.dumps(cmd, sort_keys=True)
        if k not in seen:
            seen.add(k)
            cmds.append(cmd)
    cmds = cmds[:MAX_CMDS]
    usage = resp.get("usage") or {}
    meta = {"source": "relabel", "match_id": pos["match_id"], "player": pos["player"], "tick": pos["tick"],
            "faction": pos["faction"], "seed": pos["seed"], "teacher": resp.get("model", ""),
            "invalid_calls": invalid, "cost_usd": float(usage.get("cost") or 0.0),
            "student_intent": sorted(intent([c for c in pos["student_commands"] if c.get("tool") not in ("note", "group")], state)),
            "teacher_intent": sorted(intent(cmds, state)), "student_error": pos["student_error"]}
    if not reply["plan"] or not cmds:
        return {"kept": False, "why": "no_plan" if not reply["plan"] else "no_valid_calls", "metadata": meta}
    asst = halo_adapter.assistant_messages("", cmds, "none", "mapping", plan=reply["plan"], plan_placement="split")
    prompt = [{"role": "system", "content": pos["system"]}, {"role": "user", "content": pos["user"]}] + asst
    return {"kept": True, "row": {"prompt": prompt, "tools": tools, "reward": 0.0, "return": 0.0, "metadata": meta}}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+")
    ap.add_argument("--out", required=True)
    ap.add_argument("--model", default="anthropic/claude-sonnet-5.5")
    ap.add_argument("--controller-type", default="llm", help="comma list of student controller types")
    ap.add_argument("--per-game", type=int, default=150)
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--workers", type=int, default=8)
    ap.add_argument("--budget-usd", type=float, default=20.0, help="stop sending once OpenRouter's billed total reaches this")
    ap.add_argument("--max-tokens", type=int, default=8000)
    ap.add_argument("--timeout", type=int, default=180)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--dry-run", action="store_true", help="only count positions")
    a = ap.parse_args(argv)
    pos = positions(a.paths, set(a.controller_type.split(",")), a.per_game, a.seed)
    out = Path(a.out)
    done = set()
    if out.exists():
        for r in read_jsonl(out):
            m = r.get("metadata") or {}
            done.add(f"{m.get('match_id')}:p{m.get('player')}:t{m.get('tick')}")
    todo = [p for p in pos if p["id"] not in done]
    random.Random(a.seed).shuffle(todo)   # a budget stop then leaves a sample of every game, not the first games whole
    if a.limit:
        todo = todo[: a.limit]
    print(json.dumps({"positions": len(pos), "already_done": len(done), "todo": len(todo),
                      "games": len({p["match_id"] for p in pos})}), flush=True)
    if a.dry_run or not todo:
        return 0
    key = os.environ.get("OPENROUTER_API_KEY", "")
    if not key:
        raise SystemExit("OPENROUTER_API_KEY is not set")
    tools = load_tools()
    by_name = tools_by_name(tools)
    out.parent.mkdir(parents=True, exist_ok=True)
    rejects = out.with_suffix(".rejects.jsonl")
    lock = threading.Lock()
    stats = {"kept": 0, "rejected": 0, "usd": 0.0, "why": {}}
    stop = threading.Event()

    def work(p):
        if stop.is_set():
            return None
        return label(p, ask(p, tools, a.model, key, a.max_tokens, a.timeout), tools, by_name)

    with ThreadPoolExecutor(max_workers=a.workers) as ex, open(out, "a") as fo, open(rejects, "a") as fr:
        futs = [ex.submit(work, p) for p in todo]
        for i, fut in enumerate(as_completed(futs), 1):
            res = fut.result()
            if res is None:
                continue
            with lock:
                meta = res["row"]["metadata"] if res["kept"] else res.get("metadata") or {}
                stats["usd"] += float(meta.get("cost_usd", 0.0))
                if res["kept"]:
                    stats["kept"] += 1
                    fo.write(json.dumps(res["row"], ensure_ascii=False, separators=(",", ":")) + "\n")
                else:
                    stats["rejected"] += 1
                    stats["why"][res["why"]] = stats["why"].get(res["why"], 0) + 1
                    fr.write(json.dumps(res, ensure_ascii=False) + "\n")
                if stats["usd"] >= a.budget_usd and not stop.is_set():
                    stop.set()
                    print(f"budget ${a.budget_usd} reached; finishing in-flight requests", flush=True)
                if i % 100 == 0:
                    fo.flush()
                    print(json.dumps({"done": i, **{k: (round(v, 3) if isinstance(v, float) else v) for k, v in stats.items()}}), flush=True)
    stats["usd"] = round(stats["usd"], 3)
    print(json.dumps({"final": True, **stats, "out": str(out)}), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
