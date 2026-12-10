#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.10"
# dependencies = ["PyYAML>=6.0"]
# ///
"""Collect license and NOTICE files for a Helm chart and its subcharts."""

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
from functools import lru_cache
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
    chart_sources = []
    if artifacthub_links:
        try:
            for link in yaml.safe_load(artifacthub_links) or []:
                link_name = str(link.get("name", "")).lower()
                if "license" in link_name:
                    links.append((str(link["url"]), True))
                elif "chart source" in link_name:
                    chart_sources.append((str(link["url"]), False))
        except (AttributeError, KeyError, TypeError, yaml.YAMLError):
            pass

    # Chart repositories commonly publish the chart source in home, while
    # sources may refer to the application itself (with a different license).
    home = chart.get("home")
    links.extend(chart_sources)
    if home:
        links.append((str(home), False))
    links.extend((str(source), False) for source in chart.get("sources", []) if source)
    return list(dict.fromkeys(links))


def notice_links(chart: dict) -> list[tuple[str, bool]]:
    """Return explicit NOTICE links, then likely chart-source repositories."""
    links = []
    annotations = chart.get("annotations") or {}
    artifacthub_links = annotations.get("artifacthub.io/links")
    chart_sources = []
    if artifacthub_links:
        try:
            for link in yaml.safe_load(artifacthub_links) or []:
                link_name = str(link.get("name", "")).lower()
                if "notice" in link_name:
                    links.append((str(link["url"]), True))
                elif "chart source" in link_name:
                    chart_sources.append((str(link["url"]), False))
        except (AttributeError, KeyError, TypeError, yaml.YAMLError):
            pass

    links.extend(chart_sources)
    if chart_sources:
        return list(dict.fromkeys(links))
    if chart.get("home"):
        links.append((str(chart["home"]), False))
    links.extend((str(source), False) for source in chart.get("sources", []) if source)
    return list(dict.fromkeys(links))


@lru_cache(maxsize=256)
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
            headers={"Accept": "application/vnd.github+json"},
        )
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                metadata = json.load(response)
            download_url = metadata.get("download_url")
            if download_url:
                with urllib.request.urlopen(download_url, timeout=30) as response:
                    return metadata.get("name", "LICENSE"), response.read()
        except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError, ValueError):
            pass

        # The GitHub API may be unavailable in build environments. Try the
        # common default branch names and root license filenames directly.
        for filename in ("LICENSE", "LICENSE.txt", "LICENSE.md"):
            for branch in ("main", "master"):
                raw_url = f"https://raw.githubusercontent.com/{repository}/{branch}/{filename}"
                try:
                    with urllib.request.urlopen(raw_url, timeout=30) as response:
                        return filename, response.read()
                except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError):
                    continue

    # Only fetch non-GitHub URLs when metadata explicitly identifies them as a
    # license link; home pages and source URLs are not license documents.
    if not explicit_license_link:
        return None
    try:
        request = urllib.request.Request(url)
        with urllib.request.urlopen(request, timeout=30) as response:
            if "text/html" in response.headers.get("Content-Type", ""):
                return None
            filename = PurePosixPath(response.url.split("?", 1)[0]).name or "LICENSE"
            return filename, response.read()
    except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError, ValueError):
        return None


@lru_cache(maxsize=256)
def fetch_notice(url: str, explicit_notice_link: bool) -> tuple[str, bytes] | None:
    """Fetch a linked NOTICE or a GitHub repository's root NOTICE file."""
    parsed_url = urllib.parse.urlparse(url)
    path = PurePosixPath(parsed_url.path)
    if explicit_notice_link and parsed_url.netloc == "github.com":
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
        root_listing = None
        request = urllib.request.Request(
            f"https://api.github.com/repos/{repository}/contents/",
            headers={"Accept": "application/vnd.github+json"},
        )
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                entries = json.load(response)
            if isinstance(entries, list):
                root_listing = entries
        except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError, ValueError):
            pass

        if root_listing is not None:
            candidates = [
                item
                for item in root_listing
                if item.get("type") == "file"
                and re.fullmatch(
                    r"(?i)notices?(?:[._-].*)?", item.get("name", "")
                )
            ]
            candidates.sort(
                key=lambda item: (
                    item["name"].lower() not in {"notice", "notices"},
                    item["name"].lower(),
                )
            )
            for metadata in candidates:
                download_url = metadata.get("download_url")
                if download_url:
                    try:
                        with urllib.request.urlopen(download_url, timeout=30) as response:
                            return metadata["name"], response.read()
                    except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError):
                        continue
            # A successful root listing is authoritative. Don't probe guessed
            # raw URLs when no supported NOTICE filename exists there.
            return None

        # Fall back to raw URLs when GitHub's API is blocked or rate limited.
        for filename in ("NOTICE", "NOTICE.txt", "NOTICE.md"):
            for branch in ("main", "master"):
                raw_url = f"https://raw.githubusercontent.com/{repository}/{branch}/{filename}"
                try:
                    with urllib.request.urlopen(raw_url, timeout=10) as response:
                        return filename, response.read()
                except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError):
                    continue

    if not explicit_notice_link:
        return None
    try:
        request = urllib.request.Request(url)
        with urllib.request.urlopen(request, timeout=30) as response:
            if "text/html" in response.headers.get("Content-Type", ""):
                return None
            filename = PurePosixPath(response.url.split("?", 1)[0]).name or "NOTICE"
            return filename, response.read()
    except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError, ValueError):
        return None


