# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Use synthetic repository snapshots, without changing any checkout."""

import unittest

from check_docs import check


def findings(old, new):
    changed = {p for p in old.keys() | new.keys() if old.get(p) != new.get(p)}
    return list(check(set(old), set(new), changed, old.__getitem__, new.__getitem__))


class DocsTest(unittest.TestCase):
    def test_headings_and_relative_files(self):
        docs = {"README.md": "[a](docs/a.md#入力-test-1)\n[b](https://example.org)",
                "docs/a.md": "# 入力 Test\n## 入力 Test\n[t](../src/a.cc)",
                "src/a.cc": ""}
        self.assertEqual(findings({}, docs), [])
        changed = dict(docs)
        changed["docs/a.md"] = "# 入力 Test\n[t](../src/a.cc)"
        del changed["src/a.cc"]
        errors = [s for level, s in findings(docs, changed) if level == "ERROR"]
        self.assertEqual(len(errors), 2)
        self.assertIn("missing heading", "\n".join(errors))
        self.assertIn("missing target", "\n".join(errors))

    def test_same_page_and_fences(self):
        text = "# OK\n[a](#ok)\n```md\n# Bad\n[a](missing.md)\n```"
        self.assertEqual(findings({}, {"docs/a.md": text}), [])
        result = findings({}, {"docs/a.md": text + "\n[b](#bad)"})
        self.assertEqual(len(result), 1)
        self.assertIn("missing heading", result[0][1])

    def test_new_breakage_only(self):
        broken = "[lost](gone.md)\n"
        old = {"README.md": broken}
        self.assertEqual(findings(old, old), [])
        self.assertEqual(len(findings(old, {"README.md": broken * 2})), 1)

    def test_commands_and_history(self):
        history = "## 過去の記録\n### 例\n```sh\ntools/check.zsh\n```"
        self.assertEqual(findings({}, {"docs/a.md": history}), [])
        new = history + "\n## Current\n```sh\ntools/check.zsh\n```\n`tools/lost.py`"
        self.assertEqual([level for level, _ in findings({}, {"docs/a.md": new})],
                         ["REVIEW", "REVIEW"])

    def test_removed_test_and_guide_review(self):
        for path, declaration in (("src/MacTests.swift", "@Test func abc() {}"),
                                  ("src/a_test.cc", "TEST_F(A,\n abc) {}"),
                                  ("tools/a_test.py", "def abc(): pass")):
            old = {"docs/a.md": "`abc`", path: declaration}
            new = {**old, path: declaration.replace("abc", "xyz")}
            messages = [msg for _, msg in findings(old, new)]
            self.assertTrue(any("removed test name abc" in m for m in messages))
            self.assertTrue(any("no guide changed" in m for m in messages))
            new["docs/a.md"] = "`xyz`"
            self.assertEqual(findings(old, new), [])

    def test_single_reason_for_related_changes(self):
        messages = findings({}, {"tools/a.py": "", "tools/b.py": ""})
        self.assertEqual([level for level, _ in messages], ["REVIEW"])

    def test_unrelated_edit_does_not_hide_reference(self):
        old = {"docs/a.md": "`tools/a.py`", "tools/a.py": ""}
        new = {**old, "tools/a.py": "pass", "README.md": "New"}
        self.assertEqual(findings(old, new), [
            ("INFO", "docs/a.md: references changed files")])


if __name__ == "__main__":
    unittest.main()
