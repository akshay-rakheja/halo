"""Python side of the Neon Brass GRPO branch server (game/runner/branch_server.gd). Stdlib only.

One BranchClient owns one long-lived headless Godot process and talks JSON lines to it; it restarts
the process after a crash or a timeout. BranchPool spreads requests over several processes, keeping
each source match on the same process so its snapshot cache hits. score() turns one model reply for
one pool item into the server's D plus the reply's intent agreement with the teacher; reward()
combines them into the scalar GRPO objective (weights configurable, Scorer(weights=...)):

    0.2 * format_valid + 0.5 * agreement + 0.3 * game
      format_valid = parsed_ok * accepted_frac          (the sim's own accept/reject of the calls)
      agreement    = intent-set F1 vs the teacher's reference (halo_task/score.py, the offline eval metric)
      game         = sigmoid((D_model - D_baseline) / sigma)

where D_baseline is the seat's own scripted (teacher) move at the same state, latency and horizon.

    from branch_client import BranchPool, Scorer
    pool = BranchPool(n=4)                       # godot from $NB_GODOT or PATH, game dir from $NB_GAME_DIR
    sc = Scorer(pool, pool_dir="path/to/pool")   # resolves item["match"] relative to the pool file
    r = sc.reward(item, reply_text, latency_ticks=40)   # -> float, sc.last holds the details

Contract and measured numbers: docs/grpo_env.md.
"""
from __future__ import annotations

import itertools
import json
import math
import os
import queue
import shutil
import subprocess
import sys
import threading
import time
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "halo_task"))
import gemma4_calls  # noqa: E402

# The game repo keeps game/ beside harness/; the Halo submission copy keeps it beside grpo_env/.
DEFAULT_GAME_DIR = next((d for d in (HERE.parent.parent / "game", HERE.parent / "game") if (d / "project.godot").is_file()),
                        HERE.parent.parent / "game")
SERVER_SCRIPT = "res://runner/branch_server.gd"
# The playback server (scripted sources as above, plus model games played back: branch_playback.gd); res:// paths are
# relative to the game dir, so this one needs harness/ beside game/ (the repo layout, or a git archive of it).
PLAYBACK_SERVER_SCRIPT = "res://../harness/grpo_env/branch_server_pb.gd"


def server_script(explicit: str | None = None) -> str:
    """The branch server script a client starts: explicit, else $NB_BRANCH_SERVER, else runner/branch_server.gd."""
    return explicit or os.environ.get("NB_BRANCH_SERVER") or SERVER_SCRIPT

# Defaults from the noise study (docs/grpo_env.md).
DEFAULT_HORIZON = 600
DEFAULT_SIGMA = 150.0
DEFAULT_TAKEOVER = 100
DEFAULT_WEIGHTS = {"format": 0.2, "agreement": 0.5, "game": 0.3}


class BranchError(RuntimeError):
    pass


def sigmoid(x: float) -> float:
    if x >= 0:
        return 1.0 / (1.0 + math.exp(-x))
    z = math.exp(x)
    return z / (1.0 + z)


def _unit(x: float) -> float:
    return min(max(float(x), 0.0), 1.0)


def objective(format_valid: float, agreement: float, d_model: float, d_baseline: float,
              sigma: float = DEFAULT_SIGMA, weights: dict | None = None) -> float:
    """The scalar reward: w_format*format_valid + w_agreement*agreement + w_game*sigmoid((D_model - D_baseline)/sigma).
    format_valid and agreement are clamped to [0, 1]; with weights summing to 1 the reward is in [0, 1]."""
    w = {**DEFAULT_WEIGHTS, **(weights or {})}
    return w["format"] * _unit(format_valid) + w["agreement"] * _unit(agreement) \
        + w["game"] * game_term(d_model, d_baseline, sigma)


def game_term(d_model: float, d_baseline: float, sigma: float = DEFAULT_SIGMA) -> float:
    return sigmoid((float(d_model) - float(d_baseline)) / max(float(sigma), 1e-9))


_AGREE: dict = {}


