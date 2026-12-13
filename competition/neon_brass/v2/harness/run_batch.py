#!/usr/bin/env python3
"""Run a batch of headless Neon Brass matches in parallel and aggregate the results.

Usage:
    python3 harness/run_batch.py harness/batches/smoke.json
    python3 harness/run_batch.py BATCH.json --parallel 4 --verify --out traces
    python3 harness/run_batch.py --stats-only traces/<batch_id>

Batch file (JSON):
{
  "batch_id": "smoke",                       # output dir traces/<batch_id>/
  "base_config": {"max_ticks": 12000, "time_mode": "fast"},   # merged into every match config (§6)
  "pairings": [{"name": "bot_vs_bot", "p0": {"type": "scripted"}, "p1": {"type": "scripted", "level": "hard"}}],
  "seeds": [1, 2, 3]  or  {"start": 1, "count": 10},
  "factions": [["hackers", "suits"], ["suits", "hackers"]],   # default: all 4 combos
  "repeats": 1,
  "parallel": 4,                             # default: cpu_count/2
  "timeout_s": 3600,
  "endpoint_concurrency": {"http://127.0.0.1:11434": 1},     # LLM endpoints default to 1
  "verify_replays": false,
  "dev_fakes": false,                        # force the runner's dev fake sim + bots
  "purpose": "train",                        # "eval" may use the reserved eval seeds (eval_split.json)
  "llama_servers": [{"gguf": "local:gemma-4-E2B_q4_0-it.gguf", "port": 18080, "ctx": 8192, "args": []}]
}
Ruleset v2 (docs/spec-v2.md §1): "base_config": {"ruleset": "v2", ...}. Without a "map" a v2 match uses the sim's
rules.default_map (not v1's district_one); "map": "pool" lets the sim pick rules.map_pool[seed % len]. A pairing may
carry "config": {...}, match-config overrides for its games only (e.g. {"map": "canal_cross"}). The runner's summary
(manifest) records ruleset, the resolved map and end_reason; stats.json adds rulesets, end_reasons and by_map.
Seeds reserved for evaluation (harness/eval_split.json) are skipped unless "purpose" is "eval";
an eval batch must use only those seeds.
llama_servers are started before the matches with the game's flags (--jinja, same as
model_downloader.gd) unless one already answers on that port, and stopped at the end. "local:<file>"
means the game's local model folder (user://models/local, override with $NB_MODELS_LOCAL).
Outputs in traces/<batch_id>/: <match_id>.jsonl traces, replays/, configs/, logs/,
manifest.json (one entry per match) and stats.json (aggregates). One summary line per match
is printed as it finishes; the aggregate table is printed at the end. The manifest is rewritten
after every match and merges with an existing one, so an interrupted run loses nothing.

Long unattended runs (data collection overnight):
    python3 harness/run_batch.py harness/batches/overnight.json --hours 8 --resume
    python3 harness/run_batch.py harness/batches/overnight.json --until 07:30 --resume
--resume skips matches that already finished (trace has a match_end line). --hours/--until repeat
the batch with fresh seeds (the seed block shifted by its span each round) until the deadline;
no new match starts after it, running ones finish (bounded by timeout_s).
"""
from __future__ import annotations

import argparse
import itertools
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.request
from collections import defaultdict
from contextlib import contextmanager
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from common import (CLI_SCRIPT, GAME_DIR, TRACES_DIR, controller_label, endpoint_key,  # noqa: E402
                    find_godot, git_sha, host_info, is_eval_seed, local_model_path)

ALL_FACTIONS = [["hackers", "suits"], ["suits", "hackers"], ["hackers", "hackers"], ["suits", "suits"]]
DEFAULT_BASE = {
    "map": "res://data/maps/district_one.json",
    "max_ticks": 72000,
    "time_mode": "fast",
    "speed": 1.0,
    "fixed_latency_ticks": 0,
    "headless": True,
}


# ----------------------------------------------------------------------------- expansion
def expand_seeds(spec) -> list[int]:
    if isinstance(spec, dict):
        start = int(spec.get("start", 1))
        return list(range(start, start + int(spec.get("count", 1))))
    if isinstance(spec, int):
        return [spec]
    return [int(s) for s in (spec or [1])]


