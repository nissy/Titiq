# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Offline examples for the read-only operations report."""

import json
import unittest
from unittest.mock import patch

import check_operations as ops


def connection(*rows):
    return {"totalCount": len(rows), "nodes": list(rows)}


def report(status="Ready", state="OPEN", body="", blockers=(), refs="Refs #42", missing=(), full=False):
    fields = connection(*({"field": {"name": field}, "name": status}
                          for field in ops.FIELDS - set(missing)))
    item = {"type": "ISSUE", "content": {"id": "i"}, "fieldValues": fields}
    issue = {"number": 42, "state": state, "body": body,
             "blockedBy": connection(*({"state": b} for b in blockers))}
    pr = {"number": 88, "body": refs}
    return "\n".join(level + " " + message for level, message in
                     ops.audit({"a": item}, {"i": issue}, {"p": pr}, full))


class OperationsTest(unittest.TestCase):
    def test_matching_status(self):
        for text in (report(), report("Done", "CLOSED"),
                     report("Blocked", body="保留理由　確認中\n再開条件　確認後"),
                     report("Blocked", body="保留理由：回答待ち\n再開条件：確認後")):
            self.assertNotIn("ERROR", text)
            self.assertNotIn("REVIEW", text)

    def test_blocked_fields_need_content(self):
        for body in ("**保留理由**：\n**再開条件**：", "- __保留理由：__　\n- __解除条件：__",
                     "待ち。完了後に確認。\n**保留理由**：<!-- later -->\n**再開条件**："):
            self.assertEqual(report("Blocked", body=body).count("REVIEW"), 2)
        self.assertNotIn("REVIEW", report("Blocked", body="- **保留理由**：回答待ち\n- **再開条件：** 返信あり"))
        text = report("Blocked", body="**保留理由**：確認中\n**再開条件**： ")
        self.assertIn("再開条件", text)
        self.assertNotIn("保留理由", text)

    def test_blocked_fields_ignore_html_spacing(self):
        for blank in ("<br>", "&nbsp;", "&#160;", "<br />&nbsp;"):
            with self.subTest(blank=blank):
                text = report("Blocked", body=f"保留理由：回答待ち\n再開条件：{blank}")
                self.assertIn("再開条件", text)
                self.assertNotIn("保留理由", text)
        self.assertNotIn("REVIEW", report("Blocked", body="保留理由：確認中<BR>&nbsp;再開条件：&nbsp;確認後"))

    def test_blocked_fallback_only_without_labels(self):
        self.assertNotIn("REVIEW", report("Blocked", body="回答待ち。確認完了後に再開。"))
        self.assertNotIn("REVIEW", report("Blocked", body="1. 理由：確認中\n2. 解除条件：確認後"))
        for body, missing in (("- **保留理由**：回答待ち。確認完了後に再開。", "再開条件"),
                              ("1. **保留理由**：回答待ち。確認完了後に再開。", "再開条件"),
                              ("2) **解除条件**：回答待ちの完了後", "保留理由"),
                              ("回答待ち。\n- **再開条件**：確認完了後", "保留理由")):
            with self.subTest(body=body):
                text = report("Blocked", body=body)
                self.assertEqual(text.count("REVIEW"), 1)
                self.assertIn(missing, text)

    def test_unfinished_dependency(self):
        self.assertIn("REVIEW #42 Ready", report(blockers=["CLOSED", "OPEN"]))
        self.assertNotIn("REVIEW", report(blockers=["CLOSED"]))

    def test_status_and_required_fields(self):
        for text in (report("Ready", "CLOSED"), report("Done")):
            self.assertIn("ERROR #42", text)
        for field in ops.FIELDS:
            self.assertIn("未設定 " + field, report(missing=[field]))
        self.assertIn(("ERROR", "#42 Project 未登録"),
                      list(ops.audit({}, {"i": {"number": 42, "state": "OPEN"}}, {})))

    def test_reviews_without_body_leak(self):
        text = report("Blocked", body="secret", refs="<!-- Refs #42 --> #88",
                      blockers=["CLOSED"], full=True)
        for key in ("保留理由", "再開条件", "先行課題", "REVIEW PR #88"):
            self.assertIn(key, text)
        self.assertNotIn("secret", text)
        self.assertNotIn("先行課題がすべて終了", report(blockers=["OPEN", "CLOSED"]))
        self.assertIn("REVIEW #42 未完", report("Done", "CLOSED", "- [ ] todo", full=True))
        self.assertNotIn("未完", report("Done", "CLOSED", "- [ ] todo"))

    def test_daily_scope(self):
        trees = "worktree /old\0HEAD abc\0detached\0\0worktree /here\0HEAD def\0detached\0\0"
        for counts, status, level in [("0 1", "", "INFO"), ("1 0", "", "REVIEW"), ("0 0", " M x", "REVIEW")]:
            with patch.object(ops, "git", side_effect=["/here", trees, counts, status]):
                self.assertEqual([kind for kind, _ in ops.worktrees()], [level])

    def test_pagination(self):
        def page(key, more):
            batch = {"pageInfo": {"hasNextPage": more}, "nodes": [{"id": key}], "totalCount": 2}
            return {"data": {"repository": {"issues": batch}}}
        first, last = page("1", True), page("2", False)
        with patch.object(ops, "run", return_value=json.dumps([first, last])) as cmd:
            self.assertEqual(set(ops.fetch("issues", ops.ISSUES)), {"1", "2"})
            self.assertIn("--paginate", cmd.call_args.args)
        for pages in ([], [first], [last], [first, page("1", False)], [{"errors": [1]}]):
            with patch.object(ops, "run", return_value=json.dumps(pages)):
                with self.assertRaises(ValueError):
                    ops.fetch("issues", ops.ISSUES)
        with self.assertRaises(ValueError):
            ops.nodes({"totalCount": 2, "nodes": [{}]})

    def test_worktree_divergence_and_privacy(self):
        tree = "worktree /secret folder\0HEAD 123456789\0detached\0\0"
        for counts, changes, expected in (("8 0", "", "用途要確認"),
                                          ("0 1", "", "保留"), ("0 0", " M secret", "保留")):
            with patch.object(ops, "git", side_effect=[tree, counts, changes]):
                _, message = next(ops.worktrees(full=True))
                self.assertIn(expected, message)
                self.assertNotIn("secret", message)


if __name__ == "__main__":
    unittest.main()
