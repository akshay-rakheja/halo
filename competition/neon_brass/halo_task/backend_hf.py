"""Replies from a HuggingFace checkpoint with transformers (the public Halo image has it; no server).

Renders each item with the model's own chat template, the game's tool schema and thinking off (as
the game asks llama-server), samples with a per-seed generator, and keeps special tokens so Gemma 4's
native <|tool_call> blocks can be parsed.
"""
from __future__ import annotations

import sys

import torch
from transformers import AutoModelForCausalLM, AutoTokenizer

import gemma4_calls


def load_model(model: str):
    """SDPA where the architecture allows it. Some transformers versions refuse SDPA for Gemma 4's audio tower, which
    a text-only eval never runs: then SDPA for the text model only, else eager everywhere."""
    last = None
    for attn in ("sdpa", {"text_config": "sdpa", "vision_config": "eager", "audio_config": "eager"}, "eager"):
        try:
            m = AutoModelForCausalLM.from_pretrained(model, dtype=torch.bfloat16, attn_implementation=attn)
            print(f"[backend_hf] attn_implementation={attn}", file=sys.stderr, flush=True)
            return m
        except (ValueError, TypeError, KeyError) as e:
            last = e
    raise last


class Backend:
    def __init__(self, model: str, temperature: float = 0.7, max_new_tokens: int = 384, batch_size: int = 16):
        self.tok = AutoTokenizer.from_pretrained(model)
        self.tok.padding_side = "left"
        device = "cuda" if torch.cuda.is_available() else "cpu"
        self.model = load_model(model)
        self.model.to(device).eval()
        self.temperature, self.max_new_tokens, self.batch_size = temperature, max_new_tokens, batch_size

    def _render(self, messages: list[dict], tools: list[dict]) -> str:
        return self.tok.apply_chat_template(messages, tools=tools, add_generation_prompt=True, tokenize=False,
                                            enable_thinking=False)

    @torch.inference_mode()
    def generate(self, prompts: list[list[dict]], tools: list[dict], seed: int) -> list[dict]:
        torch.manual_seed(seed)
        out = []
        for i in range(0, len(prompts), self.batch_size):
            texts = [self._render(m, tools) for m in prompts[i:i + self.batch_size]]
            # the rendered text already starts with <bos>
            enc = self.tok(texts, return_tensors="pt", padding=True, add_special_tokens=False).to(self.model.device)
            gen = self.model.generate(**enc, do_sample=self.temperature > 0, temperature=self.temperature or None,
                                      max_new_tokens=self.max_new_tokens, pad_token_id=self.tok.pad_token_id)
            for row in gen[:, enc["input_ids"].shape[1]:]:
                raw = self.tok.decode(row, skip_special_tokens=False)
                calls = [{"function": {"name": n, "arguments": a}} for n, a in gemma4_calls.parse(raw) if a is not None]
                bad = sum(1 for _, a in gemma4_calls.parse(raw) if a is None)
                out.append({"content": gemma4_calls.visible_text(raw), "tool_calls": calls or None,
                            "unparsed_native": bad, "raw": raw})
        return out
