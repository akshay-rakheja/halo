#!/usr/bin/env python3
"""Split league_v2d.json (20,000 pairings) into the two halves the production run played and audited one at a time.

usage: split_halves.py LEAGUE_V2D.json OUT_DIR

h1 = pairings g00000..g09999 (seeds 60000-69999), h2 = g10000..g19999 (seeds 70000-79999). Both keep the full batch's
batch_id, variants and config; only `pairings` and a `_doc` note differ. Byte-identical to the files the run used:
  league_v2d.json     24d4192aea53e60f87e4c3c78ad3e5d286ef61f99050348602b90affb2e31a79
  league_v2d_h1.json  6508d33476ae60b796d87ea6437fa8da7dc86600a676d2103b8997806a15309a
  league_v2d_h2.json  1154b947ce6a802650c7115e16ab2bea9664ee607f8eef6cda95d6aa5beaa12e
"""
import hashlib, json, sys
from pathlib import Path

WANT = {"league_v2d.json": "24d4192aea53e60f87e4c3c78ad3e5d286ef61f99050348602b90affb2e31a79",
        "league_v2d_h1.json": "6508d33476ae60b796d87ea6437fa8da7dc86600a676d2103b8997806a15309a",
        "league_v2d_h2.json": "1154b947ce6a802650c7115e16ab2bea9664ee607f8eef6cda95d6aa5beaa12e"}


def sha(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def main() -> int:
    src, out = Path(sys.argv[1]), Path(sys.argv[2])
    if sha(src) != WANT["league_v2d.json"]:
        raise SystemExit(f"{src} is not the frozen league_v2d.json (sha256 differs)")
    b = json.loads(src.read_text())
    p = b["pairings"]
    assert len(p) == 20000
    bad = 0
    for name, part in (("h1", p[:10000]), ("h2", p[10000:])):
        h = dict(b)
        h["pairings"] = part
        h["_doc"] = str(b.get("_doc", "")) + f" | {name} of league_v2d (sha256 24d4192a...): pairings {part[0]['name']}..{part[-1]['name']}"
        f = out / f"league_v2d_{name}.json"
        f.write_text(json.dumps(h, indent=1))
        ok = sha(f) == WANT[f.name]
        bad += not ok
        print(f"{f}: {len(part)} pairings {part[0]['name']}..{part[-1]['name']} sha256 {'ok' if ok else 'MISMATCH ' + sha(f)}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
