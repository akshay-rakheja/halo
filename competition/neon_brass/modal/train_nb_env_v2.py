"""Environmental GRPO on Neon Brass ruleset v2 decisions: registers ``neon_brass`` from the game repo's v2 environment
and runs Halo's stock ``scripts/training/grpo/environmental.py`` (as ../grpo/train_nb_env.py does for v1).

    torchrun --nproc_per_node=N competition/neon_brass/modal/train_nb_env_v2.py <config.yaml>

The v2 environment is the game repo's ``harness/grpo_halo/nb_env.py`` (v2 tools, the v2 scorer in harness/halo_task,
the branch service in harness/grpo_env), unpacked from a ``git archive`` at ``$NB_LANE`` (nb_grpo_modal.py: /nb/lane).
This branch's competition/neon_brass/grpo/nb_env.py and halo_task stay the v1 ones the judged eval uses. A Ray actor
unpickles the factory below, which imports ``nb_env`` by name, so ``$NB_LANE/harness/grpo_halo`` must also be on the
actors' PYTHONPATH (nb_grpo_modal.py sets PYTHONPATH=/workspace:$NB_LANE/harness/grpo_halo for the trainer).
"""

import os
import sys

_GRPO_HALO = os.path.join(os.environ.get("NB_LANE", "/nb/lane"), "harness", "grpo_halo")
if not os.path.isfile(os.path.join(_GRPO_HALO, "nb_env.py")):
    raise SystemExit(f"no nb_env.py in {_GRPO_HALO}: set NB_LANE to the game repo export")
if _GRPO_HALO not in sys.path:
    sys.path.insert(0, _GRPO_HALO)

from nb_env import NeonBrassDecisionEnvironment  # noqa: E402

from halo.entrypoints.script import with_distributed_teardown  # noqa: E402
from halo.environments.registry import register_environment  # noqa: E402
from scripts.training.grpo.environmental import main  # noqa: E402

register_environment("neon_brass", lambda env_config: NeonBrassDecisionEnvironment(**env_config))

if __name__ == "__main__":
    with_distributed_teardown(main)()
