"""Job step: download a LoRA adapter, merge it into its base with Halo's merge_peft_adapters.py, push the full weights
to a private repo. Runs in the Halo image from /workspace; ADAPTER and OUT are Hub ids, HF_TOKEN a job secret.

python competition/neon_brass/hf_jobs/merge_and_push.py
"""

import os
import subprocess
import sys

from huggingface_hub import HfApi, snapshot_download


def main() -> int:
    adapter, out = os.environ["ADAPTER"], os.environ["OUT"]
    local = snapshot_download(adapter, local_dir="/tmp/adapter", ignore_patterns=["log/*", "*.bin", "README.md"])
    subprocess.run(
        [sys.executable, "scripts/after_training/merge_peft_adapters.py", "--adapter_dir", local,
         "--output_dir", "/tmp/merged", "--dtype", "bfloat16"],
        check=True,
    )
    for name in sorted(os.listdir("/tmp/merged")):
        print(f"  {name} {os.path.getsize(os.path.join('/tmp/merged', name))}")
    api = HfApi()
    api.create_repo(out, private=True, exist_ok=True)
    api.upload_folder(folder_path="/tmp/merged", repo_id=out, commit_message=f"Merge {adapter} into its base")
    print(f"pushed {out}, private: {api.model_info(out).private}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
