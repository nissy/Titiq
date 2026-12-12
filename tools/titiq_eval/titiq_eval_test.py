#!/usr/bin/env python3
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Tests of the parts of titiq_eval.py that need no build.

  python3 tools/titiq_eval/titiq_eval_test.py
"""
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import titiq_eval as m  # noqa: E402  pylint: disable=wrong-import-position


class ItemsTest(unittest.TestCase):

  def setUp(self):
    self.tmp = tempfile.TemporaryDirectory()
    self.addCleanup(self.tmp.cleanup)

  def test_window_safety_stop_aborts_comparison_with_partial_results(self):
    output = Path(self.tmp.name)
    session = m.subprocess.CompletedProcess([], 0, 'PASS session\n', '')
    editor = m.subprocess.CompletedProcess([], 4, 'PASS first\nFAIL unsafe\nSKIP last\n', '')
    with mock.patch.object(m.subprocess, 'run', side_effect=[session, editor]):
      with self.assertRaisesRegex(SystemExit, 'window safety stop'):
        m.run_scenarios(output, output, output, True, 'zenz', 4)
    self.assertEqual((output / 'scenarios_editor.txt').read_text(), editor.stdout)

  def test_table_line(self):
    self.assertEqual(m.parse_table_line('regression\tこじんよう\t個人用\tConversion Expected'),
                     ('こじんよう', '個人用', 'Conversion Expected', 0))
    self.assertEqual(m.parse_table_line('oss\tらっぷ\t乱舞\tConversion Expected 9')[3], 9)
    self.assertIsNone(m.parse_table_line('# label\tkey\tvalue\tcommand'))
    self.assertIsNone(m.parse_table_line(''))

  def test_context_line(self):
    self.assertEqual(m.parse_context_line('かにかまれる\t夏の夜に、\t蚊に\tConversion Match'),
                     ('かにかまれる', '夏の夜に、', '蚊に', 'Conversion Match'))
    self.assertIsNone(m.parse_context_line('# reading\ttext before it\texpected\tcommand'))
    self.assertIsNone(m.parse_context_line('かにかまれる\t\t蚊に\tConversion Match'))
    self.assertIsNone(m.parse_context_line('かにかまれる\t蚊に\tConversion Match'))

  def test_context_items(self):
    path = Path(self.tmp.name) / 'short_context.tsv'
    path.write_text('# comment\nかにかまれる\t夏の夜に、\t蚊に\tConversion Match\n', encoding='utf-8')
    [it] = m.context_items(path)
    self.assertEqual(it['id'], 'short_context|かにかまれる|Conversion Match|蚊に')
    self.assertEqual(it['context'], '夏の夜に、')
    self.assertTrue(it['typed'] and it['short'])
    # Accepted apart from the same phrase alone.
    self.assertEqual(m.item_key(it['id']), ('short_context|かにかまれる', '蚊に'))

  def test_context_table(self):
    # The repository's table: every line well formed, every reading typeable.
    path = m.ROOT / m.CONTEXT_TABLE
    lines = [l for l in path.read_text(encoding='utf-8').splitlines()
             if l.strip() and not l.startswith('#')]
    items = m.context_items(path)
    self.assertEqual(len(items), len(lines))
    ids = [it['id'] for it in items]
    self.assertEqual(len(ids), len(set(ids)))
    for it in items:
      self.assertIsNotNone(m.romaji_for(it['key']), it['key'])
      # Not one Kanji of the expected conversion in the sentence before it.
      kanji = {c for c in it['expected'][0] if '\u4e00' <= c <= '\u9fff'}
      self.assertFalse(kanji & set(it['context']), it['key'])

  def test_context_table_covers_the_short_phrases(self):
    # Every short phrase the tables type has its line, and no other.
    def keys(items):
      return {(i['key'], i['expected'][0], i['command']) for i in items}
    short = [i for i in m.table_items(m.ROOT / m.TABLE_DIR)
             if i['typed'] and i['short'] and i['source'] in ('oss', 'regression', 'titiq')
             and m.romaji_for(i['key'])]
    self.assertEqual(keys(m.context_items(m.ROOT / m.CONTEXT_TABLE)), keys(short))

  def test_prepare_measures_the_candidates_sentence(self):
    trees = []
    for name, context in (('base', '前の文、'), ('candidate', '別の文、')):
      tree = Path(self.tmp.name) / name
      (tree / m.CONTEXT_TABLE).parent.mkdir(parents=True)
      (tree / m.CONTEXT_TABLE).write_text(f'かにかまれる\t{context}\t蚊に\tConversion Match\n',
                                          encoding='utf-8')
      (tree / m.SCENARIOS).mkdir(parents=True)
      for scenario in ('session.json', 'editor.json'):
        (tree / m.SCENARIOS / scenario).write_text('[]')
      trees.append(tree)
    out = Path(self.tmp.name) / 'out'
    m.prepare(type('Args', (), {'trees': f'{trees[0]},{trees[1]}', 'out': str(out),
                                'no_ajimee': True}))
    [it] = m.load_items(out)
    self.assertEqual(it['context'], '別の文、')

  def test_alternatives(self):
    items = [{'source': 'oss', 'key': 'ひゃっきん', 'expected': ['百均'],
              'command': 'Conversion Expected'},
             {'source': 'oss', 'key': 'ひゃっきん', 'expected': ['百均'],
              'command': 'Conversion Expected 9'},
             {'source': m.CONTEXT_SOURCE, 'key': 'ひゃっきん', 'expected': ['百均'],
              'command': 'Conversion Expected'}]
    m.add_alternatives(items, {('ひゃっきん', '百均'): ['100均']})
    self.assertEqual([it['expected'] for it in items],
                     [['百均', '100均'], ['百均'], ['百均', '100均']])
    self.assertTrue(m.judge('Conversion Expected', items[0]['expected'], '100均'))

  def test_alternatives_name_a_table_line(self):
    # Each line of alternatives.tsv names a reading and an expected conversion
    # that a table has, so that none is left over by a typo.
    lines = {(i['key'], i['expected'][0]) for i in m.table_items(m.ROOT / m.TABLE_DIR)
             if i['command'] == 'Conversion Expected'}
    alternatives = m.load_alternatives(m.ALTERNATIVES)
    self.assertTrue(alternatives)
    for key in alternatives:
      self.assertIn(key, lines)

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
    items = {i['id']: i for i in (item('oss'), item('regression'), item('titiq_heldout'))}
    base = {'typed': {i: {'ok': before[i.split('|')[0]], 'actual': 'b'} for i in items}}
    cand = {'typed': {i: {'ok': after[i.split('|')[0]], 'actual': 'c'} for i in items}}
    return m.compare(items, base, cand, accepted or {})

  def test_break_of_the_regression_set_holds(self):
    rows = self.rows({'oss': False, 'regression': True, 'titiq_heldout': True},
                     {'oss': True, 'regression': False, 'titiq_heldout': True})
    self.assertEqual(m.verdict(rows)[0], 'HOLD')

  def test_accepted_break_does_not_hold(self):
    rows = self.rows({'oss': False, 'regression': True, 'titiq_heldout': True},
                     {'oss': True, 'regression': False, 'titiq_heldout': True},
                     {('よみ', '読み'): ('c', 'reason')})
    self.assertIn('accepted', [r['kind'] for r in rows])
    self.assertEqual(m.verdict(rows)[0], 'ADOPT')

  def test_other_break_is_reviewed(self):
    rows = self.rows({'oss': True, 'regression': False, 'titiq_heldout': True},
                     {'oss': False, 'regression': True, 'titiq_heldout': True})
    self.assertEqual(m.verdict(rows)[0], 'REVIEW')

  def test_heldout_counts_only_as_a_whole(self):
    rows = self.rows({'oss': False, 'regression': True, 'titiq_heldout': True},
                     {'oss': True, 'regression': True, 'titiq_heldout': False})
    self.assertEqual(m.verdict(rows)[0], 'HOLD')

  def test_fixes_only(self):
    rows = self.rows({'oss': False, 'regression': True, 'titiq_heldout': True},
                     {'oss': True, 'regression': True, 'titiq_heldout': True})
    self.assertEqual(m.verdict(rows)[0], 'ADOPT')

  def test_break_after_a_sentence_is_reviewed(self):
    item_id = 'short_context|よみ|Conversion Expected|読み'
    items = {item_id: {**item('short_context'), 'id': item_id}}
    rows = m.compare(items, {'typed_zenz': {item_id: {'ok': True, 'actual': '読み'}}},
                     {'typed_zenz': {item_id: {'ok': False, 'actual': 'よみ'}}}, {})
    self.assertEqual(m.verdict(rows)[0], 'REVIEW')
    # Accepting the phrase alone does not accept it after a sentence.
    rows = m.compare(items, {'typed_zenz': {item_id: {'ok': True, 'actual': '読み'}}},
                     {'typed_zenz': {item_id: {'ok': False, 'actual': 'よみ'}}},
                     {('よみ', '読み'): ('よみ', 'reason')})
    self.assertEqual(rows[0]['kind'], 'broken')

  def test_scenario_break_holds(self):
    rows = m.compare({}, {'scenarios': {'session|x': {'ok': True, 'actual': 'PASS'}}},
                     {'scenarios': {'session|x': {'ok': False, 'actual': 'FAIL'}}}, {})
    self.assertEqual(m.verdict(rows)[0], 'HOLD')


if __name__ == '__main__':
  unittest.main()
