#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs in the VM (see ../xctests.zsh): unpacks xctests.tar, runs every test
# binary in it, one after the other and at most 300 s each (the limit of
# bazel test for these tests), and writes their logs and summary.txt into
# $TITIQ_VM_OUT. Exits with status 1 if a test failed.
#
#   xctests.zsh    (xctests.tar in the current folder)

emulate -L zsh
setopt err_exit no_unset pipe_fail extended_glob

readonly OUT=$TITIQ_VM_OUT
readonly TIMEOUT=300
: > $OUT/summary.txt
mkdir tests
tar -C tests -xf xctests.tar

# Runs test binary $2 for at most $1 seconds; status 124 when it timed out.
# The test runs in the foreground and a watchdog stops it: started in the
# background (with &), the test runner finds no XCTest test.
limit() {
  local seconds=$1 binary=$2 flag=$PWD/timed_out watchdog st=0
  rm -f $flag
  { sleep $seconds && touch $flag && pkill -x -f $binary && sleep 10 &&
    pkill -KILL -x -f $binary } &
  watchdog=$!
  $binary || st=$?
  pkill -P $watchdog 2>/dev/null || true
  kill $watchdog 2>/dev/null || true
  [[ -e $flag ]] && { rm -f $flag; return 124 }
  return $st
}

# Bazel's runner can exit zero even when XCTest reports a failure. Its
# subsequent Swift Testing run often succeeds with zero tests. Require the
# complete outer XCTest result, including a nonempty count, in every bundle.
xctest_passed() {
  LC_ALL=C awk -v suite="Test Suite 'All tests'" '
    index($0, suite " started at ") == 1 { started++ }
    index($0, suite " passed at ") == 1 && started { passed++ }
    /^Test (Case|Suite) .* failed / { failed = 1 }
    passed && /^[[:space:]]*Executed [1-9][0-9]* tests?, with 0 failures \(0 unexpected\)/ {
      complete = 1
    }
    /Test run started\./ { swiftStarted++ }
    /Test run with .* passed after / { swiftPassed++ }
    /Test run with .* failed / { failed = 1 }
    END {
      exit !(started == 1 && passed == 1 && complete && !failed &&
             swiftStarted == swiftPassed)
    }
  ' "$1"
}

# What bazel test gives a test: SDKROOT, from which the test runner finds
# XCTest (the platform folder two levels up; the SDK itself is not needed),
# a temporary folder and a folder for the files the test leaves (such as the
# settings snapshots). The XCTest runtime comes from the Xcode of the Mac
# that built the tests; the VM has none.
readonly PLATFORM=$PWD/tests/xctest
export SDKROOT=$PLATFORM/SDKs/MacOSX.sdk
export DYLD_FRAMEWORK_PATH=$PLATFORM/Library/Frameworks:$PLATFORM/Library/PrivateFrameworks
export DYLD_LIBRARY_PATH=$PLATFORM/usr/lib

rc=0
for bundle in tests/(opt|dev)/*.xctest(N/); do
  build=${${bundle:h}:t} name=${${bundle:t}%.xctest}
  dir=$OUT/$build/$name
  mkdir -p $dir/outputs $dir/tmp
  start=$SECONDS
  st=0
  TEST_TMPDIR=$dir/tmp TEST_UNDECLARED_OUTPUTS_DIR=$dir/outputs \
    limit $TIMEOUT $PWD/$bundle/Contents/MacOS/$name > $dir/test.log 2>&1 || st=$?
  note=
  if (( st == 0 )) && xctest_passed $dir/test.log; then
    result=PASS
  else
    result=FAIL
    rc=1
    case $st in
      0) note=" failed, empty or incomplete XCTest result" ;;
      124) note=" timed out after $TIMEOUT s" ;;
      *) note=" exit $st" ;;
    esac
  fi
  rm -rf $dir/tmp
  print -- "$result $build $name ($(( SECONDS - start )) s)$note" | tee -a $OUT/summary.txt
  if [[ $result == FAIL ]]; then
    # The failed checks, as XCTest prints them, or the last lines.
    grep -E ': error: |Executed .* tests?' $dir/test.log | tail -20 ||
      tail -5 $dir/test.log
  fi
done
[[ -s $OUT/summary.txt ]] || { print -- "no test binary in xctests.tar"; exit 1; }
exit $rc
