#!/usr/bin/env python3
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Measures conversion quality of one Titiq tree and compares two of them.

compare.zsh builds both trees and calls the steps below in order. See
docs/titiq_evaluation.md for what is measured and how the verdict is reached.

  titiq_eval.py prepare --trees=<base root>,<candidate root> --out=<dir>
                         [--no-ajimee]
  titiq_eval.py run --inputs=<dir> --bin=<bazel-bin> --out=<dir>
                     [--zenz-runtime=<dir> [--live-editor]
                      [--zenz-config=name=0,name=1]] [--jobs=N]

With --zenz-runtime the typed items are measured a second time with Zenz on;
--zenz-config sets the checker's config names for that second time (for
example live_conversion=0, to convert with Space); --live-editor also runs the LiveEditor scenarios of
verify.zsh.
  titiq_eval.py report --inputs=<dir> --base=<dir> --candidate=<dir>
                        --out=<report.txt> [--accepted=<file>]
  titiq_eval.py add <reading> <expected>

`add` records a misconversion met in daily use: four in five go to
titiq.tsv, which blocks a change that breaks them; one in five, chosen by the
reading, goes to titiq_heldout.tsv, which is reported only as counts so that
no change is tuned on it.

Nothing here touches the installed IME or its profile: every run uses the
checkers built with TITIQ_VERIFY_INSTANCE and an empty temporary profile.
"""
import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
import unicodedata
import urllib.request
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / 'tools/titiq_verify'))
from session_matrix import expand_variants  # noqa: E402
from typo_measure import to_romaji  # noqa: E402  pylint: disable=wrong-import-position

T = '\t'
TABLE_DIR = Path('src/data/test/quality_regression_test')
# Upstream's tables first, then Titiq's own. The order is the order of the report.
TABLES = ['oss', 'regression', 'titiq', 'titiq_heldout']
# Items whose break holds a change back: upstream's regression set and the
# misconversions met in Titiq.
BLOCKING_SOURCES = {'regression', 'titiq'}
HELDOUT = 'titiq_heldout'
SCENARIOS = Path('tools/titiq_verify/scenarios')
# Where a revision from before the rename to Titiq keeps them, and the name
# its own table had then.
OLD_SCENARIOS = Path('tools/mozcot_verify/scenarios')
OLD_TABLE_NAMES = {'titiq': 'mozcot', 'titiq_heldout': 'mozcot_heldout'}
# A reading of up to this many kana counts as a short phrase, the kind typed
# and committed at once.
SHORT = 8
# The short phrases again, each typed after a sentence before it, as in use.
CONTEXT_TABLE = Path('tools/titiq_eval/short_context.tsv')
CONTEXT_SOURCE = 'short_context'
# Other answers taken as right where a table expects one spelling of several.
ALTERNATIVES = HERE / 'alternatives.tsv'

# AJIMEE-Bench, pinned: https://github.com/azooKey/AJIMEE-Bench (data CC BY-SA
# 3.0, so it is fetched when needed and never stored in this repository).
AJIMEE_COMMIT = '401666cd56d1a570c2021798b64b6da4396bfd45'
AJIMEE_URL = ('https://raw.githubusercontent.com/azooKey/AJIMEE-Bench/'
              f'{AJIMEE_COMMIT}/JWTD_v2/v1/evaluation_items.json')
AJIMEE_SHA256 = 'e9eb668fd6aa14b1e26436f429b5550108af0a1dfd443b8cea0bcb3ab3028fca'
AJIMEE_CACHE = Path.home() / f'Library/Caches/titiq/eval/ajimee-{AJIMEE_COMMIT[:12]}.json'

TYPED_COMMANDS = {'Conversion Expected', 'Conversion Not Expected',
                  'Conversion Match', 'Conversion Not Match'}
# Punctuation and digits in the readings, and the key that types each with
# the default romaji table. Readings with anything else are left out.
PUNCTUATION = {'、': ',', '。': '.', '・': '/', '「': '[', '」': ']',
               '（': '(', '）': ')', '！': '!', '？': '?', '!': '!', '?': '?',
               **{d: d for d in '0123456789'}}

# The settings of every typed item: Titiq's defaults. Each item runs in its
# own process with an empty profile, so nothing is learned between items.
TYPED_CONFIG = {'live_conversion': True, 'suggest': True, 'spelling_correction': True,
                'learn_typing_corrections': True}


# --- items -------------------------------------------------------------------

def parse_table_line(line):
  """Returns (key, expected, command, rank) of a quality regression line, or None."""
  if not line.strip() or line.startswith('#'):
    return None
  cols = [c for c in line.rstrip('\r\n').split(T) if c]
  if len(cols) < 4:
    return None
  key, expected, command = cols[1], cols[2], cols[3]
  rank = 0
  if len(cols) == 4 and command.startswith('Conversion Expected '):
    rank = int(command.split()[-1])
  elif len(cols) > 4:
    rank = int(cols[4])
  return key, expected, command, rank


def parse_context_line(line):
  """Returns (key, context, expected, command) of a short_context.tsv line, or None."""
  if not line.strip() or line.startswith('#'):
    return None
  cols = line.rstrip('\r\n').split(T)
  if len(cols) != 4 or not all(cols):
    return None
  return tuple(cols)


def load_alternatives(path):
  """(reading, expected) -> [other right answers] from alternatives.tsv."""
  alternatives = {}
  for line in path.read_text(encoding='utf-8').splitlines() if path.exists() else []:
    if line.strip() and not line.startswith('#'):
      cols = line.split(T)
      if len(cols) >= 3 and all(cols[:3]):
        alternatives.setdefault((cols[0], cols[1]), []).append(cols[2])
  return alternatives


def add_alternatives(items, alternatives):
  """Takes the other right answers into the items that expect one spelling."""
  for item in items:
    if item['command'] == 'Conversion Expected' and item['source'] != 'ajimee':
      item['expected'] += [a for a in alternatives.get((item['key'], item['expected'][0]), [])
                           if a not in item['expected']]
  return items


def katakana_to_hiragana(text):
  return ''.join(chr(ord(c) - 0x60) if 'ァ' <= c <= 'ヶ' else c for c in text)


def romaji_for(reading):
  """The keys that type `reading`, punctuation included, or None."""
  out = []
  for part in re.split(r'([^ぁ-ゔー]+)', reading):
    if not part:
      continue
    if re.fullmatch(r'[ぁ-ゔー]+', part):
      keys = to_romaji(part)
      if keys is None:
        return None
      out.append(keys)
    elif all(c in PUNCTUATION for c in part):
      out.append(''.join(PUNCTUATION[c] for c in part))
    else:
      return None
  return ''.join(out)


def table_items(tables_dir):
  items = []
  for source in TABLES:
    path = tables_dir / f'{source}.tsv'
    if not path.exists():
      continue
    for line in path.read_text(encoding='utf-8').splitlines():
      parsed = parse_table_line(line)
      if not parsed:
        continue
      key, expected, command, rank = parsed
      items.append({
          'id': f'{source}|{key}|{command}|{expected}', 'source': source, 'key': key,
          'expected': [expected], 'command': command, 'context': '',
          'typed': rank == 0 and command in TYPED_COMMANDS,
          'short': len(key) <= SHORT})
  return items


def context_items(path):
  items = []
  for line in path.read_text(encoding='utf-8').splitlines() if path.exists() else []:
    parsed = parse_context_line(line)
    if not parsed:
      continue
    key, context, expected, command = parsed
    items.append({
        'id': f'{CONTEXT_SOURCE}|{key}|{command}|{expected}', 'source': CONTEXT_SOURCE,
        'key': key, 'expected': [expected], 'command': command, 'context': context,
        'typed': command in TYPED_COMMANDS, 'short': len(key) <= SHORT})
  return items


def ajimee_items(path):
  items = []
  for raw in json.loads(path.read_text(encoding='utf-8')):
    key = katakana_to_hiragana(raw['input'])
    items.append({
        'id': f"ajimee|{raw['index']}", 'source': 'ajimee', 'key': key,
        'expected': raw['expected_output'], 'command': 'Conversion Expected',
        'context': raw['context_text'], 'typed': True, 'short': len(key) <= SHORT})
  return items


def fetch_ajimee():
  if not AJIMEE_CACHE.exists():
    AJIMEE_CACHE.parent.mkdir(parents=True, exist_ok=True)
    print(f'fetching AJIMEE-Bench {AJIMEE_COMMIT[:12]}')
    with urllib.request.urlopen(AJIMEE_URL, timeout=60) as response:
      data = response.read()
    tmp = AJIMEE_CACHE.with_suffix('.part')
    tmp.write_bytes(data)
    tmp.replace(AJIMEE_CACHE)
  digest = hashlib.sha256(AJIMEE_CACHE.read_bytes()).hexdigest()
  if digest != AJIMEE_SHA256:
    AJIMEE_CACHE.unlink()
    sys.exit(f'AJIMEE-Bench data has sha256 {digest}, not the pinned {AJIMEE_SHA256}')
  return AJIMEE_CACHE


def judge(command, expected, actual):
  if command == 'Conversion Expected':
    return actual in expected
  if command == 'Conversion Not Expected':
    return actual not in expected
  if command == 'Conversion Match':
    return any(e in actual for e in expected)
  if command == 'Conversion Not Match':
    return all(e not in actual for e in expected)
  raise ValueError(command)


def edit_distance(a, b):
  row = list(range(len(b) + 1))
  for i, ca in enumerate(a, 1):
    prev, row[0] = row[0], i
    for j, cb in enumerate(b, 1):
      prev, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, prev + (ca != cb))
  return row[-1]


def min_cer(references, hypothesis):
  """AJIMEE-Bench's MinCER: the character error rate against the closest reference."""
  return min(edit_distance(r, hypothesis) / max(len(r), 1) for r in references)


