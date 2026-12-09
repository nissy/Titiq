#!/usr/bin/env python3
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Tests of the parts of mozcot_eval.py that need no build.

  python3 tools/mozcot_eval/mozcot_eval_test.py
"""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import mozcot_eval as m  # noqa: E402  pylint: disable=wrong-import-position


class ItemsTest(unittest.TestCase):

  def test_table_line(self):
    self.assertEqual(m.parse_table_line('regression\tこじんよう\t個人用\tConversion Expected'),
                     ('こじんよう', '個人用', 'Conversion Expected', 0))
    self.assertEqual(m.parse_table_line('oss\tらっぷ\t乱舞\tConversion Expected 9')[3], 9)
    self.assertIsNone(m.parse_table_line('# label\tkey\tvalue\tcommand'))
    self.assertIsNone(m.parse_table_line(''))

  def test_romaji(self):
    self.assertEqual(m.romaji_for('にほん'), 'nihonn')
    self.assertEqual(m.romaji_for('かけいを、たすける。'), 'kakeiwo,tasukeru.')
    self.assertEqual(m.romaji_for('「きっと」'), '[kitto]')
    self.assertEqual(m.romaji_for('5まん！'), '5mann!')
    self.assertIsNone(m.romaji_for('あ…'))
    self.assertIsNone(m.romaji_for('CJKかんじ'))

  def test_katakana(self):
    self.assertEqual(m.katakana_to_hiragana('カケイヲ、ヴァ'), 'かけいを、ゔぁ')

  def test_judge(self):
    self.assertTrue(m.judge('Conversion Expected', ['日本'], '日本'))
    self.assertFalse(m.judge('Conversion Expected', ['日本'], '二歩'))
    self.assertTrue(m.judge('Conversion Not Expected', ['二歩'], '日本'))
    self.assertTrue(m.judge('Conversion Match', ['誤算'], 'これは嬉しい誤算です'))
    self.assertFalse(m.judge('Conversion Not Match', ['シ'], 'だめだというシ'))

  def test_min_cer(self):
    self.assertEqual(m.min_cer(['日本橋', '日本ばし'], '日本橋'), 0)
    self.assertAlmostEqual(m.min_cer(['日本橋'], '二本橋'), 1 / 3)
    self.assertEqual(m.min_cer(['ab'], ''), 1)


def item(source, key='よみ', expected='読み'):
  return {'id': f'{source}|{key}|Conversion Expected|{expected}', 'source': source, 'key': key,
          'expected': [expected], 'command': 'Conversion Expected', 'context': '',
          'typed': True, 'short': True}


class VerdictTest(unittest.TestCase):

  def rows(self, before, after, accepted=None):
    items = {i['id']: i for i in (item('oss'), item('regression'), item('mozcot_heldout'))}
    base = {'typed': {i: {'ok': before[i.split('|')[0]], 'actual': 'b'} for i in items}}
    cand = {'typed': {i: {'ok': after[i.split('|')[0]], 'actual': 'c'} for i in items}}
    return m.compare(items, base, cand, accepted or {})

  def test_break_of_the_regression_set_holds(self):
    rows = self.rows({'oss': False, 'regression': True, 'mozcot_heldout': True},
                     {'oss': True, 'regression': False, 'mozcot_heldout': True})
    self.assertEqual(m.verdict(rows)[0], 'HOLD')

  def test_accepted_break_does_not_hold(self):
    rows = self.rows({'oss': False, 'regression': True, 'mozcot_heldout': True},
                     {'oss': True, 'regression': False, 'mozcot_heldout': True},
                     {('よみ', '読み'): ('c', 'reason')})
    self.assertIn('accepted', [r['kind'] for r in rows])
    self.assertEqual(m.verdict(rows)[0], 'ADOPT')

  def test_other_break_is_reviewed(self):
    rows = self.rows({'oss': True, 'regression': False, 'mozcot_heldout': True},
                     {'oss': False, 'regression': True, 'mozcot_heldout': True})
    self.assertEqual(m.verdict(rows)[0], 'REVIEW')

  def test_heldout_counts_only_as_a_whole(self):
    rows = self.rows({'oss': False, 'regression': True, 'mozcot_heldout': True},
                     {'oss': True, 'regression': True, 'mozcot_heldout': False})
    self.assertEqual(m.verdict(rows)[0], 'HOLD')

  def test_fixes_only(self):
    rows = self.rows({'oss': False, 'regression': True, 'mozcot_heldout': True},
                     {'oss': True, 'regression': True, 'mozcot_heldout': True})
    self.assertEqual(m.verdict(rows)[0], 'ADOPT')

  def test_scenario_break_holds(self):
    rows = m.compare({}, {'scenarios': {'session|x': {'ok': True, 'actual': 'PASS'}}},
                     {'scenarios': {'session|x': {'ok': False, 'actual': 'FAIL'}}}, {})
    self.assertEqual(m.verdict(rows)[0], 'HOLD')


if __name__ == '__main__':
  unittest.main()
