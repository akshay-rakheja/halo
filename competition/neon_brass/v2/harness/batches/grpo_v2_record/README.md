# GRPO v2 data and environment record (#50)

Environmental GRPO on ruleset v2 decisions. One episode is one decision. The branch service restores the match at that
decision in headless Godot, applies the reply after its Mac latency, plays 600 ticks, and scores the position against
the seat's scripted teacher (the hard bot). The data files are too big for git. They live under
`traces/grpo_v2_build/` (git-ignored, gzipped) and on the Modal volume `nb-runs` at `/data/grpo_v2/train.jsonl`. This
directory keeps their hashes (`SHA256SUMS`) and every report.

Prep only so far: no GPU has run. The launcher and configs are in halo-private on `work`:
`competition/neon_brass/modal/nb_grpo_modal.py`, `grpo-v2{a,b}-modal-e2b.yaml`, `launch_grpo_v2.sh`, `stage_lane.sh`.

## Pool

Training seeds only. No eval seeds (900000–909999) and no dev seeds (950000–959999); both builders refuse them. No
states before tick 600.

**A, scripted hard player** (`traces/hardbot_v2f_a`, `traces/hardbot_v2f_b`; 200 games, seeds 970000–970049, SFT v2f's
source):
- Command: `build_pool.py traces/hardbot_v2f_a traces/hardbot_v2f_b --per-match 12 --min-tick 600 --ruleset v2 --procs 4 --seed 0`.
- Result: 2,400 states (early 837 / mid 836 / late 727).
- Every one is restored by replay and checked against the trace: 2,321 hash checkpoints verified, and the placement
  set matches the observation.

**B, the model's own games, played back** (`traces/dagger_v2e_student`; 60 games of SFT v2d, seeds 940000–940014):
- `branch_core.load_source` refuses LLM seats ("only scripted-vs-scripted matches restore deterministically"). The
  model's replies cannot be recomputed in Godot.
- `harness/grpo_env/branch_playback.gd` restores them the way `harness/dagger/takeover_v2.gd` does:
  - The LLM seat replays its recorded decisions (commands and latency) while the scripted opponent plays live.
  - The game's hash checkpoints are checked on the way.
  - At the decision tick, the seat is handed to a fresh scripted hard bot, the teacher. Its commands at that state are
    the row's reference.
- `branch_server_pb.gd` is `branch_server.gd` on that core. Scripted sources restore exactly as before; there is no
  change under `game/`.
- Command: `build_pool_pb.py traces/dagger_v2e_student --per-match 20 --min-tick 600 --procs 3 --seed 0 --code-sha <HEAD>`.
- Result: 1,200 states (early 589 / mid 585 / late 26).
- 1,920 restores were made and 450 checkpoints verified, with 0 errors. The placement sets match the student's own
  observation.
- Prompt and observation are the student's. `latency_prompt_tokens` is the student's processed prompt tokens.
- B's states are what the model itself reaches, which SFT v2f never saw. A fresh teacher has no notes or memory of
  the game so far. Its first move from a mid-game state is the label.

## Rows (`rows_v2.py`)

| step | A | B | total |
|---|---|---|---|
| pool states | 2,400 | 1,200 | 3,600 |
| exact self-dedupe on the user prompt | 2,021 | 1,200 | 3,221 |
| dedupe vs eval and dev items, exact and near | 1,252 | 1,197 | **2,449** |

- The eval/dev dedupe ran `dedupe.py train --near` against six files:
  - `eval_items_v2_build/items/pool_clean.jsonl`
  - `eval_v2.jsonl` (ff26cdee…, the judged file)
  - `eval_v2_dupes_d2c40637.jsonl`
  - `fresh_seed7.jsonl`
  - `dev_items_v2_build/items/pool_clean.jsonl`
  - `dev_v2.jsonl`
- It dropped 772 rows: 734 exact, 38 near (`dedupe_eval_dev.json.gz`).
- Scripted games on seeds that share a map reach byte-identical states, as the SFT v2f record found.
- The 2,449 rows: early 638 / mid 1,058 / late 753; suits 1,231 / hackers 1,218; 54 wait-only references.
- One system prompt (c2e832be…, the rules-only prompt that SFT v2f and the eval use).
- sha256 fa9da04f…dbe42 (`manifest.json`).
- **Token lengths** (Gemma 4 tokenizer, system + tools_v2 + user with the generation prompt):
  - median 6,341, p95 6,751, max 6,884;
  - plus 512 completion tokens that is 7,396, under vLLM's 8,192 (`token_lengths.log`).
- If the start model is a v2f checkpoint, it trained on A's games (other turns, same seeds). Its agreement on A rows
  starts high, so most of the agreement signal will come from B.

## Reward

`reward = w_f * format_valid + w_a * agreement + w_g * sigmoid((D_reply - D_teacher) / 150)`, with D = V(me) − V(enemy)
at T + 600.

| mix | format | agreement | game |
|---|---|---|---|
| a | 0.2 | 0.1 | 0.7 |
| b | 0.2 | 0.5 | 0.3 |

