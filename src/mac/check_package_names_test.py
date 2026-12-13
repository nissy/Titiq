# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Run with python3 -I src/mac/check_package_names_test.py."""

import pathlib
import runpy
import unittest

_CHECKER = pathlib.Path(__file__).with_name('check_package_names.py')
_old_names_in = runpy.run_path(str(_CHECKER))['_old_names_in']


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


if __name__ == '__main__':
  unittest.main()
