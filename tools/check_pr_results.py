#!/usr/bin/env python3
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Run the two local PR checks. Exit 0 for evidence collected, 1 for
errors, 2 for review only, 4 for a window safety stop. CI is separate.
"""

import argparse
from collections import Counter
import json
from pathlib import Path
import re
import shlex
import subprocess

from titiq_verify.session_matrix import count_of, expand_variants

ROOT = Path(__file__).resolve().parents[1]


def git(*args):
    return subprocess.check_output(['git', *args], cwd=ROOT, text=True).strip()


def revision(base):
    if git('status', '--porcelain', '--untracked-files=normal'):
        raise ValueError('Commit pending changes before running PR checks')
    head = git('rev-parse', 'HEAD')
    target = git('rev-parse', '--verify', '--end-of-options', base + '^{commit}')
    return head, target, git('merge-base', head, target)


def run(command):
    print('INFO running', *command, flush=True)
    lines = []
    with subprocess.Popen(command, cwd=ROOT, stdout=subprocess.PIPE, text=True,
                          errors='replace') as process:
        for line in process.stdout:
            print(line, end='', flush=True)
            lines.append(line.rstrip('\n'))
    return process.returncode, lines


def documentation(lines):
    # Later test harnesses can print sample findings from other stages.
    title = '== Documentation and audit examples'
    if lines.count(title) != 1:
        yield 'ERROR', 'Missing or ambiguous documentation stage'
        return
    summaries = []
    reviews = 0
    for line in lines[lines.index(title) + 1:]:
        if line.startswith('== '):
            break
        if line.startswith('Docs:'):
            summaries.append(line)
        if line.startswith('REVIEW '):
            reviews += 1
    if summaries != [f'Docs: 0 error(s), {reviews} item(s) to review']:
        yield 'ERROR', 'Missing or inconsistent documentation summary'
    elif reviews:
        yield 'REVIEW', summaries[0]


def local(lines, head, merge):
    yield from documentation(lines)
    header = (f'Titiq evaluation  base {merge} ({merge[:10]})  ->  '
              f'candidate {head} ({head[:10]})')
    # The earlier harness tests print sample verdicts, including deliberate failures.
    verdict = 'Combined verdict: no blocking regression'
    report = lines[lines.index(header) + 1:] if lines.count(header) == 1 else []
    if report.count(verdict) != 1:
        yield 'ERROR', 'Missing or unsuccessful comparison for these revisions'
        return
    for line in report[:report.index(verdict)]:
        if re.search(r'Zenz timed out|^Excluded ', line):
            yield 'REVIEW', line.strip()
        elif ' left out in candidate' in line:
            yield 'INFO', line.strip()
    if lines.count('== summary') != 1:
        yield 'ERROR', 'Missing or ambiguous local summary'
        return
    expected = {}
    for line in (ROOT / 'tools/check.zsh').read_text().splitlines():
        if re.match(r'^\s*stage\s+', line):
            _, name, group, *_ = shlex.split(line)
            if name in expected:
                yield 'ERROR', f'Duplicate stage declaration: {name}'
            expected[name] = group
    if 'Conversion quality and C++ checks' not in expected:
        yield 'ERROR', 'Conversion and C++ stage not declared'
    for stage in lines[lines.index('== summary') + 1:]:
        match = re.fullmatch(r'(PASS|SKIP|FAIL) (.+?) (?:\(\d+ of \d+ reviewed\) )?\(([^()]*)\)', stage)
        if not match or match[2] not in expected:
            yield 'ERROR', f'Unexpected or duplicate stage: {stage}'
            continue
        status, name, detail = match.groups()
        group = expected.pop(name)
        if group in ('vm', 'verify'):
            yield ('INFO' if status == 'SKIP' and detail == '--no-' + group else 'ERROR'), stage
        elif status == 'SKIP' and group == 'tests' and detail in ('nothing affected', 'all in the VM stage'):
            yield 'REVIEW', stage
        elif status != 'PASS' or not re.fullmatch(r'\d+s', detail):
            yield 'ERROR', stage
    for name in expected:
        yield 'ERROR', f'Missing stage: {name}'


def verification_folder(lines):
    prefix = 'Results and screenshots: '
    paths = [Path(s[len(prefix):]) for s in lines if s.startswith(prefix)]
    if len(paths) != 1:
        raise ValueError('Missing or ambiguous verification run')
    folder, = paths
    if folder.parent != ROOT / 'tools/titiq_verify/out' or folder.name == 'latest':
        raise ValueError('Expected a run-specific verification folder')
    return folder


def scenario_rows(summary):
    sections = {'== session scenarios (session.json)': 'session',
                '== LiveEditor scenarios (editor.json)': 'editor'}
    auxiliary = {'== LiveEditor scenario mistakes': 'scenario_errors',
                 '== Zenz scorer after interruption': 'zenz_scorer_lifecycle',
                 '== Zenz scorer at rest': 'zenz_scorer_rest'}
    completed = set()
    retries = set()
    counts = Counter()
    rows = {'session': {}, 'editor': {}}
    section = None
    for line in summary:
        if line.startswith('== '):
            section = line
        match = re.match(r'^(PASS|FAIL|KNOWN|FIXED|SKIP) (\S+)', line)
        if match:
            status, name = match.groups()
            counts[status] += 1
            group = sections.get(section)
            if group:
                if name in rows[group]:
                    raise ValueError(f'Duplicate {group} scenario: {name}')
                rows[group][name] = status
                if group == 'editor' and '  (run again alone)' in line:
                    retries.add(name)
            elif (status == 'PASS' and auxiliary.get(section) == name.rstrip(':')
                  and section not in completed):
                completed.add(section)
            else:
                raise ValueError(f'Unexpected or failed verification step: {line}')
    other = counts['KNOWN'] + counts['FIXED'] + counts['SKIP']
    total = f"RESULT PASS: {counts['PASS']} passed, 0 failed, {other} known/fixed/skipped"
    if counts['FAIL'] or [s for s in summary if s.startswith('RESULT ')] != [total]:
        raise ValueError('Failed verification or inconsistent RESULT counts')
    missing = {name for title, name in auxiliary.items() if title not in completed}
    return rows, retries, missing


def planned_keys(steps, until_runs):
    """Match RunSteps in execution order. An until repeat is an upper bound."""
    if not isinstance(until_runs, list):
        raise ValueError('Invalid until records')
    runs = iter(until_runs)

    def count(block):
        total = 0
        for step in block:
            total += len(step.get('type', ''))
            if 'key' in step:
                repeat = count_of(step, 'repeat') if 'repeat' in step else 1
                if 'until' in step:
                    run = next(runs, None)
                    if not isinstance(run, dict) or run.get('shown') != step['until']:
                        raise ValueError('Missing or unmatched until result')
                    presses = run.get('presses')
                    if type(presses) is not int or not 1 <= presses <= repeat:
                        raise ValueError('Invalid until press count')
                    repeat = presses
                total += repeat
            if 'times' in step:
                for _ in range(count_of(step, 'times')):
                    total += count(step['steps'])
        return total

    total = count(steps)
    if list(runs):
        raise ValueError('Extra until results')
    return total


def swift(folder, head):
    summary = (folder / 'summary.txt').read_text().splitlines()
    if [s for s in summary if s.startswith('tree: ')] != ['tree: ' + head]:
        yield 'ERROR', 'Wrong or dirty verification revision'
    if [s for s in summary if s.startswith('LiveEditor input:')] != ['LiveEditor input: swift']:
        yield 'ERROR', 'Swift LiveEditor not confirmed'
    else:
        yield 'INFO', 'LiveEditor input: swift'
    try:
        scenarios, retries, missing = scenario_rows(summary)
    except ValueError as error:
        yield 'ERROR', str(error)
        return
    for name in missing:
        optional = name == 'zenz_scorer_rest' and not (folder / 'zenz_runtime').exists()
        yield 'REVIEW' if optional else 'ERROR', f'Missing verification step: {name}'
    for path in (folder / 'editor').glob('*.first_try'):
        name = path.name[:-len('.first_try')]
        first = path / 'result.json'
        row = json.loads(first.read_text()) if first.is_file() else {}
        if (name not in retries or not isinstance(row, dict) or
                row.get('name') != name or row.get('status') != 'FAIL'):
            yield 'ERROR', f'Missing or inconsistent first attempt: {name}'
        else:
            yield 'REVIEW', f'Retried {name}'
        retries.discard(name)
    for name in retries:
        yield 'ERROR', f'Missing first attempt: {name}'
    for group, rows in scenarios.items():
        source = ROOT / f'tools/titiq_verify/scenarios/{group}.json'
        plan = list(expand_variants(json.loads(source.read_text())))
        names = {case['name']: case for case in plan}
        if len(plan) != len(names) or names.keys() != rows.keys():
            yield 'ERROR', f'{group} summary differs from planned scenario IDs: {set(names) ^ rows.keys()}'
        ran = 0
        for path in (folder / group).glob('*/result.json'):
            name = path.parent.name
            if group == 'editor' and name.endswith('.first_try'):
                continue
            row = json.loads(path.read_text())
            status = rows.pop(name, None)
            if (not status or not isinstance(row, dict) or
                    row.get('name') != name or row.get('status') != status):
                yield 'ERROR', f'Unexpected scenario ID or status: {path}'
                continue
            if row['status'] == 'SKIP':
                continue
            ran += 1
            if group == 'editor' and name in names:
                try:
                    expected = planned_keys(names[name]['steps'], row.get('until_runs', []))
                except ValueError as error:
                    yield 'ERROR', f'{error}: {path}'
                    continue
                if (row.get('input_controller') != 'swift' or
                        any(type(row.get(key)) is not int or row[key] != expected
                            for key in ('swift_keys', 'keys_sent', 'keys_delivered'))):
                    yield 'ERROR', f'Swift input mismatch (expected {expected} keys): {path}'
        for name in rows:
            yield 'ERROR', f'Missing {group} result: {name}'
        if not ran:
            yield 'ERROR', f'No {group} scenarios recorded'
    for line in summary:
        if line.startswith(('KNOWN ', 'FIXED ', 'SKIP ')):
            yield 'REVIEW', line
    omitted = sum('omitted (LiveEditor only)' in s for s in summary)
    if omitted:
        yield 'INFO', f'{omitted} LiveEditor-only checks omitted by Session'


def check(base):
    version = revision(base)
    head, target, merge = version
    short = git('rev-parse', '--short', head)
    print(f'INFO HEAD {head} base {base} {target} merge-base {merge}')
    levels = set()
    for name, command in (
        ('local', ['tools/check.zsh', '--no-vm', '--no-verify', '--base=' + target]),
        ('Swift', ['tools/titiq_verify/verify.zsh', '--jobs=4']),
    ):
        code, lines = run(command)
        print('ERROR' if code else 'INFO', f'{name} exit {code}')
        if code == 4 or 'STOP window safety stop; no further checks will run' in lines:
            return 4
        if revision(base) != version:
            raise ValueError('Revision changed during checks')
        if code:
            levels.add('ERROR')
        if name == 'local':
            evidence = local(lines, head, merge)
        else:
            folder = verification_folder(lines)
            if (folder / 'editor/.safety-stop').exists():
                print('ERROR window safety stop')
                return 4
            evidence = swift(folder, short)
        for level, message in evidence:
            levels.add(level)
            print(level, message)
    return 1 if 'ERROR' in levels else 2 if 'REVIEW' in levels else 0


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--base', default='origin/main')
    try:
        raise SystemExit(check(parser.parse_args().base))
    except (OSError, subprocess.CalledProcessError, ValueError) as error:
        print('ERROR', error)
        raise SystemExit(1)
