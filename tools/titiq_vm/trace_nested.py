# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Counts the IMK calls and runs that began inside an older run of a trace.

Usage: python3 -I trace_nested.py <trace.log>...

A line reads: count, first serial, document, "arrived" (an IMK call) or "ran"
(an event that Core took), its name, the event of the older run, the step that
run waited for, the call into the application open then, and "issued" once the
write had been issued. A trace stops under protection, so no line is no proof
that nothing nested.
"""

import sys

# The events that start a run; the others answer a step.
STARTS = frozenset(
    'activate deactivate key modifier mode submit reedit click cursor'
    ' registerWord toolResult candidate correctionDue'.split())
ENDS = frozenset(['finish', 'idle', 'openEmptyWordRegister'])


def nested(lines):
  """Returns the runs, {what nested: (count, first serial)} and runs left."""
  runs, found, stack, document, host = 0, {}, [], '-', '-'

  def note(how, name, serial):
    event, waits, issued = stack[-1]
    key = (document, how, name, event, waits, host, issued)
    count, first = found.get(key, (0, serial))
    found[key] = (count + 1, first)

  for line in lines:
    words = line.split()
    if len(words) < 3:
      continue
    serial, word = words[1], words[2]
    if words[:2] == ['0', '0']:
      if word == 'doc':
        document = words[3]
    elif word.startswith('imk.'):
      if stack and stack[-1][1]:
        note('arrived', word, serial)
    elif word.startswith('host.') and len(words) > 3:
      host = word if words[3] == 'begin' else '-'
    elif word == 'write.issued' and stack:
      stack[-1][2] = 'issued'
    elif word == 'event':
      if words[3] in STARTS:
        runs += 1
        if stack:
          note('ran', words[3], serial)
        stack.append([words[3], '', '-'])
      elif stack:
        stack[-1][1] = ''
    elif word == 'step' and stack:
      if words[3] in ENDS:
        stack.pop()
        host = '-'
      else:
        detail = [x for x in words if x.startswith(('kind=', 'action='))]
        stack[-1][1:] = ' '.join([words[3]] + detail[:1]), '-'
  return runs, found, len(stack)


def main():
  for path in sys.argv[1:]:
    with open(path, encoding='utf-8', errors='replace') as trace:
      runs, found, left = nested(trace)
    total = sum(count for count, _ in found.values())
    print(f'{path}: runs={runs} nested={total} unfinished={left}')
    for key, (count, first) in found.items():
      print(f'  {count} {first}', ' | '.join(key))


if __name__ == '__main__':
  main()
