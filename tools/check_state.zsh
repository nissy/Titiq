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
compiler=$(xcrun --find swiftc)
host=${compiler:h:h}/lib/swift/host
# One interpreter invocation keeps both checks on the same parsed trees.
cat tools/check_state_proofs.swift tools/check_state.swift > "$scratch/state.swift"
xcrun swift -I "$host" -L "$host" -lSwiftSyntax -lSwiftParser \
  "$scratch/state.swift" "$scratch"
python3 tools/check_learning.py
