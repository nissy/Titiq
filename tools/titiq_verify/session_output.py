# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Read the fields used by both checkers from session_handler_main SHOW_OUTPUT.

compare.zsh also measures older binaries. Read their line-oriented Utf8Format
output without requiring generated protobuf bindings in the host Python.
"""
import codecs
import re


# Each path is a message and lists its direct fields used below. Unknown
# fields may repeat or differ across versions of the binary.
_FIELDS = {
    '': {'preedit', 'result', 'candidate_window', 'zenz_live_correction_pending',
         'zenz_live_correction_debug'},
    '.preedit': {'Segment'},
    '.preedit.Segment': {'key', 'value', 'value_length', 'corrected_reading',
                         'reading_correction_type'},
    '.result': {'value'},
    '.candidate_window': {'focused_index', 'Candidate'},
    '.candidate_window.Candidate': {'index', 'value', 'annotation'},
    '.candidate_window.Candidate.annotation': {'description'},
}


# Utf8Format prints UTF-8 text with C escapes. Validate before escape_decode:
# Python accepts unknown escapes and wraps out-of-range octal bytes.
_STRING = re.compile(r'''"(?:[^"\\\x00-\x1f]|\\(?:[abfnrtv"'\\]|[0-3][0-7]{2}|x[0-9a-fA-F]{2}))*"''')


def _text(fields, name, default=None):
  if name not in fields and default is not None:
    return default
  token = fields.get(name, '')
  if not _STRING.fullmatch(token):
    raise ValueError(f'missing or malformed string field {name}')
  return codecs.escape_decode(token[1:-1].encode())[0].decode()


def _number(fields, name):
  value = fields.get(name, '')
  if not re.fullmatch('[0-9]{1,10}', value) or int(value) > 0xffffffff:
    raise ValueError(f'missing or malformed number field {name}')
  return int(value)


def _blocks(raw, schema=_FIELDS):
  """Yield direct fields of each block, keeping nested values out of its parent."""
  if not raw.strip():
    raise ValueError('empty output')
  stack = [('', {})]
  for number, line in enumerate(raw.split('\n'), 1):
    if not line:
      continue
    path, fields = stack[-1]
    depth = len(stack) - 1
    if depth and line == '  ' * (depth - 1) + '}':
      yield stack.pop()
      continue
    name, sep, value = line[depth * 2:].partition(': ')
    opening = not sep and name.endswith(' {')
    if opening:
      name = name[:-2]
    if not line.startswith('  ' * depth) or not name.isidentifier() or not (opening or value):
      raise ValueError(f'malformed output at line {number}')
    child = f'{path}.{name}'
    if name in schema.get(path, ()):
      if opening != (child in schema):
        raise ValueError(f'wrong field type for {child}')
      if name in fields and name not in ('Segment', 'Candidate', 'candidates'):
        raise ValueError(f'duplicate field {child}')
      fields[name] = value
    if opening:
      stack.append((child, {}))
  if len(stack) != 1:
    raise ValueError(f'unclosed block {stack[-1][0]}')
  yield stack[0]


def parse(raw):
  marked, reading, corrections, offered = [], [], [], []
  fixed, committed, candidates, focus = False, '', {}, None
  for path, fields in _blocks(raw):
    if path == '.preedit.Segment':
      value = _text(fields, 'value')
      if 'value_length' in fields and _number(fields, 'value_length') != len(value):
        raise ValueError('Segment value_length differs from its decoded character count')
      key = _text(fields, 'key', '')
      marked.append(value)
      reading.append(key or value)
      corrected = _text(fields, 'corrected_reading', '')
      kind = fields.get('reading_correction_type', '')
      fixed |= kind == 'TYPING_CORRECTION'
      if corrected:
        corrections.append(f'{key}>{corrected}:{kind}')
    elif path == '.result':
      committed = _text(fields, 'value')
    elif path == '.candidate_window' and 'focused_index' in fields:
      focus = _number(fields, 'focused_index')
    elif path == '.candidate_window.Candidate':
      index = _number(fields, 'index')
      if index in candidates:
        raise ValueError('duplicate candidate index')
      candidates[index] = _text(fields, 'value')
    elif path == '.candidate_window.Candidate.annotation':
      # Only the displayed suggestions count towards the typo measurement.
      description = _text(fields, 'description', '')
      match = re.fullmatch(r'<打ち間違え: (.*)>', description)
      if match:
        offered.append(match[1])
    elif not path:
      pending = fields.get('zenz_live_correction_pending') == 'true'
      debug = _text(fields, 'zenz_live_correction_debug', '')
  return {'marked': ''.join(marked), 'reading': ''.join(reading), 'correction': corrections,
          'zenz_pending': pending, 'zenz_debug': debug, 'committed': committed,
          'candidates': list(candidates.values()), 'focused': candidates.get(focus, ''),
          'focused_index': focus, 'fixed': fixed, 'offered': offered}


def _conversion_list(raw):
  # The all-words message appends character variants from a separate menu.
  # Only the first window.size entries participate in ordinary paging.
  schema = {
      '': {'candidate_window', 'all_candidate_words'},
      '.candidate_window': {'size'},
      '.all_candidate_words': {'category', 'candidates'},
      '.all_candidate_words.candidates': {'index', 'value'},
  }
  words, size, category = [], 0, None
  for path, fields in _blocks(raw, schema):
    if path == '.candidate_window':
      size = _number(fields, 'size')
    elif path == '.all_candidate_words':
      category = fields.get('category')
    elif path == '.all_candidate_words.candidates':
      if _number(fields, 'index') != len(words):
        raise ValueError('missing or unordered candidate')
      words.append(_text(fields, 'value'))
  if category != 'CONVERSION' or not 0 < size <= len(words):
    raise ValueError('missing or incomplete conversion list')
  return words[:size]


def parse_outputs(process, expected, *, full_list=False):
  """Match each SHOW_OUTPUT to its request. Only whole lines delimit outputs."""
  parts = re.split(rb'^goo\.gle/[a-z]+[ \t]*\n', process.stdout, flags=re.M)[1:]
  if process.returncode or len(parts) != expected:
    raise ValueError(f'SHOW_OUTPUT: exit {process.returncode}, {len(parts)} of {expected} outputs')
  outputs = []
  for index, part in enumerate(parts, 1):
    try:
      body = re.sub(rb'^\[ PASSED \][^\n]*\n?\Z', b'', part, flags=re.M)
      raw = body.decode()
      outputs.append(parse(raw))
      if full_list and index == expected:
        outputs[-1]['conversion_list'] = _conversion_list(raw)
    except ValueError as error:
      raise ValueError(f'SHOW_OUTPUT {index}: {error}') from error
  return outputs
