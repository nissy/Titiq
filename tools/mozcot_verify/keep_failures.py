#!/usr/bin/env python3
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Keeps the records of a verify.zsh run's failed and skipped cases apart.

verify.zsh keeps only its last few runs, so the records of a rare failure
(the Zenz trace, the scorer's log, the screenshots) would soon be gone. After
each run this copies the cases worth looking at into <to>/<run>/ and keeps
the newest of those folders, within a count and a size:

  keep_failures.py --run=<out/time> --to=<out/failures> [--keep=20]
                   [--max_mb=1024]

A case is kept when it failed, when its process left no result (a crash), when
it was skipped for any reason but a missing Zenz runtime (that skip is a known
setup, not an incident), and when its first try failed side by side and was
run again (<name>.first_try). The Zenz scorer at rest is kept when it failed.
Passed, known and fixed cases are not copied.

Prints the folder it made, or nothing when no case was kept. A run's folder is
never removed in the run that made it, even when it alone is over the size.
"""
import argparse
import json
import re
import shutil
import sys
from pathlib import Path

KINDS = ('session', 'editor')
# A skip that only says the runtime assets were not staged.
SETUP_SKIP = 'no Zenz runtime given'
RUN_NAME = re.compile(r'^\d+-\d+$')


def why_kept(case):
  """Returns why the case folder is worth keeping, or None."""
  if case.name.endswith('.first_try'):
    return 'failed side by side, then run again alone'
  try:
    result = json.loads((case / 'result.json').read_text())
  except (OSError, ValueError):
    return 'no result (the process crashed or was stopped)'
  status, reason = result.get('status', ''), result.get('reason', '')
  if status == 'FAIL':
    return 'FAIL' + (f': {reason}' if reason else '')
  if status == 'SKIP' and not reason.startswith(SETUP_SKIP):
    return f'SKIP: {reason}'
  return None


def cases_to_keep(run):
  """(kind, case folder, why) for every case of the run worth keeping."""
  found = []
  for kind in KINDS:
    folder = run / kind
    if not folder.is_dir():
      continue
    for case in sorted(p for p in folder.iterdir() if p.is_dir()):
      why = why_kept(case)
      if why:
        found.append((kind, case, why))
  return found


def rest_scorer_failed(run):
  try:
    summary = (run / 'summary.txt').read_text()
  except OSError:
    return False
  return any(line.startswith('FAIL zenz_scorer_rest') for line in summary.splitlines())


def size_of(folder):
  return sum(p.stat().st_size for p in folder.rglob('*') if p.is_file() and not p.is_symlink())


def prune(to, keep, max_bytes, newest):
  """Removes the oldest kept runs beyond `keep` folders or `max_bytes`."""
  runs = sorted((p for p in to.iterdir() if p.is_dir() and RUN_NAME.match(p.name)),
                key=lambda p: p.name, reverse=True)
  removed = []
  for old in runs[keep:]:
    if old != newest:
      shutil.rmtree(old)
      removed.append(old)
  runs = [p for p in runs if p.exists()]
  total = sum(size_of(p) for p in runs)
  while total > max_bytes and len(runs) > 1 and runs[-1] != newest:
    old = runs.pop()
    total -= size_of(old)
    shutil.rmtree(old)
    removed.append(old)
  return removed


def keep_failures(run, to, keep=20, max_bytes=1024 << 20):
  """Copies the run's cases worth keeping; returns the new folder or None."""
  run, to = Path(run), Path(to)
  cases = cases_to_keep(run)
  rest = rest_scorer_failed(run)
  if not cases and not rest:
    return None
  dest = to / run.name
  dest.mkdir(parents=True)
  notes = []
  for kind, case, why in cases:
    shutil.copytree(case, dest / kind / case.name, symlinks=True)
    notes.append(f'{kind}/{case.name}\t{why}')
  # A session case's scorer served every case of its slot.
  if any(kind == 'session' for kind, _, _ in cases):
    for log in sorted((run / 'session').glob('scorer-*.log')):
      shutil.copy2(log, dest / 'session' / log.name)
  if rest and (run / 'scorer_rest.log').exists():
    shutil.copy2(run / 'scorer_rest.log', dest / 'scorer_rest.log')
    notes.append('scorer_rest.log\tFAIL zenz_scorer_rest')
  if (run / 'summary.txt').exists():
    shutil.copy2(run / 'summary.txt', dest / 'summary.txt')
  (dest / 'kept.txt').write_text('\n'.join(notes) + '\n')
  prune(to, keep, max_bytes, dest)
  return dest


def main():
  ap = argparse.ArgumentParser()
  ap.add_argument('--run', required=True)
  ap.add_argument('--to', required=True)
  ap.add_argument('--keep', type=int, default=20)
  ap.add_argument('--max_mb', type=int, default=1024)
  args = ap.parse_args()
  if args.keep < 1 or args.max_mb < 1:
    sys.exit('--keep and --max_mb must be at least 1')
  dest = keep_failures(args.run, args.to, args.keep, args.max_mb << 20)
  if dest:
    print(dest)


if __name__ == '__main__':
  main()
