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


def scenario(name, **checks):
  return {'name': name, 'steps': [{'type': 'a'}, {'check': checks, 'label': 'typed'}]}


class SessionMatrixTest(unittest.TestCase):

  def run_cases(self, cases, expected):
    tmp = tempfile.TemporaryDirectory()
    self.addCleanup(tmp.cleanup)
    root = Path(tmp.name)
    # One response per SHOW_OUTPUT, just like session_handler_main --test.
    binary = root / 'session'
    binary.write_text("""#!/bin/sh
for arg; do
  case $arg in --input=*) input=${arg#--input=} ;; esac
done
while read -r command; do
  if [ "$command" = SHOW_OUTPUT ]; then
    echo 'goo.gle/debugstr'
    echo 'preedit {
  Segment {
    value: "あ"
  }
}'
  fi
done < "$input"
""")
    binary.chmod(0o700)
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


if __name__ == '__main__':
  unittest.main()
