"""Rendered coverage and management API installer regression tests."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

from check_network_policies import ROOT, gaps, render


class CoverageTest(unittest.TestCase):
    def test_gate_requires_both_directions_for_actual_workload(self):
        for selector, policy_types, egress, expected in [
            ("fixture", "Ingress, Egress", "[]", set()),
            ("unrelated", "Ingress, Egress", "[]", {"Ingress", "Egress"}),
            ("fixture", "Ingress", "[]", {"Egress"}),
        ]:
            with self.subTest(selector=selector, policy_types=policy_types), tempfile.TemporaryDirectory() as work:
                chart = Path(work) / "application"
                chart.mkdir()
                (chart / "Chart.yaml").write_text("apiVersion: v2\nname: application\nversion: 0.1.0\n")
                (chart / "templates").mkdir()
                (chart / "templates/fixture.yaml").write_text(f"""
apiVersion: apps/v1
kind: Deployment
metadata:
  name: fixture
spec:
  selector:
    matchLabels: {{app: fixture}}
  template:
    metadata:
      labels: {{app: fixture}}
    spec:
      containers:
      - name: fixture
        image: fixture
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: fixture
spec:
  podSelector:
    matchExpressions:
    - {{key: app, operator: In, values: [{selector}]}}
  policyTypes: [{policy_types}]
  ingress: []
  egress: {egress}
""")
                overlay = Path(work) / "ephemeral" / "test-region" / "values.yaml"
                issues = gaps("regional-cluster", render(chart, "regional-cluster", overlay))
                self.assertEqual(issues, {
                    f"regional-cluster application Deployment/fixture {direction} missing"
                    for direction in expected
                })

    def test_kustomize_policy_overrides_same_helm_resource(self):
        with tempfile.TemporaryDirectory() as work:
            chart = Path(work) / "monitoring"
            templates = chart / "templates"
            templates.mkdir(parents=True)
            (chart / "Chart.yaml").write_text("apiVersion: v2\nname: monitoring\nversion: 0.1.0\n")
            (templates / "workload.yaml").write_text("""
apiVersion: apps/v1
kind: Deployment
metadata:
  name: fixture
spec:
  selector:
    matchLabels: {app: fixture}
  template:
    metadata:
      labels: {app: fixture}
    spec:
      containers:
      - name: fixture
        image: fixture
""")
            policy = {
                "apiVersion": "networking.k8s.io/v1",
                "kind": "NetworkPolicy",
                "metadata": {"name": "fixture"},
                "spec": {
                    "podSelector": {"matchLabels": {"app": "fixture"}},
                    "policyTypes": ["Ingress", "Egress"],
                },
            }
            (templates / "policy.yaml").write_text(yaml.safe_dump(policy))
            overlay = Path(work) / "ephemeral" / "test-region" / "values.yaml"
            self.assertEqual(gaps("regional-cluster", render(chart, "regional-cluster", overlay)), set())

            policy["metadata"]["namespace"] = "monitoring"
            policy["spec"]["podSelector"]["matchLabels"]["app"] = "unrelated"
            (chart / "override.yaml").write_text(yaml.safe_dump(policy))
            (chart / "kustomization.yaml").write_text("resources: [override.yaml]\n")
            self.assertEqual(gaps("regional-cluster", render(chart, "regional-cluster", overlay)), {
                "regional-cluster monitoring Deployment/fixture Ingress missing",
                "regional-cluster monitoring Deployment/fixture Egress missing",
            })

            # A local Kustomization in another chart does not create an
            # operand in the root ApplicationSet.
            ordinary = chart.with_name("ordinary")
            chart.rename(ordinary)
            policy["metadata"]["namespace"] = "ordinary"
            (ordinary / "override.yaml").write_text(yaml.safe_dump(policy))
            self.assertEqual(gaps("regional-cluster", render(ordinary, "regional-cluster", overlay)), set())


    def test_resource_list_cannot_hide_workloads(self):
        with tempfile.TemporaryDirectory() as work:
            chart = Path(work) / "application"
            chart.mkdir()
            (chart / "resources.yaml").write_text("""
apiVersion: v1
kind: List
items:
- apiVersion: apps/v1
  kind: Deployment
  metadata:
    name: listed
    namespace: custom
  spec:
    template:
      spec:
        containers:
        - name: fixture
          image: fixture
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: separate
spec:
  template:
    spec:
      containers:
      - name: fixture
        image: fixture
""")
            overlay = Path(work) / "ephemeral" / "test-region" / "values.yaml"
            issues = gaps("regional-cluster", render(chart, "regional-cluster", overlay))
            self.assertEqual(issues, {
                f"regional-cluster {namespace} Deployment/{name} {direction} missing"
                for namespace, name in [("custom", "listed"), ("application", "separate")]
                for direction in ["Ingress", "Egress"]
            })

    def test_omitted_policy_selector_defaults_to_all_pods(self):
        pod, policy = yaml.safe_load_all("""
