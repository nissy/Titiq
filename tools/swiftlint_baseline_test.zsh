#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Counterexamples for tools/swiftlint_baseline.py (#315, #361): the baseline
# hides only the violations it lists, no number may rise, a fall must be
# recorded, write and move never add one, and check holds the baseline,
# swiftlint: commands and configuration to the commit tagged base.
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
git init -q
# The test's own files stay out of the commits, so a reset keeps them.
print -l listed.json moves.json silent > .git/info/exclude
# What the base of a change holds: here, everything as it is now.
settle() {
  git add -A
  git -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m base
  git tag -f base >/dev/null
}

lint=swiftlint
run() {
  local -a files=(src/*.swift) extra=(${@:2})
  [[ $1 == check ]] && extra=(base)
  print -rn -- ${(pj:\0:)files} | "$python" -I $here/swiftlint_baseline.py $1 $lint baseline.json $extra
}
# expect <name> pass|fail|fail:<reason> [command...]: a failure that names a
# reason must give it, so that a case cannot pass for another reason.
expect() {
  local name=$1 want=$2 rc=0 out
  shift 2
  out=$(run ${@:-check} 2>&1) || rc=$?
  if [[ $want == pass && $rc != 0 || $want == fail* && $rc == 0 ]]; then
    print -u2 -- "FAIL $name: exit $rc, expected $want"
    print -u2 -- "$out"
    exit 1
  fi
  if [[ $want == fail:* && $out != *${want#fail:}* ]]; then
    print -u2 -- "FAIL $name: not for ${want#fail:}"
    print -u2 -- "$out"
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

sample "$(fn both 12 60)" 'let ab = 1'
run write
cp baseline.json listed.json
settle
expect "listed violations" pass
sample "$(fn both 13 60)" 'let ab = 1'
expect "a listed complexity that rises" "fail:13, above the listed 12"
sample "$(fn both 12 61)" 'let ab = 1'
expect "a listed long function one line longer" "fail:73, above the listed 72"
sample "$(fn both 12 59)" 'let ab = 1'
expect "a listed long function shorter, not recorded" "fail:below the listed 72; record it with write"
run write >/dev/null
expect "a shorter function recorded with write" pass
cp listed.json baseline.json
sample "$(fn both 12 60)" "$(fn other 0 60)" 'let ab = 1'
expect "a new long function" "fail:new violation: src/sample.swift: function_body_length"
sample "$(fn both 12 60)" 'let ab = 1' 'let ab = 1'
expect "one more of a listed violation" "fail:two violations of one key"
sample "$(fn both 12 60)" 'let ab = 1' 'let cd = 2'
expect "a new violation" "fail:new violation: src/sample.swift: identifier_name at \`let cd = 2\`"
sample "$(fn both 12 60)"
expect "a fixed violation still listed" "fail:fixed; remove it from the baseline"

# write drops only what was fixed and records what fell; it refuses the rest.
sample "$(fn both 12 60)" 'let cd = 2'
expect "write with a new violation" "fail:new violation" write
unchanged write
sample "$(fn both 13 60)"
expect "write with a worse complexity" "fail:above the listed" write
unchanged write
sample "$(fn both 11 60)"
expect "write after a fix" pass write
expect "the fix left the baseline" pass
sample "$(fn both 12 60)"
expect "a complexity back above what write recorded" "fail:12, above the listed 11"
sample "$(fn both 11 60)" 'let ab = 1'
expect "the fixed violation again" "fail:new violation"
sample "$(fn both 11 60)"
cp baseline.json listed.json

# move gives listed violations a new key, all rules of a line at once.
print '[{"from": ["src/sample.swift", "func both(x: Int) {"], "to": ["src/moved.swift", "func renamed(x: Int) {"]}]' > moves.json
sample
print -l -- "$(fn renamed 11 60)" > src/moved.swift
expect "a rename to another file without move" "fail:new violation: src/moved.swift"
expect "move after a rename" pass move moves.json
expect "a rename and a move to a new file, against the base" "fail:listed, not at the base"
git add -A
expect "the same when Git sees no rename" "fail:listed, not at the base"
settle
expect "the move left the baseline, once merged" pass
git reset -q --hard HEAD~1   # back to before the move, then moved again
git tag -f base >/dev/null
sample
cp listed.json baseline.json
print -l -- "$(fn renamed 12 60)" > src/moved.swift
expect "move with a worse complexity" "fail:12, above the listed 11" move moves.json
unchanged move
print -l -- "$(fn renamed 11 60)" 'let ab = 1' > src/moved.swift
expect "move with a new violation" "fail:new violation: src/moved.swift: identifier_name" move moves.json
unchanged move
print -l -- "$(fn elsewhere 11 60)" > src/moved.swift
expect "move to where there is none" "fail:no such violation where it goes" move moves.json
unchanged move
print -l -- "$(fn renamed 11 60)" > src/moved.swift
sample "$(fn both 11 60)"
expect "move from where it still is" "fail:still a violation where it was" move moves.json
unchanged move
print -l -- "$(fn renamed 5 60)" > src/moved.swift
sample
expect "move with a rule fixed on the way" pass move moves.json
settle
expect "the move dropped the fixed rule" pass
rm src/moved.swift

# check holds the change to its base: an edited baseline cannot raise a
# number or list something new, a rename keeps its place, and swiftlint:
# commands and configuration stay as they were.
edit() {
  "$python" -c "import json,sys; d=json.load(open('baseline.json')); exec(sys.argv[1]); json.dump(d, open('baseline.json','w'))" "$1"
}
sample "$(fn both 11 60)"
rm baseline.json
run write >/dev/null
settle
expect "the base" pass
# The function grows and the baseline is edited to match: only the base
# tells.
edit "[i.update(value=i['value'] + 1) for i in d if i['rule'] in ('cyclomatic_complexity', 'function_body_length')]"
sample "$(fn both 12 60)"
expect "a number raised in the baseline" "fail:worse than at the base"
sample "$(fn both 11 60)"
git checkout -q baseline.json
edit "d.append(dict(file='src/sample.swift', rule='identifier_name', text='let ab = 1', reason='Variable name \\'ab\\' should be between 3 and 40 characters long'))"
sample "$(fn both 11 60)" 'let ab = 1'
expect "a violation added to the baseline" "fail:listed, not at the base: src/sample.swift: identifier_name"
git checkout -q baseline.json
sample "$(fn both 11 60)"
print '[{"from": ["src/sample.swift", "func both(x: Int) {"], "to": ["src/sample.swift", "func renamed(x: Int) {"]}]' > moves.json
sample "$(fn renamed 11 60)"
expect "a rename in one file" pass move moves.json
expect "a rename in one file, against the base" pass
git checkout -q baseline.json
sample "$(fn both 11 60)"
git mv -f src/sample.swift src/other.swift
print '[{"from": ["src/sample.swift", "func both(x: Int) {"], "to": ["src/other.swift", "func both(x: Int) {"]}]' > moves.json
expect "a file Git finds renamed" pass move moves.json
expect "a file Git finds renamed, against the base" pass
git reset -q --hard base
# The same text in another file that Git does not find renamed: a function
# moved out of a file that stays is a new violation there.
sample 'let value = 1'
print -l -- "$(fn both 11 60)" > src/other.swift
git add -A
print '[{"from": ["src/sample.swift", "func both(x: Int) {"], "to": ["src/other.swift", "func both(x: Int) {"]}]' > moves.json
expect "a move to a file Git does not find renamed" pass move moves.json
expect "the same text in another file, against the base" "fail:listed, not at the base: src/other.swift"
git reset -q --hard base
git clean -qfd src
# Two listed functions are renamed at once. Taken in name order, a (12)
# would take first (15) and leave b (15) nothing; only pairing them as a
# whole fits both.
sample "$(fn first 14 0)" "$(fn second 11 0)"
rm baseline.json
run write >/dev/null
settle
print '[{"from": ["src/sample.swift", "func first(x: Int) {"], "to": ["src/sample.swift", "func b(x: Int) {"]}, {"from": ["src/sample.swift", "func second(x: Int) {"], "to": ["src/sample.swift", "func a(x: Int) {"]}]' > moves.json
sample "$(fn b 14 0)" "$(fn a 11 0)"
expect "two renames in one file" pass move moves.json
expect "two renames, paired as a whole" pass
git reset -q --hard base
expect "the base again" pass
sample "$(fn first 14 0)" "$(fn second 11 0)" '// swiftlint:disable:next identifier_name' 'let ab = 1'
expect "a swiftlint: command not at the base" "fail:a swiftlint: command not at the base"
sample "$(fn first 14 0)" "$(fn second 11 0)"
# A configuration that changes no answer here still differs from the base.
print 'line_length: 500' > .swiftlint.yml
expect "a configuration not at the base" "fail:configuration not as at the base: .swiftlint.yml"
mkdir -p src/deep && print 'line_length: 500' > src/deep/.swiftlint.yml
rm .swiftlint.yml
expect "a nested configuration not at the base" "fail:configuration not as at the base: src/deep/.swiftlint.yml"
rm -r src/deep
git rm -q baseline.json
settle
git checkout -q HEAD~1 -- baseline.json
expect "a baseline the base does not have" "fail:a baseline the base does not have"
git reset -q --hard base~1
git tag -f base >/dev/null

# A listed key taken into a rename may not rise: a function renamed in its
# file and grown, the baseline edited to match.
sample "$(fn both 11 60)"
rm baseline.json
run write >/dev/null
settle
sample "$(fn renamed 12 60)"
edit "[i.update(text='func renamed(x: Int) {', value=i['value'] + (1 if 'value' in i else 0)) if 'value' in i else i.update(text='func renamed(x: Int) {') for i in d]"
expect "a rename that rises" "fail:listed, not at the base: src/sample.swift: cyclomatic_complexity at \`func renamed"
git reset -q --hard base
# A file Git finds renamed keeps a key only on the same text.
git mv src/sample.swift src/other.swift
print -l -- "$(fn renamed 11 60)" > src/other.swift
print '[{"from": ["src/sample.swift", "func both(x: Int) {"], "to": ["src/other.swift", "func renamed(x: Int) {"]}]' > moves.json
expect "a move with a new text" pass move moves.json
expect "a renamed file on a new text, against the base" "fail:listed, not at the base: src/other.swift"
git reset -q --hard base
# A fixed violation cannot hand its place to a new one beside it while its
# line is still there. These functions take value, not x, so that the
# function that shrinks has no violation left.
gn() {
  print -- "func $1(value: Int) {"
  local k
  (( $2 )) && for k in {1..$2}; do print -- "  if value == $k { print($k) }"; done
  (( $3 )) && for k in {1..$3}; do print -- "  print($k)"; done
  print -- "}"
}
sample "$(gn both 11 60)"
rm baseline.json
run write >/dev/null
settle
sample "$(gn both 0 0)" "$(gn grown 11 60)"
print '[{"from": ["src/sample.swift", "func both(value: Int) {"], "to": ["src/sample.swift", "func grown(value: Int) {"]}]' > moves.json
expect "move from a line still there" "fail:still where it was (no line of its text gone" move moves.json
edit "[i.update(text='func grown(value: Int) {') for i in d]"
expect "a place taken while the old line is there" "fail:listed, not at the base: src/sample.swift: cyclomatic_complexity at \`func grown"
sample "$(gn grown 11 60)"
expect "the same once the old line is gone" pass
# Another line of the same text that stays, a method of another type, does
# not hold the place.
sample "$(gn both 11 60)" 'struct Other {' "$(gn both 0 0)" '}'
git checkout -q baseline.json
settle
sample "$(gn grown 11 60)" 'struct Other {' "$(gn both 0 0)" '}'
print '[{"from": ["src/sample.swift", "func both(value: Int) {"], "to": ["src/sample.swift", "func grown(value: Int) {"]}]' > moves.json
expect "a rename beside a method of the old name" pass move moves.json
expect "a rename beside a method of the old name, against the base" pass
print 'untracked' > ':odd name.swift'
expect "an untracked file named like a pathspec" pass
rm ':odd name.swift'
git reset -q --hard base~2   # before the two bases above
git tag -f base >/dev/null
# A file moved with mv alone, not yet added, is a rename too.
mv src/sample.swift src/other.swift
print '[{"from": ["src/sample.swift", "func both(x: Int) {"], "to": ["src/other.swift", "func both(x: Int) {"]}]' > moves.json
expect "move to a file not yet added" pass move moves.json
expect "a file not yet added, against the base" pass
git reset -q --hard base
git clean -qfd src

# swiftlint: commands: each must be one the base has, reaching the same line.
sample "$(fn both 11 60)" 'let value = 1 as Any' 'let number = value as! Int  // swiftlint:disable:this force_cast'
settle
expect "a command the base has" pass
sample "$(fn both 11 60)" 'let value = 1 as Any' 'let number = value as! Int; let ab = 1  // swiftlint:disable:this force_cast identifier_name'
expect "a rule added to a command" "fail:command not at the base: src/sample.swift: swiftlint:disable:this force_cast identifier_name"
sample "$(fn both 11 60)" 'let value = 1 as Any' 'let number = (value as? Int) ?? 0' '// swiftlint:disable:next identifier_name' 'let ab = 1'
expect "a command reused for another rule" "fail:command not at the base: src/sample.swift: swiftlint:disable:next identifier_name"
sample "$(fn both 11 60)" 'let value = 1 as Any' 'let number = (value as? Int) ?? 0' 'let other = value as! String  // swiftlint:disable:this force_cast'
expect "a command moved to another line" "fail:command not at the base: src/sample.swift: swiftlint:disable:this force_cast"
# A rule added to a command on the same line hides a listed violation; write
# then drops it as fixed, and only the command tells.
sample "$(fn both 11 60)" 'let value = 1 as Any' '// swiftlint:disable:next force_cast' 'let ab = value as! Int'
rm baseline.json
run write >/dev/null
settle
sample "$(fn both 11 60)" 'let value = 1 as Any' '// swiftlint:disable:next force_cast identifier_name' 'let ab = value as! Int'
run write >/dev/null
expect "a rule added to a command, on the same line" "fail:swiftlint:disable:next force_cast identifier_name"
git reset -q --hard base~1
git tag -f base >/dev/null
sample "$(fn both 11 60)" 'let value = 1 as Any' 'let number = (value as? Int) ?? 0'
expect "a command removed" pass
sample "$(fn both 11 60)" 'let value = 1 as Any' 'let number = value as! Int  // swiftlint:disable:this force_cast'
mv src/sample.swift src/other.swift
print '[{"from": ["src/sample.swift", "func both(x: Int) {"], "to": ["src/other.swift", "func both(x: Int) {"]}]' > moves.json
run move moves.json >/dev/null
expect "a command in a file renamed with mv" pass
git reset -q --hard base
git clean -qfd src

# Configurations, in any case, and one the base has may not go.
print 'line_length: 500' > .SwiftLint.yml
expect "a configuration in another case" "fail:not as at the base: .SwiftLint.yml"
rm .SwiftLint.yml
mkdir -p src/deep && print 'line_length: 500' > src/deep/.Swiftlint.YML
expect "a nested configuration in another case" "fail:not as at the base: src/deep/.Swiftlint.YML"
rm -r src/deep
print 'line_length: 500' > .swiftlint.yml
settle
expect "a configuration the base has" pass
git rm -q .swiftlint.yml
expect "a configuration the base has, removed" "fail:not as at the base: .swiftlint.yml"
git reset -q --hard base~1
git tag -f base >/dev/null

# One key, one violation: a fixed one and a new one of the same text would
# look the same.
sample "$(fn twin 12 0)" "$(fn twin 12 0)"
rm baseline.json
expect "write with two of one key" "fail:two violations of one key" write

# Only an answer SwiftLint is known to give is read.
print '{}' > baseline.json
sample 'let value = 1'
expect "a baseline that is not a list" "fail:not a list"
print '[]' > baseline.json
print '#!/bin/sh\nexit 0' > silent && chmod +x silent
lint=$PWD/silent
expect "no output from SwiftLint" "fail:printed no JSON"
lint=swiftlint
expect "no violations" pass

if grep -q '"file": "/' $here/swiftlint_baseline.json; then
  print -u2 -- "FAIL tools/swiftlint_baseline.json has an absolute path"
  exit 1
fi
print -- "PASS relative paths"
