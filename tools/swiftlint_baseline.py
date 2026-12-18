# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Runs SwiftLint and fails on any violation the baseline does not list (#315).

  swiftlint_baseline.py check <swiftlint> <baseline> < files   (NUL-separated)
  swiftlint_baseline.py write <swiftlint> <baseline> < files
  swiftlint_baseline.py move <swiftlint> <baseline> <moves.json> < files

The baseline holds the structural violations that #316 and #317 fix. It is
temporary: remove it, this script and its test when it is empty, and add no
more to this script than it has.

SwiftLint's own --baseline compares the whole reason, whose numbers change
with every line added to a long function. Here a violation is matched by its
file, rule and the text of its line, and the number in the reason is judged
by rule:

  complexity and parameter count  may not rise
  function, type and file length  may grow by a fifth, rounded up: safety
                                  checks add lines, a growing type must split
  any other rule                  only the same reason

file_length is matched by file and rule only: its line is the last one. A key
holds one violation at most, or a fixed one and a new one would look the
same. A listed violation that is gone fails too, so that the baseline only
shrinks. Anything not understood fails: SwiftLint's exit, its JSON, a reason
in a form not known for 0.61.0.

write and move never add a violation. write drops what was fixed and records
the numbers that fell. move gives listed violations the key they have after a
rename or a move to another file, for every rule at once:

  [{"from": ["Old.swift", "func f() {"], "to": ["New.swift", "func f(x: Int) {"]}]

