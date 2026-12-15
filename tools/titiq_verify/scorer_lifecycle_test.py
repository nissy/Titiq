#!/usr/bin/env python3
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Check a model-free scorer under verify.zsh's run lock.

  scorer_lifecycle_test.py --scorer=<checker scorer> --editor=<live_editor_qa>
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import select
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from session_matrix import zenz_socket  # noqa: E402
from swift_entry_gate import PinMismatch, pin_file  # noqa: E402

SLOT = 8  # Scenarios use 0–7 and the idle check uses 9.
TIMEOUT = 10

# The test owns the only writer to this helper's stdin. If the test itself
# is killed before it interrupts the helper, EOF still ends both processes.
HELPER = """
import select, subprocess, sys
if len(sys.argv) == 4:
  sys.path.insert(0, sys.argv[3])
  from swift_entry_gate import PinMismatch, pin_file
  try:
    pin_file(sys.argv[1], sys.argv[2])
  except PinMismatch:
    sys.exit(3)
with subprocess.Popen([sys.argv[1]], stdin=subprocess.DEVNULL) as child:
  while child.poll() is None:
    if select.select([sys.stdin], [], [], 0.2)[0]:
      child.terminate()
      try:
        child.wait(timeout=3)
      except subprocess.TimeoutExpired:
        child.kill()
      break
"""


def locked(fd):
  try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
  except BlockingIOError:
    return True
  fcntl.flock(fd, fcntl.LOCK_UN)
  return False


def wait_ready(proc, sock, fd):
  deadline = time.monotonic() + TIMEOUT
  # A forced exit can leave the old socket on disk while the next owner
  # already holds the lock and initializes its backend. Wait for listen().
  while time.monotonic() < deadline:
    if proc.poll() is not None:
      raise RuntimeError('scorer exited before opening the socket')
    if sock.is_socket() and locked(fd):
      with socket.socket(socket.AF_UNIX) as probe:
        probe.settimeout(TIMEOUT)
        try:
          probe.connect(str(sock))
          break
        except (ConnectionRefusedError, FileNotFoundError):
          pass
    time.sleep(0.02)
  else:
    raise RuntimeError('scorer did not acquire the slot')
  # Stay up across two idle polls. An unconditional early exit must fail.
  time.sleep(0.55)
  if proc.poll() is not None or not sock.is_socket() or not locked(fd):
    raise RuntimeError('scorer did not hold the slot while its parent lived')


