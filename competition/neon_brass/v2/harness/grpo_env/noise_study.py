"""Noise study for the GRPO branch reward. Stdlib only.

For N pool states (phase-stratified) and each takeover delay, it scores the teacher's own move
(baseline) and a do-nothing "wait" move at the horizons (default 600/1200/2400 ticks), each with K
re-seeded continuations (salt 0 = the source match's RNG stream, salts 1..K-1 reseed the damage jitter
after T). It also repeats one request (determinism), sends the teacher's reference commands through the
reply path (K continuations), and times replay restores vs clone restores.

With --bad-moves it also scores deliberately poor moves (suicide, stop_workers) and adds `reward_options`:
the scalar reward of each move (the teacher's commands sent as a reply, wait, the bad moves) under each
candidate weight mix (REWARD_OPTIONS), computed the way branch_client.Scorer does it (format_valid from the
sim's accept/reject, agreement from halo_task/score.py, game = sigmoid((D_move - D_teacher) / sigma) with
move and baseline on the same salt), at the first horizon. It reports how often the teacher's commands
out-score each other move and the signal-to-noise of one K=1 evaluation of that difference.

    python3 harness/grpo_env/noise_study.py traces/grpo_pool_v1 --n 200 --procs 8 --out traces/grpo_noise_v1.json
    python3 harness/grpo_env/noise_study.py POOL_V2 --n 24 --k 3 --takeovers 100 --horizons 600,1200 --bad-moves \
        --procs 2 --out noise_v2.json
"""
from __future__ import annotations

import argparse
import json
import math
import random
import statistics as st
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import branch_client as bc  # noqa: E402
from branch_client import BranchPool, resolve_match  # noqa: E402
from build_pool import phase_sample  # noqa: E402

HORIZONS = [600, 1200, 2400]
WAIT_CALL = [{"name": "wait", "arguments": {"ticks": 10}}]
SIGMA = bc.DEFAULT_SIGMA
# Candidate reward mixes (docs/grpo_env.md, "Reward for v2"): weights of format_valid, agreement, game.
REWARD_OPTIONS = {
    "A_approved_0.2f_0.5a_0.3g": {"format": 0.2, "agreement": 0.5, "game": 0.3},
    "B_outcome_0.2f_0.8g": {"format": 0.2, "agreement": 0.0, "game": 0.8},
    "C_outcome_anchor_0.2f_0.1a_0.7g": {"format": 0.2, "agreement": 0.1, "game": 0.7},
    "D_game_only": {"format": 0.0, "agreement": 0.0, "game": 1.0},
}


def ref_calls(item: dict) -> list[dict]:
    return [{"name": c["tool"], "arguments": {k: v for k, v in c.items() if k != "tool"}} for c in item["reference"]]


def bad_moves(item: dict) -> dict:
    """Deliberately poor moves to check the reward separates them from the teacher's:
    suicide = every own unit (workers too) attack-moves onto the enemy start; stop_workers = all
    workers stop mining."""
    st_ = item["state"]
    units = sorted(int(u) for u in st_["units"])
    workers = sorted(int(u) for u, t in st_["units"].items() if t == "worker")
    ex, ey = (st_.get("enemy_start") or [56, 56])[:2]
    out = {}
    if units:
        out["suicide"] = [{"name": "attack_move", "arguments": {"units": units, "x": float(ex), "y": float(ey)}}]
    if workers:
        out["stop_workers"] = [{"name": "stop", "arguments": {"units": workers}}]
    return out


def _move_rec(r: dict, item: dict, calls: list[dict]) -> dict:
    """D per horizon and salt, plus what the reward's non-game terms see for this move."""
    return {"D_hk": r["D_hk"], "format_valid": float(bool(r.get("parsed"))) * min(1.0, float(r.get("accepted_frac", 0.0))),
            "agreement": bc.agreement(item, calls) or 0.0, "n_calls": r.get("n_calls", 0),
            "accepted": len(r.get("accepted", [])), "winner": r.get("winner")}


