"""Gemma 4 E2B and E4B are ``gemma4`` over a dense ``gemma4_text`` tower (``enable_moe_block: false``). The full-weight
sync takes them; an adapter sync and a bare dense ``gemma4_text`` stay refused."""

from __future__ import annotations

import pytest
from transformers import Gemma4Config, Gemma4TextConfig

from halo.models.moe.config_fields import has_routed_experts
from halo.trainers.grpo.rollout.weight_push import dense_tower_refusal, reject_unsyncable_config
from halo.weight_sync.registry import rollout_backends
from tests.common.models import TINY_GEMMA4_WIDE_HEAD_CONFIG


def _dense_composite() -> Gemma4Config:
    tower = Gemma4TextConfig(**TINY_GEMMA4_WIDE_HEAD_CONFIG, layer_types=["sliding_attention", "full_attention"])
    return Gemma4Config(text_config=tower.to_dict())


def test_premise_the_composite_wraps_a_dense_gemma4_text_tower():
    config = _dense_composite()
    assert config.model_type == "gemma4" and config.text_config.model_type == "gemma4_text"
    assert not has_routed_experts(config)


@pytest.mark.parametrize("backend", rollout_backends())
def test_a_dense_gemma4_composite_takes_the_full_weight_sync(backend):
    assert dense_tower_refusal(_dense_composite()) is None
    reject_unsyncable_config(_dense_composite(), backend)


@pytest.mark.parametrize("backend", rollout_backends())
def test_an_adapter_sync_into_a_dense_gemma4_composite_stays_refused(backend):
    with pytest.raises(ValueError, match="no rollout_adapter_sync into") as refusal:
        reject_unsyncable_config(_dense_composite(), backend, adapter_sync=True)
    assert "Set rollout_adapter_sync: false" in str(refusal.value)
