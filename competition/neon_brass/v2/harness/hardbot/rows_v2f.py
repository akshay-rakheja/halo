#!/usr/bin/env python3
"""SFT rows from the scripted hard player's recorded decisions (batches hardbot_v2f_a/b) for SFT v2f (#50).

    python3 harness/hardbot/rows_v2f.py traces/hardbot_v2f_a traces/hardbot_v2f_b --out exports/hardbot_v2f_rows.jsonl \
        [--per-game 100] [--seed 0] [--phase-weights 3000:3,9000:2] [--wait-ticks 20]

Why: the judged decision eval scores agreement with a scripted reference (the hard player on 225 of its 300 items),
and the hard player beats every LLM checkpoint in game. The rows are built the way the league rows of SFT v2d were
(variant_league.harvest/select), so the two sources share one convention:

- Export: halo_export, one trace file at a time, scripted seats, PLAN in its own assistant message (--plan-placement
  split), no thinking, ruleset v2. Rejected commands are dropped (halo_export's default). Every decision of a
  recording seat is used, won or lost: the reference is the hard player's policy, not its results. Only hard seats
  record in these batches (hard_vs_normal: p0; hard_vs_hard: both). halo_export also writes the normal seat's turns
  (with a prompt it rebuilds, not a recorded one): those are skipped and counted (normal_seat_skipped).
- wait() calls are stripped from a turn (variant_league._strip_wait). A turn that only waited becomes one wait(20)
  (variant_league._wait_row) and is kept only when its prompt justifies waiting (dagger/takeover_rows.wait_justified:
  brass under 100, population at max, or all production busy with brass under 300), as in split v2e.
- Rows whose calls name an id the state text does not list are dropped (variant_league._unlisted_ids), and exact
  duplicates (same prompt and answer) are dropped.
- Per game, a weighted sample without replacement of --per-game rows (Efraimidis-Spirakis keys, seeded per game):
  weight = phase weight (--phase-weights; x3 before tick 3,000 and x2 before 9,000, as split v2e's replay) so the
  early and mid game are not drowned by the long late game.
- metadata gains source "hardbot", level "hard" and batch_id; --code-sha fills a git_sha of "unknown".
Checks (any failure exits non-zero): no eval seed (harness/eval_split.json), no dev seed (950000-959999), ruleset
v2 on every row, one system prompt and one tool list across all rows, every row ends with an assistant tool call.
Writes --out (plain JSONL) and <out>.stats.json. Stdlib only (plus harness/).
"""
from __future__ import annotations

import argparse
import contextlib
import hashlib
import io
import json
import random
import sys
import tempfile
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE / "dagger"))
import halo_export  # noqa: E402
from common import is_eval_seed, iter_trace_files, read_jsonl  # noqa: E402
from takeover_rows import wait_justified  # noqa: E402
from variant_league import _strip_wait, _unlisted_ids, _wait_row  # noqa: E402

DEV_SEEDS = (950000, 959999)


def phase_weights(spec: str) -> list[tuple[int, float]]:
    out = []
    for part in spec.split(","):
        if part.strip():
            t, w = part.split(":")
            out.append((int(t), float(w)))
    return sorted(out)


def weight(tick: int, pw: list[tuple[int, float]]) -> float:
    for bound, w in pw:
        if tick < bound:
            return w
    return 1.0


def calls(row: dict) -> list[str]:
    return [(c.get("function") or {}).get("name", "") for m in row["prompt"] if m.get("role") == "assistant"
            for c in m.get("tool_calls") or []]


