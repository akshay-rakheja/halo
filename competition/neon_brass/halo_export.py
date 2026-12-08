#!/usr/bin/env python3
"""Export Neon Brass traces to chat-format training data (spec §12) for White Circle's Halo.

Usage:
    python3 harness/halo_export.py traces/dev_smoke --out traces/exports/smoke_sft.jsonl                 # Halo SFT rows
    python3 harness/halo_export.py traces/b1 --format neutral --out traces/exports/b1.jsonl             # spec §12 records
    python3 harness/halo_export.py traces/b1 --format kto --out traces/exports/b1_kto.jsonl
    python3 harness/halo_export.py traces/b1 --winner-only --controller-type llm --min-return 0.5 --out x.jsonl

Neutral record (spec §12):
  {"messages":[system, user(obs json), assistant(thinking + tool_calls)], "tools":[...],
   "reward": step reward, "return": discounted return-to-go from this decision (terminal included),
   "metadata": {match_id, player, tick, faction, winner, model, controller, won, cost_ticks, latency_ms}}
Halo row shapes are produced by halo_adapter.py (one file to edit if Halo changes).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import halo_adapter  # noqa: E402
from common import GAME_DIR, is_eval_seed, iter_trace_files, read_jsonl, write_jsonl  # noqa: E402
from tool_schema import load_tools  # noqa: E402

THINK_RULE = ("The game keeps running while you think. Each second of thinking = 20 ticks that your units act "
              "without new orders. Think briefly when under pressure.")
FALLBACK_SYSTEM = ("You are an RTS commander in Neon Brass, a 1v1 steampunk+neon strategy game (Hackers vs "
                   "Corporate Suits). Each turn you receive a JSON observation of what you can see and reply only "
                   "with tool calls (max 12). " + THINK_RULE)
SYSTEM_PROMPT_FILES = ("ai/system_prompt.txt", "ai/system_prompt.md", "ai/prompts/system.txt", "ai/prompts/system.md")


def default_system_prompt(explicit: str | None = None) -> str:
    if explicit:
        return Path(explicit).read_text(encoding="utf-8")
    for rel in SYSTEM_PROMPT_FILES:
        p = GAME_DIR / rel
        if p.exists():
            return p.read_text(encoding="utf-8")
    return FALLBACK_SYSTEM


def load_match(path: Path) -> dict | None:
    start, end, decisions = None, None, []
    for d in read_jsonl(path):
        t = d.get("type")
        if t == "match_start":
            start = d
        elif t == "match_end":
            end = d
        elif t == "decision":
            decisions.append(d)
    if start is None or end is None:
        return None
    return {"start": start, "end": end, "decisions": decisions, "path": str(path)}


def returns_to_go(decisions: list[dict], gamma: float) -> list[float]:
    """Per-decision discounted return for one player's decisions in tick order."""
    out = [0.0] * len(decisions)
    g = 0.0
    for i in range(len(decisions) - 1, -1, -1):
        rw = decisions[i].get("reward", {})
        g = float(rw.get("step", 0.0)) + float(rw.get("terminal", 0.0) or 0.0) + gamma * g
        out[i] = g
    return out


