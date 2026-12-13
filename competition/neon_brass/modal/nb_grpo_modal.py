"""Neon Brass environmental GRPO on ruleset v2, on Modal (Neon Brass #50): vLLM and the trainer in one H100:2 container.

The recipe is human-docs/modal.md "Online and environmental GRPO" (origin/docs/modal-online-grpo-competition @ a18c3fb1):
the Halo 1.3.0 trainer image plus the vLLM image's packages in /opt/vllm-env behind a `vllm-serve` wrapper; vLLM on GPU
0, the trainer on GPU 1, weights pushed to vLLM over NCCL on localhost after every step. Upstream tested it on Qwen3
only; here the model is Gemma 4 E2B (tool-call and reasoning parser gemma4, as the Dec 8 HF Jobs smoke served it).
The Halo side is this branch's overlay over the image's /workspace (hf_jobs/job_entry.sh, as nb_sft_modal.py).

The environment is the game repo's, not this branch's: competition/neon_brass/game and halo_task here are ruleset v1
and the judged eval depends on them, so they stay untouched. The v2 environment (harness/grpo_halo/nb_env.py), the
branch service (harness/grpo_env/, with the playback server for the model's own games) and the v2 game come from a
`git archive <commit> game harness` of the game repo, uploaded to the volume as a tarball (stage_lane.sh) and unpacked
at /nb/lane. train_nb_env_v2.py registers `neon_brass` from there; PYTHONPATH carries it to the Ray actors.

Godot: 4.7.2, the pinned official Linux build (sha512 checked at image build, `godot --version` at run), as the game
repo's harness/cloud/modal_games.py installs it. Before training the container runs the branch selftest (v1 and v2
bit-identical restores on this Linux build; it fails the run before any training) while vLLM loads.

    # once: the lane code and the rows on the volume (stage_lane.sh; modal volume put ... /data/grpo_v2/train.jsonl)
    bash competition/neon_brass/hf_jobs/stage_overlay.sh /tmp/nb_overlay
    NB_OVERLAY=/tmp/nb_overlay MODAL_IMAGE_BUILDER_VERSION=2025.06 uvx modal run --detach --profile rhdeck \
        competition/neon_brass/modal/nb_grpo_modal.py::smoke --config competition/neon_brass/modal/grpo-v2a-modal-e2b.yaml \
        --lane-tar /mnt/nb/code/grpo_v2/<lane>.tar --out grpo-v2a-smoke [--model /mnt/nb/merged/<merged>]
    (::full for the run; launch_grpo_v2.sh does both steps)

Cost control: each function's timeout is its spending cap. H100 on Modal at $0.001192/s per GPU (the rate
nb_sft_modal.py uses) is $8.58/h for two, plus 24 cores and 96 GiB (~$1.9/h): about $10.5/h for the container.
smoke: 3 steps, 50 min cap, at most ~$8.8. full: 80 steps, 6 h cap, at most ~$63. Step time, estimated before any run:
scoring 128 replies on 12 Godot processes at ~7.5 s each (the Linux CPU probe, 2026-12-12) is ~80 s, training 128
episodes of ~6.5k tokens on one H100 ~110 s (SFT v2f ran 1.19 rows/s per GPU), so ~150-250 s: 80 steps in 3.3-5.6 h.
The smoke measures it; size --max-steps for a full run to finish inside the cap (startup ~10 min). Checkpoints (LoRA
adapters, every save_steps) are written straight to the volume, so a timeout keeps every one already saved.
"""
from __future__ import annotations

import hashlib
import json
import os
import shlex
import subprocess
import time
import urllib.request
from pathlib import Path

import modal

