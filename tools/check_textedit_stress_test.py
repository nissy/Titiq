# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Check individual TextEdit results independently of Bazel's overall verdict."""

import contextlib
import io
from pathlib import Path
import tempfile
import unittest

from check_textedit_stress import TARGET, classify, compare


NAMES = ('ignoredInsertWithIdenticalReports', 'reportStillHiddenAfterSuccessfulMark')
EXPECTED = Path(__file__).with_name('textedit_stress_expected.txt').read_text().splitlines()


def case(name, fixed):
    parameterized = name == NAMES[0]
    call = name + ('(restored:)' if parameterized else '()')
    lines = [f'􀟈 Test {call} started.']
    if parameterized:
        lines.extend(f'􀟈 Test case passing 1 argument restored → {arg} to {call} started.'
                     for arg in ('true', 'false'))
    if not fixed:
        lines.extend('􀢄 ' + line.replace('.swift:', '.swift:217:9:')
                     for line in EXPECTED if line.startswith('Test ' + call))
    count = ' with 2 test cases' if parameterized else ''
    issues = 6 if parameterized else 4
    result = 'passed after 0.25 seconds.' if fixed else f'failed after 0.25 seconds with {issues} issues.'
    icon = '􁁛' if fixed else '􀢄'
    lines.append(f'{icon} Test {call}{count} {result}')
    return lines


def complete_log(lines):
    count = sum('recorded an issue' in line for line in lines)
    result = f'failed after 0.045 seconds with {count} issues.' if count else 'passed after 0.045 seconds.'
    icon = '􀢄' if count else '􁁛'
    end = [f'{icon} Suite TextEditStressTests {result}', f'{icon} Test run with 2 tests in 1 suite {result}']
    return '\n'.join(lines + end)


class StressTest(unittest.TestCase):
    def test_independent_results(self):
        for fixed in [(), NAMES[:1], NAMES[1:], NAMES]:
            with self.subTest(fixed=fixed):
                first, second = (case(name, name in fixed) for name in NAMES)
                # Swift Testing can start both tests before reporting either result.
                self.assertEqual(classify(complete_log(first[:1] + second + first[1:])),
                                 {name: 'FIXED' if name in fixed else 'KNOWN' for name in NAMES})

    def test_incomplete_or_repeated_execution(self):
        for fixed in [False, True]:
            first, second = (case(name, fixed) for name in NAMES)
            for problem, tail in [('missing', []), ('no start', second[1:]),
                                  ('interrupted', second[:-1]), ('repeated', second * 2),
                                  ('duplicate finish', second + second[-1:])]:
                with self.subTest(fixed=fixed, problem=problem), self.assertRaises(ValueError):
                    classify(complete_log(first + tail))

    def test_result_must_agree_with_diagnostics(self):
        for fixed in [False, True]:
            first, second = (case(name, fixed) for name in NAMES)
            second[-1] = case(NAMES[1], not fixed)[-1]
            with self.subTest(fixed=fixed), self.assertRaises(ValueError):
                classify(complete_log(first + second))

    def test_different_failures_with_same_total(self):
        log = complete_log(case(NAMES[0], False) + case(NAMES[1], False))
        for old, new in [('!rig.log.contains(.reset)', '!rig.log.contains(.delegate)'),
                         ('true at', 'false at'), ('rig.document.mark', 'rig.document.selection')]:
            with self.subTest(changed=old):
                self.assertIn(old, log)
                with self.assertRaises(ValueError):
                    classify(log.replace(old, new, 1))

    def test_incomplete_or_inconsistent_summary(self):
        for fixed in (False, True):
            lines = case(NAMES[0], fixed) + case(NAMES[1], fixed)
            log = complete_log(lines)
            for old, new in [('Test run with 2 tests', 'Test run with 3 tests'),
                             ('in 1 suite', 'in 2 suites'),
                             ('passed after' if fixed else '10 issues', 'failed after' if fixed else '11 issues')]:
                with self.subTest(fixed=fixed, changed=old):
                    head, match, rest = log.rpartition(old)
                    self.assertTrue(match)
                    with self.assertRaises(ValueError):
                        classify(head + new + rest)
            for problem, broken in [('truncated', '\n'.join(log.splitlines()[:len(lines) + 1])),
                                    ('late output', log + '\nUnexpected output'),
                                    ('crash', complete_log(lines + ['Segmentation fault: 11'])),
                                    ('duplicate summary', complete_log(log.splitlines()))]:
                with self.subTest(fixed=fixed, problem=problem), self.assertRaises(ValueError):
                    classify(broken)

    def test_extra_failure_after_known_errors(self):
        log = complete_log(case(NAMES[0], False) + case(NAMES[1], False))
        with self.assertRaises(ValueError):
            classify(log.replace('6 issues', '7 issues'))

    def test_other_test_cannot_be_ignored(self):
        with self.assertRaises(ValueError):
            classify(complete_log(case(NAMES[0], False) + case(NAMES[1], False) + case('unexpectedTest', True)))

    def test_both_arguments_required_even_after_fix(self):
        for fixed in [False, True]:
            lines = case(NAMES[0], fixed) + case(NAMES[1], fixed)
            for replacement in [[], [lines[2]]]:
                with self.subTest(fixed=fixed, replacement=replacement), self.assertRaises(ValueError):
                    classify(complete_log(lines[:1] + replacement + lines[2:]))


class BazelReportTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.failed = {'finished': {'exitCode': {'name': 'TESTS_FAILED'}}}
        self.success = {'finished': {'exitCode': {'name': 'SUCCESS'}}}

    def report(self, fixed=False, label=TARGET, **changes):
        path = self.root / f'swift {fixed}.log'
        path.write_text(complete_log(case(NAMES[0], fixed) + case(NAMES[1], fixed)))
        status = 'PASSED' if fixed else 'FAILED'
        summary = dict(overallStatus=status, totalRunCount=1, attemptCount=1)
        summary[status.lower()] = [{'uri': path.as_uri()}]
        summary.update(changes)
        return {'id': {'testSummary': {'label': label}}, 'testSummary': summary}

    def test_valid_runs(self):
        for fixed in (False, True):
            events = [self.report(fixed), self.success if fixed else self.failed]
            with self.subTest(fixed=fixed), contextlib.redirect_stdout(io.StringIO()) as out:
                compare(events, 0 if fixed else 3)
                self.assertEqual(out.getvalue().count('FIXED #' if fixed else 'KNOWN #'), 2)

    def test_incomplete_or_inconsistent_run(self):
        report = self.report()
        for problem, events, code in [
            ('missing', [self.failed], 3),
            ('duplicate', [report, report, self.failed], 3),
            ('other target', [report, self.report(label='//mac:other_test'), self.failed], 3),
            ('interrupted', [report], 3),
            ('wrong exit', [report, self.failed], 0),
            ('wrong finish', [report, self.success], 3),
        ]:
            with self.subTest(problem=problem), self.assertRaises(ValueError):
                compare(events, code)

    def test_invalid_summary(self):
        failed = self.report()['testSummary']['failed']
        for changes in [dict(attemptCount=2), dict(totalRunCount=2), dict(overallStatus='TIMEOUT'),
                        dict(failed=[]), dict(failed=[{'uri': 'https://example.org/test.log'}]),
                        dict(overallStatus='PASSED', passed=failed)]:
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                compare([self.report(**changes), self.failed], 3)


if __name__ == '__main__':
    unittest.main()
