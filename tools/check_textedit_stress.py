# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause

"""Compare the two TextEdit counterexamples with their recorded failures."""

from collections import Counter
import json
from pathlib import Path
import re
import sys
from urllib.parse import unquote, urlsplit


CASES = {'ignoredInsertWithIdenticalReports': 215, 'reportStillHiddenAfterSuccessfulMark': 216}
TARGET = '//mac/swift_input:textedit_stress_test'


def normalize(line):
    line = re.sub(r'\.swift:\d+:\d+:', '.swift:', line)
    return ' '.join(line.split())


def check_completion(log, count):
    # Bazel also reports FAILED after an aborted runner. Require its own
    # final tally and process terminator, not just two individual results.
    if re.search(r'Fatal error:|Segmentation fault|Abort trap|EXC_BAD_ACCESS|AddressSanitizer', log, re.I):
        raise ValueError('abnormal termination')
    verdict = 'failed' if count else 'passed'
    total = f' with {count} issues' if count else ''
    if log.count('Test run with ') != 1 or not re.search(
            rf'Test run with 2 tests in 1 suite {verdict} after [\d.]+ seconds{total}\.\s*\Z', log):
        raise ValueError('missing or inconsistent final test summary')


def classify(log):
    """Require exactly one complete observation per test, including both arguments."""
    expected = Path(__file__).with_name('textedit_stress_expected.txt').read_text().splitlines()
    starts, ends, errors, arguments = [], {}, [], []
    for line in log.splitlines():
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
        if not match or match[1] not in CASES:
            raise ValueError(line)
        name, event = match[1], match[2]
        if event == 'started':
            starts.append(name)
        elif name not in starts or name in ends:
            raise ValueError(line)
        else:
            ends[name] = event
            if event == 'failed' and int(match[3] or 0) != sum(
                    e.startswith(f'Test {name}(') for e in errors):
                raise ValueError(line)
    if sorted(starts) != sorted(CASES) or set(ends) != set(starts):
        raise ValueError(f'incomplete or repeated tests: {starts}, {ends}')
    if sorted(arguments) != [
        f'Test case passing 1 argument restored → {arg} to ignoredInsertWithIdenticalReports(restored:) started.'
        for arg in ('false', 'true')
    ]:
        raise ValueError(f'Unexpected arguments: {arguments}')
    wanted = Counter()
    for name, result in ends.items():
        if result == 'failed':
            rows = [line for line in expected if line.startswith(f'Test {name}(')]
            if not rows:
                raise ValueError(f'Missing baseline for {name}')
            wanted.update(rows)
    actual = Counter(errors)
    if wanted != actual:
        raise ValueError(f'new {actual - wanted}, missing {wanted - actual}')
    check_completion(log, len(errors))
    return {name: 'KNOWN' if result == 'failed' else 'FIXED' for name, result in ends.items()}


def compare(events, code):
    # Use this invocation's test summary, never a previously linked test.log.
    results = None
    finished = []
    for event in events:
        if 'finished' in event:
            finished.append(event['finished']['exitCode']['name'])
        if 'testSummary' not in event:
            continue
        label = event['id']['testSummary']['label']
        summary = event['testSummary']
        status = summary['overallStatus']
        if (label != TARGET or results or status not in ('PASSED', 'FAILED')
                or summary['totalRunCount'] != 1 or summary['attemptCount'] != 1):
            raise ValueError(f'Unexpected test summary: {label} {status}')
        output, = summary[status.lower()]
        path = urlsplit(output['uri'])
        if path.scheme != 'file' or path.netloc:
            raise ValueError(f'Expected a local log for {label}')
        results = classify(Path(unquote(path.path)).read_text())
        if ('KNOWN' in results.values()) != (status == 'FAILED'):
            raise ValueError(f'Inconsistent result for {label}')
    if not results or (code, finished) != (
            (3, ['TESTS_FAILED']) if 'KNOWN' in results.values() else (0, ['SUCCESS'])):
        raise ValueError(f'Incomplete run: {results}, exit {code}, {finished}')
    for name, issue in CASES.items():
        print(f'{results[name]} #{issue} {name}')


if __name__ == '__main__':
    try:
        with open(sys.argv[1]) as stream:
            compare(map(json.loads, stream), int(sys.argv[2]))
    except (KeyError, OSError, ValueError) as error:
        sys.exit(f'TextEdit stress comparison failed: {error}')
