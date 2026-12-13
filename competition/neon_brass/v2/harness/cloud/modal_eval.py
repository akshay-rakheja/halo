"""The decision eval (harness/halo_task/eval.py, the judged eval_command) on Modal GPUs: one container per model, all
models in parallel, every reply and score kept on the nb-runs Volume.

    MODAL_IMAGE_BUILDER_VERSION=2025.06 uvx modal run --profile rhdeck harness/cloud/modal_eval.py \
        --items /mnt/nb/eval_v2/eval.jsonl --models google/gemma-4-E2B-it,/mnt/nb/merged/<name> --tag <tag> \
        [--seeds 0,1,2] [--limit N] [--gpu L40S]

- Image: the public Halo image (public.ecr.aws/whitecircle/halo:hopper-1.3.0, the one the judges run), plus this
  checkout's harness/halo_task as /nb/halo_task, with validate_sft.py, common.py and tool_schema.py beside it (as in
  competition/neon_brass/). Nothing is installed: eval.py needs stdlib, torch, transformers and huggingface_hub,
  which the image has.
- --models: HF ids (a private repo is read with HF_TOKEN from the Modal secret nb-hf) or Volume paths (/mnt/nb/...).
- --items: a Volume path, or hf://<dataset repo>:<file> as in the judged command.
- Each model writes /mnt/nb/evals/<tag>/<model stem>.json (eval.py's printed JSON) and .replies.jsonl (--out: every
  reply and its score), and the local entrypoint saves the JSON to traces/decision_eval/<tag>/.
- The function timeout caps each container's cost (L40S about $1.95/h).
"""
from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

import modal

HERE = Path(__file__).resolve().parent
TASK = HERE.parent / "halo_task"
TIMEOUT_S = 75 * 60

# halo_task/ plus the modules beside it that it imports (items.py reads validate_sft.BANNED_RULES, which imports
# common and tool_schema), laid out as in the Halo submission copy (competition/neon_brass/).
SIBLINGS = ("validate_sft.py", "common.py", "tool_schema.py", "eval_split.json")
image = (modal.Image.from_registry("public.ecr.aws/whitecircle/halo:hopper-1.3.0").entrypoint([])
         .env({"HF_HOME": "/tmp/hf", "PYTHONUNBUFFERED": "1"})
         .add_local_dir(TASK, "/nb/halo_task", ignore=["__pycache__", "*.pyc"]))
for _f in SIBLINGS:
    if (HERE.parent / _f).is_file():
        image = image.add_local_file(HERE.parent / _f, f"/nb/{_f}")
app = modal.App("nb-decision-eval")
vol = modal.Volume.from_name("nb-runs", version=2)


def stem(model: str) -> str:
    return re.sub(r"[^A-Za-z0-9._-]+", "_", model.rstrip("/").split("/")[-1])


def _run(model: str, items: str, seeds: list[str], tag: str, extra: list[str]) -> dict:
    out_dir = Path("/mnt/nb/evals") / tag
    out_dir.mkdir(parents=True, exist_ok=True)
    name = stem(model)
    cmd = ["python3", "/nb/halo_task/eval.py", "--model", model, "--items", items, "--seeds", *seeds,
           "--out", str(out_dir / f"{name}.replies.jsonl"), *extra]
    print("+", " ".join(cmd), flush=True)
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    (out_dir / f"{name}.stderr.log").write_text(p.stderr)
    result = None
    try:
        out = p.stdout
        result = json.loads(out[out.index("{"):]) if "{" in out else None   # eval.py prints one indented object
    except json.JSONDecodeError:
        pass
    if result is not None:
        (out_dir / f"{name}.json").write_text(json.dumps(result, indent=2) + "\n")
    vol.commit()
    return {"model": model, "name": name, "rc": p.returncode, "result": result,
            "stdout_tail": p.stdout[-4000:], "stderr_tail": p.stderr[-6000:]}


KW = dict(image=image, timeout=TIMEOUT_S, volumes={"/mnt/nb": vol}, secrets=[modal.Secret.from_name("nb-hf")],
          single_use_containers=True)


@app.function(gpu="L40S", **KW)
def eval_l40s(model: str, items: str, seeds: list[str], tag: str, extra: list[str]) -> dict:
    return _run(model, items, seeds, tag, extra)


@app.function(gpu="L4", **KW)
def eval_l4(model: str, items: str, seeds: list[str], tag: str, extra: list[str]) -> dict:
    return _run(model, items, seeds, tag, extra)


@app.function(gpu="H100", **KW)
def eval_h100(model: str, items: str, seeds: list[str], tag: str, extra: list[str]) -> dict:
    return _run(model, items, seeds, tag, extra)


@app.local_entrypoint()
def main(items: str, models: str, tag: str, seeds: str = "0,1,2", limit: int = 0, gpu: str = "L40S",
         max_new_tokens: int = 0, batch_size: int = 0):
    fn = {"L40S": eval_l40s, "L4": eval_l4, "H100": eval_h100}[gpu]
    seed_list = [s for s in seeds.split(",") if s]
    extra = (["--limit", str(limit)] if limit else []) + \
            (["--max-new-tokens", str(max_new_tokens)] if max_new_tokens else []) + \
            (["--batch-size", str(batch_size)] if batch_size else [])
    model_list = [m for m in models.split(",") if m]
    if len({stem(m) for m in model_list}) != len(model_list):
        raise SystemExit("two models share an output name")
    local = Path("traces/decision_eval") / tag
    local.mkdir(parents=True, exist_ok=True)
    for r in fn.starmap([(m, items, seed_list, tag, extra) for m in model_list]):
        print(f"== {r['model']} rc={r['rc']}")
        if r["result"] is None:
            print(r["stdout_tail"])
            print(r["stderr_tail"])
            continue
        (local / f"{r['name']}.json").write_text(json.dumps(r["result"], indent=2) + "\n")
        print(json.dumps({k: r["result"].get(k) for k in ("ruleset", "items", "agreement", "mean") if k in r["result"]}))
