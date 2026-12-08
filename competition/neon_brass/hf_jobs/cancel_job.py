"""Cancel this account's running HF Jobs with the given name (the vLLM server job once its trainer is done).
Best effort: an older huggingface_hub without the jobs API, or no match, prints and exits 0.

python competition/neon_brass/hf_jobs/cancel_job.py NAME
"""

import sys

from huggingface_hub import HfApi


def main(name: str) -> int:
    try:
        api = HfApi()
        jobs = [j for j in api.list_jobs() if (j.labels or {}).get("name") == name and j.status.stage == "RUNNING"]
        for job in jobs:
            api.cancel_job(job_id=job.id)
            print(f"[cancel_job] cancelled {name} ({job.id})")
        if not jobs:
            print(f"[cancel_job] no running job named {name}")
    except Exception as exc:  # cleanup must not change the trainer's exit code
        print(f"[cancel_job] could not cancel {name}: {type(exc).__name__}: {exc}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1]))