def shift_seeds(spec, rnd: int):
    """Seed spec for repeat round `rnd` (0 = unchanged): the block moves by its own span."""
    if rnd == 0:
        return spec
    seeds = expand_seeds(spec)
    span = max(seeds) - min(seeds) + 1
    return [x + rnd * span for x in seeds]


def trace_complete(path) -> bool:
    """True when a trace file ends with its match_end line (the match finished and was written)."""
    p = Path(path)
    if not p.exists() or p.stat().st_size == 0:
        return False
    with open(p, "rb") as f:
        f.seek(max(0, p.stat().st_size - 65536))
        tail = f.read().decode("utf-8", "replace").strip().splitlines()
    return bool(tail) and '"match_end"' in tail[-1]


def parse_deadline(hours: float | None, until: str | None, now: float | None = None) -> float | None:
    """Epoch seconds for --hours N or --until HH:MM (next occurrence, local time)."""
    now = time.time() if now is None else now
    if hours:
        return now + hours * 3600
    if until:
        hh, mm = (int(x) for x in until.split(":"))
        lt = time.localtime(now)
        t = time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday, hh, mm, 0, 0, 0, -1))
        return t if t > now else t + 86400
    return None


def split_seeds(batch: dict, seeds: list[int]) -> list[int]:
    """Seeds this batch may play: eval batches only reserved eval seeds, others none of them."""
    if batch.get("purpose") == "eval":
        bad = [x for x in seeds if not is_eval_seed(x)]
        if bad:
            raise ValueError(f"eval batch uses seeds outside harness/eval_split.json: {bad[:5]}")
        return seeds
    kept = [x for x in seeds if not is_eval_seed(x)]
    if len(kept) < len(seeds):
        print(f"skipping {len(seeds) - len(kept)} reserved eval seeds", file=sys.stderr)
    return kept


def _server_up(url: str) -> bool:
    try:
        with urllib.request.urlopen(url + "/health", timeout=2) as r:
            return r.status == 200
    except OSError:
        return False


@contextmanager
def llama_servers(specs: list[dict], log_dir: Path, wait_s: float = 180.0):
    """Start the batch's llama-servers (unless already up on their port); stop them on exit."""
    procs = []
    try:
        for sp in specs:
            port = int(sp.get("port", 8080))
            url = f"http://127.0.0.1:{port}"
            if _server_up(url):
                print(f"llama-server already up at {url}", file=sys.stderr)
                continue
            gguf = local_model_path(str(sp["gguf"]))
            if not gguf.exists():
                raise FileNotFoundError(f"llama_servers: {gguf} not found")
            binary = sp.get("bin") or shutil.which("llama-server") or "/opt/homebrew/bin/llama-server"
            log_dir.mkdir(parents=True, exist_ok=True)
            log = open(log_dir / f"llama_server_{port}.log", "w")
            cmd = [binary, "-m", str(gguf), "--host", "127.0.0.1", "--port", str(port),
                   "-c", str(int(sp.get("ctx", 8192))), "--jinja"] + [str(x) for x in sp.get("args", [])]
            procs.append((subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT), log))
            t_end = time.time() + wait_s
            while not _server_up(url):
                if procs[-1][0].poll() is not None or time.time() > t_end:
                    raise RuntimeError(f"llama-server on port {port} did not start; see {log.name}")
                time.sleep(1)
            print(f"llama-server up at {url} ({gguf.name})", file=sys.stderr)
        yield
    finally:
        for p, log in procs:
            p.terminate()
            try:
                p.wait(timeout=20)
            except subprocess.TimeoutExpired:
                p.kill()
            log.close()


def base_config(batch: dict, overrides: dict | None = None) -> dict:
    """DEFAULT_BASE + the batch's base_config (+ a pairing's "config" overrides). A v2 config that names no map
    leaves it to the sim (rules.default_map, spec-v2 §1) instead of taking v1's district_one default."""
    bc = dict(batch.get("base_config", {}))
    bc.update(overrides or {})
    base = dict(DEFAULT_BASE)
    if str(bc.get("ruleset", "v1")) != "v1" and "map" not in bc:
        del base["map"]
    base.update(bc)
    if batch.get("dev_fakes"):
        base["dev_fakes"] = True
    return base