TRAINER_IMAGE = "public.ecr.aws/whitecircle/halo:hopper-1.3.0"
VLLM_IMAGE = "public.ecr.aws/whitecircle/halo:vllm-0.32.0-1.3.0"
VLLM_SITE = "/opt/vllm-env/lib/python3.12/site-packages"
GODOT_ZIP = "Godot_v4.7.2-stable_linux.x86_64.zip"
GODOT_URL = f"https://github.com/godotengine/godot/releases/download/4.7.2-stable/{GODOT_ZIP}"
GODOT_SHA512 = ("9aa00f7a605200940bce3027a567b782f49bd8e940dd06ae9e987bd65aee1b14"
                "67edd56ed84fcdcbdd44354bf613bdbb4e5d2913e925850368e150c59ed54c65")
GODOT_BUILD = "4.7.2.stable.official.ed1daf0bf"
GPU = "H100:2"
CPU, MEMORY_MB = 24.0, 98304
SMOKE_TIMEOUT_S = 50 * 60
FULL_TIMEOUT_S = 6 * 3600
DEFAULT_MODEL = "/mnt/nb/merged/neon-brass-e2b-sft-v2e-c540"
DEFAULT_DATA = "/mnt/nb/data/grpo_v2/train.jsonl"
LANE = "/nb/lane"
BRANCH_WORK = "/tmp/nb_branch"

_GODOT_INSTALL = (
    "import hashlib, os, urllib.request, zipfile\n"
    f"p = '/tmp/{GODOT_ZIP}'\n"
    f"urllib.request.urlretrieve('{GODOT_URL}', p)\n"
    "h = hashlib.sha512(open(p, 'rb').read()).hexdigest()\n"
    f"assert h == '{GODOT_SHA512}', h\n"
    "zipfile.ZipFile(p).extractall('/opt/godot')\n"
    "exe = '/opt/godot/Godot_v4.7.2-stable_linux.x86_64'\n"
    "os.chmod(exe, 0o755)\n"
    "os.symlink(exe, '/usr/local/bin/godot')\n"
    "os.remove(p)\n"
)

overlay = os.environ.get("NB_OVERLAY", "")
image = (
    modal.Image.from_registry(TRAINER_IMAGE)
    .entrypoint([])
    .run_commands("python3 -m venv --without-pip /opt/vllm-env")
    .dockerfile_commands(
        [
            f"COPY --from={VLLM_IMAGE} /usr/local/lib/python3.12/dist-packages {VLLM_SITE}",
            f"COPY --from={VLLM_IMAGE} /opt/vllm_patches /opt/vllm_patches",
            f"COPY --from={VLLM_IMAGE} /opt/nccl_compat /opt/nccl_compat",
        ]
    )
    # PYTHONSAFEPATH keeps the trainer's /workspace off vLLM's import path (the recipe's wrapper, verbatim).
    .run_commands(
        "printf '%s\\n' '#!/bin/bash' "
        "'export PYTHONPATH=/opt/vllm_patches:/opt/nccl_compat PYTHONSAFEPATH=1' "
        f"'export VLLM_NCCL_SO_PATH={VLLM_SITE}/nvidia/nccl/lib/libnccl.so.2' "
        "'export VLLM_USE_V2_MODEL_RUNNER=1 VLLM_ENFORCE_STRICT_TOOL_CALLING=0 VLLM_SERVER_DEV_MODE=1' "
        "'exec /opt/vllm-env/bin/python -m vllm.entrypoints.cli.main serve \"$@\"' "
        "> /usr/local/bin/vllm-serve && chmod +x /usr/local/bin/vllm-serve"
    )
    # one line: a Dockerfile RUN cannot hold the script's newlines (the 2026-12-13 smoke build failed on them)
    .run_commands(f"python3 -c {shlex.quote(_GODOT_INSTALL.strip().replace(chr(10), '; '))}")
    .env(
        {
            "PYTHONPATH": "/workspace",
            "CUDA_DEVICE_MAX_CONNECTIONS": "1",
            "PYTORCH_CUDA_ALLOC_CONF": "expandable_segments:True",
            "HF_HOME": "/tmp/hf",                 # container disk, as nb_sft_modal.py
            "HF_DATASETS_CACHE": "/tmp/hf/datasets",
            "HALO_IN_CONTAINER": "1",
            "NB_GODOT": "/usr/local/bin/godot",
            "NB_GIT_SHA": "branch_server",
        }
    )
)
if overlay:
    image = image.add_local_dir(overlay, "/overlay")

