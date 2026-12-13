#!/usr/bin/env python3
"""Hybrid batch runs: one batch split between this Mac and Hugging Face Jobs CPU machines (docs/harness.md, "Cloud runs").

Needs huggingface_hub (`uv run --with huggingface_hub python3 harness/cloud/hf_batch.py ...`); the HF token comes from
~/.cache/huggingface/token and goes to the jobs as the HF_TOKEN secret (never printed).

    # 1. plan: a local shard sized for the Mac + K cloud shards that finish together; canaries run on both sides
    hf_batch.py split harness/batches/X.json --cloud-shards 24 --local-rate 41 --cloud-rate 12 --canaries 48
    # 2. launch the cloud shards (code = `git archive <sha> game harness` in a private dataset repo)
    hf_batch.py launch harness/batches/X.ledger.json --flavor cpu-upgrade --max-cost 30
    # 3. the local shard, from the same sha (extracted outside the repo), while the cloud runs
    hf_batch.py run-local harness/batches/X.ledger.json --parallel 8
    # 4. watch / stop
    hf_batch.py status harness/batches/X.ledger.json [--wait]
    hf_batch.py cancel-all harness/batches/X.ledger.json
    # 5. download, verify, determinism gate, merge -> traces/<batch_id>/ (one manifest with per-shard provenance)
    hf_batch.py collect harness/batches/X.ledger.json --out traces
    # the cross-platform determinism gate on its own, for any commit
    hf_batch.py determinism --sha <commit> --pairings 30
    hf_batch.py compare DIR_A DIR_B

Every run is recorded in a ledger next to the batch (<batch>.ledger.json; commit it): shards, code sha and tarball
hash, job ids, flavor, hard timeout, start/end times, billed minutes and cost, the collect result and the gate.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import math
import os
import random
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent))
import shards as sh  # noqa: E402
import run_batch  # noqa: E402
from common import REPO_ROOT, find_godot, host_info  # noqa: E402


def _rel(p: Path) -> str:
    """p relative to the repo when inside it, else absolute (ledgers and batches may live outside the repo)."""
    return str(p.relative_to(REPO_ROOT)) if p.is_relative_to(REPO_ROOT) else str(p)
from job_entry import GODOT_BUILD  # noqa: E402

DEFAULT_REPO = "akshayrakheja/neon-brass-cloud-runs"
IMAGE = "python:3.12-slim"
TERMINAL = {"COMPLETED", "CANCELED", "CANCELLED", "ERROR", "DELETED"}
# games/min of league v2 scripted games (~14k ticks), measured 2026-12-11 (docs/harness.md "Cloud runs"):
# the Mac at --parallel 8; one job at parallel = its vCPUs (cpu-upgrade 270-305 ticks/s per process, cpu-xl 633).
# cpu-performance and cpu-basic are not measured (cpu-xl's per-core speed assumed).
DEFAULT_LOCAL_RATE = 41.0
DEFAULT_CLOUD_RATE = {"cpu-upgrade": 9.0, "cpu-xl": 38.0, "cpu-performance": 70.0, "cpu-basic": 2.0}
DEFAULT_FLAVOR = "cpu-xl"
FALLBACK_PRICE_H = {"cpu-basic": 0.01, "cpu-upgrade": 0.03, "cpu-xl": 1.00, "cpu-performance": 1.90}
SRC_CACHE = Path(os.environ.get("NB_CLOUD_SRC_CACHE") or Path.home() / ".cache" / "neon-brass-cloud" / "src")

BOOTSTRAP = r'''
import hashlib, os, tarfile
from huggingface_hub import hf_hub_download
sha, repo = os.environ["NB_GIT_SHA"], os.environ["NB_REPO"]
def get(path, want):
    p = hf_hub_download(repo, path, repo_type="dataset")
    h = hashlib.sha256(open(p, "rb").read()).hexdigest()
    if h != want:
        raise SystemExit(f"[bootstrap] {path}: sha256 {h} != {want}")
    return p
p = get(f"code/{sha}.tar.gz", os.environ["NB_CODE_SHA256"])
tf = tarfile.open(p)
tf.getmembers()
cid = tf.pax_headers.get("comment", "")
if cid != sha:
    raise SystemExit(f"[bootstrap] code tarball commit {cid!r} != NB_GIT_SHA {sha}")
os.makedirs("/work/src", exist_ok=True)
tf.extractall("/work/src", filter="data")
open("/work/src/REVISION", "w").write(sha)
r = get(os.environ["NB_RUNNER_PATH"], os.environ["NB_RUNNER_SHA256"])
open("/work/job_entry.py", "w").write(open(r).read())
# `git rev-parse HEAD` -> the run's sha, for code from before common.git_sha read $NB_GIT_SHA (no .git in the job)
os.makedirs("/work/bin", exist_ok=True)
open("/work/bin/git", "w").write('#!/bin/sh\nif [ "$1 $2" = "rev-parse HEAD" ] || [ "$3 $4" = "rev-parse HEAD" ]; then echo "$NB_GIT_SHA"; exit 0; fi\nexit 1\n')
os.chmod("/work/bin/git", 0o755)
print(f"[bootstrap] code {sha} and runner verified", flush=True)
'''
BOOT_CMD = ('set -e; pip install -q --disable-pip-version-check --root-user-action=ignore "huggingface_hub>=1.2"; '
            'python3 -c "$NB_BOOTSTRAP"; export PATH=/work/bin:$PATH; exec python3 /work/job_entry.py')


# ----------------------------------------------------------------------------- helpers
def now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def git(*args: str) -> str:
    return subprocess.run(["git", "-C", str(REPO_ROOT), *args], capture_output=True, text=True, check=True).stdout.strip()


def resolve_sha(rev: str) -> str:
    return git("rev-parse", f"{rev}^{{commit}}")


def hf():
    try:
        from huggingface_hub import HfApi
    except ImportError:
        raise SystemExit("needs huggingface_hub: uv run --with huggingface_hub python3 harness/cloud/hf_batch.py ...")
    return HfApi()


def ledger_path_for(batch_path: Path) -> Path:
    return batch_path.with_name(batch_path.name[:-5] + ".ledger.json" if batch_path.name.endswith(".json")
                                else batch_path.name + ".ledger.json")


def load_ledger(path: Path) -> dict:
    return json.loads(path.read_text()) if path.exists() else {"ledger_v": 1, "runs": {}}


def save_ledger(path: Path, led: dict) -> None:
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(led, indent=1) + "\n")
    tmp.replace(path)


def pick_run(led: dict, run_id: str | None) -> dict:
    if not led["runs"]:
        raise SystemExit("ledger has no runs")
    if run_id:
        if run_id not in led["runs"]:
            raise SystemExit(f"no run {run_id} in ledger (runs: {', '.join(led['runs'])})")
        return led["runs"][run_id]
    return list(led["runs"].values())[-1]


def event(run: dict, what: str, **kw) -> None:
    run.setdefault("events", []).append({"t": now_iso(), "what": what, **kw})


def run_dir(run: dict) -> Path:
    return REPO_ROOT / "traces" / "cloud" / run["run_id"]


def prices() -> dict:
    """$/hour per flavor from the Jobs hardware API (fallback: the table of 2026-12-11)."""
    try:
        from huggingface_hub import list_jobs_hardware
        out = {}
        for hw in list_jobs_hardware():
            d = hw if isinstance(hw, dict) else getattr(hw, "__dict__", {})
            name = d.get("name")
            per_min = d.get("unit_cost_usd") or d.get("cost_per_min") or d.get("unitCostUSD")
            if name and per_min:
                out[name] = float(per_min) * 60
        if out:
            return out
    except Exception:  # noqa: BLE001
        pass
    return dict(FALLBACK_PRICE_H)


def parse_duration(s: str) -> int:
    s = str(s).strip()
    mult = {"s": 1, "m": 60, "h": 3600, "d": 86400}
    if s[-1] in mult:
        return int(float(s[:-1]) * mult[s[-1]])
    return int(float(s))


# ----------------------------------------------------------------------------- code
def code_tarball(sha: str) -> Path:
    """`git archive <sha> game harness` (gzip; git embeds the commit id) under the source cache."""
    SRC_CACHE.mkdir(parents=True, exist_ok=True)
    p = SRC_CACHE / f"{sha}.tar.gz"
    if not p.exists():
        tmp = p.with_suffix(".part")
        subprocess.run(["git", "-C", str(REPO_ROOT), "archive", "--format=tar.gz", "-o", str(tmp), sha, "game", "harness"],
                       check=True)
        tmp.replace(p)
    return p


def extract_source(sha: str) -> Path:
    """The code at <sha>, extracted outside the repo (so nothing resolves the enclosing checkout's HEAD)."""
    d = SRC_CACHE / sha
    if not (d / "harness" / "run_batch.py").exists():
        tmp = Path(tempfile.mkdtemp(dir=SRC_CACHE))
        with tarfile.open(code_tarball(sha)) as tf:
            tf.extractall(tmp, filter="data")
        (tmp / "REVISION").write_text(sha)
        if d.exists():
            shutil.rmtree(d)
        tmp.rename(d)
    return d


def git_shim(sha: str) -> Path:
    """A `git` that only answers `rev-parse HEAD` with the run's sha: code checkouts from before common.git_sha read
    $NB_GIT_SHA still record the right sha (run_batch passes git_sha() to Godot as NB_GIT_SHA)."""
    d = SRC_CACHE / "bin"
    d.mkdir(parents=True, exist_ok=True)
    g = d / "git"
    g.write_text('#!/bin/sh\nif [ "$1 $2" = "rev-parse HEAD" ] || [ "$3 $4" = "rev-parse HEAD" ]; then\n'
                 f'  echo "${{NB_GIT_SHA:-{sha}}}"; exit 0\nfi\nexit 1\n')
    g.chmod(0o755)
    return d


def check_clean(sha: str, allow_dirty: bool) -> None:
    if resolve_sha("HEAD") == sha:
        # tracked files only: both sides run `git archive <sha>`, so untracked ledgers or batches change nothing
        dirty = git("status", "--porcelain", "--untracked-files=no", "--", "game", "harness")
        if dirty and not allow_dirty:
            raise SystemExit("game/ or harness/ has uncommitted changes; the jobs run the committed code at "
                             f"{sha[:10]}. Commit first or pass --allow-dirty.\n{dirty[:800]}")


# ----------------------------------------------------------------------------- split
def cmd_split(a) -> int:
    batch_path = Path(a.batch).resolve()
    batch = json.loads(batch_path.read_text())
    batch.setdefault("batch_id", batch_path.stem)
    sh.check_cloud_batch(batch)
    sha = resolve_sha(a.sha)
    run_id = a.run_id or f"{batch['batch_id']}-{dt.datetime.now().strftime('%m%d-%H%M')}"
    cloud_rate = a.cloud_rate or DEFAULT_CLOUD_RATE.get(a.flavor, 10.0)
    plan = sh.split(batch, a.cloud_shards, a.local_rate, cloud_rate, a.overhead_min, a.canaries, run_id)
    bsha = sh.file_sha256(batch_path)
    rd = REPO_ROOT / "traces" / "cloud" / run_id
    sdir = rd / "shards"
    sdir.mkdir(parents=True, exist_ok=True)
    sbatches, srecs = [], []
    for s in plan["shards"]:
        sb = sh.shard_batch(batch, plan["units"], s, run_id, bsha)
        f = sdir / f"{s['name']}.json"
        f.write_text(json.dumps(sb, indent=1))
        sbatches.append(sb)
        srecs.append({"name": s["name"], "kind": s["kind"], "games": s["games"], "canaries": len(s["canaries"]),
                      "file": str(f.relative_to(REPO_ROOT)), "sha256": sh.file_sha256(f),
                      "eta_min": round(s["games"] / (a.local_rate if s["kind"] == "local" and a.local_rate
                                                     else cloud_rate) + (0 if s["kind"] == "local" else a.overhead_min), 1)})
    canary_ids = set()
    for i in plan["canary_index"]:
        canary_ids.update(sh.unit_match_ids(batch, plan["units"][i]))
    sh.check_split(batch, sbatches, canary_ids)
    lp = ledger_path_for(batch_path)
    led = load_ledger(lp)
    led.update({"batch": str(batch_path.relative_to(REPO_ROOT)) if batch_path.is_relative_to(REPO_ROOT) else str(batch_path),
                "batch_id": batch["batch_id"]})
    run = {"run_id": run_id, "created": now_iso(), "batch_sha256": bsha, "git_sha": sha,
           "game_tree": git("rev-parse", f"{sha}:game"), "repo": a.repo, "split": plan["params"],
           "games_total": len(sh.expected_match_ids(batch)), "eta_min": plan["eta_min"],
           "canary_ids": sorted(canary_ids), "shards": srecs, "jobs": {}, "events": []}
    event(run, "split", shards=len(srecs))
    led["runs"][run_id] = run
    save_ledger(lp, led)
    print(f"run {run_id}: {run['games_total']} games at {sha[:10]}; eta {plan['eta_min']} min; ledger {lp}")
    for s in srecs:
        print(f"  {s['name']:6s} {s['kind']:5s} {s['games']:6d} games ({s['canaries']} canaries) ~{s['eta_min']} min")
    print(f"next: hf_batch.py launch {lp} --run {run_id} --flavor {a.flavor}   and   hf_batch.py run-local {lp} --run {run_id}")
    return 0


# ----------------------------------------------------------------------------- launch
def ensure_private_repo(api, repo: str) -> None:
    api.create_repo(repo, repo_type="dataset", private=True, exist_ok=True)
    info = api.repo_info(repo, repo_type="dataset")
    if not info.private:
        raise SystemExit(f"{repo} is PUBLIC; refusing to upload code or traces there")


def cmd_launch(a) -> int:
    lp = Path(a.ledger).resolve()
    led = load_ledger(lp)
    run = pick_run(led, a.run)
    sha = run["git_sha"]
    check_clean(sha, a.allow_dirty)
    cloud = [s for s in run["shards"] if s["kind"] == "cloud" and (not a.only or s["name"] in a.only.split(","))]
    if not cloud:
        raise SystemExit("no cloud shards to launch")
    live = [n for n, j in run["jobs"].items() if j.get("stage") not in TERMINAL]
    if live and not a.dry_run:
        raise SystemExit(f"jobs already launched and not finished: {live} (status / cancel-all first)")
    flavors = a.flavor.split(",")
    price_h = prices()
    jobs_plan, worst, expect = [], 0.0, 0.0
    for i, s in enumerate(cloud):
        fl = flavors[i % len(flavors)]
        rate = a.cloud_rate or DEFAULT_CLOUD_RATE.get(fl, 10.0)
        eta = s["games"] / rate + run["split"].get("overhead_min", 4.0)
        timeout_s = parse_duration(a.timeout) if a.timeout != "auto" else int(60 * math.ceil(eta * 1.5 + 15))
        ph = price_h.get(fl, FALLBACK_PRICE_H.get(fl))
        if ph is None:
            raise SystemExit(f"no price for flavor {fl}")
        worst += ph * timeout_s / 3600
        expect += ph * eta / 60
        jobs_plan.append((s, fl, timeout_s, ph, eta))
    print(f"{len(jobs_plan)} jobs; expected ~${expect:.2f}, worst case (every job to its hard timeout) ${worst:.2f}; "
          f"--max-cost ${a.max_cost:.2f}")
    if worst > a.max_cost:
        raise SystemExit("worst-case cost exceeds --max-cost; lower --timeout or raise --max-cost")
    code = code_tarball(sha)
    code_sha = sh.file_sha256(code)
    runner = HERE / "job_entry.py"
    runner_sha = sh.file_sha256(runner)
    runner_path = f"runner/job_entry-{runner_sha[:16]}.py"
    if a.dry_run:
        for s, fl, t, ph, eta in jobs_plan:
            print(f"  [dry-run] {s['name']} {fl} timeout {t // 60} min, eta {eta:.0f} min, ${ph:.2f}/h")
        return 0
    api = hf()
    from huggingface_hub import CommitOperationAdd, get_token
    token = get_token()
    if not token:
        raise SystemExit("no HF token (~/.cache/huggingface/token)")
    ensure_private_repo(api, run["repo"])
    ops = []
    if not api.file_exists(run["repo"], f"code/{sha}.tar.gz", repo_type="dataset"):
        ops.append(CommitOperationAdd(f"code/{sha}.tar.gz", str(code)))
    if not api.file_exists(run["repo"], runner_path, repo_type="dataset"):
        ops.append(CommitOperationAdd(runner_path, str(runner)))
    for s, *_ in jobs_plan:
        ops.append(CommitOperationAdd(f"runs/{run['run_id']}/shards/{s['name']}.json", str(REPO_ROOT / s["file"])))
    api.create_commit(run["repo"], repo_type="dataset", operations=ops,
                      commit_message=f"{run['run_id']}: code {sha[:10]}, {len(jobs_plan)} shards")
    run["code"] = {"path": f"code/{sha}.tar.gz", "sha256": code_sha, "bytes": code.stat().st_size}
    run["runner"] = {"path": runner_path, "sha256": runner_sha}
    run["launch"] = {"t": now_iso(), "image": IMAGE, "verify": a.verify, "checkpoint_min": a.checkpoint_min,
                     "scheduling_timeout": a.scheduling_timeout, "max_cost_usd": a.max_cost,
                     "expected_cost_usd": round(expect, 3), "worst_cost_usd": round(worst, 3)}
    launched = []
    try:
        for s, fl, timeout_s, ph, eta in jobs_plan:
            soft = max(300, timeout_s - max(480, int(0.1 * timeout_s)) - 180)
            envs = {"NB_REPO": run["repo"], "NB_RUN_ID": run["run_id"], "NB_SHARD": s["name"], "NB_GIT_SHA": sha,
                    "NB_CODE_SHA256": code_sha, "NB_RUNNER_PATH": runner_path, "NB_RUNNER_SHA256": runner_sha,
                    "NB_VERIFY": "1" if a.verify else "0", "NB_SOFT_DEADLINE_S": str(soft),
                    "NB_CHECKPOINT_MIN": str(a.checkpoint_min), "NB_PARALLEL": str(a.parallel or 0),
                    "NB_BOOTSTRAP": BOOTSTRAP}
            job = api.run_job(image=IMAGE, command=["bash", "-c", BOOT_CMD], env=envs, secrets={"HF_TOKEN": token},
                              flavor=fl, timeout=timeout_s, scheduling_timeout=a.scheduling_timeout,
                              name=f"nb-{run['run_id']}-{s['name']}"[:60].lower(),
                              labels={"nb-run": run["run_id"][:60], "nb-shard": s["name"]})
            launched.append(job.id)
            if s["name"] in run["jobs"]:   # a relaunched shard: keep the earlier job's record and cost
                run.setdefault("jobs_history", []).append(dict(run["jobs"][s["name"]], shard=s["name"]))
            run["jobs"][s["name"]] = {"job_id": job.id, "url": job.url, "flavor": fl, "price_per_hour": ph,
                                      "timeout_s": timeout_s, "soft_deadline_s": soft, "eta_min": round(eta, 1),
                                      "launched_at": now_iso(), "stage": job.status.stage if job.status else "?"}
            event(run, "launch", shard=s["name"], job_id=job.id, flavor=fl)
            save_ledger(lp, led)   # record each job id as soon as it exists
            print(f"  {s['name']}: {job.id} {fl} timeout {timeout_s // 60} min  {job.url}")
    except BaseException as e:
        print(f"launch failed after {len(launched)} jobs ({e}); cancelling them", file=sys.stderr)
        for jid in launched:
            try:
                api.cancel_job(job_id=jid)
            except Exception:  # noqa: BLE001
                pass
        event(run, "launch_failed", error=str(e)[:300], cancelled=launched)
        save_ledger(lp, led)
        raise
    upload_ledger(api, run, led)
    save_ledger(lp, led)
    print(f"launched {len(launched)} jobs; ledger {lp}")
    return 0


def upload_ledger(api, run: dict, led: dict) -> None:
    try:
        api.upload_file(path_or_fileobj=json.dumps(led, indent=1).encode(), repo_id=run["repo"], repo_type="dataset",
                        path_in_repo=f"runs/{run['run_id']}/ledger.json", commit_message=f"{run['run_id']}: ledger")
    except Exception as e:  # noqa: BLE001
        print(f"(ledger upload failed: {e})", file=sys.stderr)


# ----------------------------------------------------------------------------- status / cancel
def _ts(x) -> str | None:
    if x is None:
        return None
    if isinstance(x, str):
        return x
    return x.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _parse(ts: str | None) -> dt.datetime | None:
    return dt.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc) if ts else None


