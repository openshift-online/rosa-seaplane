"""Rebuild vendored Helm charts when a component PR overrides its image.

Wrapper charts pin a git commit in ``Chart.sources.yaml`` and deploy the
matching ``charts/<name>-<version>.tgz``. An image-tag override does not
change that archive, so a PR's chart edits never reach the ephemeral cluster.

After provision overrides are merged, charts whose override target lives in
the wrapper directory are refreshed from the component PR:

- Git sources for that repo: ``revision`` becomes the PR commit, the
  ``.tgz`` is rebuilt, and ``Chart.sources.sha256`` is rewritten.
- OCI sources (``oci://``): the chart ref becomes ``oci://<image repo>`` at
  the PR image tag, which is the PR-built chart published with the image.
"""

from __future__ import annotations

import gzip
import hashlib
import importlib.util
import logging
import os
import re
import subprocess
import sys
import tempfile
from collections.abc import Mapping, Sequence
from pathlib import Path, PurePosixPath

import yaml

log = logging.getLogger(__name__)

_SHA = re.compile(r"[0-9a-f]{40}")
_GITHUB_REPO = re.compile(r"(?:https?://github\.com/|git@github\.com:)([^/\s]+)/([^/\s]+?)(?:\.git)?/?$")
_SLUG = re.compile(r"[\w.-]+/[\w.-]+")


def github_slug(value: str) -> str | None:
    """Return ``owner/name`` for a GitHub URL or slug, or None."""
    text = value.strip()
    if not text:
        return None
    match = _GITHUB_REPO.fullmatch(text)
    if match:
        return f"{match.group(1)}/{match.group(2)}".lower()
    bare = text.removesuffix(".git")
    if _SLUG.fullmatch(bare):
        return bare.lower()
    return None


def component_pr(env: Mapping[str, str]) -> tuple[str, str] | None:
    """Return ``(owner/name, sha)`` for the component PR under test.

    ``COMPONENT_PR_REPOSITORY`` and ``COMPONENT_PR_SHA`` win. Otherwise the
    Prow job identity (``REPO_OWNER``, ``REPO_NAME``, ``PULL_PULL_SHA``) is
    used. Anything that is not a full commit SHA is ignored so branch jobs
    keep the pinned charts.
    """
    sha = (env.get("COMPONENT_PR_SHA") or env.get("PULL_PULL_SHA") or "").strip().lower()
    if not _SHA.fullmatch(sha):
        return None
    raw = (env.get("COMPONENT_PR_REPOSITORY") or "").strip()
    if not raw:
        owner = (env.get("REPO_OWNER") or "").strip()
        name = (env.get("REPO_NAME") or "").strip()
        if owner and name:
            raw = f"{owner}/{name}"
    slug = github_slug(raw)
    if slug is None:
        return None
    return slug, sha


def chart_dir_for_target(work_dir: Path, target: str) -> Path | None:
    """Return the wrapper chart dir containing ``target``, if it vendors sources."""
    root = work_dir.resolve()
    current = (root / target).resolve()
    if not current.is_relative_to(root):
        raise ValueError(f"Override target escapes repo root: {target}")
    if current.is_file():
        current = current.parent
    while True:
        if (current / "Chart.sources.yaml").is_file():
            return current
        if current == root:
            return None
        current = current.parent


def image_ref_from_override(data: object) -> tuple[str, str] | None:
    """Return the last ``image.repository`` / ``image.tag`` pair in a fragment."""
    found: tuple[str, str] | None = None

    def walk(node: object) -> None:
        nonlocal found
        if isinstance(node, dict):
            image = node.get("image")
            if isinstance(image, dict) and image.get("repository") and image.get("tag"):
                found = (str(image["repository"]), str(image["tag"]))
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for item in node:
                walk(item)

    walk(data)
    return found


