# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Check the regression decision without relying on a local model."""
import contextlib
import io
from pathlib import Path
import sys
import unittest
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import quality as q

A = q.learning.Choice('甘い', '飴')
B = q.learning.Choice('空から降る', '雨')
CASES = {'ame': (A, B)}


class QualityTest(unittest.TestCase):
  def setUp(self):
    self.rows = [(k, 2 if k.suite == 'rank' else k.expected) for k in q.plan(CASES)]
    self.base = q.checked(self.rows, CASES)
    self.new = self.base.copy()

  def report(self, expected):
    with contextlib.redirect_stdout(io.StringIO()) as log:
      self.assertEqual(q.compare(self.base, self.new), expected)
    return log.getvalue()

  def test_reject_wrong_model_before_measuring(self):
    with tempfile.TemporaryDirectory() as tmp:
      model = q.runtime_lock.read_lock(q.runtime_lock.ROOT)['model']
      folder = Path(tmp) / 'models'
      folder.mkdir()
      (folder / model['file']).write_bytes(b'wrong')
      with self.assertRaisesRegex(ValueError, 'incorrect AI model'):
        q.check_model(Path(tmp))

  def test_can_add_but_not_drop_or_relabel_pairs(self):
    with tempfile.TemporaryDirectory() as tmp:
      table = Path(tmp) / 'learning.tsv'
      text = (q.learning.HERE / 'learning.tsv').read_text()
      table.write_text('\n'.join(text.splitlines()[:2]))
      cases = q.learning.pairs(q.learning.HERE / 'learning.tsv')
      q.require_cases(cases, [table])
      with self.assertRaises(ValueError):
        q.require_cases(CASES, [table])
      table.write_text(text.replace('機械', '機会以外'))
      with self.assertRaises(ValueError):
        q.require_cases(cases, [table])

  def test_order_does_not_matter(self):
    self.new = q.checked(reversed(self.rows), CASES)
    self.assertNotIn('REVIEW', self.report(0))

  def test_offsetting_gains_do_not_hide_a_loss(self):
    first = q.Key(True, True, 'ame', *A, 'choice', 'same')
    second = q.Key(True, True, 'ame', *B, 'choice', 'same')
    self.base[first] = '雨'
    self.new[second] = '飴'
    out = self.report(1)
    self.assertIn('lost: Key', out)
    self.assertIn('improved: Key', out)
    self.assertIn('AI off -> on: 空から降る ame 雨 -> 飴', out)

  def test_lower_rank_and_disappearance(self):
    k = q.Key(False, True, 'ame', *A, 'rank', q.ranking.STAGES[0])
    for rank, label in [(10, 'lower'), (None, 'missing'), (1, 'improved')]:
      self.new[k] = rank
      self.assertIn(label + ': Key', self.report(int(rank != 1)))

  def test_restart_loss(self):
    self.new[q.Key(False, True, 'ame', *A, 'retention', 'restart')] = '雨'
    self.assertIn('lost: Key', self.report(1))

  def test_incomplete_or_invalid_evidence(self):
    rank = next(k for k in self.base if k.suite == 'rank')
    for rows in [self.rows[:-1], self.rows + self.rows[:1],
                 list({**self.base, rank: 0}.items()),
                 [(self.rows[0][0], '')] + self.rows[1:]]:
      with self.assertRaises(ValueError):
        q.checked(rows, CASES)


if __name__ == '__main__':
  unittest.main()
