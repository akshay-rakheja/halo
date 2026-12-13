"""Shard planning, shard merging and trace digests for hybrid (Mac + HF Jobs) batch runs. Stdlib only.

A batch expands into game units: one pairing x one faction order x one seed (repeats stay together). split() deals
the units into one local shard (sized for the Mac) and K cloud shards (sized so every shard ends at the same time),
and copies `canaries` units into both the local shard and a cloud shard: the determinism gate compares those games.
Each shard is an ordinary run_batch batch file whose pairings are units with one seed and one faction order, so its
match ids are the original batch's. merge() turns the shard outputs back into one batch directory and manifest.
"""
from __future__ import annotations

import gzip
import hashlib
import json
import math
import os
import shutil
import sys
from pathlib import Path

HARNESS = Path(__file__).resolve().parent.parent
if str(HARNESS) not in sys.path:
    sys.path.insert(0, str(HARNESS))
import run_batch  # noqa: E402
from common import read_jsonl  # noqa: E402

SHARD_KEYS_DROPPED = ("pairings", "variants", "_doc", "seeds", "factions", "llama_servers")


# ----------------------------------------------------------------------------- units and shards
def check_cloud_batch(batch: dict) -> None:
    """Cloud shards run scripted games only: no LLM endpoints, no llama-servers."""
    if batch.get("llama_servers"):
        raise ValueError("batch starts llama-servers; cloud shards run scripted games only")
    for j in run_batch.expand_jobs(batch, Path("/nonexistent")):
        if j["endpoints"]:
            raise ValueError(f"{j['match_id']} has an LLM seat ({j['endpoints']}); cloud shards run scripted games only")


def game_units(batch: dict) -> list[dict]:
    """The batch's games as units in batch order: a pairing copy with one seed and one faction order."""
    units = []
    for pi, pairing in enumerate(batch.get("pairings") or []):
        one = dict(batch, pairings=[pairing])
        jobs = run_batch.expand_jobs(one, Path("/nonexistent"))
        seen = set()
        for j in jobs:
            key = (tuple(j["factions"]), j["seed"])
            if key in seen:
                continue   # repeats of one seed and order stay one unit
            seen.add(key)
            u = dict(pairing, name=j["pairing"], seeds=[j["seed"]], factions=[list(j["factions"])])
            units.append(u)
    return units


def unit_match_ids(batch: dict, unit: dict) -> list[str]:
    return [j["match_id"] for j in run_batch.expand_jobs(dict(batch, pairings=[unit]), Path("/nonexistent"))]


def expected_match_ids(batch: dict) -> list[str]:
    return [j["match_id"] for j in run_batch.expand_jobs(batch, Path("/nonexistent"))]


