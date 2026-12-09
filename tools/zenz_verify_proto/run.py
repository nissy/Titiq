#!/usr/bin/env python3
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""PROTOTYPE (zenz verify, not for the product).

Mozc converts; Zenz checks the sentence character by character (llama-server
with a grammar that allows only that sentence, n_probs for its own choice);
at the first confident disagreement the converter searches again with the
text up to there plus Zenz's character as a surface prefix. No IME involved.

  run.py --items=<items.json> --pr22=<results.json> --converter=<bin>
         --data=<mozc.data> --port=<llama-server port> --out=<dir> [--limit=N]
  run.py ... --scorer-socket=<path>   (instead of --port)

--scorer-socket checks through mozc_zenz_scorer built with
--define=zenz_embedded_llama=1: one decode of the prompt and the sentence in
the scorer's own process (zenz/zenz_wire_protocol.h, version 3).

--items and --pr22 are a compare.zsh run's inputs/items.json and the
candidate's results.json: the items measured are the short phrases and the
AJIMEE items that run measured with Zenz on, so the two compare one to one.
"""
import argparse
import json
import socket
import struct
import statistics
import subprocess
import sys
import time
import unicodedata
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / 'tools/mozcot_eval'))
import mozcot_eval  # noqa: E402  pylint: disable=wrong-import-position

LEFT_CONTEXT_CHARS = 24  # config zenz_live_correction_left_context_length
N_PROBS = 10
MAX_FIXES = 3
SHORT = 8


def katakana(s):
  return ''.join(chr(ord(c) + 0x60) if 'ぁ' <= c <= 'ゖ' else c for c in s)


def sanitize(s):
  return ''.join(' ' if c in '\t\r\n' else c for c in s
                 if not 0xEE00 <= ord(c) <= 0xEE0F and (ord(c) >= 0x20 or c in '\t\r\n'))


# How the text reaches Zenz; set from the command line.
PROMPT = {'mark_empty_context': True, 'context_chars': LEFT_CONTEXT_CHARS,
          'full_width_space': False}


def for_zenz(text):
  """llama-server drops half-width spaces: give them to Zenz in full width
  (one character for one, so positions stay)."""
  return text.replace(' ', '\u3000') if PROMPT['full_width_space'] else text


def prompt_for(key, context):
  ctx = for_zenz(sanitize(context)[-PROMPT['context_chars']:]) if context else ''
  mark = '\uee02' if ctx or PROMPT['mark_empty_context'] else ''
  return mark + ctx + '\uee00' + katakana(key) + '\uee01'


class Converter:
  def __init__(self, binary, data):
    self.p = subprocess.Popen([binary, f'--data_file={data}', '--data_type=oss'],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, text=True, encoding='utf-8')

  def convert(self, key, prefix='', keep=False):
    self.p.stdin.write(f'{key}\t{prefix}\t{"keep" if keep else ""}\n')
    self.p.stdin.flush()
    cols = self.p.stdout.readline().rstrip('\n').split('\t')
    return {'value': cols[0], 'applied': int(cols[1]), 'no_path': int(cols[2]),
            'unsupported': int(cols[3]), 'constrain_us': int(cols[4]),
            'total_us': int(cols[5]), 'selected': int(cols[6]), 'kept': int(cols[7])}


def is_end(b):
  return not b or b[:1] in (b'\n', b'\r') or (len(b) >= 3 and b[0] == 0xEE and b[1] == 0xB8
                                              and 0x80 <= b[2] <= 0x8F)


def tok_bytes(t):
  return bytes(t['bytes']) if t.get('bytes') is not None else t['token'].encode()


class Zenz:
  def __init__(self, port):
    self.url = f'http://127.0.0.1:{port}/completion'

  def verify(self, prompt, sentence):
    """Per position of `sentence`: its byte offset, the logprob of the
    sentence's own token and Zenz's top tokens."""
    body = {'prompt': prompt, 'n_predict': len(sentence) * 2 + 4, 'n_probs': N_PROBS,
            'temperature': 0.0, 'top_k': 1, 'cache_prompt': True,
            'grammar': 'root ::= ' + json.dumps(sentence, ensure_ascii=False)}
    req = urllib.request.Request(self.url, data=json.dumps(body).encode(),
                                 headers={'Content-Type': 'application/json'})
    t = time.perf_counter()
    with urllib.request.urlopen(req, timeout=60) as r:
      answer = json.load(r)
    wall = time.perf_counter() - t
    target = sentence.encode()
    steps, pos = [], 0
    total = sum(p['logprob'] for p in answer['completion_probabilities'])
    for p in answer['completion_probabilities']:
      b = tok_bytes(p)
      if is_end(b) and pos >= len(target):
        break
      steps.append({'pos': pos, 'bytes': b, 'logprob': p['logprob'],
                    'top': [(tok_bytes(a), a['logprob']) for a in p['top_logprobs']]})
      pos += len(b)
    if pos != len(target) or answer['content'] != sentence:
      raise RuntimeError(f'grammar run did not spell {sentence!r}: {answer["content"]!r}')
    timings = answer.get('timings', {})
    return steps, {'total': total, 'wall_ms': wall * 1000, 'prompt_ms': timings.get('prompt_ms', 0),
                   'predicted_ms': timings.get('predicted_ms', 0)}


WIRE_MAGIC = 0x315A4E5A
WIRE_VERSION_VERIFY = 3


def decode_token_info(data):
  """zenz/zenz_token_info.cc's encoding: [(bytes, logprob, [(bytes, logprob)])]."""
  pos = 3
  count = data[1] | (data[2] << 8)
  if data[0] != 1:
    raise RuntimeError('token info version')

  def entry():
    nonlocal pos
    size = data[pos]
    b = bytes(data[pos + 1:pos + 1 + size])
    lp = struct.unpack_from('<f', data, pos + 1 + size)[0]
    pos += 1 + size + 4
    return b, lp

  tokens = []
  for _ in range(count):
    b, lp = entry()
    alts = data[pos]
    pos += 1
    tokens.append((b, lp, [entry() for _ in range(alts)]))
  if pos != len(data):
    raise RuntimeError('token info trailing bytes')
  return tokens