def expand_jobs(batch: dict, out_dir: Path) -> list[dict]:
    """Batch spec -> list of job dicts, each holding a full §6 match config."""
    base = base_config(batch)
    pairings = batch.get("pairings") or [{"name": "scripted_vs_scripted", "p0": {"type": "scripted"}, "p1": {"type": "scripted"}}]
    factions = batch.get("factions") or ALL_FACTIONS
    seeds = split_seeds(batch, expand_seeds(batch.get("seeds", [1])))
    repeats = int(batch.get("repeats", 1))
    jobs = []
    for pi, pairing in enumerate(pairings):
        pname = pairing.get("name") or f"pairing{pi}"
        # A pairing may carry its own seeds and faction orders (a league draws one seed and one side per game);
        # --hours rounds shift only the batch-level seeds.
        p_seeds = split_seeds(batch, expand_seeds(pairing["seeds"])) if "seeds" in pairing else seeds
        p_factions = pairing.get("factions") or factions
        p_base = base_config(batch, pairing["config"]) if pairing.get("config") else base
        for (f0, f1), seed, rep in itertools.product(p_factions, p_seeds, range(repeats)):
            mid = f"{pname}__{f0[0]}{f1[0]}__s{seed}" + (f"_r{rep}" if repeats > 1 else "")
            cfg = json.loads(json.dumps(p_base))
            cfg.update({
                "seed": seed,
                "match_id": mid,
                "players": [
                    {"faction": f0, "controller": pairing["p0"]},
                    {"faction": f1, "controller": pairing["p1"]},
                ],
                "trace_path": str(out_dir / f"{mid}.jsonl"),
                "replay_path": str(out_dir / "replays" / f"{mid}.replay.json"),
            })
            endpoints = sorted({e for e in (endpoint_key(pairing["p0"]), endpoint_key(pairing["p1"])) if e})
            jobs.append({
                "match_id": mid, "pairing": pname, "factions": [f0, f1], "seed": seed, "repeat": rep,
                "labels": [controller_label(pairing["p0"]), controller_label(pairing["p1"])],
                "endpoints": endpoints, "config": cfg,
                "config_path": str(out_dir / "configs" / f"{mid}.json"),
                "log_path": str(out_dir / "logs" / f"{mid}.log"),
            })
    return jobs


# ----------------------------------------------------------------------------- running
def godot_cmd(godot: str, args: list[str]) -> list[str]:
    return [godot, "--headless", "--path", str(GAME_DIR), "-s", CLI_SCRIPT, "--", *args]


def ensure_imported(godot: str, quiet: bool = True) -> None:
    """Refresh .godot/ (global class cache) so class_name scripts from all lanes resolve."""
    subprocess.run([godot, "--headless", "--path", str(GAME_DIR), "--import"],
                   stdout=subprocess.DEVNULL if quiet else None, stderr=subprocess.DEVNULL if quiet else None, timeout=600)


def parse_summary(stdout: str) -> dict | None:
    """Last stdout line that is a JSON object (the runner prints exactly one)."""
    for line in reversed(stdout.splitlines()):
        line = line.strip()
        if line.startswith("{") and line.endswith("}"):
            try:
                return json.loads(line)
            except json.JSONDecodeError:
                continue
    return None