def plan_sizes(n_units: int, local_rate: float, cloud_rate: float, k: int, overhead_min: float,
               canaries: int) -> dict:
    """Games per shard so the local shard and the K cloud shards finish together.
    Rates are games/minute (local: the whole Mac; cloud: one job); a cloud job starts `overhead_min` late (scheduling,
    Godot download, import). Canaries run on both sides, so the work is n_units + canaries."""
    work = n_units + canaries
    if k <= 0:
        return {"eta_min": work / local_rate if local_rate else 0.0, "local": n_units, "cloud": []}
    if local_rate <= 0:
        t = (work - canaries) / (k * cloud_rate) + overhead_min
        local = canaries
    else:
        t = (work + k * cloud_rate * overhead_min) / (local_rate + k * cloud_rate)
        local = max(canaries, min(n_units, round(local_rate * t)))
    remaining = work - local
    per = [remaining // k + (1 if i < remaining % k else 0) for i in range(k)]
    return {"eta_min": round(t, 1), "local": local, "cloud": per}


def split(batch: dict, k: int, local_rate: float, cloud_rate: float, overhead_min: float = 4.0,
          canaries: int = 0, run_id: str = "") -> dict:
    """Deal the batch's units into shards. Returns {"shards": [{name, kind, units, canaries}], "eta_min", ...}.
    Deterministic: same batch and arguments -> same shards. Canaries are evenly spaced units, played locally and
    by cloud shard (i % k)."""
    units = game_units(batch)
    n = len(units)
    canaries = min(canaries, n) if k > 0 else 0
    if k > 0 and local_rate <= 0 and canaries == 0:
        local_rate = 0.0
    sizes = plan_sizes(n, local_rate, cloud_rate, k, overhead_min, canaries)
    can_idx = sorted({min(n - 1, int((i + 0.5) * n / canaries)) for i in range(canaries)}) if canaries else []
    names = ["local"] + [f"c{i:03d}" for i in range(k)]
    target = [sizes["local"]] + list(sizes["cloud"])
    members: list[list[int]] = [[] for _ in names]
    dupes: list[list[int]] = [[] for _ in names]
    for c, ui in enumerate(can_idx):
        members[0].append(ui)
        dupes[1 + c % k].append(ui)
    can_set = set(can_idx)
    load = [len(members[0])] + [len(d) for d in dupes[1:]]
    for ui in range(n):
        if ui in can_set:
            continue
        best, best_r = None, None
        for s in range(len(names)):
            if target[s] <= load[s]:
                continue
            r = (load[s] + 1) / target[s]
            if best_r is None or r < best_r:
                best, best_r = s, r
        if best is None:   # rounding left a unit over: give it to the least loaded cloud shard (or local)
            best = min(range(1, len(names)) if k else [0], key=lambda s: load[s])
        members[best].append(ui)
        load[best] += 1
    shards = []
    for s, name in enumerate(names):
        idx = sorted(members[s] + dupes[s])
        if not idx and name == "local":
            continue
        shards.append({"name": name, "kind": "local" if s == 0 else "cloud", "unit_index": idx,
                       "canaries": sorted(set(idx) & can_set), "games": len(idx)})
    return {"units": units, "shards": shards, "eta_min": sizes["eta_min"], "canary_index": can_idx,
            "params": {"cloud_shards": k, "local_rate": local_rate, "cloud_rate": cloud_rate,
                       "overhead_min": overhead_min, "canaries": canaries, "run_id": run_id}}


def shard_batch(batch: dict, units: list[dict], shard: dict, run_id: str, batch_sha256: str) -> dict:
    """The run_batch file of one shard: the batch's settings + this shard's units; batch_id <batch_id>__<shard>."""
    bid = batch.get("batch_id")
    out = {k: v for k, v in batch.items() if k not in SHARD_KEYS_DROPPED}
    out["batch_id"] = f"{bid}__{shard['name']}"
    out["pairings"] = [units[i] for i in shard["unit_index"]]
    out["shard"] = {"of_batch": bid, "name": shard["name"], "kind": shard["kind"], "run_id": run_id,
                    "batch_sha256": batch_sha256, "games": shard["games"],
                    "canaries": [units[i]["name"] for i in shard["canaries"]]}
    return out


def check_split(batch: dict, shard_batches: list[dict], canary_ids: set[str]) -> None:
    """Every expected match id is in exactly one shard, except canaries (exactly one local + one cloud shard)."""
    expected = expected_match_ids(batch)
    count: dict[str, int] = {}
    for sb in shard_batches:
        for mid in expected_match_ids(sb):
            count[mid] = count.get(mid, 0) + 1
    exp = set(expected)
    extra = set(count) - exp
    if extra:
        raise AssertionError(f"shards play games not in the batch: {sorted(extra)[:5]}")
    for mid in expected:
        want = 2 if mid in canary_ids else 1
        if count.get(mid, 0) != want:
            raise AssertionError(f"{mid} is in {count.get(mid, 0)} shards (want {want})")


# ----------------------------------------------------------------------------- trace digests
def _h(obj) -> bytes:
    return (json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False) + "\n").encode("utf-8")


