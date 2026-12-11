# -*- coding: utf-8 -*-
# Copyright 2010-2021, Google Inc.
# All rights reserved.
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions are
# met:
#
#     * Redistributions of source code must retain the above copyright
# notice, this list of conditions and the following disclaimer.
#     * Redistributions in binary form must reproduce the above
# copyright notice, this list of conditions and the following disclaimer
# in the documentation and/or other materials provided with the
# distribution.
#     * Neither the name of Google Inc. nor the names of its
# contributors may be used to endorse or promote products derived from
# this software without specific prior written permission.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
# "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
# LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
# A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
# OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
# SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
# LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
# DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
# THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
# (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
# OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

"""Build a package for macOS (.pkg file).

This script creates a .pkg file with pkgbuild and productbuild
"""

import argparse
import os
import plistlib
import shutil
import tempfile

from build_tools import mozc_version
from build_tools import util


def ParseArguments():
  """Parses command line options."""
  parser = argparse.ArgumentParser()
  parser.add_argument('--input')
  parser.add_argument('--output')
  parser.add_argument('--oss', action='store_true')
  # Titiq's names from config.bzl (MACOS_PRODUCT_NAME, MACOS_PKG_ID).
  parser.add_argument('--product_name')
  parser.add_argument('--pkg_id')
  parser.add_argument('--version_file')
  parser.add_argument(
      '--codesign_identity',
      default='-',
      # Note: '-' is used as a pseudo identity for /usr/bin/codesign.
      help='Code signing identity. Use "-" to skip codesigning.',
  )
  parser.add_argument('--keychain')
  return parser.parse_args()


def WriteAppFileList(app_dir: str, output: str) -> None:
  """Lists every path in app_dir, relative to it as find(1) prints them.

  Symbolic links are listed and not followed. Names with a newline cannot be
  listed one per line, so they stop the build.
  """
  paths = []
  for cur_dir, dirs, files in os.walk(app_dir):
    for name in dirs + files:
      path = os.path.join(cur_dir, name)
      if '\n' in path:
        raise ValueError(f'a newline in a file name: {path!r}')
      paths.append('./' + os.path.relpath(path, app_dir))
  if not paths:
    raise ValueError(f'nothing in {app_dir}')
  # Byte order, as the postinstall sorts with LC_ALL=C.
  paths.sort(key=lambda p: p.encode('utf-8'))
  with open(output, 'w', encoding='utf-8') as f:
    f.write(''.join(p + '\n' for p in paths))


def main():
  args = ParseArguments()

  if args.oss:
    if not args.product_name or not args.pkg_id:
      raise ValueError('--product_name and --pkg_id are required for Titiq')
    identifier = args.pkg_id
    pkg_name = f'{args.product_name}.pkg'
    if not args.version_file:
      raise ValueError('--version_file is required for Titiq OSS packages')
    installer_version = mozc_version.MozcVersion(
        args.version_file
    ).GetTitiqInstallerVersion()
  else:
    identifier = 'com.google.pkg.GoogleJapaneseInput'
    pkg_name = 'GoogleJapaneseInput.pkg'

  output_path = os.path.abspath(args.output)

  with tempfile.TemporaryDirectory() as tmp_dir:
    # Use /usr/bin/ditto to extract symbolic links properly.
    util.RunOrDie(['/usr/bin/ditto', '-x', '-k', args.input, tmp_dir])
    os.chdir(os.path.join(tmp_dir, 'installer'))

    if args.oss:
      # The postinstall removes from the installed app what this list does
      # not name: files of earlier versions that the in-place update keeps.
      WriteAppFileList(
          f'root/Library/Input Methods/{args.product_name}.app',
          f'scripts/{args.product_name}_app_files.txt',
      )

    # Generate a component property list from the root directory, then clear
    # BundleOverwriteAction to prevent atomic bundle replacement during
    # upgrades. With 'upgrade' (the default), the installer deletes the old
    # bundle and installs the new one atomically, which can invalidate the
    # macOS IME registration. With an empty action, the installer simply
    # overwrites files in place, preserving the existing registration.
    # https://github.com/google/mozc/issues/1439
    component_plist = 'component.plist'
    util.RunOrDie(
        ['/usr/bin/pkgbuild', '--analyze', '--root', 'root', component_plist]
    )
    with open(component_plist, 'rb') as f:
      components = plistlib.load(f)
    product = args.product_name if args.oss else 'GoogleJapaneseInput'
    resources = f'Library/Input Methods/{product}.app/Contents/Resources'
    native_tools = {
        'AboutDialog.app', 'ConfigDialog.app', 'DictionaryTool.app',
        'ErrorMessageDialog.app', 'WordRegisterDialog.app',
        f'{product}Prelauncher.app',
    }
    for component in components:
      component['BundleOverwriteAction'] = ''
      if args.oss:
        # Keep Titiq's OSS input method at its canonical installation path.
        # Bundle-ID-based relocation can select another copy of the app.
        component['BundleIsRelocatable'] = False
        # Mozc 3.x -> Titiq 0.x is a version-number transition.
        # Otherwise PackageKit skips both app bundles even on a successful pkg.
        component['BundleIsVersionChecked'] = False
      # Replace the tool bundles as units so old Qt frameworks and plugins
      # disappear on upgrade. The outer IME still updates in place.
      for child in component.get('ChildBundles', []):
        path = child['RootRelativeBundlePath']
        if (os.path.dirname(path) == resources and
            os.path.basename(path) in native_tools):
          child['BundleOverwriteAction'] = 'upgrade'
    with open(component_plist, 'wb') as f:
      plistlib.dump(components, f)

    pkgbuild_commands = [
        '/usr/bin/pkgbuild',
        '--root',
        'root',
        '--component-plist',
        component_plist,
        '--identifier',
        identifier,
        '--scripts',
        'scripts/',
        pkg_name,  # pkg_name is configured in distribution.xml.
    ]
    if args.oss:
      pkgbuild_commands[1:1] = ['--version', installer_version]
    util.RunOrDie(pkgbuild_commands)
    if args.oss:
      # distribution.xml names the package by Titiq's identifier.
      with open('distribution.xml', encoding='utf-8') as f:
        distribution = f.read()
      distribution = distribution.replace('@@@MAC_PKG_ID@@@', identifier)
      distribution = distribution.replace('@@@MAC_PRODUCT_NAME@@@',
                                          args.product_name)
      with open('distribution.xml', 'w', encoding='utf-8') as f:
        f.write(distribution)
    productbuild_commands = [
        '/usr/bin/productbuild',
        '--distribution',
        'distribution.xml',
        '--resources',
        'Resources/',
    ]
    # Only the dev channel has installer plug-ins (tweak_installer_files.py).
    if os.path.isdir('Plugins'):
      productbuild_commands += ['--plugins', 'Plugins/']
    # This name is only used within this script.
    productbuild_commands.append('package.pkg')
    util.RunOrDie(productbuild_commands)

    # codesign the package and copy it to the output path.
    if args.codesign_identity == '-':
      shutil.copyfile('package.pkg', output_path)
    else:
      codesign_commands = [
          '/usr/bin/productsign',
          '--sign',
          args.codesign_identity,
          # A secure timestamp is required for notarization.
          '--timestamp',
      ]
      if args.keychain:
        # Not $HOME: Bazel may run this action without it.
        codesign_commands += [
            '--keychain',
            os.path.join(
                os.path.expanduser('~'), 'Library/Keychains', args.keychain
            ),
        ]
      codesign_commands += ['package.pkg', output_path]
      util.RunOrDie(codesign_commands)


if __name__ == '__main__':
  main()
