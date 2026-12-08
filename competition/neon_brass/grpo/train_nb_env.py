"""Environmental GRPO on Neon Brass decisions: registers ``neon_brass`` and runs Halo's stock script.

torchrun --nproc_per_node=N competition/neon_brass/grpo/train_nb_env.py <config.yaml>

A training run resolves environment_type against the factories registered in the training process and ships the
factory to each Ray actor, which imports this package by its module path (the job runs from /workspace, on
PYTHONPATH, with competition/ copied there).
"""

from competition.neon_brass.grpo.nb_env import NeonBrassDecisionEnvironment
from halo.entrypoints.script import with_distributed_teardown
from halo.environments.registry import register_environment
from scripts.training.grpo.environmental import main

register_environment("neon_brass", lambda env_config: NeonBrassDecisionEnvironment(**env_config))

if __name__ == "__main__":
    with_distributed_teardown(main)()
