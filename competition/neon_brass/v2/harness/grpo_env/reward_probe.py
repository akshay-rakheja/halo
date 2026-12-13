"""Score fixed replies on GRPO rows through the branch service, the reward path a GRPO run uses (#50). Stdlib only.

    python3 harness/grpo_env/reward_probe.py --rows grpo.jsonl --n 10 [--seed 0] [--out probe.jsonl]
        [--latency mac|none] [--baseline-latency-ticks 0] [service flags as branch_service.py: --procs, --work-dir,
        --server-script, --horizon, --takeover-ticks, --sigma, --port ...]

Replies per row (OpenAI-style messages, as the env hands them to the service):
  reference  the row's reference commands (the teacher's decision at that state) as native calls, after a PLAN line
  wait       PLAN line + wait(20)
  invalid    PLAN line + one call the state refuses (train from a building id that does not exist)
  empty      no text, no calls (the env never grades this: it ends the episode truncated, objective 0)

Each reply is charged its generation time as game ticks the way the env's latency switch does (nb_env.py,
latency_model "mac"): latency_ms = 83.6 + 2.43 * processed prompt tokens + 47.5 * completion tokens, ceil(ms / 50).
Completion tokens are estimated from the call count (34 + 20 per extra call, as SFT v2d's replies ran; the env uses
the model's real counts).
One JSON line per (row, reply): D_model, D_baseline, format_valid, agreement, game, the service's reward, and the
reward under each mix in MIXES. A last line summarises the ranking per mix. Comparing two machines' D values on the
same rows checks cross-platform determinism.
"""
from __future__ import annotations

import argparse
import dataclasses
import json
import math
import random
import sys
import threading
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import branch_service as bs  # noqa: E402

MAC = (83.6, 2.43, 47.5)
PROMPT_TOKENS_PER_CHAR = 0.452
MIXES = {"a_game_heavy": {"format": 0.2, "agreement": 0.1, "game": 0.7},
         "b_anchor": {"format": 0.2, "agreement": 0.5, "game": 0.3}}
KINDS = ("reference", "wait", "invalid", "empty")


def call(name: str, args: dict) -> dict:
    return {"function": {"name": name, "arguments": json.dumps(args)}}


def replies(item: dict) -> dict:
    ref = [call(c["tool"], {k: v for k, v in c.items() if k != "tool"}) for c in item.get("reference", [])]
    bad_id = 1 + max([int(x) for x in (item.get("state") or {}).get("buildings", {})] + [100000])
    return {"reference": {"content": "PLAN: carry out the plan.", "tool_calls": ref},
            "wait": {"content": "PLAN: hold.", "tool_calls": [call("wait", {"ticks": 20})]},
            "invalid": {"content": "PLAN: train.", "tool_calls": [call("train", {"building": bad_id, "unit": "worker", "count": 1})]},
            "empty": {"content": "", "tool_calls": []}}


def completion_tokens(reply: dict) -> int:
    """Estimated from the call count as SFT v2d's own replies ran (traces/dagger_v2e_student, 864 decisions: median
    34 tokens for one call, 85 for two, 101 for three, 127 for six); the env uses the model's real counts."""
    n = len(reply.get("tool_calls") or [])
    if not n and not (reply.get("content") or ""):
        return 0
    return 34 + 20 * max(0, n - 1)


