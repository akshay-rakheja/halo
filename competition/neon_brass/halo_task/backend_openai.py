"""Replies from an OpenAI-compatible chat server (llama-server --jinja, vLLM, SGLang). Stdlib only.

Thinking is turned off the way the game does it for llama-server (chat_template_kwargs).
"""
from __future__ import annotations

import json
import urllib.request
from concurrent.futures import ThreadPoolExecutor


class Backend:
    def __init__(self, base_url: str, model: str = "local", temperature: float = 0.7, max_new_tokens: int = 384,
                 parallel: int = 1, timeout_s: float = 120.0):
        self.url = base_url.rstrip("/") + "/v1/chat/completions"
        self.model, self.temperature, self.max_new_tokens = model, temperature, max_new_tokens
        self.parallel, self.timeout_s = parallel, timeout_s

    def _one(self, messages: list[dict], tools: list[dict], seed: int) -> dict:
        body = {"model": self.model, "messages": messages, "tools": tools, "temperature": self.temperature,
                "max_tokens": self.max_new_tokens, "seed": seed, "stream": False,
                "chat_template_kwargs": {"enable_thinking": False}}
        req = urllib.request.Request(self.url, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=self.timeout_s) as r:
                msg = json.loads(r.read())["choices"][0]["message"]
        except (OSError, KeyError, json.JSONDecodeError) as e:
            return {"content": "", "tool_calls": None, "error": str(e)[:200]}
        return {"content": msg.get("content") or "", "tool_calls": msg.get("tool_calls")}

    def generate(self, prompts: list[list[dict]], tools: list[dict], seed: int) -> list[dict]:
        with ThreadPoolExecutor(self.parallel) as ex:
            return list(ex.map(lambda ip: self._one(ip[1], tools, seed * 100003 + ip[0]), enumerate(prompts)))