**Latency** (new, on by default in both configs): `nb_env.py latency_model: mac` charges the reply its Mac generation
time as game ticks:
- `latency_ms = 83.6 + 2.43 × processed prompt tokens + 47.5 × completion tokens`, as `harness/cloud/latency_proxy.py`
  computes it;
- prompt tokens are the row's `latency_prompt_tokens`, or 0.452 × user-turn chars, fitted on 1,027 student decisions;
- `ceil(ms / 50)` ticks.

Before this, the env charged nothing (`ms_per_token` 0).

Two more service settings, both new:
- `takeover_after_latency 1`: the teacher takes over 100 ticks after the reply's commands land, not at T + 100.
  Without it, a fast wait handed the seat to the instant bot sooner than a slower real move, so the reward favoured
  waiting.
- `baseline_latency_ticks 0`: the teacher baseline answers at latency 0 (one baseline per state).

## Probe: 20 pool states (10 A, 10 B; `probe_ids.txt`), four fixed replies, `reward_probe.py`

Mean reward per reply, with Mac latency on:

| reply | mix a | mix b |
|---|---|---|
| teacher's own move | 0.622 | 0.837 |
| wait(20) | 0.545 | 0.348 |
| invalid call | 0.345 | 0.148 |
| empty | 0.349 | 0.150 |

- **Ranking:**
  - Teacher's move > wait: mix a 16/20 states, mix b 20/20.
  - Wait > invalid and wait > empty: 20/20 under both.
  - Invalid vs empty: a tie in practice. The env never grades an empty reply anyway: it ends truncated with objective 0.
- **The game term barely separates.** Teacher − wait on the game term:

  | setting | mean | teacher better |
  |---|---|---|
  | Mac latency | −0.029 | 8/20 |
  | k=4 reseeded rollouts | −0.025 | 7/20 |
  | no latency | +0.005 | 9/20 |

  - The same reply applied ~100 ticks later moves the term by sd 0.16–0.18. That is larger than the differences it
    should detect.
  - At a 600-tick horizon with the teacher taking over 100 ticks after the reply, the teacher's move is worth about
    what the bot would do anyway after a wait. The game term guards against moves that lose material within 600 ticks.
    It does not reward good ones.
  - Under mix a, 70% of the reward goes to that term, and the latency in it pushes toward shorter replies.
  - Mix b ranks every state correctly and pays for what the judged decision eval scores: the hard player is the
    reference on 225 of its 300 items. **Mix b is the probe's pick.** Mix a was the brief's default.
- **Linux = Mac:**
  - The same 80 scored replies on a Modal CPU container (`harness/cloud/modal_grpo_prep.py`; Godot 4.7.2 official Linux
    build, sha512 and `--version` checked) gave identical D_model, D_baseline, latency, format, agreement, reward and
    winner, 80/80 (`probe_linux.json` vs `probe_mac.jsonl`).
  - The branch selftest there gave 68 passed, 0 failed (v1 25, v2 43).
  - A scored reply takes 7.5 s per Godot process on Linux (4 processes) and 3.2 s on the Mac (3 processes).

Files: `probe_mac.jsonl` (latency on, the run's settings), `probe_mac_nolatency.jsonl`, `probe_mac_k4.jsonl`,
`probe_linux.json`.

## Rebuild

```
python3 harness/grpo_env/build_pool.py traces/hardbot_v2f_a traces/hardbot_v2f_b --out-dir POOLS/hb_v2f \
    --per-match 12 --min-tick 600 --ruleset v2 --procs 4 --seed 0
python3 harness/grpo_env/build_pool_pb.py traces/dagger_v2e_student --out-dir POOLS/pb_v2e --per-match 20 \
    --min-tick 600 --procs 3 --seed 0 --code-sha <commit>
E=traces/eval_items_v2_build/items D=traces/dev_items_v2_build/items
python3 harness/grpo_env/rows_v2.py --pool hardbot_v2f=POOLS/hb_v2f --pool student_v2e=POOLS/pb_v2e --out-dir ROWS \
    --against $E/pool_clean.jsonl $E/eval_v2.jsonl $E/eval_v2_dupes_d2c40637.jsonl $E/fresh_seed7.jsonl \
    $D/pool_clean.jsonl $D/dev_v2.jsonl
python3 harness/grpo_env/reward_probe.py --rows PROBE_ROWS --n 20 --seed 0 --procs 3 \
    --server-script res://../harness/grpo_env/branch_server_pb.gd --baseline-latency-ticks 0 \
    --takeover-after-latency 1 --w-format 0.2 --w-agreement 0.1 --w-game 0.7 [--latency none] [--k 4]
NB_CODE=<git archive export> NB_ROWS=PROBE_ROWS MODAL_IMAGE_BUILDER_VERSION=2025.06 \
    uvx modal run --profile rhdeck harness/cloud/modal_grpo_prep.py --n 20 --seed 0
```

The checkpoint pick is fixed in `harness/batches/dev_grpo_v2_ckpt.json` before any result.