class Scheduler:
    """Runs jobs as subprocesses: at most `parallel` at once and at most
    `endpoint_concurrency[ep]` (default 1) concurrently per LLM endpoint."""

    def __init__(self, cmd_for, parallel: int, endpoint_limits: dict | None = None, timeout_s: float = 3600,
                 on_done=None, poll_s: float = 0.05, deadline: float | None = None):
        self.deadline = deadline   # epoch seconds: start no new job after it
        self.cmd_for = cmd_for
        self.parallel = max(1, parallel)
        self.limits = endpoint_limits or {}
        self.timeout_s = timeout_s
        self.on_done = on_done
        self.poll_s = poll_s
        self.max_seen_per_endpoint: dict[str, int] = defaultdict(int)

    def _ep_ok(self, job, busy) -> bool:
        return all(busy[e] < int(self.limits.get(e, 1)) for e in job.get("endpoints", []))

    def run(self, jobs: list[dict], env: dict | None = None) -> list[dict]:
        pending = list(jobs)
        running: list[tuple[dict, subprocess.Popen, float, object]] = []
        busy: dict[str, int] = defaultdict(int)
        done: list[dict] = []
        while pending or running:
            if self.deadline is not None and time.time() >= self.deadline:
                pending = []   # out of time: let running matches finish, start nothing new
            # start what fits
            i = 0
            while i < len(pending) and len(running) < self.parallel:
                job = pending[i]
                if self._ep_ok(job, busy):
                    pending.pop(i)
                    Path(job["log_path"]).parent.mkdir(parents=True, exist_ok=True)
                    log = open(job["log_path"], "w+", encoding="utf-8")
                    # stdout + stderr go to the log file (a pipe could fill up and block the child)
                    proc = subprocess.Popen(self.cmd_for(job), stdout=log, stderr=subprocess.STDOUT, text=True, env=env)
                    for e in job.get("endpoints", []):
                        busy[e] += 1
                        self.max_seen_per_endpoint[e] = max(self.max_seen_per_endpoint[e], busy[e])
                    running.append((job, proc, time.time(), log))
                else:
                    i += 1
            # reap
            still = []
            for job, proc, t0, log in running:
                rc = proc.poll()
                timed_out = rc is None and time.time() - t0 > self.timeout_s
                if rc is None and not timed_out:
                    still.append((job, proc, t0, log))
                    continue
                if timed_out:
                    proc.kill()
                    rc = proc.wait()
                log.flush()
                log.seek(0)
                out = log.read()
                log.close()
                for e in job.get("endpoints", []):
                    busy[e] -= 1
                summary = parse_summary(out)
                ok = rc == 0 and summary is not None and "winner" in summary
                res = dict(job, exit_code=rc, wall_s=round(time.time() - t0, 3), summary=summary,
                           status="ok" if ok else ("timeout" if timed_out else "failed"))
                done.append(res)
                if self.on_done:
                    self.on_done(res)
            running = still
            if running:
                time.sleep(self.poll_s)
        return done


# ----------------------------------------------------------------------------- stats
def _wavg(pairs):
    num = sum(v * w for v, w in pairs)
    den = sum(w for _, w in pairs)
    return num / den if den else 0.0