def build_records(match: dict, args, tools: list[dict], system_default: str) -> list[dict]:
    start, end = match["start"], match["end"]
    winner = int(end.get("winner", 2))
    factions = start.get("factions", ["?", "?"])
    ctls = start.get("controllers", [{}, {}])
    recs = []
    for p in (0, 1):
        decs = sorted((d for d in match["decisions"] if d.get("player") == p), key=lambda d: (d["tick"], d.get("apply_tick", 0)))
        if not decs:
            continue
        rtg = returns_to_go(decs, args.gamma)
        ctl = ctls[p] if p < len(ctls) else {}
        for d, g in zip(decs, rtg):
            ctype = str(d.get("controller", ctl.get("type", "")))
            pm = d.get("prompt_meta") or {}
            cmds = d.get("commands", [])
            results = d.get("results", [{}] * len(cmds))
            kept = []
            for c, r in zip(cmds, results):
                if r.get("error") == "dropped_over_limit":
                    continue
                if args.drop_rejected and not r.get("ok", False):
                    continue
                kept.append(c)
            if isinstance(pm.get("messages"), list) and pm["messages"]:
                prompt_msgs = pm["messages"]  # controller recorded the exact prompt it sent
            else:
                system = pm.get("system_prompt") or ctl.get("system_prompt") or system_default
                user = pm.get("user_prompt") or json.dumps(d.get("obs", {}), separators=(",", ":"), ensure_ascii=False)
                prompt_msgs = [{"role": "system", "content": system}, {"role": "user", "content": user}]
            thinking = d.get("thinking", "")
            if pm.get("teacher") and not getattr(args, "keep_bot_thinking", False):
                thinking = ""   # scripted teacher: its debug line is not reasoning a student should copy
            plan = "" if getattr(args, "no_plan", False) else str((d.get("raw") or {}).get("plan", "") or "")
            asst = halo_adapter.assistant_messages(thinking, kept, args.thinking_style, args.arguments_style, plan=plan,
                                                   plan_placement=getattr(args, "plan_placement", "content"))
            recs.append({
                "messages": prompt_msgs + asst,
                "tools": tools,
                "reward": float(d.get("reward", {}).get("step", 0.0)),
                "return": float(g),
                "metadata": {
                    "match_id": str(start.get("match_id", "")), "player": p, "tick": int(d["tick"]),
                    "apply_tick": int(d.get("apply_tick", d["tick"])), "faction": str(factions[p]),
                    "winner": winner, "won": winner == p, "model": str(pm.get("model", "")),
                    "backend": str(pm.get("backend", "")), "controller": ctype, "teacher": bool(pm.get("teacher")),
                    "cost_ticks": int(d.get("cost_ticks", 0)), "latency_ms": int(d.get("latency_ms", 0)),
                    "seed": int(start.get("seed", 0)), "git_sha": str(start.get("git_sha", "")),
                    # the model never answered (missing key, HTTP error, refusal, timeout): its empty
                    # command list is not something to imitate
                    "failed": bool(d.get("timed_out")) or bool(str((d.get("raw") or {}).get("error", "") or "")),
                    "error": str((d.get("raw") or {}).get("error", "") or "")[:300],
                },
            })
    return recs


def keep(rec: dict, args) -> bool:
    md = rec["metadata"]
    if md.get("failed") and not getattr(args, "keep_failed", False):
        return False
    if args.winner_only and not md["won"]:
        return False
    if args.controller_type and md["controller"] not in args.controller_type:
        return False
    if md["controller"] == "human" and not args.include_human:
        return False
    if args.player is not None and md["player"] != args.player:
        return False
    if args.min_reward is not None and rec["reward"] < args.min_reward:
        return False
    if args.min_return is not None and rec["return"] < args.min_return:
        return False
    asst = rec["messages"][-1]
    if args.skip_wait_only:
        calls = asst.get("tool_calls", [])
        if all(c["function"]["name"] in ("wait", "note") for c in calls):
            return False
    return True