app = modal.App("nb-grpo", image=image)
vol = modal.Volume.from_name("nb-runs", version=2)
KW = dict(gpu=GPU, cpu=CPU, memory=MEMORY_MB, volumes={"/mnt/nb": vol}, secrets=[modal.Secret.from_name("nb-hf")])


def _sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _log(msg: str) -> None:
    print(f"[nb_grpo_modal] {msg}", flush=True)


def _unpack_lane(lane_tar: str, lane_sha256: str) -> str:
    got = _sha256(lane_tar)
    if lane_sha256 and got != lane_sha256:
        raise RuntimeError(f"{lane_tar}: sha256 {got}, want {lane_sha256}")
    os.makedirs(LANE, exist_ok=True)
    subprocess.run(["tar", "-xf", lane_tar, "-C", LANE], check=True)
    for need in ("game/project.godot", "harness/grpo_halo/nb_env.py", "harness/grpo_env/branch_server_pb.gd",
                 "harness/grpo_env/branch_service.py", "harness/halo_task/tools_v2.json"):
        if not os.path.isfile(os.path.join(LANE, need)):
            raise RuntimeError(f"the lane export lacks {need}")
    return got


def _start_vllm(model: str, log_path: str) -> subprocess.Popen:
    return subprocess.Popen(
        ["vllm-serve", model, "--port", "8000", "--dtype", "auto", "--max-model-len", "8192",
         "--gpu-memory-utilization", "0.85", "--weight-transfer-config", '{"backend": "nccl"}',
         "--return-tokens-as-token-ids", "--logprobs-mode", "processed_logprobs", "--enable-prefix-caching",
         "--enable-auto-tool-choice", "--tool-call-parser", "gemma4", "--reasoning-parser", "gemma4"],
        env={**os.environ, "CUDA_VISIBLE_DEVICES": "0"}, cwd="/",
        stdout=open(log_path, "w"), stderr=subprocess.STDOUT)


def _wait_vllm(server: subprocess.Popen, log_path: str, timeout_s: float = 1200) -> float:
    t0 = time.time()
    while True:
        if server.poll() is not None:
            raise RuntimeError(f"vLLM exited ({server.returncode}) before it was ready:\n{Path(log_path).read_text()[-3000:]}")
        try:
            urllib.request.urlopen("http://localhost:8000/health", timeout=5)
            return time.time() - t0
        except OSError:
            if time.time() - t0 > timeout_s:
                raise RuntimeError(f"vLLM not ready after {timeout_s}s") from None
            time.sleep(5)


