"""LLM games on Modal GPUs (#50): a run_batch.py batch split by seed into shards, each shard in its own container with
Godot 4.7.2 (the pinned official Linux build, as harness/cloud/job_entry.py) and llama.cpp's llama-server at b12359
(the build this Mac runs) with CUDA. Every llama-server of the batch starts in the container on port + 10000 and,
with --latency mac, sits behind harness/cloud/latency_proxy.py on the batch's own port, so a decision costs the game
time it costs on the Mac the in-game evals run on; --latency real charges the GPU's own time. The rest of the batch is
unchanged (seats, servers, one game per server at a time), so a shard plays exactly as run_batch would locally.

    # code: git archive of HEAD (must be clean) ; GGUF: a file on volume nb-runs under /gguf
    uvx modal run --profile rhdeck harness/cloud/modal_games.py --batch harness/batches/X.json \
        --gguf neon-brass-e2b-sft-v2d_q4_0.gguf [--latency mac|real] [--run-id ID] [--seeds a,b] [--gpu L4|L40S|H100]
    # traces land on the volume under /games/<run_id>/<seed>/<batch_id>/; fetch and merge them:
    python3 harness/cloud/collect_games.py <run_id> --batch harness/batches/X.json --out traces/<name>

Cost (rhdeck, Modal list prices): an L4 container ($0.80/h GPU + 8 cores + 32 GiB) runs ~$1.45/h; a seed shard
(2 pairings x 2 faction orders = 4 games, two at a time) takes ~15 min at Mac latency. The function timeout caps it.
--gpu picks the shard GPU (default L4): L40S runs the same image through with_options; H100 uses its own image,
with llama-server built for CUDA arch 90 instead of 89 (same llama.cpp tag and flags otherwise).
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path

import modal

LLAMA_TAG = "b12359"
GODOT_ZIP = "Godot_v4.7.2-stable_linux.x86_64.zip"
GODOT_SHA512 = ("9aa00f7a605200940bce3027a567b782f49bd8e940dd06ae9e987bd65aee1b14"
                "67edd56ed84fcdcbdd44354bf613bdbb4e5d2913e925850368e150c59ed54c65")
GODOT_BUILD = "4.7.2.stable.official.ed1daf0bf"
PORT_SHIFT = 10000
SHARD_TIMEOUT_S = 50 * 60
CODE = os.environ.get("NB_CODE", "")          # extracted `git archive HEAD game harness` (see main)
CODE_SHA = os.environ.get("NB_GIT_SHA", "")

def _image(cuda_arch: str) -> modal.Image:
    """The shard image; llama-server built for one CUDA arch (89: Ada, L4/L40S; 90: Hopper, H100)."""
    return (
    modal.Image.from_registry("nvidia/cuda:12.8.1-devel-ubuntu24.04", add_python="3.12")
    .apt_install("git", "cmake", "build-essential", "curl", "unzip", "ca-certificates", "libgomp1")
    .run_commands(
        f"git clone -q --depth 1 --branch {LLAMA_TAG} https://github.com/ggml-org/llama.cpp /llama",
        # LLAMA_BUILD_NUMBER: a shallow clone counts 1 commit, and the server's prebuilt UI assets are fetched by build
        # number (b1 does not exist); 12359 also makes --version read as the Mac's build
        f"cd /llama && cmake -B build -DLLAMA_BUILD_NUMBER={LLAMA_TAG[1:]} -DGGML_NATIVE=OFF -DGGML_CUDA=ON"
        f" -DCMAKE_CUDA_ARCHITECTURES={cuda_arch} -DLLAMA_CURL=OFF"
        " -DLLAMA_BUILD_TESTS=OFF -DCMAKE_EXE_LINKER_FLAGS=-Wl,--allow-shlib-undefined"
        " && cmake --build build --target llama-server -j 16 && cp build/bin/llama-server /usr/local/bin/",
        # shared ggml/llama libraries when the build makes them (BUILD_SHARED_LIBS); the binary must exist either way
        "cd /llama/build/bin && (ls *.so* >/dev/null 2>&1 && cp -P *.so* /usr/local/lib/ || true) && ldconfig"
        " && test -x /usr/local/bin/llama-server",
        f"curl -sSL -o /tmp/{GODOT_ZIP} https://github.com/godotengine/godot/releases/download/4.7.2-stable/{GODOT_ZIP}"
        f" && echo '{GODOT_SHA512}  /tmp/{GODOT_ZIP}' | sha512sum -c -"
        f" && unzip -q /tmp/{GODOT_ZIP} -d /opt/godot && ln -s /opt/godot/Godot_v4.7.2-stable_linux.x86_64 /usr/local/bin/godot"
        f" && rm /tmp/{GODOT_ZIP}",
    )
    .pip_install("huggingface_hub")
    .env({"NB_MODELS_LOCAL": "/mnt/nb/gguf", "GODOT": "/usr/local/bin/godot", "NB_GIT_SHA": CODE_SHA})
    )


image = _image("89")          # L4 (the default) and L40S, through play_shard.with_options
image_h100 = _image("90")     # H100: its own build, so the Ada image (and every run made with it) is unchanged
if CODE:
    image = image.add_local_dir(CODE, "/work/src")
    image_h100 = image_h100.add_local_dir(CODE, "/work/src")

app = modal.App("nb-games", image=image)
vol = modal.Volume.from_name("nb-runs", version=2)


def shard_batch(batch: dict, seed: int, gguf: str, latency: str) -> dict:
    """The batch for one seed: same pairings, servers and settings, servers moved to port + PORT_SHIFT when proxied."""
    b = json.loads(json.dumps(batch))
    b["seeds"] = [int(seed)]
    b.pop("_doc", None)
    for sp in b.get("llama_servers", []):
        sp["gguf"] = f"local:{gguf}"
        sp["args"] = [str(x) for x in sp.get("args", [])] + ["-ngl", "99"]
        sp["bin"] = "/usr/local/bin/llama-server"
        if latency == "mac":
            sp["port"] = int(sp["port"]) + PORT_SHIFT
    b["modal"] = {"seed_shard": int(seed), "gguf": gguf, "latency": latency, "git_sha": CODE_SHA}
    return b


# single_use_containers: one shard per container. A reused container (Modal sends queued inputs to warm ones, e.g. under
# the workspace GPU cap) still has the last shard's /tmp/src, proxy sockets and processes; that failed 3 of 5 shards.
SHARD_KW = dict(cpu=8, memory=32768, timeout=SHARD_TIMEOUT_S, volumes={"/mnt/nb": vol}, single_use_containers=True)
GPUS = ("L4", "L40S", "H100")


@app.function(gpu="L4", **SHARD_KW)
def play_shard(batch: dict, seed: int, gguf: str, latency: str, run_id: str) -> dict:
    return _play_shard(batch, seed, gguf, latency, run_id)


@app.function(gpu="H100", image=image_h100, **SHARD_KW)
def play_shard_h100(batch: dict, seed: int, gguf: str, latency: str, run_id: str) -> dict:
    return _play_shard(batch, seed, gguf, latency, run_id)


def _play_shard(batch: dict, seed: int, gguf: str, latency: str, run_id: str) -> dict:
    import shutil
    t0 = time.time()
    shutil.rmtree("/tmp/src", ignore_errors=True)
    shutil.copytree("/work/src", "/tmp/src")      # writable copy: `godot --import` writes game/.godot
    sys.path.insert(0, "/tmp/src/harness/cloud")
    b = shard_batch(batch, seed, gguf, latency)
    out = Path(f"/mnt/nb/games/{run_id}/{seed}")
    out.mkdir(parents=True, exist_ok=True)
    (out / "shard_batch.json").write_text(json.dumps(b, indent=1))
    ver = subprocess.run(["godot", "--version"], capture_output=True, text=True).stdout.strip()
    if ver != GODOT_BUILD:
        raise RuntimeError(f"godot --version {ver!r}, want {GODOT_BUILD}")
    proxies = []
    if latency == "mac":
        import latency_proxy
        import threading
        for sp in b.get("llama_servers", []):
            up = int(sp["port"])
            srv = latency_proxy.serve(up - PORT_SHIFT, up, "mac_2srv_v2d", str(out / f"proxy_{up - PORT_SHIFT}.jsonl"))
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            proxies.append(srv)
    gpu = subprocess.run(["nvidia-smi", "--query-gpu=name,memory.total", "--format=csv,noheader"],
                         capture_output=True, text=True).stdout.strip()
    with open(out / "run_batch.log", "w") as log:
        rc = subprocess.call([sys.executable, "/tmp/src/harness/run_batch.py", str(out / "shard_batch.json"),
                              "--out", str(out)], cwd="/tmp/src", stdout=log, stderr=subprocess.STDOUT)
    for srv in proxies:
        srv.shutdown()
        srv.server_close()
    late = total = 0
    for p in out.glob("proxy_*.jsonl"):
        for line in open(p):
            r = json.loads(line)
            total += 1
            late += bool(r.get("late"))
    res = {"seed": seed, "rc": rc, "gpu": gpu, "godot": ver, "git_sha": CODE_SHA, "latency": latency,
           "proxied_calls": total, "late_calls": late, "wall_s": round(time.time() - t0, 1)}
    (out / "shard_done.json").write_text(json.dumps(res, indent=1))
    vol.commit()
    return res


@app.function(cpu=2, memory=8192, timeout=30 * 60, volumes={"/mnt/nb": vol}, secrets=[modal.Secret.from_name("nb-hf")])
def fetch_gguf_remote(repo: str, filename: str) -> dict:
    """Download a GGUF from a (private) Hub repo onto the volume's /gguf (HF_TOKEN from secret nb-hf)."""
    import hashlib
    from huggingface_hub import hf_hub_download
    p = Path(hf_hub_download(repo, filename, local_dir="/mnt/nb/gguf"))
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 24), b""):
            h.update(chunk)
    vol.commit()
    return {"path": str(p), "bytes": p.stat().st_size, "sha256": h.hexdigest()}