class ScorerZenz:
  """Zenz through mozc_zenz_scorer's sentence check (one decode)."""

  def __init__(self, socket_path):
    self.path = socket_path
    self.generation = 0

  def request(self, prompt, sentence):
    self.generation += 1
    p, s = prompt.encode(), sentence.encode()
    msg = struct.pack('<IHHIIII', WIRE_MAGIC, WIRE_VERSION_VERIFY, 1, self.generation,
                      10000, 0, len(p)) + struct.pack('<I', len(s)) + p + s
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as c:
      c.settimeout(30)
      c.connect(self.path)
      c.sendall(msg)
      buf = b''
      while True:
        chunk = c.recv(65536)
        if not chunk:
          break
        buf += chunk
    (magic, version, kind, generation, status, latency, value_size,
     debug_size) = struct.unpack_from('<IHHIIIII', buf, 0)
    if magic != WIRE_MAGIC or generation != self.generation:
      raise RuntimeError('bad scorer response')
    if version != WIRE_VERSION_VERIFY:
      raise RuntimeError(f'scorer answered version {version}: '
                         f'{buf[28:28 + debug_size].decode(errors="replace")}')
    info_size = struct.unpack_from('<I', buf, 28)[0]
    at = 32 + value_size
    debug = buf[at:at + debug_size].decode(errors='replace')
    if status != 0:
      raise RuntimeError(f'scorer verify failed: {debug}')
    info = buf[at + debug_size:at + debug_size + info_size]
    fields = dict(kv.split('=') for kv in debug.split()[1:])
    return decode_token_info(info), latency, fields

  def verify(self, prompt, sentence):
    t = time.perf_counter()
    tokens, _, fields = self.request(prompt, sentence)
    wall = time.perf_counter() - t
    target = sentence.encode()
    steps, pos = [], 0
    for b, lp, top in tokens[:-1]:
      steps.append({'pos': pos, 'bytes': b, 'logprob': lp, 'top': top})
      pos += len(b)
    if pos != len(target):
      raise RuntimeError(f'scorer tokens do not spell {sentence!r}')
    # As llama-server's grammar run: the sentence's tokens, then the end.
    total = sum(s['logprob'] for s in steps) + tokens[-1][1]
    return steps, {'total': total, 'wall_ms': wall * 1000,
                   'prompt_ms': int(fields.get('decode_us', 0)) / 1000, 'predicted_ms': 0,
                   'reused': int(fields.get('reused', 0))}

  def digits_after(self, prompt, text):
    """As the grammar [0-9]* [^0-9] at temperature 0: the best token that is
    not the end, while it is a digit."""
    digits = ''
    for _ in range(12):
      tokens, _, _ = self.request(prompt, text + digits)
      best = next((b for b, _ in tokens[-1][2] if b), b'')
      ch = best.decode('utf-8', errors='ignore')
      if not (len(ch) == 1 and ch.isascii() and ch.isdigit()):
        break
      digits += ch
    return digits


