#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.13"
# dependencies = ["PyYAML>=6.0"]
# ///
"""Render the network path chart with synthetic paths and check its isolation."""

import subprocess
import unittest
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
CHART = ROOT / "argocd/config/shared/network-path-probes"
FIXTURE = ROOT / "ci/fixtures/network-path-probes-values.yaml"


class NetworkPathProbeTest(unittest.TestCase):
    def render(self, *args, values=None):
        return subprocess.run(
            ["helm", "template", "network-path-probes", str(CHART), *args],
            cwd=ROOT, input=values, capture_output=True, text=True, check=False,
        )

    def enabled(self, values=None):
        account = "0" * 11 + "1"
        document = yaml.safe_load(FIXTURE.read_text()) if values is None else values
        return self.render("-f", "-", "--set-string", f"global.image_registry_account_id={account}",
                           values=yaml.safe_dump(document))

    def test_disabled_chart_creates_no_resources(self):
        rendered = self.render()
        self.assertEqual(rendered.returncode, 0, rendered.stderr)
        self.assertFalse(rendered.stdout.strip())

    def test_probes_attach_expectation_and_same_destination_control(self):
        rendered = self.enabled()
        self.assertEqual(rendered.returncode, 0, rendered.stderr)
        docs = [doc for doc in yaml.safe_load_all(rendered.stdout) if doc]
        probes = {doc["spec"]["targets"]["staticConfig"]["labels"]["expected"]: doc
                  for doc in docs if doc["kind"] == "Probe"}
        allowed, denied = probes["allow"], probes["deny"]
        self.assertEqual(allowed["spec"]["targets"]["staticConfig"]["static"],
                         denied["spec"]["targets"]["staticConfig"]["static"])
        denied_labels = denied["spec"]["targets"]["staticConfig"]["labels"]
        self.assertEqual(denied_labels["control_path"], "frontend-to-audit-canary")
        self.assertEqual(denied_labels["destination"], allowed["spec"]["targets"]["staticConfig"]["labels"]["destination"])
        self.assertEqual(denied_labels["source_namespace"], denied["metadata"]["namespace"])
        self.assertIn(".example-isolated.svc.cluster.local:9116", denied["spec"]["prober"]["url"])
        self.assertEqual(denied["metadata"]["labels"]["seaplane.openshift.io/network-path-probe"], "true")

    def test_exporter_is_private_and_filter_rewrites_the_query(self):
        rendered = self.enabled()
        self.assertEqual(rendered.returncode, 0, rendered.stderr)
        docs = [doc for doc in yaml.safe_load_all(rendered.stdout) if doc]
        deployments = [doc for doc in docs if doc["kind"] == "Deployment"]
        self.assertEqual(len(deployments), 2)
        for deployment in deployments:
            spec = deployment["spec"]["template"]["spec"]
            self.assertFalse(spec["automountServiceAccountToken"])
            exporter = spec["containers"][0]
            self.assertIn("--web.listen-address=127.0.0.1:9115", exporter["args"])
            self.assertRegex(exporter["image"], r"@sha256:[a-f0-9]{64}$")
        for doc in [doc for doc in docs if doc["kind"] == "ConfigMap"]:
            config = doc["data"]["haproxy.cfg"]
            self.assertIn("{ method GET } { path -m str /probe }", config)
            self.assertIn("-m str example-audit.example-storage.svc.cluster.local:443", config)
            self.assertIn("set-query target=%[var(txn.target)]&module=tcp_connect", config)
        for doc in [doc for doc in docs if doc["kind"] == "NetworkPolicy"]:
            ingress, = doc["spec"]["ingress"]
            allowed_source, = ingress["from"]
            self.assertEqual(allowed_source["namespaceSelector"]["matchLabels"], {"kubernetes.io/metadata.name": "monitoring"})
            self.assertEqual(allowed_source["podSelector"]["matchLabels"], {"app.kubernetes.io/name": "prometheus"})
            _, destination = doc["spec"]["egress"]
            self.assertEqual(destination["ports"], [{"protocol": "TCP", "port": 8443}])
            allowed_destination, = destination["to"]
            self.assertEqual(allowed_destination["namespaceSelector"]["matchLabels"], {"kubernetes.io/metadata.name": "example-storage"})
            self.assertEqual(allowed_destination["podSelector"]["matchLabels"], {"app": "example-audit"})
        for doc in [doc for doc in docs if doc["kind"] == "Service"]:
            port, = doc["spec"]["ports"]
            self.assertEqual(port["port"], 9116)

    def test_enabled_chart_requires_verified_policies_and_digest(self):
        for key, value in (("networkPolicyEnforced", False), ("exporterDigest", "latest")):
            with self.subTest(key=key):
                document = yaml.safe_load(FIXTURE.read_text())
                document["network-path-probes"][key] = value
                rendered = self.enabled(document)
                self.assertNotEqual(rendered.returncode, 0)
                self.assertIn(key, rendered.stderr)

    def test_invalid_controls_and_duplicate_path_ids_fail_render(self):
        for change in (
            {"control": "missing"},
            {"sourceNamespace": "example-frontend"},
            {"destination": {"port": 6443}},
            {"id": "frontend-to-audit-canary"},
        ):
            with self.subTest(change=change):
                document = yaml.safe_load(FIXTURE.read_text())
                denied = document["network-path-probes"]["paths"][1]
                if "destination" in change:
                    change = {"destination": denied["destination"] | change["destination"]}
                denied.update(change)
                rendered = self.enabled(document)
                self.assertNotEqual(rendered.returncode, 0)
                self.assertRegex(rendered.stderr, r"requires an allowed control|duplicate network path")


if __name__ == "__main__":
    unittest.main()
