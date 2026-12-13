"""GRPO env checks on a Modal CPU container (#50; no GPU): Linux determinism of the branch server, v1 and v2, and of
the GRPO pool's restores, through the same service a GRPO run starts.

    # code: `git archive HEAD game harness` extracted (plus any files under test copied over it); rows: GRPO rows
    NB_CODE=/path/export NB_ROWS=/path/probe_rows.jsonl MODAL_IMAGE_BUILDER_VERSION=2025.06 \
        uvx modal run --profile rhdeck harness/cloud/modal_grpo_prep.py [--n 20] [--seed 0]

The container: python 3.12 slim + Godot 4.7.2, the pinned official Linux build exactly as harness/cloud/modal_games.py
installs it (sha512 checked at build, `godot --version` checked at run). It copies the code to a writable dir, imports
the game, runs `branch_service.py selftest` (game/runner/branch_selftest.gd: v1 25 + v2 43 checks, passes only on
"N passed, 0 failed"), then `reward_probe.py` on NB_ROWS through the branch service with the playback server (scripted
and model-game sources) and the GRPO run's settings: horizon 600, takeover 100, sigma 150, the Mac latency clock,
baseline at latency 0. Compare its D values with the same probe on the Mac (reward_probe.py --out) to check that the
pool's restores give the same numbers on Linux. 4 cores, 20 min cap: about $0.06 at most on Modal list prices.
"""
from __future__ import annotations

import json
import os
import subprocess
import time
from pathlib import Path

import modal

GODOT_ZIP = "Godot_v4.7.2-stable_linux.x86_64.zip"
GODOT_SHA512 = ("9aa00f7a605200940bce3027a567b782f49bd8e940dd06ae9e987bd65aee1b14"
                "67edd56ed84fcdcbdd44354bf613bdbb4e5d2913e925850368e150c59ed54c65")
GODOT_BUILD = "4.7.2.stable.official.ed1daf0bf"
CODE = os.environ.get("NB_CODE", "")
ROWS = os.environ.get("NB_ROWS", "")

image = (
    modal.Image.debian_slim(python_version="3.12")
    .apt_install("curl", "unzip", "ca-certificates")
    .run_commands(
        f"curl -sSL -o /tmp/{GODOT_ZIP} https://github.com/godotengine/godot/releases/download/4.7.2-stable/{GODOT_ZIP}"
        f" && echo '{GODOT_SHA512}  /tmp/{GODOT_ZIP}' | sha512sum -c -"
        f" && unzip -q /tmp/{GODOT_ZIP} -d /opt/godot && ln -s /opt/godot/Godot_v4.7.2-stable_linux.x86_64 /usr/local/bin/godot"
        f" && rm /tmp/{GODOT_ZIP}",
    )
    .env({"NB_GODOT": "/usr/local/bin/godot", "GODOT": "/usr/local/bin/godot", "NB_GIT_SHA": "grpo_prep"})
)
if CODE:
    image = image.add_local_dir(CODE, "/work/src")
if ROWS:
    image = image.add_local_file(ROWS, "/work/rows.jsonl")

app = modal.App("nb-grpo-prep", image=image)


def _sh(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


@app.function(cpu=4.0, memory=8192, timeout=20 * 60)
def check(n: int = 20, seed: int = 0) -> dict:
    import shutil
    t0 = time.time()
    shutil.copytree("/work/src", "/tmp/src")          # writable: `godot --import` writes game/.godot
    ver = _sh(["godot", "--version"]).stdout.strip()
    if ver != GODOT_BUILD:
        raise RuntimeError(f"godot --version {ver!r}, want {GODOT_BUILD}")
    out = {"godot": ver, "nproc": os.cpu_count()}
    st = _sh(["python3", "/tmp/src/harness/grpo_env/branch_service.py", "selftest", "--work-dir", "/tmp/nb_branch",
              "--game-dir", "/tmp/src/game"])
    lines = [x for x in st.stdout.splitlines() if x.startswith("branch selftest") or "FAIL" in x or "passed" in x]
    out["selftest"] = {"rc": st.returncode, "lines": lines[-12:], "seconds": round(time.time() - t0, 1),
                       "stderr_tail": st.stderr[-1500:] if st.returncode else ""}
    t1 = time.time()
    pr = _sh(["python3", "/tmp/src/harness/grpo_env/reward_probe.py", "--rows", "/work/rows.jsonl", "--n", str(n),
              "--seed", str(seed), "--out", "/tmp/probe.jsonl", "--procs", "4", "--work-dir", "/tmp/nb_branch",
              "--game-dir", "/tmp/src/game", "--server-script", "res://../harness/grpo_env/branch_server_pb.gd",
              "--baseline-latency-ticks", "0", "--takeover-after-latency", "1", "--w-format", "0.2", "--w-agreement", "0.1",
              "--w-game", "0.7",
              "--port", "8771"])
    out["probe"] = {"rc": pr.returncode, "seconds": round(time.time() - t1, 1), "stderr_tail": pr.stderr[-2000:],
                    "lines": [json.loads(x) for x in Path("/tmp/probe.jsonl").read_text().splitlines()]
                    if Path("/tmp/probe.jsonl").is_file() else []}
    log = Path("/tmp/nb_branch/service_8771.log")
    out["service_log_tail"] = log.read_text()[-1500:] if log.is_file() else ""
    out["seconds"] = round(time.time() - t0, 1)
    return out


@app.local_entrypoint()
def main(n: int = 20, seed: int = 0, out: str = "") -> None:
    res = check.remote(n=n, seed=seed)
    text = json.dumps(res, indent=1)
    if out:
        Path(out).write_text(text + "\n")
    print(text[:6000])
