#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Checks which input controller a package has, and fails unless every slice
# of its Titiq executable is the Swift input alone (#226). Reads the package,
# never its name or how it was built. Everything that signs, uploads, tests or
# publishes a Titiq.pkg calls this script; see docs/titiq_macos_signing.md.
#
#   check_input_package.zsh [--universal] [--trace=no|yes|any] <pkg>
#
#   --universal  Also require both the arm64 and the x86_64 slice.
#   --trace      Whether the executable has the diagnostic recording that only
#                a package for a disposable VM may have: no (the default) or
#                yes requires that answer, any accepts both.
#
# Exits with 0 when the package passes, and with 2 otherwise.

emulate -L zsh
setopt err_exit no_unset pipe_fail

export PATH=/usr/bin:/bin:/usr/sbin:/sbin

die() { print -u2 -- "check_input_package: $*"; exit 2; }

universal=0 trace=no pkg=
for arg in "$@"; do
  case $arg in
    --universal) universal=1 ;;
    --trace=(no|yes|any)) trace=${arg#--trace=} ;;
    -h|--help) sed -n '2,18p' $0; exit 0 ;;
    -*) die "unknown option: $arg" ;;
    *) [[ -z $pkg ]] || die "one package at a time"
       pkg=${arg:A} ;;
  esac
done
[[ -n $pkg ]] || die "no package named; see --help"
[[ -f $pkg ]] || die "no package: $pkg"

tmp=$(mktemp -d -t titiq_input) || die "no temporary folder"
trap 'rm -rf -- $tmp' EXIT

pkgutil --expand-full $pkg $tmp/expanded >/dev/null || die "could not expand $pkg"
binary="$tmp/expanded/Titiq.pkg/Payload/Library/Input Methods/Titiq.app/Contents/MacOS/Titiq"
[[ -f $binary ]] || die "no Titiq executable in $pkg"
archs=$(lipo -archs $binary) || die "could not read the slices of the input executable"
archs=(${=archs})
(( ${#archs} )) || die "the input executable has no slice"
if (( universal )); then
  for arch in arm64 x86_64; do
    (( ${archs[(Ie)$arch]} )) || die "the input executable has no $arch slice"
  done
fi

# Sets `found` to whether file $1 has the text $2. A failed read is not a "no".
look_for() {
  local rc=0
  LC_ALL=C grep -aqF -- $2 $1 || rc=$?
  (( rc <= 1 )) || die "could not read $1"
  found=$(( ! rc ))
}

for arch in $archs; do
  slice=$tmp/slice-$arch
  if (( ${#archs} == 1 )); then
    slice=$binary
  else
    lipo $binary -thin $arch -output $slice || die "could not read the $arch input executable"
  fi
  # A method that only the Objective-C++ input before Swift had.
  look_for $slice setMozcClient
  (( ! found )) || die "the $arch input executable has the input from before Swift: $pkg"
  # The class of the Swift input.
  look_for $slice TitiqInputDriver
  (( found )) || die "the $arch input executable is not the Swift input: $pkg"
  # The file that Trace.mm writes.
  look_for $slice TitiqSwiftInputTrace.log
  case $trace in
    no) (( ! found )) || die "the $arch input executable records input, for a VM only: $pkg" ;;
    yes) (( found )) || die "the $arch input executable does not record input: $pkg" ;;
  esac
done
print -- "check_input_package: Swift input ($archs): $pkg"
