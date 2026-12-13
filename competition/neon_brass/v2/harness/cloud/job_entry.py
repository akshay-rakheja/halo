#!/usr/bin/env python3
"""Runs one shard inside an HF Jobs CPU container (started by hf_batch.py launch; needs huggingface_hub).

The bootstrap (hf_batch.BOOTSTRAP) has already downloaded code/<sha>.tar.gz from the run's private dataset repo,
checked its sha256 against NB_CODE_SHA256, extracted it to /work/src and checked the commit id git archive embeds in
it against NB_GIT_SHA. This script then:
  1. downloads Godot 4.7.2 (official Linux build), checks its SHA-512 against the pinned value and its --version;
  2. downloads the shard's batch file and runs harness/run_batch.py with parallel = the job's cores;
  3. every NB_CHECKPOINT_MIN minutes uploads the games finished so far (gzipped traces, replays, configs, logs) as a
     tar part plus the current manifest, so no finished game lives only on the cloud machine;
  4. at NB_SOFT_DEADLINE_S (before the job's hard timeout) stops run_batch and its Godot processes;
  5. always uploads a final part, manifest.json, stats.json, run_batch.log and done.json (host, Godot, timings, rate).
Env: NB_REPO NB_RUN_ID NB_SHARD NB_GIT_SHA NB_PARALLEL NB_VERIFY NB_SOFT_DEADLINE_S NB_CHECKPOINT_MIN, HF_TOKEN (secret).
"""
from __future__ import annotations

import gzip
import hashlib
import io
import json
import os
import platform
import shutil
import signal
import subprocess
import sys
import tarfile
import threading
import time
import urllib.request
import zipfile
from pathlib import Path

GODOT_VERSION = "4.7.2"
GODOT_BUILD = "4.7.2.stable.official.ed1daf0bf"   # `godot --version` of the pinned build (the Mac runs the same)
GODOT_ZIPS = {   # SHA-512 from the release's SHA512-SUMS.txt (github.com/godotengine/godot/releases/tag/4.7.2-stable)
    "x86_64": ("Godot_v4.7.2-stable_linux.x86_64.zip",
               "9aa00f7a605200940bce3027a567b782f49bd8e940dd06ae9e987bd65aee1b14"
               "67edd56ed84fcdcbdd44354bf613bdbb4e5d2913e925850368e150c59ed54c65"),
    "aarch64": ("Godot_v4.7.2-stable_linux.arm64.zip",
                "dd59918da086bd49bde2f5450b5e567ff8650cbde9abbd7b8f4ca1197ff8c609"
                "baa38834666d032deafb47099078d7822279e2a0e06e5665745468f26533e7e2"),
}
GODOT_URL = "https://github.com/godotengine/godot/releases/download/4.7.2-stable/{}"
WORK = Path(os.environ.get("NB_WORK", "/work"))
SRC = WORK / "src"
T0 = time.time()


def log(msg: str) -> None:
    print(f"[job_entry {time.time() - T0:7.1f}s] {msg}", flush=True)


def env(k: str, default: str | None = None) -> str:
    v = os.environ.get(k, default)
    if v is None:
        raise SystemExit(f"missing env {k}")
    return v