def refresh_component_charts(
    work_dir: Path,
    overrides: Sequence[tuple[str, str]],
    env: Mapping[str, str] | None = None,
) -> list[Path]:
    """Refresh vendored charts touched by component image overrides.

    ``overrides`` is the provision override list ``(repo-relative target, override file)``.
    Returns the chart directories that were rebuilt or retargeted.
    """
    if not overrides:
        return []
    pr = component_pr(os.environ if env is None else env)
    if pr is None:
        return []
    slug, sha = pr

    grouped: dict[Path, list[str]] = {}
    for target, override_file in overrides:
        chart_dir = chart_dir_for_target(work_dir, target)
        if chart_dir is None:
            continue
        grouped.setdefault(chart_dir, []).append(override_file)

    refreshed: list[Path] = []
    for chart_dir, override_files in grouped.items():
        image = _image_from_files(override_files)
        if refresh_chart_dir(work_dir, chart_dir, slug, sha, image):
            refreshed.append(chart_dir)
    return refreshed


def refresh_chart_dir(
    work_dir: Path,
    chart_dir: Path,
    slug: str,
    sha: str,
    image: tuple[str, str] | None,
) -> bool:
    """Update one wrapper chart from ``slug@sha``. Returns whether it changed."""
    source_file = chart_dir / "Chart.sources.yaml"
    meta = yaml.safe_load(source_file.read_text()) or {}
    sources = meta.get("sources") or []
    git_hits = []
    oci_hits = []
    for source in sources:
        repository = str(source.get("repository") or "")
        if repository.startswith("oci://"):
            oci_hits.append(source)
        elif github_slug(repository) == slug:
            git_hits.append(source)
    if not git_hits and not oci_hits:
        return False
    if git_hits and oci_hits:
        raise RuntimeError(
            f"{chart_dir} mixes git and OCI chart sources; refresh supports one distribution per chart"
        )

    chart_file = chart_dir / "Chart.yaml"
    chart_meta = yaml.safe_load(chart_file.read_text()) or {}
    if git_hits:
        for source in git_hits:
            _retarget_git_source(chart_dir, chart_meta, source, sha)
        _dump_yaml(chart_file, chart_meta)
        _dump_yaml(source_file, meta)
        log.info("Rebuilding vendored chart %s from %s@%s", chart_dir.name, slug, sha)
        _run_vendor(work_dir, chart_dir)
        return True

    if image is None:
        raise RuntimeError(
            f"{chart_dir.name} vendors an OCI chart, but the image override has no "
            "image.repository and image.tag to publish as the PR chart ref"
        )
    repository, tag = _pr_chart_ref(image)
    for source in oci_hits:
        _retarget_oci_source(chart_meta, source, repository, tag)
    _dump_yaml(chart_file, chart_meta)
    _dump_yaml(source_file, meta)
    _sync_lock(work_dir, chart_dir, chart_meta.get("dependencies") or [])
    _prune_archives(chart_dir, chart_meta.get("dependencies") or [])
    log.info("Pointing OCI chart %s at %s:%s", chart_dir.name, repository, tag)
    return True


def _image_from_files(override_files: Sequence[str]) -> tuple[str, str] | None:
    found: tuple[str, str] | None = None
    for override_file in override_files:
        path = Path(override_file)
        if not path.is_file():
            continue
        data = yaml.safe_load(path.read_text()) or {}
        found = image_ref_from_override(data) or found
    return found


def _retarget_git_source(chart_dir: Path, chart_meta: dict, source: dict, sha: str) -> None:
    repository = str(source["repository"])
    chart_path = _validate_chart_path(str(source.get("chartPath") or ""))
    name = str(source.get("name") or "")
    upstream = _read_upstream_chart_yaml(repository, sha, chart_path)
    if str(upstream.get("name") or "") != name:
        raise RuntimeError(
            f"PR chart {chart_path} is {upstream.get('name')!r}, expected {name!r}"
        )
    version = str(upstream.get("version") or "")
    if not version:
        raise RuntimeError(f"PR chart {chart_path} at {sha} has no version")
    source["revision"] = sha
    source["version"] = version
    _set_dependency(chart_meta, name, version=version)
    log.info(
        "Vendored chart %s/%s will be packaged from %s at %s",
        chart_dir.name,
        name,
        github_slug(repository) or "git",
        sha,
    )


def _retarget_oci_source(chart_meta: dict, source: dict, repository: str, tag: str) -> None:
    name = str(source.get("name") or "")
    source["repository"] = repository
    source["revision"] = tag
    source["version"] = tag
    _set_dependency(chart_meta, name, version=tag, repository=repository)


