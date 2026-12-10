#!/usr/bin/env python3
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Tests of keep_failures.py, on made-up run folders; nothing is built.

  python3 tools/mozcot_verify/keep_failures_test.py
"""
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import keep_failures as k  # noqa: E402  pylint: disable=wrong-import-position


def make_case(run, kind, name, status=None, reason='', files=None):
  case = run / kind / name
  case.mkdir(parents=True)
  if status:
    (case / 'result.json').write_text(json.dumps({'name': name, 'status': status,
                                                  'reason': reason}))
  for file, text in (files or {}).items():
    (case / file).write_text(text)
  return case


class KeepFailuresTest(unittest.TestCase):

  def setUp(self):
    self.tmp = tempfile.TemporaryDirectory()
    self.root = Path(self.tmp.name)
    self.to = self.root / 'failures'

  def tearDown(self):
    self.tmp.cleanup()

  def run_folder(self, name, summary='RESULT PASS\n'):
    run = self.root / name
    run.mkdir()
    (run / 'summary.txt').write_text(summary)
    return run

  def test_passed_run_keeps_nothing(self):
    run = self.run_folder('20261210-120000')
    make_case(run, 'editor', 'a', 'PASS')
    make_case(run, 'editor', 'b', 'KNOWN', 'known')
    make_case(run, 'editor', 'c', 'FIXED')
    make_case(run, 'session', 'z', 'SKIP', 'no Zenz runtime given (--zenz_runtime)')
    self.assertIsNone(k.keep_failures(run, self.to))
    self.assertFalse(self.to.exists())

  def test_failed_case_keeps_its_records(self):
    run = self.run_folder('20261210-120000', 'FAIL zenz_after_commit_in_silent_app\n')
    make_case(run, 'editor', 'ok', 'PASS')
    make_case(run, 'editor', 'zenz_after_commit_in_silent_app', 'FAIL',
              files={'zenz_trace.log': '1 start\n', 'scorer.log': 'loaded\n',
                     'stderr.log': '', 'shot.png': 'png'})
    make_case(run, 'editor', 'crashed')  # no result.json
    make_case(run, 'editor', 'slow.first_try', 'FAIL')
    make_case(run, 'editor', 'slow', 'PASS')
    make_case(run, 'session', 'noscorer', 'SKIP', 'the scorer did not start')
    (run / 'session' / 'scorer-0.log').write_text('slot 0\n')
    dest = k.keep_failures(run, self.to)
    self.assertEqual(dest, self.to / run.name)
    kept = dest / 'editor' / 'zenz_after_commit_in_silent_app'
    for file in ('zenz_trace.log', 'scorer.log', 'stderr.log', 'shot.png', 'result.json'):
      self.assertTrue((kept / file).exists(), file)
    self.assertEqual(sorted(p.name for p in (dest / 'editor').iterdir()),
                     ['crashed', 'slow.first_try', 'zenz_after_commit_in_silent_app'])
    self.assertTrue((dest / 'session' / 'noscorer').is_dir())
    self.assertTrue((dest / 'session' / 'scorer-0.log').exists())
    self.assertEqual((dest / 'summary.txt').read_text(), 'FAIL zenz_after_commit_in_silent_app\n')
    notes = (dest / 'kept.txt').read_text()
    self.assertIn('editor/crashed\tno result', notes)
    self.assertIn('session/noscorer\tSKIP: the scorer did not start', notes)
    # The run itself is left as it was.
    self.assertTrue((run / 'editor' / 'zenz_after_commit_in_silent_app' / 'shot.png').exists())

  def test_rest_scorer_failure_keeps_its_log(self):
    run = self.run_folder('20261210-120000', 'FAIL zenz_scorer_rest: 900 context switches\n')
    (run / 'scorer_rest.log').write_text('rest\n')
    dest = k.keep_failures(run, self.to)
    self.assertEqual((dest / 'scorer_rest.log').read_text(), 'rest\n')

  def test_oldest_go_beyond_the_count(self):
    for minute in range(5):
      run = self.run_folder(f'20261210-12{minute:02}00')
      make_case(run, 'editor', 'x', 'FAIL')
      k.keep_failures(run, self.to, keep=3)
    (self.to / 'notes.txt').write_text('not a run')
    self.assertEqual(sorted(p.name for p in self.to.iterdir()),
                     ['20261210-120200', '20261210-120300', '20261210-120400', 'notes.txt'])

  def test_oldest_go_beyond_the_size_but_never_the_newest(self):
    for minute in range(3):
      run = self.run_folder(f'20261210-12{minute:02}00')
      make_case(run, 'editor', 'x', 'FAIL', files={'shot.png': 'p' * 1000})
      k.keep_failures(run, self.to, keep=20, max_bytes=2500)
    self.assertEqual(sorted(p.name for p in self.to.iterdir()),
                     ['20261210-120100', '20261210-120200'])
    run = self.run_folder('20261210-130000')
    make_case(run, 'editor', 'x', 'FAIL', files={'shot.png': 'p' * 5000})
    k.keep_failures(run, self.to, keep=20, max_bytes=2500)
    self.assertEqual([p.name for p in self.to.iterdir()], ['20261210-130000'])


if __name__ == '__main__':
  unittest.main()