# ----------------------------------------------------------------------------- Godot
def ensure_godot() -> str:
    arch = platform.machine()
    if arch not in GODOT_ZIPS:
        raise SystemExit(f"no pinned Godot build for {arch}")
    name, sha512 = GODOT_ZIPS[arch]
    dest = WORK / "godot"
    dest.mkdir(parents=True, exist_ok=True)
    zpath = dest / name
    for attempt in range(5):
        try:
            with urllib.request.urlopen(GODOT_URL.format(name), timeout=300) as r, open(zpath, "wb") as f:
                shutil.copyfileobj(r, f)
            break
        except OSError as e:
            log(f"godot download failed ({e}); retry {attempt + 1}")
            time.sleep(10 * (attempt + 1))
    h = hashlib.sha512(zpath.read_bytes()).hexdigest()
    if h != sha512:
        raise SystemExit(f"Godot zip SHA-512 mismatch: {h}")
    with zipfile.ZipFile(zpath) as z:
        z.extractall(dest)
    exe = dest / name[: -len(".zip")]
    exe.chmod(0o755)
    ver = subprocess.run([str(exe), "--headless", "--version"], capture_output=True, text=True, timeout=120)
    got = ([ln.strip() for ln in ver.stdout.splitlines() if ln.strip()] or ["?"])[-1]
    if got != GODOT_BUILD:
        raise SystemExit(f"Godot reports {got!r}, pinned {GODOT_BUILD!r}: {ver.stderr[-1500:]}")
    log(f"godot {got} sha512 ok ({zpath.stat().st_size} bytes)")
    return str(exe)


def cpu_model() -> str:
    try:
        for line in Path("/proc/cpuinfo").read_text().splitlines():
            if line.lower().startswith("model name"):
                return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return platform.processor() or "?"


def job_cores() -> int:
    for v in (os.environ.get("NB_PARALLEL"), os.environ.get("CPU_CORES")):
        try:
            if v and int(float(v)) > 0:
                return int(float(v))
        except ValueError:
            pass
    try:
        return len(os.sched_getaffinity(0))
    except AttributeError:
        return os.cpu_count() or 2


# ----------------------------------------------------------------------------- uploads
class Uploader:
    """Commits files to runs/<run_id>/out/<shard>/ in the dataset repo, retrying through rate limits."""

    def __init__(self, repo: str, run_id: str, shard: str):
        from huggingface_hub import HfApi
        self.api = HfApi()
        self.repo, self.prefix = repo, f"runs/{run_id}/out/{shard}"
        self.parts: list[dict] = []
        self.sent: dict[str, tuple[int, float]] = {}

    def commit(self, files: dict[str, bytes | Path], message: str, tries: int = 10) -> None:
        from huggingface_hub import CommitOperationAdd
        ops = [CommitOperationAdd(path_in_repo=f"{self.prefix}/{k}",
                                  path_or_fileobj=(str(v) if isinstance(v, Path) else io.BytesIO(v)))
               for k, v in files.items()]
        delay = 5.0
        for attempt in range(tries):
            try:
                self.api.create_commit(repo_id=self.repo, repo_type="dataset", operations=ops, commit_message=message)
                return
            except Exception as e:  # noqa: BLE001  (429 / 5xx / conflicts: wait and retry)
                log(f"upload failed ({type(e).__name__}: {str(e)[:200]}); retry in {delay:.0f}s")
                time.sleep(delay)
                delay = min(delay * 2, 120.0)
                for op in ops:   # BytesIO payloads are consumed by a failed attempt
                    if isinstance(op.path_or_fileobj, io.BytesIO):
                        op.path_or_fileobj.seek(0)
        raise RuntimeError(f"upload of {list(files)} failed after {tries} tries")

    def part(self, out: Path, manifest: dict, final: bool, extra: dict[str, bytes | Path]) -> None:
        """Tar the finished games not uploaded yet (gzipping their traces) and commit it with the manifest."""
        files = finished_files(out, manifest, final)
        new = [f for f in files if self.sent.get(str(f)) != _stamp(f)]
        payload = dict(extra)
        if new:
            n = len(self.parts) + 1
            name = f"part-{n:04d}.tar.gz"
            tpath = WORK / name
            with tarfile.open(tpath, "w:gz", compresslevel=3) as tar:
                for f in new:
                    tar.add(f, arcname=str(f.relative_to(out)))
            mids = sorted({f.name.split(".")[0] for f in new if f.parent == out})
            self.parts.append({"name": name, "sha256": _sha256(tpath), "bytes": tpath.stat().st_size,
                               "files": len(new), "traces": len(mids)})
            payload[name] = tpath
            payload["parts.json"] = json.dumps(self.parts, indent=1).encode()
        if not payload:
            return
        self.commit(payload, f"{self.prefix}: {'final' if final else 'checkpoint'} ({len(new)} files)")
        for f in new:
            self.sent[str(f)] = _stamp(f)
        if new:
            (WORK / self.parts[-1]["name"]).unlink(missing_ok=True)
            log(f"uploaded {self.parts[-1]['name']}: {len(new)} files, {self.parts[-1]['traces']} traces")


