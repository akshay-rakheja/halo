#!/usr/bin/env python3
"""SFT rows from DAgger takeover branches (harness/dagger/takeover_v2.gd), in the league rows' format.

    python3 harness/dagger/takeover_rows.py traces/dagger_v2d_student traces/dagger_v2d_takeover \
        --out exports/dagger_v2d_rows.jsonl [--window 1200] [--wait-ticks 20] [--keep-idle-wait]

1. Identity check, per branch: the teacher's first decision (at the takeover tick T) must have the student's exact
   system prompt, user prompt and observation at T. That proves the restore (sim, opponent, scheduler, the student's
   notes). A branch that fails is dropped whole and counted.
2. Export: halo_export with the league harvest's options (--controller-type scripted --plan-placement split
   --thinking-style none --ruleset v2; rejected commands dropped, failed calls dropped, eval seeds held out).
3. Keep the teacher seat's turns with T <= tick < T + --window, then variant_league's row filters: wait() stripped from
   mixed turns, a wait-only turn kept as one wait(--wait-ticks), no target naming an id the state cut from its lists,
   no exact duplicates (same prompt after the system message and same answer).
4. Unjustified waits dropped (unless --keep-idle-wait): a teacher turn that only waits is kept only when the prompt
   shows why: brass under 100, population at its max, or every finished production building (hq, barracks, factory)
   already training while brass is under 300. Otherwise the bot waits for reasons the prompt does not hold (orders it
   remembers, a pending depot, two builds per decision), and the row teaches "wait with brass and room", the student's
   failure (half its eval turns only waited, 39% at the population cap with brass banked). Fable reviews, 2026-12-12:
   "busy" alone kept 1,229 waits with 300+ brass banked (e.g. brass 1,625 at pop 25/25, max 60). Brass and population
   come from the state line "Brass N. Pop P/C (max M).", queues from the hq and building lines.
5. Rallies at the takeover tick: the fresh teacher re-issues every rally on its first turn (2.1 set_rally calls per row
   at T against 0.06 later), whatever the student had set; the state does not show rally points, so the call is an
   artifact of the teacher's start, not a decision the prompt supports. set_rally is stripped from turns at T; a turn
   left with no call becomes a wait-only turn (then rule 4 applies).
6. Conflicting labels: teachers often see the identical prompt (the student's state at T). Where one teacher spends
   (build, train or research) and another does not, the passive label is dropped: the student's failure is banking,
   and the two labels on one prompt would teach their average.

No winner filter: the teacher's turns are labels for states the student reached, whoever wins from there.
metadata.source is "dagger_takeover", with the teacher variant, the student game, T and the turn's offset from T.
Stdlib only (plus the harness modules).
"""
from __future__ import annotations

import argparse
import contextlib
import hashlib
import io
import json
import re
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE))
import halo_export  # noqa: E402
from common import is_eval_seed  # noqa: E402
from variant_league import _strip_wait, _unlisted_ids, _wait_row  # noqa: E402

STATE_RE = re.compile(r"^Brass (\d+)\. Pop (\d+)/(\d+) \(max (\d+)\)\.$", re.M)


def econ(row: dict) -> tuple[int, int, int, int] | None:
    """(brass, pop, pop_cap, pop_max) from the v2 state line of the row's user prompt, or None."""
    users = [m for m in row.get("prompt", []) if m.get("role") == "user"]
    m = STATE_RE.search(str(users[-1].get("content", ""))) if users else None
    return tuple(int(x) for x in m.groups()) if m else None


HQ_Q_RE = re.compile(r"^Your hq: id \d+ at [^,]*,[^,]*, hp \d+/\d+, queue (\d+)", re.M)
PROD_RE = re.compile(r"^(?:barracks|factory) \d+ at \([^)]*\)( \(under construction[^)]*\))? queue (\d+)")


def production_busy(row: dict) -> bool | None:
    """True if the hq and every finished barracks/factory are training; None if the state has no hq line."""
    users = [m for m in row.get("prompt", []) if m.get("role") == "user"]
    text = str(users[-1].get("content", "")) if users else ""
    m = HQ_Q_RE.search(text)
    if not m:
        return None
    busy = int(m.group(1)) > 0
    bl = re.search(r"^Your buildings: (.*)\.$", text, re.M)
    for item in (bl.group(1).split("; ") if bl else []):
        p = PROD_RE.match(item)
        if p and not p.group(1):
            busy = busy and int(p.group(2)) > 0
    return busy


