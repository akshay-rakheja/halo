"""DAgger takeovers + rows on one Modal CPU container (64 cores): harness/dagger/run_takeovers.py over the student games
of a modal_games run (one Godot process per game), then harness/dagger/takeover_rows.py. The branch traces stay in the
container (several GB); the rows (gzipped), takeovers.jsonl and the logs' tails go to volume nb-runs under
/takeovers/<name>/.

    NB_CODE=<git archive HEAD game harness, extracted> NB_GIT_SHA=<sha> MODAL_IMAGE_BUILDER_VERSION=2025.06 \
    uvx modal run --profile rhdeck harness/cloud/modal_takeovers.py --run dagger_v2g_student \
        --batch-id dagger_v2g_student --name dagger_v2g [--parallel 60] [--every 200 --first 600 --window 400 --tail 300]
        [--seeds 941000]   (a glob over the run's seed dirs; default all)

Student traces are read from /mnt/nb/games/<run>/<seed>/<batch_id>/*.jsonl (modal_games' layout). The takeover
arguments default to the v2e round's (traces/dagger_v2e_takeover.console.log) and takeover_rows.py runs with its
defaults, as for split v2e. Godot 4.7.2 official Linux build, sha512 checked at image build; on Linux the branch restores
are bit-identical to the Mac (harness/batches/grpo_v2_record: selftest 68/68, 80 probe replies identical).
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
from pathlib import Path

import modal

GODOT_ZIP = "Godot_v4.7.2-stable_linux.x86_64.zip"
GODOT_SHA512 = ("9aa00f7a605200940bce3027a567b782f49bd8e940dd06ae9e987bd65aee1b14"
                "67edd56ed84fcdcbdd44354bf613bdbb4e5d2913e925850368e150c59ed54c65")
GODOT_BUILD = "4.7.2.stable.official.ed1daf0bf"
CODE = os.environ.get("NB_CODE", "")
CODE_SHA = os.environ.get("NB_GIT_SHA", "")

image = (
    modal.Image.debian_slim(python_version="3.12")
    .apt_install("curl", "unzip", "ca-certificates")
    .run_commands(
        f"curl -sSL -o /tmp/{GODOT_ZIP} https://github.com/godotengine/godot/releases/download/4.7.2-stable/{GODOT_ZIP}"
        f" && echo '{GODOT_SHA512}  /tmp/{GODOT_ZIP}' | sha512sum -c -"
        f" && unzip -q /tmp/{GODOT_ZIP} -d /opt/godot && ln -s /opt/godot/Godot_v4.7.2-stable_linux.x86_64 /usr/local/bin/godot"
        f" && rm /tmp/{GODOT_ZIP}",
    )
    .env({"NB_GODOT": "/usr/local/bin/godot", "GODOT": "/usr/local/bin/godot", "NB_GIT_SHA": CODE_SHA})
)
if CODE:
    image = image.add_local_dir(CODE, "/work/src")

app = modal.App("nb-takeovers", image=image)
vol = modal.Volume.from_name("nb-runs", version=2)


@app.function(cpu=64.0, memory=131072, timeout=3 * 3600, volumes={"/mnt/nb": vol})
def takeovers(run: str, batch_id: str, name: str, parallel: int, every: int, first: int, window: int, tail: int,
              seeds: str = "*") -> dict:
    t0 = time.time()
    shutil.copytree("/work/src", "/tmp/src")          # writable: `godot --import` writes game/.godot
    ver = subprocess.run(["godot", "--version"], capture_output=True, text=True).stdout.strip()
    if ver != GODOT_BUILD:
        raise RuntimeError(f"godot --version {ver!r}, want {GODOT_BUILD}")
    imp = subprocess.run(["godot", "--headless", "--path", "/tmp/src/game", "--import"], capture_output=True, text=True)
    student = Path("/tmp/student")
    student.mkdir()
    n = 0
    for p in sorted(Path(f"/mnt/nb/games/{run}").glob(f"{seeds}/{batch_id}/*.jsonl")):
        shutil.copy(p, student / p.name)
        n += 1
    if n == 0:
        raise RuntimeError(f"no student traces under /mnt/nb/games/{run}/*/{batch_id}/")
    out = Path(f"/mnt/nb/takeovers/{name}")
    out.mkdir(parents=True, exist_ok=True)
    res = {"run": run, "batch_id": batch_id, "student_traces": n, "godot": ver, "git_sha": CODE_SHA, "nproc": os.cpu_count(),
           "import_rc": imp.returncode}
    t1 = time.time()
    tk = subprocess.run(["python3", "/tmp/src/harness/dagger/run_takeovers.py", str(student), "/tmp/takeover",
                         "--parallel", str(parallel), "--every", str(every), "--first", str(first), "--window", str(window),
                         "--tail", str(tail), "--teachers", "harness/dagger/teachers_v2.json"],
                        cwd="/tmp/src", capture_output=True, text=True)
    res["takeovers"] = {"rc": tk.returncode, "seconds": round(time.time() - t1), "stdout_tail": tk.stdout[-3000:],
                        "stderr_tail": tk.stderr[-2000:]}
    if Path("/tmp/takeover/takeovers.jsonl").is_file():
        shutil.copy("/tmp/takeover/takeovers.jsonl", out / "takeovers.jsonl")
    t2 = time.time()
    rw = subprocess.run(["python3", "/tmp/src/harness/dagger/takeover_rows.py", str(student), "/tmp/takeover",
                         "--out", "/tmp/rows.jsonl"], cwd="/tmp/src", capture_output=True, text=True)
    res["rows"] = {"rc": rw.returncode, "seconds": round(time.time() - t2), "stdout_tail": rw.stdout[-4000:],
                   "stderr_tail": rw.stderr[-2000:]}
    if Path("/tmp/rows.jsonl").is_file():
        sha = subprocess.run(["sha256sum", "/tmp/rows.jsonl"], capture_output=True, text=True).stdout.split()[0]
        res["rows"]["sha256"] = sha
        res["rows"]["lines"] = sum(1 for _ in open("/tmp/rows.jsonl"))
        subprocess.run(["gzip", "-6", "/tmp/rows.jsonl"], check=True)
        shutil.copy("/tmp/rows.jsonl.gz", out / "rows.jsonl.gz")
    res["seconds"] = round(time.time() - t0)
    (out / "result.json").write_text(json.dumps(res, indent=1) + "\n")
    vol.commit()
    return res


@app.local_entrypoint()
def main(run: str, batch_id: str, name: str, parallel: int = 60, every: int = 200, first: int = 600, window: int = 400,
         tail: int = 300, seeds: str = "*") -> None:
    res = takeovers.remote(run, batch_id, name, parallel, every, first, window, tail, seeds)
    print(json.dumps(res, indent=1))
    if res["takeovers"]["rc"] != 0 or res["rows"]["rc"] != 0:
        raise SystemExit("TAKEOVERS OR ROWS FAILED")
