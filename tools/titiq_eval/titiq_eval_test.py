#!/usr/bin/env python3
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Tests of the parts of titiq_eval.py that need no build.

  python3 tools/titiq_eval/titiq_eval_test.py
"""
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import titiq_eval as m  # noqa: E402  pylint: disable=wrong-import-position


class ScenarioCoverageTest(unittest.TestCase):

  def setUp(self):
    tmp = tempfile.TemporaryDirectory()
    self.addCleanup(tmp.cleanup)
    self.root = Path(tmp.name)
    (self.root / 'session.json').write_text('[{"name":"a"},{"name":"b"}]')
    (self.root / 'editor.json').write_text('[{"name":"a"}]')
    (self.root / 'items.json').write_text('[]')
    (self.root / 'meta.json').write_text('{"scenarios_changed_by_candidate":[]}')
    self.args = SimpleNamespace(inputs=self.root, base=self.root / 'base',
                                candidate=self.root / 'candidate', out=self.root / 'report',
                                base_name='base', candidate_name='candidate', accepted=None)

  def measure(self, side, lines='PASS a\nPASS b\n', code=0, editor=None, zenz=''):
    side.mkdir(exist_ok=True)
    runs = [m.subprocess.CompletedProcess([], code, lines, '')]
    if editor:
      runs.append(m.subprocess.CompletedProcess([], 0, editor, ''))
    with mock.patch.object(m.subprocess, 'run', side_effect=runs):
      results = m.run_scenarios(self.root, self.root, side, bool(editor), zenz, 2)
    (side / 'results.json').write_text(json.dumps({'scenarios': results}))
    return results

  def test_incomplete_scenarios_are_not_compared(self):
    for lines, code, reason in [
        ('PASS a\n', 1, 'missing b'), ('PASS a\n', -9, 'exit -9'),
        ('PASS a\n', 0, 'missing b'), ('', 1, 'missing a'),
        ('PASS a\nSKIP b\n', 0, 'skipped b'),
        ('PASS a\nPASS b\n', -9, 'exit -9'), ('PASS a\nPASS b\n', 1, 'exit 1'),
        ('PASS a\nPASS b\n', 2, 'exit 2'), ('FAIL a\nPASS b\n', 0, 'exit 0'),
        ('PASS a\nPASS a\nPASS b\n', 0, 'duplicate a'),
        ('PASS a\nPASS b\nPASS c\n', 0, 'unexpected c')]:
      for side in (self.args.base, self.args.candidate):
        with self.subTest(side=side, lines=lines, code=code):
          with self.assertRaisesRegex(SystemExit, reason):
            self.measure(side, lines, code)
          self.assertIn(reason, (side / 'scenarios_session.json').read_text())

  def test_report_checks_the_plan_even_if_both_sides_drop_the_same_result(self):
    for side in (self.args.base, self.args.candidate):
      results = self.measure(side)
      del results['session|b']
      (side / 'results.json').write_text(json.dumps({'scenarios': results}))
    with self.assertRaisesRegex(SystemExit, 'session[|]b'):
      m.report(self.args)

  def test_typed_scenarios_are_ones_the_session_checker_accepts(self):
    # The typed scenarios go to session_matrix.py, which refuses a mistaken
    # one before it starts (#355).
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'titiq_verify'))
    import session_matrix  # pylint: disable=import-outside-toplevel
    item = {'key': 'あ', 'context': 'まえ', 'expected': ['亜']}
    for zenz in (False, True):
      case = session_matrix.compile_case(
          {'name': 't0000', **m.typed_scenario(item, 'a', zenz)})
      self.assertFalse(case.error, zenz)
      self.assertEqual(case.needs_zenz, zenz)

  def test_variants_and_exclusions(self):
    (self.root / 'session.json').write_text(
        '[{"name":"a","variants":{"on":{},"off":{}}},{"name":"b","requires":["zenz"]}]')
    lines = 'PASS a.off\nPASS a.on\nSKIP b  (no runtime)\n'
    self.measure(self.args.base, lines)
    self.measure(self.args.candidate, lines)
    self.assertEqual(m.report(self.args), 0)
    self.assertIn('NO CHANGE', self.args.out.read_text())
    self.assertIn('session|b', self.args.out.read_text())
    with self.assertRaisesRegex(SystemExit, 'skipped b'):
      self.measure(self.args.candidate, lines, zenz='runtime')
    with self.assertRaisesRegex(SystemExit, 'missing a.on'):
      self.measure(self.args.base, 'PASS a.off\nSKIP b\n')

  def test_cli_reserves_exit_two_for_incomplete_comparison(self):
    self.measure(self.args.base)
    self.measure(self.args.candidate)
    (self.args.candidate / 'scenarios_session.json').unlink()
    self.assertIn('scenarios_session.json', self.report_cli())

  def test_editor_stop_marker_survives_both_normal_exit_codes(self):
    marker = self.args.base / 'scenarios_editor' / '.safety-stop'
    marker.mkdir(parents=True)
    for code, status in ((0, 'PASS'), (1, 'FAIL')):
      with self.subTest(code=code):
        runs = [m.subprocess.CompletedProcess([], 0, 'PASS a\nPASS b\n', ''),
                m.subprocess.CompletedProcess([], code, f'{status} a\n', '')]
        with mock.patch.object(m.subprocess, 'run', side_effect=runs):
          with self.assertRaisesRegex(SystemExit, 'window safety stop'):
            m.run_scenarios(self.root, self.root, self.args.base, True, 'runtime', 2)
        evidence = json.loads((self.args.base / 'scenarios_editor.json').read_text())
        self.assertIn('LiveEditor window safety stop', evidence['errors'])

  def report_cli(self):
    argv = ['titiq_eval.py', 'report', f'--inputs={self.root}', f'--base={self.args.base}',
            f'--candidate={self.args.candidate}', f'--out={self.args.out}']
    with mock.patch.object(sys, 'argv', argv), mock.patch.object(sys, 'stderr') as stderr:
      self.assertEqual(m.main(), 2)
    self.assertFalse(self.args.out.exists())
    return str(stderr.write.call_args_list)

  def test_cli_rejects_corrupt_saved_evidence(self):
    self.measure(self.args.base)
    self.measure(self.args.candidate)
    for name in ('results.json', 'scenarios_session.json'):
      path = self.args.candidate / name
      valid = path.read_text()
      for broken in ('{', 'null', '{}', '{"plan":1,"plan":2}'):
        with self.subTest(name=name, broken=broken):
          path.write_text(broken)
          self.assertIn('candidate', self.report_cli())
      path.write_text(valid)

  def test_saved_editor_stop_marker_fails_report_too(self):
    for side in (self.args.base, self.args.candidate):
      self.measure(side, editor='PASS a\n', zenz='runtime')
    (self.args.candidate / 'scenarios_editor' / '.safety-stop').mkdir(parents=True)
    self.assertIn('window safety stop', self.report_cli())

  def test_duplicate_table_labels_are_not_double_weighted_or_last_wins(self):
    item = {'id': 'oss|あ|Conversion Expected|亜', 'key': 'あ', 'source': 'oss',
            'expected': ['亜'], 'command': 'Conversion Expected'}
    (self.root / 'items.json').write_text(json.dumps([item, item]))
    row = 'OK:\tあ\t亜\n'
    process = m.subprocess.CompletedProcess([], 0, row * 2, '')
    with mock.patch.object(m.subprocess, 'run', return_value=process):
      results = m.run_table(self.root, self.root, self.root)
      self.assertEqual(len(results), 1)
      process.stdout = row + 'FAILED:\tあ\t阿\n'
      with self.assertRaisesRegex(SystemExit, 'inconsistent duplicate'):
        m.run_table(self.root, self.root, self.root)

  def test_saved_table_and_typed_coverage(self):
    item = {'id': 'oss|あ|Conversion Expected|亜', 'typed': True, 'key': 'あ',
            'command': 'Conversion Expected', 'expected': ['亜'], 'context': '',
            'short': True, 'source': 'oss'}
    (self.root / 'items.json').write_text(json.dumps([item]))

    def checker(command, **kwargs):
      if '--test_files' in str(command):
        return m.subprocess.CompletedProcess([], 0, 'OK:\tあ\t亜\n', '')
      out = Path(next(x[6:] for x in command if x.startswith('--out=')))
      if out.name == 'scenarios_session':
        return m.subprocess.CompletedProcess([], 0, 'PASS a\nPASS b\n', '')
      case = out / 't0000'
      case.mkdir(parents=True)
      checks = [{'what': what, 'ok': True, 'detail': value}
                for what, value in [('typed', 'あ'), ('commit', '亜'), ('zenz', 'OK')]]
      (case / 'result.json').write_text(json.dumps({'status': 'PASS', 'checks': checks}))
      return m.subprocess.CompletedProcess([], 0, 'PASS t0000\n', '')

    with mock.patch.object(m.subprocess, 'run', side_effect=checker):
      for side in (self.args.base, self.args.candidate):
        m.run(SimpleNamespace(inputs=self.root, out=side, bin=self.root, jobs=2,
                              zenz_runtime='runtime', zenz_config='', live_editor=False))
    for suite in ('table', 'typed', 'typed_zenz'):
      path = self.args.candidate / 'results.json'
      valid = path.read_text()
      data = json.loads(valid)
      del data[suite][item['id']]
      path.write_text(json.dumps(data))
      self.assertIn(suite, self.report_cli())
      path.write_text(valid)
    for suite in ('typed', 'typed_zenz'):
      path = self.args.candidate / suite / 'stdout.json'
      valid = path.read_text()
      data = json.loads(valid)
      data['exit'] = -9
      path.write_text(json.dumps(data))
      self.assertIn('exit -9', self.report_cli())
      data = json.loads(valid)
      data['options']['zenz_config'] = {'live_conversion': False}
      path.write_text(json.dumps(data))
      self.assertIn('scope', self.report_cli())
      path.write_text(valid)
      path.unlink()
      self.assertIn(suite, self.report_cli())
      path.write_text(valid)
    self.assertEqual(m.report(self.args), 0)
    self.assertIn('candidate: 0 improved, 0 worsened, 1 same score', self.args.out.read_text())

  def test_zenz_effect_pairs_each_item_and_matches_coverage(self):
    yes, no = {'ok': True}, {'ok': False}
    timeout = {'skip': 'Zenz did not answer: timeout', 'actual': 'secret'}
    untyped = {'skip': 'cannot be typed with the default romaji table'}
    off = {'a': no, 'secret': yes, 'b': yes, 'c': untyped, 'd': no}
    base = {'typed': off, 'typed_zenz': {'a': yes, 'b': yes, 'c': untyped, 'd': no, 'secret': no}}
    cand = {'typed': off, 'typed_zenz': {**base['typed_zenz'], 'secret': timeout, 'd': yes}}
    lines = m.correction_report(base, cand, {'zenz': True, 'typed_zenz': {}})
    self.assertIn('base: 1 improved, 1 worsened, 2 same score, 0 timed out, 1 otherwise excluded',
                  lines[1])
    self.assertIn('candidate: 2 improved, 0 worsened, 1 same score, 1 timed out, 1 otherwise excluded',
                  lines[2])
    self.assertIn('Shared checks (3/5): 1 improved, 0 worsened, 2 same score -> '
                  '2 improved, 0 worsened, 1 same score', lines[3])
    self.assertNotIn('secret', str(lines))

  def test_zenz_effect_needs_isolated_comparison(self):
    self.assertIn('no model', m.correction_report({}, {}, {'zenz': False})[0])
    for setting in ('live_conversion', 'zenz'):
      scope = {'zenz': True, 'typed_zenz': {setting: False}}
      self.assertIn('not isolated', m.correction_report({}, {}, scope)[0])

  def test_same_ids_but_changed_config_in_saved_run(self):
    self.measure(self.args.base)
    (self.root / 'session.json').write_text(
        '[{"name":"a","config":{"live_conversion":false}},{"name":"b"}]')
    self.measure(self.args.candidate)
    with self.assertRaisesRegex(SystemExit, 'plan changed'):
      m.report(self.args)

  def test_timeout_retains_partial_log_without_launching_editor(self):
    exc = m.subprocess.TimeoutExpired([], 10, output=b'PASS a\n')
    with mock.patch.object(m.subprocess, 'run', side_effect=exc) as run:
      with self.assertRaisesRegex(SystemExit, 'timeout.*missing b'):
        m.run_scenarios(self.root, self.root, self.root, True, 'zenz', 4)
    self.assertEqual(run.call_count, 1)
    self.assertEqual((self.root / 'scenarios_session.txt').read_text(), 'PASS a\n')

  def test_typed_checker_cannot_crash_after_its_final_row(self):
    item = {'id': 'x', 'typed': True, 'key': 'あ', 'expected': ['亜'], 'context': ''}
    (self.root / 'items.json').write_text(json.dumps([item]))
    p = m.subprocess.CompletedProcess([], -9, 'PASS t0000\n', '')
    with mock.patch.object(m.subprocess, 'run', return_value=p):
      with self.assertRaisesRegex(SystemExit, 'exit -9'):
        m.run_typed(self.root, self.root, self.root, 1, '')

  def test_duplicate_plan_fails_before_launch(self):
    (self.root / 'session.json').write_text(
        '[{"name":"a","variants":{"x":{}}},{"name":"a.x"}]')
    with mock.patch.object(m.subprocess, 'run') as run:
      with self.assertRaisesRegex(SystemExit, 'duplicate a.x'):
        m.run_scenarios(self.root, self.root, self.root, False, '', 1)
      run.assert_not_called()

  def test_ordinary_regression_and_known_failure(self):
    self.measure(self.args.base, editor='KNOWN a\n', zenz='runtime')
    self.measure(self.args.candidate, 'PASS a\nFAIL b\n', 1, 'FIXED a\n', 'runtime')
    self.assertEqual(m.report(self.args), 1)
    report = self.args.out.read_text()
    self.assertIn('HOLD', report)
    self.assertIn('editor|a: KNOWN -> FIXED', report)
    self.assertIn('session|b: PASS -> FAIL', report)

  def test_accepted_spellings_are_reported_even_if_the_verdict_is_unchanged(self):
    item_id = 'titiq|よみ|Conversion Expected|読み'
    items = {item_id: {'source': 'titiq'}}
    rows = m.compare(items, {'typed': {item_id: {'ok': True, 'actual': '読み'}}},
                     {'typed': {item_id: {'ok': True, 'actual': 'よみ'}}}, {})
    self.assertEqual(m.verdict(rows)[0], 'NO CHANGE')
    self.assertEqual(rows[0]['kind'], 'changed')

  def heldout_report(self, changes, accepted=None):
    """Reports held-out items given as (right in base, right in candidate)."""
    items = [item(m.HELDOUT, f'ひみつ{n}', f'秘密{n}') for n in range(len(changes))]
    results = [{'scenarios': {'session|a': {'ok': True, 'actual': 'PASS'}},
                'typed': {i['id']: {'ok': pair[side], 'actual': f'{i["key"]}{pair[side]}'}
                          for i, pair in zip(items, changes)}}
               for side in (0, 1)]
    scope = {'zenz': False, 'editor': False}
    with mock.patch.object(m, 'load_items', return_value=items), \
         mock.patch.object(m, 'load_revision', side_effect=[(r, scope) for r in results]), \
         mock.patch.object(m, 'load_accepted', return_value=accepted or {}):
      code = m.report(self.args)
    return code, self.args.out.read_text()

  def test_report_tells_heldout_breaks_that_fixes_offset(self):
    # The verdict, the counts and the exit agree, and no held-out text shows.
    fixed, broken = (False, True), (True, False)
    for changes, code, decision, counts in [
        ([fixed, broken], 1, 'HOLD', '1 fixed, 1 broken'),
        ([fixed, fixed, broken], 1, 'HOLD', '2 fixed, 1 broken'),
        ([broken], 1, 'HOLD', '0 fixed, 1 broken'),
        ([fixed], 0, 'ADOPT', '1 fixed, 0 broken')]:
      with self.subTest(counts=counts):
        got, report = self.heldout_report(changes)
        self.assertEqual(got, code)
        self.assertIn(f'VERDICT {decision}: ', report)
        self.assertIn(f'Held-out: {counts}, 0 accepted, 0 changed (items not shown)', report)
        self.assertNotIn('nothing broken', report)
        self.assertNotRegex(report, 'ひみつ|秘密')

  def test_accepted_heldout_break_is_counted_but_not_shown(self):
    code, report = self.heldout_report(
        [(True, False)], {('ひみつ0', '秘密0'): ('ひみつ0False', '理由の文')})
    self.assertEqual(code, 0)
    self.assertIn('Held-out: 0 fixed, 0 broken, 1 accepted, 0 changed (items not shown)', report)
    self.assertNotRegex(report, 'ひみつ|秘密|理由の文|Accepted breaks')

  def test_different_scope_or_missing_evidence_cannot_pass(self):
    self.measure(self.args.base)
    self.measure(self.args.candidate, editor='PASS a\n', zenz='runtime')
    with self.assertRaisesRegex(SystemExit, 'scope'):
      m.report(self.args)
    (self.args.base / 'scenarios_session.json').unlink()
    with self.assertRaisesRegex(SystemExit, 'scenarios_session.json'):
      m.report(self.args)


class ItemsTest(unittest.TestCase):

  def setUp(self):
    self.tmp = tempfile.TemporaryDirectory()
    self.addCleanup(self.tmp.cleanup)

  def test_window_safety_stop_aborts_comparison_with_partial_results(self):
    output = Path(self.tmp.name)
    (output / 'session.json').write_text('[{"name":"session"}]')
    (output / 'editor.json').write_text('[{"name":"first"},{"name":"unsafe"},{"name":"last"}]')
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

  def test_accepted_items_are_no_longer_held_out(self):
    # accepted.tsv shows the item, so it moves to titiq.tsv (#433).
    accepted = m.load_accepted(m.HERE / 'accepted.tsv')
    heldout = [i for i in m.table_items(m.ROOT / m.TABLE_DIR) if i['source'] == m.HELDOUT]
    self.assertFalse({m.item_key(i['id']) for i in heldout} & accepted.keys())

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

  def test_quality_requires_matching_coverage_even_with_equal_scores(self):
    ok = {'ok': True, 'actual': '雨'}
    skip = {'skip': 'cannot be typed with the default romaji table'}
    timeout = {'skip': 'Zenz did not answer: timeout'}

    def results(row):
      return {'typed': {'a': ok}, 'typed_zenz': {'a': row, 'b': ok}}

    m.require_coverage(results(skip), results(skip))
    for before, after in [(ok, skip), (skip, ok), (ok, timeout), (timeout, timeout)]:
      with self.assertRaises(SystemExit):
        m.require_coverage(results(before), results(after))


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

  def test_fixes_never_make_up_for_a_heldout_break(self):
    # (fixed, broken) held-out items, with a fix elsewhere. As many fixes as
    # breaks, or more, are the cases that once passed (#433). More breaks than
    # fixes held then too; there the reason now gives the breaks, not the net.
    for fixed, broken, decision in [(0, 1, 'HOLD'), (1, 1, 'HOLD'), (3, 3, 'HOLD'),
                                    (3, 1, 'HOLD'), (1, 3, 'HOLD'), (2, 0, 'ADOPT'),
                                    (0, 0, 'ADOPT')]:
      with self.subTest(fixed=fixed, broken=broken):
        rows = [{'suite': 'typed', 'source': m.HELDOUT, 'kind': kind}
                for kind in ['fixed'] * fixed + ['broken'] * broken + ['changed']]
        rows.append({'suite': 'typed', 'source': 'oss', 'kind': 'fixed'})
        got, reasons = m.verdict(rows)
        self.assertEqual(got, decision)
        if broken:
          self.assertEqual(reasons, [f'{broken} break(s) of the held-out set (items not shown)'])

  def test_heldout_break_holds_even_where_others_ask_for_review(self):
    rows = self.rows({'oss': True, 'regression': True, 'titiq_heldout': True},
                     {'oss': False, 'regression': True, 'titiq_heldout': False})
    self.assertEqual(m.verdict(rows)[0], 'HOLD')

  def test_accepted_break_is_not_called_nothing_broken(self):
    rows = self.rows({'oss': False, 'regression': True, 'titiq_heldout': True},
                     {'oss': True, 'regression': False, 'titiq_heldout': True},
                     {('よみ', '読み'): ('c', 'reason')})
    self.assertEqual(m.verdict(rows), ('ADOPT', ['fixes only, no unaccepted break']))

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
