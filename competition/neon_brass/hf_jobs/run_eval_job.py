"""Inside an HF Job (see launch_eval.sh): score each model in $MODELS with halo_task/eval.py and upload the summaries
and per-reply dumps to the private dataset $RESULTS under $RUN/. A model that fails is reported and the rest still run."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

from huggingface_hub import HfApi

EVAL = Path(__file__).resolve().parent.parent / "halo_task" / "eval.py"


def main() -> int:
    run, results = os.environ["RUN"], os.environ["RESULTS"]
    seeds = os.environ.get("SEEDS", "0 1 2").split()
    out = Path("/tmp/eval_runs") / run
    out.mkdir(parents=True, exist_ok=True)
    api = HfApi()
    api.create_repo(results, repo_type="dataset", private=True, exist_ok=True)
    summaries, failed = {}, []
    for model in os.environ["MODELS"].split():
        stem = model.replace("/", "__")
        cmd = [sys.executable, str(EVAL), "--model", model, "--items", os.environ["ITEMS"], "--seeds", *seeds,
               "--out", str(out / f"{stem}.replies.jsonl")]
        print("[run_eval_job]", " ".join(cmd), flush=True)
        p = subprocess.run(cmd, stdout=subprocess.PIPE, text=True)
        if p.returncode != 0:
            failed.append(model)
            continue
        summaries[model] = json.loads(p.stdout)
        (out / f"{stem}.summary.json").write_text(p.stdout)
        print(f"[run_eval_job] {model}: agreement={summaries[model]['agreement']} mean={summaries[model]['mean']}",
              flush=True)
    (out / "summary.json").write_text(json.dumps({"summaries": summaries, "failed": failed}, indent=1) + "\n")
    api.upload_folder(folder_path=str(out), path_in_repo=run, repo_id=results, repo_type="dataset",
                      commit_message=f"eval run {run}")
    private = api.repo_info(results, repo_type="dataset").private
    print(f"[run_eval_job] uploaded to {results}/{run} (private={private}); failed={failed}", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
