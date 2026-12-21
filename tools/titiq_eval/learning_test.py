# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Tests for the learning measurement. No model or installed profile needed."""
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import learning as study  # noqa: E402


A = study.Choice('甘い', '飴')
B = study.Choice('空から降る', '雨')


class LearningTest(unittest.TestCase):
  def test_table(self):
    path = study.HERE / 'learning.tsv'
    self.assertEqual(study.pairs(path)['ame'], (B, A))
    sample = path.read_text().splitlines()[:2]
    with tempfile.TemporaryDirectory() as tmp:
      bad = Path(tmp) / 'pairs.tsv'
      for lines in (sample[:1], sample + sample[1:]):
        bad.write_text('\n'.join(lines))
        with self.assertRaises(ValueError):
          study.pairs(bad)

  def test_teach_then_probe_without_selecting(self):
    for live in (True, False):
      for ai in (True, False):
        lines = study.commands(live, ai, 'ame', (A, B), A)
        self.assertEqual(lines.count('RESET_CONTEXT'), 2)
        self.assertEqual(lines.count('SEND_KEY\tSpace'), 2 if live else 3)
        self.assertEqual(lines.count('WAIT_ZENZ\t15'), 3 if ai else 0)
        self.assertEqual(lines.count('SHOW_OUTPUT'), 8)
        self.assertEqual([s for s in lines if s.startswith('SELECT_')],
                         ['SELECT_CANDIDATE_BY_VALUE\t飴', 'SELECT_CANDIDATE_BY_VALUE\t雨'])
        self.assertEqual([s for s in lines if s.startswith('SET_PRECEDING_TEXT')],
                         ['SET_PRECEDING_TEXT\t甘い', 'SET_PRECEDING_TEXT\t空から降る',
                          'SET_PRECEDING_TEXT\t甘い'])

  def test_incomplete_measurements_fail(self):
    settled = dict(zenz_debug='zenz_verify_mozc_stands', zenz_pending=False, marked='雨')
    seq = [settled, dict(marked='飴'), dict(committed='飴'), settled, dict(committed='雨')]
    self.assertEqual(study.observed(seq, True, (A,)), ('雨', '雨'))
    for i, change in enumerate([dict(zenz_pending=True), dict(marked='雨'),
                                dict(committed='雨'), dict(zenz_debug='timeout'),
                                dict(committed='飴')]):
      broken = seq.copy()
      broken[i] = {**seq[i], **change}
      with self.assertRaises(ValueError):
        study.observed(broken, True, (A,))

  def test_training_must_start_with_the_same_conversion(self):
    with patch.object(study, 'trial', side_effect=[('雨',), ('雨',), ('飴', '飴')]):
      with self.assertRaisesRegex(ValueError, 'inconsistent display'):
        list(study.measure(None, True, True, {'ame': (A, B)}))

  def test_last_choice_always_wins(self):
    def last(binary, live, ai, reading, history, test):
      return ('雨', *(c.word for c in history))

    with patch.object(study, 'trial', last):
      rows = list(study.measure(None, True, True, {'ame': (A, B)}))
    self.assertEqual(study.counts(rows), {
        '履歴なし': '1/2', '同じ文脈': '2/2', '別の文脈': '0/2', '選び直して改善': '1/1',
        '別の文脈で正解を維持': '0/1', '両方選んで使い分け': '0/2'})

  def test_both_contexts_must_work_after_the_same_history(self):
    def remembers(binary, live, ai, reading, history, test):
      return tuple(choice.word if choice in history[:i] else '雨'
                   for i, choice in enumerate((*history, test)))

    with patch.object(study, 'trial', remembers):
      rows = list(study.measure(None, False, False, {'ame': (B, A)}))
    self.assertEqual(study.counts(rows)['別の文脈で正解を維持'], '1/1')
    self.assertEqual(study.counts(rows)['両方選んで使い分け'], '2/2')
    self.assertEqual(study.counts(rows[:1])['選び直して改善'], '—')


if __name__ == '__main__':
  unittest.main()
