#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Diagnostic only. After independent review and confirmation of the unused
# allowance: zsh activation_221.zsh <stapled pkg> <tis_tool> <pkg SHA256>
# <tool SHA256> <reviewed guest SHA256> <reviewed schema SHA256> <shared guest directory>.
# Exit 3 = diagnostic fragments only, 4 = unverified, 5 = cleanup uncertain.
emulate -L zsh
setopt no_unset pipe_fail
umask 077
export LC_ALL=C PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
unset TITIQ_VM_GOLDEN TITIQ_VM_KEY TITIQ_VM_VANILLA
source "${0:A:h}/common.zsh" || exit 4
(( $# == 7 )) || exit 2
readonly shared=${7:A}
readonly -a helpers=(setup_flow.zsh setup_guest.zsh allow_input.applescript)
for helper in $helpers; do
  [[ -f "$shared/$helper" && ! -L "$shared/$helper" ]] || exit 4
done
readonly setup_hash=63db5a4ce954a6f07ccb6be851949b28debbe1104da68ac9b0fc7845ab25d850
manifest=$(cd "$shared" && shasum -a 256 $helpers | shasum -a 256) || exit 4
[[ $manifest == "$setup_hash  -" ]] || exit 4
readonly pkg=${1:A} tool=${2:A} guest=$VM_DIR/guest/activation_221.zsh schema=$VM_DIR/guest/trace_221.awk
readonly pkg_hash=$3 tool_hash=$4 guest_hash=$5 schema_hash=$6
readonly previous=$VM_STATE/activation-221-routing-3
readonly attempt=$VM_STATE/activation-221-shared-4
nonce=$(uuidgen) || exit 4
[[ $nonce =~ '^[0-9A-Fa-f-]{36}$' ]] || exit 4
readonly VM=titiq-activation-221-${nonce:l}
readonly known_hosts="$VM_STATE/known_hosts.$VM"
# ssh parses -o as a second command line. Preserve the shared options but
# quote the path inside that line for both vm_ssh and vm_scp.
functions -c vm_ssh_opts shared_ssh_opts || exit 4
vm_ssh_opts() {
  shared_ssh_opts "$1" || exit 4
  local i changed=0
  for (( i=1; i<=${#ssh_opts}; ++i )); do
    if [[ ${ssh_opts[i]} == "UserKnownHostsFile=$known_hosts" ]]; then
      ssh_opts[i]="UserKnownHostsFile=\"$known_hosts\""
      (( ++changed ))
    fi
  done
  (( changed == 1 )) || exit 4
}
[[ $(id -un) == nishida && $HOME == /Users/nishida && -f $VM_KEY ]] || exit 4
[[ -d $VM_STATE && ${VM_STATE:A} == "$VM_STATE" && -O $VM_STATE ]] || exit 4
verify() {
  [[ -f $1 && ! -L $1 && ${#2} == 64 && $2 != *[^0-9a-f]* &&
     $(shasum -a 256 < "$1") == "$2  -" ]]
}
# One additional run with the reviewed v2 trace package, after the recorded stop.
[[ -d $previous && ! -L $previous && -O $previous &&
   $pkg_hash == 8bc8dfeb0bc24a8f47d1c608c5c6b2ab1a376a6c9160241216b5019729af8829 ]] || exit 4
verify "$previous/cleanup" ee31ef227442936872744b50d3297385c08b40ffc7baeaf34a39e6d81d6cd9ee &&
  verify "$previous/result.txt" fa2013bc5089338fe57af900ce2d109e052ad6543cf50c9841874df25d6314ca || exit 4
verify "$pkg" "$pkg_hash" && verify "$tool" "$tool_hash" &&
  verify "$guest" "$guest_hash" && verify "$schema" "$schema_hash" || exit 4
pkgutil --check-signature "$pkg" >/dev/null && xcrun stapler validate "$pkg" >/dev/null &&
  spctl --assess --type install "$pkg" || exit 4

# Distinguish evidence of absence from failure to query Tart.
clone_state() {
  tart list --source local | awk -v vm="$VM" -v base="$VM_GOLDEN" '
    $2 == base { golden++ }
    $2 == vm { found++; state=$NF }
    END {
      if (golden != 1 || found > 1) exit 1
      if (!found) print "absent"
      else if (state == "stopped" || state == "running") print state
      else exit 1
    }'
}
running=$(vm_running_count) || exit 4
initial=$(clone_state) || exit 4
[[ $running == 0 && $initial == absent && ! -e $known_hosts && ! -L $known_hosts ]] || exit 4
# Shared across checkouts. Even a failed or interrupted attempt consumes it.
mkdir -m 700 "$attempt" || exit 4
print -r -- "$VM" > "$attempt/clone" || exit 4
vm_pid=
cleanup() {
  local rc=$? failed=0 state child_done=1 deadline
  trap - EXIT
  trap '' INT TERM HUP
  state=$(clone_state) || failed=1
  if [[ $state == running || -n $vm_pid ]]; then
    tart stop --timeout 30 "$VM" >/dev/null 2>&1 || failed=1
  fi
  if [[ -n $vm_pid ]]; then
    deadline=$(( SECONDS + 35 ))
    while kill -0 "$vm_pid" 2>/dev/null; do
      if (( SECONDS >= deadline )); then
        failed=1
        child_done=0
        break
      fi
      sleep 1
    done
    if (( child_done )); then
      wait "$vm_pid" || failed=1
    fi
  fi
  state=$(clone_state) || failed=1
  if (( child_done )) && [[ $state == stopped ]]; then
    tart delete "$VM" >/dev/null 2>&1 || failed=1
  fi
  state=$(clone_state) || failed=1
  [[ $state == absent ]] || failed=1
  if [[ -e $known_hosts || -L $known_hosts ]]; then
    unlink "$known_hosts" || failed=1
  fi
  if (( failed )); then
    print -u2 "Cleanup uncertain for $VM; do not retry."
    exit 5
  fi
  print -r -- deleted > "$attempt/cleanup" || exit 5
  [[ $rc == 3 && -f $attempt/result.txt && -f $attempt/trace.log ]] || exit 4
  exit 3
}
trap cleanup EXIT
# Defer interruption until clone has returned and, if started, the child
# PID has been recorded. A failed clone can still leave a stopped image.
interrupted=0
trap 'interrupted=1' INT TERM HUP
tart clone "$VM_GOLDEN" "$VM" || exit 4
state=$(clone_state) || exit 4
[[ $state == stopped && $interrupted == 0 ]] || exit 4
vm_start "$VM" /dev/null || exit 4
trap 'exit 4' INT TERM HUP
(( ! interrupted )) || exit 4
vm_wait_ready "$VM" 300 || exit 4
vm_ssh "$VM" 'umask 077; mkdir ~/titiq_vm && mkdir ~/titiq_vm/in ~/titiq_vm/out' || exit 4
vm_scp "$VM" "$pkg" vm:titiq_vm/in/Titiq.pkg || exit 4
vm_scp "$VM" "$tool" vm:titiq_vm/in/tis_tool || exit 4
vm_scp "$VM" "$guest" "$schema" "${(@)helpers/#/$shared/}" vm:titiq_vm/in/ || exit 4
rc=0
vm_ssh "$VM" "cd ~/titiq_vm/in && test \"\$(shasum -a 256 < activation_221.zsh)\" = '$guest_hash  -' &&
  TITIQ_VM_OUT=~/titiq_vm/out TITIQ_DIAG_221=4 zsh -f ./activation_221.zsh $pkg_hash $tool_hash $schema_hash $setup_hash" >/dev/null || rc=$?
[[ $rc == 3 || $rc == 4 ]] || exit 4

# Only fixed filenames and bounded, validated records leave the guest.
collect() {
  vm_ssh "$VM" "cd ~/titiq_vm/out && test -f $1 && test ! -L $1 &&
    test \"\$(stat -f %z $1)\" -le $2 && cat $1"
}
collect result.txt 128 | awk -v rc="$rc" '
  NR == 1 && $0 == "status=unverified" { ok++ }
  NR == 2 && /^phase=(clean-files|clean-processes|payload|digest|policy|signature|tool-mode)$/ { early=1; ok++ }
  NR == 2 && $0 == "phase=access" { accessCheck=1; ok++ }
  NR == 2 && /^phase=(list|enabled-before|profile|config|trace-path|trace-create|trace-mode|setup-files|open-settings|(ready|allow)(-(before|after|auth|foreground|window|sheet|question-count|question|buttons|disabled|timeout|click-unknown|ui-error))?|install|expand|postinstall|enabled|document|probe|trace|collected)$/ {
    observed = ($0 == "phase=trace" || $0 == "phase=collected")
    done = ($0 == "phase=collected"); ok++
  }
  NR == 3 && /^proof=(match|delayed|mismatch|unknown)$/ && (observed || $0 == "proof=unknown") { ok++ }
  NR == 4 && /^trace=(fragment|unavailable)$/ { fragment = ($0 == "trace=fragment"); ok++ }
  NR == 5 && early && $0 == "events=unchecked" { ok++ }
  NR == 5 && accessCheck && /^events=(guest|ax|secure|missing|target|denied|consent|other)$/ { ok++ }
  NR == 5 && !early && !accessCheck && /^events=(running|started)$/ { ok++ }
  { rows[NR]=$0 }
  END {
    if (NR != 5 || ok != 5 || (rc == 3) != done || done != fragment) exit 1
    for (i=1; i<=5; i++) print rows[i]
  }' > "$attempt/result.txt" || exit 4
(( rc == 3 )) || exit 4
collect trace.log 65536 | awk -f "$schema" > "$attempt/trace.checked" || exit 4
mv "$attempt/trace.checked" "$attempt/trace.log" || exit 4
exit 3