apiVersion: v1
kind: Pod
metadata:
  name: fixture
  labels:
    app: fixture
spec:
  containers:
  - name: fixture
    image: fixture
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: namespace-policy
spec:
  policyTypes: [Ingress, Egress]
""")
        manifests = [("fixture", pod), ("fixture", policy)]
        self.assertEqual(gaps("management-cluster", manifests), set())

        policy["spec"]["egress"] = [{"ports": [{"port": 443}]}]
        implicit_selector = gaps("management-cluster", manifests)
        self.assertEqual(len(implicit_selector), 1)
        self.assertRegex(next(iter(implicit_selector)), r"NetworkPolicy/namespace-policy Egress broad-")

        policy["spec"]["podSelector"] = {}
        self.assertEqual(gaps("management-cluster", manifests), implicit_selector)

    def test_full_port_range_requires_broad_grant_review(self):
        policy = yaml.safe_load("""
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: fixture
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
  - to:
    - podSelector:
        matchLabels:
          app: peer
""")
        for port, expected in [
            ({"protocol": "TCP"}, 1),
            ({"protocol": "TCP", "port": 1, "endPort": 65535}, 1),
            ({"protocol": "TCP", "port": 2, "endPort": 65535}, 0),
            ({"protocol": "TCP", "port": 1, "endPort": 65534}, 0),
        ]:
            with self.subTest(port=port):
                policy["spec"]["egress"][0]["ports"] = [port]
                issues = gaps("regional-cluster", [("fixture", policy)])
                self.assertEqual(len(issues), expected)

    def test_semantically_empty_namespace_selector_is_a_broad_grant(self):
        policy = yaml.safe_load("""
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: broad
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
  - from:
    - namespaceSelector:
        matchLabels: {}
        matchExpressions: []
    ports:
    - port: 443
""")
        self.assertEqual(len(gaps("management-cluster", [("application", policy)])), 1)

    def test_unscoped_policy_grant_is_reported(self):
        policy = yaml.safe_load("""
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: broad
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
  - to:
    - ipBlock:
        cidr: 0.0.0.0/0
    ports:
    - port: 443
""")
        issues = gaps("management-cluster", [("application", policy)])
        self.assertEqual(len(issues), 1)
        self.assertRegex(next(iter(issues)), r"NetworkPolicy/broad Egress broad-")


class ProvisioningTest(unittest.TestCase):
    def test_buildspec_passes_policy_settings_to_terraform_apply(self):
        policy = {
            "enabled": True,
            "mode": "standard",
            "decision_logs": True,
            "addon_version": "v1.23.3-eksbuild.3",
        }
        deploy = ROOT / "deploy/ephemeral/us-east-1"
        rc_config = deploy / "pipeline-regional-cluster-inputs/terraform.json"
        for script, cluster_type, config in [
            ("rc", "regional", rc_config),
            ("mc", "management", deploy / "pipeline-management-cluster-mc01-inputs/terraform.json"),
        ]:
            with self.subTest(script=script), tempfile.TemporaryDirectory() as work:
                directory = Path(work)
                tf_dir = f"terraform/config/{cluster_type}-cluster"
                (directory / tf_dir).mkdir(parents=True)
                payload = json.loads(config.read_text())
                payload["vpc_cni_network_policy"] = policy
                config_path = directory / "terraform.json"
                config_path.write_text(json.dumps(payload))
                result_path = directory / "applied-policy.json"

                # Keep the actual buildspec and Terraform JSON exporter. Stub
                # AWS, Terraform and unrelated provisioning lookups.
                lib = directory / "scripts/pipeline-common"
                lib.mkdir(parents=True)
                (lib / "lib.sh").write_text("""
preflight_check() { :; }
config_load() { :; }
require_nonempty_vars() { :; }
validate_aws_account_id() { :; }
validate_arn_account() { :; }
print_provision_param_summary() { :; }
use_mc_account() { :; }
build_management_clusters_tf_var() { echo '{}'; }
parseBool() { echo false; }
_resolve_rc_account() { _RESOLVED_RC_ACCOUNT_ID="$REGIONAL_AWS_ACCOUNT_ID"; }
config_path_for_mode() { echo "$FIXTURE_RC_CONFIG"; }
aws() {
    case "$1" in
        configure) ;;
        sts) echo 'fixture fixture fixture' ;;
        *) return 1 ;;
    esac
}
terraform() {
    case "$2" in
        init) ;;
        apply)
            [[ "$1" == "-chdir=$FIXTURE_TF_DIR" ]]
            printf '%s\n' "${TF_VAR_vpc_cni_network_policy:-null}" > "$FIXTURE_APPLIED_POLICY"
            ;;
        *) return 1 ;;
    esac
}
""")
                (lib / "terraform-lib.sh").write_text("""
