# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Compare per-choice outcomes, including the cases hidden by aggregate gains."""
from collections import Counter
import itertools
import json
from pathlib import Path
import subprocess
import sys
from typing import NamedTuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
import learning
import ranking
import retention
sys.path.insert(0, str(learning.HERE.parent / "zenz_runtime"))
import runtime_lock

FLAGS = (False, True)
CHOICES = ('baseline', 'same', 'other', 'both-first', 'both-last')
# #427. These are separate from the stable homophone benchmark.
MANUAL = {'kikai': learning.Choice('新しい', '機会'),
          'sentaku': learning.Choice('日々の', '選択')}


class Key(NamedTuple):
  live: bool
  ai: bool
  reading: str
  context: str
  expected: str
  suite: str
  stage: str


def observations(binary, cases, live, ai):
  for row in learning.measure(binary, live, ai, cases):
    # Each baseline is also observed as before_second in the reverse order.
    for stage, choice, value in zip(
        CHOICES, (row.first, row.first, row.second, row.first, row.second),
        (row.before_first, row.same, row.other, row.both_first, row.both_second)):
      yield Key(live, ai, row.reading, *choice, 'choice', stage), value
  for reading, choice in MANUAL.items():
    before, after = learning.trial(binary, live, ai, reading, (choice,), choice)
    yield Key(live, ai, reading, *choice, 'manual', 'baseline'), before
    yield Key(live, ai, reading, *choice, 'manual', 'same'), after
  for suite, runner in [('rank', ranking), ('retention', retention)]:
    for reading, choice, stage, result in runner.measure(binary, live, ai, cases):
      yield Key(live, ai, reading, *choice, suite, stage), result


def plan(cases):
  for live, ai in itertools.product(FLAGS, repeat=2):
    for reading, pair in cases.items():
      for choice in pair:
        for suite, stages in [('choice', CHOICES), ('rank', ranking.STAGES),
                              ('retention', retention.STAGES)]:
          for stage in stages:
            yield Key(live, ai, reading, *choice, suite, stage)
    for reading, choice in MANUAL.items():
      for stage in ('baseline', 'same'):
        yield Key(live, ai, reading, *choice, 'manual', stage)


def checked(rows, cases):
  results = {}
  for fields, value in rows:
    key = Key(*fields)
    if type(key.live) is not bool or type(key.ai) is not bool or key in results:
      raise ValueError(f'invalid or duplicate key: {key}')
    if key.suite == 'rank':
      if value is not None and (type(value) is not int or value < 1):
        raise ValueError(f'invalid rank: {key}')
    elif not isinstance(value, str) or not value:
      raise ValueError(f'empty result: {key}')
    results[key] = value
  if results.keys() != set(plan(cases)):
    raise ValueError('incomplete or unexpected quality results')
  return results


def measure(binary, runtime, out, cases):
  rows = []
  scorers = learning.session.start_scorers(runtime, 1, out)
  try:
    for live, ai in itertools.product(FLAGS, repeat=2):
      print(f'Learning, rank and retention: {live=} {ai=}', flush=True)
      rows.extend(observations(binary, cases, live, ai))
  finally:
    learning.session.stop_scorers(scorers)
  checked(rows, cases)
  (out / 'quality.json').write_text(json.dumps(rows, ensure_ascii=False, indent=1))


def change(key, old, new):
  if key.suite == 'rank':
    if old == new:
      return 'same'
    if new is None:
      return 'missing'
    return 'improved' if old is None or new < old else 'lower'
  if old == new:
    return 'same'
  if old == key.expected:
    return 'lost'
  return 'improved' if new == key.expected else 'different miss'


def ai_counts(results, live):
  counts = Counter()
  for key, on in results.items():
    if key.live == live and key.ai and key.stage == 'same' and key.suite in ('choice', 'manual'):
      off = results[key._replace(ai=False)]
      counts[change(key, off, on)] += 1
      if off == key.expected and on != key.expected:
        print(f'  AI off -> on: {key.context} {key.reading} {off} -> {on}')
  return counts


def compare(base, candidate):
  review = False
  for live in FLAGS:
    for name, results in [('base', base), ('candidate', candidate)]:
      print(f'{name} live={live}, next conversion after explicit choice')
      counts = ai_counts(results, live)
      print(f'  AI off -> on: {counts["improved"]} improved, {counts["lost"]} lost'
            f' / {sum(counts.values())}')
    for ai in FLAGS:
      groups = {}
      for key, old in base.items():
        if (key.live, key.ai) != (live, ai):
          continue
        new = candidate[key]
        kind = change(key, old, new)
        stat = groups.setdefault((key.suite, key.stage), Counter())
        stat[kind] += 1
        if key.suite == 'rank':
          for name, value in (('base', old), ('candidate', new)):
            stat[name + ' first'] += value == 1
            stat[name + ' top 3'] += value is not None and value <= 3
            stat[name + ' absent'] += value is None
        else:
          stat['base correct'] += old == key.expected
          stat['candidate correct'] += new == key.expected
        if kind != 'same':
          print(f'  {kind}: {key} {old} -> {new}')
          review |= kind in ('missing', 'lower', 'lost')
      print(f'live={live} ai={ai}')
      for group, stat in groups.items():
        print(' ', *group, dict(stat))
  print('REVIEW' if review else 'No learning or rank regression detected')
  return int(review)


def require_cases(cases, tables):
  for table in tables:
    if not learning.pairs(table).items() <= cases.items():
      raise ValueError('an existing learning pair was removed or changed')


def check_model(runtime):
  model = runtime_lock.read_lock(runtime_lock.ROOT)['model']
  actual = runtime_lock.sha256_file(runtime / 'models' / model['file'])
  if actual != model['sha256'].upper():
    raise ValueError('incorrect AI model')


def main(command, *paths):
  if command == 'check-model':
    check_model(*paths)
    return 0
  cases = learning.pairs(learning.HERE / 'learning.tsv')
  if command == 'check-tables':
    require_cases(cases, paths)
    return 0
  if command == 'measure':
    measure(*paths, cases)
    return 0
  if command == 'compare':
    return compare(*(checked(json.loads((p / 'quality.json').read_text()), cases) for p in paths))
  raise ValueError('expected check-model, check-tables, measure or compare')


if __name__ == '__main__':
  try:
    sys.exit(main(sys.argv[1], *map(Path, sys.argv[2:])))
  except (OSError, TypeError, ValueError, subprocess.SubprocessError) as error:
    print(error, file=sys.stderr)
    sys.exit(2)
