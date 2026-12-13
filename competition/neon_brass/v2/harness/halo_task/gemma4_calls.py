"""Parse Gemma 4's native tool-call text: <|tool_call>call:NAME{key:value,...}<tool_call|>.

Keys are bare, strings are wrapped in <|"|>...<|"|>, numbers, lists and booleans are bare. Stdlib only.
"""
from __future__ import annotations

import json
import re

CALL_RE = re.compile(r"<\|tool_call>\s*call:([A-Za-z_][\w.-]*)\s*(\{.*?\})\s*(?:<tool_call\|>|$)", re.S)
STR_RE = re.compile(r'<\|"\|>(.*?)<\|"\|>', re.S)
KEY_RE = re.compile(r'([{,\[]\s*)([A-Za-z_]\w*)\s*:')
# Gemma 4 control tokens carry a pipe (<|turn>, <turn|>, <|"|>); plain <tool_call> tags are a text format.
SPECIAL_RE = re.compile(r"<\|[a-z_\"]*\|?>|<[a-z_]+\|>|<eos>|<bos>|<pad>")


def _to_json(body: str) -> dict | None:
    strings: list[str] = []

    def stash(m):
        strings.append(m.group(1))
        return f"\x00{len(strings) - 1}\x00"

    s = STR_RE.sub(stash, body)
    s = KEY_RE.sub(lambda m: f'{m.group(1)}"{m.group(2)}":', s)
    s = re.sub(r"\x00(\d+)\x00", lambda m: json.dumps(strings[int(m.group(1))]), s)
    try:
        v = json.loads(s)
    except json.JSONDecodeError:
        return None
    return v if isinstance(v, dict) else None


def parse(text: str) -> list[tuple]:
    """[(name, args)] for every native call; args is None when its body does not parse."""
    return [(m.group(1), _to_json(m.group(2))) for m in CALL_RE.finditer(text)]


def visible_text(text: str) -> str:
    """The reply's text with native calls and special tokens removed."""
    return SPECIAL_RE.sub("", CALL_RE.sub("", text)).strip()
