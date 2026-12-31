#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.13"
# dependencies = ["PyYAML>=6.0", "pytest>=8.0"]
# ///
"""Tests for rebuilding vendored Helm charts from a component PR."""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

import chart_override

PINNED = "a" * 40
PR_SHA = "b" * 40
REPO = "https://github.com/openshift-online/demo-api.git"
SLUG = "openshift-online/demo-api"


def test_github_slug_accepts_https_ssh_and_bare_names():
    assert chart_override.github_slug(REPO) == SLUG
    assert chart_override.github_slug("git@github.com:openshift-online/demo-api.git") == SLUG
    assert chart_override.github_slug("OpenShift-Online/Demo-API") == SLUG
    assert chart_override.github_slug("https://example.com/demo-api.git") is None


def test_component_pr_requires_a_full_sha_and_repo():
    assert chart_override.component_pr({}) is None
    assert chart_override.component_pr({"PULL_PULL_SHA": "main", "REPO_OWNER": "o", "REPO_NAME": "n"}) is None
    assert chart_override.component_pr(
        {"PULL_PULL_SHA": PR_SHA, "REPO_OWNER": "openshift-online", "REPO_NAME": "demo-api"}
    ) == (SLUG, PR_SHA)
    assert chart_override.component_pr(
        {
            "PULL_PULL_SHA": "c" * 40,
            "REPO_OWNER": "someone",
            "REPO_NAME": "else",
            "COMPONENT_PR_SHA": PR_SHA.upper(),
            "COMPONENT_PR_REPOSITORY": "git@github.com:openshift-online/demo-api.git",
        }
    ) == (SLUG, PR_SHA)


def test_chart_dir_follows_the_override_target(tmp_path):
    chart = _wrapper(tmp_path)
    assert chart_override.chart_dir_for_target(tmp_path, "argocd/config/regional-cluster/demo/values.yaml") == chart
    assert chart_override.chart_dir_for_target(tmp_path, "config/defaults.yaml") is None
    outside = tmp_path.parent / "outside.yaml"
    outside.write_text("x: 1\n")
    with pytest.raises(ValueError, match="escapes"):
        chart_override.chart_dir_for_target(tmp_path, os_rel(tmp_path, outside))


def test_git_chart_is_rebuilt_from_the_matching_pr(tmp_path, monkeypatch):
    chart = _wrapper(tmp_path)
    other = "https://github.com/openshift-online/other.git"
    sources = {
        "sources": [
            _source(revision=PINNED),
            {
                "name": "other",
                "version": "1.0.0",
                "repository": other,
                "revision": PINNED,
                "chartPath": "charts",
            },
        ]
    }
    chart.joinpath("Chart.sources.yaml").write_text(yaml.safe_dump(sources))
    chart.joinpath("Chart.yaml").write_text(
        yaml.safe_dump(
            {
                "apiVersion": "v2",
                "name": "demo",
                "version": "0.1.0",
                "dependencies": [
                    {"name": "demo", "version": "0.1.0", "repository": f"git+{REPO}"},
                    {"name": "other", "version": "1.0.0", "repository": f"git+{other}"},
                ],
            }
        )
    )
    checkout = tmp_path / "merged"
    _git_repo(checkout)
    _commit_chart(checkout, "merged", version="0.2.0")
    head = _git(checkout, "rev-parse", "HEAD").strip()
    seen = {}

    def vendor(work_dir, chart_dir, checkout=None):
        seen["chart"] = yaml.safe_load((chart_dir / "Chart.yaml").read_text())
        seen["sources"] = yaml.safe_load((chart_dir / "Chart.sources.yaml").read_text())

    monkeypatch.setattr(chart_override, "_run_vendor", vendor)

    assert chart_override.refresh_chart_dir(tmp_path, chart, SLUG, checkout) is True
    assert seen["sources"]["sources"][0]["revision"] == head
    assert seen["sources"]["sources"][0]["version"] == "0.2.0"
    assert seen["sources"]["sources"][1]["revision"] == PINNED
    assert seen["chart"]["dependencies"][0]["version"] == "0.2.0"
    assert seen["chart"]["dependencies"][1]["version"] == "1.0.0"