def refresh(api, run: dict) -> dict:
    """Update every job's stage, start/end times, billed minutes and cost in the run record."""
    tot = {"jobs": 0, "running": 0, "terminal": 0, "cost_usd": 0.0, "billed_min": 0}
    for name, j in run["jobs"].items():
        try:
            info = api.inspect_job(job_id=j["job_id"])
            j["stage"] = info.status.stage
            j["message"] = info.status.message
            j["created_at"] = _ts(info.created_at)
            j["started_at"] = _ts(getattr(info, "started_at", None))
            j["finished_at"] = _ts(getattr(info, "finished_at", None))
        except Exception as e:  # noqa: BLE001
            j["refresh_error"] = str(e)[:200]
        st, fin = _parse(j.get("started_at")), _parse(j.get("finished_at"))
        if st:
            end = fin or (dt.datetime.now(dt.timezone.utc) if j.get("stage") not in TERMINAL else st)
            j["billed_min"] = sh.ceil_minutes((end - st).total_seconds())
            j["cost_usd"] = round(j["billed_min"] * j["price_per_hour"] / 60, 4)
        tot["jobs"] += 1
        tot["terminal" if j.get("stage") in TERMINAL else "running"] += 1
        tot["cost_usd"] += j.get("cost_usd", 0.0)
        tot["billed_min"] += j.get("billed_min", 0)
    for old in run.get("jobs_history", []):   # earlier jobs of relaunched shards (ended)
        tot["cost_usd"] += old.get("cost_usd", 0.0)
        tot["billed_min"] += old.get("billed_min", 0)
    tot["cost_usd"] = round(tot["cost_usd"], 4)
    run["totals"] = tot
    return tot


