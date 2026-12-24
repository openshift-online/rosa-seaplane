#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.13"
# dependencies = [
#     "PyYAML>=6.0",
#     "Jinja2>=3.1",
#     "pytest>=8.0",
#     "ruamel.yaml>=0.18",
# ]
# ///
"""Unit tests for render.py"""

import copy
import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

from render import (
    _make_jinja_env,
    build_context,
    build_mc_list,
    check_docs,
    cleanup_stale_files,
    collect_leaf_paths,
    deep_merge,
    discover_environments,
    discover_regions,
    load_yaml,
    main,
    resolve_templates,
    scan_annotations,
    scan_template_variables,
    update_docs,
    validate_cluster_topology,
    write_output,
)

# Path to real templates and argocd config for integration-style tests
PROJECT_ROOT = Path(__file__).parent.parent
REAL_TEMPLATES_DIR = PROJECT_ROOT / "config" / "templates"
REAL_ARGOCD_CONFIG_DIR = PROJECT_ROOT / "argocd" / "config"


# Prow sets BUILD_ID, which build_context reads as CI mode. Tests opt in explicitly.
@pytest.fixture(autouse=True)
def _no_ci_build_id(monkeypatch):
    monkeypatch.delenv("BUILD_ID", raising=False)


def _create_config_structure(
    tmp_path,
    global_defaults=None,
    environments=None,
):
    """Helper to create the new config directory structure.

    environments is a dict like:
        {
            "staging": {
                "defaults": { ... },      # config/<env>/defaults.yaml content
                "regions": {
                    "us-east-1": { ... },  # config/<env>/us-east-1.yaml content
                }
            }
        }
    """
    config_dir = tmp_path / "config"
    config_dir.mkdir(exist_ok=True)

    # Start with base required fields (mirrors real config/defaults.yaml)
    base_defaults = {
        "platform_image": "example.invalid/platform:test",
        "worker_node_root_volume_size": 50,
        "aws": {
            "account_id": "",
            "management_cluster_account_id": "000000000000",
        },
        "dns": {
            "domain": "",
        },
        "terraform_tags": {
            "app_code": "infra",
            "service_phase": "dev",
            "cost_center": "000",
        },
        "regional_cluster": {
            "enable_bastion": False,
            "node_instance_families": ["m8i", "m7i"],
            "zoa_lambda_image_tag": "74a0c50043569e25695650c28e91ef0ddc65684d",
            "zoa_runner_image_tag": "74a0c50043569e25695650c28e91ef0ddc65684d",
            "zoa_boundary_image_tag": "74a0c50043569e25695650c28e91ef0ddc65684d",
            "zoa_lambda_source_image": "quay.io/redhat-user-workloads/rosa-tenant/rosa-seaplane-zoa-lambda",
            "zoa_runner_source_image": "quay.io/redhat-user-workloads/rosa-tenant/rosa-seaplane-zoa-runner",
            "zoa_boundary_source_image": "quay.io/redhat-user-workloads/rosa-tenant/rosa-seaplane-zoa-boundary",
            "zoa_boundary_session_idle_timeout_seconds": 3600,
            "zoa_boundary_session_stale_creating_seconds": 900,
            "zoa_boundary_session_max_duration_hours": 4,
            "zoa_lambda_api_concurrency": 50,
            "zoa_lambda_worker_concurrency": 10,
            "zoa_lambda_access_concurrency": 10,
        },
        "management_cluster_defaults": {
            "enable_bastion": False,
            "node_instance_families": ["m8i", "m7i"],
            "hcp_slot_count": 0,
        },
        "observability": {
            "pagerduty": {
                "enabled": False,
                "escalation_policy_id": "",
            },
        },
        "applications": {
            "regional-cluster": {
                "maestro": {
                    "iotLogLevel": "WARN",
                },
            },
        },
    }

    # Merge test-provided defaults on top
    if global_defaults:
        final_defaults = deep_merge(base_defaults, global_defaults)
    else:
        final_defaults = base_defaults

    # Global defaults (always create)
    (config_dir / "defaults.yaml").write_text(yaml.dump(final_defaults))

    # Copy real templates
    templates_dest = config_dir / "templates"
    if REAL_TEMPLATES_DIR.exists():
        shutil.copytree(REAL_TEMPLATES_DIR, templates_dest, dirs_exist_ok=True)

    # Environment configs
    if environments:
        for env_name, env_data in environments.items():
            env_dir = config_dir / env_name
            env_dir.mkdir(exist_ok=True)

            env_defaults = env_data.get("defaults", {})
            (env_dir / "defaults.yaml").write_text(yaml.dump(env_defaults))

            for region_name, region_config in env_data.get("regions", {}).items():
                (env_dir / f"{region_name}.yaml").write_text(
                    yaml.dump(region_config)
                )

    return config_dir


def _create_argocd_config(tmp_path, cluster_types=None):
    """Helper to create argocd/config directory with cluster type dirs."""
    if cluster_types is None:
        cluster_types = ["regional-cluster", "management-cluster"]

    argocd_config_dir = tmp_path / "argocd" / "config"
    argocd_config_dir.mkdir(parents=True, exist_ok=True)

    for ct in cluster_types:
        (argocd_config_dir / ct).mkdir(exist_ok=True)

    # Copy base applicationset from real project
    appset_src = REAL_ARGOCD_CONFIG_DIR / "applicationset"
    appset_dest = argocd_config_dir / "applicationset"
    if appset_src.exists():
        shutil.copytree(appset_src, appset_dest, dirs_exist_ok=True)
    else:
        # Create a minimal base applicationset
        appset_dest.mkdir(exist_ok=True)
        _write_base_applicationset(appset_dest)

    return argocd_config_dir


def _write_base_applicationset(appset_dir):
    """Write a minimal base-applicationset.yaml for testing."""
    appset = {
        "spec": {
            "generators": [
                {
                    "matrix": {
                        "generators": [
                            {"clusters": {}},
                            {"git": {"revision": "HEAD"}},
                        ]
                    }
                }
            ],
            "template": {
                "spec": {
                    "sources": [
                        {"targetRevision": "HEAD", "path": "chart"},
                        {"targetRevision": "HEAD", "ref": "values"},
                    ]
                }
            },
        }
    }
    with open(appset_dir / "base-applicationset.yaml", "w") as f:
        yaml.dump(appset, f)


# =============================================================================
# load_yaml
# =============================================================================


class TestLoadYaml:
    def test_returns_parsed_content(self, tmp_path):
        f = tmp_path / "test.yaml"
        f.write_text("key: value\nnested:\n  a: 1\n")
        assert load_yaml(f) == {"key": "value", "nested": {"a": 1}}

    def test_returns_empty_dict_for_missing_file(self, tmp_path):
        assert load_yaml(tmp_path / "nonexistent.yaml") == {}

    def test_returns_empty_dict_for_empty_file(self, tmp_path):
        f = tmp_path / "empty.yaml"
        f.write_text("")
        assert load_yaml(f) == {}

    def test_returns_empty_dict_for_null_content(self, tmp_path):
        f = tmp_path / "null.yaml"
        f.write_text("---\n")
        assert load_yaml(f) == {}


# =============================================================================
# discover_environments
# =============================================================================


class TestDiscoverEnvironments:
    def test_finds_environments_with_defaults_yaml(self, tmp_path):
        config_dir = tmp_path / "config"
        config_dir.mkdir()
        staging = config_dir / "staging"
        staging.mkdir()
        (staging / "defaults.yaml").write_text("revision: main\n")
        prod = config_dir / "prod"
        prod.mkdir()
        (prod / "defaults.yaml").write_text("revision: main\n")

        result = discover_environments(config_dir)
        assert sorted(result) == ["prod", "staging"]

    def test_excludes_dirs_without_defaults_yaml(self, tmp_path):
        config_dir = tmp_path / "config"
        config_dir.mkdir()
        staging = config_dir / "staging"
        staging.mkdir()
        (staging / "defaults.yaml").write_text("revision: main\n")
        # This dir has no defaults.yaml, should be excluded
        (config_dir / "incomplete").mkdir()

        result = discover_environments(config_dir)
        assert result == ["staging"]

    def test_excludes_templates_directory(self, tmp_path):
        config_dir = tmp_path / "config"
        config_dir.mkdir()
        templates = config_dir / "templates"
        templates.mkdir()
        (templates / "defaults.yaml").write_text("something\n")

        result = discover_environments(config_dir)
        assert result == []

    def test_excludes_hidden_directories(self, tmp_path):
        config_dir = tmp_path / "config"
        config_dir.mkdir()
        hidden = config_dir / ".hidden"
        hidden.mkdir()
        (hidden / "defaults.yaml").write_text("revision: main\n")

        result = discover_environments(config_dir)
        assert result == []

    def test_returns_sorted(self, tmp_path):
        config_dir = tmp_path / "config"
        config_dir.mkdir()
        for name in ["zebra", "alpha", "middle"]:
            d = config_dir / name
            d.mkdir()
            (d / "defaults.yaml").write_text("{}\n")

        result = discover_environments(config_dir)
        assert result == ["alpha", "middle", "zebra"]

    def test_returns_empty_for_no_environments(self, tmp_path):
        config_dir = tmp_path / "config"
        config_dir.mkdir()
        result = discover_environments(config_dir)
        assert result == []


# =============================================================================
# discover_regions
# =============================================================================


class TestDiscoverRegions:
    def test_finds_region_yaml_files(self, tmp_path):
        env_dir = tmp_path / "staging"
        env_dir.mkdir()
        (env_dir / "defaults.yaml").write_text("{}\n")
        (env_dir / "us-east-1.yaml").write_text("{}\n")
        (env_dir / "us-west-2.yaml").write_text("{}\n")

        result = discover_regions(env_dir)
        assert sorted(result) == ["us-east-1", "us-west-2"]

    def test_excludes_defaults_yaml(self, tmp_path):
        env_dir = tmp_path / "staging"
        env_dir.mkdir()
        (env_dir / "defaults.yaml").write_text("{}\n")
        (env_dir / "us-east-1.yaml").write_text("{}\n")

        result = discover_regions(env_dir)
        assert result == ["us-east-1"]

    def test_returns_empty_for_no_regions(self, tmp_path):
        env_dir = tmp_path / "staging"
        env_dir.mkdir()
        (env_dir / "defaults.yaml").write_text("{}\n")

        result = discover_regions(env_dir)
        assert result == []

    def test_returns_sorted(self, tmp_path):
        env_dir = tmp_path / "staging"
        env_dir.mkdir()
        (env_dir / "eu-west-1.yaml").write_text("{}\n")
        (env_dir / "ap-southeast-1.yaml").write_text("{}\n")
        (env_dir / "us-east-1.yaml").write_text("{}\n")

        result = discover_regions(env_dir)
        assert result == ["ap-southeast-1", "eu-west-1", "us-east-1"]


# =============================================================================
# deep_merge
# =============================================================================


class TestDeepMerge:
    def test_flat_merge(self):
        assert deep_merge({"a": 1}, {"b": 2}) == {"a": 1, "b": 2}

    def test_overlay_overrides_base(self):
        assert deep_merge({"a": 1}, {"a": 2}) == {"a": 2}

    def test_nested_merge(self):
        base = {"x": {"a": 1, "b": 2}}
        overlay = {"x": {"b": 3, "c": 4}}
        assert deep_merge(base, overlay) == {"x": {"a": 1, "b": 3, "c": 4}}

    def test_deeply_nested_merge(self):
        base = {"x": {"y": {"a": 1}}}
        overlay = {"x": {"y": {"b": 2}}}
        assert deep_merge(base, overlay) == {"x": {"y": {"a": 1, "b": 2}}}

    def test_overlay_replaces_non_dict_with_dict(self):
        assert deep_merge({"a": 1}, {"a": {"nested": True}}) == {
            "a": {"nested": True}
        }

    def test_overlay_replaces_dict_with_non_dict(self):
        assert deep_merge({"a": {"nested": True}}, {"a": "flat"}) == {"a": "flat"}

    def test_does_not_mutate_base(self):
        base = {"a": {"b": 1}}
        overlay = {"a": {"c": 2}}
        deep_merge(base, overlay)
        assert base == {"a": {"b": 1}}

    def test_empty_base(self):
        assert deep_merge({}, {"a": 1}) == {"a": 1}

    def test_empty_overlay(self):
        assert deep_merge({"a": 1}, {}) == {"a": 1}

    def test_both_empty(self):
        assert deep_merge({}, {}) == {}


# =============================================================================
# resolve_templates
# =============================================================================


class TestResolveTemplates:
    def test_simple_string_substitution(self):
        result = resolve_templates("hello {{ name }}", {"name": "world"})
        assert result == "hello world"

    def test_no_template_in_string(self):
        assert resolve_templates("plain text", {}) == "plain text"

    def test_dict_values_resolved(self):
        data = {"key": "{{ env }}-value", "static": "no-change"}
        result = resolve_templates(data, {"env": "prod"})
        assert result == {"key": "prod-value", "static": "no-change"}

    def test_list_values_resolved(self):
        data = ["{{ a }}", "{{ b }}"]
        result = resolve_templates(data, {"a": "x", "b": "y"})
        assert result == ["x", "y"]

    def test_nested_structures(self):
        data = {"outer": {"inner": "{{ val }}"}}
        result = resolve_templates(data, {"val": "resolved"})
        assert result == {"outer": {"inner": "resolved"}}

    def test_non_string_passthrough(self):
        assert resolve_templates(42, {}) == 42
        assert resolve_templates(True, {}) is True
        assert resolve_templates(None, {}) is None

    def test_mixed_list(self):
        data = ["{{ x }}", 42, {"k": "{{ x }}"}]
        result = resolve_templates(data, {"x": "val"})
        assert result == ["val", 42, {"k": "val"}]

    def test_plain_string_false_not_coerced(self):
        result = resolve_templates("false", {})
        assert result == "false"

    def test_undefined_variable_raises(self):
        with pytest.raises(ValueError, match="undefined"):
            resolve_templates("{{ regional_cluster.observe.nothere }}", {})

    def test_undefined_nested_with_default_ok(self):
        result = resolve_templates(
            "{{ regional_cluster.observe.nothere | default('fallback') }}", {}
        )
        assert result == "fallback"

    def test_undefined_in_dict_raises(self):
        data = {"key": "{{ missing.nested.path }}"}
        with pytest.raises(ValueError, match="undefined"):
            resolve_templates(data, {})


# =============================================================================
# tojson filter — undefined detection
# =============================================================================


class TestTojsonUndefinedDetection:
    def _render(self, template_str, context=None):
        env = _make_jinja_env()
        return env.from_string(template_str).render(context or {})

    def test_top_level_undefined_raises(self):
        with pytest.raises(ValueError, match="undefined variable passed to tojson"):
            self._render("{{ missing | tojson }}")

    def test_nested_undefined_in_dict_raises(self):
        with pytest.raises(ValueError, match="undefined variable passed to tojson"):
            self._render(
                '{{ {"key": parent.missing_child} | tojson }}',
                {"parent": {"other": "exists"}},
            )

    def test_nested_undefined_in_list_raises(self):
        with pytest.raises(ValueError, match="undefined variable passed to tojson"):
            self._render(
                "{{ [1, parent.missing_child] | tojson }}",
                {"parent": {"other": "exists"}},
            )

    def test_defined_values_serialize(self):
        result = self._render("{{ val | tojson }}", {"val": {"a": [1, True]}})
        assert '"a"' in result
        assert "1" in result

    def test_default_filter_bypasses_check(self):
        result = self._render('{{ missing | default("ok") | tojson }}')
        assert '"ok"' in result


# =============================================================================
# resolve_templates — type preservation
# =============================================================================


