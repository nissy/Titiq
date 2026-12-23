#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Types into TextEdit, Chrome and Safari with a given package, in throwaway
# clones of the ready VM, where Titiq is already installed and enabled. Use
# it for everyday checks; e2e_textedit.zsh checks a first installation.
# Nothing is installed on this Mac. See docs/titiq_vm.md, "Type in three
# apps".
#
#   typing.zsh --pkg=<Titiq.pkg> [--live=on|off|both] [--repeat=<n>]
#              [--app=<name>]... [--scenes=<file>] [--trace] [--out=<dir>]
#              [--wait=<seconds>] [--retries=<n>]
#
#   --live     Live conversion on, off, or one clone each (default both).
#   --repeat   How often to do that (default 1).
#   --app      TextEdit, "Google Chrome" or Safari (default all three).
#   --scenes   Another list than guest/typing_scenes.txt, in its format.
#   --trace    Collect Titiq's trace; needs a package built for it.
#   --wait     How long to wait for a free VM slot (default 600).
#   --retries  New clones after a failure of the environment (default 2, at most).
#
# Exit status: 0 every scene gave its text, 1 the package gave something
# else, 2 it could not run or left a clone behind, 3 only the environment failed. summary.txt has
# one line per clone, also for the ones that were replaced.
#
# Environment: TITIQ_VM_READY, the ready VM.

emulate -L zsh
setopt no_unset pipe_fail

source ${0:A:h}/common.zsh
source $VM_DIR/guest/typing_flow.zsh
readonly READY=${TITIQ_VM_READY:-titiq-input-qa-base-20261223}

pkg= live=both repeat=1 apps=() scenes=$VM_DIR/guest/typing_scenes.txt recording=normal
out=$VM_DIR/out/typing-$(date +%Y%m%d-%H%M%S) wait_slot=600 retries=2
for arg; do
  case $arg in
    --pkg=*) pkg=${${arg#*=}:A} ;;
    --live=(on|off|both)) live=${arg#*=} ;;
    --repeat=<1-99>) repeat=${arg#*=} ;;
    --app=(TextEdit|'Google Chrome'|Safari)) apps+=("${arg#*=}") ;;
    --scenes=*) scenes=${${arg#*=}:A} ;;
    --trace) recording=trace ;;
    --out=*) out=${${arg#*=}:A} ;;
    --wait=<->) wait_slot=${arg#*=} ;;
    --retries=<0-2>) retries=${arg#*=} ;;
    -h|--help) sed -n '2,/^$/p' $0; exit 0 ;;
    *) die "unknown option: $arg" ;;
  esac
done
[[ -f $pkg ]] || die "no package; use --pkg"
(( $#apps )) || apps=(TextEdit 'Google Chrome' Safari)
[[ $live == both ]] && modes=(on off) || modes=($live)
for mode in $modes; do
  typing_read_scenes $scenes $mode || die "cannot read the scenes in $scenes"
done
vm_exists $READY || die "no ready VM $READY; see docs/titiq_vm.md"
[[ ! -e $out/summary.txt ]] || die "$out has results already"

mkdir -p $out
tmp=$(mktemp -d -t titiq_vm) || die "no temporary folder"
trap 'rm -rf $tmp' EXIT
trap 'exit 130' INT TERM HUP
/usr/bin/xcrun swiftc -O -target arm64-apple-macos14 -o $tmp/tis_tool $VM_DIR/tis_tool.swift ||
  die "cannot compile tis_tool"
cp $pkg $tmp/Titiq.pkg && cp $scenes $tmp/typing_scenes.txt || die "cannot copy the package"
{ print -r -- "base $READY"; print -r -- "$(shasum -a 256 < $tmp/Titiq.pkg | cut -d' ' -f1) ${pkg:t}"; } > $out/inputs.txt

typing_attempt() {
  local dir=$out/$run-$mode-$1
  mkdir -p $dir
  TITIQ_VM_GOLDEN=$READY $VM_DIR/run.zsh --out=$dir --wait=$wait_slot --limit=900 \
    --put=$tmp/Titiq.pkg --put=$tmp/tis_tool --put=$tmp/typing_scenes.txt \
    --put=$VM_DIR/guest/typing_flow.zsh --put=$VM_DIR/guest/setup_flow.zsh \
    --put=$VM_DIR/guest/setup_guest.zsh \
    $VM_DIR/guest/typing.zsh $mode $recording $apps 2>&1 | tee $dir/run.log
  typing_verdict $pipestatus[1] $dir/run.log
  print -r -- "run=$run live=$mode clone=$1 $verdict $reason;$(typing_tries $dir/trials.tsv)" | tee -a $out/summary.txt
  leftover+=(${(M)${(f)"$(<$dir/run.log)"}:#run: could not delete *})
}

verdicts=() leftover=()
for (( run = 1; run <= repeat; run++ )); do
  for mode in $modes; do
    typing_attempts $retries
    verdicts+=($verdict)
    [[ $verdict != STOP ]] || break 2
  done
done
print "== $out/summary.txt"
if (( $#leftover )); then print -rl -- $leftover >> $out/summary.txt; fi
cat $out/summary.txt
typing_status $verdicts || exit $?
(( ! $#leftover )) || exit 2