source "$REAL_TERRAFORM_LIB"
ssm_get_param_with_fallback() {
    case "$2" in
        */dns00/account_id) echo 111111111111 ;;
        *) echo /fixture ;;
    esac
}
tf_wait_for_outputs() { :; }
tf_read_output() { echo fixture; }
tf_validate_outputs() { :; }
""")
                completed = subprocess.run(
                    ["bash", str(ROOT / f"scripts/buildspec/provision-infra-{script}.sh")],
                    cwd=directory,
                    capture_output=True,
                    text=True,
                    env={
                        **os.environ,
                        "DEPLOY_CONFIG_FILE": str(config_path),
                        "FIXTURE_RC_CONFIG": str(rc_config),
                        "FIXTURE_TF_DIR": tf_dir,
                        "FIXTURE_APPLIED_POLICY": str(result_path),
                        "TF_VAR_vpc_cni_network_policy": "{}",
                        "REAL_TERRAFORM_LIB": str(ROOT / "scripts/pipeline-common/terraform-lib.sh"),
                        "IS_DESTROY": "false",
                        "ENVIRONMENT": payload["environment"],
                        "REGIONAL_ID": payload.get("regional_id", "fixture"),
                        "MANAGEMENT_ID": payload.get("management_id", "fixture"),
                        "TARGET_ACCOUNT_ID": "111111111111",
                        "REGIONAL_AWS_ACCOUNT_ID": "111111111111",
                        "TARGET_REGION": "us-east-1",
                        "REPOSITORY_URL": "https://example.com/fixture",
                        "PLATFORM_IMAGE": "fixture",
                        "CHILD_ADMIN_ROLE_NAME": "fixture",
                        "_CENTRAL_AWS_ACCESS_KEY_ID": "fixture",
                        "_CENTRAL_AWS_SECRET_ACCESS_KEY": "fixture",
                        "_CENTRAL_AWS_SESSION_TOKEN": "fixture",
                    },
                )
                self.assertEqual(completed.returncode, 0, completed.stderr)
                self.assertEqual(json.loads(result_path.read_text()), policy)


class IsolationContainerTest(unittest.TestCase):
    def test_only_dedicated_container_receives_kubeconfigs(self):
        wrapper = (ROOT / "scripts/dev/ephemeral-env.sh").read_text()
        start = wrapper.index("check_e2e_kubeconfig_mounts() {")
        end = wrapper.index("cmd_zoa_e2e() {", start)
        harness = """
set -euo pipefail
select_env() { ENV_LINE=fixture; BUILD_ID=abc123; }
get_field() { echo fixture; }
setup_aws_config() { :; }
write_eph_container_config() { _CONTAINER_AWS_FLAGS=; }
die() { echo "$*" >&2; exit 1; }
""" + wrapper[start:end] + "\ncmd_e2e\n"
        for isolation, overlap, engine_status, expected in [
            ("true", False, "0", ["isolation", "regular"]),
            ("true", False, "17", ["isolation"]),
            ("false", False, "0", ["regular"]),
            ("false", True, "0", []),
        ]:
            with self.subTest(isolation=isolation, overlap=overlap, engine_status=engine_status), tempfile.TemporaryDirectory() as work:
                directory = Path(work)
                checkout = directory / "checkout"
                checkout.mkdir()
                for role in ["rc", "mc"]:
                    (directory / f"{role}:fixture.yaml").write_text(f"fixture {role}")
                if overlap:
                    (checkout / "inside.yaml").write_text("fixture rc")
                    (directory / "rc:fixture.yaml").unlink()
                    (directory / "rc:fixture.yaml").symlink_to(checkout / "inside.yaml")
                engine = directory / "container"
                engine.write_text(r"""#!/usr/bin/env python3
import os, stat, sys
from pathlib import Path

args = sys.argv[1:]
work = Path(os.environ["FIXTURE_DIR"])
if args[-1] == "/network-isolation/run":
    role_mounts = [value for value in args if value.endswith(":ro,Z")]
    assert len(role_mounts) == 2
    for role, mount in zip(("rc", "mc"), role_mounts):
        source, target, _ = mount.split(":")
        assert target == f"/tmp/network-isolation-{role}.yaml"
        file = Path(source)
        assert stat.S_IMODE(file.stat().st_mode) == 0o600
        assert file.read_text() == f"fixture {role}"
    (work / "staging").write_text(str(file.parent))
    with (work / "calls").open("a") as calls:
        calls.write("isolation\n")
    sys.exit(int(os.environ["FIXTURE_ENGINE_STATUS"]))