class TestResolveTemplatesTypePreservation:
    """Verify that resolve_templates preserves value types when values are
    referenced via Jinja2 templates.  Two invariants:

    1. String values that *look like* other types (e.g. "42", "true") must
       remain strings — no silent coercion.
    2. Native ints, bools, and floats must remain their original type when
       referenced through a template expression.
    """

    # -----------------------------------------------------------------
    # Category 1: Strings that look like other types stay strings
    # -----------------------------------------------------------------

    @pytest.mark.parametrize(
        "string_val",
        ["42", "001", "true", "on", "yes", "0.15"],
        ids=["int-like", "leading-zero", "bool-true", "bool-on", "bool-yes", "float-like"],
    )
    def test_string_direct_not_coerced(self, string_val):
        """A string value rendered via {{ val }} must stay a string."""
        result = resolve_templates("{{ val }}", {"val": string_val})
        assert result == string_val
        assert type(result) is str

    @pytest.mark.parametrize(
        "string_val",
        ["42", "001", "true", "on", "yes", "0.15"],
        ids=["int-like", "leading-zero", "bool-true", "bool-on", "bool-yes", "float-like"],
    )
    def test_string_cross_reference_not_coerced(self, string_val):
        """A string defined in one part of the config and referenced elsewhere
        must remain a string after two rounds of resolve_templates."""
        config = {"settings": {"port": string_val}}
        resolved_config = resolve_templates(config, {})
        result = resolve_templates(
            "{{ settings.port }}", resolved_config
        )
        assert result == string_val
        assert type(result) is str

    # -----------------------------------------------------------------
    # Category 2: Native types stay native when referenced
    # -----------------------------------------------------------------

    def test_native_int_preserved(self):
        """An int value referenced via {{ val }} must remain an int."""
        result = resolve_templates("{{ val }}", {"val": 42})
        assert result == 42
        assert type(result) is int

    def test_native_bool_true_preserved(self):
        """A True bool referenced via {{ val }} must remain True (bool)."""
        result = resolve_templates("{{ val }}", {"val": True})
        assert result is True
        assert type(result) is bool

    def test_native_bool_false_preserved(self):
        """A False bool referenced via {{ val }} must remain False (bool)."""
        result = resolve_templates("{{ val }}", {"val": False})
        assert result is False
        assert type(result) is bool

    def test_native_float_preserved(self):
        """A float value referenced via {{ val }} must remain a float."""
        result = resolve_templates("{{ val }}", {"val": 0.15})
        assert result == 0.15
        assert type(result) is float

    def test_native_int_cross_reference_preserved(self):
        """An int defined in config and referenced elsewhere stays int."""
        config = {"settings": {"port": 8080}}
        resolved_config = resolve_templates(config, {})
        result = resolve_templates("{{ settings.port }}", resolved_config)
        assert result == 8080
        assert type(result) is int

    def test_native_bool_cross_reference_preserved(self):
        """A bool defined in config and referenced elsewhere stays bool."""
        config = {"features": {"enabled": True}}
        resolved_config = resolve_templates(config, {})
        result = resolve_templates("{{ features.enabled }}", resolved_config)
        assert result is True
        assert type(result) is bool

    def test_native_float_cross_reference_preserved(self):
        """A float defined in config and referenced elsewhere stays float."""
        config = {"settings": {"ratio": 0.15}}
        resolved_config = resolve_templates(config, {})
        result = resolve_templates("{{ settings.ratio }}", resolved_config)
        assert result == 0.15
        assert type(result) is float

    # -----------------------------------------------------------------
    # Mixed: native types in nested structures
    # -----------------------------------------------------------------

    def test_mixed_types_in_dict_preserved(self):
        """A dict with mixed native types preserves all types."""
        config = {
            "str_val": "hello",
            "int_val": 42,
            "bool_val": True,
            "float_val": 0.15,
            "str_that_looks_int": "001",
            "str_that_looks_bool": "true",
        }
        result = resolve_templates(config, {})
        assert type(result["str_val"]) is str
        assert type(result["int_val"]) is int
        assert type(result["bool_val"]) is bool
        assert type(result["float_val"]) is float
        assert result["str_that_looks_int"] == "001"
        assert type(result["str_that_looks_int"]) is str
        assert result["str_that_looks_bool"] == "true"
        assert type(result["str_that_looks_bool"]) is str

    # -----------------------------------------------------------------
    # Category 3: Native types preserved through filter expressions
    # -----------------------------------------------------------------

    def test_bool_false_with_default_filter_preserved(self):
        """A False bool rendered via {{ val | default(false) }} must stay bool."""
        result = resolve_templates("{{ val | default(false) }}", {"val": False})
        assert result is False
        assert type(result) is bool

    def test_bool_true_with_default_filter_preserved(self):
        """A True bool rendered via {{ val | default(false) }} must stay bool."""
        result = resolve_templates("{{ val | default(false) }}", {"val": True})
        assert result is True
        assert type(result) is bool

    def test_bool_default_fallback_preserved(self):
        """When the base var is missing, the type is inferred from the
        default() literal and the rendered result is coerced to match."""
        result = resolve_templates("{{ missing | default(false) }}", {})
        assert result is False
        assert type(result) is bool

    def test_int_with_default_filter_preserved(self):
        """An int rendered via {{ val | default(0) }} must stay int."""
        result = resolve_templates("{{ val | default(0) }}", {"val": 42})
        assert result == 42
        assert type(result) is int

    def test_float_with_default_filter_preserved(self):
        """A float rendered via {{ val | default(0.0) }} must stay float."""
        result = resolve_templates("{{ val | default(0.0) }}", {"val": 0.15})
        assert result == 0.15
        assert type(result) is float

    def test_string_with_default_filter_not_coerced(self):
        """A string value with a default filter must stay a string."""
        result = resolve_templates('{{ val | default("fallback") }}', {"val": "001"})
        assert result == "001"
        assert type(result) is str

    def test_bool_cross_reference_with_default_preserved(self):
        """A bool defined in config and referenced with | default stays bool."""
        config = {"features": {"enabled": False}}
        resolved_config = resolve_templates(config, {})
        result = resolve_templates(
            "{{ features.enabled | default(false) }}", resolved_config
        )
        assert result is False
        assert type(result) is bool

    def test_string_bool_with_default_not_coerced(self):
        """A string 'true' with a default filter must stay a string."""
        result = resolve_templates('{{ val | default("nope") }}', {"val": "true"})
        assert result == "true"
        assert type(result) is str

    # -----------------------------------------------------------------
    # Category 4: Default fallback type detection (base var missing)
    # -----------------------------------------------------------------

    def test_default_fallback_bool_true(self):
        """default(true) with missing base var produces True (bool)."""
        result = resolve_templates("{{ missing | default(true) }}", {})
        assert result is True
        assert type(result) is bool

    def test_default_fallback_int(self):
        """default(42) with missing base var produces 42 (int)."""
        result = resolve_templates("{{ missing | default(42) }}", {})
        assert result == 42
        assert type(result) is int

    def test_default_fallback_float(self):
        """default(0.5) with missing base var produces 0.5 (float)."""
        result = resolve_templates("{{ missing | default(0.5) }}", {})
        assert result == 0.5
        assert type(result) is float

    def test_default_fallback_quoted_string(self):
        """default("hello") with missing base var produces 'hello' (str)."""
        result = resolve_templates('{{ missing | default("hello") }}', {})
        assert result == "hello"
        assert type(result) is str

    def test_default_fallback_variable_lookup(self):
        """default(some_var) where some_var is a bool in context preserves bool."""
        result = resolve_templates(
            "{{ missing | default(features.enabled) }}",
            {"features": {"enabled": False}},
        )
        assert result is False
        assert type(result) is bool

    def test_default_fallback_variable_lookup_int(self):
        """default(some_var) where some_var is an int in context preserves int."""
        result = resolve_templates(
            "{{ missing | default(settings.port) }}",
            {"settings": {"port": 8080}},
        )
        assert result == 8080
        assert type(result) is int

    def test_default_fallback_variable_also_missing(self):
        """default(also_missing) where both vars are missing raises ValueError."""
        with pytest.raises(ValueError, match="undefined variable"):
            resolve_templates("{{ missing | default(also_missing) }}", {})


# =============================================================================
# write_output
# =============================================================================


class TestWriteOutput:
    def test_creates_file_with_content(self, tmp_path):
        output = tmp_path / "sub" / "output.txt"
        write_output("hello world", output)
        assert output.exists()
        assert output.read_text() == "hello world\n"

    def test_creates_parent_directories(self, tmp_path):
        output = tmp_path / "deep" / "nested" / "dir" / "file.txt"
        write_output("content", output)
        assert output.exists()

    def test_adds_trailing_newline(self, tmp_path):
        output = tmp_path / "file.txt"
        write_output("no newline", output)
        assert output.read_text().endswith("\n")

    def test_preserves_existing_trailing_newline(self, tmp_path):
        output = tmp_path / "file.txt"
        write_output("has newline\n", output)
        content = output.read_text()
        assert content == "has newline\n"
        assert not content.endswith("\n\n")


# =============================================================================
# build_context
# =============================================================================


class TestBuildContext:
    def test_injects_identity_variables(self):
        ctx = build_context({}, "staging", "us-east-1", "")
        assert ctx["environment"] == "staging"
        assert ctx["aws_region"] == "us-east-1"

    def test_eph_prefix_injected(self):
        ctx = build_context({}, "staging", "us-east-1", "xg4y")
        assert ctx["eph_prefix"] == "xg4y"

    def test_resolves_account_id_template(self):
        merged = {"aws": {"account_id": "account-{{ environment }}-{{ aws_region }}"}}
        ctx = build_context(merged, "staging", "us-east-1", "")
        assert ctx["account_id"] == "account-staging-us-east-1"

    def test_resolves_terraform_common_templates(self):
        merged = {"terraform_tags": {"region": "{{ aws_region }}"}}
        ctx = build_context(merged, "prod", "eu-west-1", "")
        assert ctx["terraform_tags"]["region"] == "eu-west-1"

    def test_write_sre_tools_true_raises_for_non_ephemeral(self):
        merged = {"regional_cluster": {"enable_write_sre_tools": True}}
        with pytest.raises(ValueError, match="can only be true for ephemeral"):
            build_context(merged, "integration", "us-east-1", "")

    def test_write_sre_tools_true_raises_for_production(self):
        merged = {"regional_cluster": {"enable_write_sre_tools": True}}
        with pytest.raises(ValueError, match="can only be true for ephemeral"):
            build_context(merged, "production", "us-east-1", "")

    def test_write_sre_tools_true_allowed_for_ephemeral(self):
        merged = {"regional_cluster": {"enable_write_sre_tools": True}}
        ctx = build_context(merged, "ephemeral", "us-east-1", "xg4y")
        assert ctx["regional_cluster"]["enable_write_sre_tools"] is True

    def test_write_sre_tools_true_allowed_for_inheriting_ephemeral(self):
        merged = {"regional_cluster": {"enable_write_sre_tools": True}}
        ctx = build_context(merged, "mc-only", "us-east-1", "xg4y", ephemeral=True)
        assert ctx["regional_cluster"]["enable_write_sre_tools"] is True

    @pytest.mark.parametrize("env,ephemeral,expected", [
        ("ephemeral", None, True),
        ("mc-only", True, True),  # inherits ephemeral (main() passes ephemeral=True)
        ("integration", None, False),
    ])
    def test_ci_only_for_ephemeral_environments(self, monkeypatch, env, ephemeral, expected):
        monkeypatch.setenv("BUILD_ID", "prow-123")
        ctx = build_context({}, env, "us-east-1", "xg4y", ephemeral=ephemeral)
        assert ctx["ci"] is expected

    def test_write_sre_tools_false_allowed_for_any_environment(self):
        for env in ["integration", "production", "ephemeral"]:
            merged = {"regional_cluster": {"enable_write_sre_tools": False}}
            ctx = build_context(merged, env, "us-east-1", "")
            assert ctx["regional_cluster"]["enable_write_sre_tools"] is False



# =============================================================================
# build_mc_list
# =============================================================================


class TestBuildMcList:
    def test_builds_mc_entries(self):
        merged = {"provision_mcs": {"mc01": {"account_id": "111"}}}
        ctx = build_context(merged, "staging", "us-east-1", "")
        mc_list = build_mc_list(ctx, merged, "")
        assert len(mc_list) == 1
        assert mc_list[0]["management_id"] == "mc01"
        assert mc_list[0]["account_id"] == "111"

    def test_eph_prefix_applied(self):
        merged = {"provision_mcs": {"mc01": {"account_id": "111"}}}
        ctx = build_context(merged, "staging", "us-east-1", "xg4y")
        mc_list = build_mc_list(ctx, merged, "xg4y")
        assert mc_list[0]["management_id"] == "xg4y-mc01"

    def test_shared_ids_do_not_duplicate_suffixes(self):
        merged = {
            "provision_mcs": {"mc01": {"account_id": "111"}},
        }
        ctx = build_context(merged, "staging", "us-east-1", "")
        mc_list = build_mc_list(ctx, merged, "")

        assert ctx["regional_id"] == "regional"
        assert mc_list[0]["management_id"] == "mc01"

    def test_ephemeral_ids_keep_prefix(self):
        merged = {"provision_mcs": {"mc01": {"account_id": "111"}}}
        ctx = build_context(merged, "ephemeral", "us-east-1", "beb87f69")
        mc_list = build_mc_list(ctx, merged, "beb87f69")

        assert ctx["regional_id"] == "beb87f69-regional"
        assert mc_list[0]["management_id"] == "beb87f69-mc01"

    def test_default_account_id(self):
        merged = {
            "aws": {"management_cluster_account_id": "default-account"},
            "provision_mcs": {"mc01": {}},
        }
        ctx = build_context(merged, "staging", "us-east-1", "")
        mc_list = build_mc_list(ctx, merged, "")
        assert mc_list[0]["account_id"] == "default-account"

    def test_explicit_account_overrides_default(self):
        merged = {
            "aws": {"management_cluster_account_id": "default-account"},
            "provision_mcs": {"mc01": {"account_id": "explicit-account"}},
        }
        ctx = build_context(merged, "staging", "us-east-1", "")
        mc_list = build_mc_list(ctx, merged, "")
        assert mc_list[0]["account_id"] == "explicit-account"

    def test_cluster_prefix_template_resolution(self):
        merged = {
            "aws": {"management_cluster_account_id": "mc-{{ cluster_prefix }}-{{ aws_region }}"},
            "provision_mcs": {"mc01": {}},
        }
        ctx = build_context(merged, "staging", "us-east-1", "")
        mc_list = build_mc_list(ctx, merged, "")
        assert mc_list[0]["account_id"] == "mc-mc01-us-east-1"


class TestClusterTopologyValidation:
    def test_rejects_duplicate_rc_and_mc_ids(self):
        merged = {
            "provision_mcs": {"mc01": {"account_id": "111"}},
            "aws": {"management_cluster_account_id": "222"},
            "cluster_naming": {
                "rc_pattern": "{prefix}-cluster",
                "mc_pattern": "{prefix}-cluster",
            },
        }
        ctx = build_context(merged, "integration", "us-east-1", "")
        mc_list = build_mc_list(ctx, merged, "")

        with pytest.raises(ValueError, match="used by both"):
            validate_cluster_topology(merged, ctx, mc_list, "integration", "us-east-1")

    def test_rejects_missing_mc_account(self):
        merged = {"provision_mcs": {"mc01": {}}}
        ctx = build_context(merged, "integration", "us-east-1", "")
        mc_list = build_mc_list(ctx, merged, "")
        mc_list[0].pop("account_id", None)

        with pytest.raises(ValueError, match="no account_id"):
            validate_cluster_topology(merged, ctx, mc_list, "integration", "us-east-1")

    @pytest.mark.parametrize("enable_zoa,ok", [(None, False), (True, False), (False, True)])
    def test_zoa_requires_regional_platform(self, enable_zoa, ok):
        merged = {
            "provision_mcs": {"mc01": {"account_id": "111"}},
            "regional_cluster": {"enable_regional_platform": False},
            "management_cluster_defaults": {} if enable_zoa is None else {"enable_zoa": enable_zoa},
        }
        ctx = build_context(merged, "integration", "us-east-1", "")
        mc_list = build_mc_list(ctx, merged, "")
        if ok:
            validate_cluster_topology(merged, ctx, mc_list, "integration", "us-east-1")
        else:
            with pytest.raises(ValueError, match="enable_zoa must be false"):
                validate_cluster_topology(merged, ctx, mc_list, "integration", "us-east-1")


# =============================================================================
# cleanup_stale_files
# =============================================================================


class TestCleanupStaleFiles:
    def test_removes_orphaned_input_directories_after_template_rename(self, tmp_path):
        region_dir = tmp_path / "staging" / "us-east-1"
        for name in ("obsolete-cluster-inputs", "pipeline-regional-cluster-inputs", "argocd-bootstrap-regional-cluster"):
            (region_dir / name).mkdir(parents=True)

        cleanup_stale_files(
            valid_envs={"staging"},
            env_regions={"staging": {"us-east-1"}},
            env_region_mcs={"staging": {"us-east-1": set()}},
            deploy_dir=tmp_path,
        )

        assert not (region_dir / "obsolete-cluster-inputs").exists()
        assert (region_dir / "pipeline-regional-cluster-inputs").is_dir()
        assert (region_dir / "argocd-bootstrap-regional-cluster").is_dir()

    def test_removes_stale_environment(self, tmp_path):
        deploy_dir = tmp_path / "deploy"
        stale_dir = deploy_dir / "old-env" / "us-east-1"
        stale_dir.mkdir(parents=True)
        (stale_dir / "file.txt").touch()

        cleanup_stale_files(
            valid_envs={"staging"},
            env_regions={"staging": {"us-east-1"}},
            env_region_mcs={"staging": {"us-east-1": set()}},
            deploy_dir=deploy_dir,
        )

        assert not (deploy_dir / "old-env").exists()

    def test_removes_stale_region(self, tmp_path):
        deploy_dir = tmp_path / "deploy"
        stale_dir = deploy_dir / "staging" / "us-west-2"
        stale_dir.mkdir(parents=True)
        (stale_dir / "file.txt").touch()
        valid_dir = deploy_dir / "staging" / "us-east-1"
        valid_dir.mkdir(parents=True)

        cleanup_stale_files(
            valid_envs={"staging"},
            env_regions={"staging": {"us-east-1"}},
            env_region_mcs={"staging": {"us-east-1": set()}},
            deploy_dir=deploy_dir,
        )

        assert not (deploy_dir / "staging" / "us-west-2").exists()
        assert (deploy_dir / "staging" / "us-east-1").exists()

    def test_keeps_valid_region(self, tmp_path):
        deploy_dir = tmp_path / "deploy"
        valid_dir = deploy_dir / "staging" / "us-east-1"
        valid_dir.mkdir(parents=True)
        (valid_dir / "file.txt").touch()

        cleanup_stale_files(
            valid_envs={"staging"},
            env_regions={"staging": {"us-east-1"}},
            env_region_mcs={"staging": {"us-east-1": set()}},
            deploy_dir=deploy_dir,
        )

        assert (deploy_dir / "staging" / "us-east-1").exists()

    def test_removes_stale_mc_input_directories(self, tmp_path):
        deploy_dir = tmp_path / "deploy"
        region_dir = deploy_dir / "staging" / "us-east-1"
        # Valid MC dir
        (region_dir / "pipeline-management-cluster-mc01-inputs").mkdir(parents=True)
        # Stale MC dir
        (region_dir / "pipeline-management-cluster-mc02-inputs").mkdir(parents=True)

        cleanup_stale_files(
            valid_envs={"staging"},
            env_regions={"staging": {"us-east-1"}},
            env_region_mcs={"staging": {"us-east-1": {"mc01"}}},
            deploy_dir=deploy_dir,
        )

        assert (
            region_dir / "pipeline-management-cluster-mc01-inputs"
        ).exists()
        assert not (
            region_dir / "pipeline-management-cluster-mc02-inputs"
        ).exists()

    def test_removes_stale_mc_provisioner_files(self, tmp_path):
        deploy_dir = tmp_path / "deploy"
        prov_dir = deploy_dir / "staging" / "us-east-1" / "pipeline-provisioner-inputs"
        prov_dir.mkdir(parents=True)
        (prov_dir / "management-cluster-mc01.json").touch()
        (prov_dir / "management-cluster-mc02.json").touch()  # stale

        cleanup_stale_files(
            valid_envs={"staging"},
            env_regions={"staging": {"us-east-1"}},
            env_region_mcs={"staging": {"us-east-1": {"mc01"}}},
            deploy_dir=deploy_dir,
        )

        assert (prov_dir / "management-cluster-mc01.json").exists()
        assert not (prov_dir / "management-cluster-mc02.json").exists()

    def test_no_op_when_deploy_dir_missing(self, tmp_path):
        deploy_dir = tmp_path / "nonexistent"
        cleanup_stale_files(
            valid_envs=set(),
            env_regions={},
            env_region_mcs={},
            deploy_dir=deploy_dir,
        )  # should not raise

    def test_ignores_hidden_directories(self, tmp_path):
        deploy_dir = tmp_path / "deploy"
        hidden = deploy_dir / ".hidden"
        hidden.mkdir(parents=True)
        (hidden / "file.txt").touch()

        cleanup_stale_files(
            valid_envs=set(),
            env_regions={},
            env_region_mcs={},
            deploy_dir=deploy_dir,
        )

        assert hidden.exists()