def run_state(pool: BranchPool, item: dict, pool_dir: Path, k: int, takeovers: list[int], replay_timing: bool,
              with_bad: bool = False) -> dict:
    base = {"match": resolve_match(item, pool_dir), "tick": item["tick"], "player": item["player"],
            "horizons": HORIZONS, "latency_ticks": 0}
    out = {"id": item["id"], "phase": item["phase"], "faction": item["faction"], "tick": item["tick"],
           "intent": item["reference_intent"], "runs": {}, "moves": {}}

    def req(**kw):
        r = pool.request(dict(base, **kw))
        if "error" in r:
            raise RuntimeError(f"{item['id']}: {r['error']}")
        return r

    for to in takeovers:
        t = req(baseline=True, k=k, takeover_ticks=to)
        w = req(native_calls=WAIT_CALL, reply="PLAN: wait.", k=k, takeover_ticks=to)
        out["runs"][str(to)] = {"teacher": t["D_hk"], "wait": w["D_hk"], "ms_teacher": t["ms"], "ms_wait": w["ms"],
                                "restore_teacher": t["restore"], "ms_restore_teacher": t["ms_restore"],
                                "win_teacher": t["winner"], "win_wait": w["winner"]}
        moves = {"wait": _move_rec(w, item, WAIT_CALL)}
        if with_bad:
            for name, calls in bad_moves(item).items():
                b = req(native_calls=calls, reply=f"PLAN: {name}.", k=k, takeover_ticks=to)
                out["runs"][str(to)][name] = b["D_hk"]
                moves[name] = _move_rec(b, item, calls)
            rc = req(native_calls=ref_calls(item), reply="PLAN: teacher.", k=k, takeover_ticks=to)
            moves["teacher_reply"] = _move_rec(rc, item, ref_calls(item))
        out["moves"][str(to)] = moves
    to0 = takeovers[0]
    rep = req(baseline=True, k=1, takeover_ticks=to0)
    out["repeat_equal"] = rep["D_hk"][str(HORIZONS[-1])][0] == out["runs"][str(to0)]["teacher"][str(HORIZONS[-1])][0]
    rc = req(native_calls=ref_calls(item), reply="PLAN: teacher.", k=1, takeover_ticks=to0)
    out["ref_via_reply"] = {"D_hk": rc["D_hk"], "accepted": len(rc["accepted"]), "rejected": len(rc["rejected"]),
                            "n_calls": rc["n_calls"], "accepted_frac": rc["accepted_frac"], "ms": rc["ms"]}
    out["ms_k1_clone"] = rep["ms"]
    out["ms_restore_clone"] = rep["ms_restore"]
    if replay_timing:
        rr = req(baseline=True, k=1, takeover_ticks=to0, restore="replay")
        out["ms_restore_replay"] = rr["ms_restore"]
        out["ms_k1_replay"] = rr["ms"]
        out["replay_equal"] = rr["D_hk"][str(HORIZONS[-1])][0] == out["runs"][str(to0)]["teacher"][str(HORIZONS[-1])][0]
    return out


def pct(xs, q):
    xs = sorted(xs)
    if not xs:
        return float("nan")
    i = min(len(xs) - 1, max(0, int(round(q * (len(xs) - 1)))))
    return xs[i]


def contrast(rows: list[dict], to: int, h: int, other: str) -> dict:
    """teacher vs `other` move over states that have both: how often and how consistently the
    reward ranks the teacher higher."""
    deltas, consistent, nz, better, stds = [], 0, 0, 0, []
    for r in rows:
        run = r["runs"][str(to)]
        if other not in run:
            continue
        t, o = run["teacher"][str(h)], run[other][str(h)]
        per = [a - b for a, b in zip(t, o)]
        m = st.mean(t) - st.mean(o)
        deltas.append(m)
        stds += [st.stdev(t), st.stdev(o)] if len(t) > 1 else []
        if abs(m) > 1e-9:
            nz += 1
            better += m > 0
            consistent += all(x > 0 for x in per) or all(x < 0 for x in per)
    if not deltas:
        return {}
    sigma = math.sqrt(st.mean([x * x for x in stds])) if stds else 0.0
    return {"states": len(deltas), "mean_delta": round(st.mean(deltas), 1), "median_delta": round(st.median(deltas), 1),
            "share_teacher_better": round(sum(1 for x in deltas if x > 0) / len(deltas), 3),
            "share_equal": round(sum(1 for x in deltas if abs(x) < 1e-9) / len(deltas), 3),
            "teacher_better_among_nonequal": round(better / nz, 3) if nz else None,
            "sign_consistent_over_k_among_nonequal": round(consistent / nz, 3) if nz else None,
            "snr_k1": round(st.mean(abs(x) for x in deltas) / (math.sqrt(2) * sigma), 2) if sigma > 0 else None}