def trace_digest(path: str | Path) -> dict:
    """What must be identical across machines: outcome, decision stream (commands and their results per decision),
    teacher prompts, bot thinking/plan text and rewards. Per-decision hashes locate the first divergence."""
    start = end = None
    dec, prm, thk, rew = (hashlib.sha256() for _ in range(4))
    per, prompts = [], []
    n = 0
    for r in read_jsonl(path):
        t = r.get("type")
        if t == "match_start":
            start = r
        elif t == "match_end":
            end = r
        elif t == "decision":
            n += 1
            core = [r.get("player"), r.get("tick"), r.get("apply_tick"), r.get("commands"), r.get("results")]
            b = _h(core)
            dec.update(b)
            per.append(hashlib.sha256(b).hexdigest()[:16])
            pm = r.get("prompt_meta") or {}
            if "user_prompt" in pm or "system_prompt" in pm:
                pb = (str(pm.get("system_prompt", "")) + "\x00" + str(pm.get("user_prompt", ""))).encode("utf-8")
                prm.update(pb + b"\x01")
                prompts.append({"i": n - 1, "player": r.get("player"), "tick": r.get("tick"),
                                "sha256": hashlib.sha256(pb).hexdigest(), "bytes": len(pb)})
            thk.update(_h([r.get("thinking"), (r.get("raw") or {}).get("plan"), r.get("notes")]))
            rew.update(_h(r.get("reward")))
    if start is None or end is None:
        return {"complete": False, "decisions": n}
    return {"complete": True, "winner": end.get("winner"), "ticks": end.get("ticks"),
            "final_hash_hex": end.get("final_hash_hex"), "end_reason": end.get("end_reason"),
            "returns": end.get("returns"), "stats": hashlib.sha256(_h(end.get("stats"))).hexdigest()[:16],
            "git_sha": start.get("git_sha"), "decisions": n, "decision_digest": dec.hexdigest(),
            "prompt_digest": prm.hexdigest(), "prompts": len(prompts), "thinking_digest": thk.hexdigest(),
            "reward_digest": rew.hexdigest(), "per_decision": per, "prompt_list": prompts}


COMPARED = ("winner", "ticks", "final_hash_hex", "end_reason", "returns", "stats", "decisions", "decision_digest",
            "prompt_digest", "prompts", "thinking_digest", "reward_digest")


def compare_digests(a: dict, b: dict) -> dict:
    """{"identical": bool, "diff": [fields], "first_divergence": decision index or None}."""
    if not (a.get("complete") and b.get("complete")):
        return {"identical": False, "diff": ["incomplete"], "first_divergence": None}
    diff = [k for k in COMPARED if a.get(k) != b.get(k)]
    first = None
    if diff:
        pa, pb = a["per_decision"], b["per_decision"]
        first = next((i for i in range(min(len(pa), len(pb))) if pa[i] != pb[i]),
                     None if len(pa) == len(pb) else min(len(pa), len(pb)))
    return {"identical": not diff, "diff": diff, "first_divergence": first}


def find_trace(d: Path, mid: str) -> Path | None:
    for name in (f"{mid}.jsonl.gz", f"{mid}.jsonl"):
        if (d / name).exists():
            return d / name
    return None


def compare_dirs(dir_a: Path, dir_b: Path, ids: list[str] | None = None, prompt_samples: int = 6) -> dict:
    """Game-by-game comparison of two batch dirs (e.g. Mac vs cloud) over `ids` (default: ids in both)."""
    if ids is None:
        names = lambda d: {p.name.split(".jsonl")[0] for p in d.glob("*.jsonl*")
                           if not p.name.endswith((".thinking.jsonl", ".thinking.jsonl.gz"))}
        ids = sorted(names(dir_a) & names(dir_b))
    games, samples = [], []
    for mid in ids:
        ta, tb = find_trace(dir_a, mid), find_trace(dir_b, mid)
        if not ta or not tb:
            games.append({"match_id": mid, "identical": False, "diff": ["missing " + ("a" if not ta else "b")]})
            continue
        da, db = trace_digest(ta), trace_digest(tb)
        c = compare_digests(da, db)
        games.append({"match_id": mid, **c, "winner": [da.get("winner"), db.get("winner")],
                      "ticks": [da.get("ticks"), db.get("ticks")],
                      "final_hash_hex": [da.get("final_hash_hex"), db.get("final_hash_hex")],
                      "decisions": [da.get("decisions"), db.get("decisions")],
                      "decision_digest": [da.get("decision_digest", "")[:16], db.get("decision_digest", "")[:16]],
                      "prompts": [da.get("prompts"), db.get("prompts")],
                      "prompt_digest": [da.get("prompt_digest", "")[:16], db.get("prompt_digest", "")[:16]]})
        if len(samples) < prompt_samples and da.get("prompt_list") and db.get("prompt_list"):
            samples.extend(_prompt_bytes(ta, tb, da, db, mid, 2))
    same = sum(1 for g in games if g["identical"])
    return {"compared": len(games), "identical": same, "different": len(games) - same,
            "pass": bool(games) and same == len(games), "games": games, "prompt_byte_samples": samples[:prompt_samples]}