def _stamp(p: Path) -> tuple[int, float]:
    st = p.stat()
    return st.st_size, st.st_mtime


def _sha256(p: Path) -> str:
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def trace_complete(p: Path) -> bool:
    if not p.exists() or p.stat().st_size == 0:
        return False
    with open(p, "rb") as f:
        f.seek(max(0, p.stat().st_size - 65536))
        tail = f.read().decode("utf-8", "replace").strip().splitlines()
    return bool(tail) and '"match_end"' in tail[-1]


def finished_files(out: Path, manifest: dict, final: bool) -> list[Path]:
    """Files of games the manifest lists (their traces gzipped in place once complete); with final, every log."""
    files: list[Path] = []
    for m in manifest.get("matches", []):
        mid = m["match_id"]
        t = out / f"{mid}.jsonl"
        if trace_complete(t):
            gz = out / f"{mid}.jsonl.gz"
            with open(t, "rb") as fi, gzip.open(gz, "wb", compresslevel=6) as fo:
                shutil.copyfileobj(fi, fo)
            t.unlink()
        if (out / f"{mid}.jsonl.gz").exists():
            files.append(out / f"{mid}.jsonl.gz")
        for rel in (f"replays/{mid}.replay.json", f"replays/{mid}.thinking.jsonl", f"configs/{mid}.json",
                    f"logs/{mid}.log", f"logs/{mid}.verify.log"):
            if (out / rel).exists():
                files.append(out / rel)
    if final and (out / "logs").is_dir():
        files.extend(p for p in sorted((out / "logs").glob("*.log")) if p not in files)
    return files


def read_manifest(out: Path) -> dict:
    p = out / "manifest.json"
    for _ in range(5):
        try:
            return json.loads(p.read_text()) if p.exists() else {"matches": []}
        except (json.JSONDecodeError, OSError):
            time.sleep(0.5)   # run_batch rewrites it after every game
    return {"matches": []}


