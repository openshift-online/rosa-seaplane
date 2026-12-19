#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.13"
# dependencies = [
#     "PyYAML>=6.0",
#     "pytest>=8.0",
#     ]
# ///
"""Unit tests for GitOps image-compliance classification and extraction."""

import pytest
import yaml

import check_image_compliance as cic

POLICY = cic.Policy(
    compliant_registries=[
        "registry.redhat.io/",
        "registry.access.redhat.com/",
        "quay.io/redhat-services-prod/",
        "quay.io/acm-d/",
        "quay.io/rrp/",
    ],
    exceptions=[
        cic.AllowPrefix(prefix="public.ecr.aws/eks/aws-load-balancer-controller"),
        cic.AllowPrefix(prefix="public.ecr.aws/karpenter/controller"),
        cic.AllowPrefix(prefix="public.ecr.aws/aws-observability/aws-sigv4-proxy"),
    ],
    pending_pins=[
        cic.AllowPrefix(prefix="ghcr.io/external-secrets/external-secrets"),
    ],
)


def test_redhat_catalog_image_is_compliant():
    result = cic.classify_image(
        "registry.redhat.io/rhel10/grafana:10.3@sha256:abc", POLICY
    )
    assert result.kind == cic.KIND_COMPLIANT
    assert result.matched == "registry.redhat.io/"


def test_first_party_ecr_is_allowed():
    result = cic.classify_image(
        "123456789012.dkr.ecr.us-east-1.amazonaws.com/rosa-seaplane-api:deadbeef",
        POLICY,
    )
    assert result.kind == cic.KIND_FIRST_PARTY
    assert result.matched == "account-ecr"


def test_aws_exception_prefix_is_allowed():
    result = cic.classify_image(
        "public.ecr.aws/aws-observability/aws-sigv4-proxy:1.13", POLICY
    )
    assert result.kind == cic.KIND_EXCEPTION
    assert result.matched == "public.ecr.aws/aws-observability/aws-sigv4-proxy"


def test_pending_eso_pin_is_allowed_until_catalog_lands():
    result = cic.classify_image(
        "ghcr.io/external-secrets/external-secrets:v2.14.0", POLICY
    )
    assert result.kind == cic.KIND_PENDING


def test_exception_does_not_match_a_different_repository():
    assert cic.classify_image(
        "public.ecr.aws/aws-observability/aws-sigv4-proxy-debug:1.13", POLICY
    ).kind == cic.KIND_NONCOMPLIANT
    assert cic.classify_image(
        "ghcr.io/external-secrets/external-secrets-debug:v2.14.0", POLICY
    ).kind == cic.KIND_NONCOMPLIANT


def test_image_registry_ecr_rosa_seaplane_is_first_party():
    result = cic.classify_image(
        "999999999999.dkr.ecr.us-east-1.amazonaws.com/"
        "rosa-seaplane-operator@sha256:76077b1de4626aaa66835bc2e6629bc06166dc5df4f641b8f5b37742821034f2",
        POLICY,
        account_ids=["111111111111"],
    )
    assert result.kind == cic.KIND_FIRST_PARTY
    assert result.matched == "rosa-seaplane-ecr"


def test_foreign_ecr_account_without_rosa_seaplane_repo_is_not_first_party():
    result = cic.classify_image(
        "999999999999.dkr.ecr.us-east-1.amazonaws.com/random-tool:deadbeef",
        POLICY,
    )
    assert result.kind == cic.KIND_NONCOMPLIANT


def test_live_account_id_is_first_party_ecr():
    result = cic.classify_image(
        "111111111111.dkr.ecr.us-east-1.amazonaws.com/rosa-seaplane-api:deadbeef",
        POLICY,
        account_ids=["111111111111"],
    )
    assert result.kind == cic.KIND_FIRST_PARTY