# =============================================================================
# Integration tests: config merge + output files
# =============================================================================


class TestConfigMergeAndRendering:
    """Tests that exercise the full merge chain (global -> env -> region)
    by creating config structures and verifying the merged output."""

    def test_deep_merge_inheritance(self, tmp_path):
        """Global defaults are merged with env defaults and region config."""
        global_defaults = {
            "terraform_common": {"app_code": "infra", "service_phase": "dev"},
        }
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults=global_defaults,
            environments={
                "staging": {
                    "defaults": {"terraform_common": {"service_phase": "staging"}},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "staging" / "defaults.yaml")
        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)

        assert merged["terraform_common"]["app_code"] == "infra"
        assert merged["terraform_common"]["service_phase"] == "staging"

    def test_region_level_overrides_env_and_defaults(self, tmp_path):
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={"terraform_common": {"key": "default"}},
            environments={
                "staging": {
                    "defaults": {"terraform_common": {"key": "env"}},
                    "regions": {
                        "us-east-1": {
                            "terraform_common": {"key": "region"},
                            "provision_mcs": {},
                        },
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "staging" / "defaults.yaml")
        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)

        assert merged["terraform_common"]["key"] == "region"

    def test_jinja2_templates_resolved_in_terraform(self, tmp_path):
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={
                "terraform_tags": {
                    "region": "{{ aws_region }}",
                    "env": "{{ environment }}",
                },
            },
            environments={
                "prod": {
                    "defaults": {},
                    "regions": {
                        "eu-west-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "prod" / "defaults.yaml")
        rc = load_yaml(config_dir / "prod" / "eu-west-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)

        ctx = build_context(merged, "prod", "eu-west-1", "")
        assert ctx["terraform_tags"]["region"] == "eu-west-1"
        assert ctx["terraform_tags"]["env"] == "prod"

    def test_provision_mcs_in_region(self, tmp_path):
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {
                                "mc01": {"account_id": "111"},
                                "mc02": {"account_id": "222"},
                            },
                        },
                    },
                }
            },
        )

        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        mc_dict = rc.get("provision_mcs", {})
        assert len(mc_dict) == 2
        assert "mc01" in mc_dict
        assert "mc02" in mc_dict

    def test_management_cluster_default_account_id(self, tmp_path):
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={
                "aws": {"management_cluster_account_id": "default-mc-account"},
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {"mc01": {}},
                        },
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "staging" / "defaults.yaml")
        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)
        ctx = build_context(merged, "staging", "us-east-1", "")
        mc_list = build_mc_list(ctx, merged, "")
        assert mc_list[0]["account_id"] == "default-mc-account"

    def test_management_cluster_explicit_account_overrides_default(self, tmp_path):
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={
                "aws": {"management_cluster_account_id": "default-mc-account"},
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {
                                "mc01": {"account_id": "explicit-account"},
                            },
                        },
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "staging" / "defaults.yaml")
        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)
        ctx = build_context(merged, "staging", "us-east-1", "")
        mc_list = build_mc_list(ctx, merged, "")
        assert mc_list[0]["account_id"] == "explicit-account"

    def test_eph_prefix_applied_to_management_id(self, tmp_path):
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {"mc01": {}},
                        },
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "staging" / "defaults.yaml")
        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)
        ctx = build_context(merged, "staging", "us-east-1", "xg4y")
        mc_list = build_mc_list(ctx, merged, "xg4y")
        assert len(mc_list) == 1
        assert mc_list[0]["management_id"] == "xg4y-mc01"

    def test_eph_prefix_stored_in_context(self):
        ctx = build_context({}, "staging", "us-east-1", "xg4y")
        assert ctx["eph_prefix"] == "xg4y"

    def test_empty_eph_prefix(self):
        ctx = build_context({}, "staging", "us-east-1", "")
        assert ctx["eph_prefix"] == ""

    def test_revision_inheritance(self, tmp_path):
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={"git": {"revision": "main"}},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "git": {"revision": "abc1234"},
                            "provision_mcs": {},
                        },
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "staging" / "defaults.yaml")
        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)
        assert merged["git"]["revision"] == "abc1234"

    def test_revision_falls_back_to_defaults(self, tmp_path):
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={"git": {"revision": "main"}},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "staging" / "defaults.yaml")
        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)
        assert merged["git"]["revision"] == "main"

    def test_applications_merge_chain(self, tmp_path):
        """applications values merge through defaults -> env -> region."""
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={
                "applications": {
                    "regional-cluster": {"setting": "default", "shared": "from-defaults"},
                },
            },
            environments={
                "staging": {
                    "defaults": {
                        "applications": {
                            "regional-cluster": {"setting": "env-override"},
                        },
                    },
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "staging" / "defaults.yaml")
        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)
        apps = merged["applications"]
        assert apps["regional-cluster"]["setting"] == "env-override"
        assert apps["regional-cluster"]["shared"] == "from-defaults"

    def test_arbitrary_field_inherits_without_code_changes(self, tmp_path):
        """Any field inherits through the full merge chain."""
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={"custom_field": "from-defaults", "only_in_defaults": True},
            environments={
                "staging": {
                    "defaults": {"custom_field": "from-env"},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "staging" / "defaults.yaml")
        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)
        assert merged["custom_field"] == "from-env"
        assert merged["only_in_defaults"] is True

    def test_account_id_template_resolution(self, tmp_path):
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={
                "aws": {"account_id": "account-{{ environment }}-{{ aws_region }}"},
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "staging" / "defaults.yaml")
        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)
        ctx = build_context(merged, "staging", "us-east-1", "")
        assert ctx["account_id"] == "account-staging-us-east-1"

    def test_management_cluster_template_with_cluster_prefix(self, tmp_path):
        config_dir = _create_config_structure(
            tmp_path,
            global_defaults={
                "aws": {"management_cluster_account_id": "mc-{{ cluster_prefix }}-{{ aws_region }}"},
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {"mc01": {}},
                        },
                    },
                }
            },
        )

        gd = load_yaml(config_dir / "defaults.yaml")
        ed = load_yaml(config_dir / "staging" / "defaults.yaml")
        rc = load_yaml(config_dir / "staging" / "us-east-1.yaml")
        merged = deep_merge(gd, ed)
        merged = deep_merge(merged, rc)
        ctx = build_context(merged, "staging", "us-east-1", "")
        mc_list = build_mc_list(ctx, merged, "")
        assert mc_list[0]["account_id"] == "mc-mc01-us-east-1"


# =============================================================================
# Integration tests: full main() run
# =============================================================================


