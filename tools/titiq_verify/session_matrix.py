#!/usr/bin/env python3
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Runs key-sequence scenarios through //session:session_handler_main.

Checks composition, corrections, candidates and committed text in an empty
temporary profile. Reports LiveEditor-only expectations separately. A scenario
with no Session checks fails. See docs/titiq_verification.md for the format.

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
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from session_output import parse, parse_outputs  # noqa: E402

T = '\t'
CONFIG_FIELDS = {
    'suggest': ['use_history_suggest', 'use_dictionary_suggest'],
    'history_suggest': ['use_history_suggest'],
    'dictionary_suggest': ['use_dictionary_suggest'],
    'zenz': ['use_zenz_live_correction'],
    'rinna': ['use_rinna_reranking'],
    'initial_candidate_window': ['show_candidate_window_on_initial_conversion'],
    'live_conversion': ['use_live_conversion'],
    'direct_commit': ['use_direct_commit'],
    'spelling_correction': ['use_spelling_correction'],
    'learn_typing_corrections': ['learn_typing_corrections'],
}
# Only these known LiveEditor checks may be omitted. Typos still fail in judge().
EDITOR_ONLY = {'below', 'correction_window', 'layout', 'list', 'marked_seen',
               'mistyped', 'never_marked', 'reading_cut', 'reading_dividers',
               'reading_focus', 'ruby', 'status_tag', 'text', 'text_suffix',
               'wrapped', 'zenz_reason'}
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
    # Anything else stays, and compile_case refuses it: an empty list would
    # otherwise drop the scenario without a word.
    if not isinstance(variants, dict) or not variants:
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


# What a scenario may need, as "requires" names it. Each runner keeps its
# own list (live_editor_qa.mm kNeeds): they run different scenario files.
NEEDS = ('zenz',)


def needs_of(scenario):
  """The scenario's needs; a misspelled or loosely written one is an error (#355)."""
  if 'requires' not in scenario:
    return []
  needs = scenario['requires']
  if (not isinstance(needs, list) or not needs or len(set(map(repr, needs))) != len(needs) or
      any(need not in NEEDS for need in needs)):
    raise ValueError('requires lists known needs once each: ' + ', '.join(NEEDS))
  return needs


# The most times a step's action may run. live_editor_qa.mm kMostRuns is the
# same: one scenario file's count must mean the same to both runners.
MOST_RUNS = 100


def count_of(step, name):
  """How many times a step's action runs: a whole number from 1 to MOST_RUNS.

  0 would skip the action and its checks would see something else; "2",
  1.5, 2.0 or true would be read otherwise than written, and a huge count
  would never end (#317, #355).
  """
  given = step[name]
  if type(given) is not int or not 1 <= given <= MOST_RUNS:
    raise ValueError(f'{name} runs 1 to {MOST_RUNS} times')
  return given


@dataclass
class SessionCase:
  name: str
  needs_zenz: bool
  lines: list = field(default_factory=list)
  checks: list = field(default_factory=list)
  omitted: list = field(default_factory=list)
  error: str = ''


def compile_case(scenario):
  """Resolve checks before allocating a scorer or starting a session."""
  # Every name the scenario gives is read here, as a step's names are: a
  # misspelled one, such as "require", would otherwise be skipped (#317).
  scenario = ReadStep(scenario)
  scenario.read.add('description')
  case = SessionCase(scenario['name'], False)
  try:
    # Before a scorer is chosen for the scenario.
    case.needs_zenz = 'zenz' in needs_of(scenario)
    # Match LiveEditor's scripted suggestion fixture, including when
    # comparing unchanged scenarios from the base revision.
    config = {**DEFAULTS, **scenario.get('config', {})}
    if 'suggest' not in config:
      config.setdefault('history_suggest', True)
      config.setdefault('dictionary_suggest', True)
    case.lines = config_lines(config)
    case.lines.append(f'SEND_KEY{T}ON')
    if 'variants' in scenario:
      raise ValueError('variants lists at least one configuration')
    compile_steps(scenario.get('steps', []), case)
    unknown = sorted(set(scenario) - scenario.read)
    if unknown:
      raise ValueError('unknown scenario field ' + ', '.join(unknown))
    if not case.checks:
      case.error = 'no Session checks to run'
  except ValueError as error:
    case.error = str(error)
  return case


