import json
import tempfile
import unittest
from pathlib import Path

from helpers import make_trace, write_rows

import halo_adapter
import halo_export


def run_export(tmp, extra, rows_list=None):
    d = tmp / "tr"
    for i, rows in enumerate(rows_list or [make_trace()]):
        write_rows(d / f"m{i}.jsonl", rows)
    out = tmp / "out.jsonl"
    args = halo_export.make_parser().parse_args([str(d), "--out", str(out)] + extra)
    info = halo_export.export([str(d)], args)
    rows = [json.loads(l) for l in out.read_text().splitlines()]
    return info, rows


class ExportTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())

    def test_neutral_record_shape(self):
        info, rows = run_export(self.tmp, ["--format", "neutral"])
        self.assertEqual(info["records"], 6)
        r = rows[0]
        self.assertEqual([m["role"] for m in r["messages"]], ["system", "user", "assistant"])
        self.assertIn("thinking", r["messages"][0]["content"].lower())  # think-time rule in system prompt
        obs = json.loads(r["messages"][1]["content"])
        self.assertIn("last_decision", obs)
        asst = r["messages"][2]
        self.assertEqual(asst["reasoning_content"], "p0 t0")
        self.assertEqual([c["function"]["name"] for c in asst["tool_calls"]], ["train", "wait"])
        self.assertEqual(asst["tool_calls"][0]["function"]["arguments"], {"building": 1, "unit": "worker", "count": 1})
        for k in ("match_id", "player", "tick", "faction", "winner", "model"):
            self.assertIn(k, r["metadata"])
        self.assertTrue(r["tools"])

    def test_return_to_go(self):
        _, rows = run_export(self.tmp, ["--format", "neutral", "--player", "0"])
        self.assertEqual([round(r["return"], 6) for r in rows], [1.3, 1.2, 1.1])
        _, rows = run_export(self.tmp, ["--format", "neutral", "--player", "1"])
        self.assertEqual([round(r["return"], 6) for r in rows], [-0.7, -0.8, -0.9])
        _, rows = run_export(self.tmp, ["--format", "neutral", "--player", "0", "--gamma", "0.5"])
        self.assertAlmostEqual(rows[0]["return"], 0.1 + 0.5 * (0.1 + 0.5 * 1.1))

    def test_filters(self):
        info, rows = run_export(self.tmp, ["--format", "neutral", "--winner-only"])
        self.assertEqual({r["metadata"]["player"] for r in rows}, {0})
        info, rows = run_export(self.tmp, ["--format", "neutral", "--controller-type", "scripted"])
        self.assertEqual({r["metadata"]["controller"] for r in rows}, {"scripted"})
        info, rows = run_export(self.tmp, ["--format", "neutral", "--min-return", "1.15"])
        self.assertEqual(len(rows), 2)

    def test_rejected_and_dropped_commands(self):
        rows = make_trace()
        rows[1]["commands"].append({"tool": "move", "units": [1], "x": 1.0, "y": 2.0})
        rows[1]["results"] = [{"ok": True}, {"ok": True}, {"ok": False, "error": "not_owner"}]
        _, out = run_export(self.tmp, ["--format", "neutral", "--player", "0"], [rows])
        self.assertEqual(len(out[0]["messages"][2]["tool_calls"]), 2)
        _, out = run_export(self.tmp, ["--format", "neutral", "--player", "0", "--keep-rejected"], [rows])
        self.assertEqual(len(out[0]["messages"][2]["tool_calls"]), 3)
        rows[1]["results"][2] = {"ok": False, "error": "dropped_over_limit"}
        _, out = run_export(self.tmp, ["--format", "neutral", "--player", "0", "--keep-rejected"], [rows])
        self.assertEqual(len(out[0]["messages"][2]["tool_calls"]), 2)

    def test_sft_rows_are_halo_shaped(self):
        info, rows = run_export(self.tmp, ["--format", "sft"])
        self.assertTrue(Path(info["config_snippet"]).read_text().count("conversation_field: prompt"))
        r = rows[0]
        self.assertIsInstance(r["prompt"], list)
        self.assertEqual(r["prompt"][-1]["role"], "assistant")
        self.assertIsInstance(r["tools"], list)

    def test_kto_and_grpo(self):
        _, rows = run_export(self.tmp, ["--format", "kto"])
        self.assertEqual(len(rows), 6)
        self.assertEqual(sum(r["label"] for r in rows), 3)  # winner's decisions have positive return
        self.assertEqual(rows[0]["completion"][0]["role"], "assistant")
        # identical prompts across two matches -> grpo groups of 2
        a = make_trace(match_id="a", winner=0)
        b = make_trace(match_id="b", winner=1)
        _, rows = run_export(self.tmp, ["--format", "grpo"], [a, b])
        self.assertTrue(rows)
        self.assertTrue(all(len(r["completions"]) == len(r["rewards"]) >= 2 for r in rows))

    def test_adapter_styles(self):
        m = halo_adapter.assistant_message("hmm", [{"tool": "stop", "units": [3]}], "think_tags", "json")
        self.assertEqual(m["content"], "<think>hmm</think>")
        self.assertEqual(m["tool_calls"][0]["function"]["arguments"], '{"units": [3]}')
        m = halo_adapter.assistant_message("", [], "none", "mapping")
        self.assertNotIn("tool_calls", m)