class TestMainIntegration:
    """Tests that run main() end-to-end and verify deploy/ output files."""

    def _run_main(self, tmp_path, global_defaults, environments, eph_prefix=""):
        """Helper to run main() with a tmp_path-based project root."""
        import sys
        import render

        config_dir = _create_config_structure(
            tmp_path,
            global_defaults=global_defaults,
            environments=environments,
        )
        _create_argocd_config(tmp_path)

        deploy_dir = tmp_path / "deploy"

        # Patch sys.argv
        old_argv = sys.argv
        args = ["render.py", "--config-dir", str(config_dir)]
        if eph_prefix:
            args.extend(["--eph-prefix", eph_prefix])
        sys.argv = args

        # Patch the project_root derivation in main()
        old_file = render.__file__
        render.__file__ = str(tmp_path / "scripts" / "render.py")

        try:
            result = main()
        finally:
            sys.argv = old_argv
            render.__file__ = old_file

        assert result == 0, "main() should return 0 on success"
        return deploy_dir

    def test_region_definitions_json(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        region_defs_file = deploy_dir / "staging" / "region-definitions.json"
        assert region_defs_file.exists()
        data = json.loads(region_defs_file.read_text())
        assert "us-east-1" in data
        entry = data["us-east-1"]
        assert entry["name"] == "staging"
        assert entry["environment"] == "staging"
        assert entry["aws_region"] == "us-east-1"

    def test_region_definitions_multiple_regions(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={},
            environments={
                "prod": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                        "us-west-2": {"provision_mcs": {}},
                    },
                }
            },
        )

        region_defs_file = deploy_dir / "prod" / "region-definitions.json"
        data = json.loads(region_defs_file.read_text())
        assert len(data) == 2
        assert "us-east-1" in data
        assert "us-west-2" in data

    def test_region_definitions_multiple_environments(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                },
                "prod": {
                    "defaults": {},
                    "regions": {
                        "eu-west-1": {"provision_mcs": {}},
                    },
                },
            },
        )

        assert (deploy_dir / "staging" / "region-definitions.json").exists()
        assert (deploy_dir / "prod" / "region-definitions.json").exists()

    def test_region_definitions_with_provision_mcs(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {
                                "mc01": {},
                                "mc02": {},
                            },
                        },
                    },
                }
            },
        )

        region_defs_file = deploy_dir / "staging" / "region-definitions.json"
        data = json.loads(region_defs_file.read_text())
        assert sorted(data["us-east-1"]["management_clusters"]) == ["mc01", "mc02"]

    def test_pipeline_provisioner_terraform_json(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={"dns": {"domain": "test.example.com"}},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        tf_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "pipeline-provisioner-inputs"
            / "terraform.json"
        )
        assert tf_file.exists()
        data = json.loads(tf_file.read_text())
        assert data["domain"] == "test.example.com"

    def test_pipeline_provisioner_regional_cluster_json(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={"aws": {"account_id": "111111111111"}},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        rc_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "pipeline-provisioner-inputs"
            / "regional-cluster.json"
        )
        assert rc_file.exists()
        data = json.loads(rc_file.read_text())
        assert data["region"] == "us-east-1"
        assert data["regional_id"] == "regional"
        assert data["account_id"] == "111111111111"

    def test_pipeline_provisioner_management_cluster_json(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "999999999999",
                    "management_cluster_account_id": "111111111111",
                },
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {"mc01": {}},
                        },
                    },
                }
            },
        )

        mc_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "pipeline-provisioner-inputs"
            / "management-cluster-mc01.json"
        )
        assert mc_file.exists()
        data = json.loads(mc_file.read_text())
        assert data["management_id"] == "mc01"
        assert data["account_id"] == "111111111111"
        assert data["region"] == "us-east-1"

    def test_pipeline_regional_cluster_inputs_terraform_json(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {"account_id": "111111111111"},
                "terraform_common": {
                    "app_code": "infra",
                    "service_phase": "dev",
                    "cost_center": "000",
                    "enable_bastion": False,
                },
                "regional_cluster": {
                    "eks_addon_versions": {
                        "metrics_server": "v0.9.1-eksbuild.3",
                    },
                },
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        tf_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "pipeline-regional-cluster-inputs"
            / "terraform.json"
        )
        assert tf_file.exists()
        data = json.loads(tf_file.read_text())
        assert data["app_code"] == "infra"
        assert data["regional_id"] == "regional"
        assert data["environment"] == "staging"
        assert data["region"] == "us-east-1"
        assert data["enable_sso_api"] is False
        assert data["sso_environment"] == "production"
        assert data["eks_addon_versions"] == {
            "metrics_server": "v0.9.1-eksbuild.3",
        }
        assert data["_generated"].startswith("DO NOT EDIT")

    def test_pipeline_regional_cluster_inputs_can_enable_sso_api(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {"account_id": "111111111111"},
                "terraform_common": {
                    "app_code": "infra",
                    "service_phase": "dev",
                    "cost_center": "000",
                },
                "regional_cluster": {"enable_sso_api": True, "sso_environment": "stage"},
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {"us-east-1": {"provision_mcs": {}}},
                }
            },
        )

        tf_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "pipeline-regional-cluster-inputs"
            / "terraform.json"
        )
        data = json.loads(tf_file.read_text())
        assert data["enable_sso_api"] is True
        assert data["sso_environment"] == "stage"

    def test_pinned_revision_defaults_to_main(self, tmp_path):
        """Environments without an explicit git.revision render pinned_revision=main."""
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "999999999999",
                    "management_cluster_account_id": "111111111111",
                },
                "terraform_common": {
                    "app_code": "infra",
                    "service_phase": "dev",
                    "cost_center": "000",
                    "enable_bastion": False,
                },
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {
                                "mc01": {},
                            },
                        },
                    },
                }
            },
        )

        for cluster_file in [
            "pipeline-regional-cluster-inputs/terraform.json",
            "pipeline-management-cluster-mc01-inputs/terraform.json",
        ]:
            tf_file = deploy_dir / "staging" / "us-east-1" / cluster_file
            assert tf_file.exists(), f"missing {cluster_file}"
            data = json.loads(tf_file.read_text())
            assert data["pinned_revision"] == "main", cluster_file

    def test_pinned_revision_renders_commit_hash(self, tmp_path):
        """git.revision set in an environment's defaults renders into every
        cluster's terraform.json as pinned_revision (the environment pin the
        CodeBuild buildspec checks out)."""
        pinned_sha = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "999999999999",
                    "management_cluster_account_id": "111111111111",
                },
                "terraform_common": {
                    "app_code": "infra",
                    "service_phase": "dev",
                    "cost_center": "000",
                    "enable_bastion": False,
                },
            },
            environments={
                "staging": {
                    "defaults": {"git": {"revision": pinned_sha}},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {
                                "mc01": {},
                            },
                        },
                    },
                },
                "integration": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {
                                "mc01": {},
                            },
                        },
                    },
                },
            },
        )

        for cluster_file in [
            "pipeline-regional-cluster-inputs/terraform.json",
            "pipeline-management-cluster-mc01-inputs/terraform.json",
        ]:
            pinned = (
                deploy_dir / "staging" / "us-east-1" / cluster_file
            )
            assert pinned.exists(), f"missing {cluster_file}"
            data = json.loads(pinned.read_text())
            assert data["pinned_revision"] == pinned_sha, cluster_file

            unpinned = (
                deploy_dir / "integration" / "us-east-1" / cluster_file
            )
            assert unpinned.exists(), f"missing {cluster_file}"
            data = json.loads(unpinned.read_text())
            assert data["pinned_revision"] == "main", cluster_file

    def test_pinned_revision_per_region(self, tmp_path):
        """git.revision set per region (config/<env>/<region>.yaml) pins each
        region independently: every region's terraform.json gets its own
        pinned_revision, which the pipeline writes to that region's cluster
        secret. The applicationset reads it back from the annotation."""
        sha_east = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
        sha_west = "b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3"
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "999999999999",
                    "management_cluster_account_id": "111111111111",
                },
                "terraform_common": {
                    "app_code": "infra",
                    "service_phase": "dev",
                    "cost_center": "000",
                    "enable_bastion": False,
                },
            },
            environments={
                "prod": {
                    "defaults": {"git": {"revision": "main"}},
                    "regions": {
                        "us-east-1": {
                            "git": {"revision": sha_east},
                            "provision_mcs": {},
                        },
                        "eu-west-1": {
                            "git": {"revision": sha_west},
                            "provision_mcs": {},
                        },
                    },
                },
            },
        )

        for region, sha in (("us-east-1", sha_east), ("eu-west-1", sha_west)):
            tf_file = (
                deploy_dir
                / "prod"
                / region
                / "pipeline-regional-cluster-inputs"
                / "terraform.json"
            )
            assert tf_file.exists(), region
            assert json.loads(tf_file.read_text())["pinned_revision"] == sha, region

            appset_text = (
                deploy_dir
                / "prod"
                / region
                / "argocd-bootstrap-regional-cluster"
                / "applicationset.yaml"
            ).read_text()
            appset = yaml.safe_load(appset_text)
            sources = appset["spec"]["template"]["spec"]["sources"]
            annotation = "{{ .metadata.annotations.git_revision }}"
            assert sources[0]["targetRevision"] == annotation, region
            assert sources[1]["targetRevision"] == annotation, region
            # The SHA must never be baked in: this file is read from the very
            # commit it pins, so a literal would always be one promotion stale.
            assert sha not in appset_text, region

    def test_installer_poc_renders_shared_location_and_configured_service_account(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "regional_cluster": {
                    "account_access_environment_id": "ephemeral-{{ eph_prefix }}",
                    "account_access_table_region": "us-west-2",
                    "account_access_table_arn": "arn:aws:dynamodb:us-west-2:111111111111:table/shared-account-access",
                },
                "applications": {
                    "regional-cluster": {
                        "seaplane-api": {
                            "namespace": "api-{{ eph_prefix }}",
                            "serviceAccount": {"name": "{{ eph_prefix }}-api-sa"},
                        },
                    },
                },
            },
            environments={
                "ephemeral": {"defaults": {}, "regions": {"us-east-1": {"provision_mcs": {}}}},
            },
            eph_prefix="test1234",
        )
        region_dir = deploy_dir / "ephemeral" / "us-east-1"
        inputs = json.loads((region_dir / "pipeline-regional-cluster-inputs" / "terraform.json").read_text())
        assert inputs["region"] == "us-east-1"
        assert inputs["account_access_table_region"] == "us-west-2"
        assert inputs["account_access_table_arn"] == "arn:aws:dynamodb:us-west-2:111111111111:table/shared-account-access"
        assert inputs["account_access_environment_id"] == "ephemeral-test1234"
        values = yaml.safe_load((region_dir / "argocd-values-regional-cluster.yaml").read_text())
        assert inputs["platform_api_namespace"] == values["seaplane-api"]["namespace"] == "api-test1234"
        assert inputs["platform_api_service_account"] == values["seaplane-api"]["serviceAccount"]["name"] == "test1234-api-sa"
        appset = yaml.safe_load((region_dir / "argocd-bootstrap-regional-cluster" / "applicationset.yaml").read_text())
        assert '{{ else if eq .path.basename "seaplane-api" }}api-test1234' in (
            appset["spec"]["template"]["spec"]["destination"]["namespace"]
        )
        resources, _ = _helm_platform(tmp_path, values)
        deployment = _resource(resources, "Deployment", "platform-api")
        assert deployment["metadata"]["namespace"] == inputs["platform_api_namespace"]
        assert deployment["spec"]["template"]["spec"]["serviceAccountName"] == inputs["platform_api_service_account"]

    def test_ephemeral_ci_uses_eph_ci_zoa_trust_in_regional_terraform_json(
        self, tmp_path, monkeypatch
    ):
        """CI ephemeral (EPH_PREFIX + BUILD_ID) is eph-ci via Prow: the ZOA invoker trusts
        the central rosa-seaplane-account-admin role (rrp-central, since Prow can't SAML)
        plus the eph-ci ZOA operator SAML role."""
        monkeypatch.setenv("BUILD_ID", "prow-123")
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "111111111111",
                    "zoa_access_trusted_assumer_role_name_suffixes": [
                        "rosa-seaplane-zoa-operator-dev",
                    ],
                },
                "terraform_common": {
                    "app_code": "infra",
                    "service_phase": "dev",
                    "cost_center": "000",
                    "enable_bastion": False,
                },
            },
            environments={
                "ephemeral": {
                    "defaults": {},
                    "regions": {"us-east-1": {"provision_mcs": {}}},
                }
            },
            eph_prefix="abc123",
        )
        tf_file = (
            deploy_dir
            / "ephemeral"
            / "us-east-1"
            / "pipeline-regional-cluster-inputs"
            / "terraform.json"
        )
        data = json.loads(tf_file.read_text())
        assert data["zoa_access_trusted_assumer_role_names"] == [
            "rosa-seaplane-ci",
        ]
        assert data["zoa_access_trusted_assumer_role_name_suffixes"] == [
            "rosa-seaplane-zoa-operator-eph-ci",
        ]

    def test_pipeline_management_cluster_inputs_terraform_json(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "999999999999",
                    "management_cluster_account_id": "111111111111",
                },
                "terraform_common": {
                    "app_code": "infra",
                    "service_phase": "dev",
                    "cost_center": "000",
                    "enable_bastion": False,
                },
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {
                                "mc01": {
                                    "eks_addon_versions": {
                                        "coredns": "v1.14.7-eksbuild.41",
                                    },
                                },
                            },
                        },
                    },
                }
            },
        )

        mc_tf_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "pipeline-management-cluster-mc01-inputs"
            / "terraform.json"
        )
        assert mc_tf_file.exists()
        data = json.loads(mc_tf_file.read_text())
        assert data["management_id"] == "mc01"
        assert data["account_id"] == "111111111111"
        assert data["regional_aws_account_id"] == "999999999999"
        assert data["app_code"] == "infra"
        assert data["eks_addon_versions"] == {
            "coredns": "v1.14.7-eksbuild.41",
        }

    def test_mc_only_profile_inherits_and_pipeline_inputs(self, tmp_path):
        """config/mc-only (inherits: ephemeral) layers its flags over the ephemeral
        defaults; the default ephemeral env carries none of the mc-only keys."""
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "999999999999",
                    "management_cluster_account_id": "111111111111",
                },
                "terraform_common": {
                    "app_code": "infra",
                    "service_phase": "dev",
                    "cost_center": "000",
                    "enable_bastion": False,
                },
                "regional_cluster": {
                    "enable_regional_platform": True,
                    "oidc_bucket_force_destroy": False,
                },
                "management_cluster_defaults": {
                    "enable_zoa": True,
                    "endpoint_public_access": False,
                    "public_access_cidrs": [],
                    "hypershift_oidc_secret_recovery_days": 30,
                },
            },
            environments={
                "ephemeral": {
                    "defaults": {
                        "regional_cluster": {"oidc_bucket_force_destroy": True},
                        "management_cluster_defaults": {"hypershift_oidc_secret_recovery_days": 0},
                    },
                    "regions": {"us-east-1": {"provision_mcs": {"mc01": {}}}},
                },
                "mc-only": {
                    "defaults": {
                        "inherits": "ephemeral",
                        "regional_cluster": {"enable_regional_platform": False},
                        "management_cluster_defaults": {
                            "enable_zoa": False,
                            "endpoint_public_access": True,
                            "public_access_cidrs": ["0.0.0.0/0"],
                        },
                    },
                    "regions": {"us-east-1": {"provision_mcs": {"mc01": {}}}},
                },
            },
        )

        def inputs(env):
            region_dir = deploy_dir / env / "us-east-1"
            rc = json.loads((region_dir / "pipeline-regional-cluster-inputs" / "terraform.json").read_text())
            mc = json.loads((region_dir / "pipeline-management-cluster-mc01-inputs" / "terraform.json").read_text())
            return rc, mc

        rc, mc = inputs("mc-only")
        assert rc["enable_regional_platform"] is False
        assert rc["oidc_bucket_force_destroy"] is True  # inherited from ephemeral
        assert mc["enable_zoa"] is False
        assert mc["endpoint_public_access"] is True
        assert mc["public_access_cidrs"] == ["0.0.0.0/0"]
        assert mc["hypershift_oidc_secret_recovery_days"] == 0  # inherited from ephemeral

        rc, mc = inputs("ephemeral")
        assert "enable_regional_platform" not in rc
        assert rc["oidc_bucket_force_destroy"] is True
        for key in ("enable_zoa", "endpoint_public_access", "public_access_cidrs"):
            assert key not in mc
        assert mc["hypershift_oidc_secret_recovery_days"] == 0

    def test_mc_account_ids_added_to_regional_terraform(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {"account_id": "999"},
                "terraform_common": {
                    "app_code": "infra",
                    "service_phase": "dev",
                    "cost_center": "000",
                    "enable_bastion": False,
                },
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {
                                "mc01": {"account_id": "111"},
                                "mc02": {"account_id": "222"},
                            },
                        },
                    },
                }
            },
        )

        tf_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "pipeline-regional-cluster-inputs"
            / "terraform.json"
        )
        data = json.loads(tf_file.read_text())
        mc_info = sorted(data["management_clusters_info"], key=lambda x: x["id"])
        assert mc_info == [
            {"id": "mc01", "account_id": "111"},
            {"id": "mc02", "account_id": "222"},
        ]

    def test_argocd_values_files(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "applications": {
                    "regional-cluster": {"setting": "value"},
                },
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        values_file = (
            deploy_dir / "staging" / "us-east-1" / "argocd-values-regional-cluster.yaml"
        )
        assert values_file.exists()
        content = values_file.read_text()
        assert "setting: value" in content
        assert "GENERATED FILE" in content

    def test_argocd_values_empty_creates_file(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        values_file = (
            deploy_dir / "staging" / "us-east-1" / "argocd-values-regional-cluster.yaml"
        )
        assert values_file.exists()

    def test_platform_api_dependency_values_are_component_scoped(self):
        values = load_yaml(
            PROJECT_ROOT / "argocd/config/regional-cluster/seaplane-api/values.yaml"
        )
        assert set(values) == {"global", "seaplane-api"}
        component_values = values["seaplane-api"]
        assert {"app", "authz", "limits", "probes", "rateLimit"} <= set(
            component_values
        )
        assert not {"app", "authz", "limits"} & set(values)

    def test_argocd_bootstrap_applicationset(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        appset_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-bootstrap-regional-cluster"
            / "applicationset.yaml"
        )
        assert appset_file.exists()
        content = appset_file.read_text()
        assert "GENERATED FILE" in content
        assert "templatePatch: |" in content
        assert "name: '{{ .path.basename }}'" in content
        assert (
            'namespace: \'{{ if eq .path.basename "seaplane-operator" }}seaplane'
            '{{ else if eq .path.basename "seaplane-api" }}platform-api'
            '{{ else if eq .path.basename "ecr-creds-sync" }}hypershift'
            '{{ else }}{{ .path.basename }}{{ end }}\''
        ) in content
        assert "releaseName: '{{ .path.basename }}'" in content
        assert "dynamodbRegion:" not in content
        assert "dynamodbPrefix:" not in content
        assert (
            '{{ if or (eq .path.basename "cert-manager") '
            '(eq .path.basename "monitoring") }}'
            in content
        )
        assert "- SkipDryRunOnMissingResource=true" in content
        assert "{{ else }}" in content

    def test_seaplane_operator_values_are_regional_cluster_specific(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={},
            environments={
                "staging": {
                    "defaults": {
                        "applications": {
                            "regional-cluster": {
                                "seaplane-operator": {
                                    "baseDomain": "us-east-1.staging.example.com",
                                },
                            },
                        },
                    },
                    "regions": {"us-east-1": {"provision_mcs": {"mc01": {}}}},
                }
            },
        )

        regional_appset = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-bootstrap-regional-cluster"
            / "applicationset.yaml"
        ).read_text()
        regional_values = load_yaml(
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-values-regional-cluster.yaml"
        )
        management_appset = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-bootstrap-management-cluster"
            / "applicationset.yaml"
        ).read_text()

        assert "awsRegion: '{{ .metadata.labels.aws_region }}'" in regional_appset
        assert (
            regional_values["seaplane-operator"]["baseDomain"]
            == "us-east-1.staging.example.com"
        )
        assert "baseDomain:" not in regional_appset
        assert "baseDomain:" not in management_appset

    def test_ecr_mirror_appset_uses_annotations_not_config_values(self, tmp_path):
        """ApplicationSet template must source ECR mirror fields from cluster
        annotations (SSM-backed) rather than from config YAML values."""
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "111111111111",
                    "management_cluster_account_id": "222222222222",
                },
                "applications": {
                    "regional-cluster": {
                        "seaplane-operator": {
                            "ecrMirror": {"enabled": False},
                        },
                    },
                },
            },
            environments={
                "staging": {
                    "defaults": {
                        "applications": {
                            "regional-cluster": {
                                "seaplane-operator": {
                                    "ecrMirror": {"enabled": True},
                                },
                            },
                        },
                    },
                    "regions": {"us-east-1": {"provision_mcs": {"mc01": {}}}},
                }
            },
        )

        for cluster_type in ("regional-cluster", "management-cluster"):
            content = (
                deploy_dir
                / "staging"
                / "us-east-1"
                / f"argocd-bootstrap-{cluster_type}"
                / "applicationset.yaml"
            ).read_text()

            # Sensitive ECR fields must be annotation-driven, not config-driven.
            assert 'index .metadata.annotations "ecr_mirror_registry_account"' in content
            assert 'index .metadata.annotations "ecr_mirror_region"' in content
            assert 'index .metadata.annotations "ecr_mirror_repository"' in content
            assert 'index .metadata.annotations "ecr_mirror_sources"' in content
            assert 'index .metadata.annotations "ecr_mirror_base_secret_name"' in content

            # The sensitive fields must carry annotation references, not bare strings.
            assert "registryAccount: ''" not in content
            assert "registryRegion: ''" not in content

    @pytest.mark.parametrize("environment", ["ephemeral", "integration", "stage"])
    def test_installer_role_appset_always_uses_bootstrap_identity(self, tmp_path, environment):
        defaults = load_yaml(PROJECT_ROOT / "config/defaults.yaml")
        env_defaults = load_yaml(PROJECT_ROOT / "config" / environment / "defaults.yaml")
        deploy = self._run_main(
            tmp_path, defaults,
            {environment: {
                "defaults": env_defaults,
                "regions": {"us-east-1": {"provision_mcs": {"mc01": {}}}},
            }},
            eph_prefix="test1234" if environment == "ephemeral" else "",
        )
        region = deploy / environment / "us-east-1"
        inputs = load_yaml(region / "pipeline-regional-cluster-inputs/terraform.json")
        expected_id = "ephemeral-test1234" if environment == "ephemeral" else environment
        assert inputs["account_access_environment_id"] == expected_id
        assert inputs["account_access_table_region"] == "us-east-1"
        rc = load_yaml(region / "argocd-bootstrap-regional-cluster/applicationset.yaml")
        values = rc["spec"]["template"]["spec"]["sources"][0]["helm"]["valuesObject"]
        installer = values["seaplane-api"]["installerRole"]
        assert installer == {
            "environmentId": '{{ index .metadata.annotations "account_access_environment_id" | default "" }}',
            "jumpRoleArn": '{{ index .metadata.annotations "installer_jump_role_arn" | default "" }}',
            "accountAccess": {
                "tableArn": '{{ index .metadata.annotations "account_access_table_arn" | default "" }}',
                "tableRegion": '{{ index .metadata.annotations "account_access_table_region" | default "" }}',
            },
        }
        operator_installer = values["seaplane-operator"]["installerRole"]
        assert operator_installer == installer
        assert values["global"]["aws_region"] == '{{ .metadata.labels.aws_region }}'
        mc = load_yaml(region / "argocd-bootstrap-management-cluster/applicationset.yaml")
        assert "installerRole" not in mc["spec"]["template"]["spec"]["sources"][0]["helm"]["valuesObject"].get("seaplane-api", {})
        assert "installerRole" not in mc["spec"]["template"]["spec"]["sources"][0]["helm"]["valuesObject"].get("seaplane-operator", {})

    def test_ecr_mirror_enabled_flag_comes_from_config(self, tmp_path):
        """The enabled flag must come from config (explicit opt-in), not annotations."""
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "111111111111",
                    "management_cluster_account_id": "222222222222",
                },
                "applications": {
                    "regional-cluster": {
                        "seaplane-operator": {
                            "ecrMirror": {"enabled": False},
                        },
                    },
                },
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {"us-east-1": {"provision_mcs": {"mc01": {}}}},
                }
            },
        )

        values = load_yaml(
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-values-regional-cluster.yaml"
        )
        appset = yaml.safe_load(
            (
                deploy_dir
                / "staging"
                / "us-east-1"
                / "argocd-bootstrap-regional-cluster"
                / "applicationset.yaml"
            ).read_text()
        )

        # Default is disabled; the generated values file owns the opt-in.
        assert values["seaplane-operator"]["ecrMirror"]["enabled"] is False
        values_object = appset["spec"]["template"]["spec"]["sources"][0]["helm"]["valuesObject"]
        ecr_mirror = values_object["seaplane-operator"]["ecrMirror"]
        assert "enabled" not in ecr_mirror

    def test_ecr_creds_sync_config_and_runtime_values_are_separated(self, tmp_path):
        """The value file owns enablement; the ApplicationSet supplies annotations."""
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "111111111111",
                    "management_cluster_account_id": "222222222222",
                },
                "management_cluster_defaults": {"enable_ecr_creds_sync": False},
                "applications": {
                    "management-cluster": {
                        "ecr-creds-sync": {
                            "enabled": "{{ management_cluster_defaults.enable_ecr_creds_sync }}",
                        },
                    },
                },
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {"us-east-1": {"provision_mcs": {"mc01": {}}}},
                }
            },
        )

        content = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-bootstrap-management-cluster"
            / "applicationset.yaml"
        ).read_text()

        values = load_yaml(
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-values-management-cluster.yaml"
        )
        appset = yaml.safe_load(content)
        values_object = appset["spec"]["template"]["spec"]["sources"][0]["helm"]["valuesObject"]
        ecr_values = values_object["ecr-creds-sync"]

        # The config-derived enable flag belongs in the generated values file.
        assert values["ecr-creds-sync"]["enabled"] is False
        assert "enabled" not in ecr_values
        assert 'index .metadata.annotations "ecr_mirror_ecr_repository"' in content
        assert 'index .metadata.annotations "ecr_mirror_region"' in content
        assert 'index .metadata.annotations "ecr_mirror_base_secret_name"' in content

    def test_bootstrap_crd_apps_use_sync_templatepatch(self, tmp_path):
        """The sync option patch is limited to cert-manager and monitoring."""
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "111111111111",
                    "management_cluster_account_id": "222222222222",
                },
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {"us-east-1": {"provision_mcs": {"mc01": {}}}},
                }
            },
        )

        content = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-bootstrap-management-cluster"
            / "applicationset.yaml"
        ).read_text()

        appset = yaml.safe_load(content)
        patch = appset["spec"]["templatePatch"]
        assert 'if or (eq .path.basename "cert-manager")' in patch
        assert '(eq .path.basename "monitoring")' in patch
        assert "SkipDryRunOnMissingResource=true" in patch
        assert "{{ else }}" in patch

    def test_ecr_creds_sync_enabled_from_management_cluster_defaults(self, tmp_path):
        """The generated values file derives enablement from management config."""
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "111111111111",
                    "management_cluster_account_id": "222222222222",
                },
                "applications": {
                    "management-cluster": {
                        "ecr-creds-sync": {
                            "enabled": "{{ management_cluster_defaults.enable_ecr_creds_sync }}",
                        },
                    },
                },
            },
            environments={
                "staging": {
                    "defaults": {
                        "management_cluster_defaults": {
                            "enable_ecr_creds_sync": True,
                        },
                    },
                    "regions": {"us-east-1": {"provision_mcs": {"mc01": {}}}},
                }
            },
        )

        values = load_yaml(
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-values-management-cluster.yaml"
        )

        # enabled must reflect the management_cluster_defaults flag.
        assert values["ecr-creds-sync"]["enabled"] is True

    @pytest.mark.parametrize("revision", ["main", "a" * 40])
    def test_regional_bootstrap_does_not_gate_cross_app_dependencies(self, tmp_path, revision):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={"git": {"revision": revision}},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {"us-east-1": {"provision_mcs": {}}},
                }
            },
        )

        rc_appset_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-bootstrap-regional-cluster"
            / "applicationset.yaml"
        )
        mc_appset_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-bootstrap-management-cluster"
            / "applicationset.yaml"
        )
        rc_appset = yaml.safe_load(rc_appset_file.read_text())
        mc_appset = yaml.safe_load(mc_appset_file.read_text())

        # Monitoring and cert-manager consume each other's CRDs; the operator
        # also supplies namespace seaplane for external-secrets-config. Apps
        # must sync independently rather than wait on dependent app health.
        assert "strategy" not in rc_appset["spec"]
        for appset in (rc_appset, mc_appset):
            spec = appset["spec"]["template"]["spec"]
            assert spec["syncPolicy"]["automated"] == {
                "prune": True, "selfHeal": True,
            }
            assert spec["syncPolicy"]["retry"]["limit"] == -1
            assert spec["syncPolicy"]["retry"]["refresh"] is True
            assert "CreateNamespace=true" in spec["syncPolicy"]["syncOptions"]
            assert "RespectIgnoreDifferences=true" not in spec["syncPolicy"]["syncOptions"]
            assert "ignoreDifferences" not in spec
            patch = appset["spec"]["templatePatch"]
            assert 'if or (eq .path.basename "cert-manager")' in patch
            assert '(eq .path.basename "monitoring")' in patch
            assert "SkipDryRunOnMissingResource=true" in patch
            assert "{{ else }}" in patch
            sources = spec["sources"]
            assert len(sources) == 3
            assert sum("helm" in source for source in sources) == 1
            # Every source resolves the revision from the cluster secret
            # annotation, whether git.revision is a branch or a pinned SHA.
            expected_revision = "{{ .metadata.annotations.git_revision }}"
            assert sources[0]["targetRevision"] == expected_revision
            assert sources[1] == {
                "path": '{{ if or (eq .path.basename "cert-manager") (eq .path.basename "loki") (eq .path.basename "argocd") (eq .path.basename "monitoring") }}{{ .path.path }}{{ end }}',
                "repoURL": "{{ .metadata.annotations.git_repo }}",
                "targetRevision": expected_revision,
                "ref": "operand",
                "kustomize": {},
            }
            assert sources[2]["ref"] == "values"
            assert sources[2]["targetRevision"] == "{{ .metadata.annotations.git_revision }}"
            assert "path" not in sources[2]
        argo_values = (
            rc_appset["spec"]["template"]["spec"]["sources"][0]["helm"]["valuesObject"]["argo-cd"]
        )
        assert "configs" not in argo_values
        assert "strategy" not in mc_appset["spec"]
        cert_manager_values = load_yaml(
            REAL_ARGOCD_CONFIG_DIR / "shared/cert-manager/jetstack-values.yaml"
        )
        assert (
            cert_manager_values["cert-manager"]["prometheus"]["servicemonitor"]["enabled"]
            is True
        )
        dsn = (
            REAL_ARGOCD_CONFIG_DIR
            / "regional-cluster/external-secrets-config/templates/seaplane-db-dsn.yaml"
        ).read_text()
        assert "  namespace: seaplane" in dsn

    def test_cert_manager_shared_chart_and_secret_ownership(self):
        placeholder = (
            REAL_ARGOCD_CONFIG_DIR
            / "regional-cluster"
            / "aws-load-balancer-controller"
            / "templates"
            / "webhook-secret.yaml"
        )
        assert not placeholder.exists()
        assert not (REAL_ARGOCD_CONFIG_DIR / "regional-cluster/cert-manager").joinpath("Chart.yaml").exists()
        assert not (REAL_ARGOCD_CONFIG_DIR / "management-cluster/cert-manager").joinpath("Chart.yaml").exists()
        shared = REAL_ARGOCD_CONFIG_DIR / "shared/cert-manager"
        assert (shared / "Chart.yaml").is_file()
        kustomization = load_yaml(shared / "kustomization.yaml")
        assert kustomization["helmCharts"][0]["name"] == "jetstack-chart"
        operand_chart = load_yaml(shared / "jetstack-chart/Chart.yaml")
        assert operand_chart["dependencies"] == [
            {
                "name": "cert-manager",
                "version": "1.19.6",
                "repository": "oci://quay.io/jetstack/charts",
            }
        ]
        assert (shared / "jetstack-chart/Chart.lock").is_file()
        assert (shared / "jetstack-chart/charts/cert-manager-1.19.6.tgz").is_file()
        assert not (shared / "jetstack-chart/templates").is_symlink()
        pull_secret = load_yaml(shared / "templates/pull-secret.yaml")
        assert "argocd.argoproj.io/sync-wave" not in pull_secret["metadata"]["annotations"]
        issuer = (shared / "templates/clusterissuer.yaml").read_text()
        assert 'eq .Values.global.cluster_type "management-cluster"' in issuer
        controller = load_yaml(
            REAL_ARGOCD_CONFIG_DIR / "regional-cluster/aws-load-balancer-controller/values.yaml"
        )["aws-load-balancer-controller"]
        assert controller["enableCertManager"] is True

    def test_loki_kustomize_operand_chart(self):
        loki = REAL_ARGOCD_CONFIG_DIR / "regional-cluster/loki"
        kustomization = load_yaml(loki / "kustomization.yaml")
        assert kustomization["helmCharts"][0]["name"] == "loki-chart"
        assert kustomization["helmCharts"][0]["valuesFile"] == "values.yaml"
        patch_paths = [patch["path"] for patch in kustomization["patches"]]
        assert patch_paths == [
            "patches/querier-command.yaml",
            "patches/index-gateway-command.yaml",
        ]
        operand_chart = load_yaml(loki / "loki-chart/Chart.yaml")
        assert operand_chart["dependencies"] == [
            {
                "name": "loki",
                "version": "7.0.0",
                "repository": "https://grafana.github.io/helm-charts",
            }
        ]
        assert (loki / "loki-chart/Chart.lock").is_file()
        assert (loki / "loki-chart/charts/loki-7.0.0.tgz").is_file()
        wrapper = load_yaml(loki / "Chart.yaml")
        assert "dependencies" not in wrapper or not wrapper.get("dependencies")
        assert not (loki / "Chart.lock").exists()
        querier = load_yaml(loki / "patches/querier-command.yaml")
        assert querier["metadata"] == {"name": "loki-querier", "namespace": "loki"}
        assert querier["spec"]["template"]["spec"]["containers"][0]["command"] == [
            "/usr/bin/loki"
        ]

    def test_monitoring_kustomize_presync_hooks_and_argo_managed_crds(self):
        hook_patches = {
            "patches/certificate-admission-presync.yaml",
            "patches/certificate-root-presync.yaml",
            "patches/issuer-root-presync.yaml",
            "patches/issuer-self-signed-presync.yaml",
        }
        expected_resources = {
            ("Certificate", "monitoring-admission"),
            ("Certificate", "monitoring-root-cert"),
            ("Issuer", "monitoring-root-issuer"),
            ("Issuer", "monitoring-self-signed-issuer"),
        }

        for cluster_type in ("regional-cluster", "management-cluster"):
            monitoring = REAL_ARGOCD_CONFIG_DIR / cluster_type / "monitoring"
            kustomization = load_yaml(monitoring / "kustomization.yaml")
            assert kustomization["resources"] == ["resources/cert-manager-resources.yaml"]
            assert "helmCharts" not in kustomization

            resources = list(
                yaml.safe_load_all((monitoring / kustomization["resources"][0]).read_text())
            )
            assert len(resources) == 4
            assert {
                (resource["kind"], resource["metadata"]["name"])
                for resource in resources
            } == expected_resources

            patches = {patch["path"] for patch in kustomization["patches"]}
            assert hook_patches <= patches
            for patch_path in hook_patches:
                patch = load_yaml(monitoring / patch_path)
                assert patch["metadata"]["annotations"]["argocd.argoproj.io/hook"] == "PreSync"

            values = load_yaml(monitoring / "values.yaml")
            assert (
                values["kube-prometheus-stack"]["prometheusOperator"]["admissionWebhooks"]
                ["certManager"]["enabled"]
                is True
            )
            crds = values["kube-prometheus-stack"]["crds"]
            assert crds["enabled"] is True
            assert crds["upgradeJob"]["enabled"] is False
            assert not (monitoring / "resources/crd-upgrade-job.yaml").exists()

    def test_shared_argocd_bootstrap_values_enable_first_install_features(self):
        values_file = REAL_ARGOCD_CONFIG_DIR / "shared" / "argocd" / "values.yaml"
        values = yaml.safe_load(values_file.read_text())["argo-cd"]
        configs = values["configs"]

        assert configs["cm"]["kustomize.buildOptions"] == "--enable-helm"
        assert "applicationsetcontroller.enable.progressive.syncs" not in configs["params"]

        bootstrap = (PROJECT_ROOT / "terraform/modules/ecs-bootstrap/main.tf").read_text()
        assert (
            'helm upgrade --install argocd "$REPO_DIR/argocd/config/shared/argocd"'
            in bootstrap
        )
        assert "--set pullSecret.externalSecret.enabled=false" in bootstrap
        assert "for ns in external-secrets monitoring cert-manager hypershift vector thanos grafana loki" in bootstrap
        assert "kubectl create namespace \"$ns\"" in bootstrap
        assert "--namespace \"$ns\"" in bootstrap
        assert (
            "if ! kubectl get deployment argocd-server -n argocd 2>/dev/null; then"
            in bootstrap
        )
        assert (
            '--post-renderer "$REPO_DIR/argocd/config/shared/argocd/patches/helm-post-renderer.sh"'
            in bootstrap
        )
        assert "--wait --timeout=10m; then" in bootstrap
        assert "kubectl patch deployment argocd-redis-ha-haproxy" not in bootstrap
        assert "skipping installation" in bootstrap
        assert "Dumping argocd namespace" in bootstrap
        wrapper = yaml.safe_load(values_file.read_text())
        assert wrapper["pullSecret"]["externalSecret"]["enabled"] is True
        assert values["repoServer"]["copyutil"]["extraArgs"] == "-n"

        redis_ha = values["redis-ha"]
        assert redis_ha["enabled"] is True
        assert redis_ha["image"] == {
            "repository": "registry.redhat.io/rhel9/valkey-8",
            "tag": "9.9-1795268622@sha256:2a68e216f6d9afd5e0fdefda48129dc779e0caadddef9c443e8fa51edfde747d",
            "pullPolicy": "IfNotPresent",
        }
        assert redis_ha["imagePullSecrets"] == [{"name": "pull-secret"}]
        assert redis_ha["securityContext"]["runAsUser"] is None
        assert redis_ha["securityContext"]["fsGroup"] == 1001
        assert redis_ha["containerSecurityContext"]["runAsUser"] is None
        assert redis_ha["redis"]["customCommand"] == ["valkey-server"]
        assert redis_ha["redis"]["customArgs"] == ["/data/conf/redis.conf"]
        assert redis_ha["sentinel"]["customCommand"] == ["valkey-sentinel"]
        assert redis_ha["sentinel"]["customArgs"] == ["/data/conf/sentinel.conf"]
        assert redis_ha["exporter"]["enabled"] is False
        haproxy_image = redis_ha["haproxy"]["image"]
        assert set(haproxy_image) == {"repository", "tag", "pullPolicy"}
        assert haproxy_image["repository"] == "registry.access.redhat.com/hi/haproxy"
        assert haproxy_image["pullPolicy"] == "IfNotPresent"
        # MintMaker may bump the HAProxy tag; keep a digest in the tag
        # (redis-ha concatenates repository:tag and has no digest field).
        haproxy_tag = haproxy_image["tag"]
        assert isinstance(haproxy_tag, str)
        assert "@sha256:" in haproxy_tag
        assert redis_ha["haproxy"]["imagePullSecrets"] == [{"name": "pull-secret"}]
        assert redis_ha["haproxy"]["securityContext"]["runAsUser"] == 999
        assert redis_ha["haproxy"]["securityContext"]["fsGroup"] == 1001
        assert redis_ha["haproxy"]["containerSecurityContext"]["runAsUser"] == 999
        assert redis_ha["haproxy"]["containerSecurityContext"]["readOnlyRootFilesystem"] is True

    def test_argocd_kustomize_operand_patches_haproxy_helper(self):
        argocd = REAL_ARGOCD_CONFIG_DIR / "shared/argocd"
        kustomization = load_yaml(argocd / "kustomization.yaml")
        assert kustomization["helmCharts"] == [
            {
                "name": "argocd",
                "releaseName": "argocd",
                "namespace": "argocd",
                "includeCRDs": True,
                "valuesFile": "values.yaml",
            }
        ]
        assert [patch["path"] for patch in kustomization["patches"]] == [
            "patches/valkey-cli-compat.yaml",
            "patches/haproxy-init-image.yaml",
            "patches/keep-runtime-argocd-cm.yaml",
            "patches/keep-runtime-argocd-rbac-cm.yaml",
        ]
        valkey_patch = load_yaml(argocd / "patches/valkey-cli-compat.yaml")
        assert valkey_patch["metadata"]["name"] == "argocd-redis-ha-server"
        sts_spec = valkey_patch["spec"]["template"]["spec"]
        assert {"name": "valkey-cli-compat", "emptyDir": {}} in sts_spec["volumes"]
        config_init = next(
            container for container in sts_spec["initContainers"] if container["name"] == "config-init"
        )
        assert config_init["command"] == ["/bin/sh", "-ec"]
        assert "command -v valkey-cli" in config_init["args"][0]
        assert "ln -sfn" in config_init["args"][0]
        for name in ("redis", "sentinel", "split-brain-fix"):
            container = next(item for item in sts_spec["containers"] if item["name"] == name)
            assert any(item["name"] == "valkey-cli-compat" for item in container["volumeMounts"])
            assert any(item["name"] == "PATH" and "/valkey-cli:" in item["value"] for item in container["env"])

        patch = load_yaml(argocd / "patches/haproxy-init-image.yaml")
        assert patch["metadata"] == {
            "name": "argocd-redis-ha-haproxy",
            "namespace": "argocd",
        }
        haproxy_init = patch["spec"]["template"]["spec"]["initContainers"][0]
        assert haproxy_init["name"] == "config-init"
        assert haproxy_init["image"] == (
            "registry.redhat.io/rhel9/valkey-8:9.9-1795268622"
            "@sha256:2a68e216f6d9afd5e0fdefda48129dc779e0caadddef9c443e8fa51edfde747d"
        )
        assert haproxy_init["securityContext"]["runAsUser"] == 1001
        for configmap_patch in kustomization["patches"][2:]:
            patch = load_yaml(argocd / configmap_patch["path"])
            assert patch["kind"] == "ConfigMap"
            assert patch["$patch"] == "delete"

    def test_argocd_helm_post_renderer_uses_kustomize_patch_file(self):
        argocd = REAL_ARGOCD_CONFIG_DIR / "shared/argocd"
        post_renderer = (argocd / "patches/helm-post-renderer.sh").read_text()
        assert "cat >\"$work_dir/rendered.yaml\"" in post_renderer
        assert 'cp "$patch_dir/valkey-cli-compat.yaml"' in post_renderer
        assert 'cp "$patch_dir/haproxy-init-image.yaml"' in post_renderer
        assert "kubectl kustomize \"$work_dir\"" in post_renderer

    def test_image_registry_account_id_flows_to_both_cluster_types(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "111111111111",
                    "management_cluster_account_id": "222222222222",
                },
                "image_registry_account_id": "ssm:///infra/image-registry/account_id",
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {"mc01": {}}},
                    },
                }
            },
        )

        rc_input = json.loads(
            (
                deploy_dir
                / "staging"
                / "us-east-1"
                / "pipeline-regional-cluster-inputs"
                / "terraform.json"
            ).read_text()
        )
        mc_input = json.loads(
            (
                deploy_dir
                / "staging"
                / "us-east-1"
                / "pipeline-management-cluster-mc01-inputs"
                / "terraform.json"
            ).read_text()
        )
        assert rc_input["image_registry_account_id"] == "ssm:///infra/image-registry/account_id"
        assert mc_input["image_registry_account_id"] == "ssm:///infra/image-registry/account_id"

        for cluster_type in ("regional-cluster", "management-cluster"):
            appset_file = (
                deploy_dir
                / "staging"
                / "us-east-1"
                / f"argocd-bootstrap-{cluster_type}"
                / "applicationset.yaml"
            )
            assert (
                "image_registry_account_id: '{{ .metadata.annotations.image_registry_account_id }}'"
                in appset_file.read_text()
            )

    def test_image_registry_account_id_missing_renders_empty(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "111111111111",
                    "management_cluster_account_id": "222222222222",
                },
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {"mc01": {}}},
                    },
                }
            },
        )

        rc_input = json.loads(
            (
                deploy_dir
                / "staging"
                / "us-east-1"
                / "pipeline-regional-cluster-inputs"
                / "terraform.json"
            ).read_text()
        )
        mc_input = json.loads(
            (
                deploy_dir
                / "staging"
                / "us-east-1"
                / "pipeline-management-cluster-mc01-inputs"
                / "terraform.json"
            ).read_text()
        )
        assert rc_input["image_registry_account_id"] == ""
        assert mc_input["image_registry_account_id"] == ""

    def test_argocd_bootstrap_pinned_revision(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "git": {"revision": "abc1234def5678901234567890abcdef12345678"},
                            "provision_mcs": {},
                        },
                    },
                }
            },
        )

        appset_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-bootstrap-regional-cluster"
            / "applicationset.yaml"
        )
        content = appset_file.read_text()
        # A pinned SHA reaches the cluster via terraform.json -> the pipeline ->
        # the cluster secret, never baked into the applicationset itself.
        assert "abc1234def5678901234567890abcdef12345678" not in content
        assert "{{ .metadata.annotations.git_revision }}" in content

    def test_argocd_bootstrap_main_revision_not_pinned(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={"git": {"revision": "main"}},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        appset_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "argocd-bootstrap-regional-cluster"
            / "applicationset.yaml"
        )
        content = appset_file.read_text()
        assert "metadata.annotations.git_revision" in content

    def test_eph_prefix_in_regional_id(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {"account_id": "111111111111"},
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
            eph_prefix="xg4y",
        )

        rc_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "pipeline-provisioner-inputs"
            / "regional-cluster.json"
        )
        data = json.loads(rc_file.read_text())
        assert data["regional_id"] == "xg4y-regional"

    def test_eph_prefix_in_management_id(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {
                    "account_id": "999",
                    "management_cluster_account_id": "111",
                },
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "provision_mcs": {"mc01": {}},
                        },
                    },
                }
            },
            eph_prefix="xg4y",
        )

        mc_file = (
            deploy_dir
            / "staging"
            / "us-east-1"
            / "pipeline-provisioner-inputs"
            / "management-cluster-xg4y-mc01.json"
        )
        assert mc_file.exists()
        data = json.loads(mc_file.read_text())
        assert data["management_id"] == "xg4y-mc01"

    def test_domain_in_provisioner_terraform(self, tmp_path):
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={},
            environments={
                "integration": {
                    "defaults": {"dns": {"domain": "int0.rosa.devshift.org"}},
                    "regions": {
                        "us-east-1": {"provision_mcs": {}},
                    },
                }
            },
        )

        tf_file = (
            deploy_dir
            / "integration"
            / "us-east-1"
            / "pipeline-provisioner-inputs"
            / "terraform.json"
        )
        data = json.loads(tf_file.read_text())
        assert data["domain"] == "int0.rosa.devshift.org"

    def test_instance_families_default_values(self, tmp_path):
        """Instance families should flow from defaults.yaml into ArgoCD values"""
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {"account_id": "111", "management_cluster_account_id": "222"},
                "regional_cluster": {
                    "node_instance_families": ["m8i", "m7i"],
                },
                "management_cluster_defaults": {
                    "node_instance_families": ["m8i", "m7i"],
                },
                "applications": {
                    "regional-cluster": {
                        "eksNodePool": {
                            "instanceFamilies": "{{ regional_cluster.node_instance_families }}",
                        },
                    },
                    "management-cluster": {
                        "eksNodePool": {
                            "instanceFamilies": "{{ management_cluster_defaults.node_instance_families }}",
                        },
                    },
                },
            },
            environments={
                "test": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {"provision_mcs": {"mc01": {}}},
                    },
                }
            },
        )

        # Check MC terraform.json no longer has node_instance_types
        mc_file = (
            deploy_dir
            / "test"
            / "us-east-1"
            / "pipeline-management-cluster-mc01-inputs"
            / "terraform.json"
        )
        mc_data = json.loads(mc_file.read_text())
        assert "node_instance_types" not in mc_data

        # Check RC terraform.json no longer has node_instance_types
        rc_file = (
            deploy_dir
            / "test"
            / "us-east-1"
            / "pipeline-regional-cluster-inputs"
            / "terraform.json"
        )
        rc_data = json.loads(rc_file.read_text())
        assert "node_instance_types" not in rc_data

        # Check ArgoCD values contain instance families
        rc_values_file = deploy_dir / "test" / "us-east-1" / "argocd-values-regional-cluster.yaml"
        rc_values = yaml.safe_load(rc_values_file.read_text())
        assert rc_values["eksNodePool"]["instanceFamilies"] == ["m8i", "m7i"]

        mc_values_file = deploy_dir / "test" / "us-east-1" / "argocd-values-management-cluster.yaml"
        mc_values = yaml.safe_load(mc_values_file.read_text())
        assert mc_values["eksNodePool"]["instanceFamilies"] == ["m8i", "m7i"]

    def test_instance_families_environment_override(self, tmp_path):
        """Instance families can be overridden at environment level"""
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {"account_id": "111", "management_cluster_account_id": "222"},
                "regional_cluster": {
                    "node_instance_families": ["m8i", "m7i"],
                },
                "management_cluster_defaults": {
                    "node_instance_families": ["m8i", "m7i"],
                },
                "applications": {
                    "regional-cluster": {
                        "eksNodePool": {
                            "instanceFamilies": "{{ regional_cluster.node_instance_families }}",
                        },
                    },
                    "management-cluster": {
                        "eksNodePool": {
                            "instanceFamilies": "{{ management_cluster_defaults.node_instance_families }}",
                        },
                    },
                },
            },
            environments={
                "prod": {
                    "defaults": {
                        "regional_cluster": {
                            "node_instance_families": ["m8i", "m7i"],
                        },
                        "management_cluster_defaults": {
                            "node_instance_families": ["m8i-flex", "m7i-flex"],
                        },
                    },
                    "regions": {
                        "us-east-1": {"provision_mcs": {"mc01": {}}},
                    },
                }
            },
        )

        rc_values_file = deploy_dir / "prod" / "us-east-1" / "argocd-values-regional-cluster.yaml"
        rc_values = yaml.safe_load(rc_values_file.read_text())
        assert rc_values["eksNodePool"]["instanceFamilies"] == ["m8i", "m7i"]

        mc_values_file = deploy_dir / "prod" / "us-east-1" / "argocd-values-management-cluster.yaml"
        mc_values = yaml.safe_load(mc_values_file.read_text())
        assert mc_values["eksNodePool"]["instanceFamilies"] == ["m8i-flex", "m7i-flex"]

    def test_instance_families_region_override(self, tmp_path):
        """Instance families can be overridden at region level"""
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "aws": {"account_id": "111", "management_cluster_account_id": "222"},
                "regional_cluster": {
                    "node_instance_families": ["m8i", "m7i"],
                },
                "management_cluster_defaults": {
                    "node_instance_families": ["m8i", "m7i"],
                },
                "applications": {
                    "regional-cluster": {
                        "eksNodePool": {
                            "instanceFamilies": "{{ regional_cluster.node_instance_families }}",
                        },
                    },
                    "management-cluster": {
                        "eksNodePool": {
                            "instanceFamilies": "{{ management_cluster_defaults.node_instance_families }}",
                        },
                    },
                },
            },
            environments={
                "test": {
                    "defaults": {},
                    "regions": {
                        "us-east-1": {
                            "regional_cluster": {
                                "node_instance_families": ["c6i"],
                            },
                            "provision_mcs": {"mc01": {}},
                        },
                    },
                }
            },
        )

        rc_values_file = deploy_dir / "test" / "us-east-1" / "argocd-values-regional-cluster.yaml"
        rc_values = yaml.safe_load(rc_values_file.read_text())
        assert rc_values["eksNodePool"]["instanceFamilies"] == ["c6i"]

    def test_merged_config_yaml_output(self, tmp_path):
        """Verify _merged_config.yaml is written with merged configuration"""
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={"terraform_tags": {"app_code": "test"}},
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {"us-east-1": {"provision_mcs": {}}},
                }
            },
        )

        config_file = deploy_dir / "staging" / "us-east-1" / "_merged_config.yaml"
        assert config_file.exists()
        data = yaml.safe_load(config_file.read_text())
        assert data["terraform_tags"]["app_code"] == "test"

    def test_write_sre_tools_false_renders_readonly_overlay(self, tmp_path):
        """When false, overlay sets Grafana Viewer role and ArgoCD read-only."""
        sre_tools_applications = {
            "applications": {
                "regional-cluster": {
                    "grafana": {
                        "grafana.ini": {
                            "auth.anonymous": {
                                "org_role": "{% if regional_cluster.enable_write_sre_tools %}Admin{% else %}Viewer{% endif %}",
                            },
                            "users": {
                                "auto_assign_org_role": "{% if regional_cluster.enable_write_sre_tools %}Admin{% else %}Viewer{% endif %}",
                            },
                        },
                    },
                    "argo-cd": {
                        "configs": {
                            "cm": {
                                "admin.enabled": "{% if regional_cluster.enable_write_sre_tools %}true{% else %}false{% endif %}",
                                "users.anonymous.enabled": "{% if regional_cluster.enable_write_sre_tools %}false{% else %}true{% endif %}",
                            },
                            "rbac": {
                                "policy.default": "{% if regional_cluster.enable_write_sre_tools %}{% else %}role:readonly{% endif %}",
                            },
                        },
                    },
                },
            },
        }
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "regional_cluster": {"enable_write_sre_tools": False},
                **sre_tools_applications,
            },
            environments={
                "staging": {
                    "defaults": {},
                    "regions": {"us-east-1": {"provision_mcs": {}}},
                }
            },
        )
        values = yaml.safe_load(
            (deploy_dir / "staging" / "us-east-1" / "argocd-values-regional-cluster.yaml").read_text()
        )
        assert values["grafana"]["grafana.ini"]["auth.anonymous"]["org_role"] == "Viewer"
        assert values["grafana"]["grafana.ini"]["users"]["auto_assign_org_role"] == "Viewer"
        assert values["argo-cd"]["configs"]["cm"]["admin.enabled"] == "false"
        assert values["argo-cd"]["configs"]["cm"]["users.anonymous.enabled"] == "true"
        assert values["argo-cd"]["configs"]["rbac"]["policy.default"] == "role:readonly"

    def test_write_sre_tools_true_renders_admin_overlay_for_ephemeral(self, tmp_path):
        """When true (ephemeral only), overlay sets Grafana Admin and ArgoCD admin enabled."""
        sre_tools_applications = {
            "applications": {
                "regional-cluster": {
                    "grafana": {
                        "grafana.ini": {
                            "auth.anonymous": {
                                "org_role": "{% if regional_cluster.enable_write_sre_tools %}Admin{% else %}Viewer{% endif %}",
                            },
                            "users": {
                                "auto_assign_org_role": "{% if regional_cluster.enable_write_sre_tools %}Admin{% else %}Viewer{% endif %}",
                            },
                        },
                    },
                    "argo-cd": {
                        "configs": {
                            "cm": {
                                "admin.enabled": "{% if regional_cluster.enable_write_sre_tools %}true{% else %}false{% endif %}",
                                "users.anonymous.enabled": "{% if regional_cluster.enable_write_sre_tools %}false{% else %}true{% endif %}",
                            },
                            "rbac": {
                                "policy.default": "{% if regional_cluster.enable_write_sre_tools %}{% else %}role:readonly{% endif %}",
                            },
                        },
                    },
                },
            },
        }
        deploy_dir = self._run_main(
            tmp_path,
            global_defaults={
                "regional_cluster": {"enable_write_sre_tools": True},
                **sre_tools_applications,
            },
            environments={
                "ephemeral": {
                    "defaults": {},
                    "regions": {"us-east-1": {"provision_mcs": {}}},
                }
            },
        )
        values = yaml.safe_load(
            (deploy_dir / "ephemeral" / "us-east-1" / "argocd-values-regional-cluster.yaml").read_text()
        )
        assert values["grafana"]["grafana.ini"]["auth.anonymous"]["org_role"] == "Admin"
        assert values["grafana"]["grafana.ini"]["users"]["auto_assign_org_role"] == "Admin"
        assert values["argo-cd"]["configs"]["cm"]["admin.enabled"] == "true"
        assert values["argo-cd"]["configs"]["cm"]["users.anonymous.enabled"] == "false"
        assert values["argo-cd"]["configs"]["rbac"]["policy.default"] == ""

    def test_write_sre_tools_true_rejected_for_non_ephemeral(self, tmp_path):
        """render.py must fail if flag is true for a non-ephemeral environment."""
        with pytest.raises(ValueError, match="can only be true for ephemeral"):
            self._run_main(
                tmp_path,
                global_defaults={
                    "regional_cluster": {"enable_write_sre_tools": True},
                },
                environments={
                    "integration": {
                        "defaults": {},
                        "regions": {"us-east-1": {"provision_mcs": {}}},
                    }
                },
            )


