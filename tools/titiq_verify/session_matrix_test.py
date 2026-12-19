#!/usr/bin/env python3
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Exercise the Session scenario checker and its CLI without building an IME."""
import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CHECKER = Path(__file__).with_name('session_matrix.py')
TYPOS = CHECKER.with_name('typo_measure.py')
TYPED = '''preedit {
  Segment {
    value: "あ"
  }
}'''
ESCAPED = r'''preedit {
  Segment {
    value: "日\"\\本"
    value_length: 4
    key: "\343\201\202\"\\い"
    corrected_reading: "う\\え"
    reading_correction_type: TYPING_CORRECTION
  }
}
result {
  value: "前[ PASSED ]\"\\後"
  tokens {
    value: "前"
  }
}
candidate_window {
  focused_index: 9
  Candidate {
    index: 9
    value: "候\"\\補"
    annotation {
      description: "<打ち間違え: あ\"\\い>"
    }
  }
  Candidate {
    index: 10
    value: "\\343\t\nPASS extra"
  }
}'''


def scenario(name, **checks):
  return {'name': name, 'steps': [{'type': 'a'}, {'check': checks, 'label': 'typed'}]}


def fake_session(root, response):
  # One response per SHOW_OUTPUT, just like session_handler_main --test.
  binary = root / 'session'
  (root / 'response').write_bytes(response if isinstance(response, bytes) else response.encode())
  binary.write_text("""#!/bin/sh