def chart_license(
    archive_data: bytes,
    sidecar_stem: str,
    root_license: tuple[str, bytes] | None = None,
    inherited_license: bytes | None = None,
    depth: int = 0,
    resolve_content: bool = True,
    root_notice: tuple[str, bytes] | None = None,
) -> dict[str, bytes]:
    """Collect a chart's license and recursively its packaged subchart licenses."""
    if depth > 10:
        raise RuntimeError(
            f"nested chart dependency depth exceeds 10 at {sidecar_stem}"
        )

    with tarfile.open(fileobj=io.BytesIO(archive_data), mode="r:gz") as archive:
        members = archive.getmembers()
        chart_members = [
            member
            for member in members
            if PurePosixPath(member.name).name == "Chart.yaml"
        ]
        if not chart_members:
            raise RuntimeError(f"{sidecar_stem}: dependency archive has no Chart.yaml")
        chart_members.sort(key=lambda member: len(PurePosixPath(member.name).parts))
        root_chart_member = chart_members[0]
        root_chart = PurePosixPath(root_chart_member.name).parent
        root_chart_path = root_chart.as_posix()

        # Helm packages often include unpacked charts/NAME directories rather
        # than nested .tgz files. Parse those Chart.yaml files in the same
        # archive and recurse through their own charts/ directories too.
        chart_nodes = {}
        for member in chart_members:
            chart_root = PurePosixPath(member.name).parent
            if chart_root != root_chart and not chart_root.is_relative_to(
                root_chart / "charts"
            ):
                continue
            stream = archive.extractfile(member)
            if stream is not None:
                chart_nodes[chart_root.as_posix()] = yaml.safe_load(stream.read()) or {}

        embedded_licenses = {}
        embedded_notices = {}
        for member in members:
            if (
                member.isfile()
                and PurePosixPath(member.name).parent.as_posix() in chart_nodes
                and re.fullmatch(
                    r"(?i)license(?:[._-].*)?", PurePosixPath(member.name).name
                )
            ):
                embedded_licenses.setdefault(
                    PurePosixPath(member.name).parent.as_posix(), member
                )
            if (
                member.isfile()
                and PurePosixPath(member.name).parent.as_posix() in chart_nodes
                and re.fullmatch(
                    r"(?i)notices?(?:[._-].*)?", PurePosixPath(member.name).name
                )
            ):
                embedded_notices.setdefault(
                    PurePosixPath(member.name).parent.as_posix(), member
                )

        nested_archives = {}
        for chart_root in chart_nodes:
            chart_path = PurePosixPath(chart_root)
            charts_dir = chart_path / "charts"
            for member in members:
                member_path = PurePosixPath(member.name)
                if (
                    member.isfile()
                    and member_path.parent == charts_dir
                    and member.name.endswith(".tgz")
                ):
                    stream = archive.extractfile(member)
                    if stream is not None:
                        nested_archives.setdefault(chart_root, []).append(
                            (member_path.name.removesuffix(".tgz"), stream.read())
                        )

        embedded_content = {}
        embedded_notice_content = {}
        for chart_root, member in embedded_licenses.items():
            stream = archive.extractfile(member)
            if stream is not None:
                embedded_content[chart_root] = stream.read()
        for chart_root, member in embedded_notices.items():
            stream = archive.extractfile(member)
            if stream is not None:
                embedded_notice_content[chart_root] = stream.read()

    sidecars: dict[str, bytes] = {}

    def visit(
        chart_root: str,
        chart_sidecar_stem: str,
        pinned_license: tuple[str, bytes] | None = None,
        inherited: bytes | None = None,
        chart_depth: int = 0,
        resolve_license: bool = True,
        pinned_notice: tuple[str, bytes] | None = None,
    ) -> None:
        if chart_depth > 10:
            raise RuntimeError(
                f"nested chart dependency depth exceeds 10 at {chart_sidecar_stem}"
            )
        chart = chart_nodes[chart_root]
        chart_name = chart.get("name", chart_sidecar_stem)
        chart_version = chart.get("version", "unknown")
        license_content = b""
        if resolve_license:
            license_content = embedded_content.get(chart_root)
            if license_content is None and pinned_license is not None:
                license_content = pinned_license[1]
            if license_content is None:
                for link, explicit in license_links(chart):
                    fetched = fetch_license(link, explicit)
                    if fetched:
                        _filename, license_content = fetched
                        break
            if license_content is None:
                license_content = inherited
            if license_content is None:
                raise RuntimeError(
                    f"no LICENSE found for {chart_name}@{chart_version} "
                    f"({chart_sidecar_stem}); check the chart's home/sources or add "
                    "an explicit license link"
                )

        sidecar_name = f"{chart_sidecar_stem}.LICENSE"
        if sidecar_name in sidecars:
            raise RuntimeError(f"duplicate license sidecar name {sidecar_name}")
        sidecars[sidecar_name] = license_content

        notice_content = embedded_notice_content.get(chart_root)
        if notice_content is None and pinned_notice is not None:
            notice_content = pinned_notice[1]
        if notice_content is None and resolve_license:
            for link, explicit in notice_links(chart):
                fetched_notice = fetch_notice(link, explicit)
                if fetched_notice:
                    _filename, notice_content = fetched_notice
                    break
        elif notice_content is None and any(
            explicit for _, explicit in notice_links(chart)
        ):
            # Offline checks can still require explicitly linked notice files.
            notice_content = b""
        if notice_content is not None:
            notice_name = f"{chart_sidecar_stem}.NOTICE"
            if notice_name in sidecars:
                raise RuntimeError(f"duplicate notice sidecar name {notice_name}")
            sidecars[notice_name] = notice_content

        parent_path = PurePosixPath(chart_root)
        child_roots = []
        for candidate in chart_nodes:
            candidate_path = PurePosixPath(candidate)
            if (
                candidate_path.parent.parent == parent_path
                and candidate_path.parent.name == "charts"
            ):
                child_roots.append(candidate)
        for child_root in sorted(child_roots):
            child_chart = chart_nodes[child_root]
            child_name = child_chart.get("name", PurePosixPath(child_root).name)
            child_version = child_chart.get("version", "unknown")
            child_label = re.sub(
                r"[^A-Za-z0-9_.-]", "_", f"{child_name}-{child_version}"
            )
            visit(
                child_root,
                f"{chart_sidecar_stem}--{child_label}",
                inherited=license_content,
                chart_depth=chart_depth + 1,
                resolve_license=resolve_license,
            )

        for child_label, child_data in nested_archives.get(chart_root, []):
            child_label = re.sub(r"[^A-Za-z0-9_.-]", "_", child_label)
            for name, content in chart_license(
                child_data,
                f"{chart_sidecar_stem}--{child_label}",
                inherited_license=license_content,
                depth=chart_depth + 1,
                resolve_content=resolve_license,
            ).items():
                if name in sidecars:
                    raise RuntimeError(f"duplicate license sidecar name {name}")
                sidecars[name] = content

    visit(
        root_chart_path,
        sidecar_stem,
        root_license,
        inherited_license,
        resolve_license=resolve_content,
        pinned_notice=root_notice,
    )
    return sidecars