if __name__ == "__main__":
    unittest.main()


class FailedDecisionTest(unittest.TestCase):
    """Decisions whose LLM call failed (raw.error) or timed out are not imitation data."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        rows = make_trace()
        p0 = [r for r in rows if r.get("type") == "decision" and r["player"] == 0]
        p0[0]["raw"] = {"error": "http_401: invalid x-api-key"}
        p0[0]["commands"], p0[0]["results"] = [{"tool": "wait", "ticks": 200}], [{"ok": True, "local": True}]
        p0[1]["timed_out"] = True
        self.rows = rows

    def test_dropped_by_default(self):
        info, rows = run_export(self.tmp, ["--format", "neutral", "--player", "0"], [self.rows])
        self.assertEqual(len(rows), 1)
        self.assertFalse(rows[0]["metadata"]["failed"])

    def test_keep_failed(self):
        _, rows = run_export(self.tmp, ["--format", "neutral", "--player", "0", "--keep-failed"], [self.rows])
        self.assertEqual([r["metadata"]["failed"] for r in rows], [True, True, False])
        self.assertIn("401", rows[0]["metadata"]["error"])


class TeacherRowsTest(unittest.TestCase):
    """Scripted decisions recorded with record_prompt export with the student's prompt, no bot debug text."""

    def test_teacher_prompt_and_no_bot_thinking(self):
        tmp = Path(tempfile.mkdtemp())
        rows = make_trace()
        for r in rows:
            if r.get("type") == "decision" and r["player"] == 1:
                r["prompt_meta"].update({"teacher": True, "system_prompt": "SYS lite", "user_prompt": "Tick 10.\nSTATE\n..."})
        _, out = run_export(tmp, ["--format", "neutral", "--player", "1"], [rows])
        self.assertTrue(all(r["metadata"]["teacher"] for r in out))
        self.assertEqual(out[0]["messages"][0]["content"], "SYS lite")
        self.assertEqual(out[0]["messages"][2].get("reasoning_content", ""), "")
        _, out = run_export(tmp, ["--format", "neutral", "--player", "1", "--keep-bot-thinking"], [rows])
        self.assertEqual(out[0]["messages"][2]["reasoning_content"], "p1 t0")

    def test_plan_goes_to_content(self):
        tmp = Path(tempfile.mkdtemp())
        rows = make_trace()
        for r in rows:
            if r.get("type") == "decision":
                r["thinking"] = "weighing options\n\nPLAN: hold the ramp, then push.\n"
                r.setdefault("raw", {})["plan"] = "hold the ramp, then push."
        _, out = run_export(tmp, ["--format", "neutral", "--player", "0"], [rows])
        asst = out[0]["messages"][2]
        self.assertEqual(asst["content"], "PLAN: hold the ramp, then push.")
        self.assertEqual(asst["reasoning_content"], "weighing options")
        _, out = run_export(tmp, ["--format", "neutral", "--player", "0", "--no-plan"], [rows])
        self.assertEqual(out[0]["messages"][2]["content"], "")
        _, out = run_export(tmp, ["--format", "neutral", "--player", "0", "--thinking-style", "think_tags"], [rows])
        self.assertEqual(out[0]["messages"][2]["content"], "<think>weighing options</think>\nPLAN: hold the ramp, then push.")
        _, out = run_export(tmp, ["--format", "neutral", "--player", "0", "--plan-placement", "split"], [rows])
        head, calls = out[0]["messages"][2:]
        self.assertEqual((head["content"], head["reasoning_content"], "tool_calls" in head),
                         ("PLAN: hold the ramp, then push.", "weighing options", False))
        self.assertEqual((calls["role"], calls["content"], len(calls["tool_calls"])), ("assistant", "", 2))
        with self.assertRaises(ValueError):
            run_export(tmp, ["--format", "grpo", "--plan-placement", "split"], [rows])


