#!/usr/bin/env python3
"""An HTTP proxy in front of a llama-server that answers each chat completion no sooner than a reference machine
would have: for LLM games on fast cloud GPUs whose decisions should cost the game time they cost on that machine.

    python3 latency_proxy.py --listen 18083 --upstream 28083 [--model mac_2srv_v2d] [--log proxy_18083.jsonl]

The game charges a model seat its thinking time as game ticks (time_mode "fast": cost = ceil(latency_ms / 50)), so a
GPU that answers in ~1 s makes the model act 4-5x as often as on the Mac the in-game evals run on, and it reaches
other states. The proxy forwards the request, reads the whole reply (the SSE stream to its end), and holds it until
the reference latency for that reply has passed: a + b * processed prompt tokens + c * completion tokens, from the
reply's own usage block (processed = prompt_tokens - prompt_tokens_details.cached_tokens, as the game counts them).
Then it sends the reply in one piece. GET requests (/health, /v1/models, /props) pass straight through.

A reply that took longer than its reference latency is sent at once and logged as late: the game then charges the
real time, so watch the late share (`--log`, one JSON line per completion). Stdlib only.
"""
from __future__ import annotations

import argparse
import http.client
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# latency_ms = a + b * processed prompt tokens + c * completion tokens
MODELS = {
    # The Mac the in-game evals run on (Apple silicon, 16 GB; two llama-server b12359 processes at once, one game each,
    # gemma-4-E2B q4_0 SFT v2d). Ordinary least squares over 2,709 decisions of traces/eval_v2_sftv2d and
    # traces/dev_v2d_fix_temp (2026-12-12): R^2 0.858, residual sd 656 ms; mean latency 4,514 ms, median 4,112.
    "mac_2srv_v2d": (83.6, 2.43, 47.5),
}
HOP = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "te", "trailer", "upgrade",
       "content-length", "host"}


def usage_of(body: bytes) -> tuple[int, int] | None:
    """(processed prompt tokens, completion tokens) from an SSE stream's last usage chunk or a JSON reply."""
    text = body.decode("utf-8", "replace")
    cands = []
    if text.lstrip().startswith("{"):
        cands.append(text)
    for line in text.splitlines():
        if line.startswith("data:") and '"usage"' in line:
            cands.append(line[5:].strip())
    for c in reversed(cands):
        try:
            u = json.loads(c).get("usage")
        except (json.JSONDecodeError, AttributeError):
            continue
        if isinstance(u, dict) and "completion_tokens" in u:
            cached = int(((u.get("prompt_tokens_details") or {}).get("cached_tokens")) or 0)
            return max(0, int(u.get("prompt_tokens", 0)) - cached), int(u.get("completion_tokens", 0))
    return None


def make_handler(upstream: int, coef: tuple[float, float, float], log_f, lock: threading.Lock):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):  # quiet
            pass

        def do_GET(self):
            self._forward(hold=False)

        def do_POST(self):
            self._forward(hold=True)

        def _forward(self, hold: bool) -> None:
            t0 = time.monotonic()
            n = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(n) if n else None
            headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
            try:
                conn = http.client.HTTPConnection("127.0.0.1", upstream, timeout=900)
                conn.request(self.command, self.path, body=body, headers=headers)
                r = conn.getresponse()
                data = r.read()
                status, rh = r.status, r.getheaders()
                conn.close()
            except OSError as e:
                self.send_error(502, f"upstream: {e}")
                return
            actual = (time.monotonic() - t0) * 1000.0
            rec = None
            if hold and status == 200:
                u = usage_of(data)
                if u is not None:
                    a, b, c = coef
                    target = a + b * u[0] + c * u[1]
                    if target > actual:
                        time.sleep((target - actual) / 1000.0)
                    rec = {"t": round(time.time(), 3), "path": self.path, "prompt": u[0], "completion": u[1],
                           "actual_ms": round(actual), "target_ms": round(target), "late": actual > target}
                else:
                    rec = {"t": round(time.time(), 3), "path": self.path, "actual_ms": round(actual), "no_usage": True}
            try:
                self.send_response(status)
                for k, v in rh:
                    if k.lower() not in HOP:
                        self.send_header(k, v)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            except OSError:
                if rec is not None:
                    rec["client_gone"] = True     # the game aborted the call (max_think_ms)
            if rec is not None and log_f is not None:
                rec["sent_ms"] = round((time.monotonic() - t0) * 1000.0)
                with lock:
                    log_f.write(json.dumps(rec) + "\n")
                    log_f.flush()

    return Handler


def serve(listen: int, upstream: int, model: str = "mac_2srv_v2d", log_path: str | None = None) -> ThreadingHTTPServer:
    log_f = open(log_path, "a") if log_path else None
    srv = ThreadingHTTPServer(("127.0.0.1", listen), make_handler(upstream, MODELS[model], log_f, threading.Lock()))
    srv.daemon_threads = True
    return srv


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--listen", type=int, required=True)
    ap.add_argument("--upstream", type=int, required=True)
    ap.add_argument("--model", default="mac_2srv_v2d", choices=sorted(MODELS))
    ap.add_argument("--log", default=None)
    a = ap.parse_args(argv)
    serve(a.listen, a.upstream, a.model, a.log).serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
