# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Check individual TextEdit results independently of Bazel's overall verdict."""

import contextlib
import io
from pathlib import Path
import tempfile
import unittest

from check_textedit_stress import classify, compare


MAC = ('IgnoredInsertWithIdenticalReports', 'IgnoredRestoredInsertWithIdenticalReports')
SWIFT = ('ignoredInsertWithIdenticalReports', 'reportStillHiddenAfterSuccessfulMark')
EXPECTED = Path(__file__).with_name('textedit_stress_expected.txt').read_text().splitlines()


def mac_case(name, fixed):
    case = f"-[GTMGoogleTestRunner TextEditInsertionSafety::{name}]"
    lines = [f"Test Case '{case}' started."]
    if not fixed:
        lines.extend('/private/tmp/mac/mozc_imk_input_controller_test.mm:3380: error: '
                     + line.replace('ADDR', '0x16ef827f0').replace('.mm:', '.mm:554:')
                     .replace('goo.gle/debug', 'goo.gle/debugstr')
                     for line in EXPECTED if line.startswith(case))
    verdict = 'passed' if fixed else 'failed'
    lines.append(f"Test Case '{case}' {verdict} (0.005 seconds).")
    return lines


def swift_case(name, fixed):
    parameterized = name == SWIFT[0]
    case = name + ('(restored:)' if parameterized else '()')
    lines = [f'􀟈 Test {case} started.']
    if parameterized:
        lines.extend(f'􀟈 Test case passing 1 argument restored → {arg} to {case} started.'
                     for arg in ('true', 'false'))
    if not fixed:
        lines.extend('􀢄 ' + line.replace('.swift:', '.swift:217:9:')
                     for line in EXPECTED if line.startswith('Test ' + case))
    count = ' with 2 test cases' if parameterized else ''
    issues = 6 if parameterized else 4
    result = 'passed after 0.25 seconds.' if fixed else f'failed after 0.25 seconds with {issues} issues.'
    icon = '􁁛' if fixed else '􀢄'
    lines.append(f'{icon} Test {case}{count} {result}')
    return lines


RUNNERS = [('mac', MAC, mac_case), ('swift', SWIFT, swift_case)]


def complete_log(kind, lines):
    if kind == 'mac':
        count = sum(': error: ' in line for line in lines)
        verdict = 'failed' if count else 'passed'
        end = [
            f"Test Suite 'All tests' {verdict} at 2026-12-22 13:26:15.608.",
            f'\t Executed 2 tests, with {count} failures (0 unexpected) in 0.502 (0.504) seconds',
            '** TEST EXECUTE FAILED **' if count else '** TEST EXECUTE SUCCEEDED **',
            '', 'Testing started',
        ]
        if count:
            end.append("error: tests exited with '65'")
    else:
        count = sum('recorded an issue' in line for line in lines)
        result = f'failed after 0.045 seconds with {count} issues.' if count else 'passed after 0.045 seconds.'
        icon = '􀢄' if count else '􁁛'
        end = [f'{icon} Suite TextEditStressTests {result}', f'{icon} Test run with 2 tests in 1 suite {result}']
    return '\n'.join(lines + end)