# --- prepare -----------------------------------------------------------------

def prepare(args):
  trees = [Path(t) for t in args.trees.split(',')]
  if len(trees) != 2:
    sys.exit('--trees takes the base and the candidate root')
  out = Path(args.out)
  (out / 'tables').mkdir(parents=True)
  # Both trees are measured with the same items: every line either tree has, so
  # a test the candidate adds counts, and one it drops still does.
  for source in TABLES:
    lines, seen = [], set()
    for tree in trees:
      path = tree / TABLE_DIR / f'{source}.tsv'
      if not path.exists() and source in OLD_TABLE_NAMES:
        path = tree / TABLE_DIR / f'{OLD_TABLE_NAMES[source]}.tsv'
      for line in path.read_text(encoding='utf-8').splitlines() if path.exists() else []:
        if line not in seen and parse_table_line(line):
          seen.add(line)
          lines.append(line)
    if lines:
      (out / 'tables' / f'{source}.tsv').write_text('\n'.join(lines) + '\n', encoding='utf-8')
  # The same for the short phrases with a sentence before them; where both
  # have a phrase with another sentence, the candidate's is measured.
  by_item = {}
  for tree in trees:
    path = tree / CONTEXT_TABLE
    for line in path.read_text(encoding='utf-8').splitlines() if path.exists() else []:
      parsed = parse_context_line(line)
      if parsed:
        key, _, expected, command = parsed
        by_item[(key, command, expected)] = line
  lines = list(by_item.values())
  if lines:
    (out / 'tables' / f'{CONTEXT_SOURCE}.tsv').write_text('\n'.join(lines) + '\n',
                                                          encoding='utf-8')
  items = table_items(out / 'tables') + context_items(out / 'tables' / f'{CONTEXT_SOURCE}.tsv')
  add_alternatives(items, load_alternatives(ALTERNATIVES))
  if not args.no_ajimee:
    items += ajimee_items(fetch_ajimee())
  (out / 'items.json').write_text(json.dumps(items, ensure_ascii=False, indent=1), encoding='utf-8')
  # The scenarios are the base's: what the candidate must keep doing.
  changed = []
  base, candidate = (scenarios_of(tree) for tree in trees[:2])
  for name in ('session.json', 'editor.json'):
    shutil.copy(base / name, out / name)
    if (candidate / name).read_bytes() != (base / name).read_bytes():
      changed.append(name)
  (out / 'meta.json').write_text(json.dumps({'scenarios_changed_by_candidate': changed}))
  print(f'{len(items)} items')