def test_lint_stub_ecr_is_not_first_party_when_live_accounts_are_set():
    result = cic.classify_image(
        "123456789012.dkr.ecr.us-east-1.amazonaws.com/random-tool:deadbeef",
        POLICY,
        account_ids=["111111111111"],
    )
    assert result.kind == cic.KIND_NONCOMPLIANT


def test_eks_addon_prefix_is_allowed():
    policy = cic.Policy(
        compliant_registries=list(POLICY.compliant_registries),
        exceptions=list(POLICY.exceptions),
        eks_addons=[
            cic.AllowPrefix(prefix="602401143452.dkr.ecr."),
            cic.AllowPrefix(prefix="registry.k8s.io/pause"),
        ],
    )
    assert (
        cic.classify_image(
            "602401143452.dkr.ecr.us-east-1.amazonaws.com/amazon-k8s-cni:v1.19.0",
            policy,
        ).kind
        == cic.KIND_ADDON
    )
    assert (
        cic.classify_image("registry.k8s.io/pause:3.10", policy).kind == cic.KIND_ADDON
    )


def test_docker_pullable_prefix_is_stripped():
    result = cic.classify_image(
        "docker-pullable://registry.redhat.io/rhel10/grafana:10.3", POLICY
    )
    assert result.kind == cic.KIND_COMPLIANT


def test_images_from_pod_list_reads_spec_and_status():
    doc = {
        "items": [
            {
                "metadata": {"namespace": "kube-system", "name": "coredns-a"},
                "spec": {
                    "nodeName": "ip-10-0-1-2",
                    "containers": [
                        {"image": "602401143452.dkr.ecr.us-east-1.amazonaws.com/eks/coredns:v1"}
                    ],
                },
                "status": {
                    "containerStatuses": [
                        {
                            "image": "602401143452.dkr.ecr.us-east-1.amazonaws.com/eks/coredns:v1",
                            "imageID": "docker-pullable://602401143452.dkr.ecr.us-east-1.amazonaws.com/eks/coredns@sha256:abc",
                        }
                    ]
                },
            },
            {
                "metadata": {"namespace": "vector", "name": "vector-b"},
                "spec": {
                    "nodeName": "ip-10-0-1-3",
                    "containers": [
                        {"image": "docker.io/library/nginx:1.27"}
                    ],
                },
            },
        ]
    }
    hits = cic.images_from_pod_list(doc, "rc")
    images = {hit.image for hit in hits}
    assert "602401143452.dkr.ecr.us-east-1.amazonaws.com/eks/coredns:v1" in images
    assert "602401143452.dkr.ecr.us-east-1.amazonaws.com/eks/coredns@sha256:abc" in images
    assert "docker.io/library/nginx:1.27" in images
    nginx = next(hit for hit in hits if hit.image.endswith("nginx:1.27"))
    assert "vector/vector-b" in nginx.source
    assert "node=ip-10-0-1-3" in nginx.source


def test_scalar_registry_list_is_rejected(tmp_path):
    policy = tmp_path / "policy.yaml"
    policy.write_text(
        "compliant_registries: registry.redhat.io/\n"
        "exceptions:\n"
        "  - prefix: public.ecr.aws/eks/aws-load-balancer-controller\n"
        "pending_pins: []\n"
    )
    with pytest.raises(ValueError, match="must be a list"):
        cic.load_policy(policy)


def test_explicit_null_allowlist_is_rejected(tmp_path):
    policy = tmp_path / "policy.yaml"
    policy.write_text(
        "compliant_registries: null\n"
        "exceptions:\n"
        "  - prefix: public.ecr.aws/eks/aws-load-balancer-controller\n"
        "pending_pins: []\n"
    )
    with pytest.raises(ValueError, match="must be a list"):
        cic.load_policy(policy)


def test_explicit_null_pending_pins_is_rejected(tmp_path):
    policy = tmp_path / "policy.yaml"
    policy.write_text(
        "compliant_registries:\n"
        "  - registry.redhat.io/\n"
        "exceptions:\n"
        "  - prefix: public.ecr.aws/eks/aws-load-balancer-controller\n"
        "pending_pins: null\n"
    )
    with pytest.raises(ValueError, match="must be a list"):
        cic.load_policy(policy)


