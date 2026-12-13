"""Within-pool dedupe: keep the first item of every user-prompt class (exact sha256, and with --near the sha256 after
every digit run -> '#'), in pool file order; kept lines are copied byte for byte. Uses dedupe.py's own hash
definitions so the classes are the ones dedupe.py matches on. Writes an audit like dedupe.py pool's (no prompt text).

    python3 self_dedupe.py --pool IN.jsonl --out OUT.jsonl --audit AUDIT.json --near
"""
import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "halo_task"))   # harness/halo_task
from dedupe import (MATCH, MATCH_NEAR, _open_write, band_labels, file_sha256, item_hash, lines,  # noqa: E402
                    near_hash, tick_band, user_text)

ap = argparse.ArgumentParser()
ap.add_argument("--pool", required=True)
ap.add_argument("--out", required=True)
ap.add_argument("--audit", required=True)
ap.add_argument("--near", action="store_true")
a = ap.parse_args()
pool, out = Path(a.pool), Path(a.out)
assert out.resolve() != pool.resolve()
first_exact: dict[str, str] = {}
first_near: dict[str, str] = {}
bands = {b: {"pool": 0, "dropped": 0, "dropped_exact": 0, "dropped_near_only": 0, "kept": 0} for b in band_labels()}
dropped = []
n_pool = 0
with _open_write(out) as f:
    for n, raw, item in lines(pool):
        n_pool += 1
        h = item_hash(pool, n, item)
        hn = near_hash(user_text(item)) if a.near else None
        band = bands[tick_band(item["tick"])]
        band["pool"] += 1
        if h in first_exact:
            kind, first = "exact", first_exact[h]
        elif a.near and hn in first_near:
            kind, first = "near", first_near[hn]
        else:
            kind, first = "", None
        if kind:
            band["dropped"] += 1
            band["dropped_" + ("exact" if kind == "exact" else "near_only")] += 1
            dropped.append({"id": item.get("id"), "tick": int(item["tick"]), "sha256": h, "match": kind,
                            "kept_id": first})
        else:
            band["kept"] += 1
            first_exact[h] = item.get("id")
            if a.near:
                first_near[hn] = item.get("id")
            f.write(raw)
for v in bands.values():
    v["dropped_share"] = round(v["dropped"] / v["pool"], 4) if v["pool"] else 0.0
audit = {
    "tool": "agentB/self_dedupe.py (within-pool, keep first in pool order)", "match": MATCH_NEAR if a.near else MATCH,
    "pool": {"file": pool.name, "sha256": file_sha256(pool), "items": n_pool},
    "dropped": len(dropped), "kept": n_pool - len(dropped),
    "dropped_exact": sum(d["match"] == "exact" for d in dropped),
    "dropped_near_only": sum(d["match"] == "near" for d in dropped),
    "out": {"file": out.name, "sha256": file_sha256(out)},
    "by_tick_band": bands,
    "dropped_items": dropped,
}
Path(a.audit).write_text(json.dumps(audit, indent=1) + "\n")
print(json.dumps({k: audit[k] for k in ("pool", "dropped", "dropped_exact", "dropped_near_only", "kept", "out")}))