def scenarios_of(tree):
  """The scenario folder of the revision in tree."""
  return tree / SCENARIOS if (tree / SCENARIOS).is_dir() else tree / OLD_SCENARIOS


# --- run ---------------------------------------------------------------------

def record_measurement(results, item_id, result, suite):
  # Upstream labels can differ for the same test. Count it once, but never
  # let a later reading silently overwrite contrary evidence.
  if item_id in results and results[item_id] != result:
    sys.exit(f'{suite}: inconsistent duplicate result in {item_id.split("|")[0]}')
  results[item_id] = result


def run_table(inputs, bin_dir, out):
  """Mozc's own measure: the converter's first candidate, no typing involved."""
  binary = bin_dir / 'converter/quality_regression_main'
  data = bin_dir / 'data_manager/oss/mozc.data'
  items = [i for i in load_items(inputs) if i['source'] != 'ajimee']
  results = {}
  for source in TABLES:
    path = inputs / 'tables' / f'{source}.tsv'
    wanted = [i for i in items if i['source'] == source]
    if not wanted:
      continue
    p = subprocess.run([str(binary), f'--test_files={path}', f'--data_file={data}',
                        '--data_type=oss', '--engine_type=desktop'],
                       capture_output=True, text=True, timeout=1800, check=False)
    lines = [l for l in p.stdout.splitlines() if l.startswith(('OK:', 'FAILED:'))]
    if p.returncode or len(lines) != len(wanted):
      (out / f'table_{source}.log').write_text(p.stdout + p.stderr)
      sys.exit(f'quality_regression_main failed on {source} (exit {p.returncode}, '
               f'{len(lines)} of {len(wanted)} results); see {out}/table_{source}.log')
    for item, line in zip(wanted, lines):
      cols = line.split(T)
      if cols[1] != item['key']:
        sys.exit(f'quality_regression_main answered {cols[1]} for {item["key"]}')
      # Another right answer (alternatives.tsv) counts as Mozc's own OK does.
      ok = cols[0] == 'OK:' or (item['command'] == 'Conversion Expected' and
                                cols[2] in item['expected'])
      record_measurement(results, item['id'], {'ok': ok, 'actual': cols[2]}, 'table')
  return results


def typed_scenario(item, romaji, zenz, zenz_config=None):
  """Types the reading after its left context, waits for Zenz if it is on,
  presses Return. The checks only record what was seen: the reading composed
  and the text committed."""
  steps = [{'insert': item['context']}] if item['context'] else []
  steps += [{'type': romaji}, {'check': {'reading': item['key']}, 'label': 'typed'}]
  config = {**TYPED_CONFIG, 'zenz': zenz, **((zenz_config or {}) if zenz else {})}
  if not config['live_conversion']:
    # Without live conversion, Space converts and Return commits the conversion.
    steps += [{'key': 'Space'}]
  if zenz:
    # Return once Zenz has answered, so that the result does not depend on how
    # fast the machine is.
    steps += [{'wait_zenz': 15}, {'check': {'zenz_settled': True}, 'label': 'zenz'}]
  steps += [{'key': 'Enter'}, {'check': {'committed': item['expected'][0]}, 'label': 'commit'}]
  # Without Zenz the scenario needs nothing: requires lists only what it needs.
  return {**({'requires': ['zenz']} if zenz else {}), 'config': config, 'steps': steps}


def typed_cases(items):
  cases, excluded = {}, {}
  for item in items:
    if not item['typed']:
      continue
    romaji = romaji_for(item['key'])
    if romaji is None:
      excluded[item['id']] = {'skip': 'cannot be typed with the default romaji table'}
    else:
      cases[f't{len(cases):04d}'] = (item, romaji)
  return cases, excluded


def typed_plan(inputs, names):
  return {'sha256': hashlib.sha256((inputs / 'items.json').read_bytes()).hexdigest(),
          'required': dict.fromkeys(names, True)}