def check_restart(scorer, sock, fd, *, pending, expected_sha=None):
  env = {**os.environ, 'TITIQ_VERIFY_ZENZ_SLOT': str(SLOT)}
  # Only this helper and its scorer inherit the write end of stdout. Killing
  # the helper alone must eventually produce EOF, even though we cannot
  # waitpid its child. Keep the group leader unreaped until cleanup.
  command = [sys.executable, '-I', '-c', HELPER, scorer]
  if expected_sha is not None:
    command += [expected_sha, str(Path(__file__).resolve().parent)]
  with subprocess.Popen(command, env=env,
                        start_new_session=True, stdin=subprocess.PIPE,
                        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as parent:
    try:
      try:
        wait_ready(parent, sock, fd)
      except RuntimeError:
        if expected_sha is not None and parent.poll() == 3:
          raise PinMismatch("verified scorer lifecycle helper refused its executable")
        raise
      with socket.socket(socket.AF_UNIX) as peer:
        if pending:
          peer.settimeout(TIMEOUT)
          peer.connect(str(sock))
          # ZenzWireRequestHeader v1. Announce one byte but withhold it for
          # longer than our test deadline. Only parent loss should stop it.
          peer.sendall(struct.pack('=IHHIIII', 0x315A4E5A, 1, 1, 1, 30000, 1, 1))
          if select.select([peer], [], [], 0.3)[0]:
            raise RuntimeError('scorer did not wait for the request body')
        parent.kill()
        if not select.select([parent.stdout], [], [], TIMEOUT)[0] or parent.stdout.read(1):
          raise RuntimeError('scorer outlived the interrupted scenario')
      if parent.wait(timeout=TIMEOUT) != -signal.SIGKILL:
        raise RuntimeError('scenario ended before the interruption')
    finally:
      if parent.returncode is None:
        # A failed test may leave an orphan. Signal only our private session.
        os.killpg(parent.pid, signal.SIGTERM)
        if not select.select([parent.stdout], [], [], TIMEOUT)[0]:
          os.killpg(parent.pid, signal.SIGKILL)
  if locked(fd) or (not pending and os.path.lexists(sock)):
    raise RuntimeError('scorer left its socket or lock behind')

  if expected_sha is not None:
    pin_file(scorer, expected_sha)
  with subprocess.Popen([scorer], env=env, stderr=subprocess.DEVNULL) as second:
    try:
      wait_ready(second, sock, fd)
      second.terminate()
      if second.wait(timeout=TIMEOUT) != 0:
        raise RuntimeError('restarted scorer did not exit cleanly')
    finally:
      if second.poll() is None:
        second.kill()
  if os.path.lexists(sock) or locked(fd):
    raise RuntimeError('restarted scorer did not release the slot')


def check_busy_slot(editor, runtime, fd, expected_editor_sha=None):
  # The runner must propagate a startup failure before any keys are sent.
  scenario = runtime / 'busy.json'
  scenario.write_text(json.dumps([{'name': 'busy', 'requires': ['zenz'], 'steps': []}]))
  fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
  try:
    if expected_editor_sha is not None:
      pin_file(editor, expected_editor_sha)
    run = subprocess.run(
        [editor, f'--scenarios={scenario}', f'--zenz_runtime={runtime}',
         f'--out={runtime}/results', '--jobs=1'],
        env={**os.environ, 'TITIQ_VERIFY_ZENZ_SLOT': str(SLOT)},
        capture_output=True, timeout=TIMEOUT)
  finally:
    fcntl.flock(fd, fcntl.LOCK_UN)
    # TemporaryDirectory removes the marker when this checker exits. Tell
    # verify.zsh about safety stops even on timeout or a missing report.
    if (runtime / 'results' / '.safety-stop').exists():
      sys.exit(4)
  if run.returncode == 4:
    sys.exit(4)
  if expected_editor_sha is not None and run.returncode == 3:
    raise PinMismatch("Swift Editor refused a pinned artifact in the busy-slot child")
  if run.returncode != 1 or b'FAIL busy' not in run.stdout or b'lock_busy' not in run.stdout:
    raise RuntimeError('a busy slot must fail the run and identify the lock conflict')


def main():
  parser = argparse.ArgumentParser(description=__doc__)
  parser.add_argument('--scorer', type=Path, required=True)
  parser.add_argument('--editor', type=Path, required=True)
  parser.add_argument('--editor-sha256', help='preflight Swift editor pin, checked before its subprocess')
  parser.add_argument('--scorer-sha256', help='preflight scorer pin for source and private lifecycle copy')
  args = parser.parse_args()
  sock = zenz_socket(SLOT)
  if sock.parent.is_symlink():
    raise RuntimeError('unsafe slot directory')
  with tempfile.TemporaryDirectory() as tmp:
    # The server still opens its socket without a model. Refuse a release
    # build, which ignores the slot and would use the installed IME's socket.
    if args.scorer_sha256 is not None:
      pin_file(args.scorer, args.scorer_sha256)
    scorer = Path(shutil.copy(args.scorer, tmp))
    if args.scorer_sha256 is not None:
      scorer = scorer.resolve(strict=True)
      pin_file(scorer, args.scorer_sha256)
    if b'TITIQ_VERIFY_ZENZ_SLOT' not in scorer.read_bytes():
      raise RuntimeError('expected a checker build')
    sock.parent.mkdir(mode=0o700, exist_ok=True)
    fd = os.open(sock.with_name('scorer.lock'),
                 os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
      if locked(fd):
        raise RuntimeError('slot 8 is already locked')
      # Let the server reclaim an abandoned socket under its own lock.
      if os.path.lexists(sock):
        stale = sock.lstat()
        if stale.st_uid != os.geteuid() or not stat.S_ISSOCK(stale.st_mode):
          raise RuntimeError('unsafe slot socket')
      check_restart(scorer, sock, fd, pending=False, expected_sha=args.scorer_sha256)
      check_restart(scorer, sock, fd, pending=True, expected_sha=args.scorer_sha256)
      check_busy_slot(args.editor, scorer.parent, fd, args.editor_sha256)
    finally:
      os.close(fd)


if __name__ == '__main__':
  try:
    main()
  except PinMismatch:
    print('HOLD_ENTRY: scorer or Editor executable changed before lifecycle launch', file=sys.stderr)
    sys.exit(3)
  except (OSError, RuntimeError, subprocess.SubprocessError) as error:
    sys.exit(f'FAIL zenz_scorer_lifecycle: {error}')
  print('PASS zenz_scorer_lifecycle')