def print_status(run: dict) -> None:
    print(f"run {run['run_id']} @ {run['git_sha'][:10]}")
    for name, j in sorted(run["jobs"].items()):
        print(f"  {name:6s} {j['job_id']} {j['flavor']:15s} {j.get('stage', '?'):10s} start {j.get('started_at') or '-':20s} "
              f"end {j.get('finished_at') or '-':20s} {j.get('billed_min', 0):4d} min ${j.get('cost_usd', 0):.3f}"
              + (f"  {j['message']}" if j.get("message") else ""))
    t = run.get("totals", {})
    print(f"  {t.get('terminal', 0)}/{t.get('jobs', 0)} ended, {t.get('billed_min', 0)} billed min, ${t.get('cost_usd', 0):.3f}")


def cmd_status(a) -> int:
    lp = Path(a.ledger).resolve()
    led = load_ledger(lp)
    run = pick_run(led, a.run)
    api = hf()
    while True:
        tot = refresh(api, run)
        save_ledger(lp, led)
        print_status(run)
        if not a.wait or tot["running"] == 0:
            break
        time.sleep(a.interval)
    if a.wait:
        event(run, "all_jobs_ended", cost_usd=run["totals"]["cost_usd"])
        save_ledger(lp, led)
        upload_ledger(api, run, led)
    return 0