def aggregate(results: list[dict]) -> dict:
    ok = [r for r in results if r.get("status") == "ok"]
    by_label = defaultdict(lambda: {"matches": 0, "wins": 0, "losses": 0, "draws": 0, "_lat": [], "_cost": [], "decisions": 0, "timeouts": 0})
    by_faction = defaultdict(lambda: {"matches": 0, "wins": 0, "losses": 0, "draws": 0})
    by_pairing = defaultdict(lambda: {"matches": 0, "p0_wins": 0, "p1_wins": 0, "draws": 0, "_ticks": []})
    for r in ok:
        s = r["summary"]
        w = int(s.get("winner", 2))
        pp = by_pairing[r["pairing"]]
        pp["matches"] += 1
        pp["_ticks"].append(int(s.get("ticks", 0)))
        pp[{0: "p0_wins", 1: "p1_wins"}.get(w, "draws")] += 1
        players = s.get("players") or [{}, {}]
        for p in (0, 1):
            outcome = "draws" if w not in (0, 1) else ("wins" if w == p else "losses")
            lab = by_label[r["labels"][p]]
            lab["matches"] += 1
            lab[outcome] += 1
            pl = players[p] if p < len(players) else {}
            n = int(pl.get("decisions", 0))
            lab["decisions"] += n
            lab["timeouts"] += int(pl.get("timeouts", 0))
            lab["_lat"].append((float(pl.get("avg_latency_ms", 0.0)), n))
            lab["_cost"].append((float(pl.get("avg_cost_ticks", 0.0)), n))
            fac = by_faction[r["factions"][p]]
            fac["matches"] += 1
            fac[outcome] += 1

    def finish_rate(d):
        m = d["matches"]
        d["win_rate"] = round(d["wins"] / m, 4) if m else 0.0
        return d

    labels = {}
    for k, d in by_label.items():
        d["avg_think_ms"] = round(_wavg(d.pop("_lat")), 2)
        d["avg_cost_ticks"] = round(_wavg(d.pop("_cost")), 3)
        labels[k] = finish_rate(d)
    pairings = {}
    for k, d in by_pairing.items():
        t = d.pop("_ticks")
        d["avg_ticks"] = round(sum(t) / len(t), 1) if t else 0
        d["p0_win_rate"] = round(d["p0_wins"] / d["matches"], 4) if d["matches"] else 0.0
        pairings[k] = d
    ticks = [int(r["summary"].get("ticks", 0)) for r in ok]
    walls = [int(r["summary"].get("wall_ms", 0)) for r in ok]
    out = {
        "matches": len(results), "ok": len(ok), "failed": len(results) - len(ok),
        "avg_match_ticks": round(sum(ticks) / len(ticks), 1) if ticks else 0,
        "avg_match_minutes": round(sum(ticks) / len(ticks) / 1200.0, 2) if ticks else 0,
        "avg_wall_ms": round(sum(walls) / len(walls), 1) if walls else 0,
        "draws": sum(1 for r in ok if int(r["summary"].get("winner", 2)) not in (0, 1)),
        "by_controller": labels, "by_faction": {k: finish_rate(v) for k, v in by_faction.items()},
        "by_pairing": pairings,
        "verify": {"checked": sum(1 for r in results if "verify" in r),
                   "passed": sum(1 for r in results if r.get("verify", {}).get("ok"))},
    }
    out.update(_v2_aggregates(ok))
    return out


def _v2_aggregates(ok: list[dict]) -> dict:
    """Ruleset, end reason (spec-v2 §9) and per-map tallies from summaries that record them (none for older runs)."""
    out = {}
    rulesets = sorted({str(r["summary"]["ruleset"]) for r in ok if "ruleset" in r["summary"]})
    if rulesets:
        out["rulesets"] = rulesets
    reasons = defaultdict(int)
    for r in ok:
        if "end_reason" in r["summary"]:
            reasons[str(r["summary"]["end_reason"])] += 1
    if reasons:
        out["end_reasons"] = dict(sorted(reasons.items()))
    by_map = defaultdict(list)
    for r in ok:
        if r["summary"].get("map"):
            by_map[str(r["summary"]["map"])].append(int(r["summary"].get("ticks", 0)))
    if by_map:
        out["by_map"] = {m: {"matches": len(t), "avg_minutes": round(sum(t) / len(t) / 1200.0, 2)}
                         for m, t in sorted(by_map.items())}
    return out


def format_stats(st: dict) -> str:
    lines = [f"matches {st['ok']}/{st['matches']} ok, {st['failed']} failed, draws {st['draws']}, "
             f"avg {st['avg_match_ticks']} ticks ({st['avg_match_minutes']} game-min), avg wall {st['avg_wall_ms']} ms"]
    lines.append(f"{'controller':40s} {'n':>4s} {'win%':>6s} {'W':>4s} {'L':>4s} {'D':>4s} {'think_ms':>9s} {'cost_t':>7s}")
    for k, d in sorted(st["by_controller"].items()):
        lines.append(f"{k[:40]:40s} {d['matches']:4d} {100 * d['win_rate']:6.1f} {d['wins']:4d} {d['losses']:4d} {d['draws']:4d} "
                     f"{d['avg_think_ms']:9.1f} {d['avg_cost_ticks']:7.2f}")
    for k, d in sorted(st["by_faction"].items()):
        lines.append(f"faction {k:10s} n={d['matches']} win%={100 * d['win_rate']:.1f}")
    if st.get("rulesets"):
        lines.append(f"ruleset {', '.join(st['rulesets'])}")
    if st.get("end_reasons"):
        lines.append("end reasons " + ", ".join(f"{k or '-'} {n}" for k, n in st["end_reasons"].items()))
    for k, d in (st.get("by_map") or {}).items():
        lines.append(f"map {k:16s} n={d['matches']} avg {d['avg_minutes']} game-min")
    if st["verify"]["checked"]:
        lines.append(f"replay verify: {st['verify']['passed']}/{st['verify']['checked']} passed")
    return "\n".join(lines)


