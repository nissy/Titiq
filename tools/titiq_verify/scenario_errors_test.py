#!/usr/bin/env python3
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Checks that LiveEditor refuses scenarios that would check nothing (#313).

verify.zsh runs this with the LiveEditor it just built, so the checker of the
scenarios is itself checked. Each mistaken scenario must fail, without a
retry and whatever its known_issue says; the ordinary one must pass:

  scenario_errors_test.py --editor=<live_editor_qa>
"""

import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path

OWN = 'the scenario checks something of its own'
# name: (scenario, the failed expectation it must report, or None to pass)
CASES = {
    'no_check': ({'steps': [{'type': 'ka'}]}, OWN),
    'empty_check': ({'steps': [{'type': 'ka'}, {'check': {}}]},
                    'check: the check lists something'),
    'times_zero': ({'steps': [{'type': 'ka'}, {'check': {'marked': 'か'}},
                              {'times': 0, 'steps': [{'chek': {'marked': 'か'}}]}]},
                   'times runs 1 to 100 times'),
    'times_text': ({'steps': [{'type': 'ka'}, {'check': {'marked': 'か'}},
                              {'times': '2', 'steps': [{'check': {'marked': 'か'}}]}]},
                   'times runs 1 to 100 times'),
    'times_true': ({'steps': [{'type': 'ka'}, {'check': {'marked': 'か'}},
                              {'times': True, 'steps': [{'check': {'marked': 'か'}}]}]},
                   'times runs 1 to 100 times'),
    'empty_variants': ({'variants': {}, 'steps': [{'type': 'ka'}, {'check': {'marked': 'か'}}]},
                       'variants lists at least one configuration'),
    'misspelled_field': ({'require': ['zenz'], 'steps': [{'type': 'ka'}, {'check': {'marked': 'か'}}]},
                         'unknown scenario field require'),
    'empty_candidates_start': ({'steps': [{'type': 'ka'},
                                          {'check': {'marked': 'か', 'candidates_start': []}}]},
                               'check: candidates_start needs at least one row'),
    'compares_nothing': ({'steps': [{'check': {'below': True}}]}, OWN),
    'misspelled_step': ({'steps': [{'type': 'ka'}, {'chek': {'marked': 'か'}},
                                   {'check': {'marked': 'か'}}]}, 'unknown step chek'),
    'unknown_check': ({'steps': [{'type': 'ka'}, {'check': {'marked': 'か', 'markd': 'か'}}]},
                      'check: unknown check markd'),
    'known_cannot_hide': ({'steps': [{'type': 'ka'}],
                           'known_issue': {'why': 'test', 'checks': ['scenario']}}, OWN),
    'ordinary': ({'steps': [{'type': 'ka'}, {'check': {'marked': 'か'}}]}, None),
}
# Values read otherwise than written (#355): a count that sends nothing, a
# need that is not the one named, a known issue that hides other failures.
COUNT = 'repeat runs 1 to 100 times'
for label, count in {'zero': 0, 'negative': -1, 'fraction': 1.5, 'point': 2.0, 'text': '2',
                     'true': True, 'null': None, 'over': 101, 'huge': 10**10}.items():
  CASES[f'repeat_{label}'] = ({'steps': [{'type': 'ka'}, {'key': 'Left', 'repeat': count},
                                         {'check': {'marked': 'か'}}]}, COUNT)
NEEDS = 'requires lists known needs once each: zenz'
for label, need in {'capital': ['Zenz'], 'text': 'zenz', 'substring': 'notzenz', 'empty': [],
                    'twice': ['zenz', 'zenz'], 'null': None, 'unknown': ['zenz', 'gpu']}.items():
  CASES[f'requires_{label}'] = ({'requires': need,
                                 'steps': [{'type': 'ka'}, {'check': {'marked': 'か'}}]}, NEEDS)
CASES['times_without_steps'] = ({'steps': [{'type': 'ka'}, {'check': {'marked': 'か'}},
                                           {'times': 2}]},
                                'times repeats a nonempty list of steps')
CASES['times_null_steps'] = ({'steps': [{'type': 'ka'}, {'check': {'marked': 'か'}},
                                        {'times': 2, 'steps': None}]},
                             'times repeats a nonempty list of steps')
# A step that is not a step object, also inside times and next to hold_zenz.
for label, steps in {'null_step': [{'type': 'ka'}, {'check': {'marked': 'か'}},
                                   {'times': 2, 'steps': [None]}],
                     'held_null_step': [{'type': 'ka'}, {'check': {'marked': 'か'}},
                                        {'times': 1, 'steps': [None, {'hold_zenz': 'か'}]}],
                     'text_step': [{'type': 'ka'}, 'Space', {'check': {'marked': 'か'}}],
                     'null': None}.items():
  CASES[f'steps_{label}'] = ({'steps': steps}, 'steps lists step objects')
FAILING = [{'type': 'ka'}, {'check': {'marked': 'き'}}]
MISSED = 'check: composition shows き'
SHAPE = 'known_issue gives why and the exact checks it expects to fail'
for label, known in {'empty_entry': {'why': 'test', 'checks': ['']},
                     'no_checks': {'why': 'test', 'checks': []},
                     'no_why': {'checks': [MISSED]},
                     'text_checks': {'why': 'test', 'checks': MISSED},
                     'twice_listed': {'why': 'test', 'checks': [MISSED, MISSED]},
                     'unknown_field': {'why': 'test', 'checks': [MISSED], 'check': [MISSED]}}.items():
  CASES[f'known_{label}'] = ({'steps': FAILING, 'known_issue': known}, SHAPE)
CASES['known_partial'] = ({'steps': FAILING,
                           'known_issue': {'why': 'test', 'checks': ['composition shows']}},
                          'known_issue matches no check of the scenario: composition shows')
# The editor's own checks are never the scenario's known issue.
CASES['known_window'] = ({'steps': FAILING, 'known_issue': {
    'why': 'test', 'checks': [MISSED, 'every posted key reached the editor']}},
                         'known_issue matches no check of the scenario: '
                         'every posted key reached the editor')
# A value a check does not take is a mistake, not a failure to know.
CASES['known_status_tag'] = ({'steps': [{'type': 'ka'}, {'check': {'status_tag': True}}],
                              'known_issue': {'why': 'test',
                                              'checks': ['check: status_tag takes false only']}},
                             'check: status_tag takes false only')
CASES['known_twice_made'] = ({'steps': FAILING + [FAILING[1]],
                              'known_issue': {'why': 'test', 'checks': [MISSED]}},
                             'known_issue matches more than one check: ' + MISSED)
# name: (scenario, status): the known failure alone is KNOWN; with another
# failure the scenario fails on that one.
KNOWN = {
    'known_exact': ({'steps': FAILING, 'known_issue': {'why': 'test', 'checks': [MISSED]}},
                    'KNOWN'),
    'known_and_new': ({'steps': FAILING + [{'check': {'text': 'き'}}],
                       'known_issue': {'why': 'test', 'checks': [MISSED]}}, 'FAIL'),
}
# A scenario stopped by an exception before its first check keeps that
# failure, and its retry: it did not run all its steps, so it cannot be
# said to check nothing.
STOPPED = {'exception_before_check': {'steps': [{'type': 5}, {'check': {'marked': 'か'}}]},
           # A known issue whose check was never reached changes nothing.
           'exception_before_known': {'steps': [{'type': 5}, {'check': {'marked': 'き'}}],
                                      'known_issue': {'why': 'test', 'checks': [MISSED]}}}
# A failed comparison, with a line break in what it wanted.
LINE_BREAK = {'line_break': {'steps': [{'type': 'ka'}, {'check': {'text': 'か\nき'}}]}}


def main():
  parser = argparse.ArgumentParser(description=__doc__)
  parser.add_argument('--editor', type=Path, required=True)
  args = parser.parse_args()
  with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    file = root / 'errors.json'
    file.write_text(json.dumps([{'name': name, **scenario}
                                for name, (scenario, _) in CASES.items()] +
                               [{'name': name, **scenario} for name, scenario in STOPPED.items()] +
                               [{'name': name, **scenario}
                                for name, (scenario, _) in KNOWN.items()] +
                               [{'name': name, **scenario}
                                for name, scenario in LINE_BREAK.items()]))
    out = root / 'results'
    try:
      run = subprocess.run([args.editor, f'--scenarios={file}', f'--out={out}', '--jobs=2'],
                           capture_output=True, text=True, timeout=300)
    finally:
      # The temporary folder goes with this checker: tell verify.zsh about a
      # safety stop even on a timeout.
      if (out / '.safety-stop').exists():
        print('STOP scenario_errors: window safety stop')
        sys.exit(4)
    if run.returncode == 4:
      print('STOP scenario_errors: window safety stop')
      return 4
    failed = []
    for name, (_, want) in CASES.items():
      path = out / name / 'result.json'
      report = json.loads(path.read_text()) if path.exists() else {}
      missed = [c['what'] for c in report.get('checks', []) if not c.get('ok')]
      if want is None:
        ok = report.get('status') == 'PASS'
      else:
        # A mistake is not retried: running again cannot fix the scenario.
        ok = (report.get('status') == 'FAIL' and want in missed and
              not (out / f'{name}.first_try').exists())
      if not ok:
        failed.append(f'{name}: {report.get("status", "no report")} {missed}')
    for name in STOPPED:
      path = out / name / 'result.json'
      report = json.loads(path.read_text()) if path.exists() else {}
      missed = [c['what'] for c in report.get('checks', []) if not c.get('ok')]
      if not (report.get('status') == 'FAIL' and any(m.startswith('exception') for m in missed)
              and OWN not in missed and not any(m.startswith('known_issue') for m in missed)
              # An exception is retried, a known issue or not.
              and (out / f'{name}.first_try').exists()):
        failed.append(f'{name}: {report.get("status", "no report")} {missed}')
    for name, (_, status) in KNOWN.items():
      path = out / name / 'result.json'
      report = json.loads(path.read_text()) if path.exists() else {}
      missed = [c['what'] for c in report.get('checks', []) if not c.get('ok')]
      # Each failure is the scenario's own comparison, not a mistake in it.
      if (report.get('status') != status or
          any(m.startswith('known_issue') for m in missed)):
        failed.append(f'{name}: {report.get("status", "no report")} {missed}')
    # verify.zsh counts the lines that start with a verdict: a value with a
    # line break stays on its own report line.
    if '    want: check: text is か\\nき' not in run.stdout.splitlines():
      failed.append('a line break in the report is not escaped')
    # Scenarios failed, none stopped the run or broke the runner.
    if run.returncode != 1:
      failed.append(f'the run ended with {run.returncode}, not 1')
    for line in failed:
      print(f'FAIL scenario_errors {line}')
    if not failed:
      print(f'PASS scenario_errors: '
            f'{len(CASES) + len(STOPPED) + len(KNOWN) + len(LINE_BREAK)} scenarios')
    return 1 if failed else 0


if __name__ == '__main__':
  sys.exit(main())