def nfkc(b):
  return unicodedata.normalize('NFKC', b.decode('utf-8', errors='ignore'))


def _digits_after(self, prompt, text):
  """The digits Zenz writes next after `text`, greedily."""
  body = {'prompt': prompt + text, 'n_predict': 12, 'temperature': 0.0, 'top_k': 1,
          'cache_prompt': True, 'grammar': 'root ::= [0-9]* [^0-9]'}
  req = urllib.request.Request(self.url, data=json.dumps(body).encode(),
                               headers={'Content-Type': 'application/json'})
  with urllib.request.urlopen(req, timeout=60) as r:
    content = json.load(r)['content']
  digits = ''
  for c in content:
    if not (c.isascii() and c.isdigit()):
      break
    digits += c
  return digits


Zenz.digits_after = _digits_after


def continues(alt, rest):
  """Whether the token `alt` follows the rest of the sentence. Full and half
  width forms count as the same: the width is a setting, not a conversion."""
  if not alt:
    return False
  if rest.startswith(alt) or (alt.startswith(rest) and rest != b''):
    return True
  a = nfkc(alt)
  r = nfkc(rest[:len(alt) + 3])
  return bool(a) and r.startswith(a)


def first_disagreement(steps, sentence, threshold):
  """The first position where Zenz prefers, by `threshold` or more, a token
  that leaves the sentence: (byte offset, [(char, margin)] best first)."""
  target = sentence.encode()
  for s in steps:
    rest = target[s['pos']:]
    tops = [(b, lp) for b, lp in s['top'] if not is_end(b)]  # no EOS mid-sentence
    if not tops:
      continue
    if continues(tops[0][0], rest):
      continue
    seen = [lp for b, lp in tops if continues(b, rest)]
    path_lp = max(seen) if seen else min(lp for _, lp in s['top'])
    margin = tops[0][1] - path_lp
    if margin < threshold:
      continue
    choices = []
    for b, lp in tops:
      if continues(b, rest) or lp - path_lp < threshold:
        continue
      ch = b.decode('utf-8', errors='ignore')[:1]
      if ch and ch not in [c for c, _ in choices]:
        choices.append((ch, lp - path_lp))
    return s['pos'], choices, margin
  return None


def half_ascii(text):
  """Full-width ASCII as half width, character for character: the width is a
  setting the rewriters apply, and Zenz writes ASCII in half width."""
  return ''.join(chr(ord(c) - 0xFEE0) if 0xFF01 <= ord(c) <= 0xFF5E else c for c in text)


def same_text_prefix(value, prefix):
  return unicodedata.normalize('NFKC', value).startswith(unicodedata.normalize('NFKC', prefix))