# =============================================================================
# Documentation system tests
# =============================================================================


class TestScanAnnotations:
    def test_parses_doc_and_used_by(self):
        content = "# @doc dns.domain The domain\n# @used-by dns.domain template.j2\n"
        result = scan_annotations(content)
        assert "dns.domain" in result
        assert result["dns.domain"]["doc"] == "The domain"
        assert result["dns.domain"]["used_by"] == ["template.j2"]

    def test_multiple_used_by(self):
        content = (
            "# @doc tf.app Application code.\n"
            "# @used-by tf.app a.j2\n"
            "# @used-by tf.app b.j2\n"
        )
        result = scan_annotations(content)
        assert result["tf.app"]["used_by"] == ["a.j2", "b.j2"]

    def test_context_sentinel(self):
        content = "# @doc aws.id Account ID.\n# @used-by aws.id _context\n"
        result = scan_annotations(content)
        assert result["aws.id"]["used_by"] == ["_context"]

    def test_indented_annotations(self):
        content = "  # @doc dns.domain The domain\n  # @used-by dns.domain template.j2\n"
        result = scan_annotations(content)
        assert "dns.domain" in result
        assert result["dns.domain"]["used_by"] == ["template.j2"]

    def test_empty_content(self):
        assert scan_annotations("") == {}

    def test_ignores_non_annotation_comments(self):
        content = "# This is a regular comment\nkey: value\n"
        assert scan_annotations(content) == {}


