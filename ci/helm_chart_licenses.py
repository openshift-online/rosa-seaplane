#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.10"
# dependencies = ["PyYAML>=6.0"]
# ///
"""Collect licenses for a Helm chart and all nested dependencies."""

from __future__ import annotations

import io
import json
import os
import re
import sys
import tarfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path, PurePosixPath

import yaml


def github_repository(url: str) -> str | None:
    match = re.match(r"https?://github\.com/([^/#?]+/[^/#?]+)", url.rstrip("/"))
    if not match:
        return None
    return match.group(1).removesuffix(".git")


def license_links(chart: dict) -> list[tuple[str, bool]]:
    """Return explicit license links, then likely chart-source repositories."""
    links = []
    declared_license = chart.get("license")
    if isinstance(declared_license, str) and declared_license.startswith(
        ("http://", "https://")
    ):
        links.append((declared_license, True))

    annotations = chart.get("annotations") or {}
    artifacthub_links = annotations.get("artifacthub.io/links")
    if artifacthub_links:
        try:
            for link in yaml.safe_load(artifacthub_links) or []:
                if "license" in str(link.get("name", "")).lower():
                    links.append((str(link["url"]), True))
        except (AttributeError, KeyError, TypeError, yaml.YAMLError):
            pass

    # Chart repositories commonly publish the chart source in home, while
    # sources may refer to the application itself (with a different license).
    home = chart.get("home")
    if home:
        links.append((str(home), False))
    links.extend((str(source), False) for source in chart.get("sources", []) if source)
    return list(dict.fromkeys(links))


def fetch_license(url: str, explicit_license_link: bool) -> tuple[str, bytes] | None:
    """Fetch a linked license or a GitHub repository's root LICENSE file."""
    parsed_url = urllib.parse.urlparse(url)
    path = PurePosixPath(parsed_url.path)
    if explicit_license_link and parsed_url.netloc == "github.com":
        parts = path.parts
        if len(parts) >= 5 and parts[3] == "blob":
            raw_url = "https://raw.githubusercontent.com/" + "/".join(
                (parts[1], parts[2], *parts[4:])
            )
            try:
                with urllib.request.urlopen(raw_url, timeout=30) as response:
                    return path.name, response.read()
            except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError):
                return None

    repository = github_repository(url)
    if repository:
        request = urllib.request.Request(
            f"https://api.github.com/repos/{repository}/license",
            headers={
                "Accept": "application/vnd.github+json",
                "User-Agent": "rosa-seaplane-helm-vendor",
            },
        )
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                metadata = json.load(response)
            download_url = metadata.get("download_url")
            if download_url:
                with urllib.request.urlopen(download_url, timeout=30) as response:
                    return metadata.get("name", "LICENSE"), response.read()
        except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError, ValueError):
            return None

    # Only fetch non-GitHub URLs when metadata explicitly identifies them as a
    # license link; home pages and source URLs are not license documents.
    if not explicit_license_link:
        return None
    try:
        request = urllib.request.Request(
            url, headers={"User-Agent": "rosa-seaplane-helm-vendor"}
        )
        with urllib.request.urlopen(request, timeout=30) as response:
            if "text/html" in response.headers.get("Content-Type", ""):
                return None
            filename = PurePosixPath(response.url.split("?", 1)[0]).name or "LICENSE"
            return filename, response.read()
    except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError, ValueError):
        return None


