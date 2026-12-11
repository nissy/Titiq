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

"""Change the file structures of the install files.

tweak_installfer_files.py --input installer.zip --output tweaked_installer.zip
"""

import argparse
import os
import shutil
import tempfile

from build_tools import util


def ParseArguments() -> argparse.Namespace:
  """Parses command line options."""
  parser = argparse.ArgumentParser()
  parser.add_argument('--input')
  parser.add_argument('--output')
  parser.add_argument('--productbuild', action='store_true')
  parser.add_argument('--oss', action='store_true')
  # Mozcot's app name from config.bzl (MACOS_PRODUCT_NAME).
  parser.add_argument('--product_name')
  parser.add_argument('--channel', default='dev')
  parser.add_argument('--work_dir')
  # '-' means pseudo identity.
  # https://github.com/bazelbuild/rules_apple/blob/3.5.1/apple/internal/codesigning_support.bzl#L42
  # https://developer.apple.com/documentation/security/seccodesignatureflags/1397793-adhoc
  parser.add_argument('--codesign_identity', default='-')
  return parser.parse_args()


def TweakForProductbuild(
    top_dir: str, oss: bool, channel: str, product_name: str
) -> None:
  """Tweak file paths for the productbuild command."""
  orig_dir = os.getcwd()
  os.chdir(top_dir)

  if oss:
    is_dev_channel = False
    if not product_name:
      raise ValueError('--product_name is required for Mozcot')
    name = product_name
    folder = product_name
  else:
    is_dev_channel = channel == 'dev'
    name = 'GoogleJapaneseInput'
    folder = 'GoogleJapaneseInput.localized'

  renames = [
      (f'Uninstall{name}.app', f'root/Applications/{folder}/'),
      (f'{name}.app', 'root/Library/Input Methods/'),
      ('LaunchAgents', 'root/Library/'),
      ('postflight.sh', 'scripts/postinstall'),
      ('preflight.sh', 'scripts/preinstall'),
      (
          'Resources/en.lproj/Localizable.strings',
          f'root/Applications/{folder}/.localized/en.strings',
      ),
      (
          'Resources/ja.lproj/Localizable.strings',
          f'root/Applications/{folder}/.localized/ja.strings',
      ),
  ]

  # Installer plug-ins make the Installer app ask, before anything else,
  # whether the package may run a program. Only the dev channel has one: its
  # confirmation section.
  if is_dev_channel:
    renames += [
        ('DevConfirmPane.bundle', 'Plugins/'),
        ('InstallerSections.plist', 'Plugins/'),
    ]
  else:
    shutil.rmtree('DevConfirmPane.bundle')
    os.remove('InstallerSections.plist')

  for src, dst in renames:
    if dst.endswith('/'):
      dst = os.path.join(dst, src)
    os.renames(src, dst)
  os.chmod('scripts/postinstall', 0o755)
  os.chmod('scripts/preinstall', 0o755)

  if os.path.isdir(f'root/Library/Input Methods/{name}.app/Contents/Resources/ConfigDialog.app'):
    resources_dir = f'/Library/Input Methods/{name}.app/Contents/Resources/'
    # /Applications/<name>/ConfigDialog.app is a symlink to
    # /Library/Input Methods/<name>.app/Contents/Resources/ConfigDialog.app
    os.symlink(
        resources_dir + 'ConfigDialog.app/',
        f'root/Applications/{folder}/ConfigDialog.app',
    )
    os.symlink(
        resources_dir + 'DictionaryTool.app/',
        f'root/Applications/{folder}/DictionaryTool.app',
    )

  os.chdir(orig_dir)


def Codesign(top_dir: str, identity: str) -> None:
  """Codesign the installer files."""
  # remove existing _CodeSignature before overwriting the codesigns.
  dir_name = '_CodeSignature'
  for cur_dir, dirs, _ in os.walk(top_dir):  # symbolic links are not followed.
    if dir_name in dirs:
      shutil.rmtree(os.path.join(cur_dir, dir_name))
      dirs.remove(dir_name)  # skip walking the removed directory.

  args = ['--force', '--sign', identity, '--keychain', 'login.keychain']

  # --option=runtime is required for notarization.
  # On the other hand, do not add the option for the pseudo identity ('-').
  # https://github.com/google/mozc/issues/1412
  # A secure timestamp is required for notarization, too.
  if identity != '-':
    args.append('--option=runtime')
    args.append('--timestamp')

  # Codesign the raw Zenz Mach-O helper before signing its parent app.
  zenz_helper_names = frozenset(['mozcot_zenz_scorer'])
  for cur_dir, _, files in os.walk(top_dir):  # symbolic links are not followed.
    if os.path.basename(cur_dir) != 'ZenzRuntime':
      continue
    for file_name in files:
      if file_name in zenz_helper_names:
        path = os.path.join(cur_dir, file_name)
        codesign = ['/usr/bin/codesign', *args, path]
        util.RunOrDie(codesign)

  # codesign apps
  # Walk the directory from the bottom to the top. This is necessary because
  # the sub apps should be signed before the main app.
  # Note, os.walk does not folow symbolic links.
  for cur_dir, dirs, _ in os.walk(top_dir, topdown=False):
    for dir_name in dirs:
      path = os.path.join(cur_dir, dir_name)
      ext = os.path.splitext(dir_name)[1]
      is_app = ext in ['.app', '.bundle', '.framework']
      if is_app and not os.path.islink(path):
        codesign = ['/usr/bin/codesign', *args, path]
        util.RunOrDie(codesign)


def TweakInstallerFiles(args: argparse.Namespace, work_dir: str) -> None:
  """Tweak the zip file of installer files to optimize the structure."""
  # Remove top_dir if it already exists.
  top_dir = os.path.join(work_dir, 'installer')
  if os.path.exists(top_dir):
    shutil.rmtree(top_dir)

  # The zip file should contain the 'installer' directory.
  util.RunOrDie(['/usr/bin/ditto', '-x', '-k', args.input, work_dir])

  if args.productbuild:
    TweakForProductbuild(top_dir, args.oss, args.channel, args.product_name)
    Codesign(top_dir, args.codesign_identity)

  # Create a zip file with the zip command.
  # It's not easy to contain symlinks with shutil.make_archive.
  if os.path.exists(args.output):
    os.remove(args.output)
  orig_dir = os.getcwd()
  os.chdir(work_dir)
  cmd = ['zip', '-q', '-ry', os.path.join(orig_dir, args.output), 'installer']
  util.RunOrDie(cmd)
  os.chdir(orig_dir)


def main():
  args = ParseArguments()

  if args.work_dir:
    TweakInstallerFiles(args, args.work_dir)
  else:
    with tempfile.TemporaryDirectory() as work_dir:
      TweakInstallerFiles(args, work_dir)


if __name__ == '__main__':
  main()
