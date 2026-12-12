# Neon Brass: dataset and eval code

Code that turns Neon Brass game traces into Halo training rows, and the offline decision eval. Neon Brass is a 1v1 real-time strategy game in which an LLM commands one side through tool calls. The game itself is not part of this folder. Traces, datasets and checkpoints live on HuggingFace.

| Path | What it does |
|---|---|
| `halo_export.py`, `halo_adapter.py` | Game traces to SFT / KTO / offline-GRPO rows. For Gemma 4, use `--format sft --plan-placement split --thinking-style none`. |
| `tool_schema.py`, `halo_task/tools.json`, `halo_task/tools_v2.json` | The game's tool schema, exactly as the model sees it: 13 tools in ruleset v1, 14 in ruleset v2 (adds `research`). `eval.py` picks the file that matches the items' ruleset. |
| `eval_split.json` | Seeds reserved for evaluation (900000-909999). The exporter drops their games. |
| `template_parity.py` | Diffs the HF chat template render against llama-server's render of the GGUF the game plays. |
| `halo_task/items.py` | Builds eval items from held-out games (`build`) and draws fresh items from the held-out pool (`generate`). No two drawn items share a prompt, and `generate --exclude` leaves out the excluded items' ids and every item whose prompt matches one of theirs (exactly, or once digits are masked). |
| `halo_task/placements.py`, `halo_task/placements.gd`, `halo_task/dedupe.py` | Ruleset v2 item build: replay each held-out game to record the legal build tiles of every decision, and drop pool items whose prompt matches a training row, exactly or near (digits masked). |
| `halo_task/score.py` | Parses a reply in the formats the game accepts, validates each call against the schema and the state, and scores intent agreement with the reference decision. |
| `grpo/`, `grpo_env/`, `game/` | Environmental GRPO: the decision environment and its config (`grpo/README.md`), the branch reward service, and the headless game it runs (the five folders of the game the branch server needs). |
| `halo_task/eval.py` | The eval command. `--backend hf` uses transformers bf16; `--backend openai` uses any OpenAI-compatible server. |

```bash
python3 competition/neon_brass/halo_task/eval.py --model google/gemma-4-E2B-it --items hf://akshayrakheja/neon-brass-decision-eval:eval_v2.jsonl --seeds 0 1 2
python3 competition/neon_brass/halo_task/items.py generate --pool pool_v2.jsonl --exclude eval_v2.jsonl --n 300 --seed 7 --out fresh.jsonl
```

Each item is one decision from a game played on a reserved seed. It holds the exact prompt the model gets, an index of the ids, spots and options valid in that state, and the commands a reference player issued. The judged items are `eval_v2.jsonl` (300 items, ruleset v2, rules-only prompt; how they were built is on the dataset card). The v1 set, `eval.jsonl`, stays in the dataset for reference. The headline metric is `agreement`: the F1 between the reply's intents and the reference's, with invalid calls removed first. The eval also reports `valid_call_rate`, `clean_rate`, `parse_rate` and `plan_rate`. Fed back as a reply, the reference scores 1.0 on all of them.