def _prompt_bytes(ta: Path, tb: Path, da: dict, db: dict, mid: str, k: int) -> list[dict]:
    """Byte-for-byte comparison of the teacher prompts of k decisions spread over the game (first, middle...)."""
    pl = da["prompt_list"]
    picks = sorted({pl[int(i * (len(pl) - 1) / max(1, k - 1))]["i"] for i in range(k)})

    def texts(path):
        out, n = {}, -1
        for r in read_jsonl(path):
            if r.get("type") != "decision":
                continue
            n += 1
            if n in picks:
                pm = r.get("prompt_meta") or {}
                out[n] = (str(pm.get("system_prompt", "")).encode("utf-8"), str(pm.get("user_prompt", "")).encode("utf-8"))
        return out
    a, b = texts(ta), texts(tb)
    res = []
    for i in picks:
        sa, ua = a.get(i, (b"", b""))
        sb, ub = b.get(i, (b"", b""))
        res.append({"match_id": mid, "decision": i, "system_bytes": [len(sa), len(sb)], "user_bytes": [len(ua), len(ub)],
                    "system_equal": sa == sb, "user_equal": ua == ub,
                    "user_sha256": hashlib.sha256(ua).hexdigest()[:16]})
    return res


# ----------------------------------------------------------------------------- merge
def _trace_ends(path: Path) -> tuple[dict | None, dict | None]:
    """(match_start, match_end) of a trace, reading only those two lines' JSON."""
    opener = gzip.open if str(path).endswith(".gz") else open
    first = last = None
    with opener(path, "rt", encoding="utf-8") as f:
        for line in f:
            if first is None:
                first = line
            if line.strip():
                last = line
    try:
        s = json.loads(first) if first else None
        e = json.loads(last) if last else None
    except json.JSONDecodeError:
        return None, None
    return s, (e if e and e.get("type") == "match_end" else None)


def check_shard_dir(d: Path, manifest: dict, git_sha: str | None, deep: bool = True) -> list[str]:
    """Problems with one shard's output: ok games without a complete trace, a trace whose outcome or git sha does
    not match the manifest, failed replay verification."""
    probs = []
    for m in manifest.get("matches", []):
        if m.get("status") != "ok":
            continue
        mid = m["match_id"]
        t = find_trace(d, mid)
        if not t:
            probs.append(f"{mid}: no trace")
            continue
        if "verify" in m and not m["verify"].get("ok"):
            probs.append(f"{mid}: replay verify failed")
        if not deep:
            continue
        s, e = _trace_ends(t)
        if not s or not e:
            probs.append(f"{mid}: trace incomplete")
            continue
        summ = m.get("summary") or {}
        if (e.get("winner"), e.get("ticks")) != (summ.get("winner"), summ.get("ticks")):
            probs.append(f"{mid}: trace end {e.get('winner')}/{e.get('ticks')} != manifest {summ.get('winner')}/{summ.get('ticks')}")
        if git_sha and s.get("git_sha") != git_sha:
            probs.append(f"{mid}: trace git_sha {s.get('git_sha')} != {git_sha}")
    return probs


def _place(src: Path, dst: Path, gzip_it: bool = False) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists():
        dst.unlink()
    if gzip_it:
        with open(src, "rb") as fi, gzip.open(dst, "wb", compresslevel=6) as fo:
            shutil.copyfileobj(fi, fo)
        return
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)


