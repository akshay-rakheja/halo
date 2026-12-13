#!/usr/bin/env python3
"""Check that exported SFT rows render identically under the HF chat template (what Halo trains
with) and the chat template embedded in the GGUF the game plays with (llama-server --jinja).

    llama-server -m <gguf> --port 18093 -c 8192 --jinja --no-prefill-assistant   # game flags + full-render support
    python3 harness/template_parity.py --sft x_sft.jsonl --gguf-server http://127.0.0.1:18093 \
        --hf-model google/gemma-4-E2B-it --n 5

Renders, per sampled row (plus a copy with a synthetic reasoning_content, and a copy with
JSON-string arguments):
  prompt: system+user, add_generation_prompt=True, thinking off (what the game sends at inference)
  full:   system+user+assistant, add_generation_prompt=False (what SFT trains on)
--no-prefill-assistant is needed only for the full render (otherwise llama-server treats a final
assistant message as a prefill and refuses tool calls). Needs `transformers` (no torch).
"""
from __future__ import annotations

import argparse
import copy
import difflib
import json
import re
import sys
import urllib.error
import urllib.request

THINK_OFF = {"enable_thinking": False}
SPLIT = re.compile(r"(?<=<turn\|>\n)|(?<=<tool\|>)|(?<=<tool_call\|>)|(?<=<channel\|>)|(?=<\|tool_call>)|(?<=\n)")


def server_render(url: str, messages: list, tools: list, add_generation_prompt: bool) -> str:
    body = {"messages": messages, "tools": tools, "add_generation_prompt": add_generation_prompt,
            "chat_template_kwargs": THINK_OFF}
    req = urllib.request.Request(url.rstrip("/") + "/apply-template", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)["prompt"]
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"server {e.code}: {e.read().decode(errors='replace')[:300]}") from None


def hf_render(tok, messages: list, tools: list, add_generation_prompt: bool) -> str:
    return tok.apply_chat_template(messages, tools=tools, tokenize=False,
                                   add_generation_prompt=add_generation_prompt, **THINK_OFF)


def with_args(messages: list, style: str) -> list:
    """Copy of messages with tool_call arguments as dicts ("mapping") or JSON strings ("json")."""
    out = copy.deepcopy(messages)
    for m in out:
        for tc in m.get("tool_calls") or []:
            a = tc["function"]["arguments"]
            if style == "json" and not isinstance(a, str):
                tc["function"]["arguments"] = json.dumps(a, ensure_ascii=False)
            elif style == "mapping" and isinstance(a, str):
                tc["function"]["arguments"] = json.loads(a)
    return out


def pick_rows(rows: list, n: int) -> list:
    """Varied shapes: spread over the number of tool calls, most calls first."""
    by_calls: dict[int, list] = {}
    for r in rows:
        by_calls.setdefault(len(r["prompt"][-1].get("tool_calls") or []), []).append(r)
    picked, rounds = [], 0
    while len(picked) < min(n, len(rows)):
        for k in sorted(by_calls, reverse=True):
            if rounds < len(by_calls[k]) and len(picked) < n:
                picked.append(by_calls[k][rounds])
        rounds += 1
    return picked


def diff(a: str, b: str, label_a: str, label_b: str, context: int = 1) -> str:
    return "".join(difflib.unified_diff(SPLIT.split(a), SPLIT.split(b), label_a, label_b, n=context))


