#!/usr/bin/env python3
"""Pure-Python regression tests. Runs on Linux and macOS without Mozc build."""

from __future__ import annotations

import sys
import tempfile
from pathlib import Path
import re
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import check_macos_offline_source as source_gate
import macos_offline_socket_audit as sockets


class SocketParsingTest(unittest.TestCase):
    def test_process_tree_only_descendants(self):
        sample = (
            "11 1 /Applications/Mozc.app/Mozc\n"
            "80 11 /tmp/titiq_zenz_scorer\n"
            "81 80 /tmp/child\n"
            "83 1 /usr/bin/curl\n"
        )
        self.assertEqual(set(sockets.parse_process_tree(sample, 80)), {80, 81})
        self.assertNotIn(83, sockets.parse_process_tree(sample, 80))

    def test_lsof_parsing(self):
        sample = (
            "p80\nctitiq_zenz_scorer\nf3\nn127.0.0.1:50100\n"
            "p81\ncchild\nf9\nn127.0.0.1:50100->127.0.0.1:50102\n"
        )
        self.assertEqual(sockets.parse_lsof_names(sample), [
            (80, "127.0.0.1:50100"),
            (81, "127.0.0.1:50100->127.0.0.1:50102"),
        ])


class SourceGateTest(unittest.TestCase):
    def test_test_sources_not_considered_runtime(self):
        self.assertFalse(source_gate.is_runtime_file(Path("src/mac/foo_test.mm")))
        self.assertFalse(source_gate.is_runtime_file(Path("src/zenz_scorer/foo_test_helper.cc")))
        self.assertTrue(source_gate.is_runtime_file(Path("src/mac/foo.mm")))

    def test_scorer_entrypoint_scanned(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for folder in source_gate.ROOTS:
                (root / folder).mkdir(parents=True, exist_ok=True)
            macos = root / "src/zenz_scorer/main_mac.cc"
            macos.write_text("::socket(AF_INET, SOCK_STREAM, 0);\n", encoding="utf-8")
            violations, _ = source_gate.check_source(root)
            self.assertTrue(any("src/zenz_scorer/main_mac.cc:" in item for item in violations))

    def test_each_protection_of_the_bridge_is_required(self):
        rel = "src/mac/swift_input/MozcBridge.mm"
        checks = source_gate.REQUIRED[rel]
        source = (Path(source_gate.__file__).resolve().parents[1] / rel).read_text(encoding="utf-8")

        def missing(text):
            return [name for name, rule in checks if not re.search(rule, text, flags=re.MULTILINE)]

        self.assertEqual(missing(source), [])
        # Every place that reads the protection or marks a password context.
        for word in ("IsSecureEventInputEnabled()", "set_input_field_type(Context::PASSWORD)"):
            parts = source.split(word)
            self.assertGreater(len(parts), 2)
            for i in range(1, len(parts)):
                with self.subTest(word=word, place=i):
                    self.assertTrue(missing(word.join(parts[:i]) + "none" + word.join(parts[i:])))

    def test_contract_breaks_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for folder in source_gate.ROOTS:
                (root / folder).mkdir(parents=True, exist_ok=True)
            for rel, required in source_gate.REQUIRED.items():
                path = root / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                # Test required-contract checks independently of the scan.
                path.write_text("// stub\n", encoding="utf-8")
            bad, count = source_gate.check_source(root)
            self.assertGreater(count, 0)
            self.assertTrue(any("security contract missing" in s for s in bad))
            extra = root / "src/mac/accidental_network.mm"
            extra.write_text("NSURLSession * session;\n", encoding="utf-8")
            bad, _ = source_gate.check_source(root)
            self.assertTrue(any("forbidden network session" in s for s in bad))
            extra.write_text("::socket(AF_INET, SOCK_STREAM, 0);\n", encoding="utf-8")
            bad, _ = source_gate.check_source(root)
            self.assertTrue(any("IP networking is not allowed" in s for s in bad))


if __name__ == "__main__":
    unittest.main(verbosity=2)
