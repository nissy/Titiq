#!/usr/bin/env python3
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Measures how often typing correction is offered, rightly and wrongly.

Phrases are cut from kana corpora (by default the Soseki stress-test
sentences, or --corpus=modern for the readings of the conversion evaluation
and regression sets, which are modern sentences), typed as romaji through
//session:session_handler_main with live conversion and suggestions on, and
never committed, so the empty temporary profile learns nothing. For each
phrase it records:

  - typed correctly: whether a correction was offered anyway (a false offer)
    in the suggestion window, or applied to the composition (a false fix);
  - typed with one synthetic key mistake (adjacent key, swapped keys, missing
    key, extra adjacent key): whether the correction offered restores the
    phrase, offers something else, or nothing is offered.

A phrase whose correct romaji does not reproduce its reading is left out.

  typo_measure.py --binary=<session_handler_main> --out=<dir>
                  [--corpus=soseki|modern|<file>,...] [--phrases=1000] [--seed=0] [--jobs=4]
"""
import argparse
import json
import math
import random
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

T = '\t'
ROOT = Path(__file__).resolve().parents[2]
CORPORA = {
    'soseki': [ROOT / 'src/data/test/stress_test/sentences.txt'],
    'modern': [ROOT / 'src/data/dictionary_oss/evaluation.tsv',
               ROOT / 'src/data/test/quality_regression_test/oss.tsv',
               ROOT / 'src/data/test/quality_regression_test/regression.tsv'],
}
CONFIG = [
    ('use_live_conversion', 'true'), ('use_zenz_live_correction', 'false'),
    ('use_history_suggest', 'true'), ('use_dictionary_suggest', 'true'),
    ('use_realtime_conversion', 'true'), ('learn_typing_corrections', 'true'),
]

ROWS = {
    'あいうえお': ['a', 'i', 'u', 'e', 'o'],
    'かきくけこ': ['ka', 'ki', 'ku', 'ke', 'ko'],
    'さしすせそ': ['sa', 'si', 'su', 'se', 'so'],
    'たちつてと': ['ta', 'ti', 'tu', 'te', 'to'],
    'なにぬねの': ['na', 'ni', 'nu', 'ne', 'no'],
    'はひふへほ': ['ha', 'hi', 'hu', 'he', 'ho'],
    'まみむめも': ['ma', 'mi', 'mu', 'me', 'mo'],
    'らりるれろ': ['ra', 'ri', 'ru', 're', 'ro'],
    'がぎぐげご': ['ga', 'gi', 'gu', 'ge', 'go'],
    'ざじずぜぞ': ['za', 'zi', 'zu', 'ze', 'zo'],
    'だぢづでど': ['da', 'di', 'du', 'de', 'do'],
    'ばびぶべぼ': ['ba', 'bi', 'bu', 'be', 'bo'],
    'ぱぴぷぺぽ': ['pa', 'pi', 'pu', 'pe', 'po'],
    'ぁぃぅぇぉ': ['xa', 'xi', 'xu', 'xe', 'xo'],
}
KANA = {k: r for row, rs in ROWS.items() for k, r in zip(row, rs)}
KANA.update({'や': 'ya', 'ゆ': 'yu', 'よ': 'yo', 'わ': 'wa', 'を': 'wo', 'ん': 'nn',
             'ゃ': 'xya', 'ゅ': 'xyu', 'ょ': 'xyo', 'ゎ': 'xwa', 'ゔ': 'vu', 'ー': '-'})
YOON = {'ゃ': 'ya', 'ゅ': 'yu', 'ょ': 'yo'}
SMALL_VOWEL = {'ぁ': 'a', 'ぃ': 'i', 'ぅ': 'u', 'ぇ': 'e', 'ぉ': 'o'}
# Two-kana spellings of the default romaji table.
PAIRS = {'ふぁ': 'fa', 'ふぃ': 'fi', 'ふぇ': 'fe', 'ふぉ': 'fo', 'てぃ': 'thi',
         'でぃ': 'dhi', 'うぃ': 'whi', 'うぇ': 'whe', 'しぇ': 'sye', 'ちぇ': 'tye',
         'じぇ': 'zye', 'ゔぁ': 'va', 'ゔぃ': 'vi', 'ゔぇ': 've', 'ゔぉ': 'vo'}
KEYBOARD = ['qwertyuiop', 'asdfghjkl', 'zxcvbnm']


def to_romaji(kana):
  out, i = [], 0
  while i < len(kana):
    pair = kana[i:i + 2]
    if pair in PAIRS:
      out.append(PAIRS[pair])
      i += 2
      continue
    c = kana[i]
    if c == 'っ':
      nxt = to_romaji(kana[i + 1:i + 3])[:1] if i + 1 < len(kana) else ''
      out.append(nxt if nxt and nxt not in 'aiueon-' else 'xtu')
      i += 1
      continue
    if c not in KANA:
      return None
    r = KANA[c]
    if i + 1 < len(kana) and kana[i + 1] in YOON and r.endswith('i') and len(r) >= 2:
      out.append(r[:-1] + YOON[kana[i + 1]])
      i += 2
      continue
    out.append(r)
    i += 1
  return ''.join(out)


def neighbours(letter):
  for r, row in enumerate(KEYBOARD):
    c = row.find(letter)
    if c < 0:
      continue
    near = [row[j] for j in (c - 1, c + 1) if 0 <= j < len(row)]
    for rr in (r - 1, r + 1):
      if 0 <= rr < len(KEYBOARD):
        near += [KEYBOARD[rr][j] for j in (c - 1, c) if 0 <= j < len(KEYBOARD[rr])]
    return near
  return []


def mistype(romaji, kind, rng):
  letters = [i for i, ch in enumerate(romaji) if ch.isalpha()]
  for _ in range(20):
    i = rng.choice(letters)
    if kind == 'adjacent':
      near = neighbours(romaji[i])
      if near:
        return romaji[:i] + rng.choice(near) + romaji[i + 1:]
    elif kind == 'swapped':
      if i + 1 < len(romaji) and romaji[i + 1].isalpha() and romaji[i] != romaji[i + 1]:
        return romaji[:i] + romaji[i + 1] + romaji[i] + romaji[i + 2:]
    elif kind == 'missing':
      return romaji[:i] + romaji[i + 1:]
    elif kind == 'extra':
      near = neighbours(romaji[i])
      if near:
        return romaji[:i + 1] + rng.choice(near) + romaji[i + 1:]
  return None


def corpus_lines(corpus):
  """Kana text of a corpus: whole lines, or the reading column of a .tsv."""
  for line in corpus.read_text().splitlines():
    if line.startswith('#'):
      continue
    if corpus.suffix == '.tsv':
      fields = line.split(T)
      if len(fields) < 2:
        continue
      line = fields[1]
    yield line


def phrases(corpora, count, seed):
  seen, found = set(), []
  for line in (line for corpus in corpora for line in corpus_lines(corpus)):
    for part in re.split(r'[^ぁ-ゔー]+', line):
      if 4 <= len(part) <= 16 and part not in seen and to_romaji(part):
        seen.add(part)
        found.append(part)
  random.Random(seed).shuffle(found)
  return found[:count]


def parse(raw):
  pre = re.search(r'^preedit \{\n(.*?)^\}', raw, re.M | re.S)
  keys, fixed = [], False
  for seg in re.findall(r'^  Segment \{\n(.*?)^  \}', pre[1], re.M | re.S) if pre else []:
    key = re.search(r'^    key: "([^"]*)"', seg, re.M)
    value = re.search(r'^    value: "([^"]*)"', seg, re.M)
    keys.append((key or value)[1] if (key or value) else '')
    fixed |= 'reading_correction_type: TYPING_CORRECTION' in seg
  # Only the suggestion window: the conversion candidates (all_candidate_words)
  # are shown after Space, where a guess has always been listed.
  window = re.search(r'^candidate_window \{\n(.*?)^\}', raw, re.M | re.S)
  offered = re.findall(r'description: "<打ち間違え: ([^>"]*)>"', window[1]) if window else []
  return {'reading': ''.join(keys), 'fixed': fixed, 'offered': offered}


def decode(text):
  return re.sub(r'((?:\\[0-7]{3})+)',
                lambda m: bytes(int(o, 8) for o in m[1].split('\\')[1:]).decode('utf-8', 'replace'),
                text)


def run_batch(batch, binary, work):
  """Types each (romaji) in a fresh context and returns parsed outputs."""
  lines = [f'SET_CONFIG{T}{k}{T}{v}' for k, v in CONFIG] + [f'SEND_KEY{T}ON']
  for romaji in batch:
    lines += [f'SEND_KEYS{T}{romaji}', 'SHOW_OUTPUT', 'RESET_CONTEXT', f'SEND_KEY{T}ON']
  work.mkdir(parents=True)
  tsv = work / 'input.tsv'
  tsv.write_text('\n'.join(lines) + '\n')
  profile = Path(tempfile.mkdtemp(prefix='profile-', dir=work))
  try:
    p = subprocess.run([str(binary), '--test', '--dictionary=oss', f'--profile={profile}',
                        f'--input={tsv}'], capture_output=True, text=True, timeout=3600)
  finally:
    shutil.rmtree(profile, ignore_errors=True)
  parts = re.split(r'goo\.gle/[a-z]+[ \t]*\n', p.stdout)[1:]
  if p.returncode or len(parts) != len(batch):
    (work / 'output.txt').write_text(p.stdout + p.stderr)
    sys.exit(f'session_handler_main failed (exit {p.returncode}, {len(parts)} of '
             f'{len(batch)} outputs); see {work}/output.txt')
  return [parse(decode(part)) for part in parts]


def upper95(k, n):
  """One-sided 95% upper bound of a rate (Clopper-Pearson; k=0 is 1-0.05^(1/n))."""
  if n == 0:
    return float('nan')
  if k == 0:
    return 1 - 0.05 ** (1 / n)
  lo, hi = k / n, 1.0
  for _ in range(60):
    mid = (lo + hi) / 2
    tail = sum(math.comb(n, i) * mid ** i * (1 - mid) ** (n - i) for i in range(k + 1))
    lo, hi = (mid, hi) if tail > 0.05 else (lo, mid)
  return hi


def main():
  ap = argparse.ArgumentParser()
  ap.add_argument('--binary', required=True)
  ap.add_argument('--out', required=True)
  ap.add_argument('--corpus', default='soseki')
  ap.add_argument('--phrases', type=int, default=1000)
  ap.add_argument('--seed', type=int, default=0)
  ap.add_argument('--jobs', type=int, default=4)
  args = ap.parse_args()
  out = Path(args.out)
  if out.exists():
    sys.exit(f'refusing to reuse {out}')
  corpora = [p for name in args.corpus.split(',') for p in CORPORA.get(name, [Path(name)])]
  rng = random.Random(args.seed)
  kinds = ['adjacent', 'swapped', 'missing', 'extra']
  cases = []  # (phrase, kind or None, romaji)
  for i, kana in enumerate(phrases(corpora, args.phrases, args.seed)):
    romaji = to_romaji(kana)
    cases.append((kana, None, romaji))
    kind = kinds[i % len(kinds)]
    typo = mistype(romaji, kind, rng)
    if typo and typo != romaji:
      cases.append((kana, kind, typo))
  jobs = max(1, args.jobs)
  batches = [cases[i::jobs] for i in range(jobs)]
  with ThreadPoolExecutor(max_workers=jobs) as pool:
    results = list(pool.map(
        lambda ib: run_batch([c[2] for c in ib[1]], args.binary, out / f'batch{ib[0]}'),
        enumerate(batches)))
  got = {}
  for batch, parsed in zip(batches, results):
    for case, res in zip(batch, parsed):
      got[case] = res

  verified = {kana for (kana, kind, _), res in got.items() if kind is None and res['reading'] == kana}
  correct = {'n': 0, 'offered': [], 'fixed': []}
  typos = {k: {'n': 0, 'right': 0, 'restored': [], 'wrong': [], 'none': 0, 'fixed': 0, 'same_reading': 0} for k in kinds}
  for (kana, kind, romaji), res in sorted(got.items(), key=lambda x: (x[0][0], x[0][1] or '')):
    if kana not in verified:
      continue
    if kind is None:
      correct['n'] += 1
      if res['offered']:
        correct['offered'].append({'reading': kana, 'romaji': romaji, 'offered': res['offered']})
      if res['fixed']:
        correct['fixed'].append({'reading': kana, 'romaji': romaji})
      continue
    t = typos[kind]
    if res['reading'] == kana:
      t['same_reading'] += 1  # The mistake did not change the reading.
      continue
    t['n'] += 1
    t['fixed'] += res['fixed']
    if kana in res['offered']:
      t['right'] += 1
      t['restored'].append({'reading': kana, 'typed': romaji})
    elif res['offered']:
      t['wrong'].append({'reading': kana, 'typed': romaji, 'offered': res['offered']})
    else:
      t['none'] += 1

  summary = {'corpus': args.corpus, 'phrases': len(verified), 'seed': args.seed,
             'correct': correct, 'typos': typos}
  (out / 'summary.json').write_text(json.dumps(summary, ensure_ascii=False, indent=1))
  n, k = correct['n'], len(correct['offered'])
  print(f'Correctly typed phrases: {n}')
  print(f'  correction offered anyway: {k} ({k / max(n, 1):.2%}, '
        f'95% upper bound {upper95(k, n):.2%})')
  print(f'  composition changed by a correction: {len(correct["fixed"])}')
  print('Phrases with one key mistake:')
  for kind in kinds:
    t = typos[kind]
    m = max(t['n'], 1)
    print(f'  {kind:8} n={t["n"]:4}  restored {t["right"] / m:6.1%}  '
          f'other offer {len(t["wrong"]) / m:6.1%}  nothing {t["none"] / m:6.1%}')
  print(f'Details: {out}/summary.json')


if __name__ == '__main__':
  main()
