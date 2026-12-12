"""Shared helpers for the Neon Brass harness (stdlib only)."""
from __future__ import annotations

import gzip
import json
import os
import shutil
import subprocess
from pathlib import Path
from typing import Iterable, Iterator

REPO_ROOT = Path(__file__).resolve().parent.parent
GAME_DIR = REPO_ROOT / "game"
if not GAME_DIR.is_dir() and (Path(__file__).resolve().parent / "game").is_dir():
    GAME_DIR = Path(__file__).resolve().parent / "game"  # halo-private layout: competition/neon_brass/{common.py,game/}
TRACES_DIR = REPO_ROOT / "traces"
TICK_MS = 50
CLI_SCRIPT = "res://runner/cli_main.gd"

# Default endpoints per local backend, used to serialise LLM matches per endpoint.
DEFAULT_ENDPOINTS = {
    "ollama": "http://127.0.0.1:11434",
    "llama_server": "http://127.0.0.1:8080",
    "mlx": "http://127.0.0.1:8080",
    "openai_compat": "http://127.0.0.1:8000",
}
LLM_TYPES = ("llm", "remote_api")
EVAL_SPLIT = Path(__file__).resolve().parent / "eval_split.json"
# Where the game looks for local GGUF files (model_catalog.gd LOCAL_DIR); NB_MODELS_LOCAL overrides.
GODOT_LOCAL_MODELS = Path.home() / "Library/Application Support/Godot/app_userdata/Neon Brass/models/local"


def eval_seed_range() -> tuple[int, int]:
    """Inclusive (start, end) of the seeds reserved for evaluation (eval_split.json)."""
    spec = json.loads(EVAL_SPLIT.read_text())["eval_seeds"]
    return int(spec["start"]), int(spec["end"])


def is_eval_seed(seed: int) -> bool:
    lo, hi = eval_seed_range()
    return lo <= int(seed) <= hi


def local_model_path(name: str) -> Path:
    """"local:<file>" -> the game's local GGUF folder; anything else is a path (~ expanded)."""
    if name.startswith("local:"):
        base = Path(os.environ.get("NB_MODELS_LOCAL") or GODOT_LOCAL_MODELS)
        return base / name[len("local:"):]
    return Path(os.path.expanduser(name))


def find_godot(explicit: str | None = None) -> str | None:
    for cand in (explicit, os.environ.get("GODOT"), "/opt/homebrew/bin/godot", shutil.which("godot")):
        if cand and Path(cand).exists():
            return str(cand)
    return None


def git_sha() -> str:
    """$NB_GIT_SHA when set (a checkout without .git, e.g. a cloud job's `git archive`), else the repo's HEAD."""
    if os.environ.get("NB_GIT_SHA"):
        return os.environ["NB_GIT_SHA"]
    try:
        out = subprocess.run(["git", "-C", str(REPO_ROOT), "rev-parse", "HEAD"], capture_output=True, text=True, timeout=10)
        return out.stdout.strip() or "unknown"
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def godot_version(godot: str) -> str:
    """`godot --version`, e.g. "4.7.2.stable.official.ed1daf0bf" ("unknown" if it cannot be run)."""
    try:
        out = subprocess.run([godot, "--headless", "--version"], capture_output=True, text=True, timeout=60)
        lines = [ln.strip() for ln in out.stdout.splitlines() if ln.strip()]
        return lines[-1] if lines else "unknown"
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def host_info(godot: str | None = None) -> dict:
    """Where a batch ran (manifest "host"): machine, OS, CPU count, Godot build; an HF job adds its id and flavor."""
    import platform
    info = {"node": platform.node(), "system": platform.system(), "machine": platform.machine(),
            "platform": platform.platform(), "cpus": os.cpu_count()}
    if godot:
        info["godot"] = godot_version(godot)
    for k, env in (("hf_job_id", "HF_JOB_ID"), ("hf_job_flavor", "HF_JOB_FLAVOR")):
        if os.environ.get(env):
            info[k] = os.environ[env]
    return info


def read_jsonl(path: str | Path) -> Iterator[dict]:
    """JSON lines from a .jsonl file, or a gzipped .jsonl.gz (finished league traces are kept compressed)."""
    opener = gzip.open if str(path).endswith(".gz") else open
    with opener(path, "rt", encoding="utf-8") as f:
        for n, line in enumerate(f, 1):
            line = line.strip()
            if not line:
                continue
            try:
                yield json.loads(line)
            except json.JSONDecodeError as e:
                raise ValueError(f"{path}:{n}: invalid JSON: {e}") from e


def write_jsonl(path: str | Path, rows: Iterable[dict]) -> int:
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    n = 0
    with open(path, "w", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
            n += 1
    return n


def iter_trace_files(paths: Iterable[str | Path]) -> Iterator[Path]:
    """Expand files/dirs into *.jsonl trace files (skips *.thinking.jsonl sidecars)."""
    for p in paths:
        p = Path(p)
        if p.is_dir():
            for f in sorted([*p.rglob("*.jsonl"), *p.rglob("*.jsonl.gz")]):
                if not f.name.endswith((".thinking.jsonl", ".thinking.jsonl.gz")):
                    yield f
        elif p.exists():
            yield p


RULESETS = ("v1", "v2")


def batch_ruleset(batch: dict) -> str:
    """Ruleset of a batch file: base_config.ruleset (docs/spec-v2.md §1; missing means v1)."""
    return str((batch.get("base_config") or {}).get("ruleset", "v1"))


def trace_ruleset(start: dict) -> str:
    """Ruleset of a traced match from its match_start line: the runner's field, else the config's; missing = v1."""
    return str(start.get("ruleset") or (start.get("config") or {}).get("ruleset") or "v1")


def has_omniscient_seat(start: dict) -> bool:
    """True when a seat of a traced match played with unfogged observations (spec-v2 §10: never training data)."""
    if any(start.get("omniscient") or []):
        return True
    return any(isinstance(c, dict) and c.get("omniscient") for c in start.get("controllers") or [])


def controller_label(c: dict) -> str:
    """Stable human-readable label for a controller config, e.g. 'scripted:normal', 'llm:ollama:gemma3:4b'.
    An omniscient seat (spec-v2 §10) gets '+omni', so it never pools with its fogged twin."""
    lab = _controller_label(c)
    return lab + "+omni" if c.get("omniscient") else lab


def _controller_label(c: dict) -> str:
    t = str(c.get("type", "?"))
    if t == "scripted":
        return f"scripted:{c.get('variant') or c.get('level', 'normal')}"   # league variants carry their own name
    if t in LLM_TYPES:
        parts = [t]
        if c.get("backend"):
            parts.append(str(c["backend"]))
        parts.append(str(c.get("model", "?")))
        return ":".join(parts)
    if t == "dev_llm":
        return f"dev_llm:{c.get('latency_ms', 300)}"
    return t


def endpoint_key(c: dict) -> str | None:
    """Endpoint a controller talks to (LLM backends are serialised per endpoint), or None."""
    t = str(c.get("type", ""))
    if t in LLM_TYPES:
        if c.get("base_url"):
            return str(c["base_url"]).rstrip("/")
        if t == "remote_api":
            return f"remote:{c.get('provider', c.get('model', '?'))}"
        return DEFAULT_ENDPOINTS.get(str(c.get("backend", "ollama")), "local-llm")
    if t == "dev_llm":
        return "dev://fake-llm"
    return None
