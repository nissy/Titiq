#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Only via ../activation_221.zsh. Exit 3 means fragments collected, never
# product success. Exit 4 means stopped or inconclusive; neither is retryable.

emulate -L zsh
setopt err_exit no_unset pipe_fail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
exec </dev/null >/dev/null 2>&1
[[ -n ${SSH_CONNECTION:-} && ${TITIQ_DIAG_221:-0} == 4 &&
   ${TITIQ_VM_OUT:-} == "$HOME/titiq_vm/out" && $PWD == "$HOME/titiq_vm/in" &&
   $HOME == /Users/admin && $(id -un) == admin && $(stat -f '%Su' /dev/console) == admin &&
   $(sysctl -n hw.model) == VirtualMac* ]] || exit 4
(( $# == 4 )) || exit 2
readonly pkg_digest=$1 tool_digest=$2 schema_digest=$3 setup_digest=$4
[[ ${#setup_digest} == 64 && $setup_digest != *[^0-9a-f]* &&
   ${#schema_digest} == 64 && $schema_digest != *[^0-9a-f]* &&
   ${#pkg_digest} == 64 && $pkg_digest != *[^0-9a-f]* &&
   ${#tool_digest} == 64 && $tool_digest != *[^0-9a-f]* ]] || exit 2

umask 077
readonly out=$TITIQ_VM_OUT root=$HOME/titiq_vm
readonly work=$root/diagnostic-221 doc=$root/diagnostic-221/QAProof.txt
readonly profile="$HOME/Library/Application Support/Titiq"
readonly trace="$HOME/Library/Caches/TitiqSwiftInputTrace.log"
readonly app="/Library/Input Methods/Titiq.app"
readonly bundle=io.github.nissy.inputmethod.Titiq hiragana=io.github.nissy.inputmethod.Titiq.base
readonly tool=$PWD/tis_tool

[[ ${PWD:A} == "$PWD" && -d $out && ${out:A} == "$out" &&
   $(stat -f '%Su' "$out") == admin ]] || exit 4
typeset -a staged
staged=("$out"/*(DN))
(( ! ${#staged} )) || exit 4
chmod 700 "$out" || exit 4
mkdir -m 700 "$work" || exit 4

phase=clean-files events=unchecked proof=unknown trace_status=unavailable
finish() {
  local rc=$?
  trap - EXIT
  [[ $rc == 3 && $phase == collected && $trace_status == fragment ]] || rc=4
  printf 'status=unverified\nphase=%s\nproof=%s\ntrace=%s\nevents=%s\n' \
    "$phase" "$proof" "$trace_status" "$events" > "$work/result.txt" &&
    mv -n "$work/result.txt" "$out/result.txt" || exit 4
  exit "$rc"
}
trap finish EXIT
trap 'exit 4' INT TERM HUP

absent() { [[ ! -e $1 && ! -L $1 ]]; }
no_process() {
  local rc=0
  /usr/bin/pgrep -x "$1" || rc=$?
  (( rc == 1 ))
}
absent "$app" && absent "$HOME$app" && absent "$profile" && absent "$trace" || exit 4
phase=clean-processes
no_process Titiq && no_process TitiqConverter || exit 4
phase=payload
[[ -f Titiq.pkg && ! -L Titiq.pkg && -f $tool && ! -L $tool ]] || exit 4
phase=digest
[[ -f trace_221.awk && ! -L trace_221.awk &&
   $(shasum -a 256 < trace_221.awk) == "$schema_digest  -" &&
   $(shasum -a 256 < Titiq.pkg) == "$pkg_digest  -" &&
   $(shasum -a 256 < "$tool") == "$tool_digest  -" ]] || exit 4
phase=policy
[[ $(spctl --status) == 'assessments enabled' ]] || exit 4
phase=signature
pkgutil --check-signature Titiq.pkg || exit 4
phase=tool-mode
chmod u+x "$tool" || exit 4
phase=access
events=other
if result=$("$tool" prepare-221); then
  case $result in
    started|running) events=$result ;;
    *) exit 4 ;;
  esac
else
  case $result in
    guest|ax|secure|missing|target|denied|consent|other) events=$result ;;
  esac
  exit 4
fi
phase=list
before=$("$tool" list) || exit 4
phase=enabled-before
[[ $'\n'$before != *$'\n'"$bundle enabled=true "* &&
   $'\n'$before != *$'\n'"$hiragana enabled=true "* ]] || exit 4

# Set only fields 41 (MS-IME) and 69 (live off), with an empty guest profile.
phase=profile
mkdir "$profile" || exit 4
phase=config
printf '\310\002\002\250\004\000' > "$profile/config1.db" || exit 4

# Match Trace.mm's existing private sink before installation can activate
# the input method. Do not copy this raw file to the collection directory.
phase=trace-path
[[ -d ${trace:h} && ${trace:h:A} == ${trace:h} ]] || exit 4
phase=trace-create
( setopt no_clobber; : > "$trace" ) || exit 4
private_trace() {
  [[ -f $trace && ! -L $trace && $(stat -f '%Su:%Lp:%l' "$trace") == admin:600:1 ]]
}
phase=trace-mode
private_trace || exit 4

# Only load the three reviewed setup files. The normal runner's logging,
# restarts and later input checks are deliberately outside this boundary.
phase=setup-files
readonly -a helpers=(setup_flow.zsh setup_guest.zsh allow_input.applescript)
for helper in $helpers; do
  [[ -f $helper && ! -L $helper ]] || exit 4
done
manifest=$(shasum -a 256 $helpers | shasum -a 256) || exit 4
[[ $manifest == "$setup_digest  -" ]] || exit 4
readonly BUNDLE_ID=$bundle setup_work=$work
readonly setup_install_log=/dev/null setup_post_log=/dev/null setup_sources_log=/dev/null
setup_access() { "$tool" check-221 }
setup_installed() { private_trace }
source ./setup_guest.zsh || exit 4
setup_input || exit 4

phase=document
( setopt no_clobber; : > "$doc" ) || exit 4
open -b com.apple.TextEdit "$doc" || exit 4
phase=probe
observed=$("$tool" probe-221) || exit 4
case $observed in
  match|delayed|mismatch|unknown) proof=$observed ;;
  *) exit 4 ;;
esac

# The collector below is deliberately reached only after the single probe.
# No further keys, commit, save, logout or retry are part of this diagnostic.
phase=trace
private_trace || exit 4
trace_bytes=$(stat -f '%z' "$trace") || exit 4
[[ $trace_bytes == <1-65536> ]] || exit 4

# t221-v2: only one producer sequence starting at 1, with no free text.
# Deactivation start is recorded without owner or event identifiers.
# A mark can be from another operation's observation, not the logged key
# result. Even ordered rows cannot certify a single activation's probe.
# Publish validated fragments only, independent of the local text check.
LC_ALL=C awk -f trace_221.awk "$trace" > "$work/trace.checked" || exit 4
# Reject unrecognised bytes, missing final newlines or modification while
# validating. Only the already-checked copy may go into the runner's out.
private_trace && [[ $(stat -f '%z' "$trace") == "$trace_bytes" ]] &&
  cmp -s "$trace" "$work/trace.checked" || exit 4
mv -n "$work/trace.checked" "$out/trace.log" || exit 4
trace_status=fragment
phase=collected
exit 3
