#!/usr/bin/env bash
# Converts merged full weights on the Hub to GGUF (Q4_0, what the game's llama-server plays, plus Q8_0) on an HF Jobs
# CPU machine and uploads both to a PRIVATE model repo. llama.cpp is cloned at LLAMA_TAG (default: the build the game's
# local llama-server runs) so the files load there; llama-quantize is built from that checkout (the llama.cpp images
# run their own entrypoint, so a shell command cannot be passed to them). HF_TOKEN must be exported (never echoed).
# MERGED and OUT are Hub ids; NAME is the file stem. DRY_RUN=1 prints the job.
#   MERGED=akshayrakheja/neon-brass-gemma4-e2b-sft-v1-merged OUT=akshayrakheja/neon-brass-gemma4-e2b-sft-v1-gguf \
#     NAME=neon-brass-e2b-sft-v1 bash competition/neon_brass/hf_jobs/gguf_from_merged.sh
set -euo pipefail
: "${HF_TOKEN:?export HF_TOKEN first}"
: "${MERGED:?}"; : "${OUT:?}"; : "${NAME:?}"
LLAMA_TAG="${LLAMA_TAG:-b12359}"
mode=--detach
[ "${DRY_RUN:-0}" = 1 ] && mode=--dry-run
hf jobs run "$mode" --name "nb-gguf-$NAME" --flavor cpu-upgrade --timeout 90m --secrets HF_TOKEN \
    -e MERGED="$MERGED" -e OUT="$OUT" -e NAME="$NAME" -e LLAMA_TAG="$LLAMA_TAG" \
    python:3.12 -- \
    bash -c 'set -euo pipefail
        git clone -q --depth 1 --branch "$LLAMA_TAG" https://github.com/ggml-org/llama.cpp /llama
        cd /llama
        pip install -q --extra-index-url https://download.pytorch.org/whl/cpu -r requirements/requirements-convert_hf_to_gguf.txt \
            "huggingface_hub>=0.30" cmake
        pip install -q -U transformers   # the pinned one predates Gemma 4 (its tokenizer config lists extra special tokens)
        python3 -c "import transformers, gguf; print(\"transformers\", transformers.__version__)"
        (cmake -B build -DLLAMA_CURL=OFF -DGGML_NATIVE=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_SERVER=OFF >/dev/null \
            && cmake --build build --target llama-quantize -j "$(nproc)" >/dev/null && echo "built quantize") &
        build=$!
        python3 - <<PY
import os
from huggingface_hub import snapshot_download
snapshot_download(os.environ["MERGED"], local_dir="/tmp/m", allow_patterns=["*.json","*.safetensors","*.model","*.jinja","tokenizer*"])
PY
        python3 convert_hf_to_gguf.py /tmp/m --outtype bf16 --outfile /tmp/bf16.gguf
        wait "$build"
        rm -rf /tmp/m
        ./build/bin/llama-quantize /tmp/bf16.gguf "/tmp/${NAME}_q4_0.gguf" Q4_0 2>&1 | tail -3
        ./build/bin/llama-quantize /tmp/bf16.gguf "/tmp/${NAME}_q8_0.gguf" Q8_0 2>&1 | tail -3
        ls -la /tmp/*.gguf
        python3 - <<PY
import os
from huggingface_hub import HfApi
api = HfApi(); out = os.environ["OUT"]; n = os.environ["NAME"]
api.create_repo(out, private=True, exist_ok=True)
for q in ("q4_0", "q8_0"):
    api.upload_file(path_or_fileobj=f"/tmp/{n}_{q}.gguf", path_in_repo=f"{n}_{q}.gguf", repo_id=out)
print("pushed", out, "private" if api.repo_info(out).private else "PUBLIC?!")
PY'
