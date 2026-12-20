#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Counterexamples for tools/check_swiftlint.zsh: nothing but a listed command
# with a reason, at its own declaration, hides a violation.
#
#   check_swiftlint_test.zsh [swiftlint]
emulate -L zsh
setopt err_exit no_unset pipe_fail
readonly here=${0:A:h}
readonly swiftlint=${1:-swiftlint}

root=$(mktemp -d)
readonly root
trap 'rm -rf -- "$root"' EXIT
cd "$root"
git init -q
mkdir src tools

# expect <name> pass|<a part of the reason>
expect() {
  local rc=0 out
  out=$(zsh -f $here/check_swiftlint.zsh $swiftlint 2>&1) || rc=$?
  if [[ $2 == pass && $rc != 0 || $2 != pass && ( $rc == 0 || $out != *$2* ) ]]; then
    print -u2 -- "FAIL $1: exit $rc, expected $2"
    print -u2 -- "$out"
    exit 1
  fi
  print -- "PASS $1"
}
# A function $1 of complexity $2.
fn() {
  print "func $1(_ value: Int) {"
  repeat $2 print '    if value == 0 { return }'
  print '}'
}
readonly next='// swiftlint:disable:next cyclomatic_complexity'
readonly entry='src/A.swift | disable:next cyclomatic_complexity | func long(_ value: Int) {'
list() { print -rl -- '# a comment' '' $@ > tools/swiftlint_exceptions.txt; }
reset() { { print -- "$next - a reason"; fn long 12; } > src/A.swift; list $entry; }

list
expect 'no Swift files' 'no Swift files'
fn short 3 > src/A.swift
expect 'nothing to report' pass
fn long 12 > src/A.swift
expect 'a violation' cyclomatic_complexity
git add -A
expect 'a violation in a tracked file' cyclomatic_complexity

reset
expect 'a listed exception' pass
list
expect 'an exception that is not listed' 'differ from'
list $entry $entry
expect 'a listed exception that is gone' 'differ from'
reset
{ print -- $next; fn long 12; } > src/A.swift
expect 'an exception without a reason' '(no reason)'
{ print -- "$next - "; fn long 12; } > src/A.swift
expect 'an empty reason' '(no reason)'
{ print -- "$next - a reason"; fn other 12; } > src/A.swift
expect 'an exception moved to another declaration' 'differ from'
{ print -- "$next type_body_length - a reason"; fn long 12; } > src/A.swift
expect 'an exception with one more rule' 'differ from'
{ print -- "$next - a reason"; fn long 3; } > src/A.swift
expect 'an exception that hides nothing' superfluous_disable_command
reset
fn another 12 > src/B.swift
expect 'a violation beside the exception' 'B.swift'
print '// swiftlint:disable all - a reason' | cat - <(fn another 12) > src/B.swift
expect 'a range command' 'differ from'
rm src/B.swift

reset
{ print -- "$next function_body_length - ${next#// } - a reason"; fn long 60; } > src/A.swift
expect 'two commands on one line' 'two commands on one line'
{ print -- "$next - a reason"; fn long 12; } | sed $'s/$/\r/' > src/A.swift
expect 'a listed exception with CRLF' pass

fn long 12 > src/A.swift
list
for config in .swiftlint.yml src/.swiftlint.yml; do
  print 'disabled_rules: [cyclomatic_complexity]' > $config
  expect "a configuration at $config" cyclomatic_complexity
  print -r -- $config > .git/info/exclude
  expect "an ignored configuration at $config" cyclomatic_complexity
  rm $config
done
print -- 'check_swiftlint_test: all passed'