def cmd_cancel_all(a) -> int:
    lp = Path(a.ledger).resolve()
    led = load_ledger(lp)
    run = pick_run(led, a.run)
    api = hf()
    refresh(api, run)
    ids = {j["job_id"] for j in run["jobs"].values() if j.get("stage") not in TERMINAL}
    try:   # jobs of this run the ledger may have missed (a launcher killed between run_job and the ledger write)
        for info in api.list_jobs(labels={"nb-run": run["run_id"][:60]}):
            if info.status.stage not in TERMINAL:
                ids.add(info.id)
    except Exception as e:  # noqa: BLE001
        print(f"(label search failed: {e})", file=sys.stderr)
    for jid in sorted(ids):
        api.cancel_job(job_id=jid)
        print(f"cancelled {jid}")
    event(run, "cancel_all", cancelled=sorted(ids))
    time.sleep(3 if ids else 0)
    refresh(api, run)
    save_ledger(lp, led)
    print_status(run)
    return 0


# ----------------------------------------------------------------------------- local shard
def cmd_run_local(a) -> int:
    lp = Path(a.ledger).resolve()
    led = load_ledger(lp)
    run = pick_run(led, a.run)
    names = a.shard.split(",") if a.shard else [s["name"] for s in run["shards"] if s["kind"] == "local"]
    return run_local(run, names, a.parallel, a.godot, lp, led)