for arg; do
  case $arg in --input=*) input=${arg#--input=} ;; esac
done
while read -r command; do
  if [ "$command" = SHOW_OUTPUT ]; then
    echo 'goo.gle/debugstr   '
    cat "$(dirname "$0")/response"
    echo
  fi
done < "$input"
echo '[ PASSED ] test.tsv'
""")
  binary.chmod(0o700)
  return binary


class SessionMatrixTest(unittest.TestCase):

  def run_cases(self, cases, expected, response=TYPED):
    tmp = tempfile.TemporaryDirectory()
    self.addCleanup(tmp.cleanup)
    root = Path(tmp.name)
    binary = fake_session(root, response)
    file = root / 'cases.json'
    file.write_text(json.dumps(cases))
    out = root / 'results'
    proc = subprocess.run([sys.executable, '-I', str(CHECKER), f'--binary={binary}',
                           f'--scenarios={file}', f'--out={out}'],
                          text=True, capture_output=True, timeout=15)
    # verify.zsh counts the lines beginning with a result, one per scenario.
    self.assertEqual(proc.returncode, int('FAIL' in expected.values()), proc.stderr)
    rows = re.findall(r'^(PASS|FAIL|SKIP) (\S+)', proc.stdout, re.M)
    self.assertCountEqual(rows, [(status, name) for name, status in expected.items()])
    reports = {}
    for name, status in expected.items():
      report = json.loads((out / name / 'result.json').read_text())
      self.assertEqual(report['status'], status)
      if status == 'PASS':
        self.assertTrue(report['checks'])
      reports[name] = report
    return reports, proc.stdout, out

  def test_only_display_or_no_check_fails_before_starting_a_session(self):
    cases = [scenario('display', text='不一致'), scenario('empty'),
             {'name': 'missing', 'steps': [{'type': 'a'}]},
             {'name': 'zero', 'steps': [{'times': 0, 'steps': [{'check': {'marked': 'あ'}}]}]}]
    reports, summary, out = self.run_cases(cases, {s['name']: 'FAIL' for s in cases})
    for name, report in reports.items():
      self.assertEqual(report['checks'], [])
      self.assertTrue(report['reason'])
      self.assertIn(report['reason'], summary)
      self.assertIn(report['reason'], (out / name / 'result.log').read_text())
      self.assertFalse((out / name / 'input.tsv').exists())
    self.assertIn('text', summary)

  def test_a_misspelled_step_fails_before_starting_a_session(self):
    # A second check spelled wrongly would otherwise be skipped while the
    # first one passes (#313). LiveEditor-only steps are not Session steps.
    check = {'check': {'marked': 'あ'}}
    cases = [{'name': 'misspelled', 'steps': [{'type': 'a'}, check, {'chek': {'marked': 'あ'}}]},
             {'name': 'editor_step', 'steps': [{'type': 'a'}, check, {'pause': 0.1}]},
             {'name': 'noted', 'steps': [{'type': 'a', 'comment': 'a note'}, check]}]
    reports, summary, _ = self.run_cases(
        cases, {'misspelled': 'FAIL', 'editor_step': 'FAIL', 'noted': 'PASS'})
    self.assertEqual(reports['misspelled']['reason'], 'unknown step chek')
    self.assertEqual(reports['editor_step']['reason'], 'unknown step pause')

  def test_a_misspelled_scenario_field_or_an_empty_repeat_fails_before_starting(self):
    # "require" would run a Zenz scenario without its scorer, and steps under
    # "times": 0 would never have their names read (#317). LiveEditor-only
    # fields are not Session fields.
    check = {'check': {'marked': 'あ'}}
    cases = [{'name': 'require', 'require': ['zenz'], 'steps': [{'type': 'a'}, check]},
             {'name': 'width', 'width': 300, 'steps': [{'type': 'a'}, check]},
             {'name': 'zero', 'steps': [{'type': 'a'}, check,
                                        {'times': 0, 'steps': [{'chek': {'marked': 'あ'}}]}]},
             {'name': 'text', 'steps': [{'type': 'a'}, check, {'times': '2', 'steps': [check]}]},
             {'name': 'true', 'steps': [{'type': 'a'}, check, {'times': True, 'steps': [check]}]},
             {'name': 'no_variant', 'variants': {}, 'steps': [{'type': 'a'}, check]},
             {'name': 'described', 'description': 'a note', 'steps': [{'type': 'a'}, check]}]
    reports, _, out = self.run_cases(
        cases, {'require': 'FAIL', 'width': 'FAIL', 'zero': 'FAIL', 'text': 'FAIL',
                'true': 'FAIL', 'no_variant': 'FAIL', 'described': 'PASS'})
    self.assertEqual(reports['true']['reason'], 'times runs 1 to 100 times')
    self.assertEqual(reports['no_variant']['reason'], 'variants lists at least one configuration')
    self.assertEqual(reports['text']['reason'], 'times runs 1 to 100 times')
    self.assertEqual(reports['require']['reason'], 'unknown scenario field require')
    self.assertEqual(reports['width']['reason'], 'unknown scenario field width')
    self.assertEqual(reports['zero']['reason'], 'times runs 1 to 100 times')
    for name in ('require', 'width', 'zero', 'text', 'true', 'no_variant'):
      self.assertFalse((out / name / 'input.tsv').exists())

  def test_a_mistaken_count_or_need_fails_before_starting(self):
    # A count that sends nothing, or a need the runner reads otherwise than
    # it is written, would let the scenario pass on something else (#355).
    check = {'check': {'marked': 'あ'}}
    counts = {'zero': 0, 'negative': -1, 'fraction': 1.5, 'point': 2.0, 'text': '2',
              'true': True, 'null': None, 'over': 101, 'huge': 10**10}
    cases = []
    want = {}
    for step in ('repeat', 'kana_twice'):
      for label, count in counts.items():
        name = f'{step}_{label}'
        given = {'key': 'Space', 'repeat': count} if step == 'repeat' else {'kana_twice': count}
        cases.append({'name': name, 'steps': [{'type': 'a'}, given, check]})
        want[name] = f'{step} runs 1 to 100 times'
    needs = {'capital': ['Zenz'], 'text': 'zenz', 'substring': 'notzenz', 'empty': [],
             'twice': ['zenz', 'zenz'], 'null': None, 'unknown': ['zenz', 'gpu']}
    for label, need in needs.items():
      name = f'requires_{label}'
      cases.append({'name': name, 'requires': need, 'steps': [{'type': 'a'}, check]})
      want[name] = 'requires lists known needs once each: zenz'
    cases.append({'name': 'times_without_steps', 'steps': [{'type': 'a'}, {'times': 2}, check]})
    want['times_without_steps'] = 'times repeats a nonempty list of steps'
    cases.append({'name': 'times_null_steps',
                  'steps': [{'type': 'a'}, {'times': 2, 'steps': None}, check]})
    want['times_null_steps'] = 'times repeats a nonempty list of steps'
    for label, steps in {'null_step': [{'type': 'a'}, {'times': 2, 'steps': [None]}, check],
                         'text_step': [{'type': 'a'}, 'Space', check], 'null': None}.items():
      cases.append({'name': f'steps_{label}', 'steps': steps})
      want[f'steps_{label}'] = 'steps lists step objects'
    # The ordinary ones.
    cases += [{'name': 'repeat_two', 'steps': [{'type': 'a'}, {'key': 'Left', 'repeat': 2}, check]},
              {'name': 'kana_once', 'steps': [{'type': 'a'}, {'kana_twice': 1}, check]},
              {'name': 'needs_zenz', 'requires': ['zenz'], 'steps': [{'type': 'a'}, check]},
              {'name': 'most', 'steps': [{'type': 'a'}, {'key': 'Left', 'repeat': 100}, check]}]
    reports, _, out = self.run_cases(
        cases, {**{name: 'FAIL' for name in want},
                'repeat_two': 'PASS', 'kana_once': 'PASS', 'needs_zenz': 'SKIP', 'most': 'PASS'})
    for name, reason in want.items():
      self.assertEqual(reports[name]['reason'], reason, name)
      self.assertFalse((out / name / 'input.tsv').exists(), name)

  def test_mixed_checks_report_only_comparisons_and_identify_omissions(self):
    case = scenario('mixed', text='不一致', marked='あ')
    case['steps'].append({'times': 2, 'steps': [{'label': 'panel', 'check': {'list': True}}]})
    reports, summary, out = self.run_cases([case], {'mixed': 'PASS'})
    report = reports['mixed']
    self.assertEqual([c['detail'] for c in report['checks']], ['あ'])
    self.assertEqual(report['omitted'], [{'label': 'typed', 'check': 'text'},
                                         {'label': 'panel', 'check': 'list'},
                                         {'label': 'panel', 'check': 'list'}])
    for text in (summary, (out / 'mixed' / 'result.log').read_text()):
      self.assertIn('typed: text', text)
      self.assertIn('panel: list', text)
      self.assertIn('LiveEditor', text)

  def test_a_failure_is_counted_even_among_valid_scenarios(self):
    cases = [scenario('correct', marked='あ'), scenario('mismatch', marked='違う', ruby='あ'),
             scenario('typo', markde='あ'), scenario('display', status_tag=False)]
    reports, summary, _ = self.run_cases(
        cases, {'correct': 'PASS', 'mismatch': 'FAIL', 'typo': 'FAIL', 'display': 'FAIL'})
    self.assertFalse(reports['mismatch']['checks'][0]['ok'])
    self.assertIn('typed: ruby', summary)
    self.assertIn('unknown check markde', summary)

  def test_missing_optional_runtime_only_skips_valid_scenarios(self):
    ready = dict(scenario('ready', marked='あ'), requires=['zenz'])
    invalid = dict(scenario('invalid', text='あ'), requires=['zenz'])
    self.run_cases([ready], {'ready': 'SKIP'})
    self.run_cases([invalid], {'invalid': 'FAIL'})

  def test_an_empty_candidate_comparison_is_not_a_check_for_absence(self):
    cases = [scenario('prefix', candidates_start=[]), scenario('rows', candidate_at={}),
             scenario('no_correction', correction=[])]
    self.run_cases(cases, {'prefix': 'FAIL', 'rows': 'FAIL', 'no_correction': 'PASS'})

  def test_strings_are_decoded_once_before_comparing(self):
    exact = scenario('exact', marked='日"\\本', reading='あ"\\い', committed='前[ PASSED ]"\\後',
                     focused_index=9, focused='候"\\補', candidates_start=['候"\\補', '\\343\t\nPASS extra'],
                     correction=['あ"\\い>う\\え:TYPING_CORRECTION'])
    cases = [exact, scenario('absent', marked=''), scenario('cut', focused='候\\'),
             scenario('mismatch', second_candidate='wrong')]
    self.run_cases(cases, {'exact': 'PASS', 'absent': 'FAIL', 'cut': 'FAIL',
                           'mismatch': 'FAIL'}, ESCAPED)
    for empty in ('consumed: true', TYPED.replace('あ', '')):
      self.run_cases([scenario('empty', marked='')], {'empty': 'PASS'}, empty)

  def test_bad_output_cannot_pass_as_empty_composition(self):
    for bad in ('', TYPED[:-1], TYPED.replace('  }', ' }'), TYPED.replace('value:', 'key:'),
                TYPED.replace('あ"', 'あ'), TYPED.replace('あ', r'\q'),
                TYPED.replace('あ', r'\400'), TYPED.replace('あ', r'\343'),
                ESCAPED.replace('value_length: 4', 'value_length: 5'),
                ESCAPED.replace('index: 9', 'index: invalid'), b'\xff'):
      with self.subTest(bad=bad):
        reports, summary, out = self.run_cases([scenario('bad', marked='')], {'bad': 'FAIL'}, bad)
        reason = reports['bad']['reason']
        self.assertIn('SHOW_OUTPUT', reason)
        self.assertIn(reason, summary)
        self.assertIn(reason, (out / 'bad' / 'result.log').read_text())

  def test_checked_fields_cannot_change_shape_or_overwrite_a_value(self):
    empty = scenario('empty', marked='')
    for bad in ('preedit: "oops"', 'preedit {\n  Segment: oops\n}',
                TYPED.replace('あ"', 'あ"\n    value: ""'),
                'result {\n  value: "確定"\n}\nresult {\n  value: ""\n}',
                'candidate_window {\n  Candidate: 1\n}'):
      with self.subTest(bad=bad):
        reports, _, _ = self.run_cases([empty], {'empty': 'FAIL'}, bad)
        self.assertIn('SHOW_OUTPUT', reports['empty']['reason'])
    # Newer or older binaries may print other repeated fields.
    self.run_cases([empty], {'empty': 'PASS'},
                   'consumed: true\nother {\n  value: 1\n  value: 2\n  Segment: 3\n}')

  def test_typo_measure_uses_the_same_reader(self):
    for valid in (True, False):
      with self.subTest(valid=valid), tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        response = ESCAPED.replace(r'\"\\い"', 'いうえ"', 1) if valid else TYPED[:-1]
        binary = fake_session(root, response)
        corpus, out = root / 'corpus', root / 'results'
        corpus.write_text('あいうえ\n')
        proc = subprocess.run([sys.executable, '-I', str(TYPOS), f'--binary={binary}',
                               f'--corpus={corpus}', f'--out={out}', '--jobs=1'],
                              text=True, capture_output=True, timeout=15)
        self.assertEqual(proc.returncode, 0 if valid else 1, proc.stderr)
        if valid:
          correct = json.loads((out / 'summary.json').read_text())['correct']
          self.assertEqual(correct['offered'][0]['offered'], ['あ"\\い'])
          self.assertEqual(len(correct['fixed']), 1)
        else:
          self.assertIn('SHOW_OUTPUT', proc.stderr)
          self.assertTrue((out / 'batch0' / 'output.txt').exists())
          self.assertFalse((out / 'summary.json').exists())


if __name__ == '__main__':
  unittest.main()
