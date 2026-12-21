# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Rank in the Space list (all pages, excluding separate character variants)."""
from pathlib import Path
import tempfile

import learning

STAGES = ('履歴なし', '同じ文脈を選択後', '別文脈を選択後')


def measure(binary, live, ai, cases):
  for reading, (a, b) in cases.items():
    for choice, other in ((a, b), (b, a)):
      for stage, history in zip(STAGES, ((), (choice,), (other,))):
        lines = learning.commands(live, ai, reading, history, choice, show_list=True)
        with tempfile.TemporaryDirectory(prefix='titiq-rank-') as tmp:
          outputs = learning.run_session(binary, Path(tmp), lines, full_list=True)
        learning.training(outputs, ai, history)
        words = outputs[-1]['conversion_list']
        rank = words.index(choice.word) + 1 if choice.word in words else None
        yield reading, choice, stage, rank