def run_local(run: dict, names: list[str], parallel: int, godot: str | None, lp: Path, led: dict) -> int:
    """Play local shards with the run's code (git archive of its sha, extracted outside the repo)."""
    sha = run["git_sha"]
    src = extract_source(sha)
    godot = find_godot(godot)
    if not godot:
        raise SystemExit("godot not found")
    env = dict(os.environ, NB_GIT_SHA=sha, PATH=f"{git_shim(sha)}:{os.environ.get('PATH', '')}")
    rc = 0
    for name in names:
        s = next(x for x in run["shards"] if x["name"] == name)
        out = run_dir(run) / "local"
        event(run, "local_start", shard=name, parallel=parallel, host=host_info(godot))
        save_ledger(lp, led)
        cmd = [sys.executable, str(src / "harness" / "run_batch.py"), str(REPO_ROOT / s["file"]), "--out", str(out),
               "--parallel", str(parallel), "--godot", godot, "--resume"]
        print("local: " + " ".join(cmd), flush=True)
        t0 = time.time()
        r = subprocess.run(cmd, env=env, cwd=str(src))
        rc = rc or r.returncode
        event(run, "local_end", shard=name, exit=r.returncode, wall_s=round(time.time() - t0, 1))
        save_ledger(lp, led)
    return rc


# ----------------------------------------------------------------------------- collect
def download_cloud(api, run: dict, dest: Path) -> list[dict]:
    """Fetch every cloud shard's parts, verify their sha256 against parts.json, extract into dest/<shard>/."""
    from huggingface_hub import snapshot_download
    dl = dest / "_download"
    snapshot_download(run["repo"], repo_type="dataset", allow_patterns=[f"runs/{run['run_id']}/out/**"],
                      local_dir=str(dl))
    res = []
    for s in run["shards"]:
        if s["kind"] != "cloud":
            continue
        base = dl / "runs" / run["run_id"] / "out" / s["name"]
        sd = dest / s["name"]
        probs = []
        parts = json.loads((base / "parts.json").read_text()) if (base / "parts.json").exists() else []
        done = json.loads((base / "done.json").read_text()) if (base / "done.json").exists() else None
        man = json.loads((base / "manifest.json").read_text()) if (base / "manifest.json").exists() else {"matches": []}
        if sd.exists():
            shutil.rmtree(sd)
        sd.mkdir(parents=True)
        for p in parts:
            f = base / p["name"]
            if not f.exists():
                probs.append(f"{p['name']} missing")
                continue
            if sh.file_sha256(f) != p["sha256"]:
                probs.append(f"{p['name']} sha256 mismatch")
                continue
            with tarfile.open(f) as tf:
                tf.extractall(sd, filter="data")
        if done is None:
            probs.append("no done.json: the job ended before its final upload (games after the last checkpoint are missing)")
        else:
            if done.get("git_sha") != run["git_sha"]:
                probs.append(f"git_sha {done.get('git_sha')} != run {run['git_sha']}")
            if done.get("godot") != GODOT_BUILD:
                probs.append(f"godot {done.get('godot')} != {GODOT_BUILD}")
            if done.get("error"):
                probs.append(f"job error: {done['error']}")
            if done.get("stopped_at_soft_deadline"):
                probs.append("stopped at the soft deadline (unfinished games are missing)")
        (sd / "manifest.json").write_text(json.dumps(man, indent=1))
        job = run["jobs"].get(s["name"], {})
        prov = {"kind": "cloud", "shard": s["name"], "git_sha": (done or {}).get("git_sha"), "godot": (done or {}).get("godot"),
                "host": (done or {}).get("host"), "job_id": job.get("job_id"), "flavor": job.get("flavor"),
                "started_at": job.get("started_at"), "finished_at": job.get("finished_at"),
                "cost_usd": job.get("cost_usd"), "games_per_min": (done or {}).get("games_per_min"),
                "phases": (done or {}).get("phases"), "parts": len(parts)}
        res.append({"name": s["name"], "kind": "cloud", "dir": sd, "manifest": man, "provenance": prov, "problems": probs})
    return res


def local_shards(run: dict, extra: list[str]) -> list[dict]:
    dirs = []
    base = run_dir(run) / "local"
    if base.is_dir():
        dirs += [d for d in sorted(base.iterdir()) if (d / "manifest.json").exists()]
    dirs += [Path(x).resolve() for x in extra]
    res = []
    for d in dirs:
        man = json.loads((d / "manifest.json").read_text())
        shard = (man.get("batch") or {}).get("shard") or {}
        name = shard.get("name") or f"local:{d.name}"
        probs = []
        if man.get("git_sha") != run["git_sha"]:
            probs.append(f"local git_sha {man.get('git_sha')} != run {run['git_sha']}")
        host = man.get("host") or {}
        if host.get("godot") and host["godot"] != GODOT_BUILD:
            probs.append(f"local godot {host['godot']} != {GODOT_BUILD}")
        prov = {"kind": "local", "shard": name, "dir": str(d), "git_sha": man.get("git_sha"), "godot": host.get("godot"),
                "host": host or None, "created": man.get("created")}
        res.append({"name": name, "kind": "local", "dir": d, "manifest": man, "provenance": prov, "problems": probs})
    return res