class TestScanTemplateVariables:
    def test_finds_expression_variables(self, tmp_path):
        tpl_dir = tmp_path / "templates"
        tpl_dir.mkdir()
        (tpl_dir / "test.json.j2").write_text('{{ dns.domain }}')
        result = scan_template_variables(tpl_dir)
        assert "dns.domain" in result
        assert result["dns.domain"] == ["test.json.j2"]

    def test_finds_if_variables(self, tmp_path):
        tpl_dir = tmp_path / "templates"
        tpl_dir.mkdir()
        (tpl_dir / "test.j2").write_text("{% if delete %}yes{% endif %}")
        result = scan_template_variables(tpl_dir)
        assert "delete" in result

    def test_ignores_builtins(self, tmp_path):
        tpl_dir = tmp_path / "templates"
        tpl_dir.mkdir()
        (tpl_dir / "test.j2").write_text("{{ loop.index }}")
        assert "loop.index" not in scan_template_variables(tpl_dir)

    def test_subdirectory_templates(self, tmp_path):
        tpl_dir = tmp_path / "templates"
        sub = tpl_dir / "sub"
        sub.mkdir(parents=True)
        (sub / "test.j2").write_text("{{ dns.domain }}")
        result = scan_template_variables(tpl_dir)
        assert result["dns.domain"] == ["sub/test.j2"]

    def test_ignores_double_quoted_go_template(self, tmp_path):
        """Go template keywords inside a double-quoted string literal must not be
        reported, but real Jinja variables should still be detected."""
        tpl_dir = tmp_path / "templates"
        tpl_dir.mkdir()
        (tpl_dir / "test.j2").write_text('{{ real_var }} and {{ "{{ if .foo }}X{{ else }}Y{{ end }}" }}')
        result = scan_template_variables(tpl_dir)
        assert result == {"real_var": ["test.j2"]}
        assert "if" not in result
        assert "else" not in result
        assert "end" not in result

    def test_ignores_single_quoted_go_template_else_end(self, tmp_path):
        """Go template keywords inside a single-quoted string literal must not be
        reported, but real Jinja variables should still be detected."""
        tpl_dir = tmp_path / "templates"
        tpl_dir.mkdir()
        (tpl_dir / "test.j2").write_text("{{ another_var }} and {{ '{{ if .foo }}X{{ else }}Y{{ end }}' }}")
        result = scan_template_variables(tpl_dir)
        assert result == {"another_var": ["test.j2"]}
        assert "if" not in result
        assert "else" not in result
        assert "end" not in result


class TestCollectLeafPaths:
    def test_flat_dict(self):
        assert collect_leaf_paths({"a": 1, "b": 2}) == {"a", "b"}

    def test_nested_dict(self):
        assert collect_leaf_paths({"a": {"b": 1}}) == {"a.b"}

    def test_deeply_nested(self):
        assert collect_leaf_paths({"a": {"b": {"c": 1}}}) == {"a.b.c"}

    def test_empty_dict_is_leaf(self):
        assert collect_leaf_paths({"a": {}}) == {"a"}

    def test_mixed(self):
        result = collect_leaf_paths({"a": 1, "b": {"c": 2, "d": 3}})
        assert result == {"a", "b.c", "b.d"}


