"""A node-local scoring service over the branch server, for GRPO trainers with many env actors. Stdlib only.

Why a service: the trainer spreads the G completions of one prompt over different actors (Halo's rollout manager
round-robins episodes), so a Godot process per actor would restore every state G times. One service per node owns
the Godot processes (BranchPool, a source match always on the same process) and the teacher-baseline cache, so all
G replies to a state reach the process that already holds that state's snapshot: one restore per group, the other
requests cost a clone (docs/grpo_env.md: 12-18 ms vs ~2 s for a replay restore).

    python3 branch_service.py serve --port 8765 --procs 8 --work-dir /tmp/nb_branch     # foreground
    python3 branch_service.py setup  --work-dir /tmp/nb_branch    # Godot (downloaded on Linux if absent) + import
    python3 branch_service.py selftest --work-dir /tmp/nb_branch  # setup, then game/runner/branch_selftest.gd
    python3 branch_service.py probe --rows grpo.jsonl --n 20      # teacher / wait / blunder replies, D per reply

From Python (an env actor): url = ensure_service(ServiceConfig(...)) starts the service once per node (a file lock
makes concurrent callers wait for one spawn) and checks that a running one has the same reward settings;
ServiceClient(url).score(item, reply, latency_ticks) returns {"reward", "format_valid", "agreement", "game",
"D_model", "D_baseline", ...}.

Items carry their source match inline (item["source"], the pool's sources/<match>.source.json, ~1 KB) so a
dataset row is self-contained; the service writes it under work_dir/sources/ and points item["match"] at it.

Godot: $NB_GODOT, else godot/godot4 on PATH, else on Linux the 4.7.2 editor binary is downloaded into work_dir.
Game dir: $NB_GAME_DIR or branch_client.DEFAULT_GAME_DIR; if it has no .godot/ import cache and is not writable it is
copied into work_dir first, then `godot --headless --path DIR --import` runs once. HOME must be writable for Godot's
logs; an unwritable HOME is replaced by work_dir/home for the Godot processes.
"""
from __future__ import annotations

import argparse
import dataclasses
import fcntl
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import zipfile
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import branch_client as bc  # noqa: E402

GODOT_VERSION = "4.7.2"
GODOT_URLS = {
    "x86_64": f"https://github.com/godotengine/godot/releases/download/{GODOT_VERSION}-stable/"
              f"Godot_v{GODOT_VERSION}-stable_linux.x86_64.zip",
    "aarch64": f"https://github.com/godotengine/godot/releases/download/{GODOT_VERSION}-stable/"
               f"Godot_v{GODOT_VERSION}-stable_linux.arm64.zip",
}
DEFAULT_PORT = 8765
DEFAULT_WORK_DIR = os.path.join(tempfile.gettempdir(), "nb_branch")


@dataclasses.dataclass(frozen=True)
class ServiceConfig:
    """What a running service must agree on with its callers (checked by ensure_service), plus how to start one."""
    port: int = DEFAULT_PORT
    procs: int = 8
    work_dir: str = DEFAULT_WORK_DIR
    game_dir: str | None = None
    horizon: int = bc.DEFAULT_HORIZON
    takeover_ticks: int = bc.DEFAULT_TAKEOVER
    sigma: float = bc.DEFAULT_SIGMA
    k: int = 1
    w_format: float = bc.DEFAULT_WEIGHTS["format"]
    w_agreement: float = bc.DEFAULT_WEIGHTS["agreement"]
    w_game: float = bc.DEFAULT_WEIGHTS["game"]
    request_timeout_s: float = 180.0
    # -1: the teacher baseline applies at the reply's latency (as before); >= 0: always at this latency, so a reply
    # charged its own generation time is compared with a teacher answering in fixed time (one baseline per state).
    baseline_latency_ticks: int = -1
    # 1: the bot takes over takeover_ticks after the reply's commands apply (decision + latency + takeover_ticks), the
    # model's own next decision cycle; 0 (default): takeover_ticks after the decision, as before.
    takeover_after_latency: int = 0
    # The Godot server script (None: $NB_BRANCH_SERVER or runner/branch_server.gd); branch_client.PLAYBACK_SERVER_SCRIPT
    # also restores the model's own games (playback pool sources).
    server_script: str | None = None

    def reward_settings(self) -> dict:
        out = {"horizon": self.horizon, "takeover_ticks": self.takeover_ticks, "sigma": float(self.sigma), "k": self.k,
               "weights": {"format": float(self.w_format), "agreement": float(self.w_agreement),
                           "game": float(self.w_game)}}
        if self.baseline_latency_ticks >= 0:   # absent at the default, so a default service's settings are unchanged
            out["baseline_latency_ticks"] = int(self.baseline_latency_ticks)
        if self.takeover_after_latency:
            out["takeover_after_latency"] = True
        if self.server_script:
            out["server_script"] = self.server_script
        return out

    def argv(self) -> list[str]:
        out = []
        for f in dataclasses.fields(self):
            v = getattr(self, f.name)
            if v is not None:
                out += ["--" + f.name.replace("_", "-"), str(v)]
        return out


