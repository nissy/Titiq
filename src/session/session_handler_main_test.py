# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause

"""Exercise session_handler_main through the same CLI used by scenario checks."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class SessionHandlerMainTest(unittest.TestCase):

  def setUp(self):
    directory = tempfile.TemporaryDirectory()
    self.addCleanup(directory.cleanup)
    self.root = Path(directory.name)
    self.scenario = self.root / 'test.tsv'

  def _invoke(self, *, path=None, stdin='', test=True, fail_sync=False):
    profile = Path(tempfile.mkdtemp(dir=self.root))
    if fail_sync:
      # Block only this run's history write, regardless of file permissions.
      (profile / '.history.db.tmp').mkdir()
    args = [BINARY, '--dictionary=mock', f'--profile={profile}']
    if test:
      args.append('--test')
    if path is not None:
      args.append(f'--input={path}')
    source = {'input': stdin} if isinstance(stdin, str) else {'stdin': stdin}
    return subprocess.run(args, capture_output=True, encoding='utf-8',
                          timeout=10, **source)

  @unittest.skipUnless(sys.platform == 'darwin', 'macOS session sandbox')
  def test_profile_isolation_before_retention(self):
    # The ordinary CLI must stop if it cannot isolate itself. The verify
    # build already has private paths, so it reaches the retention guard.
    # Neither path may create a session or clear any history.
    locked = self.root / 'locked'
    locked.mkdir(mode=0o500)
    self.addCleanup(locked.chmod, 0o700)
    for flags in ([], ['--test', f'--profile={self.root}']):
      with self.subTest(flags=flags):
        result = subprocess.run(
            [BINARY, '--retain_test_history', *flags],
            env=dict(os.environ, TEST_TMPDIR=str(locked)), input='SHOW',
            capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 1)
        if os.environ.get('SESSION_TEST_BUILD') == 'verify':
          self.assertIn('requires a dedicated test profile', result.stderr)
          self.assertNotIn('cannot create session sandbox', result.stderr)
        else:
          self.assertIn('cannot create session sandbox', result.stderr)
          self.assertNotIn('requires a dedicated test profile', result.stderr)
        self.assertNotIn('(0)', result.stdout.splitlines())

  def test_retention_requires_an_explicit_dedicated_test_profile(self):
    dedicated = self.root / 'dedicated'
    dedicated.mkdir()
    (dedicated / '.titiq-retention-test').touch()
    for flags in (['--test'], ['--test', f'--profile={self.root}'],
                  [f'--profile={dedicated}']):
      result = subprocess.run([BINARY, '--retain_test_history', *flags],
                              input='SHOW', capture_output=True, text=True, timeout=10)
      self.assertNotEqual(result.returncode, 0)
      self.assertIn('requires a dedicated test profile', result.stderr)

  def test_same_verdict_for_file_and_stdin(self):
    # Check final commands with and without a newline. SHOW_LOG prints the
    # candidate on a line of its own, even when debug logs are disabled.
    cases = (
        ('SHOW\n', 0, '(0)'),
        ('SEND_KEY\tON\nSEND_KEYS\ta\nSEND_KEY\tSpace\nSHOW_LOG\t0', 0, 'あ'),
        ('SHOW\nEXPECT_RESULT\t日本', 1, '#2: EXPECT_RESULT\t日本'),
        ('EXPECT_RESULT\t日本\nSHOW', 1, '(0)'),
        ('SHOW_LOG', 1, 'ERROR: syntax error'),
        ('SHOW_LOG\tbad', 1, 'ERROR: syntax error'),
        ('SHOW_LOG\t0\t1', 1, 'ERROR: syntax error'),
    )
    for text, code, line in cases:
      for from_file in (False, True):
        with self.subTest(text=text, from_file=from_file):
          if from_file:
            self.scenario.write_text(text, encoding='utf-8')
            # A file test must finish at EOF without reading stdin.
            result = self._invoke(path=self.scenario, stdin='SHOW_LOG\tunused')
          else:
            result = self._invoke(stdin=text)
          self.assertEqual(result.returncode, code)
          self.assertIn(line, result.stdout.splitlines())
          self.assertIn('[ FAILED ]' if code else '[ PASSED ]', result.stdout)
          self.assertNotIn('[ PASSED ]' if code else '[ FAILED ]', result.stdout)
          self.assertNotIn('unused', result.stdout)

  def _assert_error(self, result):
    self.assertEqual(result.returncode, 1)
    self.assertIn('ERROR:', result.stdout)
    self.assertNotIn('[ PASSED ]', result.stdout)

  def test_missing_file_or_unreadable_stream(self):
    for path in (self.scenario, self.root):
      with self.subTest(path=path):
        self._assert_error(self._invoke(path=path))

  def test_empty_scenario_is_not_a_passing_test(self):
    for text in ('', '\n# no commands\n'):
      self.scenario.write_text(text, encoding='utf-8')
      with self.subTest(text=text):
        self._assert_error(self._invoke(path=self.scenario))
        self._assert_error(self._invoke(stdin=text))
        self.assertEqual(self._invoke(stdin=text, test=False).returncode, 0)

  @unittest.skipUnless(os.name == 'posix', 'requires a nonblocking pipe')
  def test_read_error_does_not_execute_an_incomplete_line(self):
    reader, writer = os.pipe()
    with os.fdopen(reader, 'rb') as source, os.fdopen(writer, 'wb') as sink:
      os.set_blocking(reader, False)
      sink.write(b'SHOW\nSHOW')
      sink.flush()
      # Keep the writer open so the next read returns EAGAIN instead of EOF.
      result = self._invoke(stdin=source)
    self.assertEqual(result.stdout.splitlines().count('(0)'), 1)
    self._assert_error(result)

  def test_failed_save_after_last_edit(self):
    result = self._invoke(stdin='SEND_KEY\tON\nSEND_KEYS\ta\nSEND_KEY\tEnter',
                          fail_sync=True)
    self._assert_error(result)
    self.assertIn('Failed to synchronize user data', result.stdout)

  def test_failed_save_stops_before_display_commands(self):
    text = 'SEND_KEY\tON\nSEND_KEYS\ta\nSEND_KEY\tEnter\nSHOW_LOG\tunrun\nSHOW'
    self.scenario.write_text(text, encoding='utf-8')
    for path in (None, self.scenario):
      with self.subTest(path=path):
        result = self._invoke(path=path, stdin=text, fail_sync=True)
        self._assert_error(result)
        self.assertIn('Failed to synchronize user data', result.stdout)
        self.assertNotIn('unrun', result.stdout + result.stderr)
        self.assertNotIn('syntax error', result.stdout)
        self.assertNotIn('(0)', result.stdout.splitlines())

  def test_interactive_mode_continues_from_file_without_a_test_verdict(self):
    self.scenario.write_text('SEND_KEY\tON\nSEND_KEYS\ta\n', encoding='utf-8')
    result = self._invoke(path=self.scenario, stdin='EXPECT_RESULT\t日本\nSHOW',
                          test=False)
    self.assertEqual(result.returncode, 0)
    self.assertIn('ERROR:', result.stdout)
    self.assertIn('あ (1)', result.stdout.splitlines())
    self.assertNotIn('[ FAILED ]', result.stdout)
    self.assertNotIn('[ PASSED ]', result.stdout)


if __name__ == '__main__':
  BINARY = Path(sys.argv.pop(1)).resolve()
  unittest.main()