def merge(batch: dict, shard_dirs: list[dict], out_dir: Path, canary_ids: set[str], quarantine_dir: Path | None,
          gate_required: bool = True, git_sha: str | None = None) -> dict:
    """Merge shard outputs into one batch dir.

    shard_dirs: [{"name", "kind": "local"|"cloud", "dir": Path, "manifest": dict, "provenance": dict}].
    Games in both a local and a cloud shard (canaries and any overlap) are compared; the gate passes when at least
    one such game exists, every declared canary was compared and all are identical. If the gate does not pass and
    gate_required, cloud games go to quarantine_dir, never into out_dir. A game kept from several shards: an ok
    local copy first, then any ok copy, then a failed one."""
    expected = expected_match_ids(batch)
    exp_set = set(expected)
    copies: dict[str, list[tuple[dict, dict]]] = {}
    for sd in shard_dirs:
        for m in sd["manifest"].get("matches", []):
            copies.setdefault(m["match_id"], []).append((sd, m))
    # determinism gate: games played on both sides
    both = sorted(mid for mid, cs in copies.items()
                  if {c[0]["kind"] for c in cs if c[1].get("status") == "ok"} >= {"local", "cloud"})
    gate_games = []
    for mid in both:
        loc = next(c for c in copies[mid] if c[0]["kind"] == "local" and c[1].get("status") == "ok")
        cld = next(c for c in copies[mid] if c[0]["kind"] == "cloud" and c[1].get("status") == "ok")
        ta, tb = find_trace(loc[0]["dir"], mid), find_trace(cld[0]["dir"], mid)
        if not ta or not tb:
            gate_games.append({"match_id": mid, "identical": False, "diff": ["missing trace"], "cloud_shard": cld[0]["name"]})
            continue
        c = compare_digests(trace_digest(ta), trace_digest(tb))
        gate_games.append({"match_id": mid, "cloud_shard": cld[0]["name"], **c})
    uncompared = sorted(canary_ids - set(both))
    differ = [g for g in gate_games if not g["identical"]]
    if differ:
        status = "fail"
    elif not gate_games or uncompared:
        status = "incomplete"
    else:
        status = "pass"
    gate = {"status": status, "compared": len(gate_games), "identical": len(gate_games) - len(differ),
            "different": [g["match_id"] for g in differ], "canaries_not_compared": uncompared,
            "cloud_shards_checked": sorted({g["cloud_shard"] for g in gate_games}), "games": gate_games}
    cloud_ok = status == "pass" or not gate_required

    out_dir.mkdir(parents=True, exist_ok=True)
    kept, quarantined, dup_ok = [], [], []
    for mid in sorted(copies):
        cs = copies[mid]
        if not cloud_ok:
            q = [c for c in cs if c[0]["kind"] == "cloud"]
            cs = [c for c in cs if c[0]["kind"] == "local"]
            if q and quarantine_dir is not None:
                quarantined.append(_copy_game(q[0][0], q[0][1], quarantine_dir))
        if not cs:
            continue
        oks = [c for c in cs if c[1].get("status") == "ok"]
        pick = next((c for c in oks if c[0]["kind"] == "local"), oks[0] if oks else cs[0])
        if len(oks) > 1 and mid not in canary_ids and mid not in both:
            dup_ok.append(mid)
        kept.append(_copy_game(pick[0], pick[1], out_dir))
    have = {m["match_id"] for m in kept}
    missing = [mid for mid in expected if mid not in have]
    failed = [m["match_id"] for m in kept if m.get("status") != "ok"]
    unexpected = sorted(have - exp_set)
    if quarantined and quarantine_dir is not None:
        qman = {"batch_id": batch.get("batch_id"), "quarantined": True, "reason": f"determinism gate {status}",
                "determinism_gate": gate, "matches": quarantined}
        (quarantine_dir / "manifest.json").write_text(json.dumps(qman, indent=1))
    return {"matches": kept, "missing": missing, "failed": failed, "unexpected": unexpected,
            "duplicates_ok": dup_ok, "quarantined": [m["match_id"] for m in quarantined], "determinism_gate": gate}


def _copy_game(sd: dict, m: dict, dest: Path) -> dict:
    """Copy one game's files from a shard dir into dest (traces gzipped) and rewrite its manifest paths."""
    src, mid = sd["dir"], m["match_id"]
    t = find_trace(src, mid)
    if t:
        _place(t, dest / f"{mid}.jsonl.gz", gzip_it=not str(t).endswith(".gz"))
    for rel in (f"replays/{mid}.replay.json", f"replays/{mid}.thinking.jsonl", f"configs/{mid}.json",
                f"logs/{mid}.log", f"logs/{mid}.verify.log"):
        if (src / rel).exists():
            _place(src / rel, dest / rel)
    e = json.loads(json.dumps(m))
    e["shard"] = sd["name"]
    e["config_path"] = str(dest / "configs" / f"{mid}.json")
    e["log_path"] = str(dest / "logs" / f"{mid}.log")
    if isinstance(e.get("summary"), dict):
        if "trace" in e["summary"]:
            e["summary"]["trace"] = str(dest / f"{mid}.jsonl")
        if "replay" in e["summary"]:
            e["summary"]["replay"] = str(dest / "replays" / f"{mid}.replay.json")
    return e


def file_sha256(path: str | Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def ceil_minutes(seconds: float) -> int:
    return int(math.ceil(max(0.0, seconds) / 60.0))