def assistant_shape(full: str) -> dict:
    """Order of pieces inside the last model turn, e.g. ['thought', 'tool_call', 'content', 'end:<|tool_response>']."""
    turn = full.rsplit("<|turn>model\n", 1)[-1]
    shape = []
    for m in re.finditer(r"<\|channel>thought\n.*?<channel\|>|<\|tool_call>.*?<tool_call\|>|<\|tool_response>$|<turn\|>\n?$|[^<]+", turn, re.S):
        s = m.group(0)
        kind = ("thought" if s.startswith("<|channel>") else "tool_call" if s.startswith("<|tool_call>")
                else f"end:{s.strip()}" if s.startswith("<") else "content")
        if not (shape and shape[-1] == kind == "tool_call"):
            shape.append(kind)
    return {"pieces": shape, "plan_before_calls": "content" in shape and "tool_call" in shape
            and shape.index("content") < shape.index("tool_call")}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--sft", required=True, help="halo_export.py --format sft output (jsonl)")
    ap.add_argument("--gguf-server", required=True, help="llama-server base URL (started with --jinja)")
    ap.add_argument("--hf-model", default="google/gemma-4-E2B-it")
    ap.add_argument("--n", type=int, default=5)
    ap.add_argument("--quiet", action="store_true", help="only print the JSON verdict")
    a = ap.parse_args(argv)

    from transformers import AutoTokenizer  # late import: --help works without transformers
    tok = AutoTokenizer.from_pretrained(a.hf_model)
    bos = tok.bos_token or ""
    with open(a.sft) as f:
        rows = [json.loads(line) for line in f if line.strip()]
    cases = [(f"row{i}", r) for i, r in enumerate(pick_rows(rows, a.n))]
    if cases:  # one synthetic reasoning row
        r = copy.deepcopy(cases[-1][1])
        r["prompt"][-1]["reasoning_content"] = "Synthetic thought: economy first, then barracks."
        cases.append((cases[-1][0] + "+reasoning", r))

    verdict = {"rows_checked": len(cases), "prompt_identical": True, "full_identical": True,
               "input_arguments": sorted({type(tc["function"]["arguments"]).__name__ for _, r in cases
                                          for tc in r["prompt"][-1].get("tool_calls") or []}),
               "json_args": {}, "hf_bos_prefix": None, "server_bos_prefix": None, "assistant_shape": {}, "diffs": []}
    say = (lambda *x: None) if a.quiet else print
    for name, row in cases:
        msgs, tools = with_args(row["prompt"], "mapping"), row["tools"]
        for kind, m, agp in (("prompt", msgs[:-1], True), ("full", msgs, False)):
            h, s = hf_render(tok, m, tools, agp), server_render(a.gguf_server, m, tools, agp)
            verdict["hf_bos_prefix"], verdict["server_bos_prefix"] = h.startswith(bos), s.startswith(bos)
            h_cmp = h[len(bos):] if h.startswith(bos) and not s.startswith(bos) else h  # server adds BOS at tokenize time
            same = h_cmp == s
            verdict[f"{kind}_identical"] &= same
            say(f"[{name}] {kind}: {'identical' if same else 'DIFFERENT'} ({len(s)} chars)")
            if not same:
                d = diff(h_cmp, s, f"hf/{name}/{kind}", f"gguf/{name}/{kind}")
                verdict["diffs"].append({"row": name, "render": kind, "diff": d[:2000]})
                say(d)
            if kind == "full":
                shape = assistant_shape(s)
                key = " > ".join(shape["pieces"]) + ("" if shape["plan_before_calls"] else "  (PLAN after calls)")
                verdict["assistant_shape"].setdefault(key, []).append(name)
        # JSON-string arguments vs mappings
        js = with_args(row["prompt"], "json")
        res = {}
        for side, fn in (("hf", lambda m: hf_render(tok, m, tools, False)),
                         ("gguf", lambda m: server_render(a.gguf_server, m, tools, False))):
            try:
                res[side] = "identical_to_mapping" if fn(js) == fn(msgs) else "differs_from_mapping"
            except Exception as e:  # noqa: BLE001 -- template raise_exception surfaces as various types
                res[side] = f"error: {type(e).__name__}: {str(e)[:160]}"
        for side, v in res.items():
            verdict["json_args"].setdefault(side, {}).setdefault(v, []).append(name)
        say(f"[{name}] json-string arguments: {res}")
    print(json.dumps(verdict, indent=1))
    return 0 if verdict["prompt_identical"] and verdict["full_identical"] else 1


if __name__ == "__main__":
    sys.exit(main())