# ----------------------------------------------------------------------------- main
def verify_replay(godot: str, replay_path: str, timeout_s: float = 3600) -> dict:
    p = subprocess.run(godot_cmd(godot, [f"--verify-replay={replay_path}"]), capture_output=True, text=True, timeout=timeout_s)
    res = parse_summary(p.stdout) or {"ok": False, "error": "no output", "stderr": p.stderr[-2000:]}
    res["exit_code"] = p.returncode
    return res


def verify_all(godot: str, results: list[dict], parallel: int, env: dict | None = None) -> None:
    """Determinism check for each finished match, in parallel: re-run its replay headless and
    compare final_hash. Stores the runner's verify result under r["verify"]."""
    by_id = {r["match_id"]: r for r in results}
    vjobs = [{"match_id": r["match_id"], "endpoints": [], "replay": r["config"]["replay_path"],
              "log_path": str(Path(r["log_path"]).with_suffix(".verify.log"))} for r in results]

    def done(v):
        res = v.get("summary") or {"ok": False, "error": "no output"}
        res["exit_code"] = v["exit_code"]
        by_id[v["match_id"]]["verify"] = res
        if not res.get("ok"):
            print(f"[verify FAIL] {v['match_id']}: {res}", file=sys.stderr)

    Scheduler(lambda j: godot_cmd(godot, [f"--verify-replay={j['replay']}"]), parallel, on_done=done).run(vjobs, env)


def merge_previous(out_dir: Path, results: list[dict]) -> list[dict]:
    """Earlier runs' manifest entries plus this run's (this run wins on the same match_id)."""
    man = out_dir / "manifest.json"
    merged = {}
    if man.exists():
        try:
            for m in json.loads(man.read_text()).get("matches", []):
                merged[m["match_id"]] = m
        except (json.JSONDecodeError, KeyError):
            pass
    for r in results:
        merged[r["match_id"]] = r
    return sorted(merged.values(), key=lambda r: r["match_id"])