# --- setup: Godot binary and the game's import cache

def _writable(d: Path) -> bool:
    return d.is_dir() and os.access(d, os.W_OK | os.X_OK)


def ensure_godot(work_dir: Path) -> str:
    g = os.environ.get("NB_GODOT") or shutil.which("godot") or shutil.which("godot4")
    if g:
        return g
    if sys.platform != "linux" or platform.machine() not in GODOT_URLS:
        raise bc.BranchError("no Godot binary: set NB_GODOT or put godot on PATH")
    url = GODOT_URLS[platform.machine()]
    dest = work_dir / "godot"
    exe = dest / Path(url).name[: -len(".zip")]
    if not exe.is_file():
        dest.mkdir(parents=True, exist_ok=True)
        tmp = dest / "godot.zip.part"
        print(f"[branch_service] downloading {url}", flush=True)
        with urllib.request.urlopen(url, timeout=300) as r, open(tmp, "wb") as f:
            shutil.copyfileobj(r, f)
        with zipfile.ZipFile(tmp) as z:
            z.extractall(dest)
        tmp.unlink()
    exe.chmod(0o755)
    return str(exe)


def godot_env(work_dir: Path) -> dict:
    home = Path(os.environ.get("HOME") or "/nonexistent")
    if _writable(home):
        return {}
    alt = work_dir / "home"
    alt.mkdir(parents=True, exist_ok=True)
    return {"HOME": str(alt)}


def prepare_game_dir(godot: str, work_dir: Path, game_dir: str | None = None) -> Path:
    """A game dir with Godot's import cache (.godot/), copying it into work_dir first when it is read-only."""
    src = Path(game_dir or os.environ.get("NB_GAME_DIR") or bc.DEFAULT_GAME_DIR).resolve()
    if not (src / "project.godot").is_file():
        raise bc.BranchError(f"{src} is not a Godot project (no project.godot)")
    if (src / ".godot").is_dir():
        return src
    game = src
    if not _writable(src):
        game = work_dir / "game"
        shutil.rmtree(game, ignore_errors=True)
        shutil.copytree(src, game, ignore=shutil.ignore_patterns(".godot"))
    env = {**os.environ, **godot_env(work_dir)}
    t0 = time.monotonic()
    r = subprocess.run([godot, "--headless", "--path", str(game), "--import"], env=env, capture_output=True,
                       text=True, timeout=600)
    if not (game / ".godot").is_dir():
        raise bc.BranchError(f"godot --import made no .godot/ (exit {r.returncode}): {(r.stderr or r.stdout)[-2000:]}")
    print(f"[branch_service] imported {game} in {time.monotonic() - t0:.1f}s", flush=True)
    return game


def setup(work_dir: str | Path, game_dir: str | None = None) -> tuple[str, Path, dict]:
    wd = Path(work_dir)
    wd.mkdir(parents=True, exist_ok=True)
    godot = ensure_godot(wd)
    ver = subprocess.run([godot, "--headless", "--version"], capture_output=True, text=True, timeout=60).stdout.strip()
    if not ver.startswith(GODOT_VERSION):
        raise bc.BranchError(f"{godot} is Godot {ver!r}; the pool's hashes were recorded on {GODOT_VERSION}")
    return godot, prepare_game_dir(godot, wd, game_dir), godot_env(wd)