class OrdersRowsTest(unittest.TestCase):
    """Decisions made with player orders in the prompt (docs/orders.md) are not benchmark play: skipped by default,
    counted, kept only with --include-orders. Benchmark rows are untouched."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        rows = make_trace()
        p0 = [r for r in rows if r.get("type") == "decision" and r["player"] == 0]
        p1 = [r for r in rows if r.get("type") == "decision" and r["player"] == 1]
        p0[0]["prompt_meta"].update({"orders_mode": "strategy", "orders_block": "ORDERS FROM YOUR PLAYER\n- Rush."})
        p0[1]["prompt_meta"].update({"orders_mode": "coached", "orders_block": "ORDERS ...", "order": "push",
                                     "order_tick": 5})
        p0[2]["prompt_meta"]["orders_mode"] = "benchmark"   # never recorded by the game, but it means no orders
        for r in p1:
            r["prompt_meta"].update({"teacher": True, "system_prompt": "SYS", "user_prompt": "Tick.",
                                     "prompt_opts": {"rules": True}})
        p1[1]["prompt_meta"]["prompt_opts"] = {"rules": True, "orders": "ORDERS FROM YOUR PLAYER\n- Boom."}
        self.rows = rows

    def test_orders_mode(self):
        modes = [halo_export.orders_mode(r) for r in self.rows if r.get("type") == "decision"]
        self.assertEqual(modes, ["strategy", "coached", "benchmark", "benchmark", "record_prompt", "benchmark"])
        self.assertEqual(halo_export.orders_mode({}), "benchmark")

    def test_skipped_by_default_and_counted(self):
        for fmt in ("neutral", "sft"):
            info, rows = run_export(self.tmp, ["--format", fmt], [self.rows])
            self.assertEqual(info["orders_decisions_skipped"], 3)
            self.assertEqual(info["orders_skipped_by_mode"], {"coached": 1, "record_prompt": 1, "strategy": 1})
            self.assertEqual(info["records"], 3)
            self.assertEqual(sorted((r["metadata"]["player"], r["metadata"]["tick"]) for r in rows),
                             [(0, 20), (1, 0), (1, 20)])
            self.assertFalse(any("orders_mode" in r["metadata"] for r in rows))

    def test_include_orders(self):
        info, rows = run_export(self.tmp, ["--format", "neutral", "--include-orders"], [self.rows])
        self.assertNotIn("orders_decisions_skipped", info)
        self.assertEqual(len(rows), 6)
        got = {(r["metadata"]["player"], r["metadata"]["tick"]): r["metadata"].get("orders_mode") for r in rows}
        self.assertEqual(got, {(0, 0): "strategy", (0, 10): "coached", (0, 20): None, (1, 0): None,
                               (1, 10): "record_prompt", (1, 20): None})

    def test_benchmark_rows_unchanged(self):
        # a trace without orders exports the same bytes with or without --include-orders, and no orders keys
        rows = make_trace()
        outs = []
        for extra in ([], ["--include-orders"]):
            info, _ = run_export(self.tmp, ["--format", "sft"] + extra, [rows])
            self.assertFalse({"orders_decisions_skipped", "orders_skipped_by_mode"} & set(info))
            outs.append((self.tmp / "out.jsonl").read_bytes())
        self.assertEqual(outs[0], outs[1])
        self.assertNotIn(b"orders_mode", outs[0])
