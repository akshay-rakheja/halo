"""Exact-prompt dedupe between the decision-eval item pool and training rows, both directions, with an audit file.

Two games on the same map with the same factions and seat open with the same state, so early prompts repeat across
games (in a 900-game v2 league sample, 67% of prompts before tick 600 also appear in another game; 0.5% from tick 3000).
An eval item whose prompt is also a training prompt is a train/eval duplicate, even when the two games used different
seeds. This tool finds them.

Match key: the sha256 of the user message text (UTF-8, nothing normalised). Every row shares the same rules-only
system prompt, so the system prompt is not part of the key. --near also matches two prompts that are equal once every
run of digits is replaced by "#" (states that differ only in numbers: tick, brass, ids, coordinates, counts); each
dropped item or hit row then says which key matched ("exact" or "near").

    python dedupe.py pool --pool pool.jsonl --train TRAIN.jsonl[.gz]... --out pool_clean.jsonl --audit dedupe_audit.json [--near]
    python dedupe.py train --pool pool_clean.jsonl --train TRAIN.jsonl[.gz]... --report train_hits.json [--out-dir DIR] [--near]

pool:  drops every pool item whose user prompt appears in any training file and copies the other lines byte for byte,
       in order. It prints counts by tick band and writes an audit JSON fit to publish: file names and sha256, counts,
       and the dropped item ids with their prompt hashes. No prompt text goes in it.
train: the reverse, for the dataset build. It lists the training rows whose user prompt appears in the pool (or in
       any item file given): file, line, prompt hash, the row's match, seed, tick and player, and the matching item
       ids. With --out-dir it writes each training file without those rows (same name and compression; the other lines
       are copied byte for byte).

Training rows are Halo SFT JSONL (.jsonl or .jsonl.gz). The user message is the first message with role "user" in
"prompt" (SFT, KTO and GRPO rows) or "messages" (neutral rows, and items). Content is a string, or a list of text parts
joined as they are. A line that is not JSON, or an item without a user message, is an error. A training row without
one is counted, not matched. Stdlib only.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from items import band_labels, tick_band  # noqa: E402

MATCH = ("sha256 of the user message text, UTF-8, nothing normalised; the shared system prompt is not part of the key")
MATCH_NEAR = (MATCH + "; or near: the same sha256 after every run of digits is replaced by '#'")
DIGITS = re.compile(r"[0-9]+")
MESSAGE_KEYS = ("prompt", "messages")


def _open_read(path: Path):
    return gzip.open(path, "rb") if path.name.endswith(".gz") else open(path, "rb")


def _open_write(path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    # mtime 0: the same rows give the same bytes, so the audit's sha256 is reproducible
    return gzip.GzipFile(str(path), "wb", mtime=0) if path.name.endswith(".gz") else open(path, "wb")


def lines(path: Path):
    """(line number, raw bytes, parsed row) for every non-blank line."""
    with _open_read(path) as f:
        for n, raw in enumerate(f, 1):
            if not raw.strip():
                continue
            try:
                row = json.loads(raw.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as e:
                raise ValueError(f"{path}:{n}: not a JSON line ({e})") from None
            if not isinstance(row, dict):
                raise ValueError(f"{path}:{n}: not a JSON object")
            yield n, raw if raw.endswith(b"\n") else raw + b"\n", row


def _text(content) -> str | None:
    if isinstance(content, str):
        return content
    if isinstance(content, list) and all(isinstance(p, dict) and p.get("type") == "text" for p in content):
        return "".join(str(p.get("text", "")) for p in content)
    return None


def user_text(row: dict) -> str | None:
    """The text of the row's first user message, or None."""
    for key in MESSAGE_KEYS:
        msgs = row.get(key)
        if isinstance(msgs, list):
            for m in msgs:
                if isinstance(m, dict) and m.get("role") == "user":
                    return _text(m.get("content"))
    return None