def run_typed(inputs, bin_dir, out, jobs, zenz_runtime, zenz_config=None):
  """Types each reading as romaji with live conversion on, presses Return and
  compares the commit, through verify.zsh's session checker. With a Zenz
  runtime, Zenz is on (its correction is made in the session; the input
  controller only reports the context and sends the callbacks that the
  checker sends here)."""
  names, results = typed_cases(load_items(inputs))
  scenarios = [{'name': name, **typed_scenario(item, romaji, bool(zenz_runtime), zenz_config)}
               for name, (item, romaji) in names.items()]
  work = out / ('typed_zenz' if zenz_runtime else 'typed')
  work.mkdir(parents=True)
  (work / 'scenarios.json').write_text(json.dumps(scenarios, ensure_ascii=False), encoding='utf-8')
  command = [sys.executable, '-I', str(ROOT / 'tools/titiq_verify/session_matrix.py'),
             f'--binary={bin_dir / "session/session_handler_main"}',
             f'--scenarios={work / "scenarios.json"}', f'--out={work / "out"}', f'--jobs={jobs}']
  if zenz_runtime:
    command.append(f'--zenz_runtime={zenz_runtime}')
  checked_run(work.name, command, work / 'stdout.txt', typed_plan(inputs, names),
              {'jobs': jobs, 'zenz_config': zenz_config})
  for name, (item, romaji) in names.items():
    path = work / 'out' / name / 'result.json'
    if not path.exists():
      sys.exit(f'no result for {name} ({item["key"]}); see {work}/stdout.txt')
    result = json.loads(path.read_text(encoding='utf-8'))
    if result['status'] == 'SKIP':
      sys.exit(f'{name} was skipped: {result["reason"]}')
    checks = {c['what'].split(':')[0]: c for c in result['checks']}
    if 'commit' not in checks:
      sys.exit(f'{name} ({item["key"]}) did not run: {result["reason"]}')
    reading = checks['typed']['detail']
    actual = checks['commit']['detail']
    # Digits and punctuation are composed full width.
    if unicodedata.normalize('NFKC', reading) != unicodedata.normalize('NFKC', item['key']):
      measurement = {'skip': f'typing {romaji} composed {reading}'}
    elif zenz_runtime and not checks['zenz']['ok']:
      # Zenz timed out (the machine was busy): this is not a measure of Zenz.
      measurement = {'skip': f'Zenz did not answer: {checks["zenz"]["detail"]}', 'actual': actual}
    else:
      measurement = {'ok': judge(item['command'], item['expected'], actual), 'actual': actual}
      if zenz_runtime:
        measurement['zenz'] = checks['zenz']['detail']
    record_measurement(results, item['id'], measurement, work.name)
  return results


def scenario_plan(inputs, kind, zenz):
  """Expand the common input before launching a checker, including expected skips."""
  required = {}
  data = (inputs / f'{kind}.json').read_bytes()
  for case in expand_variants(json.loads(data)):
    name = case['name']
    if name in required:
      sys.exit(f'{kind}: duplicate {name} in scenario plan')
    required[name] = zenz or 'zenz' not in case.get('requires', [])
  if not required:
    sys.exit(f'{kind}: empty scenario plan')
  return {'sha256': hashlib.sha256(data).hexdigest(), 'required': required}


def coverage_errors(kind, required, rows, code, directory):
  """The checkers return 1 for completed runs with FAIL, 0 otherwise."""
  errors = []
  if kind == 'editor' and (code == 4 or (directory / 'scenarios_editor/.safety-stop').exists()):
    errors.append('LiveEditor window safety stop')
  expected_exit = 1 if any(status == 'FAIL' for status, _ in rows) else 0
  if code != expected_exit:
    errors.append(f'unexpected exit {code}')
  seen = set()
  for status, name in rows:
    if status not in ('PASS', 'FAIL', 'SKIP') and not (
        kind == 'editor' and status in ('KNOWN', 'FIXED')):
      errors.append(f'invalid status {status} for {name}')
    if name in seen:
      errors.append(f'duplicate {name}')
    seen.add(name)
    if name not in required:
      errors.append(f'unexpected {name}')
    elif status == 'SKIP' and required[name]:
      errors.append(f'skipped {name}')
    elif status != 'SKIP' and not required[name]:
      errors.append(f'expected skip for {name}')
  errors.extend(f'missing {name}' for name in required if name not in seen)
  return errors


def checked_run(kind, command, log, plan, options):
  """Keep every observed row before indexing by name, even on abnormal exit."""
  try:
    p = subprocess.run(command, capture_output=True, text=True, timeout=6 * 3600, check=False)
    output, code = p.stdout, p.returncode
    log.write_text(output + p.stderr)
  except subprocess.TimeoutExpired as e:
    output, code = (e.stdout or b'').decode(errors='replace'), 'timeout'
    log.write_text(output + (e.stderr or b'').decode(errors='replace'))
  rows = re.findall(r'^(PASS|FAIL|KNOWN|FIXED|SKIP) (\S+)', output, re.M)
  errors = coverage_errors(kind, plan['required'], rows, code, log.parent)
  evidence = {'options': options, 'plan': plan, 'rows': rows, 'exit': code, 'errors': errors}
  path = log.with_suffix('.json')
  path.write_text(json.dumps(evidence, ensure_ascii=False, indent=1))
  if errors:
    sys.exit(f'{kind} incomplete: {"; ".join(errors)}; see {path}')
  return rows


def scenario_results(kind, rows):
  return {f'{kind}|{name}': ({'skip': 'no Zenz runtime'} if status == 'SKIP' else
                             {'ok': status in ('PASS', 'FIXED'), 'actual': status})
          for status, name in rows}


def unique_fields(pairs):
  result = {}
  for key, value in pairs:
    if key in result:
      raise ValueError('duplicate JSON field')
    result[key] = value
  return result