def move_rewards(row: dict, to: int, h: int, weights: dict, sigma: float = SIGMA) -> dict:
    """{move: [reward per salt k]} for one state: the move and the teacher baseline on the same salt."""
    base = row["runs"][str(to)]["teacher"][str(h)]
    out = {}
    for name, m in row.get("moves", {}).get(str(to), {}).items():
        out[name] = [bc.objective(m["format_valid"], m["agreement"], d, b, sigma, weights)
                     for d, b in zip(m["D_hk"][str(h)], base)]
    return out


def reward_options(rows: list[dict], to: int, h: int, sigma: float = SIGMA) -> dict:
    """Per weight mix: mean reward per move, and teacher_reply vs each other move (share of states where the
    teacher's commands score higher on average over K, the mean gap, and the SNR of one K=1 evaluation)."""
    out = {}
    for opt, w in REWARD_OPTIONS.items():
        per_move: dict = {}
        noise: list = []
        pairs: dict = {}
        for r in rows:
            rw = move_rewards(r, to, h, w, sigma)
            for name, xs in rw.items():
                per_move.setdefault(name, []).append(st.mean(xs))
                if len(xs) > 1:
                    noise.append(st.stdev(xs))
            if "teacher_reply" not in rw:
                continue
            for name, xs in rw.items():
                if name != "teacher_reply":
                    pairs.setdefault(name, []).append(st.mean(rw["teacher_reply"]) - st.mean(xs))
        sig = math.sqrt(st.mean([x * x for x in noise])) if noise else 0.0
        out[opt] = {"weights": w, "mean_reward": {k: round(st.mean(v), 3) for k, v in sorted(per_move.items())},
                    "reward_noise_std_rms_k1": round(sig, 3)}
        for name, ds in sorted(pairs.items()):
            out[opt][f"teacher_reply_vs_{name}"] = {
                "states": len(ds), "share_teacher_higher": round(sum(1 for d in ds if d > 1e-9) / len(ds), 3),
                "share_equal": round(sum(1 for d in ds if abs(d) <= 1e-9) / len(ds), 3),
                "mean_gap": round(st.mean(ds), 3),
                "snr_k1": round(st.mean(abs(d) for d in ds) / (math.sqrt(2) * sig), 2) if sig > 0 else None}
    return out