# ----------------------------------------------------------------------------- main
def main() -> int:
    repo, run_id, shard, sha = env("NB_REPO"), env("NB_RUN_ID"), env("NB_SHARD"), env("NB_GIT_SHA")
    verify = env("NB_VERIFY", "0") == "1"
    soft_deadline = T0 + float(env("NB_SOFT_DEADLINE_S", "3000"))
    checkpoint_s = 60 * float(env("NB_CHECKPOINT_MIN", "15"))
    rev = (SRC / "REVISION").read_text().strip() if (SRC / "REVISION").exists() else ""
    if rev != sha:
        raise SystemExit(f"code REVISION {rev!r} != NB_GIT_SHA {sha!r}")
    cores = job_cores()
    host = {"node": platform.node(), "machine": platform.machine(), "platform": platform.platform(),
            "cpu_model": cpu_model(), "cores": cores, "os_cpu_count": os.cpu_count(),
            "hf_job_id": os.environ.get("HF_JOB_ID"), "hf_job_flavor": os.environ.get("HF_JOB_FLAVOR"),
            "memory": os.environ.get("MEMORY"), "python": platform.python_version()}
    log(f"shard {shard} of run {run_id} at {sha}; host {json.dumps(host)}")
    up = Uploader(repo, run_id, shard)
    done = {"run_id": run_id, "shard": shard, "git_sha": sha, "host": host, "started_unix": T0, "phases": {}}
    rc, stopped = None, False
    out = WORK / "out"
    try:
        t = time.time()
        godot = ensure_godot()
        done["godot"] = GODOT_BUILD
        done["phases"]["godot_s"] = round(time.time() - t, 1)
        from huggingface_hub import hf_hub_download
        bpath = hf_hub_download(repo, f"runs/{run_id}/shards/{shard}.json", repo_type="dataset")
        batch = json.loads(Path(bpath).read_text())
        bid = batch["batch_id"]
        out = WORK / "out" / bid
        local_batch = WORK / f"{shard}.json"
        shutil.copy(bpath, local_batch)
        done["batch_id"] = bid
        done["games_expected"] = (batch.get("shard") or {}).get("games")
        cmd = [sys.executable, str(SRC / "harness/run_batch.py"), str(local_batch), "--out", str(WORK / "out"),
               "--parallel", str(cores), "--godot", godot] + (["--verify"] if verify else [])
        log("run: " + " ".join(cmd))
        t = time.time()
        rlog = open(WORK / "run_batch.log", "w", encoding="utf-8")
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, cwd=str(SRC),
                                env=dict(os.environ, NB_GIT_SHA=sha), start_new_session=True)

        def pump():
            for line in proc.stdout:
                rlog.write(line)
                rlog.flush()
                sys.stdout.write(line)
                sys.stdout.flush()
        th = threading.Thread(target=pump, daemon=True)
        th.start()
        next_ck = time.time() + checkpoint_s
        while proc.poll() is None:
            time.sleep(5)
            if time.time() >= soft_deadline:
                log("soft deadline: stopping run_batch and its Godot processes")
                stopped = True
                os.killpg(proc.pid, signal.SIGTERM)
                try:
                    proc.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                break
            if time.time() >= next_ck:
                next_ck = time.time() + checkpoint_s
                try:
                    m = read_manifest(out)
                    up.part(out, m, False, {"manifest.json": json.dumps(m).encode(),
                                            "progress.json": json.dumps({"t": time.time() - T0, "games": len(m["matches"])}).encode()})
                except Exception as e:  # noqa: BLE001  (a failed checkpoint must not stop the games)
                    log(f"checkpoint upload failed: {e}")
        rc = proc.wait()
        th.join(timeout=10)
        rlog.close()
        done["phases"]["games_s"] = round(time.time() - t, 1)
    except BaseException as e:  # noqa: BLE001  (record it, upload what exists, then fail the job)
        done["error"] = f"{type(e).__name__}: {e}"
        log(f"error: {done['error']}")
    finally:
        m = read_manifest(out)
        ok = sum(1 for x in m["matches"] if x.get("status") == "ok")
        games_s = done["phases"].get("games_s") or (time.time() - T0)
        done.update({"run_batch_exit": rc, "stopped_at_soft_deadline": stopped, "games_ok": ok,
                     "games_failed": len(m["matches"]) - ok, "games_expected": done.get("games_expected"),
                     "games_per_min": round(ok / (games_s / 60.0), 2) if games_s else None,
                     "finished_unix": time.time(), "wall_s": round(time.time() - T0, 1)})
        extra: dict[str, bytes | Path] = {"manifest.json": json.dumps(m, indent=1).encode()}
        for name in ("stats.json",):
            if (out / name).exists():
                extra[name] = out / name
        if (WORK / "run_batch.log").exists():
            extra["run_batch.log"] = WORK / "run_batch.log"
        t = time.time()
        try:
            up.part(out, m, True, extra)
            done["phases"]["upload_s"] = round(time.time() - t, 1)
            done["parts"] = up.parts
            up.commit({"done.json": json.dumps(done, indent=1).encode()}, f"{up.prefix}: done")
            log(f"done: {ok} ok, {done['games_failed']} failed, {done['games_per_min']} games/min")
        except Exception as e:  # noqa: BLE001
            log(f"FINAL UPLOAD FAILED: {e}")
            done["upload_failed"] = True
    if done.get("upload_failed"):
        return 3
    return 0 if (rc == 0 and not stopped and "error" not in done) else 1


if __name__ == "__main__":
    sys.exit(main())
