#!/bin/zsh -f
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
# Run with zsh tools/titiq_verify/run_lock_test.zsh. No checkers or shared lock.

emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly here=${0:A:h}
source "$here/run_lock.zsh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
readonly out="$work/checker runs"
fail() { print -u2 -- "$*"; exit 1 }

# A run can finish before the clock advances. Failed cases have their own
# retention limit, but share the original name.
fixed=20261213-100000
date() { print -r -- "$fixed" }
for suffix in '' 0001 0002; do
  run=$(create_checker_run "$out")
  [[ $run == "$out/$fixed$suffix" && -d $run ]] || fail "wrong run: $run"
  [[ $(readlink "$out/latest") == "${run:t}" ]] || fail "wrong latest"
  print -r -- "FAIL zenz_scorer_rest ${run:t}" > "$run/summary.txt"
  kept=$(python3 -I "$here/keep_failures.py" --run="$run" --to="$out/failures" --keep=2)
  [[ $kept == "$out/failures/${run:t}" ]] || fail "wrong archive: $kept"
done
[[ $(<"$out/$fixed/summary.txt") == "FAIL zenz_scorer_rest $fixed" ]] || fail "overwritten run"
[[ ! -e "$out/failures/$fixed" && -d "$out/failures/${fixed}0001" ]] || fail "archive order"

# Pruning can remove the unsuffixed run or leave only failure records.
rm -r -- "$out/$fixed"
run=$(create_checker_run "$out")
[[ $run == "$out/${fixed}0003" ]] || fail "reused a pruned name"
fixed=20261213-100001
run=$(create_checker_run "$out")
runs=("$out"/<->-<->(N/On))
[[ $#runs == 4 && $runs[1] == "$run" && $runs[2] == *-1000000003 ]] || fail "run order"
mkdir "$out/failures/${fixed}0009"
run=$(create_checker_run "$out")
[[ $run == "$out/${fixed}0010" ]] || fail "reused a failure record"

# A non-link at latest must be left alone.
mkdir -p "$work/other/latest"
if create_checker_run "$work/other" 2>/dev/null; then fail "accepted a directory as latest"; fi

# A creation error must stop the caller before latest changes.
mkdir() { [[ $1 == -p ]] && command mkdir "$@" }
if create_checker_run "$out"; then fail "ignored mkdir failure"; fi
[[ $(readlink "$out/latest") == "${run:t}" ]] || fail "latest changed on failure"
