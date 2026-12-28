# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
import runpy
import unittest
from pathlib import Path

completed = runpy.run_path(str(Path(__file__).with_name('zenz_threads.py')))['completed']


class CompletionTest(unittest.TestCase):
    def test_followup(self):
        primary = ['1 [zenz] verify submit generation=5 space=true',
                   '2 [zenz] async response ok=true timeout=false generation=5',
                   '3 [zenz] scorer verify rows=1',
                   '4 [zenz] verify done stop=1 generation=5']
        focus = ['5 [zenz] focus submit generation=5', *primary[1:3],
                 '9 [zenz] verify done stop=1 generation=5']
        enter = ['10 [key]']
        self.assertEqual(completed(primary + enter), [3])
        for stop in ('stop=0', 'stop=7', 'stop=10', ''):
            failed = primary[:-1] + [primary[-1].replace('stop=1', stop)]
            self.assertEqual(completed(failed + enter), [])
        self.assertEqual(completed(primary + focus + enter), [8])
        self.assertEqual(completed(primary + focus[:-1] + enter), [])
        self.assertEqual(completed(primary + focus[1:] + enter), [])
        self.assertEqual(completed(primary + focus[:1] + enter), [])
        self.assertEqual(completed(primary + focus + ['10 [zenz] context_review timeout'] + enter), [])
        late = focus[:3] + ['8 [zenz] focus timeout'] + focus[3:]
        self.assertEqual(completed(primary + late + enter), [])
        focus[1] = focus[1].replace('generation=5', 'generation=6')
        self.assertEqual(completed(primary + focus + enter), [])


if __name__ == '__main__':
    unittest.main()
