# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Model the checker boundary without starting a build or an IME."""

import contextlib
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import check_pr_results as pr


class ResultsTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.folder = self.root / 'tools/titiq_verify/out/20261221-120000'
        self.docs = ['== Documentation and audit examples',
                     'Docs: 0 error(s), 0 item(s) to review', '== Swift input boundaries']
        self.local = [
            'Titiq evaluation  base abc (abc)  ->  candidate def (def)',
            'Combined verdict: no blocking regression',
            '== summary', 'PASS State ownership and duplication (2 of 2 reviewed) (3s)',
            'PASS bazel test (30s)', 'PASS Conversion quality and C++ checks (250s)',
            'SKIP window tests (VM) (--no-vm)', 'SKIP verify (--no-verify)',
            'SKIP vm-e2e (--no-vm)',
        ]
        self.output = [f'Results and screenshots: {self.folder}']
        self.summary = [
            'tree: def', 'LiveEditor input: swift', '== session scenarios (session.json)',
            'PASS one', 'PASS two', '== LiveEditor scenarios (editor.json)',
            'PASS one', 'PASS two', '== LiveEditor scenario mistakes',
            'PASS scenario_errors: 50 scenarios', '== Zenz scorer after interruption',
            'PASS zenz_scorer_lifecycle', '== Zenz scorer at rest',
            'PASS zenz_scorer_rest: 79 context switches in 10 s',
            'RESULT PASS: 7 passed, 0 failed, 0 known/fixed/skipped',
        ]
        source = self.root / 'tools/titiq_verify/scenarios'
        source.mkdir(parents=True)
        (self.root / 'tools/check.zsh').write_text('''stage "State ownership and duplication" lint stage_state
stage "bazel test" tests stage_test
stage "Conversion quality and C++ checks" checks stage_quality
stage "window tests (VM)" vm stage_window_tests
stage verify verify stage_verify
  stage vm-e2e vm stage_vm_e2e
''')
        (self.folder / 'zenz_runtime').mkdir(parents=True)
        for group in ('session', 'editor'):
            cases = [dict(name=name, steps=[{'type': 'ka'}, {'key': 'Enter'}])
                     for name in ('one', 'two')]
            (source / f'{group}.json').write_text(json.dumps(cases))
            for name in ('one', 'two'):
                self.record(group, name)

    def record(self, group, name, **changes):
        path = self.folder / group / name / 'result.json'
        path.parent.mkdir(parents=True, exist_ok=True)
        row = dict(name=name, status='PASS', input_controller='swift', keys_sent=3, swift_keys=3,
                   keys_delivered=changes.get('keys_sent', 3))
        path.write_text(json.dumps({**row, **changes}))

    def model(self, local=0, swift=0, versions=None):
        (self.folder / 'summary.txt').write_text('\n'.join(self.summary))
        with patch.object(pr, 'ROOT', self.root), patch.object(pr, 'git', return_value='def'), \
             patch.object(pr, 'revision', side_effect=versions or [('def', 'target', 'abc')] * 3), \
             patch.object(pr, 'run', side_effect=[(local, self.docs + self.local), (swift, self.output)]) as run, \
             contextlib.redirect_stdout(io.StringIO()) as log:
            code = pr.check('origin/main')
            self.commands = [c.args[0] for c in run.call_args_list]
            self.log = log.getvalue()
            return code

    def test_sequential_on_fixed_base(self):
        self.assertEqual(self.model(), 0)
        self.assertEqual(self.commands, [
            ['tools/check.zsh', '--no-vm', '--no-verify', '--base=target'],
            ['tools/titiq_verify/verify.zsh', '--jobs=4']])
        self.assertIn('INFO SKIP verify', self.log)
        self.assertIn('INFO LiveEditor input: swift', self.log)

    def test_documentation_review(self):
        self.local[:0] = ['Docs: 0 error(s), 1 item(s) to review', 'REVIEW fixture']
        self.assertEqual(self.model(), 0)
        self.docs[1:2] = ['REVIEW docs/a.md: check file reference: tools/lost.py',
                          'Docs: 0 error(s), 1 item(s) to review']
        self.assertEqual(self.model(), 2)
        self.assertIn('REVIEW Docs:', self.log)
        self.assertEqual(self.model(swift=1), 1)
        for summary in ([], [self.docs[2]] * 2, ['Docs: 0 error(s), 0 item(s) to review'],
                        ['Docs: 1 error(s), 1 item(s) to review']):
            self.docs = self.docs[:2] + summary + ['== Swift input boundaries']
            self.assertEqual(self.model(), 1)

    def test_success_never_masks_failure(self):
        for codes in ((1, 0), (0, 1), (1, 1)):
            self.assertEqual(self.model(*codes), 1)
            self.assertEqual(len(self.commands), 2)

    def test_stop_overrides_other_failure(self):
        self.assertEqual(self.model(1, 4), 4)
        self.assertEqual(self.model(4, 0), 4)
        self.assertEqual(len(self.commands), 1)
        (self.folder / 'editor/.safety-stop').touch()
        self.assertEqual(self.model(), 4)

    def test_ignore_fixture_exclusions_but_require_actual_verdict(self):
        self.local[:0] = ['Excluded session|b on both sides: no Zenz runtime.',
                          'Combined verdict: no blocking regression']
        self.assertEqual(self.model(), 0)
        self.local.insert(3, 'Excluded session|b on both sides: no Zenz runtime.')
        self.assertEqual(self.model(), 2)
        self.local.pop(4)
        self.assertEqual(self.model(), 1)

    def test_unmeasured_or_retried(self):
        self.local[4] = 'SKIP bazel test (nothing affected)'
        self.assertEqual(self.model(), 2)
        self.local[4] = 'PASS bazel test (30s)'
        # A held-out break holds the comparison, whatever was fixed (#433).
        self.local[1:2] = ['Held-out: 1 fixed, 1 broken, 0 accepted, 0 changed (items not shown)',
                           'Combined verdict: review required']
        self.assertEqual(self.model(), 1)
        self.local[1:3] = ['Combined verdict: no blocking regression']
        for status in ('KNOWN', 'FIXED', 'SKIP'):
            self.summary[6] = status + ' one  (reason)'
            self.summary[-1] = 'RESULT PASS: 6 passed, 0 failed, 1 known/fixed/skipped'
            self.record('editor', 'one', status=status)
            self.assertEqual(self.model(), 2)

    def test_retry_needs_first_attempt(self):
        self.summary[6] += '  (run again alone)'
        self.assertEqual(self.model(), 1)
        self.record('editor', 'one', status='FAIL')
        first = self.folder / 'editor/one.first_try'
        (self.folder / 'editor/one').rename(first)
        self.record('editor', 'one')
        self.assertEqual(self.model(), 2)
        self.assertIn('REVIEW Retried', self.log)
        (first / 'result.json').unlink()
        self.assertEqual(self.model(), 1)

    def test_swift_keys_match_each_planned_scenario(self):
        source = self.root / 'tools/titiq_verify/scenarios/editor.json'
        source.write_text(json.dumps([
            {'name': 'one', 'steps': [
                {'times': 2, 'steps': [
                    {'type': 'ka'},
                    {'times': 3, 'steps': [{'key': 'Space', 'repeat': 2}]},
                ]},
                {'key': 'Enter'},
                {'check': {'marked': ''}},
            ]},
            {'name': 'two', 'steps': [{'check': {'marked': ''}}]},
        ]))
        # Two rounds of two letters and six Spaces, then Enter. The
        # initial-state check in the second scenario sends no keys.
        for one, two, expected in ((17, 0, 0), (0, 0, 1), (16, 0, 1), (18, 0, 1),
                                   (17, 1, 1), (16, 1, 1)):
            with self.subTest(one=one, two=two):
                self.record('editor', 'one', keys_sent=one, swift_keys=one)
                self.record('editor', 'two', keys_sent=two, swift_keys=two)
                self.assertEqual(self.model(), expected)
        for sent, verified in ((17, 16), (16, 17)):
            with self.subTest(sent=sent, verified=verified):
                self.record('editor', 'one', keys_sent=sent, swift_keys=verified)
                self.record('editor', 'two', keys_sent=0, swift_keys=0)
                self.assertEqual(self.model(), 1)

    def test_until_counts_each_invocation_in_order(self):
        source = self.root / 'tools/titiq_verify/scenarios/editor.json'
        cases = json.loads(source.read_text())
        cases[0]['steps'] = [
            {'times': 2, 'steps': [
                {'type': 'ka'},
                {'key': 'Ctrl+z', 'repeat': 7, 'until': '機会'},
            ]},
            {'key': 'Enter'},
        ]
        source.write_text(json.dumps(cases))
        first = dict(presses=1, shown='機会')
        last = dict(presses=7, shown='機会')
        runs = [first, last]
        counts = dict(keys_sent=13, swift_keys=13, keys_delivered=13)
        self.record('editor', 'one', **counts, until_runs=runs)
        self.assertEqual(self.model(), 0)
        # Losing one fixed key still leaves the total within the possible range.
        self.record('editor', 'one', keys_sent=12, swift_keys=12, until_runs=runs)
        self.assertEqual(self.model(), 1)
        for key in counts:
            self.record('editor', 'one', **{**counts, key: 12}, until_runs=runs)
            self.assertEqual(self.model(), 1)
        self.record('editor', 'one', **counts)
        self.assertEqual(self.model(), 1)
        for invalid in (None, {}, [first], runs + [last], [None, last],
                        [dict(first, shown='機械'), last]):
            with self.subTest(invalid=invalid):
                self.record('editor', 'one', **counts, until_runs=invalid)
                self.assertEqual(self.model(), 1)
        for value in (0, 8, True, 1.0, '1', None):
            with self.subTest(value=value):
                total = 12 + (value if type(value) is int else 1)
                self.record('editor', 'one', keys_sent=total, swift_keys=total,
                            until_runs=[dict(first, presses=value), last])
                self.assertEqual(self.model(), 1)

    def test_until_results_follow_step_order(self):
        steps = [{'key': 'Ctrl+z', 'repeat': 7, 'until': target}
                 for target in ('機会', '会場の雰囲気')]
        runs = [dict(presses=3, shown='機会'), dict(presses=1, shown='会場の雰囲気')]
        self.assertEqual(pr.planned_keys(steps, runs), 4)
        with self.assertRaises(ValueError):
            pr.planned_keys(steps, runs[::-1])

    def test_invalid_swift_counts(self):
        for count in (None, '3', -1, True):
            self.record('editor', 'one', swift_keys=count, keys_sent=count)
            self.assertEqual(self.model(), 1)

    def test_missing_duplicate_or_wrongly_skipped_stage(self):
        original = self.local.copy()
        for change in (original[:3] + [original[5]], original + [original[3]],
                       original[:3] + original[4:],
                       original[:4] + ['SKIP bazel test (--no-vm)'] + original[5:],
                       original[:-1] + ['PASS vm-e2e (1s)']):
            self.local = change
            self.assertEqual(self.model(), 1)

    def test_auxiliary_checks_count_even_if_total_matches(self):
        original = self.summary.copy()
        for index in (9, 11, 13):
            self.summary = original.copy()
            self.summary.pop(index)
            self.summary[-1] = self.summary[-1].replace('7 passed', '6 passed')
            self.assertEqual(self.model(), 1)
        (self.folder / 'zenz_runtime').rmdir()
        self.assertEqual(self.model(), 2)

    def test_partial_loss_status_or_wrong_id(self):
        for group in ('editor', 'session'):
            path = self.folder / group / 'two/result.json'
            path.unlink()
            self.assertEqual(self.model(), 1)
            self.assertIn(f'Missing {group} result: two', self.log)
            self.record(group, 'two', status='KNOWN')
            self.assertEqual(self.model(), 1)
            path.write_text((self.folder / group / 'one/result.json').read_text())
            self.assertEqual(self.model(), 1)
            self.record(group, 'two')

    def test_omission_in_both_summary_and_records(self):
        self.summary.pop(7)
        self.summary[-1] = self.summary[-1].replace('7 passed', '6 passed')
        (self.folder / 'editor/two/result.json').unlink()
        self.assertEqual(self.model(), 1)
        self.assertIn('planned scenario IDs', self.log)

    def test_duplicate_and_bad_counts(self):
        self.summary[7] = 'PASS one'
        self.assertEqual(self.model(), 1)
        self.assertIn('Duplicate', self.log)
        self.summary[7] = 'PASS two'
        self.summary[-1] = self.summary[-1].replace('7 passed', '6 passed')
        self.assertEqual(self.model(), 1)
        self.assertIn('counts', self.log)

    def test_mismatched_evidence(self):
        for lines, index, bad in ((self.local, 0, 'wrong merge base'), (self.summary, 0, 'tree: bad'),
                                  (self.summary, 1, 'LiveEditor input: legacy'),
                                  (self.summary, -1, 'RESULT FAIL')):
            old, lines[index] = lines[index], bad
            self.assertEqual(self.model(), 1)
            lines[index] = old
        (self.folder / 'editor/one/result.json').write_text('{"status":"PASS"}')
        self.assertEqual(self.model(), 1)

    def test_change_between_runs(self):
        with self.assertRaisesRegex(ValueError, 'Revision changed'):
            self.model(versions=[('def', 'target', 'abc'), ('other', 'target', 'abc')])

    def test_missing_run_does_not_use_latest(self):
        self.output.clear()
        with self.assertRaisesRegex(ValueError, 'Missing'):
            self.model()


if __name__ == '__main__':
    unittest.main()