class ReadStep(dict):
  """A step or scenario that remembers which of its names were read (#313)."""

  def __init__(self, step):
    super().__init__(step)
    self.read = {'comment'}

  def __contains__(self, name):
    self.read.add(name)
    return super().__contains__(name)

  def __getitem__(self, name):
    self.read.add(name)
    return super().__getitem__(name)

  def get(self, name, default=None):
    self.read.add(name)
    return super().get(name, default)


def compile_steps(steps, case):
  """Turns steps into session_handler_main commands; one SHOW_OUTPUT per check.

  Every name a step gives must be read here; a misspelled name would
  otherwise be skipped, and its check never run (#313).
  """
  # Each one a step object: anything else would stop the runner (#355).
  # live_editor_qa.mm StepObjects keeps the same rule.
  if not isinstance(steps, list) or not all(isinstance(step, dict) for step in steps):
    raise ValueError('steps lists step objects')
  lines = case.lines
  for given in steps:
    step = ReadStep(given)
    if 'insert' in step:
      # The text before the cursor, as the application reports it.
      lines.append(f"SET_PRECEDING_TEXT{T}{step['insert']}")
    if 'type' in step:
      lines.append(f"SEND_KEYS{T}{step['type']}")
    if 'key' in step:
      key = step['key'].replace('Shift+', 'Shift ').replace('Ctrl+', 'Ctrl ')
      lines += [f'SEND_KEY{T}{key}'] * (count_of(step, 'repeat') if 'repeat' in step else 1)
    if 'kana_twice' in step:
      # The Kana key pressed twice while composing, as the Mac sends it.
      lines += ['TOGGLE_HIRAGANA_KATAKANA'] * count_of(step, 'kana_twice')
    if 'config' in step:
      lines += config_lines(step['config'])
    if 'wait_zenz' in step:
      lines.append(f"WAIT_ZENZ{T}{step['wait_zenz']}")
    if 'times' in step:
      # Steps that never run would never have their names read either.
      times = count_of(step, 'times')
      inner = step.get('steps')
      if not isinstance(inner, list) or not inner:
        raise ValueError('times repeats a nonempty list of steps')
      for _ in range(times):
        compile_steps(inner, case)
    if 'check' in step:
      label = step.get('label', 'check')
      if not isinstance(step['check'], dict) or not step['check']:
        raise ValueError(f'{label}: expected a nonempty check object')
      wanted = {}
      for key, value in step['check'].items():
        if key in EDITOR_ONLY:
          case.omitted.append({'label': label, 'check': key})
        else:
          wanted[key] = value
      if wanted:
        lines.append('SHOW_OUTPUT')
        case.checks.append((label, wanted))
    unknown = sorted(set(step) - step.read)
    if unknown:
      raise ValueError('unknown step ' + ', '.join(unknown))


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
  if key == 'candidate_count':
    return len(got['candidates']) == want, f'candidate row count: {want}', str(got['candidates'][:6])
  if key == 'candidates_start':
    if not want:
      return False, 'candidates_start needs at least one row', ''
    head = got['candidates'][:len(want)]
    return head == want, 'candidate window starts with ' + '|'.join(want), '|'.join(got['candidates'][:6])
  if key == 'candidate_at':
    # {"8": "とうきょう"}: the candidate at that place of the page shown.
    if not want:
      return False, 'candidate_at needs at least one row', ''
    rows = got['candidates']
    seen = {i: (rows[int(i)] if int(i) < len(rows) else '') for i in want}
    return seen == want, 'candidates at ' + ', '.join(f'{i}={v}' for i, v in want.items()), \
        ', '.join(f'{i}={v}' for i, v in seen.items())
  if key == 'correction':
    seen = got['correction']
    ok = (not seen) if not want else all(any(w in s for s in seen) for w in want)
    return ok, 'correction ' + ('|'.join(want) or 'none'), '|'.join(seen)
  return False, f'unknown check {key}', ''


