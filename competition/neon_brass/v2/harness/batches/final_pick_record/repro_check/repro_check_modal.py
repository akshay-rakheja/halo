"""Token-less reproduce check: the judged commands from a clean export of halo-private `work`, in Halo 1.3.0's image,
on one H100 each, with NO Modal secret attached (so no HF token anywhere)."""
import json
import os
import pathlib
import subprocess
import time

import modal

HERE = pathlib.Path(__file__).parent
image = (modal.Image.from_registry("public.ecr.aws/whitecircle/halo:hopper-1.3.0").entrypoint([])
         .add_local_file(HERE / "work.tar", "/repro/work.tar"))
app = modal.App("nb-repro-check")
ITEMS = "hf://akshayrakheja/neon-brass-decision-eval:eval_v2.jsonl"


@app.function(image=image, gpu="H100", timeout=45 * 60)
def run(model: str) -> dict:
    for k in ("HF_TOKEN", "HUGGING_FACE_HUB_TOKEN", "HUGGINGFACE_HUB_TOKEN"):
        os.environ.pop(k, None)
    from huggingface_hub import get_token
    tok = get_token()
    subprocess.run("rm -rf /tmp/co && mkdir -p /tmp/co && tar -xf /repro/work.tar -C /tmp/co", shell=True, check=True)
    cmd = f"python3 competition/neon_brass/halo_task/eval.py --model {model} --items {ITEMS} --seeds 0 1 2"
    t0 = time.time()
    p = subprocess.run(cmd, shell=True, cwd="/tmp/co", capture_output=True, text=True)
    return {"model": model, "command": cmd, "hf_token_present": tok is not None, "rc": p.returncode,
            "seconds": round(time.time() - t0), "stdout": p.stdout[-6000:], "stderr_tail": p.stderr[-2500:]}


@app.local_entrypoint()
def main():
    out = list(run.map(["google/gemma-4-E2B-it", "akshayrakheja/neon-brass-gemma4-e2b-sft-v2g-c610-merged"]))
    (HERE / "repro_results.json").write_text(json.dumps(out, indent=1))
    for r in out:
        print(json.dumps({k: r[k] for k in ("model", "hf_token_present", "rc", "seconds")}))
        print(r["stdout"][-800:])