then does what write does: a rule fixed on the way is dropped. Both leave the
baseline as it is when anything else is wrong. write makes a whole new
baseline only when there is none. move cannot tell a rename from a new
function taking the place of a removed one: use it only for renames and
moves, and review the keys its diff changes.
"""

import json
import math
import os
import re
import subprocess
import sys

# The number each rule reports, as SwiftLint 0.61.0 words it.
NUMBERS = {
    'cyclomatic_complexity': re.compile(r'currently complexity is (\d+)$'),
    'function_parameter_count': re.compile(r'it currently has (\d+)$'),
    'function_body_length': re.compile(r'currently spans (\d+) lines$'),
    'type_body_length': re.compile(r'currently spans (\d+) lines$'),
    'file_length': re.compile(r'currently contains (\d+)$'),
}
GROWTH = {
    'cyclomatic_complexity': 1.0,
    'function_parameter_count': 1.0,
    'function_body_length': 1.2,
    'type_body_length': 1.2,
    'file_length': 1.2,
}
assert set(GROWTH) == set(NUMBERS)


def fail(message):
  print('swiftlint baseline: ' + message, file=sys.stderr)
  sys.exit(1)


def lint(swiftlint, root, files):
  # No cache: a file rewritten within a second can get an old answer.
  result = subprocess.run(
      [swiftlint, 'lint', '--strict', '--quiet', '--no-cache', '--reporter', 'json', '--'] + files,
      cwd=root, capture_output=True, text=True, check=False)
  # 0: none; 2: violations. Anything else is SwiftLint failing.
  if result.returncode not in (0, 2):
    fail('swiftlint exited %d\n%s' % (result.returncode, result.stderr))
  try:
    found = json.loads(result.stdout)
  except ValueError:
    fail('swiftlint printed no JSON')
  if not isinstance(found, list) or (result.returncode == 2) != bool(found):
    fail('swiftlint gave an unknown answer')
  return found


def entry(root, violation):
  try:
    path, line, rule, reason = (violation['file'], violation['line'],
                                violation['rule_id'], violation['reason'])
  except (KeyError, TypeError):
    fail('a violation in an unknown form: %r' % (violation,))
  relative = os.path.relpath(os.path.realpath(path), os.path.realpath(root))
  if relative.startswith('..'):
    fail('a violation outside the repository: %s' % path)
  text = ''
  if rule != 'file_length':
    with open(os.path.join(root, relative), encoding='utf-8') as source:
      lines = source.read().split('\n')
    if not isinstance(line, int) or not 1 <= line <= len(lines):
      fail('%s: no line %r' % (relative, line))
    text = lines[line - 1].strip()
  item = {'file': relative, 'rule': rule, 'text': text}
  if rule in NUMBERS:
    match = NUMBERS[rule].search(reason)
    if not match:
      fail('%s: %s reason in an unknown form: %s' % (relative, rule, reason))
    item['value'] = int(match.group(1))
  else:
    item['reason'] = reason
  return item


def key(item):
  return (item['file'], item['rule'], item['text'])


def by_key(items):
  found = {}
  for item in items:
    if key(item) in found:
      fail('two violations of one key, which cannot tell a fixed one from a '
           'new one; make their lines differ: %s' % (key(item),))
    found[key(item)] = item
  return found


def compare(listed, current):
  """Returns the problems, what was fixed, and the baseline without it."""
  problems, fixed, kept = [], [], []
  for k in sorted(set(listed) | set(current)):
    old, new = listed.get(k), current.get(k)
    path, rule, text = k
    where = '%s: %s%s' % (path, rule, ' at `%s`' % text if text else '')
    if old is None:
      problems.append('new violation: %s' % where)
    elif new is None:
      fixed.append('fixed; remove it from the baseline: %s' % where)
    elif rule in NUMBERS:
      limit = math.ceil(old['value'] * GROWTH[rule])
      if new['value'] > limit:
        problems.append('%d, above %d (listed %d): %s' % (new['value'], limit, old['value'], where))
      # What fell is recorded, so that it cannot rise back.
      kept.append(dict(old, value=min(old['value'], new['value'])))
    elif old['reason'] != new['reason']:
      problems.append('changed: %s' % where)
    else:
      kept.append(old)
  return problems, fixed, kept


def read(baseline):
  try:
    with open(baseline, encoding='utf-8') as source:
      listed = json.load(source)
    if not isinstance(listed, list):
      raise ValueError('not a list')
    for item in listed:
      if os.path.isabs(item['file']) or set(item) not in (
          {'file', 'rule', 'text', 'value'}, {'file', 'rule', 'text', 'reason'}):
        raise ValueError(item)
  except (OSError, ValueError, TypeError, KeyError) as error:
    fail('cannot read %s: %s' % (baseline, error))
  return by_key(listed)


def move(listed, current, moves):
  """Gives the listed violations their new keys; refuses anything else."""
  try:
    pairs = [(tuple(m['from']), tuple(m['to'])) for m in moves]
    if not pairs or any(len(a) != 2 or len(b) != 2 or a == b for a, b in pairs):
      raise ValueError(moves)
  except (KeyError, TypeError, ValueError):
    fail('moves must be a list of {"from": [file, text], "to": [file, text]}')
  moved = dict(listed)
  for source, target in pairs:
    carried = False
    found = [k for k in listed if (k[0], k[2]) == source]
    if not found:
      fail('nothing listed at %s' % (source,))
    for k in found:
      if k not in moved:
        fail('moved twice: %s' % (k,))
      new = (target[0], k[1], target[1])
      if new in moved:
        fail('already listed: %s' % (new,))
      if k in current:
        fail('still a violation where it was: %s' % (k,))
      item = moved.pop(k)
      if new in current:
        moved[new] = dict(item, file=new[0], text=new[2])
        carried = True
    if not carried:
      fail('no such violation where it goes: %s' % (target,))
  return moved


def save(baseline, items):
  by_key(items)
  items = sorted(items, key=key)
  with open(baseline, 'w', encoding='utf-8') as out:
    json.dump(items, out, ensure_ascii=False, indent=1)
    out.write('\n')


def main():
  args = sys.argv[1:]
  if not (len(args) == 3 and args[0] in ('check', 'write') or len(args) == 4 and args[0] == 'move'):
    fail('usage: swiftlint_baseline.py check|write <swiftlint> <baseline> < files\n'
         '       swiftlint_baseline.py move <swiftlint> <baseline> <moves.json> < files')
  command, swiftlint, baseline = args[:3]
  root = os.getcwd()
  files = [f for f in sys.stdin.read().split('\0') if f]
  if not files:
    fail('no files')
  found = [entry(root, v) for v in lint(swiftlint, root, files)]
  if command == 'write' and not os.path.exists(baseline):
    save(baseline, found)
    return
  current = by_key(found)
  listed = read(baseline)
  if command == 'move':
    try:
      with open(args[3], encoding='utf-8') as source:
        moves = json.load(source)
    except (OSError, ValueError) as error:
      fail('cannot read %s: %s' % (args[3], error))
    listed = move(listed, current, moves)
  problems, fixed, kept = compare(listed, current)
  for problem in problems + (fixed if command == 'check' else []):
    print(problem, file=sys.stderr)
  if problems:
    fail('failed' if command == 'check' else 'the baseline is left as it is')
  if command != 'check':
    save(baseline, kept)
  elif fixed:
    sys.exit(1)


if __name__ == '__main__':
  main()