def write_outputs(out_dir: Path, batch: dict, results: list[dict], sha: str, host: dict | None = None) -> dict:
    stats = aggregate(results)
    manifest = {"batch_id": batch.get("batch_id"), "created": time.strftime("%Y-%m-%dT%H:%M:%S"), "git_sha": sha,
                "batch": batch, "matches": [{k: v for k, v in r.items() if k != "config"} for r in results]}
    if host:
        manifest["host"] = host   # machine + Godot build (harness/cloud merges shards with this provenance)
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=1))
    (out_dir / "stats.json").write_text(json.dumps(stats, indent=1))
    return stats


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("batch", nargs="?", help="batch JSON file")
    ap.add_argument("--out", default=str(TRACES_DIR), help="output root (default traces/)")
    ap.add_argument("--parallel", type=int, default=None)
    ap.add_argument("--godot", default=None)
    ap.add_argument("--verify", action="store_true", help="re-run every replay and compare final_hash")
    ap.add_argument("--dev", action="store_true", help="force dev fake sim/bots")
    ap.add_argument("--max-ticks", type=int, default=None, help="override base_config.max_ticks")
    ap.add_argument("--dry-run", action="store_true", help="only write configs + print the job list")
    ap.add_argument("--no-import", action="store_true", help="skip `godot --import` before running")
    ap.add_argument("--stats-only", metavar="BATCH_DIR", help="recompute stats.json from a batch dir's manifest")
    ap.add_argument("--resume", action="store_true", help="skip matches whose trace already has match_end")
    ap.add_argument("--hours", type=float, default=None, help="keep running rounds with fresh seeds for N hours")
    ap.add_argument("--until", default=None, metavar="HH:MM", help="keep running rounds until this local time")
    a = ap.parse_args(argv)

    if a.stats_only:
        d = Path(a.stats_only)
        man = json.loads((d / "manifest.json").read_text())
        st = aggregate(man["matches"])
        (d / "stats.json").write_text(json.dumps(st, indent=1))
        print(format_stats(st))
        return 0
    if not a.batch:
        ap.error("batch file required")
    batch = json.loads(Path(a.batch).read_text())
    if a.dev:
        batch["dev_fakes"] = True
    if a.max_ticks:
        batch.setdefault("base_config", {})["max_ticks"] = a.max_ticks
    batch_id = batch.get("batch_id") or Path(a.batch).stem
    batch["batch_id"] = batch_id
    out_dir = Path(a.out).resolve() / batch_id
    deadline = parse_deadline(a.hours, a.until)

    def round_jobs(rnd: int) -> list[dict]:
        b = dict(batch, seeds=shift_seeds(batch.get("seeds", [1]), rnd))
        js = expand_jobs(b, out_dir)
        if a.resume:
            js = [j for j in js if not trace_complete(j["config"]["trace_path"])]
        for j in js:
            Path(j["config_path"]).parent.mkdir(parents=True, exist_ok=True)
            Path(j["config_path"]).write_text(json.dumps(j["config"], indent=1))
        return js

    jobs = round_jobs(0)
    parallel = a.parallel or int(batch.get("parallel", 0)) or max(1, (os.cpu_count() or 2) // 2)
    print(f"batch {batch_id}: {len(jobs)} matches, parallel {parallel}, out {out_dir}"
          + (f", until {time.strftime('%Y-%m-%d %H:%M', time.localtime(deadline))}" if deadline else ""), file=sys.stderr)
    if a.dry_run:
        for j in jobs:
            print(j["match_id"], j["labels"], j["endpoints"])
        return 0
    godot = find_godot(a.godot)
    if not godot:
        print("godot not found (set --godot or $GODOT)", file=sys.stderr)
        return 2
    if not a.no_import:
        ensure_imported(godot)
    sha = git_sha()
    host = host_info(godot)
    env = dict(os.environ, NB_GIT_SHA=sha)
    t0 = time.time()

    results: list[dict] = []

    def on_done(r):
        s = r.get("summary") or {}
        print(f"[{r['status']:7s}] {r['match_id']:48s} winner={s.get('winner', '?')} ticks={s.get('ticks', '?')} "
              f"wall={r['wall_s']:.1f}s", file=sys.stderr, flush=True)
        results.append(r)
        write_outputs(out_dir, batch, merge_previous(out_dir, [r]), sha, host)   # crash-safe progress

    sched = Scheduler(lambda j: godot_cmd(godot, [f"--match={j['config_path']}"]), parallel,
                      batch.get("endpoint_concurrency", {}), float(batch.get("timeout_s", 3600)), on_done,
                      deadline=deadline)
    rnd = 0
    with llama_servers(batch.get("llama_servers", []), out_dir / "logs"):
        while True:
            sched.run(jobs, env)
            rnd += 1
            if deadline is None or time.time() >= deadline:
                break
            jobs = round_jobs(rnd)
            print(f"round {rnd}: {len(jobs)} more matches (seeds {jobs[0]['seed'] if jobs else '-'}…)", file=sys.stderr)
    results.sort(key=lambda r: r["match_id"])
    if a.verify or batch.get("verify_replays"):
        verify_all(godot, [r for r in results if r["status"] == "ok"], parallel, env)
    stats = write_outputs(out_dir, batch, merge_previous(out_dir, results), sha, host)
    print(format_stats(stats), file=sys.stderr)
    print(f"done in {time.time() - t0:.1f}s -> {out_dir / 'manifest.json'}", file=sys.stderr)
    print(json.dumps({"batch_id": batch_id, "out_dir": str(out_dir), "ok": stats["ok"], "failed": stats["failed"],
                      "verify": stats["verify"]}))
    failed = stats["failed"] or (stats["verify"]["checked"] != stats["verify"]["passed"])
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