def saved_object(path):
  try:
    data = json.loads(path.read_text(encoding='utf-8'), object_pairs_hook=unique_fields)
    if not isinstance(data, dict):
      raise ValueError('expected a JSON object')
    return data
  except (OSError, ValueError) as error:
    sys.exit(f'{path}: unreadable comparison data: {error}')


def checked_evidence(kind, path, evidence, plan):
  if plan != evidence.get('plan'):
    sys.exit(f'{path}: scenario plan changed')
  rows = evidence.get('rows')
  if not isinstance(rows, list) or not all(
      isinstance(row, list) and len(row) == 2 and all(isinstance(v, str) for v in row)
      for row in rows):
    sys.exit(f'{path}: invalid result rows')
  errors = coverage_errors(kind, plan['required'], rows, evidence.get('exit'), path.parent)
  if errors or evidence.get('errors') != []:
    sys.exit(f'{path}: {"; ".join(errors) or "incomplete evidence"}')
  return rows


def check_measurements(side, suite, results, ids):
  if not isinstance(results, dict) or set(results) != ids:
    sys.exit(f'{side}: missing or unexpected {suite} results')
  for result in results.values():
    if isinstance(result, dict):
      if isinstance(result.get('ok'), bool) and isinstance(result.get('actual'), str):
        continue
      if suite != 'table' and isinstance(result.get('skip'), str) and 'ok' not in result:
        continue
    sys.exit(f'{side}: invalid {suite} result')


def load_revision(inputs, side, items):
  """Check each revision against the common inputs before comparing the pair."""
  suites = saved_object(side / 'results.json')
  session = saved_object(side / 'scenarios_session.json')
  options = session.get('options')
  if (not isinstance(options, dict) or not isinstance(options.get('editor'), bool)
      or not isinstance(options.get('zenz'), bool) or options.get('jobs') not in range(1, 9)):
    sys.exit(f'{side}: invalid scenario options')
  expected = {}
  for kind in ('session', 'editor'):
    if kind == 'editor' and not options['editor']:
      continue
    plan = scenario_plan(inputs, kind, options['zenz'])
    path = side / f'scenarios_{kind}.json'
    evidence = session if kind == 'session' else saved_object(path)
    if evidence.get('options') != options:
      sys.exit(f'{path}: inconsistent scenario scope')
    rows = checked_evidence(kind, path, evidence, plan)
    expected.update(scenario_results(kind, rows))
  results = suites.get('scenarios')
  if not isinstance(results, dict):
    sys.exit(f'{side}: invalid scenarios')
  for name in sorted(set(results) | set(expected)):
    if name not in expected or results.get(name) != expected[name]:
      sys.exit(f'{side}: missing or inconsistent scenario {name}')

  table_ids = {it['id'] for it in items if it['source'] in TABLES}
  if table_ids or 'table' in suites:
    check_measurements(side, 'table', suites.get('table'), table_ids)
  typed_ids = {it['id'] for it in items if it['typed']}
  names, _ = typed_cases(items)
  plan = typed_plan(inputs, names)
  scope = dict(options)
  for kind in ('typed', 'typed_zenz'):
    if kind == 'typed_zenz' and not options['zenz']:
      if kind in suites:
        sys.exit(f'{side}: unexpected {kind} suite')
      continue
    if not typed_ids and kind not in suites:
      continue
    check_measurements(side, kind, suites.get(kind), typed_ids)
    path = side / kind / 'stdout.json'
    evidence = saved_object(path)
    settings = evidence.get('options')
    if (not isinstance(settings, dict) or settings.get('jobs') != options['jobs']
        or 'zenz_config' not in settings):
      sys.exit(f'{path}: invalid scope')
    checked_evidence(kind, path, evidence, plan)
    scope[kind] = settings['zenz_config']
  return suites, scope


def run_scenarios(inputs, bin_dir, out, editor, zenz_runtime, jobs):
  """The verify.zsh scenarios: what Titiq already promises to do."""
  results = {}
  session = [sys.executable, '-I', str(ROOT / 'tools/titiq_verify/session_matrix.py'),
             f'--binary={bin_dir / "session/session_handler_main"}',
             f'--scenarios={inputs / "session.json"}', f'--out={out / "scenarios_session"}',
             f'--jobs={jobs}']
  if zenz_runtime:
    session.append(f'--zenz_runtime={zenz_runtime}')
  runs = [('session', session)]
  if editor:
    runs.append(('editor', [str(bin_dir / 'mac/live_editor_qa'), f'--scenarios={inputs / "editor.json"}',
                            f'--out={out / "scenarios_editor"}', f'--zenz_runtime={zenz_runtime}',
                            f'--jobs={jobs}']))
  options = {'zenz': bool(zenz_runtime), 'editor': editor, 'jobs': jobs}
  plans = {kind: scenario_plan(inputs, kind, options['zenz']) for kind, _ in runs}
  for kind, command in runs:
    rows = checked_run(kind, command, out / f'scenarios_{kind}.txt', plans[kind], options)
    results.update(scenario_results(kind, rows))
  return results


def load_items(inputs):
  return json.loads((inputs / 'items.json').read_text(encoding='utf-8'))