BUSY_BRASS_MAX = 300   # "all production training" justifies a wait only below this much banked brass


def wait_justified(row: dict) -> str | None:
    """Why the prompt justifies waiting ("poor", "maxed", "busy"), "" if it does not, None if unparsable."""
    ec = econ(row)
    busy = production_busy(row)
    if ec is None or busy is None:
        return None
    brass, pop, cap, pmax = ec
    if brass < 100:
        return "poor"
    if pop >= pmax:
        return "maxed"
    if busy and brass < BUSY_BRASS_MAX:
        return "busy"
    return ""


SPEND_TOOLS = {"build", "train", "research"}


def answer_calls(row: dict) -> list[str]:
    return [(c.get("function") or {}).get("name") for m in row["prompt"] if m.get("role") == "assistant"
            for c in m.get("tool_calls") or []]


def strip_rallies(row: dict, wait_ticks: int) -> tuple[dict, int]:
    """The row without set_rally calls (rule 5), and how many were removed; no call left -> one wait(wait_ticks)."""
    msgs, n = [], 0
    for m in row["prompt"]:
        if m.get("role") == "assistant" and m.get("tool_calls"):
            calls = [c for c in m["tool_calls"] if (c.get("function") or {}).get("name") != "set_rally"]
            n += len(m["tool_calls"]) - len(calls)
            if not calls:
                calls = [{"type": "function", "function": {"name": "wait", "arguments": {"ticks": int(wait_ticks)}}}]
            m = dict(m, tool_calls=calls)
        msgs.append(m)
    return dict(row, prompt=msgs), n


def only_waits(row: dict) -> bool:
    calls = [c for m in row["prompt"] if m.get("role") == "assistant" for c in m.get("tool_calls") or []]
    return bool(calls) and all(c.get("function", {}).get("name") == "wait" for c in calls)


def read_trace(path: Path, seat: int) -> tuple[dict, list[dict]]:
    start, decs = {}, []
    with open(path) as f:
        for line in f:
            try:
                d = json.loads(line)
            except json.JSONDecodeError:
                continue
            if d.get("type") == "match_start":
                start = d
            elif d.get("type") == "decision" and int(d.get("player", -1)) == seat:
                decs.append(d)
    return start, decs


def identity(branch: Path, student_dir: Path, cache: dict) -> tuple[dict | None, str]:
    """(takeover info, "") if the teacher's first prompt and observation are the student's at T, else (info, why)."""
    start, _ = read_trace(branch, -99)
    to = start.get("takeover")
    if not to:
        return None, "not a takeover branch"
    seat, T = int(to["seat"]), int(to["tick"])
    src = to["source"]
    if src not in cache:
        cache[src] = read_trace(student_dir / f"{src}.jsonl", seat)
    s_start, s_decs = cache[src]
    if not s_start:
        return to, "student trace missing"
    if is_eval_seed(int(s_start.get("seed", 0))):
        return to, "eval seed"
    s_at = [d for d in s_decs if int(d["tick"]) == T]
    _, b_decs = read_trace(branch, seat)
    b_at = [d for d in b_decs if int(d["tick"]) == T]
    if len(s_at) != 1 or len(b_at) != 1:
        return to, f"decisions at T: student {len(s_at)}, branch {len(b_at)}"
    s, b = s_at[0], b_at[0]
    sp, bp = s.get("prompt_meta") or {}, b.get("prompt_meta") or {}
    if not bp.get("teacher"):
        return to, "branch decision at T is not a teacher's"
    for k in ("system_prompt", "user_prompt"):
        if not sp.get(k) or sp.get(k) != bp.get(k):
            return to, f"{k} differs"
    if s.get("obs") != b.get("obs"):
        return to, "obs differs"
    return to, ""


