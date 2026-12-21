# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Check that retention probes replay only the intended learning."""
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import learning  # noqa: E402
import retention  # noqa: E402


A = learning.Choice('甘い', '飴')
B = learning.Choice('空から降る', '雨')


class RetentionTest(unittest.TestCase):
  def session(self, binary, profile, lines, *, retain=False):
    selected = [cmd.split('\t')[1] for cmd in lines if cmd.startswith('SELECT_')]
    self.runs.append((profile, selected, lines))
    if retain:
      self.assertTrue((profile / '.titiq-retention-test').is_file())
      if self.persist:
        (profile / 'segment.db').write_text('saved')
    outputs = []
    for word in selected:
      outputs.extend([dict(marked='雨'), dict(marked=word), dict(committed=word)])
    if not retain:
      # Simulate a ranking regression after restart, not an incomplete run.
      shown = '雨' if not selected else selected[0]
      outputs.extend([dict(marked=shown), dict(committed=shown)])
    self.assertEqual(len(outputs), lines.count('SHOW_OUTPUT'))
    return outputs

  def run_probes(self, persist=True):
    self.runs = []
    self.persist = persist
    with patch.object(learning, 'run_session', self.session):
      return list(retention.measure(None, True, False, {'ame': (A, B)}))

  def test_independent_training_and_restart_without_replay(self):
    rows = self.run_probes()
    self.assertEqual(rows, [('ame', c, stage, '雨' if stage == 'restart' else c.word)
                            for c in (A, B) for stage in retention.STAGES])
    self.assertEqual(len({path for path, _, _ in self.runs}), 6)
    for i, choice in ((0, A), (4, B)):
      repeated, intervening, training, restart = self.runs[i:i+4]
      self.assertEqual(repeated[1], [choice.word] * 3)
      self.assertEqual(intervening[1], repeated[1] + ['機械'])
      self.assertIn('SEND_KEYS\tkikai', intervening[2])
      self.assertEqual(training[1], repeated[1])
      self.assertEqual(training[0], restart[0])
      self.assertEqual(restart[1], [])
      self.assertEqual(restart[2].count('SEND_KEYS\tame'), 1)
    self.assertFalse(any(path.exists() for path, _, _ in self.runs))

  def test_missing_storage_is_not_a_restart(self):
    with self.assertRaisesRegex(ValueError, 'no persisted'):
      self.run_probes(persist=False)
    self.assertEqual(len(self.runs), 3)
    self.assertFalse(self.runs[-1][0].exists())


if __name__ == '__main__':
  unittest.main()