def cmd_collect(a) -> int:
    lp = Path(a.ledger).resolve()
    led = load_ledger(lp)
    run = pick_run(led, a.run)
    batch_path = REPO_ROOT / led["batch"]
    if sh.file_sha256(batch_path) != run["batch_sha256"]:
        raise SystemExit(f"{batch_path} changed since the split (sha256 differs from the ledger)")
    batch = json.loads(batch_path.read_text())
    batch.setdefault("batch_id", batch_path.stem)
    api = hf()
    if run["jobs"]:
        tot = refresh(api, run)
        save_ledger(lp, led)
        if tot["running"] and not a.partial:
            print_status(run)
            raise SystemExit("jobs still running: wait (status --wait) or cancel-all, or pass --partial")
    rd = run_dir(run)
    shards_ = download_cloud(api, run, rd / "cloud") if run["jobs"] else []
    shards_ += local_shards(run, a.local_dir or [])
    problems = {}
    for s in shards_:
        p = s["problems"] + sh.check_shard_dir(s["dir"], s["manifest"], run["git_sha"], deep=not a.quick)
        if p:
            problems[s["name"]] = p
    out = Path(a.out).resolve() / batch["batch_id"]
    quar = Path(a.out).resolve() / f"{batch['batch_id']}.cloud_quarantine"
    for d in (out, quar):
        if (d / "manifest.json").exists():
            old = json.loads((d / "manifest.json").read_text())
            if (old.get("cloud") or {}).get("run_id") != run["run_id"] and not old.get("quarantined"):
                raise SystemExit(f"{d} holds another run's batch; refusing to overwrite (use --out elsewhere)")
        if d.exists():
            shutil.rmtree(d)
    # a shard with problems still merges its verified games; the gate decides whether cloud games may be used
    res = sh.merge(batch, shards_, out, set(run.get("canary_ids", [])), quar, gate_required=True, git_sha=run["git_sha"])
    manifest = {"batch_id": batch["batch_id"], "created": time.strftime("%Y-%m-%dT%H:%M:%S"), "git_sha": run["git_sha"],
                "batch": batch, "matches": res["matches"],
                "shards": {s["name"]: dict(s["provenance"], games=sum(1 for m in res["matches"] if m.get("shard") == s["name"]),
                                           problems=problems.get(s["name"], [])) for s in shards_},
                "missing": res["missing"], "failed": res["failed"], "unexpected": res["unexpected"],
                "duplicates_ok": res["duplicates_ok"], "quarantined": res["quarantined"],
                "determinism_gate": {k: v for k, v in res["determinism_gate"].items() if k != "games"},
                "cloud": {"run_id": run["run_id"], "repo": run["repo"], "ledger": _rel(lp)}}
    (out / "manifest.json").write_text(json.dumps(manifest, indent=1))
    stats = run_batch.aggregate(res["matches"])
    (out / "stats.json").write_text(json.dumps(stats, indent=1))
    (rd / "determinism_gate.json").write_text(json.dumps(res["determinism_gate"], indent=1))
    rerun = None
    if res["missing"] or res["failed"]:
        rerun = write_rerun(batch, run, set(res["missing"]) | set(res["failed"]))
    gate = res["determinism_gate"]
    run["collect"] = {"t": now_iso(), "out": str(out), "ok": stats["ok"], "failed": len(res["failed"]),
                      "missing": len(res["missing"]), "unexpected": len(res["unexpected"]),
                      "quarantined": len(res["quarantined"]), "gate": gate["status"],
                      "gate_compared": gate["compared"], "gate_different": gate["different"],
                      "problems": problems, "rerun": rerun}
    event(run, "collect", gate=gate["status"], ok=stats["ok"], missing=len(res["missing"]), failed=len(res["failed"]))
    save_ledger(lp, led)
    upload_ledger(api, run, led)
    print(run_batch.format_stats(stats))
    print(f"\nmerged {stats['ok']} ok games into {out}")
    print(f"determinism gate: {gate['status'].upper()} ({gate['identical']}/{gate['compared']} identical across "
          f"{len(gate['cloud_shards_checked'])} cloud shards; not compared: {len(gate['canaries_not_compared'])})")
    if gate["status"] != "pass" and res["quarantined"]:
        print(f"cloud games quarantined in {quar} ({len(res['quarantined'])}); NOT training data")
    for k in ("missing", "failed", "unexpected", "duplicates_ok"):
        if res[k]:
            print(f"{k}: {len(res[k])}: {', '.join(res[k][:10])}{' ...' if len(res[k]) > 10 else ''}")
    for n, p in problems.items():
        print(f"shard {n}: " + "; ".join(p[:5]) + (f" (+{len(p) - 5})" if len(p) > 5 else ""))
    if rerun:
        print(f"rerun batch for missing/failed games: {rerun}\n  hf_batch.py run-local {lp} --run {run['run_id']} "
              f"--shard {Path(rerun).stem}   then collect again")
    if run.get("totals"):
        print(f"cloud cost so far: ${run['totals']['cost_usd']:.3f} ({run['totals']['billed_min']} billed min)")
    bad = gate["status"] != "pass" and any(s["kind"] == "cloud" for s in shards_)
    return 1 if (bad or res["missing"] or res["failed"] or res["unexpected"] or problems) else 0


def write_rerun(batch: dict, run: dict, ids: set[str]) -> str:
    units = [u for u in sh.game_units(batch) if set(sh.unit_match_ids(batch, u)) & ids]
    n = 1 + sum(1 for s in run["shards"] if s["name"].startswith("rerun"))
    name = f"rerun{n}"
    s = {"name": name, "kind": "local", "unit_index": list(range(len(units))), "canaries": [], "games": len(units)}
    sb = sh.shard_batch(batch, units, s, run["run_id"], run["batch_sha256"])
    f = run_dir(run) / "shards" / f"{name}.json"
    f.write_text(json.dumps(sb, indent=1))
    run["shards"].append({"name": name, "kind": "local", "games": len(units), "canaries": 0,
                          "file": _rel(f), "sha256": sh.file_sha256(f)})
    return _rel(f)