def agreement(item: dict, native_calls: list[dict], reply_text: str = "") -> float | None:
    """Intent-set F1 of the reply's valid calls vs the item's reference decision (halo_task/score.py, the same
    function the offline eval uses); None when the item has no state / reference to compare with."""
    if "state" not in item or "reference_intent" not in item:
        return None
    if "score" not in _AGREE:
        import score as nb_score   # halo_task/score.py (stdlib)
        _AGREE["score"] = nb_score
    nb_score = _AGREE["score"]
    rs = nb_score.item_ruleset(item)   # v2 items validate against the 14 v2 tools (research)
    if rs not in _AGREE:
        _AGREE[rs] = nb_score.tools_by_name(nb_score.load_tools(rs))
    msg = {"content": reply_text, "tool_calls": [{"function": c} for c in native_calls] or None}
    return float(nb_score.score_item(item, msg, _AGREE[rs])["agreement"])


def split_reply(reply) -> dict:
    """Model output -> what the game's LLM path receives: {"reply": content, "native_calls": [...], "bad": n}.

    `reply` is raw text (Gemma 4 native `<|tool_call>call:NAME{...}<tool_call|>` calls are parsed out the
    way llama-server / backend_hf do it; other formats - <tool_call> JSON, fenced or bare JSON - stay in
    the text for the game's own parser), or an OpenAI-style message {"content", "tool_calls"}."""
    if isinstance(reply, dict):
        calls, bad = [], int(reply.get("unparsed_native", 0))
        for tc in reply.get("tool_calls") or []:
            fn = tc.get("function", tc)
            args = fn.get("arguments", {})
            if isinstance(args, str):
                try:
                    args = json.loads(args) if args.strip() else {}
                except json.JSONDecodeError:
                    args = None
            if isinstance(fn.get("name"), str) and isinstance(args, dict):
                calls.append({"name": fn["name"], "arguments": args})
            else:
                bad += 1
        return {"reply": str(reply.get("content") or ""), "native_calls": calls, "bad": bad}
    text = str(reply or "")
    native = gemma4_calls.parse(text)
    if not native:
        return {"reply": text, "native_calls": [], "bad": 0}
    calls = [{"name": n, "arguments": a} for n, a in native if a is not None]
    return {"reply": gemma4_calls.visible_text(text), "native_calls": calls, "bad": sum(1 for _, a in native if a is None)}


def find_godot() -> str:
    g = os.environ.get("NB_GODOT") or shutil.which("godot") or shutil.which("godot4")
    if not g:
        raise BranchError("no Godot binary: set NB_GODOT or put godot on PATH")
    return g


class BranchClient:
    """One Godot branch-server process. Not thread-safe on its own; BranchPool locks per client."""

    def __init__(self, godot: str | None = None, game_dir: str | Path | None = None, timeout_s: float = 120.0,
                 start_timeout_s: float = 60.0, log_path: str | None = None, env: dict | None = None,
                 script: str | None = None):
        self.godot = godot or find_godot()
        self.script = server_script(script)
        self.game_dir = str(game_dir or os.environ.get("NB_GAME_DIR") or DEFAULT_GAME_DIR)
        self.timeout_s = timeout_s
        self.start_timeout_s = start_timeout_s
        self.log_path = log_path
        self.env = env
        self.proc: subprocess.Popen | None = None
        self._q: queue.Queue = queue.Queue()
        self._ids = itertools.count(1)
        self.restarts = 0
        self.lock = threading.Lock()

    # -- process
    def start(self) -> None:
        self.close()
        env = dict(os.environ)
        env.setdefault("NB_GIT_SHA", "branch_server")
        if self.env:
            env.update(self.env)
        err = open(self.log_path, "a") if self.log_path else subprocess.DEVNULL
        self.proc = subprocess.Popen([self.godot, "--headless", "--path", self.game_dir, "-s", self.script],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err, text=True,
                                     bufsize=1, env=env)
        self._q = queue.Queue()
        threading.Thread(target=self._reader, args=(self.proc, self._q), daemon=True).start()
        msg = self._wait(lambda m: m.get("type") == "ready", self.start_timeout_s)
        if msg is None:
            self.close()
            raise BranchError("branch server did not start (see log %s)" % (self.log_path or "-"))

    @staticmethod
    def _reader(proc: subprocess.Popen, q: queue.Queue) -> None:
        try:
            for line in proc.stdout:
                line = line.strip()
                if not line.startswith("{"):
                    continue   # Godot banner / warnings
                try:
                    q.put(json.loads(line))
                except json.JSONDecodeError:
                    continue
        except (ValueError, OSError):
            pass       # stdout closed by close()
        q.put(None)   # EOF: process died

    def _wait(self, pred, timeout: float):
        end = time.monotonic() + timeout
        while True:
            left = end - time.monotonic()
            if left <= 0:
                return None
            try:
                m = self._q.get(timeout=left)
            except queue.Empty:
                return None
            if m is None:
                return None
            if pred(m):
                return m

    def alive(self) -> bool:
        return self.proc is not None and self.proc.poll() is None

    def close(self) -> None:
        p, self.proc = self.proc, None
        if p is None:
            return
        try:
            if p.poll() is None:
                p.stdin.write('{"cmd":"quit"}\n')
                p.stdin.flush()
                p.wait(timeout=5)
        except Exception:
            pass
        if p.poll() is None:
            p.kill()
            p.wait()
        for stream in (p.stdin, p.stdout):
            try:
                stream.close()
            except Exception:
                pass

    # -- requests
    def request(self, req: dict, timeout_s: float | None = None, retries: int = 1) -> dict:
        """Send one request, wait for its response. On timeout or a dead process the server is
        restarted (its snapshot cache is lost) and the request retried `retries` times."""
        last = "?"
        for _ in range(retries + 1):
            if not self.alive():
                if self.proc is not None:
                    self.restarts += 1
                self.start()
            rid = next(self._ids)
            msg = dict(req, id=rid)
            try:
                self.proc.stdin.write(json.dumps(msg, separators=(",", ":")) + "\n")
                self.proc.stdin.flush()
            except (BrokenPipeError, OSError) as e:
                last = f"write failed: {e}"
                self.close()
                continue
            resp = self._wait(lambda m: m.get("id") == rid, timeout_s or self.timeout_s)
            if resp is not None:
                return resp
            last = "timeout" if self.alive() else "server died"
            self.restarts += 1
            self.close()
        raise BranchError(f"branch request failed: {last}")


