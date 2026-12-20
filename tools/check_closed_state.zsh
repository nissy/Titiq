#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #370: state that guards the text is closed by its type, not by how a write
# is spelled. Each file in closed_state/ is compiled with the product's own
# input sources (INPUT_DRIVER_SRCS in src/mac/swift_input/BUILD.bazel) as
# another file of the same module:
# - control.swift uses the allowed transitions and must compile through SIL,
#   or the check itself is broken;
# - every other file is a way around the type and must fail, with each of
#   its errors matching one of its "// expect:" lines and each of those
#   lines matched. A failure for another reason (a missing dependency, a
#   typo) does not count.

emulate -L zsh
setopt err_exit no_unset pipe_fail extended_glob
readonly here=${0:A:h}
readonly src=${here:h}/src
readonly pkg=$src/mac/swift_input
readonly cases=$here/closed_state
readonly tmp=$(mktemp -d)
trap 'rm -rf $tmp' EXIT

# The sources and the bridge headers as Bazel builds them.
srcs=(${(f)"$(python3 -I - "$pkg/BUILD.bazel" <<'EOF'
import re, sys
build = open(sys.argv[1]).read()
match = re.search(r'INPUT_DRIVER_SRCS = \[(.*?)\]', build, re.S)
print('\n'.join(re.findall(r'"([^"]+\.swift)"', match.group(1))))
EOF
)"})
headers=(${(f)"$(python3 -I - "$pkg/BUILD.bazel" <<'EOF'
import re, sys
build = open(sys.argv[1]).read()
bridge = re.search(r'name = "bridge",.*?hdrs = \[(.*?)\]', build, re.S)
print('\n'.join(re.findall(r'"([^"]+\.h)"', bridge.group(1))))
EOF
)"})
(( $#srcs > 10 && $#headers > 2 )) || { print -u2 "check_closed_state: cannot read the sources"; exit 1; }
# A source the regular expressions missed would fail the control, not pass.
for file in $srcs $headers; [[ -f $pkg/$file ]] || { print -u2 "check_closed_state: no $file"; exit 1; }
{
  print "module TitiqSplitMark {\n  header \"$src/mac/split_mark.h\"\n  export *\n}"
  print "module TitiqBridge {"
  for header in $headers; print "  header \"$pkg/$header\""
  print "  export *\n}"
} >$tmp/module.modulemap

compile() {
  local mode=$1; shift
  (cd $pkg && swiftc ${=mode} -Xcc -fmodule-map-file=$tmp/module.modulemap -Xcc -I$src $srcs $@) 2>&1
}

output=$(compile '-emit-sil -wmo -module-name TitiqInput -o /dev/null' $cases/control.swift) || {
  print -r -- "$output"
  print -u2 "FAIL control.swift does not compile: the check cannot tell anything"
  exit 1
}
# The compiler says nothing of the product when it has no warning. The build
# does not fail on one, as a new SDK may add some; the tests' own does.
if [[ $output == *warning:* ]]; then
  print -r -- "$output"
  print -u2 "FAIL the sources compile with a warning"
  exit 1
fi
typed=($cases/*.swift~$cases/control.swift)
(( $#typed )) || { print -u2 "FAIL no case: the check cannot tell anything"; exit 1; }
report=$(compile "-typecheck -continue-building-after-errors" $typed || true)
errors=(${(f)"$(print -r -- $report | grep -E '^/[^ ]+:[0-9]+:[0-9]+: error: ' || true)"})

failed=0 count=0
for file in $typed; do
  name=${file:t}
  expected=(${(f)"$(sed -n 's|^// expect: ||p' $file)"})
  (( $#expected )) || { print -u2 "FAIL $name has no // expect: line"; failed=1; continue; }
  own=(${(M)errors:#$file:*})
  if (( $#own == 0 )); then
    print -u2 "FAIL $name compiles: the type does not close this way around it"
    failed=1
    continue
  fi
  for error in $own; do
    matched=0
    for reason in $expected; [[ $error == *": error: $reason"* ]] && matched=1
    (( matched )) || { print -u2 "FAIL $name fails for another reason: ${error#*: error: }"; failed=1; }
  done
  for reason in $expected; do
    (( ${#${(M)own:#*": error: $reason"*}} )) || { print -u2 "FAIL $name never fails with: $reason"; failed=1; }
  done
  (( ++count ))
done
# An error in no case file is a broken setup, not a closed type.
stray=(${errors:#${cases}/*})
(( $#stray == 0 )) || { print -rl -u2 -- $stray; print -u2 "FAIL errors outside the cases"; failed=1; }
(( failed == 0 )) || exit 1
print "PASS closed state: control compiles, $count ways around the types fail as expected"
