"""Model-tier selection in ai/setup_ollama.sh.

Runs the real script's read-only `tier` subcommand, which prints
"<base> <alternate>" for a RAM size. No Ollama needed; nothing is written.
"""

import os
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent
SCRIPT = REPO / "ai" / "setup_ollama.sh"

# A developer's own config/survive.conf may pin SURVIVE_AI_BASE_MODEL, which
# would (correctly) change every answer below. CI has only the .example file.
pytestmark = pytest.mark.skipif(
    (REPO / "config" / "survive.conf").exists(),
    reason="local config/survive.conf may pin a base model",
)


def _tier(ram_mb, **env):
    clean = {k: v for k, v in os.environ.items() if k != "SURVIVE_AI_BASE_MODEL"}
    result = subprocess.run(
        ["bash", str(SCRIPT), "tier", str(ram_mb)],
        capture_output=True, text=True, check=True, timeout=30,
        env={**clean, **env},
    )
    return result.stdout.split(), result.stderr


@pytest.mark.parametrize("ram_mb,base,alternate", [
    (3800, "gemma4:e2b", "qwen3.5:2b"),     # 4 GB Pi 5
    (6143, "gemma4:e2b", "qwen3.5:2b"),     # just under the 8 GB tier
    (6144, "qwen3.5:4b", "gemma4:e4b"),
    (7900, "qwen3.5:4b", "gemma4:e4b"),     # 8 GB Pi 5 reports ~7.9 GB
    (14335, "qwen3.5:4b", "gemma4:e4b"),
    (14336, "qwen3.5:9b", "gemma4:12b"),
    (15900, "qwen3.5:9b", "gemma4:12b"),    # 16 GB Pi 5
])
def test_ram_tiers(ram_mb, base, alternate):
    models, _ = _tier(ram_mb)
    assert models == [base, alternate]


def test_pinned_base_model_wins_and_alternate_swaps():
    models, _ = _tier(7900, SURVIVE_AI_BASE_MODEL="gemma4:e4b")
    assert models == ["gemma4:e4b", "qwen3.5:4b"]


def test_pinned_unrelated_model_keeps_tier_alternate():
    models, _ = _tier(7900, SURVIVE_AI_BASE_MODEL="phi4-mini:latest")
    assert models == ["phi4-mini:latest", "gemma4:e4b"]


@pytest.mark.parametrize("bad", ["x|y", "a b", "$(reboot)", "name;rm"])
def test_invalid_pin_is_ignored(bad):
    models, stderr = _tier(7900, SURVIVE_AI_BASE_MODEL=bad)
    assert models == ["qwen3.5:4b", "gemma4:e4b"]
    assert "Ignoring SURVIVE_AI_BASE_MODEL" in stderr


def test_tier_does_not_create_the_models_dir():
    # `tier` is read-only: asking which model a machine would get must not
    # create ai_models/ under a storage mount that may not be attached yet
    # (the shipped config points at /mnt/survive).
    models_dir = Path("/mnt/survive/ai_models/ollama")
    existed = models_dir.exists()
    _tier(7900)
    assert models_dir.exists() == existed