class BranchPool:
    """n branch-server processes; a source match always goes to the same process (cache locality)."""

    def __init__(self, n: int = 1, **kw):
        self.clients = [BranchClient(**kw) for _ in range(max(1, n))]

    def client_for(self, match: str) -> BranchClient:
        return self.clients[zlib.crc32(match.encode()) % len(self.clients)]

    def request(self, req: dict, **kw) -> dict:
        c = self.client_for(str(req.get("match", "")))
        with c.lock:
            return c.request(req, **kw)

    def close(self) -> None:
        for c in self.clients:
            c.close()

    def __enter__(self):
        return self

    def __exit__(self, *a):
        self.close()


def resolve_match(item: dict, pool_dir: str | Path | None = None) -> str:
    """Absolute path of an item's source match: item["match"] relative to pool_dir (or $NB_POOL_DIR)."""
    m = Path(item["match"])
    if m.is_absolute():
        return str(m)
    base = pool_dir or os.environ.get("NB_POOL_DIR") or "."
    return str((Path(base) / m).resolve())


class Scorer:
    """score()/reward() for pool items, with the baseline D cached per (state, latency, horizon, ...).
    Concurrent callers asking for the same baseline wait for one request instead of each sending one."""

    def __init__(self, pool: BranchPool, pool_dir: str | Path | None = None, horizon: int = DEFAULT_HORIZON,
                 sigma: float = DEFAULT_SIGMA, takeover_ticks: int = DEFAULT_TAKEOVER, k: int = 1, salt: int = 0,
                 baseline_same_latency: bool = True, weights: dict | None = None, baseline_latency_ticks: int = -1,
                 takeover_after_latency: bool = False):
        """baseline_latency_ticks >= 0: the teacher baseline always applies at that latency (one baseline per state,
        whatever the reply's latency), so a reply charged its own generation time (the env's latency switch) is compared
        with a teacher that answers in that fixed time; -1 (default): the baseline uses the reply's latency
        (baseline_same_latency) or 0. takeover_after_latency: the seat's bot takes over takeover_ticks after the
        reply's commands apply (decision tick + latency + takeover_ticks) instead of after the decision tick; with a
        latency-charged reply this stands in for the model's own next decision cycle (wait, then its next latency), so a
        fast do-nothing reply does not hand the seat to the instant scripted bot sooner than a slower real move."""
        self.pool = pool
        self.pool_dir = pool_dir
        self.horizon = horizon
        self.sigma = sigma
        self.takeover_ticks = takeover_ticks
        self.k = k
        self.salt = salt
        self.baseline_same_latency = baseline_same_latency
        self.baseline_latency_ticks = int(baseline_latency_ticks)
        self.takeover_after_latency = bool(takeover_after_latency)
        self.weights = {**DEFAULT_WEIGHTS, **(weights or {})}
        unknown = set(self.weights) - set(DEFAULT_WEIGHTS)
        if unknown or any(v < 0 for v in self.weights.values()):
            raise ValueError(f"weights take non-negative {sorted(DEFAULT_WEIGHTS)}, got {self.weights}")
        self._base: dict = {}
        self._base_inflight: dict = {}
        self._base_lock = threading.Lock()
        self.last: dict = {}

    def _req(self, item: dict, latency_ticks: int) -> dict:
        return {"match": resolve_match(item, self.pool_dir), "tick": int(item["tick"]), "player": int(item["player"]),
                "latency_ticks": int(latency_ticks), "horizon": self.horizon, "k": self.k, "salt": self.salt,
                "takeover_ticks": self.takeover_ticks + (int(latency_ticks) if self.takeover_after_latency else 0),
                "advisor_pick": bool((item.get("prompt_opts") or {}).get("advisor_pick", False)),
                "max_commands": int((item.get("prompt_opts") or {}).get("max_commands", 12))}

    def baseline(self, item: dict, latency_ticks: int = 0) -> dict:
        if self.baseline_latency_ticks >= 0:
            lat = self.baseline_latency_ticks
        else:
            lat = int(latency_ticks) if self.baseline_same_latency else 0
        key = (item["id"], lat, self.horizon, self.takeover_ticks, self.takeover_after_latency, self.k, self.salt)
        while True:
            with self._base_lock:
                if key in self._base:
                    return self._base[key]
                ev = self._base_inflight.get(key)
                if ev is None:
                    ev = self._base_inflight[key] = threading.Event()
                    break
            ev.wait()   # another caller is fetching it; on its failure the loop retries the fetch here
        try:
            resp = self.pool.request(dict(self._req(item, lat), baseline=True))
            if "error" in resp:
                raise BranchError(resp["error"])
            with self._base_lock:
                self._base[key] = resp
            return resp
        finally:
            with self._base_lock:
                self._base_inflight.pop(key, None)
            ev.set()

    def score(self, item: dict, reply_text, latency_ticks: int = 0) -> dict:
        """Server response for the reply, plus "bad" (unparsable native calls), "accepted_frac" over all calls
        including unparsable ones, and "agreement" (intent F1 vs the item's reference; None without one)."""
        sp = split_reply(reply_text)
        resp = self.pool.request(dict(self._req(item, latency_ticks), reply=sp["reply"], native_calls=sp["native_calls"]))
        if "error" in resp:
            raise BranchError(resp["error"])
        n = int(resp.get("n_calls", 0))
        resp["bad"] = sp["bad"]
        if sp["bad"]:
            resp["accepted_frac"] = float(resp.get("accepted_frac", 0.0)) * n / (n + sp["bad"])
        resp["agreement"] = agreement(item, sp["native_calls"], sp["reply"])
        return resp

    def evaluate(self, item: dict, reply_text, latency_ticks: int = 0) -> dict:
        """{"reward", "format_valid", "agreement", "game", "D_model", "D_baseline", "model", "baseline"}; thread-safe."""
        m = self.score(item, reply_text, latency_ticks)
        b = self.baseline(item, latency_ticks)
        parts = {"format_valid": float(bool(m.get("parsed"))) * _unit(m.get("accepted_frac", 0.0)),
                 "agreement": float(m["agreement"] or 0.0),
                 "game": game_term(m["D"], b["D"], self.sigma)}
        r = objective(parts["format_valid"], parts["agreement"], m["D"], b["D"], self.sigma, self.weights)
        return {"reward": r, **parts, "D_model": m["D"], "D_baseline": b["D"], "model": m, "baseline": b}

    def reward(self, item: dict, reply_text, latency_ticks: int = 0) -> float:
        self.last = self.evaluate(item, reply_text, latency_ticks)
        return self.last["reward"]


_default: dict = {}


def _scorer(**kw) -> Scorer:
    if "scorer" not in _default:
        _default["scorer"] = Scorer(BranchPool(int(os.environ.get("NB_BRANCH_PROCS", "1"))), **kw)
    return _default["scorer"]


def score(item: dict, reply_text, latency_ticks: int = 0, **kw) -> dict:
    """Module-level convenience over a lazily created single-process Scorer (kw go to Scorer)."""
    return _scorer(**kw).score(item, reply_text, latency_ticks)


def reward(item: dict, reply_text, latency_ticks: int = 0, **kw) -> float:
    return _scorer(**kw).reward(item, reply_text, latency_ticks)
