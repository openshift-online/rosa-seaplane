"""Rendered coverage and management API installer regression tests."""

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
