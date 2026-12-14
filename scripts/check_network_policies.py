#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.13"
# dependencies = ["PyYAML>=6.0"]
# ///
"""Require ingress and egress policy coverage for rendered Argo CD workloads."""

import hashlib
import json
import subprocess
from collections import defaultdict
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
BASELINE = ROOT / "ci/network-policy-gaps.txt"
WORKLOADS = {"Deployment", "DaemonSet", "StatefulSet", "Pod", "ReplicaSet", "Job", "CronJob"}
# Keep in sync with the Kustomize source in argocd-bootstrap/applicationset.yaml.j2.
KUSTOMIZE_OPERANDS = {"argocd", "cert-manager", "loki", "monitoring"}
DESTINATION_NAMESPACES = {
    "seaplane-operator": "seaplane",
    "seaplane-api": "platform-api",
    "ecr-creds-sync": "hypershift",
}


def run(*args):
    return subprocess.run(args, cwd=ROOT, check=True, text=True, stdout=subprocess.PIPE).stdout


def render(application, cluster_type, overlay):
    name = application.name
    namespace = DESTINATION_NAMESPACES.get(name, name)
    manifests = ""
    if (application / "Chart.yaml").exists():
        values = [application / f"values-{cluster_type}.yaml", overlay]
        args = [
            "helm", "template", name, str(application), "--namespace", namespace,
            "--set-string", f"global.cluster_type={cluster_type},global.environment={overlay.parents[1].name}",
            "--set-string", f"global.cluster_name=isolation-check,global.aws_region={overlay.parent.name}",
            "--set-string", f"seaplane-operator.awsRegion={overlay.parent.name}",
            "--set-string", "karpenter.settings.clusterName=isolation-check",
            "--set-string", "aws-load-balancer-controller.clusterName=isolation-check",
            "--set-string", "seaplane-api.authz.tables.policies=fixture-policies",
            "--set-string", "seaplane-api.authz.tables.global=fixture-global",
            "--set-string", "seaplane-api.authz.tables.regional=fixture-regional",
        ]
        for path in values:
            if path.exists():
                args.extend(["-f", str(path)])
        manifests = run(*args)
    if name in KUSTOMIZE_OPERANDS and (application / "kustomization.yaml").exists():
        manifests += "\n---\n" + run("kubectl", "kustomize", "--enable-helm", str(application))
    if not manifests:
        # Argo CD also permits an application directory of plain manifests.
        manifests = "\n---\n".join(
            path.read_text() for path in sorted(application.iterdir()) if path.suffix in {".yaml", ".yml", ".json"}
        )
    effective = {}
    for document in yaml.safe_load_all(manifests):
        if not document:
            continue
        # Argo CD expands unstructured resources whose items field is a list.
        items = document.get("items")
        resources = items if isinstance(items, list) else [document]
        for item in resources:
            metadata = item.get("metadata", {})
            resource_name = metadata.get("name")
            if not resource_name:
                yield namespace, item
                continue
            # The later Kustomize source takes precedence over Helm for the
            # same resource identity within this Application.
            group = item["apiVersion"].rpartition("/")[0]
            key = (group, item["kind"], metadata.get("namespace") or namespace, resource_name)
            effective[key] = item
    yield from ((namespace, item) for item in effective.values())


def matches(selector, labels):
    if any(labels.get(key) != value for key, value in selector.get("matchLabels", {}).items()):
        return False
    for requirement in selector.get("matchExpressions", []):
        key = requirement["key"]
        values = requirement.get("values", [])
        match requirement["operator"]:
            case "In":
                ok = key in labels and labels[key] in values
            case "NotIn":
                ok = key not in labels or labels[key] not in values
            case "Exists":
                ok = key in labels
            case "DoesNotExist":
                ok = key not in labels
            case operator:
                raise ValueError(f"Unknown selector operator {operator}")
        if not ok:
            return False
    return True


def directions(spec):
    return spec.get("policyTypes") or (["Ingress", "Egress"] if spec.get("egress") else ["Ingress"])


