"""Pytest configuration for claude-infra's own Python tests: the tier markers."""
from __future__ import annotations

import pytest


def pytest_configure(config: pytest.Config) -> None:
    """Register the tier markers, so ``-m 'not slow and not integration'`` selects cleanly."""
    config.addinivalue_line("markers", "slow: real git and real tools; 60 s limit for the tier")
    config.addinivalue_line("markers", "integration: comprehensive; HPC CI only")
