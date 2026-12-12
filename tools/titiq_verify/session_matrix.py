#!/usr/bin/env python3
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Runs key-sequence scenarios through //session:session_handler_main.

Same scenario format as the LiveEditor (see docs/titiq_verification.md), for
what the session decides: the composition, the corrections it reports, the
focused and listed candidates and the committed text. Display checks
(mistyped, correction_window, ruby, layout, wrapped) belong to the LiveEditor and are
skipped here. Each scenario runs with an empty temporary profile.

  session_matrix.py --binary=<session_handler_main> --scenarios=<file.json>
                    --out=<dir> [--only=a,b] [--jobs=N]
                    [--zenz_runtime=<dir with titiq_zenz_scorer>] [--trace]
  session_matrix.py --list --scenarios=<file.json>

--jobs=N (1 to 8, default 4) runs N scenarios side by side. With
--zenz_runtime (staged as verify.zsh stages it for the LiveEditor), each of
the N slots starts its own scorer once and keeps it for the whole run, on the
slot's own socket (TITIQ_VERIFY_ZENZ_SLOT, as live_editor_qa --jobs does);
without it, scenarios that require Zenz are skipped. Every scenario writes
<out>/<name>/result.json with what each check saw, and each slot's scorer
writes <out>/scorer-<slot>.log. With --trace (verify.zsh gives it, the
measurements do not), a scenario that requires Zenz also writes the session's
Zenz trace, <out>/<name>/zenz_trace.log.

