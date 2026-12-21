#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
# Run the committed PR locally, separately from the quick lint group.
emulate -L zsh
setopt err_exit no_unset pipe_fail
readonly here=${0:A:h}
cd "$here/../.."
head=$(git rev-parse HEAD)
base=$(git merge-base "$head" "${1:-main}")

# compare.zsh builds commits in separate worktrees but uses this checkout's
# harness. Never report success for source edits which those builds omitted.
check_tree() {
  local current dirty
  current=$(git rev-parse HEAD) || return 1
  dirty=$(git status --porcelain --untracked-files=all -- src tools/titiq_eval tools/titiq_verify tools/check.zsh) || return 1
  if [[ $current != $head || -n $dirty ]]; then
    print -u2 'Conversion quality needs a stable HEAD and committed sources and checkers.'
    return 1
  fi
}
check_tree
tools=$HOME/.local/share/titiq/quality-tools/22.1.8/bin
if [[ -x $tools/clang-tidy ]]; then
  export PATH="$tools:$PATH"
fi
for tool in clang-format git-clang-format clang-tidy; do
  if ! command -v "$tool" >/dev/null; then
    print -u2 "Missing $tool. See docs/titiq_evaluation.md (Pull request checks)."
    exit 2
  fi
done
python3 -I "$here/lint.py" "$base"
zsh -f "$here/compare.zsh" "$base" "$head" --quality
check_tree