# --- the service

class Service:
    def __init__(self, cfg: ServiceConfig):
        self.cfg = cfg
        self.work_dir = Path(cfg.work_dir)
        godot, game, env = setup(self.work_dir, cfg.game_dir)
        self.game_dir = game
        (self.work_dir / "sources").mkdir(parents=True, exist_ok=True)
        (self.work_dir / "logs").mkdir(parents=True, exist_ok=True)
        script = bc.server_script(cfg.server_script)
        if script.startswith("res://../") and not (game.parent / script[len("res://../"):]).is_file():
            raise bc.BranchError(f"{script} is not beside the game dir {game} (a read-only game dir is copied into "
                                 f"work_dir without harness/: give the service a writable checkout)")
        self.pool = bc.BranchPool(cfg.procs, godot=godot, game_dir=game, timeout_s=cfg.request_timeout_s,
                                  env=env or None, script=script)
        for i, c in enumerate(self.pool.clients):
            c.log_path = str(self.work_dir / "logs" / f"godot_{i}.log")
        s = cfg.reward_settings()
        self.scorer = bc.Scorer(self.pool, horizon=s["horizon"], sigma=s["sigma"], takeover_ticks=s["takeover_ticks"],
                                k=s["k"], weights=s["weights"], baseline_latency_ticks=cfg.baseline_latency_ticks,
                                takeover_after_latency=bool(cfg.takeover_after_latency))
        starters = [threading.Thread(target=c.start) for c in self.pool.clients]
        for t in starters:
            t.start()
        for t in starters:
            t.join()
        if not all(c.alive() for c in self.pool.clients):
            raise bc.BranchError(f"not every branch server started; see {self.work_dir / 'logs'}")
        self.stats = Counter()
        self.ms_total = 0.0
        self._stats_lock = threading.Lock()
        self._src_lock = threading.Lock()

    def _materialize(self, item: dict) -> dict:
        src = item.get("source")
        if not src:
            return item
        path = self.work_dir / "sources" / f"{src['match_id']}.source.json"
        with self._src_lock:
            if not path.is_file():
                tmp = path.with_suffix(".tmp")
                tmp.write_text(json.dumps(src, separators=(",", ":")) + "\n")
                tmp.replace(path)
        return {**{k: v for k, v in item.items() if k != "source"}, "match": str(path)}

    def score(self, body: dict) -> dict:
        t0 = time.monotonic()
        item = self._materialize(body["item"])
        last = self.scorer.evaluate(item, body.get("reply", ""), int(body.get("latency_ticks", 0)))
        m, b = last["model"], last["baseline"]
        out = {"reward": last["reward"], "format_valid": last["format_valid"], "agreement": last["agreement"], "game": last["game"],
               "D_model": m["D"], "D_baseline": b["D"], "parsed": bool(m.get("parsed")),
               "accepted_frac": float(m.get("accepted_frac", 0.0)), "n_calls": int(m.get("n_calls", 0)),
               "bad": int(m.get("bad", 0)), "winner": m.get("winner", -1), "restore": m.get("restore", ""),
               "ms_restore": m.get("ms_restore", 0), "ms_server": m.get("ms", 0),
               "latency_ticks": int(body.get("latency_ticks", 0)),
               "baseline_latency_ticks": self.cfg.baseline_latency_ticks if self.cfg.baseline_latency_ticks >= 0
               else int(body.get("latency_ticks", 0))}
        with self._stats_lock:
            self.stats["requests"] += 1
            self.stats["restore_" + str(out["restore"] or "?")] += 1
            self.ms_total += (time.monotonic() - t0) * 1000
        return out

    def health(self) -> dict:
        with self._stats_lock:
            stats = dict(self.stats)
            stats["mean_ms"] = round(self.ms_total / max(1, self.stats["requests"]), 1)
        stats["godot_restarts"] = sum(c.restarts for c in self.pool.clients)
        return {"ok": True, "settings": self.cfg.reward_settings(), "procs": self.cfg.procs,
                "game_dir": str(self.game_dir), "stats": stats}


