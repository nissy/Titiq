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

"""A helper script to update OSS Mozc build dependencies.

This helper script takes care of updating build dependencies.
"""

import argparse
import dataclasses
import hashlib
import os
import pathlib
import shutil
import stat
import subprocess
import urllib.error
import urllib.request
import zipfile

from progress_printer import ProgressPrinter


ABS_SCRIPT_PATH = pathlib.Path(__file__).absolute()
# src/build_tools/fetch_deps.py -> src/
ABS_MOZC_SRC_DIR = ABS_SCRIPT_PATH.parents[1]
ABS_THIRD_PARTY_DIR = ABS_MOZC_SRC_DIR.joinpath('third_party')
CACHE_DIR = ABS_MOZC_SRC_DIR.joinpath('third_party_cache')
TIMEOUT = 600


@dataclasses.dataclass
class ArchiveInfo:
  """Third party archive file to be used to build Mozc binaries.

  Attributes:
    url: URL of the archive.
    size: File size of the archive.
    sha256: SHA-256 of the archive.
  """
  url: str
  size: int
  sha256: str

  @property
  def filename(self) -> str:
    """The filename of the archive."""
    return self.url.split('/')[-1]

  def __hash__(self):
    return hash(self.sha256)


NDK_LINUX = ArchiveInfo(
    url='https://dl.google.com/android/repository/android-ndk-r29-linux.zip',
    size=783549481,
    sha256='4abbbcdc842f3d4879206e9695d52709603e52dd68d3c1fff04b3b5e7a308ecf',
)

NDK_MAC = ArchiveInfo(
    url='https://dl.google.com/android/repository/android-ndk-r29-darwin.zip',
    size=1049519838,
    sha256='ce5e4b100ec5fe5be4eb3edcb2c02528824ff9cda3860f5304619be6c3da34d3',
)

NINJA_MAC = ArchiveInfo(
    url='https://github.com/ninja-build/ninja/releases/download/v1.13.2/ninja-mac.zip',
    size=314051,
    sha256='c99048673aa765960a99cf10c6ddb9f1fad506099ff0a0e137ad8960a88f321b',
)

def get_sha256(path: pathlib.Path) -> str:
  """Returns SHA-256 hash digest of the specified file.

  Args:
    path: Local path the file to calculate SHA-256 about.
  Returns:
    SHA-256 hash digestd of the specified file.
  """
  with open(path, 'rb') as f:
    try:
      # hashlib.file_digest is available in Python 3.11+
      return hashlib.file_digest(f, 'sha256').hexdigest()
    except AttributeError:
      # Fallback to f.read().
      h = hashlib.sha256()
      h.update(f.read())
      return h.hexdigest()


def download(archive: ArchiveInfo, dryrun: bool = False) -> None:
  """Download the specified file.

  Args:
    archive: ArchiveInfo to be downloaded.
    dryrun: True if this is a dry-run.

  Raises:
    RuntimeError: When the downloaded file looks to be corrupted.
  """

  path = CACHE_DIR.joinpath(archive.filename)
  if path.exists():
    if (
        path.stat().st_size == archive.size
        and get_sha256(path) == archive.sha256
    ):
      # Cache hit.
      return
    else:
      if dryrun:
        print(f'dryrun: Verification failed. removing {path}')
      else:
        path.unlink()

  if dryrun:
    print(f'Download {archive.url} to {path}')
    return

  CACHE_DIR.mkdir(parents=True, exist_ok=True)
  saved = 0
  hasher = hashlib.sha256()

  try:
    req = urllib.request.Request(archive.url)
    with urllib.request.urlopen(req, timeout=TIMEOUT) as response:
      with ProgressPrinter() as printer:
        with open(path, 'wb') as f:
          chunk_size = 8192
          while True:
            chunk = response.read(chunk_size)
            if not chunk:
              break
            f.write(chunk)
            hasher.update(chunk)
            saved += len(chunk)
            printer.print_line(f'{archive.filename}: {saved}/{archive.size}')
  except urllib.error.URLError as e:
    raise RuntimeError(f'Failed to download {archive.url}: {e}') from e

  if saved != archive.size:
    raise RuntimeError(
        f'{archive.filename} size mismatch.'
        f' expected={archive.size} actual={saved}'
    )
  actual_sha256 = hasher.hexdigest()
  if actual_sha256 != archive.sha256:
    raise RuntimeError(
        f'{archive.filename} sha256 mismatch.'
        f' expected={archive.sha256} actual={actual_sha256}'
    )


