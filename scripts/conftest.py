"""Shared pytest configuration for scripts/ tests."""

import pytest


def pytest_configure(config):
    config.addinivalue_line(
        "markers",
        "live_config: test reads and asserts on live project config files "
        "(ArgoCD charts, Helm values, shell scripts). Expected to change "
        "when those files change.",
    )