def prompt_hash(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def near_hash(text: str) -> str:
    """The prompt hash with every run of digits replaced by '#' (a state that differs only in numbers)."""
    return prompt_hash(DIGITS.sub("#", text))


def file_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def item_hash(path: Path, n: int, item: dict) -> str:
    text = user_text(item)
    if text is None:
        raise ValueError(f"{path}:{n}: item {item.get('id', '?')} has no user message")
    return prompt_hash(text)


def train_hashes(paths: list[Path], near: bool = False) -> tuple[set[str], list[dict], set[str]]:
    """Every user-prompt hash of the training files, per-file counts for the audit, and (with near) every near hash."""
    seen: set[str] = set()
    seen_near: set[str] = set()
    stats = []
    for p in paths:
        st = {"file": p.name, "sha256": file_sha256(p), "rows": 0, "rows_with_user": 0}
        mine: set[str] = set()
        for _n, _raw, row in lines(p):
            st["rows"] += 1
            text = user_text(row)
            if text is not None:
                st["rows_with_user"] += 1
                mine.add(prompt_hash(text))
                if near:
                    seen_near.add(near_hash(text))
        st["distinct_prompts"] = len(mine)
        seen |= mine
        stats.append(st)
    return seen, stats, seen_near


def dedupe_pool(pool_path: Path, train_paths: list[Path], out_path: Path, near: bool = False) -> dict:
    """Write pool_path minus the items whose user prompt is a training prompt to out_path; return the audit."""
    if out_path.resolve() == pool_path.resolve() or out_path.resolve() in {p.resolve() for p in train_paths}:
        raise ValueError(f"--out {out_path} would overwrite an input")
    train, train_stats, train_near = train_hashes(train_paths, near)
    bands = {b: {"pool": 0, "dropped": 0, "kept": 0} for b in band_labels()}
    counts: dict[str, int] = {}
    dropped = []
    with _open_write(out_path) as out:
        for n, raw, item in lines(pool_path):
            h = item_hash(pool_path, n, item)
            counts[h] = counts.get(h, 0) + 1
            band = bands[tick_band(item["tick"])]
            band["pool"] += 1
            kind = "exact" if h in train else ("near" if near and near_hash(user_text(item)) in train_near else "")
            if kind:
                band["dropped"] += 1
                dropped.append({"id": item.get("id"), "tick": int(item["tick"]), "sha256": h, **({"match": kind} if near else {})})
            else:
                band["kept"] += 1
                out.write(raw)
    for v in bands.values():
        v["dropped_share"] = round(v["dropped"] / v["pool"], 4) if v["pool"] else 0.0
    n_pool = sum(counts.values())
    return {
        "tool": "halo_task/dedupe.py pool", "match": MATCH_NEAR if near else MATCH,
        "pool": {"file": pool_path.name, "sha256": file_sha256(pool_path), "items": n_pool,
                 "distinct_prompts": len(counts), "items_sharing_a_prompt": sum(c for c in counts.values() if c > 1)},
        "train": train_stats, "train_distinct_prompts": len(train),
        "dropped": len(dropped), "kept": n_pool - len(dropped),
        **({"dropped_near_only": sum(1 for d in dropped if d.get("match") == "near")} if near else {}),
        "out": {"file": out_path.name, "sha256": file_sha256(out_path)},
        "by_tick_band": bands,
        "dropped_items": dropped,
    }


def train_hits(pool_paths: list[Path], train_paths: list[Path], out_dir: Path | None = None, near: bool = False) -> dict:
    """The training rows whose user prompt appears in the item files; with out_dir, the training files without
    them."""
    pool: dict[str, list[str]] = {}
    pool_near: dict[str, list[str]] = {}
    n_items = 0
    for p in pool_paths:
        for n, _raw, item in lines(p):
            pool.setdefault(item_hash(p, n, item), []).append(str(item.get("id")))
            if near:
                pool_near.setdefault(near_hash(user_text(item)), []).append(str(item.get("id")))
            n_items += 1
    if out_dir is not None:
        outs = [out_dir / p.name for p in train_paths]
        if len({o.name for o in outs}) != len(outs):
            raise ValueError("--out-dir: two training files share a name")
        inputs = {p.resolve() for p in list(train_paths) + list(pool_paths)}
        if any(o.resolve() in inputs for o in outs):
            raise ValueError(f"--out-dir {out_dir} would overwrite an input")
    labels = band_labels()
    bands = {b: 0 for b in labels + ["unknown"]}
    hits, files = [], []
    for i, p in enumerate(train_paths):
        st = {"file": p.name, "sha256": file_sha256(p), "rows": 0, "hits": 0}
        out = _open_write(out_dir / p.name) if out_dir is not None else None
        try:
            for n, raw, row in lines(p):
                st["rows"] += 1
                text = user_text(row)
                h = prompt_hash(text) if text is not None else None
                nh = near_hash(text) if near and text is not None else None
                ids = pool.get(h) if h in pool else (pool_near.get(nh) if nh in pool_near else None)
                if ids is not None:
                    md = row.get("metadata") or {}
                    tick = md.get("tick")
                    bands[tick_band(tick) if isinstance(tick, int) else "unknown"] += 1
                    st["hits"] += 1
                    hits.append({"file": p.name, "line": n, "sha256": h, "match_id": md.get("match_id"),
                                 "seed": md.get("seed"), "tick": tick, "player": md.get("player"), "items": ids,
                                 **({"match": "exact" if h in pool else "near"} if near else {})})
                elif out is not None:
                    out.write(raw)
        finally:
            if out is not None:
                out.close()
        if out_dir is not None:
            st["out"] = {"file": p.name, "sha256": file_sha256(out_dir / p.name), "rows": st["rows"] - st["hits"]}
        files.append(st)
    if not bands["unknown"]:
        del bands["unknown"]
    return {
        "tool": "halo_task/dedupe.py train", "match": MATCH_NEAR if near else MATCH,
        "pool": [{"file": p.name, "sha256": file_sha256(p)} for p in pool_paths],
        "pool_items": n_items, "pool_distinct_prompts": len(pool),
        "train": files, "hits": len(hits), "by_tick_band": bands, "rows": hits,
    }


def _write_json(path: Path, obj: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2) + "\n")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("pool", help="drop pool items whose user prompt is a training prompt; write an audit")
    p.add_argument("--pool", required=True)
    p.add_argument("--train", nargs="+", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--audit", required=True)
    p.add_argument("--near", action="store_true", help="also match prompts equal after digit runs -> '#'")
    t = sub.add_parser("train", help="list (and with --out-dir drop) training rows whose user prompt is in the pool")
    t.add_argument("--pool", nargs="+", required=True)
    t.add_argument("--train", nargs="+", required=True)
    t.add_argument("--report", required=True)
    t.add_argument("--out-dir", default=None)
    t.add_argument("--near", action="store_true", help="also match prompts equal after digit runs -> '#'")
    a = ap.parse_args(argv)
    try:
        if a.cmd == "pool":
            audit = dedupe_pool(Path(a.pool), [Path(x) for x in a.train], Path(a.out), a.near)
            _write_json(Path(a.audit), audit)
            for b, v in audit["by_tick_band"].items():
                print(f"{b:>10}: pool {v['pool']:6d}  dropped {v['dropped']:6d} ({v['dropped_share']:.1%})  kept {v['kept']:6d}")
            print(json.dumps({"pool": audit["pool"]["items"], "dropped": audit["dropped"], "kept": audit["kept"],
                              "out": a.out, "audit": a.audit}))
        else:
            rep = train_hits([Path(x) for x in a.pool], [Path(x) for x in a.train],
                             Path(a.out_dir) if a.out_dir else None, a.near)
            _write_json(Path(a.report), rep)
            for b, c in rep["by_tick_band"].items():
                print(f"{b:>10}: {c:6d} training rows share a prompt with the pool")
            print(json.dumps({"train_rows": sum(f["rows"] for f in rep["train"]), "hits": rep["hits"],
                              "report": a.report, "out_dir": a.out_dir}))
    except ValueError as e:
        raise SystemExit(f"dedupe: {e}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
