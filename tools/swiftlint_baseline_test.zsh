#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Counterexamples for tools/swiftlint_baseline.py (#315): the baseline hides
# only the violations it lists, the way its rules say, and write and move
# never add one.
#
#   swiftlint_baseline_test.zsh [python]
emulate -L zsh
setopt err_exit no_unset pipe_fail null_glob
readonly here=${0:A:h}
readonly python=${1:-python3}

root=$(mktemp -d)
readonly root
trap 'rm -rf -- "$root"' EXIT
cd "$root"
mkdir src

lint=swiftlint
run() {
  local -a files=(src/*.swift)
  print -rn -- ${(pj:\0:)files} | "$python" -I $here/swiftlint_baseline.py $1 $lint baseline.json ${@:2}
}
expect() {
  local name=$1 want=$2 rc=0
  shift 2
  run ${@:-check} >/dev/null 2>&1 || rc=$?
  if [[ $want == pass && $rc != 0 || $want == fail && $rc == 0 ]]; then
    print -u2 -- "FAIL $name: exit $rc, expected $want"
    exit 1
  fi
  print -- "PASS $name"
}
unchanged() {
  cmp -s baseline.json listed.json || { print -u2 -- "FAIL $1 changed the baseline"; exit 1; }
}
# A function named $1 of complexity $2 + 1 and $3 more lines: one line, two
# violations when both are large.
fn() {
  print -- "func $1(x: Int) {"
  local k
  for k in {1..$2}; do print -- "  if x == $k { print($k) }"; done
  for k in {1..$3}; do print -- "  print($k)"; done
  print -- "}"
}
sample() { print -l -- "$@" > src/sample.swift; }
value() { "$python" -c "import json,sys; print([i['value'] for i in json.load(open('baseline.json')) if i['rule'] == sys.argv[1]][0])" $1; }

sample "$(fn both 12 60)" 'let ab = 1'
run write
cp baseline.json listed.json
expect "listed violations" pass
readonly length=$(value function_body_length)
readonly limit=$(( (length * 6 + 4) / 5 ))
sample "$(fn both 13 60)" 'let ab = 1'
expect "a listed complexity that rises" fail
sample "$(fn both 12 $(( 60 + limit - length )))" 'let ab = 1'
expect "a listed long function up to a fifth longer" pass
sample "$(fn both 12 $(( 61 + limit - length )))" 'let ab = 1'
expect "a listed long function more than a fifth longer" fail
sample "$(fn both 12 60)" "$(fn other 0 60)" 'let ab = 1'
expect "a new long function" fail
sample "$(fn both 12 60)" 'let ab = 1' 'let ab = 1'
expect "one more of a listed violation" fail
sample "$(fn both 12 60)" 'let ab = 1' 'let cd = 2'
expect "a new violation" fail
sample "$(fn both 12 60)"
expect "a fixed violation still listed" fail

# write drops only what was fixed and records what fell; it refuses the rest.
sample "$(fn both 12 60)" 'let cd = 2'
expect "write with a new violation" fail write
unchanged write
sample "$(fn both 13 60)"
expect "write with a worse complexity" fail write
unchanged write
sample "$(fn both 11 60)"
expect "write after a fix" pass write
expect "the fix left the baseline" pass
sample "$(fn both 12 60)"
expect "a complexity back above what write recorded" fail
sample "$(fn both 11 60)" 'let ab = 1'
expect "the fixed violation again" fail
sample "$(fn both 11 60)"
cp baseline.json listed.json

# move gives listed violations a new key, all rules of a line at once.
print '[{"from": ["src/sample.swift", "func both(x: Int) {"], "to": ["src/moved.swift", "func renamed(x: Int) {"]}]' > moves.json
sample
print -l -- "$(fn renamed 11 60)" > src/moved.swift
expect "a rename to another file without move" fail
expect "move after a rename" pass move moves.json
expect "the move left the baseline" pass
cp listed.json baseline.json
print -l -- "$(fn renamed 12 60)" > src/moved.swift
expect "move with a worse complexity" fail move moves.json
unchanged move
print -l -- "$(fn renamed 11 60)" 'let ab = 1' > src/moved.swift
expect "move with a new violation" fail move moves.json
unchanged move
print -l -- "$(fn elsewhere 11 60)" > src/moved.swift
expect "move to where there is none" fail move moves.json
unchanged move
print -l -- "$(fn renamed 11 60)" > src/moved.swift
sample "$(fn both 11 60)"
expect "move from where it still is" fail move moves.json
unchanged move
print -l -- "$(fn renamed 5 60)" > src/moved.swift
sample
expect "move with a rule fixed on the way" pass move moves.json
expect "the move dropped the fixed rule" pass
rm src/moved.swift

# One key, one violation: a fixed one and a new one of the same text would
# look the same.
sample "$(fn twin 12 0)" "$(fn twin 12 0)"
rm baseline.json
expect "write with two of one key" fail write

# Only an answer SwiftLint is known to give is read.
print '{}' > baseline.json
sample 'let value = 1'
expect "a baseline that is not a list" fail
print '[]' > baseline.json
print '#!/bin/sh\nexit 0' > silent && chmod +x silent
lint=$PWD/silent
expect "no output from SwiftLint" fail
lint=swiftlint
expect "no violations" pass

if grep -q '"file": "/' $here/swiftlint_baseline.json; then
  print -u2 -- "FAIL tools/swiftlint_baseline.json has an absolute path"
  exit 1
fi
print -- "PASS relative paths"
