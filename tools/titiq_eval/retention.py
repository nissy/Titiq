# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Independent probes after repeated choices, intervening input and restart."""
from pathlib import Path
import tempfile

import learning


STAGES = ('repeated', 'intervening', 'restart')


def intervene(reading):
  # Use a fixed unrelated reading so filtering the suite cannot change a probe.
  if reading == 'ame':
    return 'kikai', learning.Choice('工場の', '機械')
  return 'ame', learning.Choice('空から降る', '雨')


def probe(binary, live, ai, reading, choice, stage, profile):
  repeats = (choice,) * 3
  train = learning.commands(live, ai, reading, repeats, None)
  test = learning.commands(live, ai, reading, (), choice, configure=(stage == 'restart'))
  if stage == 'restart':
    # The ordinary CLI clears learning on exit. Allow persistence only for
    # this training process; the second invocation starts with no replay.
    (profile / '.titiq-retention-test').touch()
    outputs = learning.run_session(binary, profile, train, retain=True)
    before = learning.training(outputs, ai, repeats)
    if not (profile / 'segment.db').is_file():
      raise ValueError('no persisted segment history for restart')
    outputs = learning.run_session(binary, profile, test)
    return before, learning.observed(outputs, ai, ())[-1]

  history = repeats
  if stage == 'intervening':
    other, word = intervene(reading)
    train += learning.commands(live, ai, other, (word,), None, configure=False)
    history += (word,)
  outputs = learning.run_session(binary, profile, train + test)
  shown = learning.observed(outputs, ai, history)
  return shown[:len(repeats)], shown[-1]


def measure(binary, live, ai, cases):
  for reading, choices in cases.items():
    for choice in choices:
      expected = None
      for stage in STAGES:
        # Enter in a probe can itself teach. Replay training in isolation.
        with tempfile.TemporaryDirectory(prefix='titiq-retention-') as tmp:
          try:
            before, result = probe(binary, live, ai, reading, choice, stage, Path(tmp))
            if expected is not None and before != expected:
              raise ValueError('inconsistent displays while repeating choices')
          except ValueError as error:
            raise ValueError(f'{live=} {ai=} {reading=} {choice=} {stage=}: {error}') from error
        expected = before
        yield reading, choice, stage, result
