#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.10"
# dependencies = ["PyYAML>=6.0"]
# ///
"""Unit tests for Helm chart license sidecar collection."""

from __future__ import annotations

import io
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import helm_chart_licenses


def chart_archive(name: str, chart_yaml: str, files: dict[str, bytes]) -> bytes:
    """Build a minimal Helm chart archive for an isolated fixture."""
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w:gz") as archive:
        members = {"Chart.yaml": chart_yaml.encode(), **files}
        for filename, content in members.items():
            member = tarfile.TarInfo(f"{name}/{filename}")
            member.size = len(content)
            archive.addfile(member, io.BytesIO(content))
    return output.getvalue()


class HelmChartLicenseTests(unittest.TestCase):
    def test_collects_root_and_nested_dependency_licenses(self):
        child = chart_archive(
            "child",
            "apiVersion: v2\nname: child\nversion: 1.0.0\n",
            {"LICENSE": b"child license\n"},
        )
        parent = chart_archive(
            "parent",
            "apiVersion: v2\nname: parent\nversion: 2.0.0\nhome: https://example.invalid\n",
            {"charts/child-1.0.0.tgz": child},
        )

        with tempfile.TemporaryDirectory() as temp:
            archive_path = Path(temp) / "parent-2.0.0.tgz"
            archive_path.write_bytes(parent)
            with patch.object(
                helm_chart_licenses,
                "fetch_license",
                return_value=("LICENSE", b"parent license\n"),
            ):
                sidecars = helm_chart_licenses.collect_archive_licenses(archive_path)
                helm_chart_licenses.write_archive_sidecars(archive_path)

            self.assertEqual(
                sidecars,
                {
                    "parent-2.0.0.LICENSE": b"parent license\n",
                    "parent-2.0.0--child-1.0.0.LICENSE": b"child license\n",
                },
            )
            self.assertEqual(archive_path.read_bytes(), parent)
            for filename, content in sidecars.items():
                self.assertEqual((Path(temp) / filename).read_bytes(), content)

    def test_uses_pinned_license_as_root_fallback(self):
        archive = chart_archive(
            "git-chart",
            "apiVersion: v2\nname: git-chart\nversion: 1.0.0\n",
            {},
        )
        with tempfile.TemporaryDirectory() as temp:
            archive_path = Path(temp) / "git-chart-1.0.0.tgz"
            archive_path.write_bytes(archive)
            sidecars = helm_chart_licenses.collect_archive_licenses(
                archive_path, ("LICENSE", b"pinned license\n")
            )
        self.assertEqual(sidecars, {"git-chart-1.0.0.LICENSE": b"pinned license\n"})

    def test_fails_if_no_license_can_be_resolved(self):
        archive = chart_archive(
            "unlicensed",
            "apiVersion: v2\nname: unlicensed\nversion: 1.0.0\n",
            {},
        )
        with patch.object(helm_chart_licenses, "fetch_license", return_value=None):
            with self.assertRaisesRegex(RuntimeError, "no LICENSE found"):
                helm_chart_licenses.chart_license(archive, "unlicensed-1.0.0")


if __name__ == "__main__":
    unittest.main()
