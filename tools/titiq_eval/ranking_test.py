# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Regression tests for measuring a conversion candidate across pages."""
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import learning
import ranking

A = learning.Choice('甘い', '飴')
B = learning.Choice('空から降る', '雨')


def output(words, size):
  head = f'candidate_window {{\n  size: {size}\n}}\nall_candidate_words {{\n'
  rows = ''.join(f'  candidates {{\n    index: {i}\n    value: "{word}"\n  }}\n'
                 for i, word in enumerate(words))
  return head + rows + '  category: CONVERSION\n}\n'


def parse(text):
  process = subprocess.CompletedProcess([], 0, ('goo.gle/debugonly\n' + text).encode())
  return learning.session.parse_outputs(process, 1, full_list=True)[0]['conversion_list']


class RankingTest(unittest.TestCase):
  def test_all_pages_exclude_hidden_character_variants(self):
    words = list('一二三四五六七八九十')
    self.assertEqual(parse(output(words + ['アメ'], 10)), words)

  def test_incomplete_output_cannot_mean_missing_word(self):
    raw = output(['雨', '飴'], 2)
    for broken in ('id: 1\n', raw.replace('size: 2', 'size: 3'),
                   raw.replace('CONVERSION', 'SUGGESTION'),
                   raw.replace('index: 1', 'index: 0')):
      with self.assertRaises(ValueError):
        parse(broken)

  def test_first_matching_rank_and_absence(self):
    def probe(binary, profile, lines, *, full_list):
      self.assertTrue(full_list)
      self.assertTrue(profile.is_dir())
      self.assertEqual(lines[-1], 'SHOW_OUTPUT')
      words = [cmd.split('\t')[1] for cmd in lines if cmd.startswith('SELECT_')]
      self.assertEqual(lines.count('SEND_KEY\tSpace'), 1 + len(words))
      steps = []
      for word in words:
        steps.extend([dict(marked='雨'), dict(marked=word), dict(committed=word)])
      return steps + [dict(marked='雨'), dict(conversion_list=words or ['雨', '飴', '飴'])]

    for live in (False, True):
      with patch.object(learning, 'run_session', side_effect=probe):
        rows = list(ranking.measure(None, live, False, {'ame': (A, B)}))
      self.assertEqual(rows, [('ame', choice, stage, rank)
                              for choice, ranks in ((A, [2, 1, None]), (B, [1, 1, None]))
                              for stage, rank in zip(ranking.STAGES, ranks)])


if __name__ == '__main__':
  unittest.main()