def test_unrelated_chart_is_left_pinned(tmp_path, monkeypatch):
    chart = _wrapper(tmp_path, repo="https://github.com/openshift-online/other.git")
    monkeypatch.setattr(chart_override, "_run_vendor", lambda *args: pytest.fail("vendor should not run"))
    assert chart_override.refresh_chart_dir(tmp_path, chart, SLUG, tmp_path) is False
    loaded = yaml.safe_load(chart.joinpath("Chart.sources.yaml").read_text())
    assert loaded["sources"][0]["revision"] == PINNED


def test_missing_pr_sha_skips_refresh(tmp_path):
    chart = _wrapper(tmp_path)
    override = tmp_path / "override.yaml"
    override.write_text("demo:\n  image:\n    repository: quay.io/demo\n    tag: ci-1\n")
    refreshed = chart_override.refresh_component_charts(
        tmp_path,
        [("argocd/config/regional-cluster/demo/values.yaml", str(override))],
        {},
    )
    assert refreshed == []
    loaded = yaml.safe_load(chart.joinpath("Chart.sources.yaml").read_text())
    assert loaded["sources"][0]["revision"] == PINNED


def test_one_checkout_rebuilds_every_matching_chart(tmp_path, monkeypatch):
    _wrapper(tmp_path)
    _wrapper(tmp_path, rel="argocd/config/regional-cluster/operator")
    checkout = tmp_path / "merged"
    _git_repo(checkout)
    _commit_chart(checkout, "merged", version="0.2.0")
    seen = []

    monkeypatch.setattr(chart_override, "merged_tree", lambda *_args: seen.append("tree") or checkout)
    monkeypatch.setattr(chart_override, "_run_vendor", lambda *_args: seen.append("vendor"))
    head = _git(checkout, "rev-parse", "HEAD").strip()

    override = tmp_path / "override.yaml"
    override.write_text("demo:\n  image:\n    repository: quay.io/rrp-dev-ci/demo\n    tag: ci-9\n")
    refreshed = chart_override.refresh_component_charts(
        tmp_path,
        [
            ("argocd/config/regional-cluster/demo/values.yaml", str(override)),
            ("argocd/config/regional-cluster/operator/values.yaml", str(override)),
        ],
        {"PULL_PULL_SHA": PR_SHA, "REPO_OWNER": "openshift-online", "REPO_NAME": "demo-api"},
    )
    assert seen.count("tree") == 1
    assert seen.count("vendor") == 2
    assert len(refreshed) == 2
    for chart_dir in refreshed:
        recorded = yaml.safe_load((chart_dir / "Chart.sources.yaml").read_text())["sources"][0]
        assert recorded["revision"] == head
        assert recorded["version"] == "0.2.0"


def test_chart_version_must_stay_inside_the_charts_directory(tmp_path):
    upstream = tmp_path / "upstream"
    _git_repo(upstream)
    _commit_chart(upstream, "bad", version="../evil")
    work = tmp_path / "platform"
    chart = _wrapper(work, repo=str(upstream.resolve()))
    source = yaml.safe_load(chart.joinpath("Chart.sources.yaml").read_text())["sources"][0]
    chart_meta = yaml.safe_load(chart.joinpath("Chart.yaml").read_text())
    with pytest.raises(RuntimeError, match="Helm chart version"):
        chart_override._retarget_git_source(chart, chart_meta, source, upstream)
    dependency = yaml.safe_load(chart.joinpath("Chart.yaml").read_text())["dependencies"][0]
    assert dependency["version"] == "0.1.0"


