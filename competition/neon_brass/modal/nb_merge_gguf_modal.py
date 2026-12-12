"""Merge a Neon Brass LoRA adapter and convert it to GGUF on Modal CPUs, keeping everything on the Volume (no Hub repo,
so no Hub storage). The same steps as hf_jobs/merge_and_push.py and hf_jobs/gguf_from_merged.sh:

- merge: Halo 1.3.0 image + this branch's overlay, scripts/after_training/merge_peft_adapters.py --dtype bfloat16.
  The adapter's base comes from its adapter_config.json (a private Hub repo is read with HF_TOKEN from secret nb-hf).
- gguf: llama.cpp at LLAMA_TAG (the build the game's llama-server runs), convert_hf_to_gguf.py --outtype bf16, then
  llama-quantize Q4_0 (what the game plays) and Q8_0.

    NB_OVERLAY=/tmp/nb_overlay MODAL_IMAGE_BUILDER_VERSION=2025.06 modal run --profile rhdeck \
        competition/neon_brass/modal/nb_merge_gguf_modal.py --adapter /mnt/nb/outputs/<run> --name <stem>
    modal volume get nb-runs /gguf/<stem>_q4_0.gguf .

Each function's timeout caps its cost (CPU and memory only: ~$0.40/h at 8 cores and 32 GiB).
"""
from __future__ import annotations

import os
import subprocess

import modal

LLAMA_TAG = "b12359"
overlay = os.environ.get("NB_OVERLAY", "")

halo_image = modal.Image.from_registry("public.ecr.aws/whitecircle/halo:hopper-1.3.0").entrypoint([]).env(
    {"PYTHONPATH": "/workspace", "HF_HOME": "/tmp/hf", "HALO_IN_CONTAINER": "1"})
if overlay:
    halo_image = halo_image.add_local_dir(overlay, "/overlay")

llama_image = (
    modal.Image.from_registry("python:3.12")
    .run_commands(
        f"git clone -q --depth 1 --branch {LLAMA_TAG} https://github.com/ggml-org/llama.cpp /llama",
        "cd /llama && pip install -q --extra-index-url https://download.pytorch.org/whl/cpu"
        " -r requirements/requirements-convert_hf_to_gguf.txt cmake",
        "pip install -q -U transformers",   # the pinned one predates Gemma 4 (gguf_from_merged.sh)
        "cd /llama && cmake -B build -DLLAMA_CURL=OFF -DGGML_NATIVE=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_SERVER=OFF"
        " && cmake --build build --target llama-quantize -j 8",
    )
)

app = modal.App("nb-merge-gguf")
vol = modal.Volume.from_name("nb-runs", version=2)


@app.function(image=halo_image, cpu=8, memory=32768, timeout=40 * 60, volumes={"/mnt/nb": vol},
              secrets=[modal.Secret.from_name("nb-hf")])
def merge(adapter: str, out: str) -> int:
    cmd = ("bash /overlay/job_entry.sh python3 scripts/after_training/merge_peft_adapters.py"
           f" --adapter_dir {adapter} --output_dir {out} --dtype bfloat16 && ls -la {out}")
    rc = subprocess.call(["bash", "-lc", cmd])
    vol.commit()
    return rc


@app.function(image=llama_image, cpu=8, memory=32768, timeout=60 * 60, volumes={"/mnt/nb": vol})
def gguf(merged: str, name: str) -> int:
    cmd = (f"set -euo pipefail; cd /llama && python3 convert_hf_to_gguf.py {merged} --outtype bf16 --outfile /tmp/bf16.gguf"
           " && mkdir -p /mnt/nb/gguf"
           f" && ./build/bin/llama-quantize /tmp/bf16.gguf /mnt/nb/gguf/{name}_q4_0.gguf Q4_0 2>&1 | tail -3"
           f" && ./build/bin/llama-quantize /tmp/bf16.gguf /mnt/nb/gguf/{name}_q8_0.gguf Q8_0 2>&1 | tail -3"
           f" && sha256sum /mnt/nb/gguf/{name}_q4_0.gguf /mnt/nb/gguf/{name}_q8_0.gguf && ls -la /mnt/nb/gguf")
    rc = subprocess.call(["bash", "-c", cmd])
    vol.commit()
    return rc


@app.local_entrypoint()
def main(adapter: str, name: str) -> None:
    merged = f"/mnt/nb/merged/{name}"
    if merge.remote(adapter, merged) != 0:
        raise SystemExit("merge failed")
    if gguf.remote(merged, name) != 0:
        raise SystemExit("gguf failed")
