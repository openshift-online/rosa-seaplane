import hashlib
import io
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest
import zipfile


SOURCE_DIR = Path(__file__).resolve().parent


class PackageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        # Exercise the real build script offline with an installer that models
        # pip's default bytecode generation and requirement-dependent contents.
        installer = self.root / "installer"
        installer.mkdir()
        (installer / "pip.py").write_text(
            "import hashlib, pathlib, py_compile, sys\n"
            "target = pathlib.Path(sys.argv[sys.argv.index('--target') + 1])\n"
            "requirements = pathlib.Path(sys.argv[sys.argv.index('-r') + 1])\n"
            "dependency = target / 'dependency.py'\n"
            "dependency.write_text('requirements = ' + repr(\n"
            "    hashlib.sha256(requirements.read_bytes()).hexdigest()) + '\\n')\n"
            "if '--no-compile' not in sys.argv:\n"
            "    py_compile.compile(str(dependency), doraise=True)\n"
        )
        self.env = dict(os.environ, PYTHONPATH=str(installer))

    def checkout(self, name):
        directory = self.root / name / "sso_authorizer"
        directory.mkdir(parents=True)
        for filename in ("package.sh", "requirements.txt", "authorizer.py"):
            shutil.copyfile(SOURCE_DIR / filename, directory / filename)
        return directory

    def build(self, directory, umask=0o022):
        return subprocess.run(
            ["bash", str(directory / "package.sh")],
            env=self.env,
            umask=umask,
            check=True,
            capture_output=True,
            text=True,
        )

    def archive_hash(self, directory):
        # Include filesystem metadata, as a ZIP packager can, and apply the
        # same cache-marker exclusion as Terraform's archive_file data source.
        package = directory / "package"
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as output:
            for path in sorted(package.rglob("*")):
                if path.is_file() and path.name != ".requirements.sha256":
                    metadata = path.stat()
                    entry = zipfile.ZipInfo(
                        path.relative_to(package).as_posix(),
                        time.gmtime(metadata.st_mtime)[:6],
                    )
                    entry.external_attr = metadata.st_mode << 16
                    output.writestr(
                        entry, path.read_bytes(), compress_type=zipfile.ZIP_DEFLATED
                    )
        return hashlib.sha256(archive.getvalue()).hexdigest()

    def test_clean_builds_are_identical_across_paths_times_and_umasks(self):
        first = self.checkout("first")
        second = self.checkout("second")
        os.utime(first / "authorizer.py", (1600000000, 1600000000))
        os.utime(second / "authorizer.py", (1700000000, 1700000000))
        self.build(first, umask=0o022)
        self.build(second, umask=0o077)

        self.assertEqual(self.archive_hash(first), self.archive_hash(second))
        self.assertEqual(
            (first / "package/.requirements.sha256").read_bytes(),
            (second / "package/.requirements.sha256").read_bytes(),
        )
        self.assertFalse(list((first / "package").rglob("*.pyc")))

    def test_cache_reuse_and_input_changes(self):
        directory = self.checkout("cached")
        self.build(directory)
        before = self.archive_hash(directory)
        self.assertNotIn("Built Lambda package", self.build(directory).stderr)
        self.assertEqual(before, self.archive_hash(directory))

        for filename in ("authorizer.py", "requirements.txt", "package.sh"):
            with self.subTest(filename=filename):
                marker = directory / "package/.requirements.sha256"
                old_marker = marker.read_bytes()
                before = self.archive_hash(directory)
                with (directory / filename).open("a") as source:
                    source.write(
                        "\nfixture==1.0.0\n"
                        if filename == "requirements.txt"
                        else "\n# Changed input\n"
                    )
                self.assertIn("Built Lambda package", self.build(directory).stderr)
                self.assertNotEqual(old_marker, marker.read_bytes())
                if filename != "package.sh":
                    self.assertNotEqual(before, self.archive_hash(directory))


if __name__ == "__main__":
    unittest.main()