def export(paths, args) -> dict:
    if getattr(args, "plan_placement", "content") == "split" and args.format in ("kto", "grpo"):
        raise ValueError("--plan-placement split is for sft/neutral rows (kto/grpo take the last message as the completion)")
    tools = load_tools(args.tools)
    system_default = default_system_prompt(args.system_prompt)
    recs, n_matches, skipped, held_out = [], 0, 0, 0
    for f in iter_trace_files(paths):
        m = load_match(f)
        if m is None:
            skipped += 1
            continue
        if is_eval_seed(int(m["start"].get("seed", 0))) and not getattr(args, "include_eval_seeds", False):
            held_out += 1   # reserved for evaluation (harness/eval_split.json): never a training row
            continue
        n_matches += 1
        recs += [r for r in build_records(m, args, tools, system_default) if keep(r, args)]
    if args.format == "neutral":
        rows = recs
    elif args.format == "sft":
        rows = [halo_adapter.to_sft(r) for r in recs]
    elif args.format == "kto":
        rows = [halo_adapter.to_kto(r, r["return"] > args.kto_threshold) for r in recs]
    elif args.format == "grpo":
        groups = defaultdict(list)
        for r in recs:
            key = hashlib.sha1(json.dumps(r["messages"][:-1], sort_keys=True).encode()).hexdigest()
            groups[key].append(r)
        rows = [halo_adapter.to_grpo(g) for g in groups.values() if len(g) >= args.min_group]
    else:
        raise ValueError(args.format)
    n = write_jsonl(args.out, rows)
    info = {"matches": n_matches, "skipped_files": skipped, "held_out_eval_matches": held_out, "records": len(recs), "rows": n, "out": str(args.out),
            "format": args.format}
    if args.format != "neutral":
        snip = Path(str(args.out) + ".halo.yaml")
        snip.write_text(halo_adapter.config_snippet(args.format, str(Path(args.out).resolve()),
                                                     getattr(args, "plan_placement", "content")))
        info["config_snippet"] = str(snip)
    return info


def make_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+", help="trace files or dirs")
    ap.add_argument("--out", required=True)
    ap.add_argument("--format", choices=("neutral",) + halo_adapter.FORMATS, default="sft")
    ap.add_argument("--winner-only", action="store_true", help="only decisions by the player who won")
    ap.add_argument("--min-reward", type=float, default=None, help="min step reward")
    ap.add_argument("--min-return", type=float, default=None, help="min return-to-go")
    ap.add_argument("--controller-type", type=lambda s: s.split(","), default=None, help="e.g. llm,remote_api,scripted")
    ap.add_argument("--player", type=int, default=None)
    ap.add_argument("--include-human", action="store_true")
    ap.add_argument("--keep-rejected", dest="drop_rejected", action="store_false",
                    help="keep commands the sim rejected (dropped by default)")
    ap.add_argument("--skip-wait-only", action="store_true", help="drop decisions that only wait/note")
    ap.add_argument("--keep-bot-thinking", action="store_true",
                    help="keep a scripted teacher's debug line as reasoning (dropped by default)")
    ap.add_argument("--keep-failed", action="store_true",
                    help="keep decisions whose LLM call failed or timed out (dropped by default)")
    ap.add_argument("--gamma", type=float, default=1.0, help="discount for return-to-go")
    ap.add_argument("--kto-threshold", type=float, default=0.0, help="kto label = return > threshold")
    ap.add_argument("--min-group", type=int, default=2, help="grpo: min completions per prompt group")
    ap.add_argument("--include-eval-seeds", action="store_true",
                    help="also export matches on reserved eval seeds (eval item building only, never training)")
    ap.add_argument("--plan-placement", choices=halo_adapter.PLAN_PLACEMENTS, default="content",
                    help="split: PLAN and tool calls as two assistant messages, so Gemma 4's template renders "
                         "PLAN before the calls as the model writes it (use for Gemma 4 SFT)")
    ap.add_argument("--no-plan", action="store_true",
                    help="leave the PLAN line out of assistant content (it is kept by default)")
    ap.add_argument("--thinking-style", choices=halo_adapter.THINKING_STYLES, default="reasoning_content")
    ap.add_argument("--arguments-style", choices=halo_adapter.ARGUMENT_STYLES, default="mapping")
    ap.add_argument("--system-prompt", default=None, help="file with the system prompt (default: AI lane's, else built-in)")
    ap.add_argument("--tools", default=None, help="tools JSON (default game/ai/tools.json, else spec §5 mirror)")
    return ap


def main(argv=None) -> int:
    args = make_parser().parse_args(argv)
    info = export(args.paths, args)
    print(json.dumps(info))
    return 0 if info["rows"] or info["matches"] else 1


if __name__ == "__main__":
    sys.exit(main())