assert args[-1] == "ci/e2e-tests.sh"
assert not any("KUBECONFIG" in value or "network-isolation" in value for value in args)
staging = work / "staging"
assert not staging.exists() or not Path(staging.read_text()).exists()
with (work / "calls").open("a") as calls:
    calls.write("regular\n")
""")
                engine.chmod(0o700)
                p = subprocess.run(
                    ["bash", "-c", harness],
                    capture_output=True,
                    text=True,
                    env={
                        **os.environ,
                        "CONTAINER_ENGINE": str(engine),
                        "FIXTURE_DIR": str(directory),
                        "FIXTURE_ENGINE_STATUS": engine_status,
                        "REPO_ROOT": str(checkout),
                        "RRP_AWS_PROFILES_PRESET": "",
                        "CI_IMAGE": "fixture",
                        "E2E_NETWORK_ISOLATION": isolation,
                        "E2E_RC_KUBECONFIG": str(directory / "rc:fixture.yaml"),
                        "E2E_MC_KUBECONFIG": str(directory / "mc:fixture.yaml"),
                    },
                )
                if overlap:
                    self.assertEqual(p.returncode, 1)
                    self.assertIn("outside directories mounted by the regular E2E container", p.stderr)
                    self.assertFalse((directory / "calls").exists())
                    continue
                self.assertEqual(p.returncode, int(engine_status), p.stderr)
                self.assertEqual((directory / "calls").read_text().splitlines(), expected)
                if isolation == "true":
                    self.assertFalse(Path((directory / "staging").read_text()).exists())


class HyperShiftInstallTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        rendered = subprocess.check_output(
            ["helm", "template", "hypershift", str(ROOT / "argocd/config/management-cluster/hypershift"),
             "--set", "global.cluster_name=fixture"],
            text=True,
        )
        job = next(item for item in yaml.safe_load_all(rendered) if item and item["kind"] == "Job")
        cls.script = job["spec"]["template"]["spec"]["containers"][0]["command"][2]

    def test_cluster_ip_must_be_validated_before_install(self):
        cases = [
            ("172.21.0.7", "172.21.0.7 200", "0", "0", True),
            ("172.21.0.7", "172.21.0.8 200", "0", "0", False),
            ("172.21.0.7", "172.21.0.7 302", "0", "0", False),
            ("172.21.0.7", "", "7", "0", False),
            ("172.21.0.7", "172.21.0.7 200", "0", "1", False),
            ("", "", "0", "0", False),
            ("fd00::7", "fd00::7 200", "0", "0", False),
            ("172.21.0.256", "172.21.0.256 200", "0", "0", False),
            ("172.21.0.7\n172.21.0.8", "", "0", "0", False),
        ]
        for address, remote, curl_exit, install_exit, success in cases:
            with self.subTest(address=address, remote=remote, install_exit=install_exit), tempfile.TemporaryDirectory() as work:
                path = Path(work)
                (path / "token").write_text("fixture")
                (path / "curl").write_text('#!/bin/sh\nprintf "%s" "$MOCK_REMOTE"\nexit "$CURL_EXIT"\n')
                (path / "hypershift").write_text(
                    '#!/bin/sh\nprintf "%s\\n" "$@" > "$INSTALL_ARGS"\nexit "$INSTALL_EXIT"\n'
                )
                (path / "curl").chmod(0o755)
                (path / "hypershift").chmod(0o755)
                args = path / "args"
                script = self.script.replace("/var/run/secrets/kubernetes.io/serviceaccount", work)
                script = script.replace("/tmp/aws", str(path / "aws"))
                result = subprocess.run(
                    ["sh", "-c", script],
                    capture_output=True,
                    env={
                        **os.environ,
                        "PATH": f"{work}:{os.environ['PATH']}",
                        "KUBERNETES_SERVICE_HOST": address,
                        "OIDC_BUCKET_NAME": "fixture",
                        "OIDC_BUCKET_REGION": "us-east-1",
                        "OIDC_WRITER_ROLE_ARN": "",
                        "DNS_ZONE_OPERATOR_ROLE_ARN": "",
                        "MOCK_REMOTE": remote,
                        "CURL_EXIT": curl_exit,
                        "INSTALL_EXIT": install_exit,
                        "INSTALL_ARGS": str(args),
                    },
                )
                self.assertEqual(result.returncode == 0, success, result.stderr)
                if success:
                    argv = args.read_text().splitlines()
                    self.assertEqual(
                        [arg for option, arg in zip(argv, argv[1:]) if option == "--hcp-egress-block-cidrs"],
                        ["10.0.0.0/16", f"{address}/32"],
                    )
                elif install_exit == "0":
                    self.assertFalse(args.exists())


if __name__ == "__main__":
    unittest.main()
