"""Pytest configuration for the plugin's own tests: the tiers and the rule that keeps them.

Three tiers, selected by marker:

==========================  ====================================  ===========================
tier                        selection                             limit
==========================  ====================================  ===========================
fast (local, every push)    ``-m "not slow and not integration"``  10 s; starts no process
slow (local, on demand)     ``-m "slow and not integration"``      60 s
comprehensive (HPC CI)      no ``-m`` at all                       none
==========================  ====================================  ===========================

Starting a process costs 0.1 to 0.3 s on a managed Windows host, so the fast tier starts none:
a test that is not marked ``slow`` and calls ``subprocess`` fails here, saying so.
"""
from __future__ import annotations

import subprocess

import pytest

FAST_TIER_REFUSAL = (
    "a fast-tier test started a process; mark it @pytest.mark.slow "
    "(and @pytest.mark.integration if it belongs to HPC CI only)"
)


def pytest_configure(config: pytest.Config) -> None:
    """Register the plugin's markers, so ``-m`` selects without warnings."""
    config.addinivalue_line("markers", "unit: fast unit test")
    config.addinivalue_line(
        "markers", "slow: starts a process (git, python); excluded from the fast tier"
    )
    config.addinivalue_line(
        "markers", "integration: comprehensive; runs in HPC CI only, never in a local hook"
    )


@pytest.fixture(autouse=True)
def _no_process_in_the_fast_tier(
    request: pytest.FixtureRequest, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Fail a test outside the ``slow`` tier the moment it starts a process."""
    if request.node.get_closest_marker("slow") is not None:
        return

    def refuse(*args: object, **kwargs: object) -> None:
        pytest.fail(f"{FAST_TIER_REFUSAL}: {args[0] if args else kwargs.get('args')!r}")

    monkeypatch.setattr(subprocess, "Popen", refuse)
