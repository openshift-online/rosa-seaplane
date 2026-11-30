#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.10"
# dependencies = ["PyYAML>=6.0"]
# ///
"""Vendor charts from the Git sources pinned in Chart.sources.yaml."""

from __future__ import annotations

import gzip
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zlib
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath

import yaml
from helm_chart_licenses import collect_archive_licenses


def helm_dependency_metadata(dependency: dict) -> dict:
    """Return fields in Helm's chart.Dependency JSON field order."""
    fields = (
        ("name", "name"),
        ("version", "version"),
        ("repository", "repository"),
        ("condition", "condition"),
        ("tags", "tags"),
        ("enabled", "enabled"),
        ("import-values", "import-values"),
        ("alias", "alias"),
    )
    result = {}
    for json_key, yaml_key in fields:
        value = dependency.get(yaml_key)
        if json_key in ("name", "repository") or value not in (None, "", [], False):
            result[json_key] = value
    return result


def sync_chart_lock(chart_dir: Path, dependencies: list[dict]) -> None:
    """Write a Helm-compatible lock for exact-version Git dependencies."""
    locked = [helm_dependency_metadata(dependency) for dependency in dependencies]
    payload = json.dumps([locked, locked], separators=(",", ":")).encode()
    digest = "sha256:" + hashlib.sha256(payload).hexdigest()
    lock_file = chart_dir / "Chart.lock"

    if lock_file.exists():
        current = yaml.safe_load(lock_file.read_text()) or {}
        current_dependencies = current.get("dependencies", [])
        current_metadata = [helm_dependency_metadata(item) for item in current_dependencies]
        if current.get("digest") == digest and current_metadata == locked:
            return

    lock = {
        "dependencies": locked,
        "digest": digest,
        "generated": datetime.now(timezone.utc).isoformat(),
    }
    lock_file.write_text(yaml.safe_dump(lock, sort_keys=False))


def run(*args: str, stdout=None) -> str:
    if stdout is None:
        result = subprocess.run(args, check=True, text=True, capture_output=True)
        return result.stdout.strip()
    subprocess.run(args, check=True, stdout=stdout)
    return ""


def packaged_chart_license(source_tar: Path, chart_name: str) -> tuple[str, bytes] | None:
    """Return a license already present at the chart root in the source tar."""
    with tarfile.open(source_tar, mode="r:") as archive:
        for member in archive.getmembers():
            if (
                len(PurePosixPath(member.name).parts) == 2
                and PurePosixPath(member.name).parts[0] == chart_name
                and re.fullmatch(
                    r"(?i)license(?:[._-].*)?", PurePosixPath(member.name).name
                )
                and member.isfile()
            ):
                content = archive.extractfile(member)
                if content is not None:
                    return PurePosixPath(member.name).name, content.read()
    return None


def packaged_chart_notice(source_tar: Path, chart_name: str) -> tuple[str, bytes] | None:
    """Return a NOTICE already present at the chart root in the source tar."""
    with tarfile.open(source_tar, mode="r:") as archive:
        for member in archive.getmembers():
            if (
                len(PurePosixPath(member.name).parts) == 2
                and PurePosixPath(member.name).parts[0] == chart_name
                and re.fullmatch(
                    r"(?i)notices?(?:[._-].*)?", PurePosixPath(member.name).name
                )
                and member.isfile()
            ):
                content = archive.extractfile(member)
                if content is not None:
                    return PurePosixPath(member.name).name, content.read()
    return None


def repository_license(clone: Path, revision: str, chart_name: str) -> tuple[str, bytes] | None:
    """Read a source repository's root license at the pinned revision."""
    result = subprocess.run(
        ["git", "-C", str(clone), "ls-tree", "-z", revision],
        check=True,
        capture_output=True,
    )
    candidates = []
    for entry in result.stdout.split(b"\0"):
        if not entry:
            continue
        metadata, raw_name = entry.split(b"\t", 1)
        mode, object_type, _object_id = metadata.decode("ascii").split()
        name = os.fsdecode(raw_name)
        if mode in {"100644", "100755"} and object_type == "blob" and re.fullmatch(
            r"(?i)license(?:[._-].*)?", name
        ):
            candidates.append((name.lower() != "license", name))

    if not candidates:
        print(f"No root LICENSE file found for {chart_name}; packaging chart as-is")
        return None

    _sort_after_exact_license, license_name = min(candidates)
    content = subprocess.run(
        ["git", "-C", str(clone), "show", f"{revision}:{license_name}"],
        check=True,
        capture_output=True,
    ).stdout
    print(f"Found source repository license {license_name} for {chart_name}")
    return license_name, content