def _remove_readonly(func, path, _):
  os.chmod(path, stat.S_IWRITE)
  func(path)


def remove_directory(path: os.PathLike[str]):
  """Remove directory with ignoring read-only attribute.

  Args:
    path: the directory path to be deleted.
  """
  # 'onexc' is added in Python 3.12.
  if 'onexc' in shutil.rmtree.__code__.co_varnames:
    shutil.rmtree(path, onexc=_remove_readonly)
  else:
    shutil.rmtree(path, onerror=_remove_readonly)


def extract_ninja(archive: ArchiveInfo, dryrun: bool = False) -> None:
  """Extract ninja archive.

  Args:
    archive: Ninja archive
    dryrun: True if this is a dry-run.
  """
  dest = ABS_THIRD_PARTY_DIR.joinpath('ninja').absolute()
  if not is_mac():
    return
  exe = 'ninja'
  src = CACHE_DIR.joinpath(archive.filename)

  if dryrun:
    print(f'dryrun: Extracting {exe} from {src} into {dest}')
    return

  with zipfile.ZipFile(src) as z:
    z.extract(exe, path=dest)

  ninja = dest.joinpath(exe)
  ninja.chmod(ninja.stat().st_mode | stat.S_IXUSR)


def extract_ndk(archive: ArchiveInfo, dryrun: bool = False) -> None:
  """Extract Android NDK archive.

  Args:
    archive: Android NDK archive
    dryrun: True if this is a dry-run.
  """
  dest = ABS_THIRD_PARTY_DIR.joinpath('ndk').absolute()
  src = CACHE_DIR.joinpath(archive.filename)

  if dest.exists():
    if dryrun:
      print(f"dryrun: remove_directory(r'{dest}')")
    else:
      remove_directory(dest)

  if dryrun:
    print(f"dryrun: mkdir -p '{dest}')")
  else:
    dest.mkdir(parents=True, exist_ok=True)

  # Python's zipfile doesn't support symlink.
  # We have to fallback to unzip command here.
  args = ['unzip', str(src)]

  if dryrun:
    print(f'dryrun: exec_command({args}, cwd={dest})')
  else:
    exec_command(args, cwd=dest, progress=True)
  return


def is_mac() -> bool:
  """Returns true if the platform is Mac."""
  return os.name == 'posix' and os.uname()[0] == 'Darwin'


def is_linux() -> bool:
  """Returns true if the platform is Linux."""
  return os.name == 'posix' and os.uname()[0] == 'Linux'


def exec_command(
    args: list[str], cwd: os.PathLike[str], progress: bool = False
) -> None:
  """Runs the given command then returns the output.

  Args:
    args: The command to be executed.
    cwd: The working directory to execute the command.
    progress: True to show progress.

  Raises:
    ChildProcessError: When the given command cannot be executed.
  """
  process = subprocess.Popen(
      args,
      cwd=cwd,
      encoding='utf-8',
      shell=False,
      stdout=subprocess.PIPE,
      text=True,
  )
  if progress:
    with ProgressPrinter() as printer:
      for line in process.stdout:
        line = line.strip()
        printer.print_line(line)
        exitcode = process.poll()
        if exitcode is None:
          continue
        if exitcode == 0:
          return
        raise ChildProcessError(
            f'Failed to execute {args}. exitcode={exitcode}'
        )
    return
  _, _ = process.communicate()
  exitcode = process.wait()
  if exitcode != 0:
    raise ChildProcessError(f'Failed to execute {args}')


def main():
  parser = argparse.ArgumentParser()
  parser.add_argument('--dryrun', action='store_true', default=False)
  parser.add_argument('--noninja', action='store_true', default=False)
  parser.add_argument('--nondk', action='store_true', default=False)
  parser.add_argument('--cache_only', action='store_true', default=False)

  args = parser.parse_args()

  archives = []
  if (not args.noninja):
    if is_mac():
      archives.append(NINJA_MAC)
  if not args.nondk:
    if is_linux():
      archives.append(NDK_LINUX)
    elif is_mac():
      archives.append(NDK_MAC)
  for archive in archives:
    download(archive, args.dryrun)

  if args.cache_only:
    return

  if NINJA_MAC in archives:
    extract_ninja(NINJA_MAC, args.dryrun)

  for ndk in [NDK_LINUX, NDK_MAC]:
    if ndk in archives:
      extract_ndk(ndk, args.dryrun)


if __name__ == '__main__':
  main()