def correct(item, conv, zenz, log, score_check, numbers, keep_kanji_words):
  key, context = item['key'], item['context']
  keep = keep_kanji_words and len(key) <= SHORT and not context
  threshold = 2.0 if (len(key) <= SHORT and not context) else 1.0
  prompt = prompt_for(key, context)
  first = conv.convert(key)
  sentence = first['value']
  rec = {'mozc': sentence, 'verifies': 0, 'fixes': 0, 'no_path_top': 0, 'rewriter_broke': 0,
         'steps': []}
  log['mozc_total_us'].append(first['total_us'])
  rec['mozc_us'], rec['fix_us'], rec['verify_ms'] = first['total_us'], [], []
  seen_prefixes = set()
  previous = None  # (sentence, Zenz's total logprob) before the last fix
  original, last_total = None, None
  while sentence:
    zenz_text = for_zenz(half_ascii(sentence) if numbers else sentence)
    steps, t = zenz.verify(prompt, zenz_text)
    rec['verifies'] += 1
    log['verify_wall_ms'].append(t['wall_ms'])
    log['verify_server_ms'].append(t['prompt_ms'] + t['predicted_ms'])
    rec['verify_ms'].append(round(t['wall_ms'], 1))
    if original is None:
      original = (sentence, t['total'])
    last_total = t['total']
    if score_check == 'step' and previous and t['total'] <= previous[1]:
      # Zenz likes the whole of the new sentence less: keep the one before.
      rec['stop'] = 'score_worse'
      rec['rejected'] = sentence
      sentence = previous[0]
      break
    previous = (sentence, t['total'])
    found = first_disagreement(steps, zenz_text, threshold)
    if not found:
      rec['stop'] = 'passed'
      break
    if rec['fixes'] >= MAX_FIXES:
      rec['stop'] = 'max_fixes'
      break
    pos, choices, margin = found
    head = sentence[:len(zenz_text.encode()[:pos].decode())]
    fixed = None
    for i, (ch, m) in enumerate(choices):
      if numbers and ch.isascii() and ch.isdigit():
        # A number is one unit: take the whole of it as Zenz writes it.
        ch += zenz.digits_after(prompt, for_zenz(half_ascii(head)) + ch)
        rec['number_fixes'] = rec.get('number_fixes', 0) + 1
      prefix = head + ch
      if prefix in seen_prefixes:
        rec['stop'] = 'same_constraint'
        break
      r = conv.convert(key, prefix, keep)
      if r['kept']:
        # Zenz's way through needs kana in place of a Kanji word of Mozc's:
        # the word stays, and so does the rest (no weaker choice instead).
        rec['kept'] = rec.get('kept', 0) + 1
        rec['stop'] = 'kept_word'
        break
      log['fix_total_us'].append(r['total_us'])
      rec['fix_us'].append(r['total_us'])
      log['constrain_us'].append(r['constrain_us'])
      if r['applied'] and same_text_prefix(r['value'], prefix):
        fixed = (prefix, r['value'], i, m)
        break
      if r['applied']:
        rec['rewriter_broke'] += 1
      if i == 0:
        rec['no_path_top'] += 1
        rec.setdefault('no_path_examples', []).append(prefix)
    if fixed is None:
      rec.setdefault('stop', 'no_path')
      break
    prefix, value, rank, m = fixed
    seen_prefixes.add(prefix)
    rec['steps'].append({'prefix': prefix, 'value': value, 'rank': rank, 'margin': round(m, 2)})
    rec['fixes'] += 1
    sentence = value
  if score_check == 'final' and original and sentence != original[0]:
    if last_total is None or last_total <= original[1]:
      # Zenz likes where the fixes ended less than Mozc's sentence.
      rec['rejected'] = sentence
      rec['stop'] = rec.get('stop', '') + '+score_worse'
      sentence = original[0]
  rec['final'] = sentence
  return rec


def pctl(values, q):
  if not values:
    return 0
  v = sorted(values)
  return v[min(len(v) - 1, int(round(q * (len(v) - 1))))]


