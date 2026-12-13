#!/usr/bin/env python3
"""DAgger rows from a scripted teacher's shadow labels: the student's exact prompt, the teacher's answer as the target.

    godot --headless --path game --script res://../harness/dagger/shadow_label.gd -- \
        --traces traces/dagger_v3 --teachers harness/dagger/teachers_v1.json --out exports/dagger_v3_labels.jsonl
    python3 harness/dagger/build_rows.py traces/dagger_v3 exports/dagger_v3_labels.jsonl --teacher z006-rush-p \
        --out exports/dagger_v3_rows.jsonl [--wait-ticks 20] [--seat 0]

Each row: the system and user messages the student was shown at that turn (its trace's prompt_meta), then the
teacher's PLAN line and its commands as native tool calls (two assistant messages, --plan-placement split), in the
league rows' format. wait() is the teacher's pace, so it is dropped from mixed turns; a turn where the teacher only
waits becomes one wait(--wait-ticks) call (the student's "nothing to do now"). Eval seeds are refused, identical
(prompt, answer) rows dropped. metadata.agree says whether the student had picked the same tools. Stdlib only.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE))
import halo_adapter  # noqa: E402
from common import is_eval_seed  # noqa: E402
from tool_schema import load_tools  # noqa: E402

MAX_CMDS = 12


def student_turns(path: Path, seat: int) -> tuple[dict, list[dict]]:
    """match_start and the seat's decisions that carry an observation, in trace order (what shadow_label.gd walks)."""
    start, turns = {}, []
    with open(path) as f:
        for line in f:
            try:
                d = json.loads(line)
            except json.JSONDecodeError:
                continue
            if d.get("type") == "match_start":
                start = d
            elif d.get("type") == "decision" and int(d.get("player", -1)) == seat and isinstance(d.get("obs"), dict):
                turns.append(d)
    return start, turns


def build(a) -> dict:
    tools = load_tools()
    labels = defaultdict(dict)                 # game -> turn index -> label
    with open(a.labels) as f:
        for line in f:
            r = json.loads(line)
            if r.get("teacher") == a.teacher:
                labels[r["game"]][int(r["i"])] = r
    st = defaultdict(int)
    seen = set()
    with open(a.out, "w") as fo:
        for path in sorted(Path(a.traces).glob("*.jsonl")):
            game = path.stem
            if game not in labels:
                st["games_without_labels"] += 1
                continue
            start, turns = student_turns(path, a.seat)
            seed = int(start.get("seed", 0))
            if is_eval_seed(seed):
                st["eval_seed_games_refused"] += 1
                continue
            st["games"] += 1
            for i, d in enumerate(turns):
                lab = labels[game].get(i)
                if lab is None or int(lab["tick"]) != int(d.get("tick", -1)):
                    st["label_mismatch"] += 1
                    continue
                pm = d.get("prompt_meta") or {}
                system, user = pm.get("system_prompt"), pm.get("user_prompt")
                if not system or not user:
                    st["no_prompt"] += 1
                    continue
                plan = str(lab.get("teacher_plan") or "").strip()
                cmds = [c for c in lab.get("teacher_commands") or [] if c.get("tool") != "wait"][:MAX_CMDS]
                if not cmds:
                    cmds = [{"tool": "wait", "ticks": a.wait_ticks}]
                    st["wait_only"] += 1
                if not plan:
                    st["no_plan"] += 1
                    continue
                plan = plan[len("PLAN:"):].strip() if plan.startswith("PLAN:") else plan   # the adapter adds "PLAN: "
                asst = halo_adapter.assistant_messages("", cmds, "none", "mapping", plan=plan, plan_placement="split")
                prompt = [{"role": "system", "content": system}, {"role": "user", "content": user}] + asst
                key = hashlib.sha1(json.dumps(prompt[1:], sort_keys=True).encode()).hexdigest()
                if key in seen:
                    st["duplicate"] += 1
                    continue
                seen.add(key)
                s_tools = sorted({c.get("tool") for c in d.get("commands") or []} - {"wait"})
                t_tools = sorted({c.get("tool") for c in cmds} - {"wait"})
                res = d.get("results") or []
                meta = {"source": "dagger", "teacher": a.teacher, "match_id": str(start.get("match_id", game)),
                        "player": a.seat, "tick": int(d["tick"]), "faction": str(lab.get("faction", "")), "seed": seed,
                        "student_tools": s_tools, "teacher_tools": t_tools, "agree": s_tools == t_tools,
                        "student_rejected": sum(1 for r in res if not r.get("ok", True)),
                        "won": False, "winner": int((start.get("winner") if "winner" in start else -1) or -1)}
                fo.write(json.dumps({"prompt": prompt, "tools": tools, "reward": 0.0, "return": 0.0, "metadata": meta},
                                    ensure_ascii=False, separators=(",", ":")) + "\n")
                st["kept"] += 1
                st["agree"] += meta["agree"]
    return dict(st)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("traces")
    ap.add_argument("labels")
    ap.add_argument("--teacher", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--seat", type=int, default=0)
    ap.add_argument("--wait-ticks", type=int, default=20)
    a = ap.parse_args(argv)
    print(json.dumps(build(a)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
