# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Checks that a built Titiq package uses only Titiq's own names.

Mozc, Mozkey and Titiq come from the same source. Mozc and Mozkey install
/Library/Input Methods/Mozc.app with the org.mozc.inputmethod.Japanese IDs,
and their installers remove that app and /Applications/Mozc and stop
processes by name (MozcConverter, mozc_zenz_scorer, ...). Titiq can be
installed next to them only while it uses none of those names. This check
expands the package and looks in every file for the old names, so that a name
missed in a rename is found before the package is handed out.

  python3 -I src/mac/check_package_names.py path/to/Titiq.pkg

Titiq's names are read from src/config.bzl.
"""

from __future__ import annotations

import os
import pathlib
import plistlib
import re
import subprocess
import sys
import tempfile

_SRC = pathlib.Path(__file__).resolve().parents[1]

# Names of Mozc and Mozkey, which earlier Titiq builds also used, and the
# names Titiq had as Mozcot. None of them may appear in Titiq's package as a name of its own: a name counts
# only where no letter, digit or "_" goes on before or after it, so that
# "UninstallTitiq" does not count as "UninstallMozc", and neither do source
# names in the binaries' symbols, such as "InitMozcRenderer".
_OLD_NAMES = (
    'org.mozc.inputmethod',
    'org.mozc.pkg',
    'Mozc.app',
    'Mozc.pkg',
    '/Applications/Mozc/',
    'MozcConverter',
    'MozcRenderer',
    'MozcTool',
    'MozcPrelauncher',
    'UninstallMozc',
    'mozc_zenz_scorer',
    'Mozc_1_Connection',
    'Mozc_Renderer_Connection',
    'Mozc.event.',
    'Mozcot',
    'mozcot',
    'MOZCOT',
)


def _pattern(name: str) -> re.Pattern[bytes]:
  # The boundary after a name is needed only where the name ends in a letter
  # or digit: "/Applications/Mozc/" is old whatever follows it.
  after = rb'(?![A-Za-z0-9_])' if name[-1].isalnum() else b''
  return re.compile(rb'(?<![A-Za-z0-9_])' + re.escape(name.encode()) + after)


_OLD_NAME_PATTERNS = tuple((name, _pattern(name)) for name in _OLD_NAMES)

# In Mach-O files function offsets can spell short placeholder-like byte
# sequences. Only look for actual installer tokens there. Check all names
# and all other file formats for unknown tokens too.
_PLACEHOLDER = re.compile(rb'@@@[A-Z][A-Z_]*@@@')
# 32- and 64-bit Mach-O and universal containers, in either byte order.
_MACH_O_MAGIC = frozenset(
    magic.to_bytes(4, order)
    for magic in (0xFEEDFACE, 0xFEEDFACF, 0xCAFEBABE, 0xCAFEBABF)
    for order in ('big', 'little')
)
_INSTALLER_PLACEHOLDERS = frozenset(
    token
    for rule in ('mac/BUILD.bazel', 'mac/installer/BUILD.bazel',
                 'mac/build_package.py',
                 'build_tools/tweak_macinstaller_script.py')
    for token in _PLACEHOLDER.findall((_SRC / rule).read_bytes())
)

# Not a name of Titiq's: the Windows pipe of the Zenz scorer, the default of
# a field in protocol/config.proto, which every binary carries in its proto
# descriptors. macOS does not use it.
_ALLOWED = (b'\\\\.\\pipe\\mozc_zenz_scorer',)

# Only the start of each file this large is read (the Zenz model).
_MAX_BYTES = 64 * 1024 * 1024


def _config() -> dict[str, str]:
  text = (_SRC / 'config.bzl').read_text(encoding='utf-8')
  names = {}
  for key in ('MACOS_PRODUCT_NAME', 'MACOS_BUNDLE_ID_PREFIX', 'MACOS_PKG_ID'):
    match = re.search(rf'^{key} = "([^"]+)"$', text, re.MULTILINE)
    if not match:
      raise SystemExit(f'{key} is not in src/config.bzl')
    names[key] = match.group(1)
  return names


def _old_names_in(data: bytes, *, is_path: bool = False) -> list[str]:
  for allowed in _ALLOWED:
    data = data.replace(allowed, b'')
  names = [name for name, pattern in _OLD_NAME_PATTERNS if pattern.search(data)]
  if _PLACEHOLDER.search(data) and (
      is_path or data[:4] not in _MACH_O_MAGIC
      or any(token in data for token in _INSTALLER_PLACEHOLDERS)
  ):
    names.append('@@@...@@@')
  return names


def installed_items(product: str, prefix: str) -> dict[str, str | None]:
  """What the package installs: path, and for a link where it points.

  Uninstaller/Uninstall.swift removes exactly these, and
  preflight_titiq_release.sh refuses a fresh installation while one in the
  applications folder remains; check_package_names_test.py holds the three to
  the same items (#311).
  """
  resources = f'/Library/Input Methods/{product}.app/Contents/Resources/'
  return {
      f'Library/Input Methods/{product}.app': None,
      f'Library/LaunchAgents/{prefix}.Converter.plist': None,
      f'Library/LaunchAgents/{prefix}.Renderer.plist': None,
      f'Applications/{product}/Uninstall{product}.app': None,
      f'Applications/{product}/ConfigDialog.app': resources + 'ConfigDialog.app/',
      f'Applications/{product}/DictionaryTool.app': resources + 'DictionaryTool.app/',
      f'Applications/{product}/.localized/en.strings': None,
      f'Applications/{product}/.localized/ja.strings': None,
  }


def applications_problems(payload: pathlib.Path, product: str, prefix: str) -> list[str]:
  """What in the applications folder the uninstaller would not remove as is."""
  items = installed_items(product, prefix)
  folder = f'Applications/{product}'
  found = set()
  for path in (payload / folder).rglob('*'):
    relative = str(path.relative_to(payload))
    if relative.startswith(f'{folder}/Uninstall{product}.app/') or (
        relative == f'{folder}/.localized' and path.is_dir() and not path.is_symlink()):
      continue
    found.add(relative)
  expected = {p for p in items if p.startswith(folder + '/')}
  problems = ([f'unexpected {p}' for p in sorted(found - expected)] +
              [f'{p} is missing' for p in sorted(expected - found)])
  for relative in sorted(found & expected):
    path, target = payload / relative, items[relative]
    if target is not None:
      if not path.is_symlink() or os.readlink(path) != target:
        problems.append(f'{relative} is not a link to {target}')
    elif relative.endswith('.app'):
      if path.is_symlink() or not path.is_dir():
        problems.append(f'{relative} is not a bundle')
    elif path.is_symlink() or not path.is_file():
      problems.append(f'{relative} is not a file')
  return problems


def main() -> int:
  if len(sys.argv) != 2:
    print(__doc__, file=sys.stderr)
    return 2
  pkg = pathlib.Path(sys.argv[1]).resolve()
  names = _config()
  product = names['MACOS_PRODUCT_NAME']
  prefix = names['MACOS_BUNDLE_ID_PREFIX']
  problems = []

  with tempfile.TemporaryDirectory() as tmp:
    expanded = pathlib.Path(tmp) / 'expanded'
    subprocess.run(['/usr/sbin/pkgutil', '--expand-full', str(pkg),
                    str(expanded)], check=True, stdout=subprocess.DEVNULL)

    checked = 0
    for path in sorted(expanded.rglob('*')):
      relative = path.relative_to(expanded)
      for name in _old_names_in(str(relative).encode(), is_path=True):
        problems.append(f'path {relative} has "{name}"')
      if path.is_symlink():
        for name in _old_names_in(os.readlink(path).encode(), is_path=True):
          problems.append(f'link {relative} points to "{name}"')
      elif path.is_file():
        checked += 1
        with path.open('rb') as f:
          data = f.read(_MAX_BYTES)
        for name in _old_names_in(data):
          problems.append(f'{relative} has "{name}"')

    # The package must install exactly Titiq's own things.
    components = [p for p in expanded.iterdir() if p.suffix == '.pkg']
    if [p.name for p in components] != [f'{product}.pkg']:
      problems.append(f'components are {[p.name for p in components]},'
                      f' expected {product}.pkg')
    for component in components:
      info = (component / 'PackageInfo').read_text(encoding='utf-8')
      if f'identifier="{names["MACOS_PKG_ID"]}"' not in info:
        problems.append(f'{component.name}: the receipt is not'
                        f' {names["MACOS_PKG_ID"]}')
      payload = component / 'Payload'
      # The top of each item: Applications/<product> holds several.
      expected = {'/'.join(p.split('/')[:2 if p.startswith('Applications/') else 3])
                  for p in installed_items(product, prefix)}
      for item in sorted(expected):
        if not (payload / item).exists():
          problems.append(f'{component.name}: {item} is missing')
      for top in ('Library/Input Methods', 'Library/LaunchAgents',
                  'Applications'):
        for item in (payload / top).iterdir() if (payload / top).is_dir() else []:
          if f'{top}/{item.name}' not in expected:
            problems.append(f'{component.name}: unexpected {top}/{item.name}')
      for problem in applications_problems(payload, product, prefix):
        problems.append(f'{component.name}: {problem}')
      # Every bundle in the app has an ID under Titiq's prefix.
      for plist in (payload / f'Library/Input Methods/{product}.app').rglob(
          'Info.plist'):
        if plist.parent.name != 'Contents':
          continue
        with plist.open('rb') as f:
          bundle_id = plistlib.load(f).get('CFBundleIdentifier', '')
        if bundle_id != prefix and not bundle_id.startswith(prefix + '.'):
          problems.append(f'{plist.relative_to(payload)}: bundle ID {bundle_id}')

  for problem in problems:
    print(f'NG: {problem}')
  if problems:
    print(f'FAIL: {len(problems)} problem(s) in {pkg.name}')
    return 1
  print(f'PASS: {checked} files in {pkg.name} use only Titiq\'s names'
        f' ({product}, {prefix}, {names["MACOS_PKG_ID"]})')
  return 0


if __name__ == '__main__':
  sys.exit(main())