def collect_archive_licenses(
    archive_path: Path,
    root_license: tuple[str, bytes] | None = None,
    root_notice: tuple[str, bytes] | None = None,
) -> dict[str, bytes]:
    """Return sidecars needed for this chart archive and every nested subchart."""
    return chart_license(
        archive_path.read_bytes(),
        archive_path.stem,
        root_license,
        root_notice=root_notice,
    )


def required_sidecar_names(archive_path: Path) -> set[str]:
    """Return sidecar names implied by archive chart versions, without fetching."""
    return set(
        chart_license(
            archive_path.read_bytes(), archive_path.stem, resolve_content=False
        )
    )


def check_archive_sidecars(archive_path: Path) -> None:
    """Require non-empty, version-named sidecars for this chart tree offline."""
    required = required_sidecar_names(archive_path)
    required_licenses = {name for name in required if name.endswith(".LICENSE")}
    required_notices = {name for name in required if name.endswith(".NOTICE")}
    allowed_notices = {
        f"{name.removesuffix('.LICENSE')}.NOTICE" for name in required_licenses
    }
    owner_prefix = f"{archive_path.stem}--"
    existing_licenses = {
        path.name
        for path in archive_path.parent.glob(f"{archive_path.stem}*.LICENSE")
        if path.name == f"{archive_path.stem}.LICENSE"
        or path.name.startswith(owner_prefix)
    }
    existing_notices = {
        path.name
        for path in archive_path.parent.glob(f"{archive_path.stem}*.NOTICE")
        if path.name == f"{archive_path.stem}.NOTICE"
        or path.name.startswith(owner_prefix)
    }
    missing_licenses = sorted(required_licenses - existing_licenses)
    stale_licenses = sorted(existing_licenses - required_licenses)
    missing_notices = sorted(required_notices - existing_notices)
    stale_notices = sorted(existing_notices - allowed_notices)
    expected_existing = (required_licenses & existing_licenses) | (
        (required_notices | (existing_notices & allowed_notices)) & existing_notices
    )
    empty = sorted(
        name
        for name in expected_existing
        if (archive_path.parent / name).stat().st_size == 0
    )
    if missing_licenses or stale_licenses or missing_notices or stale_notices or empty:
        if missing_licenses:
            print(
                f"{archive_path}: missing license sidecars: {', '.join(missing_licenses)}",
                file=sys.stderr,
            )
        if stale_licenses:
            print(
                f"{archive_path}: stale license sidecars: {', '.join(stale_licenses)}",
                file=sys.stderr,
            )
        if missing_notices:
            print(
                f"{archive_path}: missing embedded NOTICE sidecars: {', '.join(missing_notices)}",
                file=sys.stderr,
            )
        if stale_notices:
            print(
                f"{archive_path}: stale NOTICE sidecars: {', '.join(stale_notices)}",
                file=sys.stderr,
            )
        if empty:
            print(
                f"{archive_path}: empty license/NOTICE sidecars: {', '.join(empty)}",
                file=sys.stderr,
            )
        raise SystemExit(1)


