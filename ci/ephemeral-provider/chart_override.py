"""Rebuild vendored Helm charts when a component PR overrides its image.

Wrapper charts pin a git commit in ``Chart.sources.yaml`` and deploy the
matching ``charts/<name>-<version>.tgz``. An image-tag override does not
change that archive, so a PR's chart edits never reach the ephemeral cluster.

After provision overrides are merged, charts whose override target lives in
the wrapper directory and whose git source is the component repo are
repackaged. The tree is the PR merged into ``PULL_BASE_SHA``, the same
source the image build uses. One checkout is packaged into every matching
chart. The recorded revision is that merge commit. It is not a branch on the
remote; the ephemeral branch carries the rebuilt archive.
"""

from __future__ import annotations

import gzip
import hashlib
import importlib.util
import logging
import os
import re
import shutil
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
_PULL_NUMBER = re.compile(r"[0-9]+")
_GIT_REF = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/-]*")
# Helm chart versions are semantic versions. Rejecting anything else also
# keeps the archive name inside charts/.
_CHART_VERSION = re.compile(
    r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"
)
_LOCAL_CHECKOUT = "HELM_VENDOR_LOCAL_CHECKOUT"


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


def refresh_component_charts(
    work_dir: Path,
    overrides: Sequence[tuple[str, str]],
    env: Mapping[str, str] | None = None,
) -> list[Path]:
    """Refresh vendored charts touched by component image overrides.

    ``overrides`` is the provision override list ``(repo-relative target, override file)``.
    Returns the chart directories that were rebuilt.
    """
    if not overrides:
        return []
    job = os.environ if env is None else env
    pr = component_pr(job)
    if pr is None:
        return []
    slug, sha = pr

    grouped: dict[Path, list[str]] = {}
    for target, _override_file in overrides:
        chart_dir = chart_dir_for_target(work_dir, target)
        if chart_dir is None:
            continue
        grouped.setdefault(chart_dir, [])

    charts = [chart_dir for chart_dir in grouped if _git_sources(chart_dir, slug)]
    if not charts:
        return []

    checkout = merged_tree(f"https://github.com/{slug}.git", sha, job)
    try:
        refreshed: list[Path] = []
        for chart_dir in charts:
            if refresh_chart_dir(work_dir, chart_dir, slug, checkout):
                refreshed.append(chart_dir)
        return refreshed
    finally:
        shutil.rmtree(checkout, ignore_errors=True)


def refresh_chart_dir(
    work_dir: Path,
    chart_dir: Path,
    slug: str,
    checkout: Path,
) -> bool:
    """Repackage one wrapper chart from ``checkout``. Returns whether it changed."""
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
    if git_hits and oci_hits:
        raise RuntimeError(
            f"{chart_dir} mixes git and OCI chart sources; refresh supports git sources only"
        )
    if not git_hits:
        return False

    chart_file = chart_dir / "Chart.yaml"
    chart_meta = yaml.safe_load(chart_file.read_text()) or {}
    for source in git_hits:
        _retarget_git_source(chart_dir, chart_meta, source, checkout)
    _dump_yaml(chart_file, chart_meta)
    _dump_yaml(source_file, meta)
    revision = str(git_hits[0]["revision"])
    log.info("Rebuilding vendored chart %s from %s", chart_dir.name, revision)
    _run_vendor(work_dir, chart_dir, checkout)
    return True


def merged_tree(repository: str, head: str, env: Mapping[str, str]) -> Path:
    """Check out the component tree the image was built from.

    When ``PULL_BASE_SHA`` is a full commit SHA, ``PULL_BASE_REF`` is a
    branch name, and ``PULL_NUMBER`` is numeric, merge ``head`` into that
    base. The fetch uses those recorded SHAs, not the current branch or PR
    ref. Otherwise check out ``head``.
    """
    if not _SHA.fullmatch(head):
        raise RuntimeError(f"component revision must be a full commit SHA, got {head!r}")
    base = (env.get("PULL_BASE_SHA") or "").strip().lower()
    base_ref = (env.get("PULL_BASE_REF") or "").strip()
    number = (env.get("PULL_NUMBER") or "").strip()
    dest = Path(tempfile.mkdtemp(prefix="component-chart-"))
    try:
        _git("init", "--quiet", str(dest))
        _git("-C", str(dest), "remote", "add", "origin", repository)
        if _SHA.fullmatch(base) and _PULL_NUMBER.fullmatch(number) and _safe_git_ref(base_ref):
            _git(
                "-C",
                str(dest),
                "fetch",
                "--quiet",
                "--no-tags",
                "origin",
                base,
                head,
            )
            _git("-C", str(dest), "checkout", "--quiet", "-b", "e2e-under-test", base)
            _git(
                "-C",
                str(dest),
                "-c",
                "user.name=ci",
                "-c",
                "user.email=ci@example.com",
                "merge",
                "--no-ff",
                "--no-edit",
                head,
            )
            log.info("Packaging charts from %s merged into %s (%s)", head, base_ref, base)
        else:
            _git("-C", str(dest), "fetch", "--quiet", "--depth=1", "origin", head)
            _git("-C", str(dest), "checkout", "--quiet", "FETCH_HEAD")
            log.info("Packaging charts from %s", head)
        return dest
    except Exception:
        shutil.rmtree(dest, ignore_errors=True)
        raise


