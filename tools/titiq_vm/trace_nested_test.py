# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Tests for trace_nested.py, with runs in the shape of the product's trace."""

import unittest

import trace_nested

NESTED = """\
0 0 doc QA
9 1 event correctionDue field=1
9 2 step observe field=1
9 3 host.selection begin
9 4 imk.handleEvent
9 5 event key field=1
9 6 step finish consumed field=1
9 7 host.selection end range={0, 0}
9 8 event observed field=1
9 9 step idle field=1
"""

IN_ORDER = """\
0 0 doc QA
9 1 imk.handleEvent
9 2 event key field=1
9 3 step write id=1 action=mark field=1
9 4 write.issued id=1
9 5 event wrote id=1 outcome=confirmed field=1
9 6 step finish consumed field=1
9 7 imk.handleEvent
9 8 event key field=1
9 9 step finish consumed field=1
"""


class NestedTest(unittest.TestCase):

  def test_a_key_inside_the_read_of_a_correction(self):
    older = ('correctionDue', 'observe', 'host.selection', '-')
    self.assertEqual(
        trace_nested.nested(NESTED.splitlines()),
        (2, {('QA', 'arrived', 'imk.handleEvent') + older: (1, '4'),
             ('QA', 'ran', 'key') + older: (1, '5')}, 0))

  def test_keys_one_after_the_other(self):
    self.assertEqual(trace_nested.nested(IN_ORDER.splitlines()), (2, {}, 0))

  def test_a_key_after_the_write_was_issued(self):
    lines = IN_ORDER.splitlines()
    lines.insert(5, '9 4 imk.handleEvent')
    _, found, _ = trace_nested.nested(lines)
    self.assertEqual(list(found), [(
        'QA', 'arrived', 'imk.handleEvent', 'key', 'write action=mark', '-',
        'issued')])

  def test_a_second_key_inside_the_same_call(self):
    lines = NESTED.splitlines()
    lines[7:7] = ['9 6 imk.handleEvent', '9 6 event key field=1',
                  '9 6 step finish consumed field=1']
    lines = lines[:1] + [
        f'9 {n} ' + line.split(' ', 2)[2] for n, line in enumerate(lines[1:], 1)]
    _, found, lost = trace_nested.nested(lines)
    self.assertEqual(lost, 0)
    self.assertEqual([key[-2] for key in found], ['host.selection'] * 2)
    self.assertEqual([count for count, _ in found.values()], [2, 2])

  def test_a_run_without_an_end_is_reported(self):
    self.assertEqual(trace_nested.nested(IN_ORDER.splitlines()[:6])[2], 1)

  def test_a_missing_line_is_reported(self):
    lines = [x for x in IN_ORDER.splitlines() if not x.startswith('9 4')]
    self.assertEqual(trace_nested.nested(lines)[2], 1)

  def test_another_process_starts_afresh(self):
    lines = IN_ORDER.splitlines()[:5] + [
        '8 1 imk.handleEvent', '8 2 event key field=1',
        '8 3 step finish consumed field=1']
    self.assertEqual(trace_nested.nested(lines), (2, {}, 1))


if __name__ == '__main__':
  unittest.main()