def test_empty_pending_pins_list_is_allowed(tmp_path):
    policy = tmp_path / "policy.yaml"
    policy.write_text(
        "compliant_registries:\n"
        "  - registry.redhat.io/\n"
        "exceptions:\n"
        "  - prefix: public.ecr.aws/eks/aws-load-balancer-controller\n"
        "pending_pins: []\n"
    )
    loaded = cic.load_policy(policy)
    assert loaded.pending_pins == []


def test_empty_allowlist_prefix_is_rejected(tmp_path):
    policy = tmp_path / "policy.yaml"
    policy.write_text(
        "compliant_registries: [registry.redhat.io/]\n"
        "exceptions:\n"
        "  - prefix: public.ecr.aws/eks/aws-load-balancer-controller\n"
        "pending_pins:\n"
        "  - prefix: \"\"\n"
    )
    with pytest.raises(ValueError, match="nonempty string"):
        cic.load_policy(policy)


def test_duplicate_policy_keys_are_rejected(tmp_path):
    policy = tmp_path / "policy.yaml"
    policy.write_text(
        "compliant_registries: [registry.redhat.io/]\n"
        "exceptions:\n"
        "  - prefix: public.ecr.aws/karpenter/controller\n"
        "    prefix: public.ecr.aws/aws-cli\n"
        "pending_pins: []\n"
    )
    with pytest.raises(yaml.constructor.ConstructorError, match="duplicate key"):
        cic.load_policy(policy)


def test_other_public_ecr_image_is_noncompliant():
    result = cic.classify_image("public.ecr.aws/aws-cli:latest", POLICY)
    assert result.kind == cic.KIND_NONCOMPLIANT


def test_docker_hub_and_unqualified_helpers_are_noncompliant():
    assert cic.classify_image("docker.io/busybox:latest", POLICY).kind == cic.KIND_NONCOMPLIANT
    assert cic.classify_image("busybox", POLICY).kind == cic.KIND_NONCOMPLIANT
    assert cic.classify_image("quay.io/kiwigrid/k8s-sidecar:1.28.0", POLICY).kind == (
        cic.KIND_NONCOMPLIANT
    )


def test_extract_images_from_pod_spec_and_install_flags():
    manifest = """
        spec:
          containers:
            - name: app
              image: registry.redhat.io/rhel10/grafana:10.3
          initContainers:
            - name: init
              image: "registry.redhat.io/rhel9/valkey-8:9.9"
          args:
            - --external-dns-image registry.redhat.io/edo/external-dns-rhel9:abc
            - --hypershift-image=quay.io/acm-d/rhtap-hypershift-operator@sha256:ff
    """
    images = cic.extract_images(manifest)
    assert "registry.redhat.io/rhel10/grafana:10.3" in images
    assert "registry.redhat.io/rhel9/valkey-8:9.9" in images
    assert "registry.redhat.io/edo/external-dns-rhel9:abc" in images
    assert "quay.io/acm-d/rhtap-hypershift-operator@sha256:ff" in images


def test_extract_images_from_config_reloader_env():
    manifest = """
        spec:
          containers:
            - name: manager
              env:
                - name: CONFIG_RELOADER_IMAGE
                  value: registry.redhat.io/openshift4/ose-prometheus-config-reloader-rhel9:v4.20.0@sha256:abc
                - name: LOG_LEVEL
                  value: debug
    """
    images = cic.extract_images(manifest)
    assert (
        "registry.redhat.io/openshift4/ose-prometheus-config-reloader-rhel9:v4.20.0@sha256:abc"
        in images
    )
    assert "debug" not in images