class TestCheckDocs:
    def _setup(self, tmp_path, defaults_content, templates=None):
        config = tmp_path / "config"
        config.mkdir()
        tpl = config / "templates"
        tpl.mkdir()
        (config / "defaults.yaml").write_text(defaults_content)
        if templates:
            for path, content in templates.items():
                full = tpl / path
                full.parent.mkdir(parents=True, exist_ok=True)
                full.write_text(content)
        return config, tpl

    def test_passes_when_all_documented(self, tmp_path):
        config, tpl = self._setup(
            tmp_path,
            "# @doc dns.domain The domain\n# @used-by dns.domain test.j2\ndns:\n  domain: ''\n",
            {"test.j2": "{{ dns.domain }}"},
        )
        assert check_docs(config, tpl) == 0

    def test_fails_undocumented_leaf(self, tmp_path):
        config, tpl = self._setup(tmp_path, "undocumented: value\n")
        assert check_docs(config, tpl) == 1

    def test_fails_missing_used_by(self, tmp_path):
        config, tpl = self._setup(
            tmp_path,
            "# @doc my.key desc\nmy:\n  key: val\n",
        )
        assert check_docs(config, tpl) == 1

    def test_fails_bad_template_ref(self, tmp_path):
        config, tpl = self._setup(
            tmp_path,
            "# @doc my.key desc\n# @used-by my.key nonexistent.j2\nmy:\n  key: val\n",
        )
        assert check_docs(config, tpl) == 1

    def test_fails_wrong_consumer(self, tmp_path):
        config, tpl = self._setup(
            tmp_path,
            "# @doc my.key desc\n# @used-by my.key test.j2\nmy:\n  key: val\n",
            {"test.j2": "{{ other_var }}"},
        )
        assert check_docs(config, tpl) == 1

    def test_fails_undocumented_template_var(self, tmp_path):
        config, tpl = self._setup(
            tmp_path,
            "{}\n",
            {"test.j2": "{{ undocumented.var }}"},
        )
        assert check_docs(config, tpl) == 1

    def test_fails_unused_leaf(self, tmp_path):
        config, tpl = self._setup(
            tmp_path,
            "# @doc my.key desc\n# @used-by my.key test.j2\nmy:\n  key: val\n",
            {"test.j2": "{{ dns.domain }}"},
        )
        assert check_docs(config, tpl) == 1

    def test_context_skips_template_check(self, tmp_path):
        config, tpl = self._setup(
            tmp_path,
            "# @doc git.rev Revision.\n# @used-by git.rev _context\ngit:\n  rev: main\n",
        )
        assert check_docs(config, tpl) == 0

    def test_context_vars_not_flagged(self, tmp_path):
        """Template vars in CONTEXT_VARS (e.g. environment) don't need @doc."""
        config, tpl = self._setup(
            tmp_path,
            "{}\n",
            {"test.j2": "{{ environment }}"},
        )
        assert check_docs(config, tpl) == 0

    def test_ancestor_doc_covers_leaf(self, tmp_path):
        """A @doc on a parent key covers child leaves."""
        config, tpl = self._setup(
            tmp_path,
            "# @doc tf desc\n# @used-by tf test.j2\ntf:\n  a: 1\n  b: 2\n",
            {"test.j2": "{{ tf.a }} {{ tf.b }}"},
        )
        assert check_docs(config, tpl) == 0

    def test_real_config(self):
        """Verify the actual project config passes the check."""
        config_dir = PROJECT_ROOT / "config"
        templates_dir = config_dir / "templates"
        assert check_docs(config_dir, templates_dir) == 0


class TestUpdateDocs:
    def test_regenerates_used_by(self, tmp_path):
        config = tmp_path / "config"
        config.mkdir()
        tpl = config / "templates"
        tpl.mkdir()
        (tpl / "test.j2").write_text("{{ dns.domain }}")
        (config / "defaults.yaml").write_text(
            "# @doc dns.domain The domain\n# @used-by dns.domain wrong.j2\ndns:\n  domain: ''\n"
        )
        assert update_docs(config, tpl) == 0
        content = (config / "defaults.yaml").read_text()
        assert "# @used-by dns.domain test.j2" in content
        assert "wrong.j2" not in content

    def test_preserves_context_entries(self, tmp_path):
        config = tmp_path / "config"
        config.mkdir()
        tpl = config / "templates"
        tpl.mkdir()
        (config / "defaults.yaml").write_text(
            "# @doc git.rev Revision\n# @used-by git.rev _context\ngit:\n  rev: main\n"
        )
        assert update_docs(config, tpl) == 0
        content = (config / "defaults.yaml").read_text()
        assert "# @used-by git.rev _context" in content

    def test_preserves_doc_descriptions(self, tmp_path):
        config = tmp_path / "config"
        config.mkdir()
        tpl = config / "templates"
        tpl.mkdir()
        (tpl / "test.j2").write_text("{{ dns.domain }}")
        (config / "defaults.yaml").write_text(
            "# @doc dns.domain My custom description\n# @used-by dns.domain old.j2\ndns:\n  domain: ''\n"
        )
        update_docs(config, tpl)
        content = (config / "defaults.yaml").read_text()
        assert "My custom description" in content


SEAPLANE_API_CHART = REAL_ARGOCD_CONFIG_DIR / "regional-cluster" / "seaplane-api"
SEAPLANE_OPERATOR_CHART = REAL_ARGOCD_CONFIG_DIR / "regional-cluster" / "seaplane-operator"


def _regional_values(tmp_path, env, overrides=None, eph_prefix="", region="us-east-1"):
    defaults = load_yaml(PROJECT_ROOT / "config" / "defaults.yaml")
    env_defaults = load_yaml(PROJECT_ROOT / "config" / env / "defaults.yaml")
    deploy = TestMainIntegration()._run_main(
        tmp_path,
        defaults,
        {env: {
            "defaults": deep_merge(env_defaults, overrides or {}),
            "regions": {region: load_yaml(PROJECT_ROOT / "config" / env / f"{region}.yaml")},
        }},
        eph_prefix,
    )
    return load_yaml(deploy / env / region / "argocd-values-regional-cluster.yaml")


def _helm_platform(tmp_path, overrides):
    helm = shutil.which("helm")
    assert helm, "Helm is required for chart rendering checks. Use the CI-pinned CLI."
    values = tmp_path / "helm-values.yaml"
    overrides = copy.deepcopy(overrides)
    overrides.setdefault("global", {}).setdefault("image_registry_account_id", "123456789012")
    overrides.setdefault("global", {}).setdefault("aws_region", "us-east-1")
    overrides.setdefault("global", {}).setdefault("aws_account_id", "012345678901")
    tables = overrides.setdefault("seaplane-api", {}).setdefault("authz", {}).setdefault("tables", {})
    tables.setdefault("policies", "test-authz-policies")
    tables.setdefault("global", "test-authz-global")
    tables.setdefault("regional", "test-authz-regional")
    installer = overrides.setdefault("seaplane-api", {}).setdefault("installerRole", {})
    installer.setdefault("environmentId", "render-test")
    installer.setdefault("jumpRoleArn", "arn:aws:iam::111111111111:role/render-test-jump")
    account_access = installer.setdefault("accountAccess", {})
    account_access.setdefault(
        "tableArn",
        "arn:aws:dynamodb:us-east-1:111111111111:table/render-test-account-access",
    )
    account_access.setdefault("tableRegion", "us-east-1")
    # Quote strings explicitly: PyYAML treats 012345678901 as a string while
    # Helm's YAML decoder may coerce an unquoted decimal containing 8 or 9.
    values.write_text(yaml.safe_dump(overrides, default_style='"'))
    rendered = subprocess.run(
        [helm, "template", "authz-test", str(SEAPLANE_API_CHART), "-f", str(values)],
        check=True, capture_output=True, text=True,
    ).stdout
    resources = list(yaml.safe_load_all(rendered))
    return resources, rendered


def _helm_seaplane_operator(tmp_path, overrides=None):
    helm = shutil.which("helm")
    assert helm, "Helm is required for chart rendering checks. Use the CI-pinned CLI."
    values = tmp_path / "helm-values.yaml"
    overrides = copy.deepcopy(overrides or {})
    overrides.setdefault("global", {}).setdefault("image_registry_account_id", "123456789012")
    operator_values = overrides.setdefault("seaplane-operator", {})
    operator_values.setdefault("awsRegion", "us-east-1")
    operator_values.setdefault("baseDomain", "us-east-1.example.com")
    installer = operator_values.setdefault("installerRole", {})
    installer.setdefault("environmentId", "render-test")
    installer.setdefault("jumpRoleArn", "arn:aws:iam::111111111111:role/render-test-jump")
    account_access = installer.setdefault("accountAccess", {})
    account_access.setdefault(
        "tableArn",
        "arn:aws:dynamodb:us-east-1:111111111111:table/render-test-account-access",
    )
    account_access.setdefault("tableRegion", "us-east-1")
    values.write_text(yaml.safe_dump(overrides, default_style='"'))
    rendered = subprocess.run(
        [helm, "template", "seaplane-operator", str(SEAPLANE_OPERATOR_CHART),
         "--namespace", "seaplane", "-f", str(values)],
        check=True, capture_output=True, text=True,
    ).stdout
    resources = list(yaml.safe_load_all(rendered))
    return resources, rendered


def _resource(resources, kind, name):
    return next(r for r in resources if r["kind"] == kind and r["metadata"]["name"] == name)


class TestPlatformAPIChart:
    def test_vendored_dependency_renders_workload_without_child_application(self, tmp_path):
        # The PoC pins a fully qualified Quay image. Exercise the ECR path separately.
        resources, _ = _helm_platform(tmp_path, {
            "seaplane-api": {"app": {"image": {"repository": "rosa-seaplane-api"}}},
        })
        kinds = {resource["kind"] for resource in resources}
        assert "Application" not in kinds

        deployment = _resource(resources, "Deployment", "platform-api")
        assert deployment["metadata"]["namespace"] == "platform-api"
        assert _resource(resources, "Service", "platform-api")["metadata"]["namespace"] == "platform-api"
        assert _resource(resources, "ServiceAccount", "platform-api-sa")["metadata"]["namespace"] == "platform-api"
        assert deployment["spec"]["template"]["spec"]["containers"][0]["image"].startswith(
            "123456789012.dkr.ecr.us-east-1.amazonaws.com/rosa-seaplane-api:"
        )

    def test_full_quay_image_repo_override_is_preserved(self, tmp_path):
        resources, _ = _helm_platform(tmp_path, {
            "seaplane-api": {
                "app": {
                    "image": {
                        "repository": "quay.io/rrp-dev-ci/platform-api",
                        "tag": "ci-123",
                    },
                },
            },
        })
        deployment = _resource(resources, "Deployment", "platform-api")
        image = deployment["spec"]["template"]["spec"]["containers"][0]["image"]
        assert image == "quay.io/rrp-dev-ci/platform-api:ci-123"

    def test_installer_role_configuration_renders_in_vendored_chart(self, tmp_path):
        installer = {
            "environmentId": "Ephemeral_TEST-123",
            "jumpRoleArn": "arn:aws:iam::111111111111:role/us-east-1-test1234-installer-jump",
            "accountAccess": {
                "tableArn": "arn:aws:dynamodb:us-west-2:222222222222:table/shared-account-access",
                "tableRegion": "us-west-2",
            },
        }
        resources, _ = _helm_platform(tmp_path, {
            "global": {"aws_region": "us-east-1"},
            "seaplane-api": {"installerRole": installer},
        })
        config_map = _resource(resources, "ConfigMap", "installer-role-config")
        config = yaml.safe_load(config_map["data"]["config.yaml"])
        assert config == {
            "formatVersion": 1,
            "environmentId": installer["environmentId"],
            "jumpRoleArn": installer["jumpRoleArn"],
            "installerManagedPolicyArn": "arn:aws:iam::aws:policy/service-role/ROSAInstallerPolicy",
            "trustTemplateVersion": "1",
            "accountAccess": installer["accountAccess"],
        }
        deployment = _resource(resources, "Deployment", "platform-api")
        env = {
            entry["name"]: entry
            for entry in deployment["spec"]["template"]["spec"]["containers"][0]["env"]
        }
        assert env["AWS_REGION"]["value"] == "us-east-1"
        assert env["INSTALLER_ROLE_CONFIG_FILE"]["value"] == "/etc/platform-api/installer-role/config.yaml"

    def test_aws_iam_login_uses_the_same_issuer_in_both_workloads(self, tmp_path):
        issuer = "https://login.us-east-1.example.com"
        key = "arn:aws:kms:us-east-1:111111111111:key/11111111-2222-3333-4444-555555555555"
        values = {
            "seaplane-api": {"clusterToken": {"issuerURL": issuer, "signingKeyARN": key}},
            "seaplane-operator": {"awsIAMLogin": {"issuerURL": issuer}},
        }

        resources, _ = _helm_platform(tmp_path, values)
        deployment = _resource(resources, "Deployment", "platform-api")
        api = deployment["spec"]["template"]["spec"]["containers"][0]
        assert {"name": "AWS_IAM_LOGIN_ISSUER_URL", "value": issuer} in api["env"]
        assert {"name": "AWS_IAM_LOGIN_SIGNING_KEY_ARN", "value": key} in api["env"]

        resources, _ = _helm_seaplane_operator(tmp_path, values)
        statefulset = _resource(resources, "StatefulSet", "seaplane-operator")
        operator = statefulset["spec"]["template"]["spec"]["containers"][0]
        assert {"name": "AWS_IAM_LOGIN_ISSUER_URL", "value": issuer} in operator["env"]
        assert all(entry["name"] != "AWS_IAM_LOGIN_SIGNING_KEY_ARN" for entry in operator["env"])

    def test_authz_table_names_and_globals_render_in_dependency(self, tmp_path):
        tables = {
            "policies": "policies-eu-west-2",
            "global": "global-eu-west-2",
            "regional": "regional-eu-west-2",
        }
        resources, _ = _helm_platform(tmp_path, {
            "global": {"aws_region": "eu-west-2", "aws_account_id": "012345678901"},
            "seaplane-api": {"authz": {"tables": tables}},
        })
        deployment = _resource(resources, "Deployment", "platform-api")
        container = deployment["spec"]["template"]["spec"]["containers"][0]
        env = {entry["name"]: entry for entry in container["env"]}
        assert env["AWS_REGION"]["value"] == "eu-west-2"
        assert env["AWS_ACCOUNT_ID"]["value"] == "012345678901"
        assert env["AUTHZ_POLICY_TABLE"]["value"] == tables["policies"]
        assert env["AUTHZ_GLOBAL_TABLE"]["value"] == tables["global"]
        assert env["AUTHZ_REGIONAL_TABLE"]["value"] == tables["regional"]

    @pytest.mark.parametrize("env_name", ["ephemeral", "integration", "stage"])
    def test_generated_authz_tables_render(self, tmp_path, monkeypatch, env_name):
        monkeypatch.delenv("BUILD_ID", raising=False)
        values = _regional_values(tmp_path, env_name)
        resources, _ = _helm_platform(tmp_path, values)
        tables = values["seaplane-api"]["authz"]["tables"]
        deployment = _resource(resources, "Deployment", "platform-api")
        container = deployment["spec"]["template"]["spec"]["containers"][0]
        env = {entry["name"]: entry for entry in container["env"]}
        assert env["AUTHZ_POLICY_TABLE"]["value"] == tables["policies"]
        assert env["AUTHZ_GLOBAL_TABLE"]["value"] == tables["global"]
        assert env["AUTHZ_REGIONAL_TABLE"]["value"] == tables["regional"]

    def test_chart_uses_component_owned_pinned_dependency(self):
        chart = load_yaml(SEAPLANE_API_CHART / "Chart.yaml")
        source = load_yaml(SEAPLANE_API_CHART / "Chart.sources.yaml")["sources"][0]
        assert chart["name"] == "seaplane-api"
        assert chart["dependencies"][0]["name"] == source["name"] == "platform-api"
        assert chart["dependencies"][0]["alias"] == "seaplane-api"
        assert chart["dependencies"][0]["version"] == source["version"] == "0.3.0"
        assert len(source["revision"]) == 40
        assert not list((SEAPLANE_API_CHART / "templates").glob("*.yaml"))


class TestSeaplaneOperatorChart:
    @pytest.mark.parametrize("env_name", ["ephemeral", "integration", "stage"])
    def test_upgrade_channel_rollout(self, tmp_path, monkeypatch, env_name):
        monkeypatch.delenv("BUILD_ID", raising=False)
        values = _regional_values(tmp_path, env_name)
        assert values["seaplane-operator"]["upgrades"]["maxConcurrent"] == 1
        resources, _ = _helm_seaplane_operator(tmp_path, values)
        config = _resource(resources, "ConfigMap", "seaplane-operator-upgrade-catalog")
        catalog = yaml.safe_load(config["data"]["catalog.yaml"])
        # The operator appends /api/upgrades_info/v1/graph to this base URL.
        assert catalog["cincinnatiURL"] == "https://api.openshift.com"
        assert catalog["allowMissingCIEvidence"] is True
        assert not catalog.get("evidenceURL")
        assert catalog["minimumReleaseVersion"] == "5.1.0-ec.2"
        assert catalog["discoveryChannels"] == ["candidate-5.1", "candidate-5.2", "candidate-5.3"]
        # Graph membership can discover more channels than the initial query.
        assert catalog["rules"] == [{"match": r"candidate-5\.[123]", "zOffset": 0}]
        assert catalog["regionalDayOffset"] == 0
        statefulset = _resource(resources, "StatefulSet", "seaplane-operator")
        container = statefulset["spec"]["template"]["spec"]["containers"][0]
        assert "--upgrade-release-catalog=/etc/seaplane-upgrades/catalog.yaml" in container["args"]
        assert {"name": "MAX_CONCURRENT_UPGRADES", "value": "1"} in container["env"]

        resources, _ = _helm_platform(tmp_path, values)
        deployment = _resource(resources, "Deployment", "platform-api")
        api = deployment["spec"]["template"]["spec"]["containers"][0]
        assert {"name": "CLUSTER_UPGRADE_TEST_CONTROLS", "value": "true"} in api["env"]

    def test_vendored_dependency_renders_operator_without_child_application(self, tmp_path):
        resources, _ = _helm_seaplane_operator(tmp_path, {
            "seaplane-operator": {
                "awsRegion": "us-east-1",
                "baseDomain": "us-east-1.example.com",
                "image": {"repository": "rosa-seaplane-operator"},
            },
        })
        kinds = {resource["kind"] for resource in resources}
        assert "Application" not in kinds
        statefulset = _resource(resources, "StatefulSet", "seaplane-operator")
        assert statefulset["metadata"]["namespace"] == "seaplane"
        assert _resource(resources, "ServiceAccount", "seaplane-operator")["metadata"]["namespace"] == "seaplane"
        container = statefulset["spec"]["template"]["spec"]["containers"][0]
        assert "--aws-region=us-east-1" in container["args"]
        assert "--base-domain=us-east-1.example.com" in container["args"]
        assert container["image"].startswith(
            "123456789012.dkr.ecr.us-east-1.amazonaws.com/rosa-seaplane-operator:"
        )

    def test_full_quay_image_repo_override_applies_to_operator_and_compactor(self, tmp_path):
        resources, _ = _helm_seaplane_operator(tmp_path, {
            "seaplane-operator": {
                "image": {
                    "repository": "quay.io/rrp-dev-ci/seaplane-operator",
                    "tag": "ci-456",
                },
            },
        })
        statefulset = _resource(resources, "StatefulSet", "seaplane-operator")
        operator_image = statefulset["spec"]["template"]["spec"]["containers"][0]["image"]
        compactor = _resource(resources, "Deployment", "seaplane-db-compactor")
        compactor_image = compactor["spec"]["template"]["spec"]["containers"][0]["image"]
        assert operator_image == "quay.io/rrp-dev-ci/seaplane-operator:ci-456"
        assert compactor_image == operator_image


