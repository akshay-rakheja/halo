#!/usr/bin/env python3
"""Audit one collected half of league_v2d before the next step (docs/data-v2.md §3).

usage: audit.py BATCH.json MERGED_DIR EXPECTED_SHA [--replays N] [--seed S]

Checks: every pairing has exactly one ok game; manifest, every trace's match_start and every replay carry the frozen
sha and ruleset v2; seeds match the batch and none is an eval seed; the determinism gate passed; validate_traces over
the whole dir; N random replays re-run to the same final hash with the lane's game/ (the frozen tree). Then the
outcome spread: end reasons, length, Suits share, games per focus variant. Exit 1 on any failed check.
"""
import argparse, collections, gzip, json, random, statistics, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]


def first_line(p: Path) -> dict:
    with (gzip.open(p, "rt") if p.suffix == ".gz" else open(p)) as f:
        return json.loads(f.readline())


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("batch"); ap.add_argument("merged"); ap.add_argument("sha")
    ap.add_argument("--replays", type=int, default=40); ap.add_argument("--seed", type=int, default=1)
    a = ap.parse_args()
    batch = json.loads(Path(a.batch).read_text())
    d = Path(a.merged)
    man = json.loads((d / "manifest.json").read_text())
    bad = []
    def check(ok, msg):
        print(("ok    " if ok else "FAIL  ") + msg)
        if not ok:
            bad.append(msg)

    ms = man["matches"]
    st = collections.Counter(m.get("status") for m in ms)
    by_pair = collections.Counter(m["pairing"] for m in ms if m.get("status") == "ok")
    pairs = {p["name"] for p in batch["pairings"]}
    check(man.get("git_sha") == a.sha, f"manifest git_sha {str(man.get('git_sha'))[:10]}")
    check(st.get("ok", 0) == len(pairs) and len(st) == 1, f"games ok {st.get('ok', 0)} of {len(pairs)}; statuses {dict(st)}")
    check(set(by_pair) == pairs and max(by_pair.values()) == 1, "every pairing has exactly one ok game")
    check(not man.get("missing") and not man.get("failed") and not man.get("unexpected"),
          f"missing {len(man.get('missing') or [])}, failed {len(man.get('failed') or [])}, unexpected {len(man.get('unexpected') or [])}")
    gate = man.get("determinism_gate") or {}
    check(gate.get("status") == "pass", f"determinism gate {gate.get('status')} ({gate.get('identical')}/{gate.get('compared')} canaries identical)")
    seeds = {p["name"]: p["seeds"][0] for p in batch["pairings"]}
    check(all(int(m["seed"]) == seeds[m["pairing"]] for m in ms), "every game's seed is its pairing's seed")
    check(not any(900000 <= int(m["seed"]) <= 909999 for m in ms), "no eval seed (900000-909999)")

    # every trace's match_start: frozen sha, ruleset v2, seed
    wrong = []
    for m in ms:
        t = d / f"{m['match_id']}.jsonl.gz"
        if not t.exists():
            wrong.append(f"{m['match_id']}: no trace"); continue
        h = first_line(t)
        if h.get("git_sha") != a.sha or (h.get("config") or {}).get("ruleset") != "v2" or int(h.get("seed", -1)) != int(m["seed"]):
            wrong.append(f"{m['match_id']}: sha {str(h.get('git_sha'))[:10]} ruleset {(h.get('config') or {}).get('ruleset')} seed {h.get('seed')}")
    check(not wrong, f"{len(ms) - len(wrong)}/{len(ms)} traces start with the frozen sha, ruleset v2 and their seed" + (f"; e.g. {wrong[:3]}" if wrong else ""))

    # schema
    r = subprocess.run([sys.executable, str(REPO / "harness" / "validate_traces.py"), str(d)], capture_output=True, text=True)
    tail = [l for l in r.stdout.splitlines() if l.strip().startswith("{")][-1:] or r.stdout.splitlines()[-1:]
    check(r.returncode == 0, f"validate_traces exit {r.returncode}: {tail[0] if tail else ''}")

    # random replays re-run with the frozen tree
    reps = sorted((d / "replays").glob("*.replay.json"))
    pick = random.Random(a.seed).sample(reps, min(a.replays, len(reps)))
    def one(f):
        p = subprocess.run(["godot", "--headless", "--path", str(REPO / "game"), "-s", "res://runner/cli_main.gd", "--",
                            f"--verify-replay={f}"], capture_output=True, text=True, timeout=900)
        return None if p.returncode == 0 and '"ok":true' in p.stdout.replace(" ", "") else f.name
    with ThreadPoolExecutor(6) as ex:
        failed = [x for x in ex.map(one, pick) if x]
    shard_of = {m["match_id"]: m.get("shard") for m in ms}
    spread = collections.Counter(shard_of.get(f.name.replace(".replay.json", "")) for f in pick)
    check(not failed, f"replays re-run to the same hash: {len(pick) - len(failed)}/{len(pick)} (shards {dict(spread)})" + (f"; failed {failed[:5]}" if failed else ""))

    # outcome spread
    ends = collections.Counter(m["summary"].get("end_reason") for m in ms)
    mins = [m["summary"]["ticks"] / 20 / 60 for m in ms]
    cross = [m for m in ms if m["summary"].get("winner") in (0, 1)]
    suits = sum(m["factions"][m["summary"]["winner"]] == "suits" for m in cross)
    focus = collections.Counter(p.get("focus") for p in batch["pairings"] if p.get("focus"))
    print(f"\nend reasons {dict(ends)}; median {statistics.median(mins):.1f} min; Suits win {suits}/{len(cross)} "
          f"({100 * suits / max(1, len(cross)):.1f}%) of decisive games; focus games per variant {min(focus.values(), default=0)}-{max(focus.values(), default=0)} "
          f"over {len(focus)} variants; shards {dict(collections.Counter(m.get('shard') for m in ms))}")
    print(f"\n{'AUDIT PASS' if not bad else 'AUDIT FAIL: ' + '; '.join(bad)}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