def test_extract_images_from_list_style_and_thanos_operand():
    manifest = """
apiVersion: v1
kind: Pod
spec:
  containers:
    - image: docker.io/library/nginx:1.27
---
apiVersion: monitoring.thanos.io/v1alpha1
kind: ThanosCompact
spec:
  baseImage: quay.io/thanos/thanos
  version: v0.38.0
"""
    images = cic.extract_images(manifest)
    assert "docker.io/library/nginx:1.27" in images
    assert "quay.io/thanos/thanos:v0.38.0" in images


def test_check_hits_fails_only_outside_the_exception_list():
    hits = [
        cic.ImageHit("registry.redhat.io/rhel10/grafana:10.3", "grafana"),
        cic.ImageHit("public.ecr.aws/karpenter/controller:1.15.1", "karpenter"),
        cic.ImageHit("ghcr.io/external-secrets/external-secrets:v2.14.0", "eso"),
        cic.ImageHit("docker.io/library/nginx:1.27", "new-chart"),
    ]
    violations = cic.check_hits(hits, POLICY)
    assert [hit.image for hit, _ in violations] == ["docker.io/library/nginx:1.27"]


def test_repo_policy_yaml_loads_and_lists_the_aws_exceptions():
    policy = cic.load_policy(cic.DEFAULT_POLICY)
    prefixes = {item.prefix for item in policy.exceptions}
    assert "public.ecr.aws/eks/aws-load-balancer-controller" in prefixes
    assert "public.ecr.aws/karpenter/controller" in prefixes
    assert "public.ecr.aws/aws-observability/aws-sigv4-proxy" in prefixes
    assert not any(p.startswith("public.ecr.aws/aws-cli") for p in prefixes)


def test_shared_vector_uses_cluster_type_overlay():
    vector = cic.CONFIG_ROOT / "shared" / "vector"
    regional = cic.values_files_for(vector, "regional-cluster")
    management = cic.values_files_for(vector, "management-cluster")
    assert [path.name for path in regional] == [
        "values.yaml",
        "values-regional-cluster.yaml",
    ]
    assert [path.name for path in management] == [
        "values.yaml",
        "values-management-cluster.yaml",
    ]


def test_wrapper_discovery_skips_nested_operand_charts():
    wrappers = {path.name for path in cic.wrapper_charts()}
    assert "vector" in wrappers
    assert "loki" in wrappers
    assert "cert-manager" in wrappers
    assert "loki-chart" not in wrappers
    assert "jetstack-chart" not in wrappers


def test_kustomize_helm_charts_include_cert_manager_and_loki_operands():
    extras = cic.kustomize_helm_charts()
    names = {chart.name for chart, _values in extras}
    assert "jetstack-chart" in names
    assert "loki-chart" in names


def test_committed_policy_is_valid_yaml_with_required_keys():
    policy = cic.load_policy(cic.DEFAULT_POLICY)
    assert policy.compliant_registries
    assert policy.exceptions
    assert policy.eks_addons
    for item in policy.exceptions:
        assert item.prefix
        assert item.jira
    for item in policy.pending_pins:
        assert item.prefix
    assert any(item.prefix == "602401143452.dkr.ecr." for item in policy.eks_addons)


def test_helm_template_set_includes_installer_role_stubs():
    joined = " ".join(cic.HELM_TEMPLATE_SET)
    for key in (
        "seaplane-api.installerRole.environmentId",
        "seaplane-api.installerRole.jumpRoleArn",
        "seaplane-api.installerRole.accountAccess.tableArn",
        "seaplane-api.installerRole.accountAccess.tableRegion",
        "seaplane-operator.installerRole.environmentId",
        "seaplane-operator.installerRole.jumpRoleArn",
        "seaplane-operator.installerRole.accountAccess.tableArn",
        "seaplane-operator.installerRole.accountAccess.tableRegion",
    ):
        assert key in joined


def test_kustomize_patches_are_scanned_for_images():
    patch = cic.CONFIG_ROOT / "shared" / "argocd" / "patches" / "haproxy-init-image.yaml"
    images = cic.extract_images(patch.read_text())
    assert any(image.startswith("registry.redhat.io/rhel9/valkey-8") for image in images)


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-v"]))
