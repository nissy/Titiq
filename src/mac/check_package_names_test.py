# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Run with python3 -I src/mac/check_package_names_test.py."""

import pathlib
import re
import runpy
import tempfile
import unittest

_CHECKER = pathlib.Path(__file__).with_name('check_package_names.py')
_checker = runpy.run_path(str(_CHECKER))
_old_names_in = _checker['_old_names_in']
_installed_items = _checker['installed_items']
_applications_problems = _checker['applications_problems']
_MAC = _CHECKER.parent


class PackageNamesTest(unittest.TestCase):

  def test_binary_function_offsets(self):
    # The x86_64 LC_FUNCTION_STARTS deltas in Titiq and ConfigDialog.
    offsets = bytes.fromhex('a0 03 50 10 70 40 40 40 50 40 40 40 20 10 10 b0 03')
    for magic in ('cafe babe', 'cffa edfe', 'feed face', 'bfba feca'):
      with self.subTest(magic=magic):
        self.assertEqual(_old_names_in(bytes.fromhex(magic) + offsets), [])

  def test_binary_still_checks_substitutions_from_each_installer_rule(self):
    for token in (b'@@@MAC_PKG_ID@@@', b'@@@TITIQ_INSTALL_VERSION@@@',
                  b'@@@BUNDLE_ID_PREFIX@@@', b'@@@PRODUCT@@@',
                  b'@@@MOZC_APP_PATH@@@'):
      with self.subTest(token=token):
        data = bytes.fromhex('cafe babe') + token
        self.assertIn('@@@...@@@', _old_names_in(data))

  def test_binary_still_checks_old_names(self):
    data = bytes.fromhex('cafe babe') + b'@@@P@@@\0Mozc.app\0'
    self.assertEqual(_old_names_in(data), ['Mozc.app'])
    self.assertEqual(_old_names_in(b'\x00InitMozcRenderer\x00'), [])
    self.assertEqual(_old_names_in(b'\x00\\\\.\\pipe\\mozc_zenz_scorer\x00'), [])

  def test_text_checks_unknown_substitutions(self):
    for data in (b'#!/bin/sh\necho @@@P@@@\n', b'<key>@@@NEW_VALUE@@@</key>',
                 b'#!/bin/sh\necho \x1b[1m@@@PRODUCT_NAM@@@',
                 b'bplist00\x00@@@PRODUCT_NAM@@@'):
      with self.subTest(data=data):
        self.assertIn('@@@...@@@', _old_names_in(data))

  def test_paths_and_link_targets_are_always_names(self):
    self.assertIn('@@@...@@@', _old_names_in(b'path/@@@P@@@', is_path=True))



class InstalledItemsTest(unittest.TestCase):
  """The package, the uninstaller and the preinstall name the same items (#311)."""

  def test_the_uninstaller_removes_the_same_items(self):
    swift = (_MAC / 'Uninstaller/Uninstall.swift').read_text(encoding='utf-8')
    listed = re.search(r'var items: \[Item\] \{(.*?)\n    \}', swift, re.S).group(1)
    resources = re.search(r'let resources = "([^"]+)"', listed).group(1)
    names = {r'\(applications)': 'Applications/P', r'\(localized)': 'Applications/P/.localized',
             r'\(product)': 'P', r'\(idPrefix)': 'x.y'}

    def expand(text):
      for name, value in names.items():
        text = text.replace(name, value)
      return text

    found = re.findall(r'Item\(path: "([^"]+)",\s*kind: \.(\w+\([^)]*\))', listed)
    # Every item is read: one written another way would be missed on both sides.
    self.assertEqual(len(found), listed.count('Item('))
    items = {}
    for path, kind in found:
      link = re.match(r'link\(destination: resources \+ "([^"]+)"\)', kind)
      items[expand(path)] = expand(resources) + link.group(1) if link else None
    self.assertEqual(items, _installed_items('P', 'x.y'))

  def test_the_preinstall_refuses_the_same_items(self):
    script = (_MAC / 'preflight_titiq_release.sh').read_text(encoding='utf-8')
    line = re.search(r'for _titiq_item in (.*); do', script)
    applications = {p.removeprefix('Applications/P/') for p in _installed_items('P', 'x.y')
                    if p.startswith('Applications/P/') and p != 'Applications/P/UninstallP.app'}
    self.assertEqual(set(line.group(1).split()), applications)

  def make(self, root, *paths, links=()):
    for path in paths:
      (root / path).parent.mkdir(parents=True, exist_ok=True)
      (root / path).write_text('x')
    for path, target in links:
      (root / path).symlink_to(target)

  def test_a_folder_as_installed_passes_and_others_are_named(self):
    items = _installed_items('T', 'x.y')
    with tempfile.TemporaryDirectory() as tmp:
      root = pathlib.Path(tmp)
      folder = root / 'Applications/T'
      self.make(folder, 'UninstallT.app/Contents/Info.plist', '.localized/en.strings',
                '.localized/ja.strings',
                links=[(n, items[f'Applications/T/{n}']) for n in ('ConfigDialog.app', 'DictionaryTool.app')])
      self.assertEqual(_applications_problems(root, 'T', 'x.y'), [])
      self.make(folder, 'Extra.app/x', '.localized/fr.strings')
      (folder / 'DictionaryTool.app').unlink()
      (folder / 'ConfigDialog.app').unlink()
      self.make(folder, links=[('ConfigDialog.app', '/Library/Input Methods/T.app/Contents/Resources/ConfigDialog.app')])
      (folder / '.localized/ja.strings').unlink()
      (folder / '.localized/ja.strings').mkdir()
      self.assertEqual(_applications_problems(root, 'T', 'x.y'), [
          'unexpected Applications/T/.localized/fr.strings',
          'unexpected Applications/T/Extra.app',
          'unexpected Applications/T/Extra.app/x',
          'Applications/T/DictionaryTool.app is missing',
          'Applications/T/.localized/ja.strings is not a file',
          'Applications/T/ConfigDialog.app is not a link to'
          ' /Library/Input Methods/T.app/Contents/Resources/ConfigDialog.app/'])

if __name__ == '__main__':
  unittest.main()