def _pr_chart_ref(image: tuple[str, str]) -> tuple[str, str]:
    repository, tag = image
    if repository in {"", "IMAGE_REPO"} or "IMAGE_REPO" in repository:
        raise RuntimeError("image repository still contains the IMAGE_REPO placeholder")
    if tag in {"", "IMAGE_TAG"} or "IMAGE_TAG" in tag:
        raise RuntimeError("image tag still contains the IMAGE_TAG placeholder")
    repository = repository.removeprefix("oci://")
    return f"oci://{repository}", tag


def _set_dependency(
    chart_meta: dict,
    name: str,
    *,
    version: str,
    repository: str | None = None,
) -> None:
    dependencies = chart_meta.get("dependencies") or []
    match = next((item for item in dependencies if item.get("name") == name), None)
    if match is None:
        raise RuntimeError(f"Chart.yaml has no dependency named {name}")
    match["version"] = version
    if repository is not None:
        match["repository"] = repository


def _validate_chart_path(chart_path: str) -> str:
    path = PurePosixPath(chart_path)
    if (
        not chart_path
        or path.is_absolute()
        or ".." in path.parts
        or any(part in {"", "."} for part in path.parts)
    ):
        raise RuntimeError(f"invalid chartPath: {chart_path!r}")
    return chart_path.strip("/")


def _read_upstream_chart_yaml(repository: str, revision: str, chart_path: str) -> dict:
    with tempfile.TemporaryDirectory(prefix="chart-pr-") as tmp:
        clone = Path(tmp) / "repo"
        _git("init", "--quiet", str(clone))
        _git("-C", str(clone), "remote", "add", "origin", repository)
        _git("-C", str(clone), "fetch", "--quiet", "--depth=1", "origin", revision)
        show = _git(
            "-C",
            str(clone),
            "show",
            f"FETCH_HEAD:{chart_path}/Chart.yaml",
        )
    loaded = yaml.safe_load(show)
    if not isinstance(loaded, dict):
        raise RuntimeError(f"PR chart {chart_path}/Chart.yaml at {revision} is not a mapping")
    return loaded


def _git(*args: str) -> str:
    result = subprocess.run(
        ["git", *args],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        raise RuntimeError(f"git {' '.join(args)} failed: {detail}")
    return result.stdout


def _run_vendor(work_dir: Path, chart_dir: Path) -> None:
    module = _vendor_module(work_dir)
    argv = sys.argv
    try:
        sys.argv = ["vendor-git-helm-chart.py", str(chart_dir)]
        module.main()
    except SystemExit as exc:
        if exc.code not in (0, None):
            raise RuntimeError(f"rebuilding vendored chart {chart_dir} failed: {exc.code}") from exc
    finally:
        sys.argv = argv


def _sync_lock(work_dir: Path, chart_dir: Path, dependencies: list) -> None:
    module = _vendor_module(work_dir)
    module.sync_chart_lock(chart_dir, dependencies)


def _vendor_module(work_dir: Path):
    path = work_dir / "ci" / "vendor-git-helm-chart.py"
    if not path.is_file():
        raise RuntimeError(f"missing chart vendor script: {path}")
    spec = importlib.util.spec_from_file_location("vendor_git_helm_chart", path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load chart vendor script: {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _prune_archives(chart_dir: Path, dependencies: Sequence[Mapping]) -> None:
    """Drop vendored archives that are not the chart Helm will pull by ref."""
    expected = {f"{item['name']}-{item['version']}.tgz" for item in dependencies}
    charts = chart_dir / "charts"
    if not charts.is_dir():
        return
    for archive in charts.glob("*.tgz"):
        if archive.name not in expected:
            archive.unlink()


def _dump_yaml(path: Path, data: object) -> None:
    path.write_text(yaml.safe_dump(data, sort_keys=False))


def payload_sha256(archive: Path) -> str:
    """SHA-256 of the uncompressed tar, matching ``Chart.sources.sha256``."""
    with gzip.open(archive, "rb") as raw:
        return hashlib.sha256(raw.read()).hexdigest()