def _git_sources(chart_dir: Path, slug: str) -> bool:
    meta = yaml.safe_load((chart_dir / "Chart.sources.yaml").read_text()) or {}
    for source in meta.get("sources") or []:
        repository = str(source.get("repository") or "")
        if repository.startswith("oci://"):
            continue
        if github_slug(repository) == slug:
            return True
    return False


def _retarget_git_source(chart_dir: Path, chart_meta: dict, source: dict, checkout: Path) -> None:
    chart_path = _validate_chart_path(str(source.get("chartPath") or ""))
    name = str(source.get("name") or "")
    upstream = _read_checkout_chart(checkout, chart_path)
    if str(upstream.get("name") or "") != name:
        raise RuntimeError(
            f"PR chart {chart_path} is {upstream.get('name')!r}, expected {name!r}"
        )
    version = _require_chart_version(str(upstream.get("version") or ""), chart_path)
    revision = _git("-C", str(checkout), "rev-parse", "HEAD").strip()
    if not _SHA.fullmatch(revision):
        raise RuntimeError(f"merged checkout HEAD is not a commit SHA: {revision!r}")
    source["revision"] = revision
    source["version"] = version
    _set_dependency(chart_meta, name, version=version)
    _require_archive_path(chart_dir, name, version)
    log.info(
        "Vendored chart %s/%s will be packaged from %s at %s",
        chart_dir.name,
        name,
        github_slug(str(source.get("repository") or "")) or "git",
        revision,
    )


def _require_chart_version(version: str, chart_path: str) -> str:
    if not _CHART_VERSION.fullmatch(version):
        raise RuntimeError(f"PR chart {chart_path} version {version!r} is not a Helm chart version")
    return version


def _require_archive_path(chart_dir: Path, name: str, version: str) -> None:
    charts = (chart_dir / "charts").resolve()
    archive = (charts / f"{name}-{version}.tgz").resolve()
    if not archive.is_relative_to(charts):
        raise RuntimeError(f"chart archive {name}-{version}.tgz escapes {charts}")


def _set_dependency(chart_meta: dict, name: str, *, version: str) -> None:
    dependencies = chart_meta.get("dependencies") or []
    match = next((item for item in dependencies if item.get("name") == name), None)
    if match is None:
        raise RuntimeError(f"Chart.yaml has no dependency named {name}")
    match["version"] = version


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


def _read_checkout_chart(checkout: Path, chart_path: str) -> dict:
    root = checkout.resolve()
    chart_yaml = (root / chart_path / "Chart.yaml").resolve()
    if not chart_yaml.is_relative_to(root):
        raise RuntimeError(f"chartPath escapes the component checkout: {chart_path!r}")
    if not chart_yaml.is_file():
        raise RuntimeError(f"component checkout has no {chart_path}/Chart.yaml")
    loaded = yaml.safe_load(chart_yaml.read_text())
    if not isinstance(loaded, dict):
        raise RuntimeError(f"component chart {chart_path}/Chart.yaml is not a mapping")
    return loaded


def _safe_git_ref(value: str) -> bool:
    return bool(value) and ".." not in value.split("/") and bool(_GIT_REF.fullmatch(value))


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


def _run_vendor(work_dir: Path, chart_dir: Path, checkout: Path | None = None) -> None:
    module = _vendor_module(work_dir)
    argv = sys.argv
    previous = os.environ.get(_LOCAL_CHECKOUT)
    if checkout is not None:
        os.environ[_LOCAL_CHECKOUT] = str(checkout)
    try:
        sys.argv = ["vendor-git-helm-chart.py", str(chart_dir)]
        module.main()
    except SystemExit as exc:
        if exc.code not in (0, None):
            raise RuntimeError(f"rebuilding vendored chart {chart_dir} failed: {exc.code}") from exc
    finally:
        sys.argv = argv
        if checkout is not None:
            if previous is None:
                os.environ.pop(_LOCAL_CHECKOUT, None)
            else:
                os.environ[_LOCAL_CHECKOUT] = previous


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


def _dump_yaml(path: Path, data: object) -> None:
    path.write_text(yaml.safe_dump(data, sort_keys=False))


def payload_sha256(archive: Path) -> str:
    """SHA-256 of the uncompressed tar, matching ``Chart.sources.sha256``."""
    with gzip.open(archive, "rb") as raw:
        return hashlib.sha256(raw.read()).hexdigest()