def export_file(path: Path, tmp: Path) -> list[dict]:
    with contextlib.redirect_stdout(io.StringIO()):
        rc = halo_export.main([str(path), "--controller-type", "scripted", "--plan-placement", "split",
                               "--thinking-style", "none", "--ruleset", "v2", "--out", str(tmp)])
    if rc not in (0, None):
        raise SystemExit(f"halo_export failed on {path} (rc {rc})")
    rows = list(read_jsonl(tmp))
    for f in (tmp, Path(str(tmp) + ".halo.yaml")):
        f.unlink(missing_ok=True)
    return rows


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("trace_dirs", nargs="+")
    ap.add_argument("--out", required=True)
    ap.add_argument("--per-game", type=int, default=100)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--phase-weights", default="3000:3,9000:2")
    ap.add_argument("--wait-ticks", type=int, default=20)
    ap.add_argument("--code-sha", default="", help="commit the traces were played at, for rows whose git_sha is "
                    "unknown (a frozen export has no .git); checked by the caller against the export")
    a = ap.parse_args(argv)
    pw = phase_weights(a.phase_weights)
    st = Counter()
    systems, tools = Counter(), Counter()
    seen: set[str] = set()
    out = Path(a.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    files = []
    for d in a.trace_dirs:
        bid = Path(d).name
        files += [(bid, Path(f)) for f in iter_trace_files([d]) if "thinking" not in Path(f).name]
    with tempfile.TemporaryDirectory(prefix="hardbot_rows_") as td, open(out, "w") as fo:
        tmp = Path(td) / "x.jsonl"
        for bid, f in files:
            rows = export_file(f, tmp)
            st["games"] += 1
            kept = []
            for row in rows:
                st["exported"] += 1
                md = row.get("metadata") or {}
                seed, player, mid = int(md.get("seed", -1)), int(md.get("player", -1)), str(md.get("match_id", ""))
                if is_eval_seed(seed) or DEV_SEEDS[0] <= seed <= DEV_SEEDS[1] or seed < 0:
                    raise SystemExit(f"{f}: seed {seed} is an eval/dev seed or missing")
                if str(md.get("ruleset", "v1")) != "v2":
                    raise SystemExit(f"{f}: a row that is not ruleset v2")
                pairing = mid.split("__")[0]
                if pairing == "hard_vs_normal" and player == 1:
                    st["normal_seat_skipped"] += 1      # halo_export also writes the unrecorded normal seat's turns
                    continue
                if pairing not in ("hard_vs_hard", "hard_vs_normal") or player not in (0, 1):
                    raise SystemExit(f"{f}: a row from an unexpected seat ({mid} p{player})")
                sr = _strip_wait(row)
                if sr is None:
                    wr = _wait_row(row, a.wait_ticks)
                    if wr is None:
                        st["no_call"] += 1
                        continue
                    why = wait_justified(wr)
                    if not why:
                        st["wait_only_unjustified" if why == "" else "wait_only_unparsable"] += 1
                        continue
                    st[f"wait_only_kept_{why}"] += 1
                    sr = wr
                if _unlisted_ids(sr):
                    st["unlisted_id"] += 1
                    continue
                key = hashlib.sha1(json.dumps(sr["prompt"][1:], sort_keys=True).encode()).hexdigest()
                if key in seen:
                    st["duplicate"] += 1
                    continue
                seen.add(key)
                if not sr["prompt"] or sr["prompt"][-1].get("role") != "assistant" or not sr["prompt"][-1].get("tool_calls"):
                    raise SystemExit(f"{f}: a row that does not end with an assistant tool call")
                md = dict(md, source="hardbot", level="hard", batch_id=bid)
                if a.code_sha and str(md.get("git_sha", "")) in ("", "unknown"):
                    md["git_sha"] = a.code_sha
                sr = dict(sr, metadata=md)
                kept.append(sr)
            st["eligible"] += len(kept)
            rng = random.Random(f"{a.seed}:{f.name}")
            keyed = sorted(kept, key=lambda r: -(rng.random() ** (1.0 / weight(int(r["metadata"].get("tick", 0)), pw))))
            for r in keyed[: a.per_game]:
                systems[hashlib.sha256(r["prompt"][0]["content"].encode()).hexdigest()] += 1
                tools[hashlib.sha256(json.dumps(r["tools"], sort_keys=True).encode()).hexdigest()] += 1
                st["written"] += 1
                st[f"calls_{min(len(calls(r)), 6)}"] += 1
                fo.write(json.dumps(r, ensure_ascii=False) + "\n")
            print(json.dumps({"file": f.name, "rows": len(rows), "eligible": len(kept), "written": st["written"]}),
                  flush=True)
    if len(systems) != 1 or len(tools) != 1:
        out.unlink(missing_ok=True)
        raise SystemExit(f"expected one system prompt and one tool list, got {len(systems)} and {len(tools)}")
    stats = dict(sorted(st.items()), system_sha256=next(iter(systems)), tools_sha256=next(iter(tools)),
                 per_game=a.per_game, seed=a.seed, phase_weights=a.phase_weights)
    Path(str(out) + ".stats.json").write_text(json.dumps(stats, indent=1) + "\n")
    print(json.dumps(stats))
    return 0


if __name__ == "__main__":
    sys.exit(main())
