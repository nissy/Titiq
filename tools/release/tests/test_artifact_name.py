"""Regression coverage for the canonical public asset naming contract."""
from __future__ import annotations

from pathlib import Path
import subprocess
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from artifact_name import ReleaseTarget, artifact_name


class ArtifactNamingTests(unittest.TestCase):
    def test_all_approved_targets(self):
        cases = (
            ("macos", "universal", "pkg", "Mozcot_v1.0.0_macos_universal.pkg"),
        )
        for os_name, arch, package_format, expected in cases:
            with self.subTest(target=expected):
                self.assertEqual(
                    artifact_name("1.0.0", ReleaseTarget(os_name, arch, package_format)),
                    expected,
                )

    def test_version_is_canonical_and_safe(self):
        target = ReleaseTarget("macos", "universal", "pkg")
        for version in (
            "", "v1.0.0", "01.0.0", "1.00.0", "1.0.00", "1.0", "1.0.0-rc1",
            "1.0.0\n", "1.0.0/evil", "1.0.0\\evil", "1.0.0;echo hi",
            "１.０.０", "1.0.0" + "0" * 40,
        ):
            with self.subTest(version=version), self.assertRaises(ValueError):
                artifact_name(version, target)
        self.assertEqual(artifact_name("0.0.0", target), "Mozcot_v0.0.0_macos_universal.pkg")
        self.assertEqual(artifact_name("12.34.567", target), "Mozcot_v12.34.567_macos_universal.pkg")

    def test_unapproved_combinations_fail_closed(self):
        for target in (
            ReleaseTarget("windows", "x64", "msi"),
            ReleaseTarget("windows", "universal", "msi"),
            ReleaseTarget("macos", "x64", "pkg"),
            ReleaseTarget("linux", "x64", "deb"),
            ReleaseTarget("linux", "arm64", "rpm"),
            ReleaseTarget("windows", "x64", "exe"),
            ReleaseTarget("Windows", "x64", "msi"),
            ReleaseTarget("macos", "universal", "msi"),
        ):
            with self.subTest(target=target), self.assertRaises(ValueError):
                artifact_name("1.0.0", target)

    def test_cli_exact_stdout_and_error_status(self):
        script = Path(__file__).resolve().parents[1] / "artifact_name.py"
        command = [sys.executable, str(script), "--version", "1.0.0", "--os", "macos",
                   "--arch", "universal", "--format", "pkg"]
        result = subprocess.run(command, capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "Mozcot_v1.0.0_macos_universal.pkg\n")
        self.assertEqual(result.stderr, "")
        command[-1] = "msi"
        result = subprocess.run(command, capture_output=True, text=True, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
