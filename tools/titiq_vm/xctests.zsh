#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs Bazel swift_test targets that show windows (tag shows_windows, such as
# the settings window's tests) in a throwaway VM, so that no window appears on
# this Mac and no key typed here reaches a test. Builds them on this Mac, puts
# the test binaries and Xcode's XCTest runtime into a clone of the golden VM,
# runs each one there (at most 300 s each, as bazel test) and copies the logs
# back. See docs/titiq_vm.md.
#
#   xctests.zsh [--dev=<label>]... [run.zsh options] <label>...
#
#   <label>  A test to run in the build the tests normally use (-c opt, as the
#            shipped IME).
#   --dev    A test to run in the developer build (fastbuild) as well, for
#            tests tagged also_fastbuild. Give it as a <label> too.
#
# The tests build with the options of tools/check.zsh, in the same output
# bases (the default one, and the default one with "-fastbuild" appended for
# --dev), so that check.zsh and this script share their caches.
# Results: tools/titiq_vm/out/<time>/ (or run.zsh's --out): one folder per
# build and test with its log and the files the test wrote, and summary.txt
# with one PASS or FAIL line per test. Exits with status 1 if a test failed.
#
# Environment: BAZEL (default: bazelisk or bazel on PATH), BAZEL_STARTUP_ARGS.

emulate -L zsh
setopt err_exit no_unset pipe_fail

source ${0:A:h}/common.zsh
readonly SRC_DIR=${VM_DIR:h:h}/src

labels=() dev_labels=() run_args=()
for arg in "$@"; do
  case $arg in
    --dev=?*) dev_labels+=${arg#--dev=} ;;
    --dev|--dev=) die "--dev needs a label: --dev=<label>" ;;
    -h|--help) sed -n '2,26p' $0; exit 0 ;;
    --out=*|--wait=*|--keep) run_args+=$arg ;;
    -*) die "unknown option: $arg (see --help)" ;;
    *) labels+=$arg ;;
  esac
done
(( ${#labels} )) || die "no test to run; see --help"
for arg in $dev_labels; do
  (( ${labels[(Ie)$arg]} )) || die "--dev=$arg: give $arg as a <label> too"
done

bazel=${BAZEL:-${commands[bazelisk]:-${commands[bazel]:-}}}
[[ -n $bazel ]] || die "bazelisk not found; set BAZEL"
bz() { (cd $SRC_DIR && "$bazel" ${=BAZEL_STARTUP_ARGS:-} "$@"); }

tmp=$(mktemp -d -t titiq_xctests)
trap 'rm -rf $tmp' EXIT
trap 'exit 130' INT TERM HUP
readonly STAGE=$tmp/stage

# Copies the test binaries of one build into $STAGE/<build>/. Only the
# binary: its runfiles hold a second copy of it and host paths, and the tests
# read none of them.
stage_tests() {
  local build=$1 bin=$2 label name pkg
  shift 2
  for label in "$@"; do
    pkg=${${label#//}%%:*} name=${label##*:}
    [[ -f $bin/$pkg/$name.xctest/Contents/MacOS/$name ]] || die "no test binary for $label in $bin"
    mkdir -p $STAGE/$build/$name.xctest/Contents/MacOS
    cp $bin/$pkg/$name.xctest/Contents/MacOS/$name $STAGE/$build/$name.xctest/Contents/MacOS/
  done
}

# The steps run in a subshell with err_exit (see vm_guarded in common.zsh),
# so that the EXIT trap above removes $tmp whatever fails.
main() {
  local bin dev_base dev_bin
  note "building ${#labels} test(s)"
  bz build -c opt --config=oss_macos --output_filter=DONT_MATCH_ANYTHING -- $labels
  bin=$(bz info -c opt --config=oss_macos bazel-bin 2>/dev/null)
  stage_tests opt $bin $labels
  if (( ${#dev_labels} )); then
    note "building ${#dev_labels} test(s) in the developer build"
    dev_base=$(bz info output_base 2>/dev/null)-fastbuild
    bz --output_base=$dev_base build --config=oss_macos --symlink_prefix=$dev_base/fastbuild- \
      --output_filter=DONT_MATCH_ANYTHING -- $dev_labels
    dev_bin=$(bz --output_base=$dev_base info --config=oss_macos bazel-bin 2>/dev/null)
    stage_tests dev $dev_bin $dev_labels
  fi

  # The VM has no Xcode: the tests get XCTest from the Xcode they were built
  # with. The test runner finds it from SDKROOT, as under bazel test, so it
  # keeps the platform's layout: Library/{Frameworks,PrivateFrameworks} and
  # usr/lib.
  local developer platform
  developer=${DEVELOPER_DIR:-$(xcode-select -p)}
  platform=$developer/Platforms/MacOSX.platform/Developer
  [[ -d $platform/Library/Frameworks/XCTest.framework ]] || die "no XCTest in $platform"
  mkdir -p $STAGE/xctest/Library $STAGE/xctest/usr
  cp -R $platform/Library/Frameworks $platform/Library/PrivateFrameworks $STAGE/xctest/Library/
  cp -R $platform/usr/lib $STAGE/xctest/usr/

  # Not compressed: the copy goes to a VM on this Mac.
  note "packing $(du -sh $STAGE | cut -f1) of tests"
  tar -C $STAGE -cf $tmp/xctests.tar .
  rm -rf $STAGE

  $VM_DIR/run.zsh --put=$tmp/xctests.tar $run_args $VM_DIR/guest/xctests.zsh
}

vm_guarded main