def run(args):
  inputs, bin_dir, out = Path(args.inputs), Path(args.bin), Path(args.out)
  out.mkdir(parents=True)
  suites = {'table': run_table(inputs, bin_dir, out)}
  suites['typed'] = run_typed(inputs, bin_dir, out, args.jobs, '')
  if args.zenz_runtime:
    zenz_config = {}
    for pair in filter(None, args.zenz_config.split(',')):
      name, _, value = pair.partition('=')
      zenz_config[name] = value not in ('0', 'false', '')
    suites['typed_zenz'] = run_typed(inputs, bin_dir, out, args.jobs, args.zenz_runtime,
                                     zenz_config)
  suites['scenarios'] = run_scenarios(inputs, bin_dir, out, args.live_editor, args.zenz_runtime,
                                      args.jobs)
  (out / 'results.json').write_text(json.dumps(suites, ensure_ascii=False, indent=1), encoding='utf-8')
  for name, results in suites.items():
    measured = [r for r in results.values() if 'ok' in r]
    print(f'{name}: {sum(r["ok"] for r in measured)}/{len(measured)} pass, '
          f'{len(results) - len(measured)} left out')


# --- report ------------------------------------------------------------------

SUITE_TITLES = {
    'table': "Mozc's table (converter, first candidate)",
    'typed': 'Typed, then Return (Zenz off)',
    'typed_zenz': 'Typed, then Return once Zenz answered (Zenz on)',
    'scenarios': 'verify.zsh scenarios (base tree)',
}


def load_accepted(path):
  """(key, expected) -> (accepted output, reason) from accepted.tsv."""
  accepted = {}
  if path and Path(path).exists():
    for line in Path(path).read_text(encoding='utf-8').splitlines():
      if line.strip() and not line.startswith('#'):
        cols = line.split(T)
        if len(cols) >= 4:
          accepted[(cols[0], cols[1])] = (cols[2], cols[3])
  return accepted


def item_key(item_id):
  """The (key, expected) an accepted.tsv line names: a reading and its expected
  conversion, or a scenario (session|name, editor|name) and "-"."""
  parts = item_id.split('|')
  if parts[0] in ('session', 'editor'):
    return item_id, '-'
  if parts[0] == 'ajimee':
    return item_id, '-'
  if parts[0] == CONTEXT_SOURCE:
    # Apart from the same phrase alone: accepting one does not accept the other.
    return f'{CONTEXT_SOURCE}|{parts[1]}', parts[3]
  return parts[1], parts[3]


def rate(results, ids):
  measured = [i for i in ids if 'ok' in results.get(i, {})]
  ok = sum(results[i]['ok'] for i in measured)
  return ok, len(measured)


def pct(ok, n):
  return f'{ok}/{n} ({100 * ok / n:.1f}%)' if n else '-'


def ajimee_scores(results, items, ids):
  measured = [i for i in ids if 'ok' in results.get(i, {})]
  if not measured:
    return '-'
  acc = sum(results[i]['ok'] for i in measured) / len(measured)
  cer = sum(min_cer(items[i]['expected'], results[i]['actual']) for i in measured) / len(measured)
  return f'Acc@1 {100 * acc:.1f}%, MinCER {100 * cer:.2f}% (n={len(measured)})'


def compare(items, base, cand, accepted):
  """Sorts every item measured on both sides into what changed."""
  rows = []
  for suite in SUITE_TITLES:
    if suite not in base or suite not in cand:
      continue
    for item_id in sorted(set(base[suite]) | set(cand[suite])):
      b, c = base[suite].get(item_id, {}), cand[suite].get(item_id, {})
      if 'ok' not in b or 'ok' not in c:
        continue
      if b['ok'] == c['ok'] and b['actual'] == c['actual']:
        continue
      kind = ('fixed' if c['ok'] and not b['ok'] else 'broken' if b['ok'] and not c['ok']
              else 'changed')
      source = item_id.split('|')[0] if suite == 'scenarios' else items[item_id]['source']
      acc = accepted.get(item_key(item_id))
      if kind == 'broken' and acc and acc[0] == c['actual']:
        kind = 'accepted'
      rows.append({'suite': suite, 'id': item_id, 'kind': kind, 'source': source,
                   'base': b['actual'], 'candidate': c['actual'], 'reason': acc[1] if acc else ''})
  return rows


def breaks(rows):
  """Splits the unaccepted breaks by how they count: (blocking, held-out, other).

  Each break counts by itself. A fix elsewhere never makes up for it.
  """
  blocking, heldout, other = [], [], []
  for r in rows:
    if r['kind'] != 'broken':
      continue
    if r['suite'] == 'scenarios' or r['source'] in BLOCKING_SOURCES:
      blocking.append(r)
    elif r['source'] == HELDOUT:
      heldout.append(r)
    else:
      other.append(r)
  return blocking, heldout, other


def verdict(rows):
  blocking, heldout, other = breaks(rows)
  reasons = []
  if blocking:
    reasons.append(f'{len(blocking)} break(s) of the regression set, Titiq\'s own '
                   'misconversions or the scenarios')
  if heldout:
    reasons.append(f'{len(heldout)} break(s) of the held-out set (items not shown)')
  if reasons:
    return 'HOLD', reasons
  if other:
    return 'REVIEW', [f'{len(other)} other break(s) to read one by one']
  if any(r['kind'] == 'fixed' for r in rows):
    return 'ADOPT', ['fixes only, no unaccepted break']
  return 'NO CHANGE', ['no unaccepted regression or fix; check output differences below']


def correction_effects(suites):
  """Pair the same check with Zenz off and on. Never expose held-out text."""
  results = {}
  for key, off in suites['typed'].items():
    on = suites['typed_zenz'][key]
    if on.get('skip', '').startswith('Zenz did not answer'):
      effect = 'timeout'
    elif 'skip' in off or 'skip' in on:
      effect = 'excluded'
    elif off['ok'] == on['ok']:
      effect = 'same score'
    else:
      effect = 'improved' if on['ok'] else 'worsened'
    results[key] = effect
  return results


