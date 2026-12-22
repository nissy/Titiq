# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause

"""Compare the four TextEdit counterexamples with their recorded failures."""

from collections import Counter
import json
from pathlib import Path
import re
import sys
from urllib.parse import unquote, urlsplit


CASES = {
    'mac': {'IgnoredInsertWithIdenticalReports': 215, 'IgnoredRestoredInsertWithIdenticalReports': 215},
    'swift': {'ignoredInsertWithIdenticalReports': 215, 'reportStillHiddenAfterSuccessfulMark': 216},
}
TARGETS = {'//mac:textedit_stress_test': 'mac', '//mac/swift_input:textedit_stress_test': 'swift'}


def normalize(line):
    line = re.sub(r'0x[0-9a-fA-F]+', 'ADDR', line)
    line = re.sub(r'goo\.gle/debug(?:str|only|proto)', 'goo.gle/debug', line)
    line = re.sub(r'\.mm:\d+:', '.mm:', line)
    line = re.sub(r'\.swift:\d+:\d+:', '.swift:', line)
    return ' '.join(line.split())


def check_completion(kind, log, count):
    # Bazel also reports FAILED after an aborted runner. Require its own
    # final tally and process terminator, not just two individual results.
    if re.search(r'Fatal error:|Segmentation fault|Abort trap|EXC_BAD_ACCESS|AddressSanitizer', log, re.I):
        raise ValueError(f'{kind}: abnormal termination')
    verdict = 'failed' if count else 'passed'
    if kind == 'swift':
        total = f' with {count} issues' if count else ''
        if log.count('Test run with ') == 1 and re.search(
                rf'Test run with 2 tests in 1 suite {verdict} after [\d.]+ seconds{total}\.\s*\Z', log):
            return
    else:
        tally = re.findall(r"^Test Suite 'All tests' (passed|failed) at [^\n]+\n"
                           r"\s*Executed (\d+) tests, with (\d+) failures \((\d+) unexpected\)", log, re.M)
        end = 'FAILED' if count else 'SUCCEEDED'
        exit_line = "error: tests exited with '65'" if count else ''
        if (tally == [(verdict, '2', str(count), '0')] and log.count('** TEST EXECUTE ') == 1
                and re.search(rf'\*\* TEST EXECUTE {end} \*\*\s*(?:Testing started\s*)?{exit_line}\s*\Z', log)):
            return
    raise ValueError(f'{kind}: missing or inconsistent final test summary')


def classify(kind, log):
    """Require exactly one complete observation per test, including both Swift arguments."""
    expected = Path(__file__).with_name('textedit_stress_expected.txt').read_text().splitlines()
    starts, ends, errors, arguments = [], {}, [], []
    for line in log.splitlines():
        if kind == 'mac':
            if ': error: ' in line:
                errors.append(normalize(line.split(': error: ', 1)[1]))
            elif 'error:' in line and line != "error: tests exited with '65'":
                raise ValueError(line)
            if not line.startswith('Test Case '):
                continue
            match = re.fullmatch(r"Test Case '-\[GTMGoogleTestRunner TextEditInsertionSafety::(\w+)\]' "
                                 r"(started|passed|failed)(?: \([\d.]+ seconds\))?\.", line)
        else:
            if 'recorded an issue' in line:
                errors.append(normalize(line[line.index('Test '):]))
                continue
            if 'Test case passing' in line:
                arguments.append(line[line.index('Test case passing'):])
                continue
            if not re.search(r'\bTest \w+\(', line):
                continue
            match = re.search(r'\bTest (\w+)\((?:restored:)?\)(?: with 2 test cases)? '
                              r'(started|passed|failed)(?: after [\d.]+ seconds(?: with (\d+) issues?)?)?\.$', line)
        if not match or match[1] not in CASES[kind]:
            raise ValueError(line)
        name, event = match[1], match[2]
        if event == 'started':
            starts.append(name)
        elif name not in starts or name in ends:
            raise ValueError(line)
        else:
            ends[name] = event
            if kind == 'swift' and event == 'failed':
                if int(match[3] or 0) != sum(e.startswith(f'Test {name}(') for e in errors):
                    raise ValueError(line)
    if sorted(starts) != sorted(CASES[kind]) or set(ends) != set(starts):
        raise ValueError(f'{kind}: incomplete or repeated tests: {starts}, {ends}')
    if kind == 'swift' and sorted(arguments) != [
        f'Test case passing 1 argument restored → {arg} to ignoredInsertWithIdenticalReports(restored:) started.'
        for arg in ('false', 'true')
    ]:
        raise ValueError(f'Unexpected arguments: {arguments}')
    wanted = Counter()
    for name, result in ends.items():
        if result == 'failed':
            prefix = (f'-[GTMGoogleTestRunner TextEditInsertionSafety::{name}]'
                      if kind == 'mac' else f'Test {name}(')
            rows = [line for line in expected if line.startswith(prefix)]
            if not rows:
                raise ValueError(f'Missing baseline for {name}')
            wanted.update(rows)
    actual = Counter(errors)
    if wanted != actual:
        raise ValueError(f'{kind}: new {actual - wanted}, missing {wanted - actual}')
    check_completion(kind, log, len(errors))
    return {name: 'KNOWN' if result == 'failed' else 'FIXED' for name, result in ends.items()}


def compare(events, code):
    # Use this invocation's test summaries, never a previously linked test.log.
    reports = {}
    finished = []
    for event in events:
        if 'finished' in event:
            finished.append(event['finished']['exitCode']['name'])
        if 'testSummary' not in event:
            continue
        label = event['id']['testSummary']['label']
        summary = event['testSummary']
        status = summary['overallStatus']
        if (label not in TARGETS or label in reports or status not in ('PASSED', 'FAILED')
                or summary['totalRunCount'] != 1 or summary['attemptCount'] != 1):
            raise ValueError(f'Unexpected test summary: {label} {status}')
        output, = summary[status.lower()]
        path = urlsplit(output['uri'])
        if path.scheme != 'file' or path.netloc:
            raise ValueError(f'Expected a local log for {label}')
        log = Path(unquote(path.path)).read_text()
        kind = TARGETS[label]
        results = classify(kind, log)
        if ('KNOWN' in results.values()) != (status == 'FAILED'):
            raise ValueError(f'Inconsistent result for {label}')
        reports[label] = results
    failed = any('KNOWN' in result.values() for result in reports.values())
    if reports.keys() != TARGETS.keys() or (code, finished) != (
            (3, ['TESTS_FAILED']) if failed else (0, ['SUCCESS'])):
        raise ValueError(f'Incomplete run: {list(reports)}, exit {code}, {finished}')
    for label, kind in TARGETS.items():
        for name, issue in CASES[kind].items():
            print(f'{reports[label][name]} #{issue} {kind} {name}')


if __name__ == '__main__':
    try:
        with open(sys.argv[1]) as stream:
            compare(map(json.loads, stream), int(sys.argv[2]))
    except (KeyError, OSError, ValueError) as error:
        sys.exit(f'TextEdit stress comparison failed: {error}')