def main():
  ap = argparse.ArgumentParser()
  ap.add_argument('--items', required=True)
  ap.add_argument('--pr22', required=True)
  ap.add_argument('--converter', required=True)
  ap.add_argument('--data', required=True)
  ap.add_argument('--port', type=int, default=0)
  ap.add_argument('--scorer-socket', default='')
  ap.add_argument('--out', required=True)
  ap.add_argument('--limit', type=int, default=0)
  ap.add_argument('--score-check', nargs='?', const='step', default='',
                  choices=['', 'step', 'final'],
                  help='step: undo a fix Zenz likes less than the sentence before it; '
                  'final: keep where the fixes end only if Zenz likes it more than Mozc\'s')
  ap.add_argument('--numbers', action='store_true',
                  help='take the whole number Zenz writes, and verify in half-width ASCII')
  ap.add_argument('--no-empty-context-mark', action='store_true',
                  help='no U+EE02 when there is no left context')
  ap.add_argument('--context-chars', type=int, default=LEFT_CONTEXT_CHARS)
  ap.add_argument('--full-width-space', action='store_true')
  ap.add_argument('--keep-kanji-words', action='store_true',
                  help='short readings without context: a fix may not put kana in place '
                  'of a word of two or more Kanji on Mozc\'s path')
  args = ap.parse_args()
  PROMPT.update(mark_empty_context=not args.no_empty_context_mark,
                context_chars=args.context_chars, full_width_space=args.full_width_space)
  items = {i['id']: i for i in json.loads(Path(args.items).read_text(encoding='utf-8'))}
  pr22 = json.loads(Path(args.pr22).read_text(encoding='utf-8'))
  zon, zoff = pr22['typed_zenz'], pr22['typed']
  groups = {
      'short': [i for i, it in items.items() if it['short'] and
                it['source'] in ('oss', 'regression', 'mozcot') and 'ok' in zon.get(i, {})],
      'ajimee_noctx': [i for i, it in items.items() if it['source'] == 'ajimee' and
                       not it['context'] and 'ok' in zon.get(i, {})],
      'ajimee_ctx': [i for i, it in items.items() if it['source'] == 'ajimee' and
                     it['context'] and 'ok' in zon.get(i, {})],
  }
  if args.limit:
    groups = {g: ids[:args.limit] for g, ids in groups.items()}
  conv = Converter(args.converter, args.data)
  zenz = ScorerZenz(args.scorer_socket) if args.scorer_socket else Zenz(args.port)
  log = {k: [] for k in ('mozc_total_us', 'fix_total_us', 'constrain_us', 'verify_wall_ms',
                         'verify_server_ms', 'item_wall_ms')}
  out = Path(args.out)
  out.mkdir(parents=True, exist_ok=True)
  records = {}
  for group, ids in groups.items():
    for n, item_id in enumerate(ids):
      it = items[item_id]
      started = time.perf_counter()
      rec = correct(it, conv, zenz, log, args.score_check, args.numbers,
                    args.keep_kanji_words)
      log['item_wall_ms'].append((time.perf_counter() - started) * 1000)
      rec['group'] = group
      rec['ok_mozc'] = mozcot_eval.judge(it['command'], it['expected'], rec['mozc'])
      rec['ok_proto'] = mozcot_eval.judge(it['command'], it['expected'], rec['final'])
      rec['ok_pr22_zenz'] = zon[item_id]['ok']
      rec['pr22_zenz'] = zon[item_id]['actual']
      rec['ok_pr22_off'] = zoff.get(item_id, {}).get('ok')
      rec['key'], rec['expected'], rec['context'] = it['key'], it['expected'], it['context']
      records[item_id] = rec
      print(f'{group} {n + 1}/{len(ids)}', file=sys.stderr, end='\r')
  (out / 'records.json').write_text(json.dumps(records, ensure_ascii=False, indent=1),
                                    encoding='utf-8')
  (out / 'timings.json').write_text(json.dumps(log))
  lines = []
  for group, ids in groups.items():
    rs = [records[i] for i in ids]
    n = len(rs)
    def c(k):
      return sum(1 for r in rs if r[k])
    off = sum(1 for r in rs if r['ok_pr22_off'])
    lines.append(f'{group} (n={n}): Mozc(converter) {c("ok_mozc")}  proto {c("ok_proto")}  '
                 f'| PR22 typed: Zenz off {off}, Zenz on {c("ok_pr22_zenz")}')
  rs = list(records.values())
  lines.append('verifies per item: ' + json.dumps(
      {k: sum(1 for r in rs if r['verifies'] == k) for k in sorted({r['verifies'] for r in rs})}))
  lines.append('fixes per item: ' + json.dumps(
      {k: sum(1 for r in rs if r['fixes'] == k) for k in sorted({r['fixes'] for r in rs})}))
  lines.append('stop: ' + json.dumps({k: sum(1 for r in rs if r.get('stop') == k)
                                      for k in sorted({r.get('stop') for r in rs})}))
  lines.append(f'items where Zenz top char had no path: {sum(1 for r in rs if r["no_path_top"])}'
               f' (events {sum(r["no_path_top"] for r in rs)}); rewriter broke prefix: '
               f'{sum(r["rewriter_broke"] for r in rs)}')
  for k, unit in (('mozc_total_us', 'us'), ('fix_total_us', 'us'), ('constrain_us', 'us'),
                  ('verify_wall_ms', 'ms'), ('verify_server_ms', 'ms'),
                  ('item_wall_ms', 'ms')):
    v = log[k]
    lines.append(f'{k}: n={len(v)} p50={pctl(v, .5):.1f}{unit} p95={pctl(v, .95):.1f}{unit} '
                 f'max={max(v) if v else 0:.1f}{unit}')
  text = '\n'.join(lines) + '\n'
  (out / 'summary.txt').write_text(text, encoding='utf-8')
  print(text)


if __name__ == '__main__':
  main()
