#!/usr/bin/env python3
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Runs key-sequence scenarios through //session:session_handler_main.

Same scenario format as the LiveEditor (see docs/mozcot_verification.md), for
what the session decides: the composition, the corrections it reports, the
focused and listed candidates and the committed text. Display checks
(mistyped, correction_window, ruby, layout, wrapped) belong to the LiveEditor and are
skipped here. Each scenario runs with an empty temporary profile.

  session_matrix.py --binary=<session_handler_main> --scenarios=<file.json>
                    --out=<dir> [--only=a,b]
  session_matrix.py --list --scenarios=<file.json>

--list prints every scenario name of the file, variants expanded, one per
line. verify.zsh uses it to send each --only name to the file that has it;
the LiveEditor expands variants the same way.
"""
import argparse
import json
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

T = '\t'
CONFIG_FIELDS = {
    'suggest': ['use_history_suggest', 'use_dictionary_suggest', 'use_realtime_conversion'],
    'zenz': ['use_zenz_live_correction'],
    'continuation': ['use_zenz_continuation_prediction'],
    'live_conversion': ['use_live_conversion'],
    'ruby_window': ['show_live_conversion_ruby_window'],
    'correction_window': ['show_live_correction_window'],
    'spelling_correction': ['use_spelling_correction'],
    'learn_typing_corrections': ['learn_typing_corrections'],
}
DISPLAY_ONLY = {'mistyped', 'correction_window', 'ruby', 'layout', 'wrapped', 'text', 'text_suffix', 'zenz_settled',
                'ghost_text'}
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
  return lines


def compile_steps(steps, lines, checks):
  """Turns steps into session_handler_main commands; one SHOW_OUTPUT per check."""
  for step in steps:
    if 'type' in step:
      lines.append(f"SEND_KEYS{T}{step['type']}")
    if 'key' in step:
      key = step['key'].replace('Shift+', 'Shift ').replace('Ctrl+', 'Ctrl ')
      lines += [f'SEND_KEY{T}{key}'] * step.get('repeat', 1)
    if 'config' in step:
      lines += config_lines(step['config'])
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
  marked, corrections = [], []
  for seg in re.findall(r'^  Segment \{\n(.*?)^  \}', pre[1], re.M | re.S) if pre else []:
    field = lambda f: (re.search(rf'^    {f}: "?([^"\n]*)"?$', seg, re.M) or [None, ''])[1]
    marked.append(field('value'))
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
  return {'marked': ''.join(marked), 'correction': corrections,
          'committed': ''.join(re.findall(r'^  value: "([^"]*)"', result[1], re.M)) if result else '',
          'candidates': rows, 'focused': focused, 'focused_index': focused_index}


def judge(key, want, got):
  """Returns (ok, expectation, what was seen)."""
  if key == 'marked':
    return got['marked'] == want, f'composition shows {want}', got['marked']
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
  if key == 'correction':
    seen = got['correction']
    ok = (not seen) if not want else all(any(w in s for s in seen) for w in want)
    return ok, 'correction ' + ('|'.join(want) or 'none'), '|'.join(seen)
  return False, f'unknown check {key}', ''


def run(scenario, binary, out):
  name = scenario['name']
  lines, checks = [], []
  lines += config_lines({**DEFAULTS, **scenario.get('config', {})})
  lines.append(f'SEND_KEY{T}ON')
  compile_steps(scenario.get('steps', []), lines, checks)
  case_dir = out / name
  case_dir.mkdir(parents=True)
  tsv = case_dir / 'input.tsv'
  tsv.write_text('\n'.join(lines) + '\n')
  profile = Path(tempfile.mkdtemp(prefix='profile-', dir=case_dir))
  try:
    p = subprocess.run([str(binary), '--test', '--dictionary=oss', f'--profile={profile}',
                        f'--input={tsv}'], capture_output=True, text=True, timeout=300)
  finally:
    shutil.rmtree(profile, ignore_errors=True)
  (case_dir / 'output.txt').write_text(p.stdout)
  parts = re.split(r'goo\.gle/[a-z]+[ \t]*\n', p.stdout)[1:]
  if p.returncode or len(parts) != len(checks):
    return name, 'FAIL', [('', f'session_handler_main ran ({len(checks)} outputs)',
                           f'exit {p.returncode}, {len(parts)} outputs; see {case_dir}/output.txt')]
  log, failures = [], []
  for (label, wanted), part in zip(checks, parts):
    got = parse(part.partition('[ PASSED ]')[0])
    for key, want in wanted.items():
      ok, what, seen = judge(key, want, got)
      log.append(f"{'ok  ' if ok else 'FAIL'} {label}: {what}  [got: {seen}]")
      if not ok:
        failures.append((label, what, seen))
  (case_dir / 'result.log').write_text('\n'.join(log) + '\n')
  return name, 'FAIL' if failures else 'PASS', failures


def main():
  ap = argparse.ArgumentParser()
  ap.add_argument('--binary')
  ap.add_argument('--scenarios', required=True)
  ap.add_argument('--out')
  ap.add_argument('--only', default='')
  ap.add_argument('--list', action='store_true')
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
  with ThreadPoolExecutor(max_workers=4) as pool:
    results = list(pool.map(lambda s: run(s, args.binary, out), scenarios))
  failed = 0
  for name, status, failures in results:
    print(f'{status} {name}')
    for label, what, seen in failures:
      print(f'    want: {label}: {what}\n    got:  {seen}')
    failed += status == 'FAIL'
  sys.exit(1 if failed else 0)


if __name__ == '__main__':
  main()