def _run(config: str, model: str, out: str, max_steps: int, lane_tar: str, lane_sha256: str, data: str,
         data_sha256: str, extra: str) -> int:
    t0 = time.time()
    out_dir = f"/mnt/nb/outputs/{out}"
    os.makedirs(out_dir, exist_ok=True)
    # the trainer refuses a non-empty output_dir, so it writes to out_dir/train (checkpoints at train/checkpoint-N);
    # launch.json, logs/ and exit.json stay in out_dir (the 2026-12-13 smoke failed on this)
    logs = f"{out_dir}/logs"
    os.makedirs(logs, exist_ok=True)
    info = {"config": config, "model": model, "out": out_dir, "max_steps": max_steps, "lane_tar": lane_tar,
            "data": data, "extra": extra, "gpu": GPU}
    info["lane_sha256"] = _unpack_lane(lane_tar, lane_sha256)
    got = _sha256(data)
    if data_sha256 and got != data_sha256:
        raise RuntimeError(f"{data}: sha256 {got}, want {data_sha256}")
    info["data_sha256"] = got
    os.makedirs("/tmp/nb/grpo", exist_ok=True)
    subprocess.run(["cp", data, "/tmp/nb/grpo/train.jsonl"], check=True)
    info["rows"] = sum(1 for _ in open("/tmp/nb/grpo/train.jsonl"))
    if not os.path.isfile(os.path.join(model, "config.json")):
        raise RuntimeError(f"{model}: no config.json (a merged model dir on the volume is expected)")
    ver = subprocess.run(["godot", "--version"], capture_output=True, text=True).stdout.strip()
    if ver != GODOT_BUILD:
        raise RuntimeError(f"godot --version {ver!r}, want {GODOT_BUILD}")
    info["godot"] = ver
    _log(json.dumps(info))
    Path(f"{out_dir}/launch.json").write_text(json.dumps(info, indent=1) + "\n")

    # vLLM loads on GPU 0 while the branch selftest runs on the CPUs (it imports the game into /nb/lane/game/.godot)
    vllm_log = f"{logs}/vllm.log"
    server = _start_vllm(model, vllm_log)
    rc = 1
    try:
        st = subprocess.run(["python3", f"{LANE}/harness/grpo_env/branch_service.py", "selftest", "--work-dir",
                             BRANCH_WORK, "--game-dir", f"{LANE}/game"], capture_output=True, text=True)
        Path(f"{logs}/selftest.log").write_text(st.stdout + st.stderr)
        summary = [x for x in st.stdout.splitlines() if x.startswith("branch selftest")]
        _log(f"selftest rc {st.returncode}: {summary[-1:] or st.stdout[-500:]}")
        if st.returncode != 0:
            raise RuntimeError("branch selftest failed on this container; no training (see logs/selftest.log)")
        _log(f"vLLM ready after {_wait_vllm(server, vllm_log):.0f}s more")
        env = {**os.environ, "CUDA_VISIBLE_DEVICES": "1", "NB_LANE": LANE, "NB_GAME_DIR": f"{LANE}/game",
               "PYTHONPATH": f"/workspace:{LANE}/harness/grpo_halo", "DIST_NCCL_TIMEOUT_MINUTES": "30"}
        cmd = (f"bash /overlay/job_entry.sh torchrun --nproc_per_node=1 competition/neon_brass/modal/train_nb_env_v2.py "
               f"{shlex.quote(config)} --model_name_or_path={shlex.quote(model)} --max_steps={int(max_steps)} "
               f"--output_dir={shlex.quote(out_dir + '/train')} --rollout_server_url=http://localhost:8000 {extra}")
        _log(cmd)
        with open(f"{logs}/trainer.log", "w") as tl:
            p = subprocess.Popen(["bash", "-lc", cmd], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 text=True)
            for line in p.stdout:   # to the Modal log and the volume
                print(line, end="", flush=True)
                tl.write(line)
            rc = p.wait()
    finally:
        subprocess.run(f"cp -r {BRANCH_WORK}/service_8765.log {BRANCH_WORK}/logs {logs}/ 2>/dev/null", shell=True)
        server.terminate()
        try:
            server.wait(timeout=60)
        except subprocess.TimeoutExpired:
            server.kill()
        Path(f"{out_dir}/exit.json").write_text(json.dumps({"rc": rc, "seconds": round(time.time() - t0)}) + "\n")
        vol.commit()
    _log(f"exit {rc} after {time.time() - t0:.0f}s")
    return rc


@app.function(timeout=SMOKE_TIMEOUT_S, **KW)
def smoke(config: str, lane_tar: str, out: str, model: str = DEFAULT_MODEL, max_steps: int = 3,
          lane_sha256: str = "", data: str = DEFAULT_DATA, data_sha256: str = "",
          extra: str = "--save_steps=3 --eval_steps=3") -> int:
    return _run(config, model, out, max_steps, lane_tar, lane_sha256, data, data_sha256, extra)


@app.function(timeout=FULL_TIMEOUT_S, **KW)
def full(config: str, lane_tar: str, out: str, model: str = DEFAULT_MODEL, max_steps: int = 80,
         lane_sha256: str = "", data: str = DEFAULT_DATA, data_sha256: str = "", extra: str = "") -> int:
    return _run(config, model, out, max_steps, lane_tar, lane_sha256, data, data_sha256, extra)