@app.local_entrypoint()
def fetch_gguf(repo: str, filename: str) -> None:
    print(json.dumps(fetch_gguf_remote.remote(repo, filename)))


@app.local_entrypoint()
def main(batch: str, gguf: str, latency: str = "mac", run_id: str = "", seeds: str = "", gpu: str = "L4") -> None:
    if not CODE or not CODE_SHA:
        raise SystemExit("set NB_CODE (extracted git archive of HEAD) and NB_GIT_SHA; see the docstring")
    if latency not in ("mac", "real"):
        raise SystemExit("--latency mac|real")
    if gpu not in GPUS:
        raise SystemExit(f"--gpu {'|'.join(GPUS)}")
    fn = {"L4": play_shard, "L40S": play_shard.with_options(gpu="L40S"), "H100": play_shard_h100}[gpu]
    bt = json.loads(Path(batch).read_text())
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    import run_batch
    all_seeds = sorted({int(s) for s in run_batch.split_seeds(bt, run_batch.expand_seeds(bt.get("seeds", [1])))})
    pick = {int(x) for x in seeds.split(",") if x.strip()}   # --seeds a,b: rerun only these shards of the run
    if pick - set(all_seeds):
        raise SystemExit(f"--seeds {sorted(pick - set(all_seeds))} not in the batch")
    seeds = [s for s in all_seeds if not pick or s in pick]
    rid = run_id or f"{bt['batch_id']}-{latency}-{gpu}-{time.strftime('%m%d-%H%M')}"
    print(f"run {rid}: {len(seeds)} seed shards of batch {bt['batch_id']} ({gguf}, latency {latency}, gpu {gpu},"
          f" code {CODE_SHA[:10]})")
    results = list(fn.starmap([(bt, s, gguf, latency, rid) for s in seeds], return_exceptions=True))
    ok = [r for r in results if isinstance(r, dict) and r.get("rc") == 0]
    for r in results:
        print(json.dumps(r) if isinstance(r, dict) else f"shard error: {r!r}")
    print(f"run {rid}: {len(ok)}/{len(seeds)} shards ok; collect with: python3 harness/cloud/collect_games.py {rid}"
          f" --batch {batch} --out traces/<name>")