# ----------------------------------------------------------------------------- compare / determinism
def print_compare(rep: dict) -> None:
    print(f"{'match':24s} {'same':5s} {'winner':9s} {'ticks':13s} {'final_hash':35s} {'decisions':9s} {'prompts':9s} diff")
    for g in rep["games"]:
        print(f"{g['match_id']:24s} {'yes' if g['identical'] else 'NO':5s} {str(g.get('winner')):9s} {str(g.get('ticks')):13s} "
              f"{str(g.get('final_hash_hex')):35s} {str(g.get('decisions')):9s} {str(g.get('prompts')):9s} "
              + (",".join(g.get("diff", [])) + (f" first divergence at decision {g.get('first_divergence')}"
                                                 if g.get("first_divergence") is not None else "")))
    for s in rep.get("prompt_byte_samples", []):
        print(f"prompt bytes {s['match_id']} decision {s['decision']}: system {s['system_bytes']} equal={s['system_equal']}, "
              f"user {s['user_bytes']} equal={s['user_equal']} (sha256 {s['user_sha256']})")
    print(f"{rep['identical']}/{rep['compared']} games identical -> {'PASS' if rep['pass'] else 'FAIL'}")


def cmd_compare(a) -> int:
    rep = sh.compare_dirs(Path(a.dir_a), Path(a.dir_b), prompt_samples=a.prompt_samples)
    print_compare(rep)
    if a.out:
        Path(a.out).write_text(json.dumps(rep, indent=1))
    return 0 if rep["pass"] else 1


def probe_batch(source: dict, n: int, seed: int = 20261211) -> list[dict]:
    """n units of the source batch spread over maps, archetypes, prompt seats and omniscient games."""
    units = sh.game_units(source)
    rng = random.Random(seed)

    def arch(u):
        return tuple(str(x).split("-")[1] if "-" in str(x) else str(x) for x in (u.get("v") or [
            u["p0"].get("variant") or u["p0"].get("level", "normal"), u["p1"].get("variant") or u["p1"].get("level", "normal")]))

    def key(u):
        prompt = any(u[s].get("record_prompt") for s in ("p0", "p1"))
        omni = any(u[s].get("omniscient") for s in ("p0", "p1"))
        return ((u.get("config") or {}).get("map") or (source.get("base_config") or {}).get("map") or "-", prompt, omni)
    buckets: dict = {}
    order = list(range(len(units)))
    rng.shuffle(order)
    for i in order:
        buckets.setdefault(key(units[i]), []).append(i)
    keys = sorted(buckets, key=str)
    seen: dict = {}
    picked = []
    while len(picked) < min(n, len(units)):
        for k in keys:
            if not buckets[k] or len(picked) >= n:
                continue
            best = min(buckets[k], key=lambda i: sum(seen.get(x, 0) for x in arch(units[i])))
            buckets[k].remove(best)
            picked.append(best)
            for x in arch(units[best]):
                seen[x] = seen.get(x, 0) + 1
    return [units[i] for i in sorted(picked)]


def _done(run: dict, shard: str) -> dict:
    p = run_dir(run) / "cloud" / "_download" / "runs" / run["run_id"] / "out" / shard / "done.json"
    return json.loads(p.read_text()) if p.exists() else {}


def cmd_determinism(a) -> int:
    sha = resolve_sha(a.sha)
    if a.batch:
        bpath = Path(a.batch).resolve()
    else:
        source = json.loads(Path(a.source).read_text())
        units = probe_batch(source, a.pairings)
        b = {k: v for k, v in source.items() if k not in ("pairings", "variants", "_doc", "seeds")}
        b["batch_id"] = f"cloud_det_{sha[:8]}"
        b["_doc"] = (f"Cross-platform determinism probe (harness/cloud/hf_batch.py determinism): {len(units)} games of "
                     f"{Path(a.source).name}, played on this Mac and on an HF Jobs CPU at {sha}; every game must match.")
        b["pairings"] = units
        bpath = REPO_ROOT / "harness" / "batches" / f"cloud_det_{sha[:8]}.json"
        bpath.write_text(json.dumps(b, indent=1))
    batch = json.loads(bpath.read_text())
    n = len(sh.game_units(batch))
    run_id = f"{batch.get('batch_id', bpath.stem)}-{dt.datetime.now().strftime('%m%d-%H%M')}"
    ns = argparse.Namespace(batch=str(bpath), sha=sha, run_id=run_id, cloud_shards=1, local_rate=0.0,
                            cloud_rate=a.cloud_rate, overhead_min=4.0, canaries=n, flavor=a.flavor, repo=a.repo)
    cmd_split(ns)
    lp = ledger_path_for(bpath)
    rc = cmd_launch(argparse.Namespace(ledger=str(lp), run=run_id, flavor=a.flavor, allow_dirty=a.allow_dirty, only=None,
                                       cloud_rate=a.cloud_rate, timeout=a.timeout, max_cost=a.max_cost, verify=True,
                                       checkpoint_min=15, scheduling_timeout="30m", parallel=0, dry_run=False))
    if rc:
        return rc
    led = load_ledger(lp)
    run = led["runs"][run_id]
    print(f"local: {n} games at parallel {a.local_parallel} with the code at {sha[:10]} (while the cloud job runs)")
    try:
        lrc = run_local(run, ["local"], a.local_parallel, a.godot, lp, led)
    except BaseException:
        print("local run interrupted: cancelling the cloud job", file=sys.stderr)
        cmd_cancel_all(argparse.Namespace(ledger=str(lp), run=run_id))
        raise
    if lrc:
        print(f"local run_batch exited {lrc}", file=sys.stderr)
    cmd_status(argparse.Namespace(ledger=str(lp), run=run_id, wait=True, interval=30))
    crc = cmd_collect(argparse.Namespace(ledger=str(lp), run=run_id, out=str(run_dir(run) / "merged"), partial=False,
                                         local_dir=[], quick=False))
    led = load_ledger(lp)
    run = led["runs"][run_id]
    local_dir = next(d for d in (run_dir(run) / "local").iterdir() if d.name.endswith("__local"))
    cloud_dir = run_dir(run) / "cloud" / "c000"
    rep = sh.compare_dirs(local_dir, cloud_dir, prompt_samples=6)
    rep_path = run_dir(run) / "determinism.json"
    rep_path.write_text(json.dumps(rep, indent=1))
    keep = bpath.parent / "cloud" / f"{run_id}.determinism.json"   # next to the batch and its ledger: commit both
    keep.parent.mkdir(parents=True, exist_ok=True)
    keep.write_text(json.dumps(rep, indent=1))
    print_compare(rep)
    run["determinism"] = {"t": now_iso(), "pass": rep["pass"], "compared": rep["compared"], "identical": rep["identical"],
                          "different": [g["match_id"] for g in rep["games"] if not g["identical"]],
                          "prompt_byte_samples": rep["prompt_byte_samples"], "report": _rel(rep_path),
                          "local_host": host_info(find_godot(a.godot)),
                          "cloud_host": _done(run, "c000").get("host")}
    save_ledger(lp, led)
    print(f"determinism at {sha[:10]}: {'PASS' if rep['pass'] else 'FAIL'}; ledger {lp}; report {keep}")
    return 0 if (rep["pass"] and crc == 0) else 1