def repository_notice(clone: Path, revision: str, chart_name: str) -> tuple[str, bytes] | None:
    """Read a source repository's root NOTICE at the pinned revision."""
    result = subprocess.run(
        ["git", "-C", str(clone), "ls-tree", "-z", revision],
        check=True,
        capture_output=True,
    )
    candidates = []
    for entry in result.stdout.split(b"\0"):
        if not entry:
            continue
        metadata, raw_name = entry.split(b"\t", 1)
        mode, object_type, _object_id = metadata.decode("ascii").split()
        name = os.fsdecode(raw_name)
        if mode in {"100644", "100755"} and object_type == "blob" and re.fullmatch(
            r"(?i)notices?(?:[._-].*)?", name
        ):
            candidates.append((name.lower() != "notice", name))

    if not candidates:
        print(f"No root NOTICE file found for {chart_name}")
        return None

    _sort_after_exact_notice, notice_name = min(candidates)
    content = subprocess.run(
        ["git", "-C", str(clone), "show", f"{revision}:{notice_name}"],
        check=True,
        capture_output=True,
    ).stdout
    print(f"Found source repository NOTICE {notice_name} for {chart_name}")
    return notice_name, content


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: vendor-git-helm-chart.py CHART_DIR")

    chart_dir = Path(sys.argv[1]).resolve()
    chart_file = chart_dir / "Chart.yaml"
    source_file = chart_dir / "Chart.sources.yaml"
    chart_meta = yaml.safe_load(chart_file.read_text())
    source_meta = yaml.safe_load(source_file.read_text())
    dependencies = chart_meta.get("dependencies", [])
    sources = source_meta.get("sources", [])

    if len(dependencies) != len(sources):
        raise SystemExit("Chart.sources.yaml must pin every dependency in Chart.yaml")

    source_by_name = {source["name"]: source for source in sources}
    if len(source_by_name) != len(sources):
        raise SystemExit("Chart.sources.yaml contains duplicate dependency names")

    prepared: list[tuple[str, Path, str, dict[str, bytes]]] = []
    with tempfile.TemporaryDirectory(prefix="helm-git-vendor-") as temp:
        temp_dir = Path(temp)

        for dependency in dependencies:
            name = dependency["name"]
            source = source_by_name.get(name)
            if source is None:
                raise SystemExit(f"missing Git source for dependency {name}")

            repository = source["repository"]
            revision = source["revision"]
            chart_path = source["chartPath"]
            expected_version = str(dependency["version"])

            if dependency.get("repository") != f"git+{repository}":
                raise SystemExit(
                    f"Chart.yaml repository for {name} must be git+{repository}"
                )
            if not re.fullmatch(r"[0-9a-f]{40}", revision):
                raise SystemExit(f"{name} must be pinned to a full 40-character commit SHA")
            chart_subpath = PurePosixPath(chart_path)
            if chart_subpath.is_absolute() or ".." in chart_subpath.parts:
                raise SystemExit(f"invalid chartPath for {name}: {chart_path}")

            clone = temp_dir / f"{name}-repo"
            run("git", "init", "--quiet", str(clone))
            run("git", "-C", str(clone), "remote", "add", "origin", repository)
            print(f"Fetching {repository} at {revision}")
            run("git", "-C", str(clone), "fetch", "--quiet", "--depth=1", "origin", revision)
            resolved = run("git", "-C", str(clone), "rev-parse", "FETCH_HEAD^{commit}")
            if resolved != revision:
                raise SystemExit(f"fetched {resolved}, expected {revision} for {name}")

            source_tar = temp_dir / f"{name}-source.tar"
            with source_tar.open("wb") as output:
                run(
                    "git",
                    "-C",
                    str(clone),
                    "archive",
                    "--format=tar",
                    f"--prefix={name}/",
                    f"{resolved}:{chart_path}",
                    stdout=output,
                )

            license_file = packaged_chart_license(source_tar, name)
            if license_file is None:
                license_file = repository_license(clone, resolved, name)
            notice_file = packaged_chart_notice(source_tar, name)
            if notice_file is None:
                notice_file = repository_notice(clone, resolved, name)

            archive_name = f"{name}-{expected_version}.tgz"
            packaged = temp_dir / archive_name
            run(
                sys.executable,
                str(Path(__file__).with_name("package-git-helm-chart.py")),
                str(source_tar),
                str(packaged),
            )

            with tarfile.open(packaged, mode="r:gz") as bundle:
                chart_yaml = bundle.extractfile(f"{name}/Chart.yaml")
                if chart_yaml is None:
                    raise SystemExit(f"Git source for {name} does not contain Chart.yaml")
                packaged_meta = yaml.safe_load(chart_yaml.read())
            if packaged_meta.get("name") != name or str(packaged_meta.get("version")) != expected_version:
                raise SystemExit(
                    f"Git chart metadata mismatch for {name}: "
                    f"got {packaged_meta.get('name')}@{packaged_meta.get('version')}, "
                    f"expected {name}@{expected_version}"
                )

            with gzip.open(packaged, "rb") as packaged_tar:
                digest = hashlib.sha256(packaged_tar.read()).hexdigest()
            license_sidecars = collect_archive_licenses(
                packaged, license_file, notice_file
            )
            prepared.append((archive_name, packaged, digest, license_sidecars))

        # Validate and prepare every dependency before changing the lock or
        # charts/ contents. This prevents a failed fetch/package from leaving a
        # partially updated vendor directory.
        sync_chart_lock(chart_dir, dependencies)
        charts_dir = chart_dir / "charts"
        charts_dir.mkdir(parents=True, exist_ok=True)
        expected_archives = {archive_name for archive_name, _, _, _ in prepared}
        expected_sidecars = {
            sidecar_name
            for _, _, _, sidecars in prepared
            for sidecar_name in sidecars
        }
        for existing in charts_dir.glob("*.tgz"):
            if existing.name not in expected_archives:
                existing.unlink()
        for existing in charts_dir.glob("*.LICENSE"):
            if existing.name not in expected_sidecars:
                existing.unlink()
        for existing in charts_dir.glob("*.NOTICE"):
            if existing.name not in expected_sidecars:
                existing.unlink()

        checksums = []
        for archive_name, packaged, digest, license_sidecars in prepared:
            archive = charts_dir / archive_name
            existing_digest = None
            if archive.exists():
                try:
                    with gzip.open(archive, "rb") as existing_tar:
                        existing_digest = hashlib.sha256(existing_tar.read()).hexdigest()
                except (OSError, EOFError, zlib.error):
                    pass

            if existing_digest == digest:
                print(f"Keeping existing {archive_name}; chart contents are unchanged")
            else:
                staged_archive = archive.with_name(f".{archive.name}.tmp")
                shutil.copyfile(packaged, staged_archive)
                os.replace(staged_archive, archive)

            for sidecar_name, content in license_sidecars.items():
                license_sidecar = charts_dir / sidecar_name
                staged_license = license_sidecar.with_name(f".{license_sidecar.name}.tmp")
                staged_license.write_bytes(content)
                os.replace(staged_license, license_sidecar)
                print(f"Wrote sidecar {license_sidecar.name}")

            checksums.append(f"{digest}  charts/{archive_name}")
            print(f"Vendored {archive_name} (sha256:{digest})")

    checksum_file = chart_dir / "Chart.sources.sha256"
    checksum_file.write_text(
        "# SHA-256 of the normalized uncompressed tar payload (gzip output can vary by toolchain).\n"
        + "\n".join(sorted(checksums))
        + "\n"
    )


if __name__ == "__main__":
    main()