def report_lines(result, verbose=False):
  # verify.zsh counts lines starting with a verdict. Keep embedded newlines in
  # a value (including a failed expectation) within the same report line.
  def display(value):
    return value.replace('\r', r'\r').replace('\n', r'\n')

  reason = result['reason']
  yield display(f"{result['status']} {result['name']}" + (f'  ({reason})' if reason else ''))
  for item in result['omitted']:
    yield display(f"    omitted (LiveEditor only): {item['label']}: {item['check']}")
  for check in result['checks']:
    if verbose:
      yield display(f"{'ok  ' if check['ok'] else 'FAIL'} {check['what']}  [got: {check['detail']}]")
    elif not check['ok']:
      yield display(f"    want: {check['what']}")
      yield display(f"    got:  {check['detail']}")


def write_result(case_dir, case, checks=(), reason='', skip=False):
  if skip:
    status = 'SKIP'
  elif reason or not checks or not all(check['ok'] for check in checks):
    status = 'FAIL'
  else:
    status = 'PASS'
  result = {'name': case.name, 'status': status, 'reason': reason,
            'checks': checks, 'omitted': case.omitted}
  (case_dir / 'result.json').write_text(json.dumps(result, ensure_ascii=False, indent=1))
  (case_dir / 'result.log').write_text('\n'.join(report_lines(result, verbose=True)) + '\n')
  return result


def run(case, binary, out, slot=None, trace=False):
  case_dir = out / case.name
  case_dir.mkdir(parents=True)
  if case.error:
    return write_result(case_dir, case, reason=case.error)
  if case.needs_zenz and slot is None:
    return write_result(case_dir, case, reason='no Zenz runtime given (--zenz_runtime)', skip=True)
  tsv = case_dir / 'input.tsv'
  tsv.write_text('\n'.join(case.lines) + '\n')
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
                        f'--input={tsv}'], capture_output=True, timeout=300, env=env)
  finally:
    shutil.rmtree(profile, ignore_errors=True)
  (case_dir / 'output.txt').write_bytes(p.stdout)
  try:
    outputs = parse_outputs(p, len(case.checks))
  except ValueError as error:
    return write_result(case_dir, case, reason=f'{error} (see {case_dir}/output.txt)')
  checks = []
  for (label, wanted), got in zip(case.checks, outputs):
    for key, want in wanted.items():
      ok, what, seen = judge(key, want, got)
      checks.append({'what': f'{label}: {what}', 'ok': ok, 'detail': seen})
  return write_result(case_dir, case, checks)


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
  cases = [compile_case(s) for s in expand_variants(json.loads(Path(args.scenarios).read_text()))
           if not only or any(s['name'] == n or s['name'].startswith(n + '.') for n in only)]
  if not cases:
    sys.exit(f'no scenario matches --only={args.only}')
  needs_zenz = args.zenz_runtime and any(c.needs_zenz and not c.error for c in cases)
  if needs_zenz:
    out.mkdir(parents=True)
  scorers = start_scorers(args.zenz_runtime, args.jobs, out) if needs_zenz else []
  # Each worker holds one slot (and so one scorer) at a time.
  slots = queue.Queue()
  for slot in range(args.jobs):
    slots.put(slot)

  def run_in_slot(case):
    slot = slots.get()
    try:
      return run(case, args.binary, out, slot if scorers else None, args.trace)
    finally:
      slots.put(slot)

  try:
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
      results = list(pool.map(run_in_slot, cases))
  finally:
    stop_scorers(scorers)
  for result in results:
    print('\n'.join(report_lines(result)))
  sys.exit(1 if any(r['status'] == 'FAIL' for r in results) else 0)


if __name__ == '__main__':
  main()