# ----------------------------------------------------------------------------- main
def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("split", help="plan local + cloud shards and start a ledger entry")
    p.add_argument("batch")
    p.add_argument("--cloud-shards", type=int, required=True)
    p.add_argument("--local-rate", type=float, default=DEFAULT_LOCAL_RATE, help="games/min of the Mac (0: canaries only)")
    p.add_argument("--cloud-rate", type=float, default=None, help="games/min of one cloud job (default: per flavor)")
    p.add_argument("--flavor", default=DEFAULT_FLAVOR, help="for the default --cloud-rate")
    p.add_argument("--overhead-min", type=float, default=4.0, help="cloud start-up minutes (scheduling, Godot, import)")
    p.add_argument("--canaries", type=int, default=48, help="games played both locally and in the cloud (gate)")
    p.add_argument("--sha", default="HEAD")
    p.add_argument("--run-id", default=None)
    p.add_argument("--repo", default=DEFAULT_REPO)
    p.set_defaults(fn=cmd_split)

    p = sub.add_parser("launch", help="upload code + shards, start one HF job per cloud shard")
    p.add_argument("ledger")
    p.add_argument("--run", default=None)
    p.add_argument("--flavor", default=DEFAULT_FLAVOR, help="flavor, or a comma list cycled over the shards")
    p.add_argument("--cloud-rate", type=float, default=None)
    p.add_argument("--timeout", default="auto", help="hard timeout per job (auto: 1.5 x eta + 15 min)")
    p.add_argument("--scheduling-timeout", default="30m", help="fail a job that waits longer for hardware")
    p.add_argument("--max-cost", type=float, default=5.0, help="refuse if every job running to its timeout costs more")
    p.add_argument("--verify", action="store_true", help="re-run every replay in the job (same-machine determinism)")
    p.add_argument("--checkpoint-min", type=float, default=15.0, help="upload finished games this often")
    p.add_argument("--parallel", type=int, default=0, help="games at once per job (0: the job's cores)")
    p.add_argument("--only", default=None, help="comma list of shard names")
    p.add_argument("--allow-dirty", action="store_true")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(fn=cmd_launch)

    p = sub.add_parser("run-local", help="play the local shard(s) with the run's code")
    p.add_argument("ledger")
    p.add_argument("--run", default=None)
    p.add_argument("--shard", default=None, help="comma list (default: every local shard)")
    p.add_argument("--parallel", type=int, default=8)
    p.add_argument("--godot", default=None)
    p.set_defaults(fn=cmd_run_local)

    p = sub.add_parser("status", help="refresh job stages, times and cost in the ledger")
    p.add_argument("ledger")
    p.add_argument("--run", default=None)
    p.add_argument("--wait", action="store_true", help="poll until every job has ended")
    p.add_argument("--interval", type=int, default=60)
    p.set_defaults(fn=cmd_status)

    p = sub.add_parser("cancel-all", help="cancel every unfinished job of the run")
    p.add_argument("ledger")
    p.add_argument("--run", default=None)
    p.set_defaults(fn=cmd_cancel_all)

    p = sub.add_parser("collect", help="download + verify cloud shards, gate, merge with the local shards")
    p.add_argument("ledger")
    p.add_argument("--run", default=None)
    p.add_argument("--out", default=str(REPO_ROOT / "traces"))
    p.add_argument("--local-dir", action="append", help="another local batch dir of this run's games (repeatable)")
    p.add_argument("--partial", action="store_true", help="collect while jobs still run")
    p.add_argument("--quick", action="store_true", help="skip reading every trace's first and last line")
    p.set_defaults(fn=cmd_collect)

    p = sub.add_parser("compare", help="game-by-game determinism comparison of two batch dirs")
    p.add_argument("dir_a")
    p.add_argument("dir_b")
    p.add_argument("--prompt-samples", type=int, default=6)
    p.add_argument("--out", default=None)
    p.set_defaults(fn=cmd_compare)

    p = sub.add_parser("determinism", help="one-command cross-platform gate: N games here and in one cloud job")
    p.add_argument("--sha", default="HEAD")
    p.add_argument("--pairings", type=int, default=30)
    p.add_argument("--source", default=str(REPO_ROOT / "harness" / "batches" / "league_v2r_g1.json"))
    p.add_argument("--batch", default=None, help="use this batch instead of sampling --source")
    p.add_argument("--flavor", default="cpu-upgrade")
    p.add_argument("--cloud-rate", type=float, default=None)
    p.add_argument("--timeout", default="auto")
    p.add_argument("--max-cost", type=float, default=1.0)
    p.add_argument("--local-parallel", type=int, default=2)
    p.add_argument("--godot", default=None)
    p.add_argument("--repo", default=DEFAULT_REPO)
    p.add_argument("--allow-dirty", action="store_true")
    p.set_defaults(fn=cmd_determinism)

    a = ap.parse_args(argv)
    return a.fn(a)


if __name__ == "__main__":
    sys.exit(main())