def summarize(rows: list[dict], takeovers: list[int], k: int) -> dict:
    summ = {}
    others = sorted({m for r in rows for run in r["runs"].values() for m in run
                     if isinstance(run[m], dict) and m not in ("teacher", "wait")})
    for to in takeovers:
        for h in HORIZONS:
            hk = str(h)
            deltas, d0, std_t, std_w, wins = [], [], [], [], 0
            for r in rows:
                run = r["runs"][str(to)]
                t, w = run["teacher"][hk], run["wait"][hk]
                std_t.append(st.stdev(t) if len(t) > 1 else 0.0)
                std_w.append(st.stdev(w) if len(w) > 1 else 0.0)
                deltas.append(st.mean(t) - st.mean(w))
                d0.append(t[0] - w[0])
                wins += any(abs(x) >= 2000 for x in t + w)
            sigma_noise = math.sqrt(st.mean([s * s for s in std_t + std_w]))   # RMS per-eval std
            absd = [abs(x) for x in deltas]
            summ[f"to{to}_h{h}"] = {
                "takeover": to, "horizon": h, "states": len(rows),
                "noise_std_rms": round(sigma_noise, 1), "noise_std_median": round(st.median(std_t + std_w), 1),
                "mean_abs_delta": round(st.mean(absd), 1), "median_abs_delta": round(st.median(absd), 1),
                "p75_abs_delta": round(pct(absd, 0.75), 1), "p90_abs_delta": round(pct(absd, 0.9), 1),
                "mean_delta_teacher_minus_wait": round(st.mean(deltas), 1),
                "share_teacher_better": round(sum(1 for x in deltas if x > 0) / len(deltas), 3),
                "share_delta0_salt0": round(sum(1 for x in d0 if x == 0) / len(d0), 3),
                # one K=1 evaluation of a difference has noise sqrt(2)*sigma
                "snr_k1": round(st.mean(absd) / (math.sqrt(2) * sigma_noise), 2) if sigma_noise > 0 else None,
                "snr_k4": round(st.mean(absd) / (math.sqrt(2) * sigma_noise / 2), 2) if sigma_noise > 0 else None,
                "states_with_abs_D_ge_2000": wins,
            }
            for o in ["wait"] + others:
                summ[f"to{to}_h{h}"][f"teacher_vs_{o}"] = contrast(rows, to, h, o)
        if any(r.get("moves", {}).get(str(to), {}).get("teacher_reply") for r in rows):
            summ[f"to{to}_h{HORIZONS[0]}"]["reward_options"] = reward_options(rows, to, HORIZONS[0])
    ms = {}
    for to in takeovers:
        ms[f"to{to}_ms_per_request_k{k}"] = round(st.mean([r["runs"][str(to)]["ms_teacher"] for r in rows]
                                                         + [r["runs"][str(to)]["ms_wait"] for r in rows]), 1)
    ms["ms_k1_clone_mean"] = round(st.mean(r["ms_k1_clone"] for r in rows), 1)
    ms["ms_restore_clone_mean"] = round(st.mean(r["ms_restore_clone"] for r in rows), 1)
    rep = [r for r in rows if "ms_restore_replay" in r]
    if rep:
        ms["ms_restore_replay_mean"] = round(st.mean(r["ms_restore_replay"] for r in rep), 1)
        ms["ms_k1_replay_mean"] = round(st.mean(r["ms_k1_replay"] for r in rep), 1)
        ms["replay_states"] = len(rep)
        ms["replay_equals_clone"] = all(r["replay_equal"] for r in rep)
        ms["mean_tick_replay_states"] = round(st.mean(r["tick"] for r in rep))
    ms["repeat_identical"] = all(r["repeat_equal"] for r in rows)
    refd = [abs(r["ref_via_reply"]["D_hk"][str(HORIZONS[-1])][0] - r["runs"][str(takeovers[0])]["teacher"][str(HORIZONS[-1])][0]) for r in rows]
    ms["ref_via_reply_vs_baseline_mean_abs_diff_h%d" % HORIZONS[-1]] = round(st.mean(refd), 1)
    ms["ref_via_reply_identical_share"] = round(sum(1 for x in refd if x == 0) / len(refd), 3)
    ms["ref_via_reply_accepted_frac_mean"] = round(st.mean(r["ref_via_reply"]["accepted_frac"] for r in rows), 3)
    return {"by_setting": summ, "cost": ms}


def main(argv=None) -> int:
    global HORIZONS
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("pool_dir")
    ap.add_argument("--n", type=int, default=200)
    ap.add_argument("--k", type=int, default=4)
    ap.add_argument("--takeovers", default="10,100")
    ap.add_argument("--horizons", default=",".join(map(str, HORIZONS)), help="ticks after T at which D is read")
    ap.add_argument("--procs", type=int, default=8)
    ap.add_argument("--replay-timing", type=int, default=24, help="states that also time a full replay restore")
    ap.add_argument("--bad-moves", action="store_true", help="also score deliberately poor moves (suicide, stop_workers) "
                                                             "and the reward options")
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--out", required=True)
    a = ap.parse_args(argv)
    HORIZONS = sorted({int(x) for x in a.horizons.split(",")})
    pool_dir = Path(a.pool_dir)
    rows = [json.loads(x) for x in open(pool_dir / "pool.jsonl") if x.strip()]
    items = phase_sample(rows, a.n, random.Random(a.seed))
    takeovers = [int(x) for x in a.takeovers.split(",")]
    t0 = time.time()
    results = []
    with BranchPool(a.procs, log_path=str(Path(a.out).with_suffix(".godot.log"))) as pool:
        with ThreadPoolExecutor(a.procs) as ex:
            futs = [ex.submit(run_state, pool, it, pool_dir, a.k, takeovers, i < a.replay_timing, a.bad_moves) for i, it in enumerate(items)]
            for i, f in enumerate(futs):
                results.append(f.result())
                if (i + 1) % 4 == 0:
                    print(f"{i + 1}/{len(futs)} states, {time.time() - t0:.0f}s", file=sys.stderr)
    s = summarize(results, takeovers, a.k)
    s["wall_s"] = round(time.time() - t0, 1)
    s["procs"] = a.procs
    s["k"] = a.k
    s["horizons"] = HORIZONS
    s["phases"] = {p: sum(1 for r in results if r["phase"] == p) for p in ("early", "mid", "late")}
    Path(a.out).parent.mkdir(parents=True, exist_ok=True)
    Path(a.out).write_text(json.dumps({"summary": s, "states": results}, indent=1) + "\n")
    print(json.dumps(s, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
