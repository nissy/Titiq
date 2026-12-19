# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Runs SwiftLint and fails on any violation the baseline does not list (#315).

  swiftlint_baseline.py check <swiftlint> <baseline> <base> < files   (NUL-separated)
  swiftlint_baseline.py write <swiftlint> <baseline> < files
  swiftlint_baseline.py move <swiftlint> <baseline> <moves.json> < files

The baseline holds the structural violations that #360 fixes. It is
temporary: remove it, this script and its test when it is empty, and add no
more to this script than it has.

SwiftLint's own --baseline compares the whole reason, whose numbers change
with every line added to a long function. Here a violation is matched by its
file, rule and the text of its line. The number in the reason may not rise
and a number that fell must be recorded with write (#361): the baseline only
tightens. A safety check that makes a listed function longer splits it by
responsibility in the same change. Any other rule needs the same reason.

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

check also holds the change to its base, a Git commit (#361), so that what
decides the answer cannot be loosened beside the code:

  the baseline  A key the base lists keeps its number or a lower one. Every
                other key must take the place of one the base lists and this
                one does not, as move gives it: of the same rule, with no
                higher number, in the same file, or in the file Git finds it
                renamed to (a file not yet added too) on the same text
                (file_length, whose text is empty, by the file alone), and
                and, on a new text, only once a line of the old text has gone
                from its file (another of the same text may stay).
                Each key of the base is taken once and the pairs are found
                as a whole, so the order of the keys decides nothing. A base
                with no baseline admits none.
  commands      Every swiftlint: command is one the base has in that file
                (under its old name if renamed): the same command and rules,
                on the same line for this, next and previous. A rule added
                to one, or one reused for another line, is new. A disable or
                enable without this, next or previous is matched without its
                place: none is in the tree, and #360 removes them all.
  configuration A .swiftlint.yml in any case, anywhere, is what it was at the
                base, and one the base has is still there.

A violation that takes the place of a fixed one whose line was rewritten in
the same file cannot be told from a move; #360 removes the baseline. check
runs this script, check.zsh and the CI workflow as the change has them:
loosening those is for review to catch.
"""

import json
import os
import re
import shutil
import subprocess
import tempfile
import sys

# The number each rule reports, as SwiftLint 0.61.0 words it.
NUMBERS = {
    'cyclomatic_complexity': re.compile(r'currently complexity is (\d+)$'),
    'function_parameter_count': re.compile(r'it currently has (\d+)$'),
    'function_body_length': re.compile(r'currently spans (\d+) lines$'),
    'type_body_length': re.compile(r'currently spans (\d+) lines$'),
    'file_length': re.compile(r'currently contains (\d+)$'),
}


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
  """Returns the problems, what to record, and the baseline that records it."""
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
      if new['value'] > old['value']:
        problems.append('%d, above the listed %d: %s' % (new['value'], old['value'], where))
      elif new['value'] < old['value']:
        # What fell is recorded, so that it cannot rise back.
        fixed.append('%d, below the listed %d; record it with write: %s'
                     % (new['value'], old['value'], where))
      kept.append(dict(old, value=min(old['value'], new['value'])))
    elif old['reason'] != new['reason']:
      problems.append('changed: %s' % where)
    else:
      kept.append(old)
  return problems, fixed, kept


def git(*args, env=None, stdin=None):
  result = subprocess.run(['git'] + list(args), input=stdin, capture_output=True, env=env,
                          check=False)
  if result.returncode:
    fail('git %s failed\n%s' % (' '.join(args), result.stderr.decode(errors='replace')))
  return result.stdout


def at_base(base, path):
  """The text of path at the base, or None where the base has no such file."""
  if subprocess.run(['git', 'cat-file', '-e', '%s:%s' % (base, path)],
                    capture_output=True, check=False).returncode:
    return None
  return git('show', '%s:%s' % (base, path)).decode('utf-8')


def renames(base):
  """The files Git finds renamed from the base to the work tree, old to new.

  A file not yet added is seen too: a copy of the index marks it as one to
  add, so a plain mv is a rename here as git add would make it.
  """
  index = git('rev-parse', '--git-path', 'index').decode('utf-8').strip()
  scratch = tempfile.mkdtemp()
  try:
    env = dict(os.environ, GIT_INDEX_FILE=os.path.join(scratch, 'index'))
    if os.path.exists(index):
      shutil.copyfile(index, env['GIT_INDEX_FILE'])
    # Only Swift files hold violations; file names are taken as they are.
    new = [n for n in git('ls-files', '-z', '--others', '--exclude-standard').split(b'\0')
           if n.endswith(b'.swift')]
    if new:
      git('add', '-N', '--pathspec-from-file=-', '--pathspec-file-nul',
          env=dict(env, GIT_LITERAL_PATHSPECS='1'), stdin=b'\0'.join(new) + b'\0')
    fields = git('diff', '-M', '--name-status', '-z', '--diff-filter=R', base, '--', '*.swift',
                 env=env).decode('utf-8')
  finally:
    shutil.rmtree(scratch)
  fields = fields.split('\0')[:-1]
  if len(fields) % 3:
    fail('git diff gave renames in an unknown form')
  return {fields[i + 1]: fields[i + 2] for i in range(0, len(fields), 3)}


def count(text, lines):
  return sum(1 for line in lines.split('\n') if line.strip() == text)


def left_by(old, ref):
  """Whether fewer lines of old's text are in its file now than at ref: one
  of them went, so old's violation may have moved. Another line of the same
  text that stays (a method of the same name in another type) keeps none."""
  try:
    with open(old[0], encoding='utf-8') as source:
      now = source.read()
  except FileNotFoundError:
    now = ''
  return count(old[2], now) < count(old[2], at_base(ref, old[0]) or '')


def same_place(old, new, moved, ref):
  """Whether the key new may be where the base's key old was: of one rule,
  in the same file or the one Git finds it renamed to, on the same text
  there (file_length has none), and, on a new text, with a line of the old
  text gone from its file since ref, so that a fixed violation cannot hand
  its place to a new one beside it."""
  if old[1] != new[1]:
    return False
  if old[0] == new[0]:
    pass
  elif moved.get(old[0]) != new[0] or old[1] != 'file_length' and old[2] != new[2]:
    return False
  # A new text: the old line must be gone, or it is still where it was.
  return old[1] == 'file_length' or old[2] == new[2] or left_by(old, ref)


def no_worse(item, before):
  if 'value' in item:
    return item['value'] <= before['value']
  return item['reason'] == before['reason']


def against(listed, base, moved, ref):
  """Returns how the baseline goes beyond the one at the base."""
  if base is None:
    return ['a baseline the base does not have; during phase 2-C compare with the '
            'integration branch (check.zsh --base=origin/codex/feature-swift-phase2c)'] if listed else []
  problems = []
  for k in sorted(k for k in listed if k in base):
    if not no_worse(listed[k], base[k]):
      problems.append('worse than at the base: %s: %s at `%s`' % k)
  gone = sorted(k for k in base if k not in listed)
  taken = {}

  # Pairs each new key with a gone one whenever some assignment can (Kuhn's
  # augmenting paths), so the order of the keys decides nothing.
  def place(k, seen):
    for old in gone:
      if old in seen or not (same_place(old, k, moved, ref) and no_worse(listed[k], base[old])):
        continue
      seen.add(old)
      if old not in taken or place(taken[old], seen):
        taken[old] = k
        return True
    return False

  for k in sorted(k for k in listed if k not in base):
    if not place(k, set()):
      problems.append('listed, not at the base: %s: %s at `%s`' % k)
  return problems


COMMAND = re.compile(r'swiftlint:(\S*)(.*)')


def commands_in(text):
  """Each swiftlint: command with what it reaches: the command, its rules,
  and the line it names (this, next or previous), each stripped."""
  rows = text.split('\n')
  found = []
  for i, row in enumerate(rows):
    match = COMMAND.search(row)
    if not match:
      continue
    reach = {'this': 0, 'next': 1, 'previous': -1}.get(match.group(1).rpartition(':')[2])
    line = ''
    if reach is not None and 0 <= i + reach < len(rows):
      line = rows[i + reach].strip()
    found.append((match.group(1), ' '.join(match.group(2).split()), line))
  return found


def commands(root, files, base, moved):
  """Returns the swiftlint: commands not at the base, each as it reaches.

  A new command, a rule added to one, or one moved to another line is not
  at the base; one removed is fine.
  """
  problems = []
  before = {new: old for old, new in moved.items()}
  for path in files:
    with open(os.path.join(root, path), encoding='utf-8') as source:
      now = commands_in(source.read())
    if not now:
      continue
    left = commands_in(at_base(base, before.get(path, path)) or '')
    for command in now:
      if command in left:
        left.remove(command)
      else:
        problems.append('a swiftlint: command not at the base: %s: swiftlint:%s %s'
                        % (path, command[0], command[1]))
  return problems


def configurations(base):
  """Returns the SwiftLint configurations that differ from the base's."""
  problems = []
  # SwiftLint finds .swiftlint.yml in any case on a file system that ignores
  # case, as macOS does.
  now = git('ls-files', '-z', '--cached', '--others', '--',
            ':(icase).swiftlint.yml', ':(icase)**/.swiftlint.yml')
  then = git('ls-tree', '-r', '--name-only', '-z', base).decode('utf-8').split('\0')
  paths = set(now.decode('utf-8').split('\0')) | {
      p for p in then if p.split('/')[-1].lower() == '.swiftlint.yml'}
  for path in sorted(p for p in paths if p):
    current = None
    if os.path.exists(path):
      with open(path, encoding='utf-8') as source:
        current = source.read()
    if current != at_base(base, path):
      problems.append('a SwiftLint configuration not as at the base: %s' % path)
  return problems


def read(baseline, text=None):
  try:
    if text is None:
      with open(baseline, encoding='utf-8') as source:
        text = source.read()
    listed = json.loads(text)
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
      if k[1] != 'file_length' and not left_by(k, 'HEAD'):
        fail('still where it was (no line of its text gone since HEAD): %s' % (k,))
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
  if not (len(args) == 3 and args[0] == 'write' or len(args) == 4 and args[0] in ('check', 'move')):
    fail('usage: swiftlint_baseline.py check <swiftlint> <baseline> <base> < files\n'
         '       swiftlint_baseline.py write <swiftlint> <baseline> < files\n'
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
  if command == 'check':
    base, moved = args[3], renames(args[3])
    text = at_base(base, baseline)
    problems += against(listed, None if text is None else read(baseline, text), moved, base)
    problems += commands(root, files, base, moved) + configurations(base)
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
