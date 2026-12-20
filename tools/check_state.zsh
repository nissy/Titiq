#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
# Compare the working tree, including new Swift files, with the PR base.
emulate -L zsh
setopt err_exit no_unset pipe_fail
cd "${0:A:h:h}"
base=$(git merge-base HEAD "${1:-main}")
scratch=$(mktemp -d -t titiq_state)
trap 'rm -rf -- "$scratch"' EXIT
git ls-tree -r --name-only -z "$base" -- src > "$scratch/tree"
if LC_ALL=C tr '\0' '\n' < "$scratch/tree" | grep -E '\.swift$' >/dev/null; then
  git archive "$base" -- 'src/*.swift' | tar -xf - -C "$scratch"
fi
git ls-files --cached --others --exclude-standard -z -- 'src/*.swift' > "$scratch/files"
# HEAD as committed: records are read from commits, so findings must be too.
git ls-tree -r --name-only -z HEAD -- src > "$scratch/head_tree"
mkdir "$scratch/head"
if LC_ALL=C tr '\0' '\n' < "$scratch/head_tree" | grep -E '\.swift$' >/dev/null; then
  git archive HEAD -- 'src/*.swift' | tar -xf - -C "$scratch/head"
fi
# The review records (#363): the State-Review trailers of the newest commit
# since the base that has any, as Git parses trailers. A newer set replaces
# an older one, so a finding fixed after its record leaves nothing behind.
: > "$scratch/reviews"
# Along the first parent, the branch's own line comes first.
for commit in $(git rev-list --first-parent "$base..HEAD"); do
  git log -1 --format=%B "$commit" | git interpret-trailers --parse |
    sed -n 's/^State-Review: //p' > "$scratch/reviews"
  [[ -s $scratch/reviews ]] && break
done
compiler=$(xcrun --find swiftc)
host=${compiler:h:h}/lib/swift/host
# One interpreter invocation keeps both checks on the same parsed trees.
cat tools/check_state_captures.swift tools/check_state_proofs.swift tools/check_state_reviews.swift tools/check_state_transitions.swift tools/check_state.swift > "$scratch/state.swift"
xcrun swift -I "$host" -L "$host" -lSwiftSyntax -lSwiftParser \
  "$scratch/state.swift" "$scratch"
python3 tools/check_learning.py
