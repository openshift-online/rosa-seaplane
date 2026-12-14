#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.13"
# dependencies = [
#     "pytest>=8.0",
#     "PyYAML>=6.0",
# ]
# ///
"""Offline regression tests for API Gateway account-level ownership."""

import re
from fnmatch import fnmatch
from pathlib import Path

import pytest
import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
RC_CONFIG = REPO_ROOT / "terraform" / "config" / "regional-cluster"
API_GATEWAY_MODULE = REPO_ROOT / "terraform" / "modules" / "api-gateway"
RHOBS_MODULE = REPO_ROOT / "terraform" / "modules" / "rhobs-api-gateway"
ACCOUNT_LOGGING_ROLE_NAME = "rosa-seaplane-api-gateway-cloudwatch"


def _module_text(module):
    return "\n".join(path.read_text() for path in sorted(module.glob("*.tf")))


def _hcl_resource_blocks(text):
    """Map each top-level Terraform resource address to its source block."""
    starts = [
        (match, match.start())
        for match in re.finditer(
            r'^resource\s+"([^"]+)"\s+"([^"]+)"\s*\{', text, re.MULTILINE
        )
    ]
    blocks = {}
    for index, (match, start) in enumerate(starts):
        end = starts[index + 1][1] if index + 1 < len(starts) else len(text)
        blocks[f"{match.group(1)}.{match.group(2)}"] = text[start:end]
    return blocks


@pytest.fixture(scope="module")
def api_gateway_module():
    return _module_text(API_GATEWAY_MODULE)


def test_regional_modules_do_not_own_account_level_resources(api_gateway_module):
    """Only account-level provisioning owns the shared role and setting."""
    for module in (api_gateway_module, _module_text(RHOBS_MODULE)):
        declared = set(_hcl_resource_blocks(module))
        assert not any(address.startswith("aws_api_gateway_account.") for address in declared)
        assert not any(
            address.startswith("aws_iam_role.")
            and "apigateway.amazonaws.com" in body
            for address, body in _hcl_resource_blocks(module).items()
        )


def test_module_scoped_role_check_does_not_reintroduce_dependency_cycle(api_gateway_module):
    assert not re.search(r'check\s+"api_gateway_account_logging_role"', api_gateway_module)
    assert not re.search(
        r'data\s+"aws_iam_role"\s+"api_gateway_cloudwatch"', api_gateway_module
    )


def test_rhobs_waits_for_api_gateway_module():
    main = (RC_CONFIG / "main.tf").read_text()
    rhobs = re.search(r'module\s+"rhobs_api_gateway"\s*\{.*?\n\}', main, re.DOTALL)
    assert rhobs
    assert "depends_on = [module.api_gateway]" in rhobs.group(0)


def test_per_cluster_log_destinations_are_preserved(api_gateway_module):
    for text, prefix in (
        (api_gateway_module, "/aws/api-gateway/${var.regional_id}/"),
        (_module_text(RHOBS_MODULE), "/aws/api-gateway/${var.regional_id}-rhobs/"),
    ):
        groups = _hcl_resource_blocks(text)["aws_cloudwatch_log_group.api_gateway_access"]
        assert prefix in groups
        assert "access_log_settings" in text
        assert "aws_cloudwatch_log_group.api_gateway_access.arn" in text


def test_stages_do_not_manage_the_shared_setting(api_gateway_module):
    stage = _hcl_resource_blocks(api_gateway_module)["aws_api_gateway_stage.main"]
    assert "aws_api_gateway_account" not in stage
    assert "aws_cloudwatch_log_group.api_gateway_access" in stage


@pytest.mark.parametrize(
    "config", sorted((REPO_ROOT / "ci" / "janitor").glob("aws-nuke-config*.yaml"))
)
def test_account_logging_role_survives_the_nightly_janitor(config):
    """The durable account-level role and its policy attachment are retained."""

    def matches(entry, name):
        if isinstance(entry, str):
            return entry == name
        if entry.get("property") not in ("Name", "RoleName"):
            return False
        value, kind = entry.get("value", ""), entry.get("type", "exact")
        if kind == "glob":
            return fnmatch(name, value)
        if kind == "contains":
            return value in name
        return value == name

    parsed = yaml.safe_load(config.read_text())
    accounts = parsed.get("accounts") or {}
    if accounts:
        common = set.intersection(*(set(account["presets"]) for account in accounts.values()))
    else:
        common = set(parsed["presets"])

    def filters(resource_type):
        return [
            entry
            for name in common
            for entry in parsed["presets"][name].get("filters", {}).get(resource_type, [])
        ]

    role_name = ACCOUNT_LOGGING_ROLE_NAME
    assert any(matches(entry, role_name) for entry in filters("IAMRole")), config.name
    assert any(
        matches(entry, role_name) for entry in filters("IAMRolePolicyAttachment")
    ), f"{config.name}: {role_name} attachment"


if __name__ == "__main__":
    import pytest

    raise SystemExit(pytest.main([__file__, "-v"]))