--list prints every scenario name of the file, variants expanded, one per
line. verify.zsh uses it to send each --only name to the file that has it;
the LiveEditor expands variants the same way.
"""
import argparse
import json
import os
import queue
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

T = '\t'
CONFIG_FIELDS = {
    'suggest': ['use_history_suggest', 'use_dictionary_suggest', 'use_realtime_conversion'],
    'zenz': ['use_zenz_live_correction'],
    'live_conversion': ['use_live_conversion'],
    'direct_commit': ['use_direct_commit'],
    'spelling_correction': ['use_spelling_correction'],
    'learn_typing_corrections': ['learn_typing_corrections'],
}
DISPLAY_ONLY = {'mistyped', 'correction_window', 'ruby', 'layout', 'wrapped',
                'text', 'text_suffix', 'zenz_reason'}
# Only decisions reached after verification prove that there was an answer.
# See ZenzState::Answered in the LiveEditor.
ZENZ_ANSWERS = {
    'zenz_live_fixed', 'zenz_verify_space_fixed', 'zenz_verify_mozc_stands',
    'zenz_verify_turned_down', 'zenz_verify_user_word_changed',
    'reading_correction_not_preserved', 'candidate_only_english_requires_explicit_selection',
}
DEFAULTS = {'live_conversion': True, 'zenz': False, 'spelling_correction': True,
            'learn_typing_corrections': True}


def expand_variants(scenarios):
  for s in scenarios:
    variants = s.get('variants')
    if not variants:
      yield s
      continue
    for name in sorted(variants):
      copy = dict(s)
      copy.pop('variants')
      copy['config'] = {**s.get('config', {}), **variants[name]}
      copy['name'] = f"{s['name']}.{name}"
      yield copy


# Enum-valued settings take the proto enum name as written, e.g. "MACOS".
ENUM_CONFIG_FIELDS = {'keymap': 'session_keymap'}


def config_lines(config):
  lines = []
  for key, value in config.items():
    if key in ENUM_CONFIG_FIELDS:
      lines.append(f'SET_CONFIG{T}{ENUM_CONFIG_FIELDS[key]}{T}{value}')
      continue
    if key not in CONFIG_FIELDS:
      raise ValueError(f'unknown config {key}')
    lines += [f'SET_CONFIG{T}{f}{T}{str(bool(value)).lower()}' for f in CONFIG_FIELDS[key]]
    if key == 'zenz' and value:
      # Zenz is asked after the callback's delay, as by a client; wait_zenz
      # sends it.
      lines.append('DEFER_ZENZ_CALLBACKS')
  return lines


def compile_steps(steps, lines, checks):
  """Turns steps into session_handler_main commands; one SHOW_OUTPUT per check."""
  for step in steps:
    if 'insert' in step:
      # The text before the cursor, as the application reports it.
      lines.append(f"SET_PRECEDING_TEXT{T}{step['insert']}")
    if 'type' in step:
      lines.append(f"SEND_KEYS{T}{step['type']}")
    if 'key' in step:
      key = step['key'].replace('Shift+', 'Shift ').replace('Ctrl+', 'Ctrl ')
      lines += [f'SEND_KEY{T}{key}'] * step.get('repeat', 1)
    if 'kana_twice' in step:
      # The Kana key pressed twice while composing, as the Mac sends it.
      lines += ['TOGGLE_HIRAGANA_KATAKANA'] * step['kana_twice']
    if 'config' in step:
      lines += config_lines(step['config'])
    if 'wait_zenz' in step:
      lines.append(f"WAIT_ZENZ{T}{step['wait_zenz']}")
    if 'times' in step:
      for _ in range(step['times']):
        compile_steps(step['steps'], lines, checks)
    if 'check' in step:
      wanted = {k: v for k, v in step['check'].items() if k not in DISPLAY_ONLY}
      if wanted:
        lines.append('SHOW_OUTPUT')
        checks.append((step.get('label', 'check'), wanted))


def parse(raw):
  pre = re.search(r'^preedit \{\n(.*?)^\}', raw, re.M | re.S)
  marked, corrections, reading = [], [], []
  for seg in re.findall(r'^  Segment \{\n(.*?)^  \}', pre[1], re.M | re.S) if pre else []:
    field = lambda f: (re.search(rf'^    {f}: "?([^"\n]*)"?$', seg, re.M) or [None, ''])[1]
    marked.append(field('value'))
    reading.append(field('key') or field('value'))
    if field('corrected_reading'):
      corrections.append(f"{field('key')}>{field('corrected_reading')}:{field('reading_correction_type')}")
  result = re.search(r'^result \{\n(.*?)^\}', raw, re.M | re.S)
  window = re.search(r'^candidate_window \{\n(.*?)^\}', raw, re.M | re.S)
  rows, focused, focused_index = [], '', None
  if window:
    focus = re.search(r'^  focused_index: (\d+)', window[1], re.M)
    focused_index = int(focus[1]) if focus else None
    for c in re.findall(r'^  Candidate \{\n(.*?)^  \}', window[1], re.M | re.S):
      value = re.search(r'^    value: "([^"]*)"', c, re.M)[1]
      rows.append(value)
      index = re.search(r'^    index: (\d+)', c, re.M)
      if focus and index and index[1] == focus[1]:
        focused = value
  debug = re.search(r'^zenz_live_correction_debug: "([^"]*)"', raw, re.M)
  return {'marked': ''.join(marked), 'reading': ''.join(reading), 'correction': corrections,
          'zenz_pending': bool(re.search(r'^zenz_live_correction_pending: true', raw, re.M)),
          'zenz_debug': debug[1] if debug else '',
          'committed': ''.join(re.findall(r'^  value: "([^"]*)"', result[1], re.M)) if result else '',
          'candidates': rows, 'focused': focused, 'focused_index': focused_index}


def judge(key, want, got):
  """Returns (ok, expectation, what was seen)."""
  if key == 'marked':
    return got['marked'] == want, f'composition shows {want}', got['marked']
  if key == 'reading':
    return got['reading'] == want, f'composition reads {want}', got['reading']
  if key == 'zenz_settled':
    debug = got['zenz_debug']
    answered = debug in ZENZ_ANSWERS or debug.startswith(('key_privacy_', 'value_privacy_'))
    expected = 'Zenz answered' if want else 'Zenz gave no answer'
    return (not got['zenz_pending'] and answered == want, expected,
            'pending' if got['zenz_pending'] else debug or 'no answer')
  if key == 'committed':
    return got['committed'] == want, f'commits {want}', got['committed']
  if key == 'focused':
    return got['focused'] == want, f'focused candidate is {want}', got['focused']
  if key == 'focused_index':
    return got['focused_index'] == want, f'focused index is {want}', str(got['focused_index'])
  if key == 'second_candidate':
    rows = got['candidates']
    second = rows[1] if len(rows) > 1 else ''
    return second == want, f'second candidate is {want}', second
  if key == 'candidates_start':
    head = got['candidates'][:len(want)]
    return head == want, 'candidate window starts with ' + '|'.join(want), '|'.join(got['candidates'][:6])
  if key == 'candidate_at':
    # {"8": "とうきょう"}: the candidate at that place of the page shown.
    rows = got['candidates']
    seen = {i: (rows[int(i)] if int(i) < len(rows) else '') for i in want}
    return seen == want, 'candidates at ' + ', '.join(f'{i}={v}' for i, v in want.items()), \
        ', '.join(f'{i}={v}' for i, v in seen.items())
  if key == 'correction':
    seen = got['correction']
    ok = (not seen) if not want else all(any(w in s for s in seen) for w in want)
    return ok, 'correction ' + ('|'.join(want) or 'none'), '|'.join(seen)
  return False, f'unknown check {key}', ''


def write_result(case_dir, name, status, checks, reason=''):
  (case_dir / 'result.json').write_text(json.dumps(
      {'name': name, 'status': status, 'reason': reason,
       'checks': [{'what': f'{label}: {what}', 'ok': ok, 'detail': seen}
                  for label, what, ok, seen in checks]},
      ensure_ascii=False, indent=1))


def run(scenario, binary, out, slot=None, trace=False):
  name = scenario['name']
  case_dir = out / name
  case_dir.mkdir(parents=True)
  if 'zenz' in scenario.get('requires', []) and slot is None:
    write_result(case_dir, name, 'SKIP', [], 'no Zenz runtime given (--zenz_runtime)')
    return name, 'SKIP', []
  lines, checks = [], []
  lines += config_lines({**DEFAULTS, **scenario.get('config', {})})
  lines.append(f'SEND_KEY{T}ON')
  compile_steps(scenario.get('steps', []), lines, checks)
  tsv = case_dir / 'input.tsv'
  tsv.write_text('\n'.join(lines) + '\n')
  env = dict(os.environ)
  if slot is not None:
    env['TITIQ_VERIFY_ZENZ_SLOT'] = str(slot)
  if slot is not None and trace:
    # The session's Zenz trace (session/session.cc, checker builds only), as
    # the LiveEditor keeps it.
    env['TITIQ_VERIFY_ZENZ_TRACE'] = str((case_dir / 'zenz_trace.log').resolve())
  profile = Path(tempfile.mkdtemp(prefix='profile-', dir=case_dir))
  try:
    p = subprocess.run([str(binary), '--test', '--dictionary=oss', f'--profile={profile}',
                        f'--input={tsv}'], capture_output=True, text=True, timeout=300, env=env)
  finally:
    shutil.rmtree(profile, ignore_errors=True)
  (case_dir / 'output.txt').write_text(p.stdout)
  parts = re.split(r'goo\.gle/[a-z]+[ \t]*\n', p.stdout)[1:]
  if p.returncode or len(parts) != len(checks):
    reason = f'exit {p.returncode}, {len(parts)} outputs; see {case_dir}/output.txt'
    write_result(case_dir, name, 'FAIL', [], reason)
    return name, 'FAIL', [('', f'session_handler_main ran ({len(checks)} outputs)', reason)]
  log, failures, seen_checks = [], [], []
  for (label, wanted), part in zip(checks, parts):
    got = parse(part.partition('[ PASSED ]')[0])
    for key, want in wanted.items():
      ok, what, seen = judge(key, want, got)
      log.append(f"{'ok  ' if ok else 'FAIL'} {label}: {what}  [got: {seen}]")
      seen_checks.append((label, what, ok, seen))
      if not ok:
        failures.append((label, what, seen))
  (case_dir / 'result.log').write_text('\n'.join(log) + '\n')
  status = 'FAIL' if failures else 'PASS'
  write_result(case_dir, name, status, seen_checks)
  return name, status, failures


def zenz_socket(slot):
  # As zenz/zenz_unix_socket_path.cc names it in the checkers' build: in the
  # user's own temporary folder (confstr _CS_DARWIN_USER_TEMP_DIR).
  temp = subprocess.run(['/usr/bin/getconf', 'DARWIN_USER_TEMP_DIR'], check=True,
                        capture_output=True, text=True).stdout.strip()
  return Path(os.path.realpath(temp)) / f'titiq-verify-zenz-{slot}' / 'scorer.sock'


def socket_identity(path):
  try:
    info = path.lstat()
  except FileNotFoundError:
    return None
  return (info.st_dev, info.st_ino) if stat.S_ISSOCK(info.st_mode) else None


def start_scorers(runtime, slots, out):
  """One scorer per slot, kept for the whole run; returns the processes.

  Each slot's stderr goes to <out>/scorer-<slot>.log.
  """
  scorer = Path(runtime) / 'titiq_zenz_scorer'
  if not scorer.exists():
    sys.exit(f'no scorer in {runtime}')
  # The converter sends text only to the scorer it expects
  # (zenz_client_factory.cc); the checkers name the staged one, as
  # live_editor_qa does. The cases' processes inherit it.
  os.environ['TITIQ_VERIFY_ZENZ_SCORER'] = os.path.realpath(scorer)
  sockets = [zenz_socket(slot) for slot in range(slots)]
  previous = [socket_identity(sock) for sock in sockets]
  procs = []
  try:
    for slot in range(slots):
      env = {**os.environ, 'TITIQ_VERIFY_ZENZ_SLOT': str(slot)}
      with open(out / f'scorer-{slot}.log', 'wb') as log:
        procs.append(subprocess.Popen([str(scorer)], env=env, stdout=subprocess.DEVNULL,
                                      stderr=log))
    # A probe connection would send an empty request. As in LiveEditor, wait
    # for a new socket, even when an earlier run just left one behind.
    deadline = time.monotonic() + 30
    for slot, proc in enumerate(procs):
      while proc.poll() is None and time.monotonic() < deadline:
        current = socket_identity(sockets[slot])
        if current and current != previous[slot]:
          break
        time.sleep(0.1)
      else:
        sys.exit(f'the scorer of slot {slot} did not open its socket '
                 f'(see scorer-{slot}.log)')
  except BaseException:
    stop_scorers(procs)
    raise
  return procs


def stop_scorers(procs):
  for proc in procs:
    proc.terminate()
  for proc in procs:
    try:
      proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
      proc.kill()
      proc.wait()


def main():
  ap = argparse.ArgumentParser()
  ap.add_argument('--binary')
  ap.add_argument('--scenarios', required=True)
  ap.add_argument('--out')
  ap.add_argument('--only', default='')
  ap.add_argument('--list', action='store_true')
  ap.add_argument('--jobs', type=int, default=4, choices=range(1, 9))
  ap.add_argument('--zenz_runtime', default='')
  ap.add_argument('--trace', action='store_true')
  args = ap.parse_args()
  if args.list:
    for s in expand_variants(json.loads(Path(args.scenarios).read_text())):
      print(s['name'])
    return
  if not args.binary or not args.out:
    ap.error('--binary and --out are required')
  out = Path(args.out)
  if out.exists():
    sys.exit(f'refusing to reuse {out}')
  only = [n for n in args.only.split(',') if n]
  scenarios = [s for s in expand_variants(json.loads(Path(args.scenarios).read_text()))
               if not only or any(s['name'] == n or s['name'].startswith(n + '.') for n in only)]
  if not scenarios:
    sys.exit(f'no scenario matches --only={args.only}')
  needs_zenz = args.zenz_runtime and any('zenz' in s.get('requires', []) for s in scenarios)
  if needs_zenz:
    out.mkdir(parents=True)
  scorers = start_scorers(args.zenz_runtime, args.jobs, out) if needs_zenz else []
  # Each worker holds one slot (and so one scorer) at a time.
  slots = queue.Queue()
  for slot in range(args.jobs):
    slots.put(slot)

  def run_in_slot(scenario):
    slot = slots.get()
    try:
      return run(scenario, args.binary, out, slot if scorers else None, args.trace)
    finally:
      slots.put(slot)

  try:
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
      results = list(pool.map(run_in_slot, scenarios))
  finally:
    stop_scorers(scorers)
  failed = 0
  for name, status, failures in results:
    print(f'{status} {name}')
    for label, what, seen in failures:
      print(f'    want: {label}: {what}\n    got:  {seen}')
    failed += status == 'FAIL'
  sys.exit(1 if failed else 0)


if __name__ == '__main__':
  main()
