# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Measure explicit candidate learning. Run with verify.zsh --learning-only."""
import csv
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import NamedTuple

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / 'titiq_verify'))
import session_matrix as session  # noqa: E402


class Choice(NamedTuple):
  context: str
  word: str


def pairs(path):
  result = {}
  with path.open(encoding='utf-8') as source:
    rows = csv.reader(source, delimiter='\t')
    if next(rows, []) != ['romaji', 'context_a', 'word_a', 'context_b', 'word_b']:
      raise ValueError('expected a learning table')
    for reading, left, first, right, second in rows:
      if (not re.fullmatch('[a-z]+', reading) or reading in result or
          left == right or first == second or
          not all(s.strip() for s in (left, first, right, second))):
        raise ValueError(f'invalid or duplicate learning pair: {reading}')
      result[reading] = Choice(left, first), Choice(right, second)
  if not result:
    raise ValueError('empty learning table')
  return result


def commands(live, ai, reading, history, test, *, show_list=False, configure=True):
  config = {**session.DEFAULTS, 'live_conversion': live, 'zenz': ai, 'suggest': True}
  lines = session.config_lines(config) + ['SEND_KEY\tON'] if configure else []
  for index, choice in enumerate(history if test is None else (*history, test)):
    lines += ['SET_PRECEDING_TEXT\t' + choice.context, 'SEND_KEYS\t' + reading]
    if not live:
      lines.append('SEND_KEY\tSpace')
    if ai:
      lines.append('WAIT_ZENZ\t15')
    lines.append('SHOW_OUTPUT')
    if index < len(history) or show_list:
      if live:
        lines.append('SEND_KEY\tSpace')
      if index == len(history):
        lines.append('SHOW_OUTPUT')
        break
      lines += ['SELECT_CANDIDATE_BY_VALUE\t' + choice.word, 'SHOW_OUTPUT']
    lines += ['SEND_KEY\tEnter', 'SHOW_OUTPUT']
    if index < len(history):
      lines += ['RESET_CONTEXT', 'SEND_KEY\tON']
  return lines


def training(outputs, ai, history):
  if len(outputs) - 3 * len(history) not in (0, 2):
    raise ValueError('incomplete training or probe')
  for i, initial in enumerate(outputs[::3]):
    if ai:
      ok, _, reason = session.judge('zenz_settled', True, initial)
      if not ok:
        raise ValueError(f'unsettled correction: {reason}')
    if i < len(history):
      choice = history[i]
      if (outputs[3 * i + 1]['marked'] != choice.word or
          outputs[3 * i + 2]['committed'] != choice.word):
        raise ValueError(f'could not select and commit {choice.word}')
  return tuple(output['marked'] for output in outputs[::3])


def observed(outputs, ai, history):
  if len(outputs) != 3 * len(history) + 2:
    raise ValueError('missing conversion probe')
  displays = training(outputs, ai, history)
  initial = outputs[-2]
  result = outputs[-1]['committed']
  if not result or result != initial['marked']:
    raise ValueError(f'displayed {initial["marked"]!r}, committed {result!r}')
  return displays


def run_session(binary, profile, lines, *, full_list=False, retain=False):
  tsv = profile / 'input.tsv'
  tsv.write_text('\n'.join(lines) + '\n', encoding='utf-8')
  args = [binary, '--test', '--dictionary=oss', f'--profile={profile}', f'--input={tsv}']
  if retain:
    args.append('--retain_test_history')
  result = subprocess.run(args, capture_output=True, timeout=90,
                          env={**os.environ, 'TITIQ_VERIFY_ZENZ_SLOT': '0'})
  return session.parse_outputs(result, lines.count('SHOW_OUTPUT'), full_list=full_list)


def trial(binary, live, ai, reading, history, test):
  lines = commands(live, ai, reading, history, test)
  try:
    with tempfile.TemporaryDirectory(prefix='titiq-learning-') as profile:
      outputs = run_session(binary, Path(profile), lines)
    return observed(outputs, ai, history)
  except ValueError as error:
    raise ValueError(f'{live=} {ai=} {reading=} {history=} {test=}: {error}') from error


class Result(NamedTuple):
  live: bool
  ai: bool
  reading: str
  first: Choice
  second: Choice
  before_first: str
  before_second: str
  same: str
  other: str
  both_first: str
  both_second: str


def measure(binary, live, ai, cases):
  for reading, (a, b) in cases.items():
    # A probe also commits. Never reuse its profile for the other context.
    def run(history, test, expected=()):
      *before, result = trial(binary, live, ai, reading, history, test)
      if tuple(before) != expected:
        raise ValueError(f'inconsistent display for {reading} {history}: {before} vs {expected}')
      return result

    baseline = {choice: run((), choice) for choice in (a, b)}
    for x, y in ((a, b), (b, a)):
      same = run((x,), x, (baseline[x],))
      other = run((x,), y, (baseline[x],))
      before_both = (baseline[x], other)
      yield Result(live, ai, reading, x, y, baseline[x], baseline[y], same, other,
                   run((x, y), x, before_both), run((x, y), y, before_both))


def counts(rows):
  def score(subset, correct):
    return f'{sum(correct(r) for r in subset)}/{len(subset)}' if subset else '—'

  missed = [r for r in rows if r.before_first != r.first.word]
  protected = [r for r in missed if r.before_second == r.second.word]
  return {
      '履歴なし': score(rows, lambda r: r.before_first == r.first.word),
      '同じ文脈': score(rows, lambda r: r.same == r.first.word),
      '別の文脈': score(rows, lambda r: r.other == r.second.word),
      '選び直して改善': score(missed, lambda r: r.same == r.first.word),
      '別の文脈で正解を維持': score(protected, lambda r: r.other == r.second.word),
      '両方選んで使い分け': score(rows, lambda r: (r.both_first, r.both_second) ==
                              (r.first.word, r.second.word)),
  }


def main(binary, runtime, out):
  cases = pairs(HERE / 'learning.tsv')
  results = []
  scorers = session.start_scorers(runtime, 1, out)
  try:
    for live in (False, True):
      for ai in (False, True):
        rows = list(measure(binary, live, ai, cases))
        results.extend(rows)
        print(f'ライブ={int(live)} AI={int(ai)}  ' +
              '  '.join(f'{key} {value}' for key, value in counts(rows).items()), flush=True)
  finally:
    session.stop_scorers(scorers)
  with (out / 'learning.csv').open('w', encoding='utf-8-sig', newline='') as report:
    writer = csv.writer(report)
    writer.writerow(['ライブ', 'AI', 'ローマ字', '前文A', '正解A', '前文B', '正解B',
                     '履歴なしA', '履歴なしB', 'A選択後のA', 'A選択後のB',
                     'A→B選択後のA', 'A→B選択後のB'])
    for row in results:
      writer.writerow([*row[:3], *row.first, *row.second, *row[5:]])
  print(f'測定完了 {len(results)}件  {out / "learning.csv"}')


if __name__ == '__main__':
  main(*map(Path, sys.argv[1:]))