def _handler(service: Service):
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def _send(self, code: int, obj: dict) -> None:
            data = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path == "/health":
                self._send(200, service.health())
            else:
                self._send(404, {"error": "not found"})

        def do_POST(self):
            if self.path != "/score":
                self._send(404, {"error": "not found"})
                return
            try:
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
                self._send(200, service.score(body))
            except Exception as e:   # the env marks the episode invalid; the service keeps serving
                with service._stats_lock:
                    service.stats["errors"] += 1
                self._send(500, {"error": f"{type(e).__name__}: {e}"[:2000]})

        def log_message(self, *a):
            pass

    return H


def serve(cfg: ServiceConfig) -> None:
    service = Service(cfg)
    httpd = ThreadingHTTPServer(("127.0.0.1", cfg.port), _handler(service))
    httpd.daemon_threads = True
    print(f"[branch_service] serving on 127.0.0.1:{cfg.port}: {json.dumps(service.health())}", flush=True)
    try:
        httpd.serve_forever()
    finally:
        service.pool.close()


# --- callers

def _get(url: str, timeout: float = 5.0) -> dict | None:
    try:
        with urllib.request.urlopen(url + "/health", timeout=timeout) as r:
            return json.loads(r.read())
    except (urllib.error.URLError, OSError, ValueError):
        return None


def _check(h: dict, cfg: ServiceConfig, url: str) -> None:
    want = json.loads(json.dumps(cfg.reward_settings()))
    if h.get("settings") != want:
        raise bc.BranchError(f"the branch service at {url} scores with {h.get('settings')}, this run wants {want}: "
                             f"stop it or give this run another port")


def ensure_service(cfg: ServiceConfig, start_timeout_s: float = 900.0) -> str:
    """URL of a running service with cfg's reward settings, starting one (detached, once per node) if none answers."""
    url = f"http://127.0.0.1:{cfg.port}"
    h = _get(url)
    if h:
        _check(h, cfg, url)
        return url
    wd = Path(cfg.work_dir)
    wd.mkdir(parents=True, exist_ok=True)
    with open(wd / f"service_{cfg.port}.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)   # concurrent callers wait here for the one spawn
        try:
            h = _get(url)
            if not h:
                log = open(wd / f"service_{cfg.port}.log", "a")
                proc = subprocess.Popen([sys.executable, str(Path(__file__).resolve()), "serve", *cfg.argv()],
                                        stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                        start_new_session=True, cwd=str(wd))
                end = time.monotonic() + start_timeout_s
                while h is None:
                    if proc.poll() is not None:
                        tail = (wd / f"service_{cfg.port}.log").read_text()[-3000:]
                        raise bc.BranchError(f"branch service exited with {proc.returncode}:\n{tail}")
                    if time.monotonic() > end:
                        proc.kill()
                        raise bc.BranchError(f"branch service did not answer within {start_timeout_s}s")
                    time.sleep(0.5)
                    h = _get(url)
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)
    _check(h, cfg, url)
    return url


class ServiceClient:
    def __init__(self, url: str, timeout_s: float = 600.0):
        self.url = url
        self.timeout_s = timeout_s

    def score(self, item: dict, reply, latency_ticks: int = 0) -> dict:
        data = json.dumps({"item": item, "reply": reply, "latency_ticks": int(latency_ticks)}).encode()
        req = urllib.request.Request(self.url + "/score", data=data, headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=self.timeout_s) as r:
                return json.loads(r.read())
        except urllib.error.HTTPError as e:
            raise bc.BranchError(f"branch service: {e.read().decode(errors='replace')[:2000]}") from None

    @staticmethod
    def reward(scored: dict) -> float:
        return float(scored["reward"])

    def health(self) -> dict | None:
        return _get(self.url)


def make_client(score_timeout_s: float = 600.0, **cfg) -> ServiceClient:
    """The env's reward client (nb_env's reward_client_kwargs): the node's service, started if none answers."""
    return ServiceClient(ensure_service(ServiceConfig(**cfg)), timeout_s=score_timeout_s)