def write_archive_sidecars(
    archive_path: Path,
    root_license: tuple[str, bytes] | None = None,
    root_notice: tuple[str, bytes] | None = None,
) -> None:
    """Write license sidecars next to the untouched chart archive."""
    sidecars = collect_archive_licenses(archive_path, root_license, root_notice)
    owner_prefix = f"{archive_path.stem}--"
    expected = set(sidecars)
    for existing in archive_path.parent.glob(f"{archive_path.stem}*.LICENSE"):
        if (
            existing.name == f"{archive_path.stem}.LICENSE"
            or existing.name.startswith(owner_prefix)
        ) and existing.name not in expected:
            existing.unlink()
    for existing in archive_path.parent.glob(f"{archive_path.stem}*.NOTICE"):
        if (
            existing.name == f"{archive_path.stem}.NOTICE"
            or existing.name.startswith(owner_prefix)
        ) and existing.name not in expected:
            existing.unlink()

    for name, content in sidecars.items():
        sidecar = archive_path.parent / name
        temporary = sidecar.with_name(f".{sidecar.name}.tmp")
        temporary.write_bytes(content)
        os.replace(temporary, sidecar)
        print(f"{archive_path}: wrote sidecar {sidecar.name}")


def main() -> None:
    if len(sys.argv) == 3 and sys.argv[1] == "--check":
        check_archive_sidecars(Path(sys.argv[2]))
    elif len(sys.argv) >= 2:
        for archive in sys.argv[1:]:
            write_archive_sidecars(Path(archive))
    else:
        raise SystemExit(
            "usage: helm_chart_licenses.py [--check] CHART_ARCHIVE.tgz [CHART_ARCHIVE.tgz ...]"
        )


if __name__ == "__main__":
    main()