def build(a) -> dict:
    st = defaultdict(int)
    why = defaultdict(int)
    cache: dict = {}
    info: dict[str, dict] = {}
    good: list[str] = []
    for bp in sorted(Path(a.branches).glob("*.jsonl")):
        to, bad = identity(bp, Path(a.student), cache)
        if to is None:
            st["not_branch"] += 1
            continue
        st["branches"] += 1
        if bad:
            st["branch_identity_failed"] += 1
            why[bad] += 1
            continue
        info[bp.stem] = to
        good.append(str(bp))
    tmp = Path(a.out).with_name(Path(a.out).stem + ".export.jsonl")
    if good:
        with contextlib.redirect_stdout(io.StringIO()):
            halo_export.main([*good, "--controller-type", "scripted", "--plan-placement", "split",
                              "--thinking-style", "none", "--ruleset", "v2", "--out", str(tmp)])
    seen: set[str] = set()
    games, teachers = set(), defaultdict(int)
    kept: list[tuple] = []
    with open(a.out, "w") as fo:
        rows = open(tmp) if good else io.StringIO("")
        for line in rows:
            row = json.loads(line)
            md = row.get("metadata") or {}
            to = info.get(str(md.get("match_id", "")))
            if to is None:
                st["unknown_match"] += 1
                continue
            T, seat = int(to["tick"]), int(to["seat"])
            if int(md.get("player", -1)) != seat or not md.get("teacher"):
                st["not_teacher_seat"] += 1
                continue
            tick = int(md.get("tick", -1))
            if not (T <= tick < T + a.window):
                st["outside_window"] += 1
                continue
            if tick == T:
                row, n = strip_rallies(row, a.wait_ticks)
                st["takeover_rally_calls_stripped"] += n
                st["takeover_rally_only_to_wait"] += bool(n) and only_waits(row)
            sr = _strip_wait(row) or _wait_row(row, a.wait_ticks)
            if sr is None:
                st["no_calls"] += 1
                continue
            if _unlisted_ids(sr):
                st["unlisted_id"] += 1
                continue
            why_wait = ""
            if only_waits(sr) and not a.keep_idle_wait:
                why_wait = wait_justified(sr)
                if why_wait is None:
                    st["wait_only_dropped_unparsed_state"] += 1
                    continue
                if why_wait == "":
                    st["wait_only_dropped_unjustified"] += 1
                    continue
            key = hashlib.sha1(json.dumps(sr["prompt"][1:], sort_keys=True).encode()).hexdigest()
            if key in seen:
                st["duplicate"] += 1
                continue
            seen.add(key)
            sr["metadata"] = dict(md, source="dagger_takeover", teacher_name=to["teacher"], source_match=to["source"],
                                  takeover_tick=T, dt=tick - T, window=a.window)
            user = hashlib.sha1(json.dumps([m for m in sr["prompt"] if m.get("role") != "assistant"],
                                           sort_keys=True).encode()).hexdigest()
            spends = bool(SPEND_TOOLS & set(answer_calls(sr)))
            kept.append((user, spends, why_wait if only_waits(sr) else None, tick == T, to["source"], to["teacher"],
                         json.dumps(sr, ensure_ascii=False, separators=(",", ":"))))
        rows.close()
        spenders = {k[0] for k in kept if k[1]}
        for user, spends, waits, at_t, source, teacher, line in kept:
            if user in spenders and not spends:
                st["conflict_passive_dropped"] += 1
                continue
            if waits is not None:
                st["wait_only_kept"] += 1
                st[f"wait_only_kept_{waits or 'unchecked'}"] += 1
            fo.write(line + "\n")
            st["kept"] += 1
            st["first_turn_kept"] += at_t
            games.add(source)
            teachers[teacher] += 1
    tmp.unlink(missing_ok=True)
    Path(str(tmp) + ".halo.yaml").unlink(missing_ok=True)
    out = dict(st)
    out["identity_failures"] = dict(why)
    out["student_games"] = len(games)
    out["rows_by_teacher"] = dict(teachers)
    return out


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("student", help="dir with the student's traces (<match>.jsonl)")
    ap.add_argument("branches", help="dir with takeover_v2.gd's branch traces")
    ap.add_argument("--out", required=True)
    ap.add_argument("--window", type=int, default=1200, help="keep teacher turns with T <= tick < T + window")
    ap.add_argument("--wait-ticks", type=int, default=20)
    ap.add_argument("--keep-idle-wait", action="store_true", help="keep wait-only turns the prompt does not justify")
    a = ap.parse_args(argv)
    print(json.dumps(build(a)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
