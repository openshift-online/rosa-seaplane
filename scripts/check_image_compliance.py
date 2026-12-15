#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.13"
# dependencies = [
#     "PyYAML>=6.0",
#     ]
# ///
"""Fail if a container image is not a Red Hat / first-party pin or allowlisted.

See ci/image-exceptions.yaml.

Default mode helm-templates GitOps wrapper charts (plus Kustomize helmCharts
operands) so unit-tests catch a bad pin without a cluster. Helm test hooks
are skipped so unused chart test images do not count as deployed.

`--from-pods-json` classifies images actually present on RC/MC nodes after
e2e (pod spec + status). First-party ECR matching then uses `--account-id`
plus any 12-digit ECR repository named `rosa-seaplane-*` (image-registry
account, not only RC/MC).
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_POLICY = REPO_ROOT / "ci/image-exceptions.yaml"
CONFIG_ROOT = REPO_ROOT / "argocd/config"
SCOPES = ("shared", "regional-cluster", "management-cluster")
# Helm --set-string injects this stub; first-party ECR must be that account.
LINT_AWS_ACCOUNT_ID = "123456789012"

# Keep in sync with Makefile HELM_LINT_SET, plus --set-string for account IDs
# (Helm parses --set integers) and clusterName stubs the ALB/Karpenter charts
# require before they will render.
HELM_TEMPLATE_SET: list[str] = [
    "--set",
    "global.aws_region=us-east-1",
    "--set-string",
    f"global.aws_account_id={LINT_AWS_ACCOUNT_ID}",
    "--set",
    "global.environment=lint",
    "--set",
    "global.cluster_name=lint",
    "--set-string",
    f"global.image_registry_account_id={LINT_AWS_ACCOUNT_ID}",
    "--set",
    "seaplane-api.authz.tables.policies=lint-policies",
    "--set",
    "seaplane-api.authz.tables.global=lint-global",
    "--set",
    "seaplane-api.authz.tables.regional=lint-regional",
    "--set-string",
    "seaplane-api.installerRole.environmentId=lint",
    "--set-string",
    "seaplane-api.installerRole.jumpRoleArn=arn:aws:iam::111111111111:role/lint-jump",
    "--set-string",
    "seaplane-api.installerRole.accountAccess.tableArn=arn:aws:dynamodb:us-east-1:111111111111:table/lint",
    "--set-string",
    "seaplane-api.installerRole.accountAccess.tableRegion=us-east-1",
    "--set",
    "seaplane-operator.awsRegion=us-east-1",
    "--set",
    "seaplane-operator.baseDomain=lint.example.com",
    "--set-string",
    "seaplane-operator.installerRole.environmentId=lint",
    "--set-string",
    "seaplane-operator.installerRole.jumpRoleArn=arn:aws:iam::111111111111:role/lint-jump",
    "--set-string",
    "seaplane-operator.installerRole.accountAccess.tableArn=arn:aws:dynamodb:us-east-1:111111111111:table/lint",
    "--set-string",
    "seaplane-operator.installerRole.accountAccess.tableRegion=us-east-1",
    "--set",
    "karpenter.settings.clusterName=lint",
    "--set",
    "aws-load-balancer-controller.clusterName=lint",
]

IMAGE_FLAG_RE = re.compile(r"--[A-Za-z0-9-]*image[= ](\S+)")
FIRST_PARTY_UNQUALIFIED_RE = re.compile(r"^rosa-seaplane-[a-z0-9-]+([:@]|$)")
# Product images live in the image-registry account, which is not RC/MC.
FIRST_PARTY_ECR_REPO_RE = re.compile(
    r"^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/"
    r"rosa-seaplane-[a-z0-9-]+([:@]|$)"
)
PULL_PREFIXES = ("docker-pullable://", "docker://", "containerd://")


class _UniqueKeyLoader(yaml.SafeLoader):
    """SafeLoader that rejects duplicate mapping keys."""


def _no_dup_keys(loader, node, deep=False):
    mapping = {}
    for key_node, value_node in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in mapping:
            raise yaml.constructor.ConstructorError(
                None,
                None,
                f"duplicate key {key!r} in mapping",
                key_node.start_mark,
            )
        mapping[key] = loader.construct_object(value_node, deep=deep)
    return mapping


_UniqueKeyLoader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _no_dup_keys
)

KIND_COMPLIANT = "compliant"
KIND_EXCEPTION = "exception"
KIND_ADDON = "addon"
KIND_PENDING = "pending"
KIND_FIRST_PARTY = "first-party"
KIND_NONCOMPLIANT = "noncompliant"


@dataclass(frozen=True)
class AllowPrefix:
    prefix: str
    jira: str = ""
    reason: str = ""


@dataclass
class Policy:
    compliant_registries: list[str] = field(default_factory=list)
    exceptions: list[AllowPrefix] = field(default_factory=list)
    eks_addons: list[AllowPrefix] = field(default_factory=list)
    pending_pins: list[AllowPrefix] = field(default_factory=list)


@dataclass(frozen=True)
class ImageHit:
    image: str
    source: str


@dataclass(frozen=True)
class Classification:
    image: str
    kind: str
    matched: str = ""


def fail(msg: str) -> None:
    print(f"❌ {msg}")


def warn(msg: str) -> None:
    print(f"⚠️  {msg}")


def ok(msg: str) -> None:
    print(f"✅ {msg}")


def load_policy(path: Path) -> Policy:
    with path.open() as handle:
        data = yaml.load(handle, Loader=_UniqueKeyLoader) or {}
    registries = [
        _require_prefix(item, "compliant_registries")
        for item in _require_list(data, "compliant_registries")
    ]
    exceptions = [
        _allow_prefix(item, "exceptions")
        for item in _require_list(data, "exceptions")
    ]
    pending = [
        _allow_prefix(item, "pending_pins")
        for item in _require_list(data, "pending_pins")
    ]
    addons = [
        _allow_prefix(item, "eks_addons")
        for item in _require_list(data, "eks_addons")
    ]
    return Policy(
        compliant_registries=registries,
        exceptions=exceptions,
        eks_addons=addons,
        pending_pins=pending,
    )


def _require_list(data: dict[str, Any], key: str) -> list[Any]:
    # Missing key → empty list. Explicit null / scalar is not a list.
    if key not in data:
        return []
    value = data[key]
    if not isinstance(value, list):
        raise ValueError(f"{key} must be a list")
    return value


def _require_prefix(value: Any, where: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"{where} prefix must be a nonempty string")
    return value.strip()


def _allow_prefix(item: Any, where: str) -> AllowPrefix:
    if isinstance(item, str):
        return AllowPrefix(prefix=_require_prefix(item, where))
    if not isinstance(item, dict):
        raise ValueError(f"{where} entry must be a string or mapping with prefix")
    prefix = item.get("prefix")
    if not isinstance(prefix, str) or not prefix.strip():
        raise ValueError(f"{where} prefix must be a nonempty string")
    jira = item.get("jira") or ""
    reason = item.get("reason") or ""
    if jira is not None and not isinstance(jira, str):
        raise ValueError(f"{where} jira must be a string")
    if reason is not None and not isinstance(reason, str):
        raise ValueError(f"{where} reason must be a string")
    return AllowPrefix(prefix=prefix.strip(), jira=str(jira), reason=str(reason))


def repo_prefix_matches(image: str, prefix: str) -> bool:
    """True when image is exactly prefix, or prefix plus a tag or digest.

    `public.ecr.aws/aws-observability/aws-sigv4-proxy-debug` must not match
    the `.../aws-sigv4-proxy` exception.
    """
    if not prefix:
        return False
    return (
        image == prefix
        or image.startswith(prefix + ":")
        or image.startswith(prefix + "@")
    )


def normalize_image(raw: str) -> str:
    image = raw.strip().strip("\"'")
    for prefix in PULL_PREFIXES:
        if image.startswith(prefix):
            image = image[len(prefix) :]
            break
    image = image.rstrip("\\").rstrip(",").strip()
    if image.startswith("sha256:"):
        return ""
    return image


def addon_prefix_matches(image: str, prefix: str) -> bool:
    """Registry-style prefixes (trailing / or .) use startswith; else repo boundary."""
    if not prefix:
        return False
    if prefix.endswith("/") or prefix.endswith("."):
        return image.startswith(prefix)
    return repo_prefix_matches(image, prefix)


def ecr_pattern(account_ids: list[str]) -> re.Pattern[str]:
    valid = [aid for aid in account_ids if re.fullmatch(r"[0-9]{12}", aid)]
    if not valid:
        return re.compile(r"(?!x)x")
    joined = "|".join(re.escape(aid) for aid in valid)
    return re.compile(rf"^({joined})\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/")


def classify_image(
    image: str,
    policy: Policy,
    *,
    account_ids: list[str] | None = None,
) -> Classification:
    image = normalize_image(image)
    if not image or image in ("-", "null"):
        return Classification(image=image, kind=KIND_COMPLIANT, matched="empty")

    for registry in policy.compliant_registries:
        if image.startswith(registry):
            return Classification(image=image, kind=KIND_COMPLIANT, matched=registry)

    ids = account_ids if account_ids is not None else [LINT_AWS_ACCOUNT_ID]
    if ecr_pattern(ids).match(image):
        return Classification(image=image, kind=KIND_FIRST_PARTY, matched="account-ecr")

    if FIRST_PARTY_ECR_REPO_RE.match(image):
        return Classification(
            image=image, kind=KIND_FIRST_PARTY, matched="rosa-seaplane-ecr"
        )

    if FIRST_PARTY_UNQUALIFIED_RE.match(image):
        return Classification(
            image=image, kind=KIND_FIRST_PARTY, matched="rosa-seaplane"
        )

    for item in policy.exceptions:
        if repo_prefix_matches(image, item.prefix):
            return Classification(image=image, kind=KIND_EXCEPTION, matched=item.prefix)

    for item in policy.eks_addons:
        if addon_prefix_matches(image, item.prefix):
            return Classification(image=image, kind=KIND_ADDON, matched=item.prefix)

    for item in policy.pending_pins:
        if repo_prefix_matches(image, item.prefix):
            return Classification(image=image, kind=KIND_PENDING, matched=item.prefix)

    return Classification(image=image, kind=KIND_NONCOMPLIANT)


def _compose_named_image(spec: dict[str, Any]) -> str:
    registry = spec.get("registry") or ""
    repository = spec.get("repository") or ""
    tag = spec.get("tag") or ""
    sha = spec.get("sha") or ""
    if not isinstance(repository, str) or not repository:
        return ""
    name = f"{registry.rstrip('/')}/{repository}" if registry else repository
    if isinstance(tag, str) and tag:
        composed = f"{name}:{tag}"
    else:
        composed = name
    if isinstance(sha, str) and sha and "@sha256:" not in composed:
        digest = sha if sha.startswith("sha256:") else f"sha256:{sha}"
        composed = f"{composed}@{digest}"
    return composed


def _images_from_obj(obj: Any) -> set[str]:
    found: set[str] = set()
    if isinstance(obj, dict):
        image = obj.get("image")
        if isinstance(image, str):
            found.add(normalize_image(image))
        elif isinstance(image, dict):
            composed = _compose_named_image(image)
            if composed:
                found.add(normalize_image(composed))
        env_name = obj.get("name")
        env_value = obj.get("value")
        if (
            isinstance(env_name, str)
            and env_name.endswith("_IMAGE")
            and isinstance(env_value, str)
            and env_value.strip()
        ):
            found.add(normalize_image(env_value))
        base = obj.get("baseImage")
        version = obj.get("version")
        if isinstance(base, str) and base.strip():
            base = normalize_image(base)
            if isinstance(version, str) and version.strip() and ":" not in base and "@" not in base:
                found.add(normalize_image(f"{base}:{version.strip()}"))
            else:
                found.add(base)
        for value in obj.values():
            found.update(_images_from_obj(value))
    elif isinstance(obj, list):
        for item in obj:
            found.update(_images_from_obj(item))
    return found


def extract_images(manifest: str) -> set[str]:
    found: set[str] = set()
    try:
        for document in yaml.safe_load_all(manifest):
            found.update(_images_from_obj(document))
    except yaml.YAMLError:
        pass
    for line in manifest.splitlines():
        for flag in IMAGE_FLAG_RE.findall(line):
            found.add(normalize_image(flag))
    found.discard("")
    return found


def wrapper_charts(config_root: Path = CONFIG_ROOT) -> list[Path]:
    charts: list[Path] = []
    for scope in SCOPES:
        scope_dir = config_root / scope
        if not scope_dir.is_dir():
            continue
        for app in sorted(scope_dir.iterdir()):
            if (app / "Chart.yaml").is_file():
                charts.append(app)
    return charts


def kustomize_helm_charts(config_root: Path = CONFIG_ROOT) -> list[tuple[Path, Path]]:
    """Return (chart_dir, values_file) for helmCharts in Kustomize operands."""
    extra: list[tuple[Path, Path]] = []
    for kust in sorted(config_root.rglob("kustomization.yaml")):
        data = yaml.safe_load(kust.read_text()) or {}
        charts = data.get("helmCharts") or []
        if not charts:
            continue
        chart_home = kust.parent / str(data.get("helmGlobals", {}).get("chartHome") or ".")
        for item in charts:
            name = item.get("name")
            values = item.get("valuesFile")
            if not name:
                continue
            chart_dir = (chart_home / name).resolve()
            values_file = (kust.parent / values).resolve() if values else None
            extra.append((chart_dir, values_file))
    return extra


def cluster_types_for(chart_dir: Path) -> list[str]:
    try:
        rel = chart_dir.relative_to(CONFIG_ROOT)
    except ValueError:
        return ["lint"]
    scope = rel.parts[0] if rel.parts else ""
    if scope == "shared":
        return ["regional-cluster", "management-cluster"]
    if scope in SCOPES:
        return [scope]
    return ["lint"]


def values_files_for(chart_dir: Path, cluster_type: str) -> list[Path]:
    files: list[Path] = []
    default_values = chart_dir / "values.yaml"
    if default_values.is_file():
        files.append(default_values)
    overlay = chart_dir / f"values-{cluster_type}.yaml"
    if overlay.is_file():
        files.append(overlay)
    return files


def helm_template(
    chart_dir: Path,
    *,
    cluster_type: str,
    values_files: list[Path],
    helm_bin: str,
) -> str:
    cmd = [
        helm_bin,
        "template",
        "seaplane-lint",
        str(chart_dir),
        "--skip-tests",
        "--set",
        f"global.cluster_type={cluster_type}",
        *HELM_TEMPLATE_SET,
    ]
    for path in values_files:
        cmd.extend(["-f", str(path)])
    proc = subprocess.run(cmd, capture_output=True, text=True, cwd=REPO_ROOT)
    if proc.returncode != 0:
        raise RuntimeError(
            f"helm template failed for {chart_dir} (cluster_type={cluster_type}):\n"
            f"{proc.stderr.strip() or proc.stdout.strip()}"
        )
    return proc.stdout


def collect_rendered_images(helm_bin: str) -> list[ImageHit]:
    hits: dict[str, ImageHit] = {}

    def add(image: str, source: str) -> None:
        image = normalize_image(image)
        if not image:
            return
        existing = hits.get(image)
        if existing is None:
            hits[image] = ImageHit(image=image, source=source)
            return
        if source not in existing.source:
            hits[image] = ImageHit(image=image, source=f"{existing.source}; {source}")

    for chart in wrapper_charts():
        for cluster_type in cluster_types_for(chart):
            files = values_files_for(chart, cluster_type)
            label = f"{chart.relative_to(REPO_ROOT)} cluster_type={cluster_type}"
            if files:
                label += " values=" + ",".join(path.name for path in files)
            manifest = helm_template(
                chart,
                cluster_type=cluster_type,
                values_files=files,
                helm_bin=helm_bin,
            )
            for image in extract_images(manifest):
                add(image, label)

    for chart_dir, values_file in kustomize_helm_charts():
        if not chart_dir.is_dir():
            raise RuntimeError(f"kustomize helmChart missing: {chart_dir}")
        files = [values_file] if values_file and values_file.is_file() else []
        label = f"{chart_dir.relative_to(REPO_ROOT)} (kustomize helmChart)"
        manifest = helm_template(
            chart_dir,
            cluster_type="lint",
            values_files=files,
            helm_bin=helm_bin,
        )
        for image in extract_images(manifest):
            add(image, label)

    for patch in sorted(CONFIG_ROOT.rglob("patches/*.yaml")):
        label = f"{patch.relative_to(REPO_ROOT)} (kustomize patch)"
        for image in extract_images(patch.read_text()):
            add(image, label)

    return sorted(hits.values(), key=lambda hit: hit.image)


def images_from_pod_list(doc: Any, source: str) -> list[ImageHit]:
    """Unique images from a kubectl get pods -A JSON list (spec + status)."""
    hits: dict[str, ImageHit] = {}
    items = doc.get("items") if isinstance(doc, dict) else None
    if not isinstance(items, list):
        return []

    def add(image: str, label: str) -> None:
        image = normalize_image(image)
        if not image:
            return
        existing = hits.get(image)
        if existing is None:
            hits[image] = ImageHit(image=image, source=label)
            return
        if label not in existing.source:
            hits[image] = ImageHit(image=image, source=f"{existing.source}; {label}")

    for pod in items:
        if not isinstance(pod, dict):
            continue
        meta = pod.get("metadata") if isinstance(pod.get("metadata"), dict) else {}
        spec = pod.get("spec") if isinstance(pod.get("spec"), dict) else {}
        status = pod.get("status") if isinstance(pod.get("status"), dict) else {}
        ns = meta.get("namespace") or ""
        name = meta.get("name") or ""
        node = spec.get("nodeName") or ""
        label = f"{source} {ns}/{name}".strip()
        if node:
            label += f" node={node}"
        containers: list[Any] = []
        for key in ("initContainers", "containers", "ephemeralContainers"):
            val = spec.get(key)
            if isinstance(val, list):
                containers.extend(val)
        for key in (
            "initContainerStatuses",
            "containerStatuses",
            "ephemeralContainerStatuses",
        ):
            val = status.get(key)
            if isinstance(val, list):
                containers.extend(val)
        for container in containers:
            if not isinstance(container, dict):
                continue
            for key in ("image", "imageID"):
                raw = container.get(key)
                if isinstance(raw, str):
                    add(raw, label)
    return sorted(hits.values(), key=lambda hit: hit.image)


def check_hits(
    hits: list[ImageHit],
    policy: Policy,
    *,
    account_ids: list[str] | None = None,
) -> list[tuple[ImageHit, Classification]]:
    violations: list[tuple[ImageHit, Classification]] = []
    for hit in hits:
        classification = classify_image(hit.image, policy, account_ids=account_ids)
        if classification.kind == KIND_NONCOMPLIANT:
            violations.append((hit, classification))
    return violations


def require_helm() -> str:
    helm_bin = shutil.which("helm")
    if not helm_bin:
        raise SystemExit(
            "helm is required for image compliance (install Helm, or run in the CI image)"
        )
    return helm_bin


KIND_MARK = {
    KIND_COMPLIANT: "OK ",
    KIND_FIRST_PARTY: "OK ",
    KIND_EXCEPTION: "EXC",
    KIND_ADDON: "ADD",
    KIND_PENDING: "PEN",
    KIND_NONCOMPLIANT: "BAD",
}


def report_hits(
    hits: list[ImageHit],
    policy: Policy,
    *,
    account_ids: list[str] | None = None,
    empty_message: str,
) -> int:
    if not hits:
        fail(empty_message)
        return 1

    by_kind: dict[str, list[ImageHit]] = {}
    for hit in hits:
        kind = classify_image(hit.image, policy, account_ids=account_ids).kind
        by_kind.setdefault(kind, []).append(hit)

    for hit in hits:
        classification = classify_image(hit.image, policy, account_ids=account_ids)
        mark = KIND_MARK[classification.kind]
        extra = f" ({classification.matched})" if classification.matched else ""
        print(f"  [{mark}] {hit.image}{extra}")
        print(f"         {hit.source}")

    violations = check_hits(hits, policy, account_ids=account_ids)
    pending = by_kind.get(KIND_PENDING, [])
    excepted = by_kind.get(KIND_EXCEPTION, [])
    addons = by_kind.get(KIND_ADDON, [])

    print("")
    ok(
        f"{len(hits)} unique images "
        f"({len(by_kind.get(KIND_COMPLIANT, [])) + len(by_kind.get(KIND_FIRST_PARTY, []))} compliant, "
        f"{len(excepted)} exception, {len(addons)} eks-addon, {len(pending)} pending)"
    )

    unused_pending = [
        item.prefix
        for item in policy.pending_pins
        if not any(repo_prefix_matches(hit.image, item.prefix) for hit in pending)
    ]
    for prefix in unused_pending:
        warn(
            f"pending_pins prefix {prefix} did not match any image — "
            "remove it from ci/image-exceptions.yaml"
        )

    if violations:
        print("")
        fail(
            "non-compliant image(s) are not on the exception list "
            "(ci/image-exceptions.yaml). Pin a Red Hat / first-party image, "
            "or add a ROSAENG written exception."
        )
        for hit, _classification in violations:
            print(f"   {hit.image}")
            print(f"      from {hit.source}")
        return 1

    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--policy",
        type=Path,
        default=DEFAULT_POLICY,
        help="Allowlist YAML (default: ci/image-exceptions.yaml)",
    )
    parser.add_argument(
        "--from-pods-json",
        action="append",
        type=Path,
        default=[],
        help="kubectl get pods -A JSON dump (repeatable). Skips helm template.",
    )
    parser.add_argument(
        "--account-id",
        action="append",
        default=[],
        help="12-digit AWS account whose ECR is first-party (repeatable; live dumps).",
    )
    args = parser.parse_args(argv)

    policy_path = args.policy
    if not policy_path.is_file():
        fail(f"missing policy {policy_path}")
        return 1

    try:
        policy = load_policy(policy_path)
    except (ValueError, yaml.YAMLError) as err:
        fail(f"invalid policy {policy_path}: {err}")
        return 1
    if not policy.exceptions:
        fail(f"{policy_path} has no exceptions[]; AWS written exceptions are required")
        return 1

    account_ids = [aid.strip() for aid in args.account_id if aid and aid.strip()]
    live = bool(args.from_pods_json)
    title = "Cluster image compliance" if live else "GitOps image compliance"
    print(f"=== {title} ===")
    print(
        f"policy: {policy_path.relative_to(REPO_ROOT) if policy_path.is_relative_to(REPO_ROOT) else policy_path}"
    )

    if live:
        hits: list[ImageHit] = []
        merged: dict[str, ImageHit] = {}
        for path in args.from_pods_json:
            if not path.is_file():
                fail(f"missing pods JSON {path}")
                return 1
            try:
                doc = json.loads(path.read_text())
            except json.JSONDecodeError as err:
                fail(f"invalid pods JSON {path}: {err}")
                return 1
            for hit in images_from_pod_list(doc, str(path)):
                existing = merged.get(hit.image)
                if existing is None:
                    merged[hit.image] = hit
                elif hit.source not in existing.source:
                    merged[hit.image] = ImageHit(
                        image=hit.image,
                        source=f"{existing.source}; {hit.source}",
                    )
        hits = sorted(merged.values(), key=lambda hit: hit.image)
        return report_hits(
            hits,
            policy,
            account_ids=account_ids,
            empty_message="pod dump produced no container images — check cluster access",
        )

    helm_bin = require_helm()
    try:
        hits = collect_rendered_images(helm_bin)
    except RuntimeError as err:
        fail(str(err))
        return 1

    return report_hits(
        hits,
        policy,
        empty_message="helm template produced no container images — check chart discovery",
    )


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