class TestTargetImageRegistrySSMResolution:
    synthetic_registry_account_id = "123456789012"
    parameter_reference = "ssm:///infra/image-registry/account_id"

    def _run_lookup(self, tmp_path, ssm_result="", aws_status="0"):
        trace_file = tmp_path / "aws-trace.log"
        shell = r'''
set -euo pipefail
source "$PIPELINE_LIB"
TARGET_REGION="us-west-2"
TARGET_ACCOUNT_ID="000000000000"
use_mc_account() {
  printf 'switch-to-target\n' >> "$TRACE_FILE"
  export AWS_ACCESS_KEY_ID="synthetic-target-key"
  export AWS_SECRET_ACCESS_KEY="synthetic-target-secret"
  export AWS_SESSION_TOKEN="synthetic-target-token"
}
aws() {
  printf 'aws|%s|%s|%s|%s\n' \
    "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" "$AWS_SESSION_TOKEN" "$*" \
    >> "$TRACE_FILE"
  [[ "$AWS_ACCESS_KEY_ID" == "synthetic-target-key" ]] || return 91
  [[ "$AWS_STATUS" == "0" ]] || return "$AWS_STATUS"
  printf '%s' "$SSM_RESULT"
}
if use_mc_account && resolve_image_registry_account_id_from_target "$PARAMETER_REFERENCE"; then
  printf 'LOOKUP_OK:%s\n' "$IMAGE_REGISTRY_ACCOUNT_ID"
else
  printf 'LOOKUP_FAILED:%s\n' "$?"
fi
'''
        env = {
            **os.environ,
            "PIPELINE_LIB": str(PROJECT_ROOT / "scripts/pipeline-common/lib.sh"),
            "TRACE_FILE": str(trace_file),
            "PARAMETER_REFERENCE": self.parameter_reference,
            "AWS_ACCESS_KEY_ID": "synthetic-central-key",
            "AWS_SECRET_ACCESS_KEY": "synthetic-central-secret",
            "AWS_SESSION_TOKEN": "synthetic-central-token",
            "AWS_STATUS": aws_status,
            "SSM_RESULT": ssm_result,
        }
        result = subprocess.run(
            ["bash", "-c", shell],
            cwd=PROJECT_ROOT,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        trace = trace_file.read_text().splitlines() if trace_file.exists() else []
        return result, trace

    def test_valid_lookup_uses_target_credentials_and_target_region(self, tmp_path):
        result, trace = self._run_lookup(tmp_path, self.synthetic_registry_account_id)

        assert result.returncode == 0
        assert f"LOOKUP_OK:{self.synthetic_registry_account_id}" in result.stdout
        assert trace[0] == "switch-to-target"
        assert trace[1].startswith(
            "aws|synthetic-target-key|synthetic-target-secret|synthetic-target-token|"
        )
        assert "--name /infra/image-registry/account_id" in trace[1]
        assert "--region us-west-2" in trace[1]
        assert "synthetic-central-key" not in trace[1]

    @pytest.mark.parametrize(
        "ssm_result,aws_status,error", [
            ("", "254", "missing or unreadable"),
            ("not-an-account-id", "0", "must contain a 12-digit AWS account ID"),
        ],
    )
    def test_missing_or_invalid_target_parameter_fails_without_fallback(
        self, tmp_path, ssm_result, aws_status, error
    ):
        result, trace = self._run_lookup(tmp_path, ssm_result, aws_status)

        assert result.returncode == 0
        assert "LOOKUP_FAILED:1" in result.stdout
        assert error in result.stderr
        assert "region us-west-2" in result.stderr
        assert len(trace) == 2  # target switch followed by exactly one local lookup
        assert trace[0] == "switch-to-target"
        assert "synthetic-target-key" in trace[1]

    def test_rc_and_mc_bootstrap_flows_resolve_after_switch_before_bootstrap(self):
        rc = (PROJECT_ROOT / "scripts/buildspec/bootstrap-argocd-rc.sh").read_text()
        mc = (PROJECT_ROOT / "scripts/buildspec/bootstrap-argocd-mc.sh").read_text()

        for script in (rc, mc):
            account_switch = script.index("\nuse_mc_account\n")
            lookup = script.index("resolve_image_registry_account_id_from_target", account_switch)
            assert account_switch < lookup < script.index("terraform_init_backend")
            assert lookup < script.index("\nbootstrap_argocd ")
            assert "resolve_central_ssm_value" not in script
            assert "switch_to_target_account_and_resolve_image_registry_account_id" not in script
            assert ".image_registry_account_id // empty" in script

        assert (
            rc.index("\nuse_mc_account\n")
            > rc.index('if [ "${DELETE_FLAG}" == "true" ]')
        )
        assert (
            mc.index("\nuse_mc_account\n")
            > mc.index("export OIDC_KEY_READER_ROLE_ARN")
        )
        assert '"$RC_CONFIG_FILE"' in rc
        assert '"$DEPLOY_CONFIG_FILE"' in mc


class TestECRMirrorConfigSSMResolution:
    """resolve_ecr_mirror_config_from_target must distinguish a genuinely
    missing SSM parameter (mirror not configured — all vars empty) from a
    failed read (throttling/credentials/network — abort). Conflating them can
    produce a partial ECR_MIRROR_* set, which crashloops the seaplane-operator
    (all-or-nothing validation) in environments with ecrMirror.enabled."""

    mirror_account = "235494791733"
    region = "us-east-1"

    def _run(self, spec, tmp_path):
        # spec: param basename -> "value:<v>" | "missing" | "fail:<error text>"
        shell = r'''
set -euo pipefail
source "$PIPELINE_LIB"
TARGET_REGION="us-east-1"
TARGET_ACCOUNT_ID="000000000000"
aws() {
  local name="" i
  local args=("$@")
  for ((i = 0; i < ${#args[@]}; i++)); do
    if [[ "${args[$i]}" == "--name" ]]; then
      name="${args[$((i + 1))]}"
    fi
  done
  local base="${name##*/}" spec
  case "$base" in
    ocp-mirror-account) spec="${SPEC_ACCOUNT:-missing}" ;;
    region)             spec="${SPEC_REGION:-missing}" ;;
    repository)         spec="${SPEC_REPOSITORY:-missing}" ;;
    sources)            spec="${SPEC_SOURCES:-missing}" ;;
    base-secret-name)   spec="${SPEC_BASE_SECRET:-missing}" ;;
    *)                  spec="missing" ;;
  esac
  case "$spec" in
    value:*) printf '%s' "${spec#value:}"; return 0 ;;
    missing) echo "An error occurred (ParameterNotFound) when calling the GetParameter operation: Parameter ${name} not found" >&2; return 254 ;;
    *)       echo "${spec#fail:}" >&2; return 254 ;;
  esac
}
if resolve_ecr_mirror_config_from_target; then
  printf 'OK|%s|%s|%s|%s|%s|%s\n' \
    "$ECR_MIRROR_REGISTRY_ACCOUNT" "$ECR_MIRROR_REGION" "$ECR_MIRROR_REPOSITORY" \
    "$ECR_MIRROR_SOURCES" "$ECR_MIRROR_BASE_SECRET_NAME" "$ECR_MIRROR_ECR_REPOSITORY"
else
  printf 'FAILED\n'
fi
'''
        env = {
            **os.environ,
            "PIPELINE_LIB": str(PROJECT_ROOT / "scripts/pipeline-common/lib.sh"),
            **{f"SPEC_{k.upper()}": v for k, v in spec.items()},
        }
        return subprocess.run(
            ["bash", "-c", shell],
            cwd=PROJECT_ROOT,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_all_missing_yields_empty_config_and_region_default(self, tmp_path):
        result = self._run({}, tmp_path)

        assert result.returncode == 0
        assert f"OK||{self.region}||||" in result.stdout

    def test_full_config_exports_derived_repository_uri(self, tmp_path):
        result = self._run(
            {
                "account": f"value:{self.mirror_account}",
                "repository": "value:openshift-release-dev/ocp-v5.0-art-dev",
                "sources": "value:quay.io/openshift-release-dev",
                "base_secret": "value:base-pull-secret",
            },
            tmp_path,
        )

        assert result.returncode == 0
        assert (
            f"OK|{self.mirror_account}|{self.region}|openshift-release-dev/ocp-v5.0-art-dev"
            f"|quay.io/openshift-release-dev|base-pull-secret"
            f"|{self.mirror_account}.dkr.ecr.{self.region}.amazonaws.com/openshift-release-dev/ocp-v5.0-art-dev"
        ) in result.stdout

    @pytest.mark.parametrize(
        "failing", ["account", "repository", "sources", "base_secret"]
    )
    def test_read_error_aborts_instead_of_partial_config(self, failing, tmp_path):
        spec = {
            "account": f"value:{self.mirror_account}",
            "repository": "value:openshift-release-dev/ocp-v5.0-art-dev",
            "sources": "value:quay.io/openshift-release-dev",
            "base_secret": "value:base-pull-secret",
            failing: "fail:An error occurred (ThrottlingException) when calling the GetParameter operation",
        }
        result = self._run(spec, tmp_path)

        assert result.returncode == 0  # the shell itself succeeds; the guard reports
        assert "FAILED" in result.stdout
        assert "ThrottlingException" in result.stderr
        assert f"ECR mirror config" in result.stderr

    def test_region_param_error_is_fatal_too(self, tmp_path):
        result = self._run(
            {"region": "fail:An error occurred (AccessDeniedException) when calling the GetParameter operation"},
            tmp_path,
        )

        assert "FAILED" in result.stdout
        assert "AccessDeniedException" in result.stderr


class TestAccountAccessProvisioning:
    """Exercise RC/table provisioning with AWS and Terraform calls replaced."""

    def _prepare(self, tmp_path, config=None, **runtime):
        inputs = json.loads((PROJECT_ROOT / "deploy/ephemeral/us-east-1/pipeline-regional-cluster-inputs/terraform.json").read_text())
        inputs.update({
            "account_access_environment_id": "ephemeral-test1234",
            "account_access_table_region": "us-west-2",
            "account_access_table_arn": "",
            "regional_id": "test1234-regional",
            "eph_prefix": "test1234",
            "dns_shard0_account_id": "",
            "enable_pagerduty": False,
            "enable_sre_public_access": False,
            "enable_sre_oidc_auth": False,
            **(config or {}),
        })
        for key, value in runtime.items():
            if key.startswith("TF_VAR_"):
                inputs[key.removeprefix("TF_VAR_")] = json.loads(value) if value in ("true", "false") else value
        config_file = tmp_path / "config.json"
        config_file.write_text(json.dumps(inputs))
        event_log = tmp_path / "terraform-events"

        # Run the real provisioning script in a temporary working directory.
        # Shared parsers stay real; credentials, AWS calls, and Terraform are stubbed.
        common = tmp_path / "scripts/pipeline-common"
        common.mkdir(parents=True)
        (common / "lib.sh").write_text('''
source "$REPO_ROOT/scripts/pipeline-common/lib.sh"
preflight_check() { :; }
config_load() { :; }
use_mc_account() { :; }
build_management_clusters_tf_var() { :; }
aws() {
    if [[ "$1" == "configure" && "$2" == "set" ]]; then
        return 0
    fi
    if [[ "$1" == "ssm" && "$2" == "get-parameter" ]]; then
        local name="" i=1 arg
        while [[ $i -le $# ]]; do
            eval "arg=\\${$i}"
            if [[ "$arg" == "--name" ]]; then
                i=$((i + 1))
                eval "name=\\${$i}"
                break
            fi
            i=$((i + 1))
        done
        case "$name" in
            /infra/zoa/approval-directory/root_approver_uids) echo "test-root" ;;
            *) return 1 ;;
        esac
        return 0
    fi
    return 1
}
''')
        (common / "terraform-lib.sh").write_text('''
source "$REPO_ROOT/scripts/pipeline-common/terraform-lib.sh"
ssm_get_param_with_fallback() { printf 'o-test/r-test/ou-test/*\\n'; }
tf_init_backend() { printf 'init|%s|%s|%s|%s\\n' "$@" >> "$EVENT_LOG"; }
tf_apply() { printf 'apply|%s|%s|%s|%s\\n' "$1" "$2" "$TF_VAR_region" "${TF_VAR_account_access_enable_pitr:-unset}" >> "$EVENT_LOG"; }
tf_validate_outputs() { :; }
''')
        env = {
            **os.environ,
            "REPO_ROOT": str(PROJECT_ROOT),
            "DEPLOY_CONFIG_FILE": str(config_file),
            "EVENT_LOG": str(event_log),
            "TARGET_ACCOUNT_ID": "111111111111",
            "TARGET_REGION": "us-east-1",
            "REGIONAL_ID": inputs["regional_id"],
            "ENVIRONMENT": inputs["environment"],
            "REPOSITORY_URL": "https://example.invalid/seaplane",
            "PLATFORM_IMAGE": "example.invalid/platform:test",
            "IS_DESTROY": "false",
            **runtime,
        }
        result = subprocess.run(
            ["bash", "-c", '''
set -euo pipefail
source "$REPO_ROOT/scripts/buildspec/provision-infra-rc.sh"
printf 'result|%s|%s\\n' "$TF_VAR_account_access_table_arn" "$TF_VAR_region"
'''],
            cwd=tmp_path, env=env, capture_output=True, text=True,
        )
        events = event_log.read_text().splitlines() if event_log.exists() else []
        if result.returncode == 0:
            action = "destroy" if env["IS_DESTROY"] == "true" else "apply"
            assert events[-1] == f"apply|terraform/config/regional-cluster|{action}|us-east-1|unset"
        table_events = [event for event in events if "terraform/config/account-access-dynamodb-provisioning|" in event]
        return result, table_events

    def test_owner_provisions_separate_state_without_changing_service_region(self, tmp_path):
        result, events = self._prepare(tmp_path, {
            "account_access_enable_pitr": False,
        })
        assert result.returncode == 0, result.stderr
        assert events == [
            "init|terraform/config/account-access-dynamodb-provisioning|terraform-state-111111111111-us-east-1|account-access-dynamodb/ephemeral-test1234.tfstate|us-east-1",
            "apply|terraform/config/account-access-dynamodb-provisioning|apply|us-west-2|false",
        ]
        assert result.stdout.splitlines()[-1] == "result|arn:aws:dynamodb:us-west-2:111111111111:table/ephemeral-test1234-account-access|us-east-1"

    def test_regional_destroy_preserves_shared_table(self, tmp_path):
        result, events = self._prepare(tmp_path, IS_DESTROY="true")
        assert result.returncode == 0, result.stderr
        assert events == []

    def test_consumer_uses_explicit_table_without_provisioning(self, tmp_path):
        table = "arn:aws:dynamodb:us-west-2:222222222222:table/existing-access"
        result, events = self._prepare(tmp_path, TF_VAR_account_access_table_arn=table)
        assert result.returncode == 0, result.stderr
        assert events == []
        assert result.stdout.splitlines()[-1] == f"result|{table}|us-east-1"

    @pytest.mark.parametrize("runtime", [
        {"TF_VAR_account_access_table_region": ""},
        {"TF_VAR_account_access_environment_id": ""},
        {"TF_VAR_account_access_environment_id": "a" * 129},
        {"TF_VAR_account_access_environment_id": "_invalid"},
    ])
    def test_invalid_poc_context_fails_before_table_provisioning(self, tmp_path, runtime):
        result, events = self._prepare(tmp_path, **runtime)
        assert result.returncode != 0
        assert events == []

    @pytest.mark.parametrize("environment", ["integration", "stage"])
    def test_standing_environment_provisions_without_ephemeral_prefix(self, tmp_path, environment):
        result, events = self._prepare(tmp_path, {
            "environment": environment,
            "eph_prefix": "",
            "account_access_environment_id": environment,
        })
        assert result.returncode == 0, result.stderr
        assert f"account-access-dynamodb/{environment}.tfstate" in events[0]
        assert result.stdout.splitlines()[-1] == f"result|arn:aws:dynamodb:us-west-2:111111111111:table/{environment}-account-access|us-east-1"

    def test_environment_id_accepts_api_supported_case_and_underscore(self, tmp_path):
        environment_id = "Env_" + "a" * 124
        result, events = self._prepare(tmp_path, {
            "account_access_environment_id": environment_id,
        })
        assert result.returncode == 0, result.stderr
        assert f"account-access-dynamodb/{environment_id}.tfstate" in events[0]
        assert result.stdout.splitlines()[-1] == f"result|arn:aws:dynamodb:us-west-2:111111111111:table/{environment_id}-account-access|us-east-1"


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-v"]))