def test_git_archive_is_rebuilt_from_the_pr_commit(tmp_path):
    upstream = tmp_path / "upstream"
    _git_repo(upstream)
    pinned = _commit_chart(upstream, "pinned contents")
    pr = _commit_chart(upstream, "pr contents", version="0.2.0")
    _git(upstream, "remote", "add", "origin", str(upstream.resolve()))

    work = tmp_path / "platform"
    _install_vendor_tools(work)
    # A local path is not a GitHub slug. Slug selection is covered above;
    # this drives the same retarget + package steps production runs once a
    # source has been selected, against a real git history.
    chart = _wrapper(work, repo=str(upstream.resolve()), revision=pinned, version="0.1.0")
    chart_override._run_vendor(work, chart, upstream)
    pinned_archive = chart / "charts" / "demo-0.1.0.tgz"
    assert pinned_archive.is_file()

    _git(upstream, "checkout", "--quiet", pr)
    source = yaml.safe_load(chart.joinpath("Chart.sources.yaml").read_text())["sources"][0]
    chart_meta = yaml.safe_load(chart.joinpath("Chart.yaml").read_text())
    chart_override._retarget_git_source(chart, chart_meta, source, upstream)
    chart_override._dump_yaml(chart / "Chart.yaml", chart_meta)
    chart_override._dump_yaml(chart / "Chart.sources.yaml", {"sources": [source]})
    chart_override._run_vendor(work, chart, upstream)

    archive = chart / "charts" / "demo-0.2.0.tgz"
    assert archive.is_file()
    assert not (chart / "charts" / "demo-0.1.0.tgz").exists()
    assert _archive_text(archive, "demo/templates/configmap.yaml") == "pr contents\n"
    digest = chart_override.payload_sha256(archive)
    checksums = (chart / "Chart.sources.sha256").read_text()
    assert f"{digest}  charts/demo-0.2.0.tgz" in checksums
    recorded = yaml.safe_load(chart.joinpath("Chart.sources.yaml").read_text())["sources"][0]
    assert recorded["revision"] == pr
    assert recorded["version"] == "0.2.0"


def test_packages_the_pr_merged_into_base(tmp_path):
    upstream = tmp_path / "upstream"
    _git_repo(upstream)
    _commit_chart(
        upstream,
        "\n".join(
            [
                "apiVersion: v1",
                "kind: ConfigMap",
                "metadata:",
                "  name: image",
                "data:",
                '  image: "{{ .Values.image.repository }}:{{ .Values.image.tag }}"',
            ]
        ),
    )
    _git(upstream, "checkout", "--quiet", "-b", "pr")
    pr = _commit_file(
        upstream,
        "charts/demo/templates/pr.yaml",
        "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: pr\ndata:\n  value: from-pr\n",
    )
    _git(upstream, "checkout", "--quiet", "main")
    base = _commit_file(
        upstream,
        "charts/demo/templates/base.yaml",
        "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: base\ndata:\n  value: from-base\n",
    )
    # The PR ref now points at a different commit. Packaging must use the
    # recorded SHAs, which are still reachable from the base and PR branches.
    _git(upstream, "checkout", "--quiet", "--orphan", "rewritten")
    _commit_file(
        upstream,
        "charts/demo/templates/pr.yaml",
        "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: pr\ndata:\n  value: from-replacement\n",
    )
    _git(upstream, "update-ref", "refs/pull/17/head", "HEAD")
    _git(upstream, "checkout", "--quiet", "main")

    work = tmp_path / "platform"
    _install_vendor_tools(work)
    chart = _wrapper(work, version="0.1.0")
    (chart / "values.yaml").write_text(
        "demo:\n  image:\n    repository: quay.io/rrp-dev-ci/demo\n    tag: ci-17-99\n"
    )
    checkout = chart_override.merged_tree(
        str(upstream.resolve()),
        pr,
        {"PULL_BASE_SHA": base, "PULL_BASE_REF": "main", "PULL_NUMBER": "17"},
    )
    try:
        _git(checkout, "remote", "set-url", "origin", REPO)
        assert chart_override.refresh_chart_dir(work, chart, SLUG, checkout) is True
        rendered = _helm_template(chart)
    finally:
        shutil.rmtree(checkout, ignore_errors=True)

    assert "from-base" in rendered
    assert "from-pr" in rendered
    assert "from-replacement" not in rendered
    assert "quay.io/rrp-dev-ci/demo:ci-17-99" in rendered
    recorded = yaml.safe_load(chart.joinpath("Chart.sources.yaml").read_text())["sources"][0]
    assert recorded["version"] == "0.1.0"
    assert recorded["revision"] != pr
    assert recorded["revision"] != base


