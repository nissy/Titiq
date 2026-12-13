#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Exercise the guest runner with synthetic bundles on the host. No VM or Xcode.
emulate -L zsh
setopt err_exit no_unset pipe_fail
readonly runner=${0:A:h}/guest/xctests.zsh
tmp=$(mktemp -d -t titiq_xctests_test)
readonly tmp
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"

# Each stand-in writes a log and exits with a specified process status.
bundle() {
  local name=$1 st=$2 log=$3
  local dir=stage/opt/$name.xctest/Contents/MacOS
  mkdir -p $dir
  {
    print -r -- '#!/bin/zsh'
    print -r -- "print -r -- ${(qq)log}"
    print -r -- "exit $st"
  } >$dir/$name
  chmod +x $dir/$name
}

check() {
  local wanted=$1 rc=0
  shift
  mkdir out
  tar -C stage -cf xctests.tar .
  TITIQ_VM_OUT=$PWD/out zsh $runner >runner.log 2>&1 || rc=$?
  if (( rc != wanted )) ||
      ! diff -u <(print -l -- "$@") <(awk '{print $1, $3}' out/summary.txt); then
    cat runner.log
    print -u2 -- "expected exit $wanted, got $rc"
    exit 1
  fi
  rm -rf out tests stage
}

start="Test Suite 'All tests' started at 00:00."
pass="Test Suite 'All tests' passed at 00:01."
ok="$start
$pass
  Executed 2 tests, with 0 failures (0 unexpected) in 1 second"
failed="$start
Test Suite 'All tests' failed at 00:01.
  Executed 1 test, with 1 failure (0 unexpected) in 1 second"
swift_empty="◇ Test run started.
✔ Test run with 0 tests in 0 suites passed after 0.001 seconds."

# The second, empty Swift Testing run occurs after both passes and failures.
bundle success 0 "$ok
$swift_empty"
check 0 'PASS success'

bundle failure 0 "$failed
$swift_empty"
check 1 'FAIL failure'

bundle empty 0 "$start
$pass
  Executed 0 tests, with 0 failures (0 unexpected) in 1 second"
bundle interrupted 0 "$start
Test Suite 'Example' passed at 00:01.
  Executed 1 test, with 0 failures (0 unexpected) in 1 second"
bundle missing 0 "$swift_empty"
bundle nonzero 1 "$ok"
bundle swift_failed 0 "$ok
◇ Test run started.
✘ Test run with 1 test in 1 suite failed after 0.01 seconds with 1 issue."
bundle swift_incomplete 0 "$ok
◇ Test run started."
bundle timeout 124 "$ok"
bundle truncated 0 "$start
$pass"
bundle valid 0 "$ok"
check 1 'FAIL empty' 'FAIL interrupted' 'FAIL missing' 'FAIL nonzero' \
  'FAIL swift_failed' 'FAIL swift_incomplete' 'FAIL timeout' 'FAIL truncated' \
  'PASS valid'
print -- 'PASS xctests guest runner'
