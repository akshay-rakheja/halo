"""Writes the tiny arithmetic dataset the env-GRPO smoke trains on: one prompt and a numeric answer per row.

python3 competition/neon_brass/hf_jobs/make_math_smoke.py OUT_DIR
"""

import json
import random
import sys
from pathlib import Path


def main(out_dir: str) -> None:
    rng = random.Random(0)
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    with (out / "train.jsonl").open("w") as f:
        for _ in range(256):
            a, b, c = rng.randint(12, 99), rng.randint(12, 99), rng.randint(2, 9)
            prompt = (
                f"A crate holds {a} bolts per row and {b} rows. {c} crates are shipped. "
                "How many bolts are shipped? Use the calculate tool, then reply with the number alone."
            )
            f.write(json.dumps({"prompt": prompt, "answer": str(a * b * c)}) + "\n")


if __name__ == "__main__":
    main(sys.argv[1])
