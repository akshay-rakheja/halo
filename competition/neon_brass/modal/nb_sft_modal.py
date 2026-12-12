"""Neon Brass LoRA SFT on Modal, the same way the HF Jobs launcher runs it (competition/neon_brass/hf_jobs/).

The image is Halo 1.3.0's own (hopper for H100/H200). The job copies this branch's overlay over the image's /workspace
(job_entry.sh: the #411/#412 fixes E2B needs and this branch's configs), builds the dataset from train.jsonl/val.jsonl
on the Modal Volume, and runs `halo launch sft CONFIG -n NPROC`, exactly the command the HF job runs. Checkpoints go to
the Volume; the config may also push the adapter to the Hub (HF_TOKEN comes from the Modal secret nb-hf).

    # once per run: stage the overlay (git archive of HEAD) and upload the split
    bash competition/neon_brass/hf_jobs/stage_overlay.sh /tmp/nb_overlay
    modal volume put nb-runs train.jsonl /data/<split>/train.jsonl   (and val.jsonl)
    NB_OVERLAY=/tmp/nb_overlay MODAL_IMAGE_BUILDER_VERSION=2025.06 modal run --profile rhdeck \
        competition/neon_brass/modal/nb_sft_modal.py::smoke --config <yaml> --split <split> [--train-rows N --val-rows N]
    (::full for the real run)

Cost control: each function's timeout is its spending cap. 8 x H100 on Modal is $0.001192/s per GPU ($34.33/h for 8);
smoke: 15 min, at most ~$8.6. full: 55 min, at most $31.47. The run is sized from the smoke (~3.1 s per 32-row step on
the H200s Modal served, ~4 min of start-up and evals) to end well inside it; a timeout still keeps every checkpoint
already written (Volume background commits). Budget for the DAgger retrain on workspace rhdeck: $40 in all; $4.56 was
spent by the smoke, so the full run's cap plus merge/GGUF (CPU, under $1) stays inside it.
"""
from __future__ import annotations

import os
import shlex
import subprocess

import modal

HALO_IMAGE = "public.ecr.aws/whitecircle/halo:hopper-1.3.0"   # H100/H200 (human-docs/modal.md)
GPU = "H100:8"
NPROC = 8
SMOKE_TIMEOUT_S = 15 * 60
FULL_TIMEOUT_S = 55 * 60          # $31.47 at most (docstring)

overlay = os.environ.get("NB_OVERLAY", "")
image = (
    modal.Image.from_registry(HALO_IMAGE)
    .entrypoint([])
    .env({
        "PYTHONPATH": "/workspace",
        "CUDA_DEVICE_MAX_CONNECTIONS": "1",
        "PYTORCH_CUDA_ALLOC_CONF": "expandable_segments:True",
        "HF_HOME": "/tmp/hf",                 # container disk, as on HF Jobs
        "HF_DATASETS_CACHE": "/tmp/hf/datasets",
        "HALO_IN_CONTAINER": "1",
    })
)
if overlay:
    image = image.add_local_dir(overlay, "/overlay")

app = modal.App("nb-sft", image=image)
vol = modal.Volume.from_name("nb-runs", version=2)
KW = dict(gpu=GPU, volumes={"/mnt/nb": vol}, secrets=[modal.Secret.from_name("nb-hf")])


def _run(config: str, split: str, train_rows: int, val_rows: int) -> int:
    take = lambda n: "cat" if n == 0 else f"head -n {int(n)}"   # noqa: E731
    data = f"/mnt/nb/data/{shlex.quote(split)}"
    cmd = (
        f"mkdir -p /tmp/nb && {take(train_rows)} {data}/train.jsonl > /tmp/nb/train.jsonl"
        f" && {take(val_rows)} {data}/val.jsonl > /tmp/nb/val.jsonl && wc -l /tmp/nb/*.jsonl && sha256sum /tmp/nb/*.jsonl"
        " && python3 -c \"import datasets; datasets.load_dataset('json', data_files={'train': '/tmp/nb/train.jsonl',"
        " 'test': '/tmp/nb/val.jsonl'}).save_to_disk('/tmp/nb/ds')\""
        f" && bash /overlay/job_entry.sh halo launch sft {shlex.quote(config)} -n {NPROC}"
    )
    rc = subprocess.call(["bash", "-lc", cmd])
    vol.commit()
    print(f"[nb_sft_modal] exit {rc}", flush=True)
    return rc


@app.function(timeout=SMOKE_TIMEOUT_S, **KW)
def smoke(config: str, split: str, train_rows: int = 960, val_rows: int = 64) -> int:
    return _run(config, split, train_rows, val_rows)


@app.function(timeout=FULL_TIMEOUT_S, **KW)
def full(config: str, split: str, train_rows: int = 0, val_rows: int = 0) -> int:
    return _run(config, split, train_rows, val_rows)