def test_incomplete_base_identity_packages_the_recorded_commit(tmp_path):
    upstream = tmp_path / "upstream"
    _git_repo(upstream)
    _commit_chart(upstream, "initial")
    _git(upstream, "checkout", "--quiet", "-b", "pr")
    pr = _commit_file(upstream, "charts/demo/templates/pr.yaml", "from-pr\n")
    _git(upstream, "checkout", "--quiet", "main")
    base = _commit_file(upstream, "charts/demo/templates/base.yaml", "from-base\n")

    checkout = chart_override.merged_tree(
        str(upstream.resolve()),
        pr,
        {"PULL_BASE_SHA": base, "PULL_BASE_REF": "main"},
    )
    try:
        text = (checkout / "charts" / "demo" / "templates" / "pr.yaml").read_text()
        assert text == "from-pr\n"
        assert not (checkout / "charts" / "demo" / "templates" / "base.yaml").exists()
        assert _git(checkout, "rev-parse", "HEAD").strip() == pr
    finally:
        shutil.rmtree(checkout, ignore_errors=True)


def _wrapper(
    root: Path,
    repo: str = REPO,
    revision: str = PINNED,
    version: str = "0.1.0",
    rel: str = "argocd/config/regional-cluster/demo",
) -> Path:
    chart = root / rel
    chart.mkdir(parents=True)
    dependency_repo = repo if repo.startswith("oci://") else f"git+{repo}"
    (chart / "values.yaml").write_text("demo:\n  image:\n    repository: quay.io/demo\n    tag: pinned\n")
    (chart / "Chart.yaml").write_text(
        yaml.safe_dump(
            {
                "apiVersion": "v2",
                "name": "demo",
                "version": "0.1.0",
                "dependencies": [
                    {"name": "demo", "version": version, "repository": dependency_repo},
                ],
            }
        )
    )
    (chart / "Chart.sources.yaml").write_text(yaml.safe_dump({"sources": [_source(repo, revision, version)]}))
    (root / "config").mkdir(exist_ok=True)
    (root / "config" / "defaults.yaml").write_text("regional_cluster: {}\n")
    return chart


def _source(repo: str = REPO, revision: str = PINNED, version: str = "0.1.0") -> dict:
    return {
        "name": "demo",
        "version": version,
        "repository": repo,
        "revision": revision,
        "chartPath": "charts/demo",
    }


def os_rel(root: Path, path: Path) -> str:
    return str(path.resolve().relative_to(root.resolve(), walk_up=True))


def _install_vendor_tools(work: Path) -> None:
    dest = work / "ci"
    dest.mkdir(parents=True)
    tools = Path(__file__).resolve().parents[1]
    shutil.copy(tools / "vendor-git-helm-chart.py", dest)
    shutil.copy(tools / "package-git-helm-chart.py", dest)


def _git_repo(path: Path) -> None:
    path.mkdir()
    _git(path, "init", "--quiet", "-b", "main")
    _git(path, "config", "user.email", "test@example.com")
    _git(path, "config", "user.name", "test")
    _git(path, "config", "uploadpack.allowAnySHA1InWant", "true")
    _git(path, "config", "uploadpack.allowReachableSHA1InWant", "true")
    _git(path, "config", "uploadpack.allowTipSHA1InWant", "true")


def _commit_chart(repo: Path, contents: str, version: str = "0.1.0") -> str:
    chart = repo / "charts" / "demo"
    chart.mkdir(parents=True, exist_ok=True)
    (chart / "Chart.yaml").write_text(f"apiVersion: v2\nname: demo\nversion: {version}\n")
    templates = chart / "templates"
    templates.mkdir(exist_ok=True)
    (templates / "configmap.yaml").write_text(contents + "\n")
    _git(repo, "add", "-A")
    _git(repo, "commit", "--quiet", "-m", contents)
    return _git(repo, "rev-parse", "HEAD").strip()


def _commit_file(repo: Path, relative: str, contents: str) -> str:
    path = repo / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(contents)
    _git(repo, "add", "-A")
    _git(repo, "commit", "--quiet", "-m", relative)
    return _git(repo, "rev-parse", "HEAD").strip()


def _helm_template(chart: Path) -> str:
    result = subprocess.run(
        ["helm", "template", "demo", str(chart)],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise RuntimeError(result.stderr or result.stdout)
    return result.stdout


def _git(repo: Path, *args: str) -> str:
    result = subprocess.run(["git", "-C", str(repo), *args], check=False, capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(result.stderr or result.stdout)
    return result.stdout


def _archive_text(archive: Path, member: str) -> str:
    import tarfile

    with tarfile.open(archive, "r:gz") as bundle:
        extracted = bundle.extractfile(member)
        if extracted is None:
            raise AssertionError(f"{member} missing from {archive}")
        return extracted.read().decode()


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-v"]))