def unrestricted(selector):
    return not selector.get("matchLabels") and not selector.get("matchExpressions")


def broad(rule, direction):
    peers = rule.get("from" if direction == "Ingress" else "to") or []
    ports = rule.get("ports") or []
    return (
        not peers
        or any(
            not peer
            or ("namespaceSelector" in peer and unrestricted(peer["namespaceSelector"])
                and unrestricted(peer.get("podSelector", {})))
            or peer.get("ipBlock", {}).get("cidr") in {"0.0.0.0/0", "::/0"}
            for peer in peers
        )
        or not ports
        or any(
            port.get("port") is None or (port.get("port"), port.get("endPort")) == (1, 65535)
            for port in ports
        )
    )


def gaps(cluster_type, manifests):
    policies = defaultdict(list)
    workloads = []
    issues = set()
    for namespace, item in manifests:
        kind = item.get("kind")
        metadata = item.get("metadata", {})
        namespace = metadata.get("namespace") or namespace
        name = metadata.get("name") or metadata.get("generateName")
        if kind == "NetworkPolicy" and item.get("apiVersion") == "networking.k8s.io/v1":
            spec = item["spec"]
            policies[namespace].append(spec)
            for direction in directions(spec):
                for rule in spec.get(direction.lower(), []) or []:
                    if broad(rule, direction):
                        # A review applies to the actual grant, including the selector.
                        grant = [spec.get("podSelector", {}), rule]
                        fingerprint = hashlib.sha256(json.dumps(grant, sort_keys=True).encode()).hexdigest()[:16]
                        issues.add(f"{cluster_type} {namespace} {kind}/{name} {direction} broad-{fingerprint}")
        if kind in WORKLOADS:
            spec = item["spec"]
            if kind == "CronJob":
                spec = spec["jobTemplate"]["spec"]
            pod = item if kind == "Pod" else spec["template"]
            workloads.append((namespace, kind, name, pod))

    for namespace, kind, name, pod in workloads:
        prefix = f"{cluster_type} {namespace} {kind}/{name}"
        if pod["spec"].get("hostNetwork"):
            issues.add(f"{prefix} hostNetwork")
            continue
        labels = pod.get("metadata", {}).get("labels", {})
        selected = {
            direction
            for policy in policies[namespace]
            if matches(policy.get("podSelector", {}), labels)
            for direction in directions(policy)
        }
        for direction in {"Ingress", "Egress"} - selected:
            issues.add(f"{prefix} {direction} missing")
    return issues


def render_gaps():
    scopes = defaultdict(set)
    config = ROOT / "argocd/config"
    for cluster_dir in sorted(config.glob("*-cluster")):
        cluster_type = cluster_dir.name
        overlays = sorted((ROOT / "deploy").glob(f"*/*/argocd-values-{cluster_type}.yaml"))
        if not overlays:
            raise ValueError(f"No rendered overlays for {cluster_type}")
        applications = sorted(p for directory in (cluster_dir, config / "shared") for p in directory.iterdir() if p.is_dir())
        for overlay in overlays:
            # Analyze a whole cluster at once so a policy from a shared chart can
            # select workloads rendered by a different Application.
            issues = gaps(cluster_type, (
                result for application in applications for result in render(application, cluster_type, overlay)
            ))
            for issue in issues:
                scopes[issue].add(overlay.parent.relative_to(ROOT / "deploy").as_posix())
    return {f"{issue} @ {','.join(sorted(overlays))}" for issue, overlays in scopes.items()}


def main():
    allowed = {
        line for line in BASELINE.read_text().splitlines()
        if line and not line.startswith("#")
    }
    found = render_gaps()
    for issue in sorted(found - allowed):
        print(f"Unreviewed NetworkPolicy gap: {issue}")
    for issue in sorted(allowed - found):
        print(f"Remove resolved NetworkPolicy gap: {issue}")
    return int(allowed != found)


if __name__ == "__main__":
    raise SystemExit(main())