def latency_ticks(item: dict, user_text: str, reply: dict, model: str) -> int:
    if model == "none":
        return 0
    a, b, c = MAC
    prompt = item.get("latency_prompt_tokens")
    if prompt is None:
        prompt = math.ceil(PROMPT_TOKENS_PER_CHAR * len(user_text))
    return math.ceil((a + b * float(prompt) + c * completion_tokens(reply)) / 50.0)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rows", required=True)
    ap.add_argument("--n", type=int, default=10)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--out")
    ap.add_argument("--latency", choices=("mac", "none"), default="mac")
    ap.add_argument("--kinds", default=",".join(KINDS))
    for f in dataclasses.fields(bs.ServiceConfig):
        kind = {"int": int, "float": float}.get(str(f.type), str)
        ap.add_argument("--" + f.name.replace("_", "-"), dest=f.name, type=kind, default=f.default)
    a = ap.parse_args(argv)
    cfg = bs.ServiceConfig(**{f.name: getattr(a, f.name) for f in dataclasses.fields(bs.ServiceConfig)})
    with open(a.rows) as fh:
        rows = [json.loads(x) for x in fh if x.strip()]
    rows = random.Random(a.seed).sample(rows, min(a.n, len(rows)))
    client = bs.make_client(**dataclasses.asdict(cfg))
    kinds = [k for k in a.kinds.split(",") if k]
    out: list[dict] = []
    lock = threading.Lock()
    for row in rows:
        item = json.loads(row["nb_item"])
        user = row["prompt"][-1]["content"]
        threads = []
        for kind, reply in replies(item).items():
            if kind not in kinds:
                continue
            lat = latency_ticks(item, user, reply, a.latency)

            def run(kind=kind, reply=reply, lat=lat):
                try:
                    r = client.score(item, reply, lat)
                except Exception as e:   # noqa: BLE001  (reported per reply)
                    r = {"error": f"{type(e).__name__}: {e}"[:500]}
                rec = {"id": item["id"], "kind": kind, "source_kind": item.get("source_kind", "scripted"),
                       "latency_ticks": lat, "phase": item.get("phase"),
                       **{k: r.get(k) for k in ("reward", "format_valid", "agreement", "game", "D_model", "D_baseline",
                                                 "accepted_frac", "n_calls", "winner", "restore", "error")}}
                if "error" not in r:
                    for name, w in MIXES.items():
                        rec["reward_" + name] = round(w["format"] * r["format_valid"] + w["agreement"] * r["agreement"]
                                                      + w["game"] * r["game"], 4)
                with lock:
                    out.append(rec)
            threads.append(threading.Thread(target=run))
            threads[-1].start()
        for t in threads:
            t.join()
    out.sort(key=lambda r: (r["id"], KINDS.index(r["kind"])))
    text = "".join(json.dumps(r, sort_keys=True) + "\n" for r in out)
    summary = summarise(out, kinds)
    text += json.dumps({"summary": summary, "health": client.health()}, sort_keys=True) + "\n"
    if a.out:
        Path(a.out).write_text(text)
    sys.stdout.write(text)
    return int(any(r.get("error") for r in out))


def summarise(out: list[dict], kinds: list[str]) -> dict:
    by: dict = {}
    for r in out:
        by.setdefault(r["id"], {})[r["kind"]] = r
    res = {"states": len(by), "errors": sum(1 for r in out if r.get("error"))}
    for mix in ["service", *MIXES]:
        key = "reward" if mix == "service" else "reward_" + mix
        mean = {k: round(sum(s[k][key] for s in by.values() if k in s and key in s[k]) /
                         max(1, sum(1 for s in by.values() if k in s and key in s[k])), 4) for k in kinds}
        wins = {}
        for x, y in (("reference", "wait"), ("reference", "invalid"), ("reference", "empty"), ("wait", "invalid"),
                     ("wait", "empty"), ("invalid", "empty")):
            if x in kinds and y in kinds:
                pairs = [(s[x][key], s[y][key]) for s in by.values() if key in s.get(x, {}) and key in s.get(y, {})]
                wins[f"{x}>{y}"] = f"{sum(1 for p, q in pairs if p > q)}/{len(pairs)} (ties {sum(1 for p, q in pairs if p == q)})"
        res[mix] = {"mean": mean, "wins": wins}
    games = [s["reference"]["game"] - s["wait"]["game"] for s in by.values()
             if "game" in s.get("reference", {}) and "game" in s.get("wait", {})]
    res["game_term_reference_minus_wait"] = {"mean": round(sum(games) / max(1, len(games)), 4),
                                              "equal": sum(1 for g in games if abs(g) < 1e-9), "n": len(games)}
    return res


if __name__ == "__main__":
    sys.exit(main())