def chart_license(
    archive_data: bytes,
    sidecar_stem: str,
    root_license: tuple[str, bytes] | None = None,
    depth: int = 0,
) -> dict[str, bytes]:
    """Collect a chart's license and recursively its packaged subchart licenses."""
    if depth > 10:
        raise RuntimeError(
            f"nested chart dependency depth exceeds 10 at {sidecar_stem}"
        )

    with tarfile.open(fileobj=io.BytesIO(archive_data), mode="r:gz") as archive:
        members = archive.getmembers()
        chart_member = next(
            (
                member
                for member in members
                if PurePosixPath(member.name).name == "Chart.yaml"
            ),
            None,
        )
        if chart_member is None:
            raise RuntimeError(f"{sidecar_stem}: dependency archive has no Chart.yaml")
        chart_root = PurePosixPath(chart_member.name).parent.as_posix()
        chart_stream = archive.extractfile(chart_member)
        chart = (yaml.safe_load(chart_stream.read()) if chart_stream else {}) or {}
        chart_name = chart.get("name", sidecar_stem)
        chart_version = chart.get("version", "unknown")
        embedded_license = next(
            (
                member
                for member in members
                if PurePosixPath(member.name).parent.as_posix() == chart_root
                and re.fullmatch(
                    r"(?i)license(?:[._-].*)?", PurePosixPath(member.name).name
                )
                and member.isfile()
            ),
            None,
        )
        license_stream = archive.extractfile(embedded_license) if embedded_license else None
        license_content = license_stream.read() if license_stream else None
        child_archives = []
        chart_prefix = "" if chart_root == "." else f"{chart_root}/"
        children_prefix = f"{chart_prefix}charts/"
        children_dir = PurePosixPath(children_prefix.rstrip("/"))
        for member in members:
            if (
                member.isfile()
                and member.name.startswith(children_prefix)
                and PurePosixPath(member.name).parent == children_dir
                and member.name.endswith(".tgz")
            ):
                child_stream = archive.extractfile(member)
                if child_stream is not None:
                    child_archives.append((member.name, child_stream.read()))

    if license_content is None:
        license_content = root_license[1] if root_license else None
    if license_content is None:
        for link, explicit in license_links(chart or {}):
            fetched = fetch_license(link, explicit)
            if fetched:
                _filename, license_content = fetched
                break
    if license_content is None:
        raise RuntimeError(
            f"no LICENSE found for {chart_name}@{chart_version} ({sidecar_stem}); "
            "check the chart's home/sources or add an explicit license link"
        )

    sidecars = {f"{sidecar_stem}.LICENSE": license_content}
    for child_path, child_data in child_archives:
        child_stem = PurePosixPath(child_path).name.removesuffix(".tgz")
        child_stem = re.sub(r"[^A-Za-z0-9_.-]", "_", child_stem)
        child_sidecar_stem = f"{sidecar_stem}--{child_stem}"
        sidecars.update(chart_license(child_data, child_sidecar_stem, depth=depth + 1))
    return sidecars


def collect_archive_licenses(
    archive_path: Path,
    root_license: tuple[str, bytes] | None = None,
) -> dict[str, bytes]:
    """Return sidecars needed for this chart archive and every nested subchart."""
    return chart_license(archive_path.read_bytes(), archive_path.stem, root_license)


def write_archive_sidecars(
    archive_path: Path,
    root_license: tuple[str, bytes] | None = None,
) -> None:
    """Write license sidecars next to the untouched chart archive."""
    sidecars = collect_archive_licenses(archive_path, root_license)
    owner_prefix = f"{archive_path.stem}--"
    expected = set(sidecars)
    for existing in archive_path.parent.glob(f"{archive_path.stem}*.LICENSE"):
        if (
            existing.name == f"{archive_path.stem}.LICENSE"
            or existing.name.startswith(owner_prefix)
        ) and existing.name not in expected:
            existing.unlink()

    for name, content in sidecars.items():
        sidecar = archive_path.parent / name
        temporary = sidecar.with_name(f".{sidecar.name}.tmp")
        temporary.write_bytes(content)
        os.replace(temporary, sidecar)
        print(f"{archive_path}: wrote license sidecar {sidecar.name}")


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: helm_chart_licenses.py CHART_ARCHIVE.tgz")
    write_archive_sidecars(Path(sys.argv[1]))


if __name__ == "__main__":
    main()
