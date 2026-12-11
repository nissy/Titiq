#!/bin/zsh
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# End-to-end check in a throwaway VM: builds the installable package, installs
# it in a clone of the golden VM, selects Mozcot, types "nihon" and Return
# into TextEdit and checks that "日本" is committed. Nothing is installed on
# this Mac. See docs/mozcot_vm.md.
#
#   e2e_textedit.zsh [--pkg=<Mozcot.pkg>] [--with=<other.pkg>] [run.zsh options]
#
#   --pkg   Use this package instead of building one.
#   --with  Also check that Mozcot installs next to this package of Mozc or
#           Mozkey (which install Mozc.app), and that neither installer
#           removes or stops the other's files and processes.
#
# The package builds in its own Bazel output base (the default one with "-vm"
# appended), so that its options do not throw away the analysis cache of
# ordinary builds and tests. Results: tools/mozcot_vm/out/<time>/.
#
# Environment: BAZEL (default: bazelisk or bazel on PATH), BAZEL_STARTUP_ARGS,
# MOZCOT_VM_OUTPUT_BASE (the output base for the package).

emulate -L zsh
setopt err_exit no_unset pipe_fail

source ${0:A:h}/common.zsh
readonly SRC_DIR=${VM_DIR:h:h}/src

pkg= other= run_args=()
for arg in "$@"; do
  case $arg in
    --pkg=*) pkg=${${arg#--pkg=}:A} ;;
    --with=*) other=${${arg#--with=}:A} ;;
    -h|--help) sed -n '2,22p' $0; exit 0 ;;
    *) run_args+=$arg ;;
  esac
done

if [[ -z $pkg ]]; then
  bazel=${BAZEL:-${commands[bazelisk]:-${commands[bazel]:-}}}
  [[ -n $bazel ]] || die "bazelisk not found; set BAZEL or use --pkg"
  output_base=${MOZCOT_VM_OUTPUT_BASE:-}
  if [[ -z $output_base ]]; then
    output_base=$(cd $SRC_DIR && "$bazel" ${=BAZEL_STARTUP_ARGS:-} info output_base 2>/dev/null) ||
      die "cannot get the Bazel output base; set MOZCOT_VM_OUTPUT_BASE"
    output_base=$output_base-vm
  fi
  note "building the package"
  (cd $SRC_DIR && "$bazel" ${=BAZEL_STARTUP_ARGS:-} \
    --output_base=$output_base build package \
    --config oss_macos --config release_build \
    --define=MOZCOT_INSTALLABLE=1 --macos_cpus=arm64 \
    --symlink_prefix=$output_base/vm-)
  pkg=$output_base/vm-bin/mac/Mozcot.pkg
fi
[[ -f $pkg ]] || die "no package: $pkg"

tmp=$(mktemp -d -t mozcot_vm)
trap 'rm -rf $tmp' EXIT
note "compiling tis_tool"
/usr/bin/xcrun swiftc -O -target arm64-apple-macos14 -o $tmp/tis_tool $VM_DIR/tis_tool.swift
cp $pkg $tmp/Mozcot.pkg
puts=(--put=$tmp/Mozcot.pkg --put=$tmp/tis_tool)
if [[ -n $other ]]; then
  [[ -f $other ]] || die "no package: $other"
  cp $other $tmp/other.pkg
  puts+=(--put=$tmp/other.pkg)
fi

# Not exec: the trap above removes $tmp afterwards.
$VM_DIR/run.zsh $puts $run_args \
  $VM_DIR/guest/e2e_textedit.zsh