class StressTest(unittest.TestCase):
    def test_independent_results(self):
        for kind, names, case in RUNNERS:
            for fixed in [(), names[:1], names[1:], names]:
                with self.subTest(kind=kind, fixed=fixed):
                    first, second = (case(name, name in fixed) for name in names)
                    # Swift Testing can start both tests before reporting either result.
                    lines = first[:1] + second + first[1:] if kind == 'swift' else first + second
                    expected = {name: 'FIXED' if name in fixed else 'KNOWN' for name in names}
                    log = complete_log(kind, lines)
                    self.assertEqual(classify(kind, log), expected)
                    if kind == 'mac':
                        self.assertEqual(classify(kind, log.replace('\n\nTesting started', '')), expected)

    def test_incomplete_or_repeated_execution(self):
        for kind, names, case in RUNNERS:
            for fixed in [False, True]:
                first, second = (case(name, fixed) for name in names)
                for problem, tail in [('missing', []), ('no start', second[1:]),
                                      ('interrupted', second[:-1]), ('repeated', second * 2),
                                      ('duplicate finish', second + second[-1:])]:
                    with self.subTest(kind=kind, fixed=fixed, problem=problem):
                        with self.assertRaises(ValueError):
                            classify(kind, complete_log(kind, first + tail))

    def test_result_must_agree_with_diagnostics(self):
        for kind, names, case in RUNNERS:
            for fixed in [False, True]:
                first, second = (case(name, fixed) for name in names)
                second[-1] = case(names[1], not fixed)[-1]
                with self.subTest(kind=kind, fixed=fixed):
                    with self.assertRaises(ValueError):
                        classify(kind, complete_log(kind, first + second))

    def test_different_failures_with_same_total(self):
        for kind, lines, changes in [
            ('mac', mac_case(MAC[0], False) + mac_case(MAC[1], False),
             [('kMark', 'kInsert'), ('RESET_CONTEXT', 'UNDO'), ('row.converted', 'row.prefix')]),
            ('swift', swift_case(SWIFT[0], False) + swift_case(SWIFT[1], False),
             [('!rig.log.contains(.reset)', '!rig.log.contains(.delegate)'),
              ('true at', 'false at'), ('rig.document.mark', 'rig.document.selection')]),
        ]:
            log = complete_log(kind, lines)
            for old, new in changes:
                with self.subTest(kind=kind, changed=old):
                    self.assertIn(old, log)
                    with self.assertRaises(ValueError):
                        classify(kind, log.replace(old, new, 1))

    def test_incomplete_or_inconsistent_summary(self):
        for kind, names, case in RUNNERS:
            for fixed in (False, True):
                lines = case(names[0], fixed) + case(names[1], fixed)
                log = complete_log(kind, lines)
                if kind == 'mac':
                    changes = [("Test Suite 'All tests'", "Test Suite 'Other'"),
                               ('passed at', 'failed at') if fixed else ('failed at', 'passed at'),
                               ('Executed 2 tests', 'Executed 1 test'),
                               ('0 unexpected', '1 unexpected'),
                               ('0 failures' if fixed else '7 failures', '8 failures'),
                               ('** TEST EXECUTE', '** TEST ABORTED')]
                    if fixed:
                        changes.append(('Testing started', "Testing started\nerror: tests exited with '65'"))
                    else:
                        changes.extend([("exited with '65'", "exited with '1'"),
                                        ("error: tests exited with '65'", '')])
                else:
                    changes = [('Test run with 2 tests', 'Test run with 3 tests'),
                               ('in 1 suite', 'in 2 suites'),
                               ('passed after' if fixed else '10 issues', 'failed after' if fixed else '11 issues')]
                for old, new in changes:
                    with self.subTest(kind=kind, fixed=fixed, changed=old):
                        head, match, rest = log.rpartition(old)
                        self.assertTrue(match)
                        with self.assertRaises(ValueError):
                            classify(kind, head + new + rest)
                cutoff = len(lines) + (2 if kind == 'mac' else 1)
                for problem, broken in [('truncated', '\n'.join(log.splitlines()[:cutoff])),
                                        ('late output', log + '\nUnexpected output'),
                                        ('crash', complete_log(kind, lines + ['Segmentation fault: 11'])),
                                        ('duplicate summary', complete_log(kind, log.splitlines()))]:
                    with self.subTest(kind=kind, fixed=fixed, problem=problem):
                        with self.assertRaises(ValueError):
                            classify(kind, broken)

    def test_extra_failure_after_known_errors(self):
        mac = complete_log('mac', mac_case(MAC[0], False) + mac_case(MAC[1], False))
        swift = complete_log('swift', swift_case(SWIFT[0], False) + swift_case(SWIFT[1], False))
        with self.assertRaises(ValueError):
            classify('mac', mac + '\nerror: test process crashed')
        with self.assertRaises(ValueError):
            classify('swift', swift.replace('6 issues', '7 issues'))

    def test_other_test_cannot_be_ignored(self):
        for kind, names, case in RUNNERS:
            lines = case(names[0], False) + case(names[1], False) + case('unexpectedTest', True)
            with self.subTest(kind=kind):
                with self.assertRaises(ValueError):
                    classify(kind, complete_log(kind, lines))

    def test_both_swift_arguments_required_even_after_fix(self):
        for fixed in [False, True]:
            lines = swift_case(SWIFT[0], fixed) + swift_case(SWIFT[1], fixed)
            for replacement in [[], [lines[2]]]:
                with self.subTest(fixed=fixed, replacement=replacement):
                    with self.assertRaises(ValueError):
                        classify('swift', complete_log('swift', lines[:1] + replacement + lines[2:]))


class BazelReportTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.failed = {'finished': {'exitCode': {'name': 'TESTS_FAILED'}}}
        self.success = {'finished': {'exitCode': {'name': 'SUCCESS'}}}

    def report(self, runner, fixed=False, **changes):
        kind, names, case = runner
        label = '//mac:textedit_stress_test' if kind == 'mac' else '//mac/swift_input:textedit_stress_test'
        path = self.root / f'{kind} {fixed}.log'
        path.write_text(complete_log(kind, case(names[0], fixed) + case(names[1], fixed)))
        status = 'PASSED' if fixed else 'FAILED'
        summary = dict(overallStatus=status, totalRunCount=1, attemptCount=1)
        summary[status.lower()] = [{'uri': path.as_uri()}]
        summary.update(changes)
        return {'id': {'testSummary': {'label': label}}, 'testSummary': summary}

    def test_valid_runs(self):
        for fixed in (0, 1, 2):
            events = [self.report(runner, index < fixed) for index, runner in enumerate(RUNNERS)]
            events.append(self.success if fixed == 2 else self.failed)
            with self.subTest(fixed=fixed), contextlib.redirect_stdout(io.StringIO()) as out:
                compare(events, 0 if fixed == 2 else 3)
                self.assertEqual(out.getvalue().count('FIXED #'), 2 * fixed)
                self.assertEqual(out.getvalue().count('KNOWN #'), 4 - 2 * fixed)

    def test_incomplete_or_inconsistent_run(self):
        mac, swift = (self.report(runner) for runner in RUNNERS)
        for problem, events, code in [
            ('missing', [mac, self.failed], 3),
            ('duplicate', [mac, mac, swift, self.failed], 3),
            ('interrupted', [mac, swift], 3),
            ('wrong exit', [mac, swift, self.failed], 0),
            ('wrong finish', [mac, swift, self.success], 3),
        ]:
            with self.subTest(problem=problem), self.assertRaises(ValueError):
                compare(events, code)

    def test_invalid_summary(self):
        swift = self.report(RUNNERS[1])
        for changes in [dict(attemptCount=2), dict(totalRunCount=2), dict(overallStatus='TIMEOUT'),
                        dict(failed=[]), dict(failed=[{'uri': 'https://example.org/test.log'}]),
                        dict(overallStatus='PASSED', passed=swift['testSummary']['failed'])]:
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                compare([self.report(RUNNERS[0]), self.report(RUNNERS[1], **changes), self.failed], 3)


if __name__ == '__main__':
    unittest.main()
