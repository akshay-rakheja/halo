#!/usr/bin/env python3
"""Benchmark prompt identity between two revisions (docs/orders.md, Benchmark identity).

    python3 harness/prompt_identity.py be0e4bb HEAD               # prompts only
    python3 harness/prompt_identity.py be0e4bb . --orders --matches   # "." = this working tree, uncommitted edits included
    python3 harness/prompt_identity.py A B --keep /tmp/pi         # keep the checkouts, prompt dumps and traces

Prompts: game/ai/dev/prompt_identity.gd (from THIS checkout, run by absolute path against each revision's game/, so
revisions older than the script work) renders with no player orders every prompt an LLM seat builds (prompt lite /
rules / full / rules with 12 commands, native / text / hybrid tools, with and without notes: system, user and
prompt_meta) and every prompt a scripted teacher records (record_prompt, three decisions in a row) for the fixed v1
and v2 fixture observations, and prints one sha256 per prompt. The two lists must match line for line.

--orders: also run the renderer's orders checks on revision B (system prompt unchanged, block where the doc says).
--matches: also play one 6000-tick scripted match per ruleset at each revision, both seats recording with
variant_league's RULES_PROMPT / RULES_PROMPT_V2, then compare the final hash, every decision record and each
revision's own halo_export rows (harvest flags), setting aside git_sha, file paths and wall time.

The v1 and v2 rules prompts are generated from game/data, and the teachers follow scripted_bot_v2's presets. Compare
revisions that share game/data and the bot, e.g. the data branch head and that head with a feature merged into it.

Exit codes: 0 identical, 1 something differs (named in the output), 2 setup error. Stdlib only.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))
from common import find_godot  # noqa: E402

RENDERER = ROOT / "game" / "ai" / "dev" / "prompt_identity.gd"
MATCH_SEED = 4242
MATCH_TICKS = 6000
# Key prompts to print (the eval seat's system prompt is every teacher row's system prompt).
KEY_PROMPTS = ("v1/llm/rules12/native/nonotes/system", "v1/llm/rules/native/nonotes/user",
               "v1/teacher/rules/normal/d2/user", "v2/llm/rules12/native/nonotes/system",
               "v2/llm/rules/native/nonotes/user", "v2/teacher/rules/normal/d2/user")


def sha(b: bytes | str) -> str:
    return hashlib.sha256(b.encode() if isinstance(b, str) else b).hexdigest()


def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def checkout(rev: str, dest: Path) -> Path:
    """game/ and harness/ of `rev` under dest (no .git), or this working tree for "."."""
    if rev == ".":
        return ROOT
    if run(["git", "-C", str(ROOT), "rev-parse", "--verify", "--quiet", rev + "^{commit}"]).returncode != 0:
        raise SystemExit(f"prompt_identity: unknown revision {rev!r}")
    dest.mkdir(parents=True, exist_ok=True)
    arch = subprocess.Popen(["git", "-C", str(ROOT), "archive", rev, "game", "harness"], stdout=subprocess.PIPE)
    tar = subprocess.run(["tar", "-x", "-C", str(dest)], stdin=arch.stdout)
    arch.stdout.close()
    if arch.wait() != 0 or tar.returncode != 0:
        raise SystemExit(f"prompt_identity: could not export {rev}")
    return dest


def godot_import(godot: str, tree: Path) -> None:
    r = run([godot, "--headless", "--path", str(tree / "game"), "--import"], timeout=1800)
    if r.returncode != 0:
        raise SystemExit(f"prompt_identity: import failed in {tree}:\n{r.stdout[-2000:]}{r.stderr[-2000:]}")


def render(godot: str, tree: Path, dump: Path | None, orders: bool = False) -> tuple[dict, str]:
    args = [godot, "--headless", "--path", str(tree / "game"), "-s", str(RENDERER), "--"]
    if dump:
        args.append(f"--dump={dump}")
    if orders:
        args.append("--orders")
    r = run(args, timeout=1800)
    out = r.stdout + r.stderr
    hashes = {}
    for line in r.stdout.splitlines():
        parts = line.split("  ")
        if len(parts) == 3 and len(parts[0]) == 64:
            hashes[parts[1]] = (parts[0], int(parts[2]))
    if "SCRIPT ERROR" in out or not hashes or (r.returncode != 0 and not orders):
        raise SystemExit(f"prompt_identity: renderer failed in {tree} (rc {r.returncode}):\n{out[-3000:]}")
    return hashes, out


def list_sha(hashes: dict) -> str:
    return sha("".join(f"{h}  {n}  {ln}\n" for n, (h, ln) in hashes.items()))


def compare_prompts(a: dict, b: dict) -> list[str]:
    bad = [n for n in a if n not in b or a[n] != b[n]]
    bad += [n for n in b if n not in a]
    return bad


# --- matches -------------------------------------------------------------------------------------------------------

def teacher_opts() -> tuple[dict, dict]:
    from variant_league import RULES_PROMPT, RULES_PROMPT_V2   # the recording seats' prompt options (SFT rows)
    return dict(RULES_PROMPT), dict(RULES_PROMPT_V2)


def play(godot: str, tree: Path, out: Path, rs: str, tag: str) -> Path:
    v1, v2 = teacher_opts()
    rp = v2 if rs == "v2" else v1
    p0 = {"type": "scripted", "level": "hard", "record_prompt": rp}
    p1 = {"type": "scripted", "level": "normal", "record_prompt": rp}
    trace = out / f"{rs}_{tag}.jsonl"
    args = [godot, "--headless", "--path", str(tree / "game"), "-s", "res://runner/cli_main.gd", "--",
            "--match=default", f"--seed={MATCH_SEED}", f"--max-ticks={MATCH_TICKS}",
            f"--p0={json.dumps(p0)}", f"--p1={json.dumps(p1)}", f"--trace={trace}",
            f"--replay-out={out / f'{rs}_{tag}.replay.json'}", f"--match-id=prompt_identity_{rs}"]
    if rs == "v2":
        args.append("--ruleset=v2")
    r = run(args, timeout=1800)
    if r.returncode != 0 or not trace.exists():
        raise SystemExit(f"prompt_identity: match {rs} failed in {tree}:\n{(r.stdout + r.stderr)[-3000:]}")
    return trace


def trace_digest(trace: Path) -> dict:
    lines = [json.loads(x) for x in trace.read_text(encoding="utf-8").splitlines() if x.strip()]
    decs = [x for x in lines if x.get("type") == "decision"]
    teach = [x["prompt_meta"] for x in decs if (x.get("prompt_meta") or {}).get("teacher")]
    end = next((x for x in lines if x.get("type") == "match_end"), {})
    return {
        "decisions": len(decs), "teacher": len(teach),
        "final_hash": end.get("final_hash_hex", end.get("final_hash")),
        "teacher_system": sha("\x00".join(p["system_prompt"] for p in teach)),
        "teacher_user": sha("\x00".join(p["user_prompt"] for p in teach)),
        "decision_records": sha(json.dumps(decs, sort_keys=True)),
    }


def export_digest(tree: Path, trace: Path, out: Path, rs: str, tag: str) -> dict:
    res = {}
    for kind, flags in (("harvest", ["--controller-type", "scripted", "--plan-placement", "split",
                                     "--thinking-style", "none", "--ruleset", rs]), ("default", [])):
        dst = out / f"{rs}_{tag}_{kind}.jsonl"
        r = run([sys.executable, str(tree / "harness" / "halo_export.py"), str(trace), *flags, "--out", str(dst)], timeout=1800)
        if r.returncode != 0:
            raise SystemExit(f"prompt_identity: halo_export failed in {tree}:\n{(r.stdout + r.stderr)[-3000:]}")
        rows = []
        for line in dst.read_text(encoding="utf-8").splitlines():
            row = json.loads(line)
            row.get("metadata", {}).pop("git_sha", None)
            rows.append(json.dumps(row, sort_keys=True))
        res[kind] = (len(rows), sha("\n".join(rows)))
    return res


# --- main ----------------------------------------------------------------------------------------------------------

def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("base", help="revision A (commit-ish, or . for this working tree)")
    ap.add_argument("head", help="revision B (commit-ish, or . for this working tree)")
    ap.add_argument("--orders", action="store_true", help="also run the orders checks on revision B")
    ap.add_argument("--matches", action="store_true", help="also compare one teacher-recording match per ruleset")
    ap.add_argument("--keep", default=None, help="work dir to keep (default: a temp dir, removed at the end)")
    ap.add_argument("--godot", default=None)
    args = ap.parse_args(argv)
    godot = find_godot(args.godot)
    if not godot:
        print("prompt_identity: godot not found (set GODOT)", file=sys.stderr)
        return 2
    if not RENDERER.exists():
        print(f"prompt_identity: renderer missing: {RENDERER}", file=sys.stderr)
        return 2
    work = Path(args.keep) if args.keep else Path(tempfile.mkdtemp(prefix="prompt_identity_"))
    work.mkdir(parents=True, exist_ok=True)
    differs = []
    try:
        trees, hashes = {}, {}
        for tag, rev in (("A", args.base), ("B", args.head)):
            sub = work / tag
            if sub.exists() and rev != ".":
                shutil.rmtree(sub)
            trees[tag] = checkout(rev, sub)
            godot_import(godot, trees[tag])
            dump = work / f"dump_{tag}"
            if dump.exists():
                shutil.rmtree(dump)
            hashes[tag], _ = render(godot, trees[tag], dump)
            print(f"{tag} = {rev}: {len(hashes[tag])} prompts, hash list sha256 {list_sha(hashes[tag])}")
        bad = compare_prompts(hashes["A"], hashes["B"])
        for n in bad:
            print(f"  DIFF {n}: A {hashes['A'].get(n)} B {hashes['B'].get(n)}")
        print(f"prompts: {'IDENTICAL' if not bad else f'{len(bad)} DIFFER'}")
        differs += bad
        for n in KEY_PROMPTS:
            if n in hashes["A"]:
                print(f"  {hashes['A'][n][0]}  {n}")

        if args.orders:
            _, out = render(godot, trees["B"], None, orders=True)
            checks = [x for x in out.splitlines() if x.startswith(("PASS ", "FAIL "))]
            fails = [x for x in checks if x.startswith("FAIL ")]
            print(f"orders checks on B: {len(checks) - len(fails)}/{len(checks)} pass")
            for x in fails:
                print("  " + x)
            differs += fails or ([] if checks else ["orders checks did not run"])

        if args.matches:
            out = work / "matches"
            out.mkdir(exist_ok=True)
            for rs in ("v1", "v2"):
                dg, ex = {}, {}
                for tag in ("A", "B"):
                    tr = play(godot, trees[tag], out, rs, tag)
                    dg[tag] = trace_digest(tr)
                    ex[tag] = export_digest(trees[tag], tr, out, rs, tag)
                for k in dg["A"]:
                    same = dg["A"][k] == dg["B"][k]
                    print(f"{rs} match {k}: {dg['A'][k]}" + ("" if same else f"  != B {dg['B'][k]}  DIFF"))
                    if not same:
                        differs.append(f"{rs} match {k}")
                for k in ex["A"]:
                    same = ex["A"][k] == ex["B"][k]
                    print(f"{rs} halo_export {k}: {ex['A'][k][0]} rows, sha256 {ex['A'][k][1]}"
                          + ("" if same else f"  != B {ex['B'][k]}  DIFF"))
                    if not same:
                        differs.append(f"{rs} halo_export {k}")
    finally:
        if not args.keep:
            shutil.rmtree(work, ignore_errors=True)
    print("RESULT: " + ("IDENTICAL" if not differs else f"{len(differs)} difference(s)"))
    return 0 if not differs else 1


if __name__ == "__main__":
    sys.exit(main())