def correction_report(base, cand, scope):
  if not scope['zenz']:
    return ['Zenz effect not measured (no model).']
  if 'typed_zenz' not in scope:
    return ['Zenz effect not measured (no typed items).']
  defaults = {**TYPED_CONFIG, 'zenz': True}
  config = scope['typed_zenz']
  if scope.get('typed') or not isinstance(config, dict) or {**defaults, **config} != defaults:
    return ['Zenz effect not isolated (other settings differ).']

  def summary(counts):
    return (f"{counts['improved']} improved, {counts['worsened']} worsened, "
            f"{counts['same score']} same score")

  before, after = correction_effects(base), correction_effects(cand)
  lines = ['Zenz effect on typed checks (off -> on)']
  for name, results in [('base', before), ('candidate', after)]:
    counts = Counter(results.values())
    lines.append(f"  {name}: {summary(counts)}, {counts['timeout']} timed out, "
                 f"{counts['excluded']} otherwise excluded")
  # When coverage differs, compare like with like as well.
  common = [key for key in before if {before[key], after[key]}.isdisjoint({'timeout', 'excluded'})]
  if len(common) != len(before):
    scores = [summary(Counter(results[key] for key in common)) for results in (before, after)]
    lines.append(f'  Shared checks ({len(common)}/{len(before)}): {scores[0]} -> {scores[1]}')
  return lines


def require_coverage(base, cand):
  # A stable exclusion (e.g. romaji unsupported on both revisions) is
  # different from a missing answer, even if both scorers timed out.
  for suite in ('typed', 'typed_zenz'):
    if not base.get(suite) or base[suite].keys() != cand.get(suite, {}).keys():
      sys.exit(f'incomplete {suite} coverage')
    for key, result in base[suite].items():
      skip = result.get('skip')
      if skip != cand[suite][key].get('skip') or (skip and skip.startswith('Zenz did not answer')):
        sys.exit(f'{suite}: different exclusions or missing AI response')


def report(args):
  inputs = Path(args.inputs)
  all_items = load_items(inputs)
  base, scope = load_revision(inputs, Path(args.base), all_items)
  cand, candidate_scope = load_revision(inputs, Path(args.candidate), all_items)
  if scope != candidate_scope:
    sys.exit('scenario scope differs between base and candidate')
  if getattr(args, 'quality', False):
    require_coverage(base, cand)
  items = {i['id']: i for i in all_items}
  meta = saved_object(inputs / 'meta.json')
  rows = compare(items, base, cand, load_accepted(args.accepted))
  decision, reasons = verdict(rows)
  out = []
  w = out.append
  w(f'Titiq evaluation  base {args.base_name}  ->  candidate {args.candidate_name}')
  w('')
  w(f'VERDICT {decision}: ' + '; '.join(reasons))
  if not scope['editor']:
    w('LiveEditor excluded (--live-editor not selected).')
  for name, result in base['scenarios'].items():
    if 'skip' in result:
      w(f'Excluded {name} on both sides: {result["skip"]}.')
  if meta['scenarios_changed_by_candidate']:
    w('The candidate changes ' + ', '.join(meta['scenarios_changed_by_candidate']) +
      ': the scenarios measured are the base\'s.')
  w('')
  w('Main measure: short phrases (up to %d kana) typed and committed with Return' % SHORT)
  # The sentence before reaches Zenz; Mozc takes it only as far as its
  # history does (a sentence that ends in kana or punctuation not at all), so
  # the phrases after it are shown with Zenz on.
  for label, sources, suites in (
      ('Alone', ('oss', 'regression', 'titiq'), ('typed', 'typed_zenz')),
      ('After a sentence before them (short_context.tsv)', (CONTEXT_SOURCE,), ('typed_zenz',))):
    ids = [i for i, it in items.items() if it['short'] and it['source'] in sources]
    lines = [f'    {SUITE_TITLES[suite]}: {pct(*rate(base[suite], ids))} -> '
             f'{pct(*rate(cand[suite], ids))}'
             for suite in suites
             if suite in base and suite in cand and any(i in base[suite] for i in ids)]
    if lines:
      w(f'  {label}')
      out.extend(lines)
  w('')
  out.extend(correction_report(base, cand, scope))
  w('')
  w('By suite and set (base -> candidate)')
  for suite, title in SUITE_TITLES.items():
    if suite not in base or suite not in cand:
      continue
    w(f'  {title}')
    if suite == 'scenarios':
      ids = list(base[suite])
      w(f'    {"scenarios":<16} {pct(*rate(base[suite], ids))} -> {pct(*rate(cand[suite], ids))}')
      continue
    for source in TABLES + [CONTEXT_SOURCE, 'ajimee']:
      ids = [i for i, it in items.items() if it['source'] == source]
      if not any(i in base[suite] for i in ids):
        continue
      if source == 'ajimee':
        for label, ctx in (('no context', False), ('with context', True)):
          sub = [i for i in ids if bool(items[i]['context']) == ctx]
          note = ''
          w(f'    AJIMEE {label}{note}: {ajimee_scores(base[suite], items, sub)} -> '
            f'{ajimee_scores(cand[suite], items, sub)}')
      else:
        w(f'    {source:<16} {pct(*rate(base[suite], ids))} -> {pct(*rate(cand[suite], ids))}')
    left_out = sum('skip' in r for r in cand[suite].values())
    if left_out:
      w(f'    ({left_out} left out in candidate, including any timeouts)')
  for suite, side in (('typed_zenz', base), ('typed_zenz', cand)):
    unanswered = sum(1 for r in side.get(suite, {}).values()
                     if r.get('skip', '').startswith('Zenz did not answer'))
    if unanswered:
      w(f'  Zenz timed out on {unanswered} {"base" if side is base else "candidate"} item(s), '
        'left out: the machine was busy (try fewer --jobs).')
  w('')
  in_context = [r for r in rows if r['source'] == CONTEXT_SOURCE]
  if in_context:
    w(f'After a sentence before them: {sum(r["kind"] == "fixed" for r in in_context)} fixed, '
      f'{sum(r["kind"] == "broken" for r in in_context)} broken (listed below)')
    w('')
  heldout = [r for r in rows if r['source'] == HELDOUT]
  if heldout:
    counts = Counter(r['kind'] for r in heldout)
    w('Held-out: ' + ', '.join(f'{counts[kind]} {kind}' for kind in
                               ('fixed', 'broken', 'accepted', 'changed')) + ' (items not shown)')
    w('')
  # Only what may be shown: the held-out set is left out before any list.
  shown = [r for r in rows if r['source'] != HELDOUT]
  blocking, _, other = breaks(shown)
  sections = [
      ('Blocking breaks', blocking),
      ('Other breaks', other),
      ('Accepted breaks (accepted.tsv)', [r for r in shown if r['kind'] == 'accepted']),
      ('Fixed', [r for r in shown if r['kind'] == 'fixed']),
      ('Output changed, result the same', [r for r in shown if r['kind'] == 'changed']),
  ]
  for title, chosen in sections:
    if not chosen:
      continue
    w(f'{title} ({len(chosen)})')
    for r in chosen:
      if r['suite'] == 'scenarios':
        w(f'  [scenarios] {r["id"]}: {r["base"]} -> {r["candidate"]}')
        continue
      it = items[r['id']]
      want = ' | '.join(it['expected'])
      if it['command'] != 'Conversion Expected':
        want = f'{it["command"]}: {want}'
      w(f'  [{r["suite"]}/{r["source"]}] {it["key"]}: {r["base"]} -> {r["candidate"]}  (want {want})'
        + (f'  accepted: {r["reason"]}' if r['reason'] else ''))
    w('')
  text = '\n'.join(out).rstrip() + '\n'
  Path(args.out).write_text(text, encoding='utf-8')
  print(text, end='')
  return 0 if decision in ('ADOPT', 'NO CHANGE') else 1


