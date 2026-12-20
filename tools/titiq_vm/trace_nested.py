# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Counts the IMK calls and runs that began inside an older run of a trace.

Usage: python3 -I trace_nested.py <trace.log>...

A line reads: count, first serial, document, "arrived" (an IMK call) or "ran"
(an event that Core took), its name, the event of the older run, the step that
run waited for, the call into the application open then, and "issued" once the
write had been issued. One key is both: an arrival and a run. A trace stops
under protection, so no line is no proof that nothing nested; and a run whose
end was lost makes the later ones look nested, so the totals are unknown when
a run has no end or a serial is missing.
"""

import sys

# The events that start a run; the others answer a step.
STARTS = frozenset(
    'activate deactivate key modifier mode submit reedit click cursor'
    ' registerWord toolResult candidate correctionDue'.split())
ENDS = frozenset(['finish', 'idle', 'openEmptyWordRegister'])


def nested(lines):
  """Returns the runs, {what nested: (count, first serial)} and what was lost.

  Lost are runs without an end and gaps in the serials, whose lines are gone.
  """
  # A run: its event, the step it waits for, whether its write was issued and
  # the open call into the application.
  runs, found, stack, document, process, lost = 0, {}, [], '-', None, 0
  last = None

  def note(how, name, serial):
    event, waits, issued, host = stack[-1]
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
      continue
    if words[0] != process:
      lost += len(stack)
      process, stack, last = words[0], [], None
    if last is not None and int(serial) != last + 1:
      lost += 1
    last = int(serial)
    if word.startswith('imk.'):
      if stack and stack[-1][1]:
        note('arrived', word, serial)
    elif word.startswith('host.') and len(words) > 3:
      if stack:
        stack[-1][3] = word if words[3] == 'begin' else '-'
    elif word == 'write.issued' and stack:
      stack[-1][2] = 'issued'
    elif word == 'event':
      if words[3] in STARTS:
        runs += 1
        if stack:
          note('ran', words[3], serial)
        stack.append([words[3], '', '-', '-'])
      elif stack:
        stack[-1][1] = ''
    elif word == 'step' and stack:
      if words[3] in ENDS:
        stack.pop()
      else:
        detail = [x for x in words if x.startswith(('kind=', 'action='))]
        stack[-1][1:] = ' '.join([words[3]] + detail[:1]), '-', '-'
  return runs, found, lost + len(stack)


def main():
  for path in sys.argv[1:]:
    with open(path, encoding='utf-8', errors='replace') as trace:
      runs, found, left = nested(trace)
    totals = {'arrived': 0, 'ran': 0}
    for key, (count, _) in found.items():
      totals[key[1]] += count
    words = ' '.join(
        f'{how}={"unknown" if left else n}' for how, n in totals.items())
    print(f'{path}: runs={runs} {words} lost={left}')
    for key, (count, first) in found.items():
      print(f'  {count} {first}', ' | '.join(key))


if __name__ == '__main__':
  main()
