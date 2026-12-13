"""Push files from Modal volume nb-runs to a PRIVATE Hugging Face model or dataset repo, from a Modal CPU container (the
merged weights are ~10 GB; nothing passes through the Mac). HF_TOKEN comes from Modal secret nb-hf.

Safety: the repo is created private; if it already exists and is public the push is refused before any upload. After
the upload every pushed file is checked against the volume copy: size for all files, and the LFS sha256 for LFS files
(sha256 of the bytes for the rest, by download). The report (JSON) lists each file's sha256.

    MODAL_IMAGE_BUILDER_VERSION=2025.06 uvx modal run --profile rhdeck harness/cloud/modal_hf_push.py \
        --repo akshayrakheja/<name> --src /mnt/nb/merged/<dir> [--files a,b,...] [--ignore 'README.md,*.pt'] \
        [--card /local/path/README.md] [--message '...'] [--repo-type dataset] [--dest v2g]
--dest puts the files under that folder of the repo (a split folder of a dataset repo); the card is always the repo's
root README.md.
"""
from __future__ import annotations

import fnmatch
import hashlib
import json
import os
from pathlib import Path

import modal

image = modal.Image.debian_slim(python_version="3.12").pip_install("huggingface_hub>=0.30")
app = modal.App("nb-hf-push", image=image)
vol = modal.Volume.from_name("nb-runs", version=2)


def _sha256(p: Path) -> str:
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 24), b""):
            h.update(chunk)
    return h.hexdigest()


@app.function(cpu=4, memory=8192, timeout=90 * 60, volumes={"/mnt/nb": vol}, secrets=[modal.Secret.from_name("nb-hf")])
def push(repo: str, src: str, files: list[str], ignore: list[str], card: str, message: str, repo_type: str = "model",
         dest: str = "") -> dict:
    from huggingface_hub import HfApi, hf_hub_download
    from huggingface_hub.utils import RepositoryNotFoundError

    if repo_type not in ("model", "dataset"):
        raise SystemExit(f"repo_type {repo_type!r}: model or dataset")
    dest = dest.strip("/")
    api = HfApi(token=os.environ["HF_TOKEN"])
    try:
        info = api.repo_info(repo, repo_type=repo_type)
        if not info.private:
            raise SystemExit(f"{repo} exists and is PUBLIC: refusing to push")
        existed = True
    except RepositoryNotFoundError:
        api.create_repo(repo, repo_type=repo_type, private=True)
        existed = False
    if not api.repo_info(repo, repo_type=repo_type).private:
        raise SystemExit(f"{repo} is not private after create: refusing to push")

    root = Path(src)
    if files:
        local = [root / f for f in files]
    else:
        local = [p for p in sorted(root.rglob("*")) if p.is_file()]
    rel = [str(p.relative_to(root)) for p in local]
    keep = [(p, r) for p, r in zip(local, rel) if not any(fnmatch.fnmatch(r, g) for g in ignore)]
    missing = [r for p, r in keep if not p.is_file()]
    if missing:
        raise SystemExit(f"missing on the volume: {missing}")
    want = {(f"{dest}/{r}" if dest else r): (p.stat().st_size, _sha256(p)) for p, r in keep}
    if card:
        want["README.md"] = (len(card.encode()), hashlib.sha256(card.encode()).hexdigest())

    api.upload_folder(repo_id=repo, repo_type=repo_type, folder_path=str(root), path_in_repo=dest or None,
                      allow_patterns=[r for _, r in keep],
                      commit_message=message or f"upload {len(keep)} files from {src}")
    if card:
        api.upload_file(path_or_fileobj=card.encode(), path_in_repo="README.md", repo_id=repo, repo_type=repo_type,
                        commit_message="card")

    got = {s.rfilename: s for s in api.repo_info(repo, repo_type=repo_type, files_metadata=True).siblings}
    bad = []
    for r, (size, sha) in want.items():
        s = got.get(r)
        if s is None:
            bad.append((r, "absent")); continue
        if s.size != size:
            bad.append((r, f"size {s.size} != {size}")); continue
        if s.lfs is not None:
            remote = s.lfs.sha256
        else:
            remote = _sha256(Path(hf_hub_download(repo, r, repo_type=repo_type, token=os.environ["HF_TOKEN"],
                                                  local_dir="/tmp/check")))
        if remote != sha:
            bad.append((r, f"sha256 {remote} != {sha}"))
    final = api.repo_info(repo, repo_type=repo_type)
    return {"repo": repo, "repo_type": repo_type, "dest": dest, "private": final.private, "existed": existed,
            "sha": final.sha, "src": src,
            "files": {r: {"size": v[0], "sha256": v[1]} for r, v in sorted(want.items())}, "mismatches": bad}


@app.local_entrypoint()
def main(repo: str, src: str, files: str = "", ignore: str = "", card: str = "", message: str = "",
         repo_type: str = "model", dest: str = "") -> None:
    text = Path(card).read_text() if card else ""
    rep = push.remote(repo, src, [f for f in files.split(",") if f], [g for g in ignore.split(",") if g], text, message,
                      repo_type, dest)
    print(json.dumps(rep, indent=1))
    if rep["mismatches"] or not rep["private"]:
        raise SystemExit("PUSH CHECK FAILED")