def probe_replies(item: dict) -> dict:
    """Handwritten replies for a pool item: the teacher's own commands, a wait, and a blunder (every own unit,
    workers included, attack-moves to the enemy start)."""
    def call(name, args):
        return {"function": {"name": name, "arguments": json.dumps(args)}}
    st = item["state"]
    teacher = [call(c["tool"], {k: v for k, v in c.items() if k != "tool"}) for c in item.get("reference", [])]
    units = [int(u) for u in st.get("units", {})]
    blunder = [call("attack_move", {"units": units, "x": st["enemy_start"][0], "y": st["enemy_start"][1]})]
    return {"teacher": {"content": "PLAN: as planned.", "tool_calls": teacher},
            "wait": {"content": "PLAN: hold.", "tool_calls": [call("wait", {"ticks": 10})]},
            "blunder": {"content": "PLAN: all in.", "tool_calls": blunder if units else []}}


def probe(cfg: ServiceConfig, rows_path: str, n: int, seed: int, out: str | None) -> int:
    """Score probe_replies() on n rows of an env-GRPO row file (make_grpo_rows.py) through the service; one JSON line
    per reply with D and the reward parts. Comparing two machines' lines checks cross-platform determinism."""
    import random
    with open(rows_path) as f:
        rows = [json.loads(line) for line in f if line.strip()]
    items = [json.loads(r["nb_item"]) for r in random.Random(seed).sample(rows, min(n, len(rows)))]
    client = make_client(**dataclasses.asdict(cfg))
    results: list = []
    for item in items:
        threads = []
        for kind, reply in probe_replies(item).items():
            def run(kind=kind, reply=reply):
                try:
                    r = client.score(item, reply, 0)
                except bc.BranchError as e:
                    r = {"error": str(e)}
                results.append({"id": item["id"], "kind": kind, **{k: r.get(k) for k in (
                    "reward", "format_valid", "agreement", "game", "D_model", "D_baseline", "restore", "error")}})
            threads.append(threading.Thread(target=run))
            threads[-1].start()
        for t in threads:
            t.join()
    results.sort(key=lambda r: (r["id"], r["kind"]))
    text = "".join(json.dumps(r, sort_keys=True) + "\n" for r in results)
    if out:
        Path(out).write_text(text)
    sys.stdout.write(text)
    print(json.dumps({"health": client.health()}), flush=True)
    return int(any(r.get("error") for r in results))


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=["serve", "setup", "selftest", "probe"])
    ap.add_argument("--rows", help="probe: an env-GRPO row file")
    ap.add_argument("--n", type=int, default=20, help="probe: rows to score")
    ap.add_argument("--seed", type=int, default=0, help="probe: row sample seed")
    ap.add_argument("--out", help="probe: also write the JSON lines here")
    for f in dataclasses.fields(ServiceConfig):
        kind = {"int": int, "float": float}.get(str(f.type), str)
        ap.add_argument("--" + f.name.replace("_", "-"), dest=f.name, type=kind, default=f.default)
    a = ap.parse_args(argv)
    cfg = ServiceConfig(**{f.name: getattr(a, f.name) for f in dataclasses.fields(ServiceConfig)})
    if a.cmd == "serve":
        serve(cfg)
        return 0
    if a.cmd == "probe":
        return probe(cfg, a.rows, a.n, a.seed, a.out)
    godot, game, env = setup(cfg.work_dir, cfg.game_dir)
    print(json.dumps({"godot": godot, "game_dir": str(game)}), flush=True)
    if a.cmd == "selftest":
        return selftest(godot, game, env)
    return 0


SELFTEST_RE = re.compile(r"^branch selftest: (\d+) passed, (\d+) failed", re.M)


def selftest(godot: str, game: Path, env: dict) -> int:
    """Run game/runner/branch_selftest.gd (v1 and v2 checks); pass only on its 'N passed, 0 failed' line.
    Godot exits 0 when a script fails to parse, so the exit code alone is not evidence."""
    r = subprocess.run([godot, "--headless", "--path", str(game), "-s", "res://runner/branch_selftest.gd"],
                       env={**os.environ, **env}, capture_output=True, text=True)
    sys.stdout.write(r.stdout)
    sys.stderr.write(r.stderr)
    m = SELFTEST_RE.search(r.stdout)
    if r.returncode != 0 or not m or int(m.group(1)) == 0 or int(m.group(2)) != 0:
        print(f"branch selftest FAILED (exit {r.returncode}, summary {m.group(0) if m else 'missing'})", flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