# --- add ---------------------------------------------------------------------

def add(args):
  reading, expected = args.reading, args.expected
  if not re.fullmatch(r'[ぁ-ゔー、。・「」]+', reading):
    sys.exit('the reading is written in hiragana')
  table_dir = ROOT / TABLE_DIR
  for source in TABLES:
    path = table_dir / f'{source}.tsv'
    for line in path.read_text(encoding='utf-8').splitlines() if path.exists() else []:
      parsed = parse_table_line(line)
      if parsed and parsed[0] == reading and parsed[1] == expected:
        sys.exit(f'already in {source}.tsv')
  heldout = int(hashlib.sha256(reading.encode()).hexdigest(), 16) % 5 == 0
  path = table_dir / f'{HELDOUT if heldout else "titiq"}.tsv'
  with path.open('a', encoding='utf-8') as f:
    f.write(f'titiq{T}{reading}{T}{expected}{T}Conversion Expected\n')
  print(f'added to {path.name}' + (' (held out: never tune on it)' if heldout else ''))
  if not heldout and len(reading) <= SHORT:
    print(f'a short phrase: also give it a sentence before it in {CONTEXT_TABLE}')


def main():
  ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
  sub = ap.add_subparsers(dest='command', required=True)
  p = sub.add_parser('prepare')
  p.add_argument('--trees', required=True)
  p.add_argument('--out', required=True)
  p.add_argument('--no-ajimee', action='store_true')
  p = sub.add_parser('run')
  p.add_argument('--inputs', required=True)
  p.add_argument('--bin', required=True)
  p.add_argument('--out', required=True)
  p.add_argument('--live-editor', action='store_true')
  p.add_argument('--zenz-runtime', default='')
  p.add_argument('--zenz-config', default='')
  p.add_argument('--jobs', type=int, default=4)
  p = sub.add_parser('report')
  p.add_argument('--quality', action='store_true')
  p.add_argument('--inputs', required=True)
  p.add_argument('--base', required=True)
  p.add_argument('--candidate', required=True)
  p.add_argument('--base-name', default='base')
  p.add_argument('--candidate-name', default='candidate')
  p.add_argument('--accepted', default=str(HERE / 'accepted.tsv'))
  p.add_argument('--out', required=True)
  p = sub.add_parser('add')
  p.add_argument('reading')
  p.add_argument('expected')
  args = ap.parse_args()
  if args.command == 'run' and args.live_editor and not args.zenz_runtime:
    ap.error('--live-editor needs --zenz-runtime')
  if args.command == 'run' and not 1 <= args.jobs <= 8:
    ap.error('--jobs must be 1 to 8')
  try:
    return {'prepare': prepare, 'run': run, 'report': report, 'add': add}[args.command](args)
  except (OSError, ValueError) as error:
    if args.command not in ('run', 'report'):
      raise
    ap.error(str(error))
  except SystemExit as error:
    # Exit 1 is reserved for a completed comparison (HOLD or REVIEW).
    if args.command not in ('run', 'report') or not isinstance(error.code, str):
      raise
    print(error.code, file=sys.stderr)
    return 2


if __name__ == '__main__':
  sys.exit(main())
