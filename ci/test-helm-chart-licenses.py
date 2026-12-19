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
import urllib.error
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
    def test_fetches_root_license_when_github_api_is_unavailable(self):
        class Response:
            def __enter__(self):
                return self

            def __exit__(self, *_args):
                return False

            def read(self):
                return b"Apache License Version 2.0\n"

        def fake_urlopen(request, timeout):
            url = request.full_url if hasattr(request, "full_url") else request
            if "api.github.com" in url or "/main/" in url:
                raise urllib.error.URLError("blocked")
            if url.endswith("/master/LICENSE"):
                return Response()
            raise urllib.error.URLError("not found")

        with patch.object(helm_chart_licenses.urllib.request, "urlopen", fake_urlopen):
            self.assertEqual(
                helm_chart_licenses.fetch_license(
                    "https://github.com/aws/eks-charts", False
                ),
                ("LICENSE", b"Apache License Version 2.0\n"),
            )

    def test_does_not_probe_guessed_notice_urls_after_empty_root_listing(self):
        class Response:
            def __enter__(self):
                return self

            def __exit__(self, *_args):
                return False

            def read(self):
                return b"[]"

        requests = []

        def root_listing(request, timeout):
            requests.append(request.full_url)
            return Response()

        with patch.object(helm_chart_licenses.urllib.request, "urlopen", root_listing):
            self.assertIsNone(
                helm_chart_licenses.fetch_notice(
                    "https://github.com/example/no-notice", False
                )
            )
        self.assertEqual(
            requests, ["https://api.github.com/repos/example/no-notice/contents/"]
        )

    def test_prefers_explicit_license_and_chart_source_links(self):
        chart = {
            "home": "https://example.test/home",
            "sources": ["https://github.com/example/application"],
            "annotations": {
                "artifacthub.io/links": (
                    "- name: Chart Source\n"
                    "  url: https://github.com/example/charts\n"
                    "- name: License\n"
                    "  url: https://github.com/example/charts/blob/main/LICENSE\n"
                )
            },
        }
        self.assertEqual(
            helm_chart_licenses.license_links(chart),
            [
                ("https://github.com/example/charts/blob/main/LICENSE", True),
                ("https://github.com/example/charts", False),
                ("https://example.test/home", False),
                ("https://github.com/example/application", False),
            ],
        )

    def test_prefers_explicit_notice_and_chart_source_links(self):
        chart = {
            "home": "https://example.test/home",
            "annotations": {
                "artifacthub.io/links": (
                    "- name: Chart Source\n"
                    "  url: https://github.com/example/charts\n"
                    "- name: NOTICE\n"
                    "  url: https://github.com/example/charts/blob/main/NOTICE\n"
                )
            },
        }
        self.assertEqual(
            helm_chart_licenses.notice_links(chart),
            [
                ("https://github.com/example/charts/blob/main/NOTICE", True),
                ("https://github.com/example/charts", False),
            ],
        )

    def test_offline_check_requires_explicitly_linked_notice(self):
        archive = chart_archive(
            "charted",
            "apiVersion: v2\nname: charted\nversion: 1.0.0\n"
            "annotations:\n"
            "  artifacthub.io/links: |\n"
            "    - name: NOTICE\n"
            "      url: https://github.com/example/chart/blob/main/NOTICE\n",
            {},
        )
        with tempfile.TemporaryDirectory() as temp:
            archive_path = Path(temp) / "charted-1.0.0.tgz"
            archive_path.write_bytes(archive)
            self.assertEqual(
                helm_chart_licenses.required_sidecar_names(archive_path),
                {"charted-1.0.0.LICENSE", "charted-1.0.0.NOTICE"},
            )

    def test_collects_root_and_unpacked_nested_dependency_licenses(self):
        parent = chart_archive(
            "parent",
            "apiVersion: v2\nname: parent\nversion: 2.0.0\nhome: https://example.invalid\n",
            {
                "charts/child/Chart.yaml": b"apiVersion: v2\nname: child\nversion: 1.0.0\n",
                "charts/child/LICENSE": b"child license\n",
                "charts/child/NOTICE": b"child attribution\n",
                "charts/child/charts/grandchild/Chart.yaml": (
                    b"apiVersion: v2\nname: grandchild\nversion: 3.0.0\n"
                ),
                "charts/child/charts/grandchild/LICENSE": b"grandchild license\n",
                "charts/child/charts/crds/Chart.yaml": (
                    b"apiVersion: v2\nname: crds\nversion: 0.0.0\n"
                ),
            },
        )

        with tempfile.TemporaryDirectory() as temp:
            archive_path = Path(temp) / "parent-2.0.0.tgz"
            archive_path.write_bytes(parent)
            with patch.object(
                helm_chart_licenses,
                "fetch_license",
                return_value=("LICENSE", b"parent license\n"),
            ), patch.object(
                helm_chart_licenses,
                "fetch_notice",
                return_value=("NOTICE", b"parent notice\n"),
            ):
                sidecars = helm_chart_licenses.collect_archive_licenses(archive_path)
                with self.assertRaises(SystemExit):
                    helm_chart_licenses.check_archive_sidecars(archive_path)
                helm_chart_licenses.write_archive_sidecars(archive_path)

            self.assertEqual(
                sidecars,
                {
                    "parent-2.0.0.LICENSE": b"parent license\n",
                    "parent-2.0.0.NOTICE": b"parent notice\n",
                    "parent-2.0.0--child-1.0.0.LICENSE": b"child license\n",
                    "parent-2.0.0--child-1.0.0.NOTICE": b"child attribution\n",
                    "parent-2.0.0--child-1.0.0--grandchild-3.0.0.LICENSE": (
                        b"grandchild license\n"
                    ),
                    "parent-2.0.0--child-1.0.0--crds-0.0.0.LICENSE": (
                        b"child license\n"
                    ),
                },
            )
            self.assertEqual(archive_path.read_bytes(), parent)
            for filename, content in sidecars.items():
                self.assertEqual((Path(temp) / filename).read_bytes(), content)
            helm_chart_licenses.check_archive_sidecars(archive_path)

            stale_sidecar = Path(temp) / "parent-2.0.0--old-chart-0.1.0.LICENSE"
            stale_sidecar.write_text("stale license\n")
            with self.assertRaises(SystemExit):
                helm_chart_licenses.check_archive_sidecars(archive_path)
            stale_notice = Path(temp) / "parent-2.0.0--old-chart-0.1.0.NOTICE"
            stale_notice.write_text("stale attribution\n")
            with self.assertRaises(SystemExit):
                helm_chart_licenses.check_archive_sidecars(archive_path)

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
                archive_path,
                ("LICENSE", b"pinned license\n"),
                ("NOTICE", b"pinned notice\n"),
            )
        self.assertEqual(
            sidecars,
            {
                "git-chart-1.0.0.LICENSE": b"pinned license\n",
                "git-chart-1.0.0.NOTICE": b"pinned notice\n",
            },
        )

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
