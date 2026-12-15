#!/usr/bin/env python3
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Check the public results of --r1-live, independently of its exit code."""
import argparse
import json
from pathlib import Path


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def unique(pairs):
    require(len(pairs) == len(dict(pairs)), 'duplicate JSON field')
    return dict(pairs)


def expect(row, **wanted):
    for key, value in wanted.items():
        require(key in row and json.dumps(row[key]) == json.dumps(value),
                f"{row.get('event','setup')}.{key} expected {value!r}; got {row.get(key)!r}")


def read_data(data):
    require(data and data.endswith(b'\n'), 'empty or interrupted trial')
    meter, *rows = (json.loads(line, object_pairs_hook=unique) for line in data.splitlines())
    expect(meter, event='meter')
    require(type(meter['count']) is int and meter['count'] >= 2, 'getter control absent')
    grouped = {}
    require(len(rows) >= 3, 'missing policy cases')
    rows, policies = rows[:-3], rows[-3:]
    for row in rows:
        if 'case' in row:
            name = row['case']
            require(name not in grouped, 'repeated case')
            grouped[name] = []
        else:
            require(grouped and 'event' in row, 'event missing or outside a case')
        grouped[name].append(row)
    require(list(grouped) == ['normal', 'secure', 'field', 'moved', 'uncertain'], 'case inventory')
    return grouped, policies


def score_group(name, group, scenario):
    setup, typed, *rest = group
    expect(setup, msime=True, live=True, zenz=False, incognito=False, spelling=True,
           learn=True, history=True, empty=True)
    read, ctrl, prefix, first, space1, second, space2 = scenario['steps']
    expected = prefix['check']
    string = expected['committed'] + expected['marked']
    expect(typed, event='typed', reading=read['type'], keys=len(read['type']), text=string,
           mark=[0, len(string)], live=True, no_focus=True, thin=True, inserts=0)
    session = typed['session']
    require(type(session) is str and 0 < int(session) < 2**64, 'missing session')
    extra = {
        'normal': ([], ['Space', 'Space']),
        'secure': (['protected'], []),
        'field': (['activate_B'], []),
        'moved': (['select_prefix'], ['return_to_caret', 'before_space', 'Space', 'Space']),
        'uncertain': (['no_receipt'], ['after_exception', 'new_key']),
    }
    middle, tail = extra[name]
    event_names = ['inserted', *middle, ctrl['key'], *tail]
    require([row['event'] for row in rest] == event_names,
            f"event order: {[row['event'] for row in rest]} vs {event_names}")
    expect(rest[0], text=expected['committed'], caret=[3, 0], mark_length=0, insertions=1)
    partial = rest[1 + len(middle)]
    expect(partial, sent=1, handled=True, consumed=True, ok=True, session=session, inserts=1,
           B='別欄', B_active=name == 'field', B_selection=[1, 0], meter=name == 'secure',
           private_reads=0, **expected)
    if name == 'normal':
        expect(partial, A=string, A_mark=[3, 5], more_marks=1)
    else:
        expect(partial, A=expected['committed'], more_marks=0)
        require(partial['A_mark'][1] == 0, 'unexpected remainder')
    if name == 'secure':
        expect(rest[1], secure=True, meter=True)
    if name == 'field':
        expect(rest[1], active=True)
    if name == 'uncertain':
        # With sent=0 the engine columns are a cached prior response,
        # not a new commit. Inspect the host and transport observations.
        expect(rest[-2], sent=0, handled=False, inserts=1, more_marks=0,
               A=expected['committed'], B='別欄')
        fresh = rest[-1]
        expect(fresh, key_code=ord('i'), sent=1, handled=True, consumed=True,
               ok=True, committed='', inserts=1, more_marks=1, A=expected['committed'] + 'い',
               A_mark=[3, 1], B='別欄', B_active=False)
        require(type(fresh['session']) is str and 0 < int(fresh['session']) < 2**64
                and fresh['session'] != session, 'new Session not observed')
    if name == 'moved':
        expect(rest[1], selection=[0, 1])
        expect(partial, A_selection=[0, 1])
        expect(rest[-4], selection=[3, 0])
        expect(rest[-3], text=string, mark=[3, 5], inserts=1)
    if name in ('normal', 'moved'):
        steps = [(first, space1), (second, space2)]
        for row, (key, check) in zip(rest[-2:], steps, strict=True):
            expect(row, event=key['key'], sent=1, session=session, handled=True, consumed=True,
                   ok=True, committed='', inserts=1, B='別欄', B_active=False, **check['check'])
            mark = row['marked']
            require(type(mark) is str and mark, 'candidate lost')
            expect(row, A=expected['committed'] + mark, A_mark=[3, len(mark.encode('utf-16-le'))//2])


def check_policies(rows, scenario):
    expected = scenario['steps'][2]['check']
    document = expected['committed'] + expected['marked']
    for row, (restrict, release) in zip(rows, [(False, False), (True, False), (True, None)], strict=True):
        session = row['policy']
        require(type(session) is str and 0 < int(session) < 2**64, 'missing policy session')
        expect(row['prefix'], handled=True, sent=1, session=session, declared=restrict, private=restrict,
               committed=expected['committed'], document=document, mark=[3, 5], inserts=1)
        expect(row['final'], handled=True, sent=1, session=session, declared=release, private=restrict,
               committed=expected['marked'], document=document, mark_length=0, inserts=2)
        print('MATCH policy', restrict, '->', release)


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('log', type=Path)
    cli.add_argument('scenarios', type=Path)
    args = cli.parse_args()
    scenario, = [item for item in json.loads(args.scenarios.read_bytes(), object_pairs_hook=unique)
                 if item['name'] == 'live_commit_first_segment_then_space']
    require(scenario['config']['keymap'] == 'MSIME', 'scenario changed')
    groups, policies = read_data(args.log.read_bytes())
    for name, group in groups.items():
        score_group(name, group, scenario)
        print('MATCH', name)
    check_policies(policies, scenario)


if __name__ == '__main__':
    main()
