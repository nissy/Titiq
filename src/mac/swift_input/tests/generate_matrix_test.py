# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause

from pathlib import Path
import runpy
import unittest


generate = runpy.run_path(str(Path(__file__).with_name('generate_matrix.py')))['generate']


class GenerateMatrixTest(unittest.TestCase):

  @classmethod
  def setUpClass(cls):
    cls.document = Path(__file__).with_name('titiq_swift_input.md').read_text(
        encoding='utf-8'
    )
    cls.ready, = (line for line in cls.document.splitlines()
                  if line.startswith('| R_READY |'))

  def test_both_settings_use_the_actual_cell(self):
    cases = generate(self.document)
    self.assertEqual(len(cases), 119)
    # A valid in-column substitution should change just these two cases.
    changed = self.ready.replace('| 変換 |', '| 変換一覧 |')
    updated = generate(self.document.replace(self.ready, changed))
    self.assertEqual(len(updated), len(cases))
    differences = [(new['id'], new['live'], new['key'], new['expectedAction'])
                   for old, new in zip(cases, updated) if old != new]
    self.assertCountEqual(differences, [
        ('R_READY', False, 'space', '変換一覧'),
        ('R_READY', True, 'space', '変換一覧'),
    ])

  def test_rejects_invalid_tables(self):
    start = self.document.index('| ID | ライブ |')
    end = self.document.index('### 表の読み方', start)
    table = self.document[start:end]
    for name, before, after in (
        ('no table', table, ''),
        ('swapped columns', '| Space | Return |', '| Return | Space |'),
        ('missing row', self.ready + '\n', ''),
        ('duplicate row', self.ready, self.ready + '\n' + self.ready),
        ('duplicate id', '| R_READY |', '| R |'),
        ('unknown id', '| R_READY |', '| UNKNOWN |'),
        ('duplicate mode', '| E | オン |', '| E | オフ |'),
        ('missing cell', '| 変換一覧 |', '|'),
        ('empty cell', '| 変換一覧 |', '|  |'),
        ('unknown action', '| 変換一覧 |', '| 未定義語 |'),
        ('wrong column', '| 変換一覧 |', '| 一字削除 |'),
        ('undecided', '| 読みを編集中 |', '| 読みを編集中（未決） |'),
        ('unverified', '| 読みを編集中 |', '| 読みを編集中（要再確認） |'),
    ):
      with self.subTest(name=name):
        modified = table.replace(before, after, 1)
        self.assertNotEqual(modified, table)
        with self.assertRaises(ValueError):
          generate(self.document.replace(table, modified))


if __name__ == '__main__':
  unittest.main()
