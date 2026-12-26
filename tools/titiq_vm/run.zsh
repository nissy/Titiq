#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs a script in a throwaway macOS VM: clones the golden VM (make_golden.zsh),
# starts it without a window, waits for SSH and the auto-login session, copies
# the files in, runs the script, copies the results out, then stops and
# deletes the VM. The VM is deleted also when something fails or the run is
# interrupted. See docs/titiq_vm.md.
#
#   run.zsh [--put=<file>]... [--out=<dir>] [--wait=<seconds>] [--keep]
#           <guest script> [args...]
#
# In the VM, the script and the --put files are in ~/titiq_vm/in/, and the
# script runs there with zsh, as the user admin, with TITIQ_VM_OUT set to
# ~/titiq_vm/out/. That folder is copied to --out (default:
# tools/titiq_vm/out/<time>/, git-ignored) even when the script fails.
# run.zsh exits with the script's status.
# A --put package with Titiq.app, whatever its name, must have the Swift input
# (tools/release/check_input_package.zsh). Other packages are not looked into.
#
# A script that needs a new login session (for example after installing
# something that macOS loads at login) exits with status 100: run.zsh then
# restarts the VM, waits for the automatic login and runs the script again
# with the same arguments, at most 3 times. TITIQ_VM_PASS tells the script
# which run it is (1, 2, ...).
#
# --wait   How long to wait for a free VM slot when two VMs run already
#          (default 0: fail at once).
# --keep   Do not delete the VM at the end (for looking into a failure; it is
#          still stopped). Delete it with `tart delete <name>`.

emulate -L zsh
setopt err_exit no_unset pipe_fail

source ${0:A:h}/common.zsh

puts=() out= wait_slot=0 keep=0
while (( $# )); do
  case $1 in
    --put=*) puts+=(${${1#--put=}:A}) ;;
    --out=*) out=${${1#--out=}:A} ;;
    --wait=*) wait_slot=${1#--wait=} ;;
    --keep) keep=1 ;;
    -h|--help) sed -n '2,26p' $0; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) break ;;
  esac
  shift
done
(( $# )) || die "no guest script; see --help"
script=${1:A}; shift
[[ -f $script ]] || die "no such script: $script"
# Only these built-in entry points use the shared fresh-install procedure.
if [[ $script == "$VM_DIR/guest/e2e_textedit.zsh" || $script == "$VM_DIR/guest/split_textedit.zsh" ]]; then
  for helper in textedit_setup.zsh setup_flow.zsh setup_guest.zsh allow_input.applescript \
                observe_sources.zsh; do
    for f in $puts; do
      [[ ${f:t} != "$helper" ]] || die "reserved guest filename: $helper"
    done
    puts+=("$VM_DIR/guest/$helper")
  done
fi
for f in $puts; do
  [[ -f $f ]] || die "no such file: $f"
  # Refuse the input from before Swift here, whatever the package is called,
  # so that no check of it can pass (#226). Recording is allowed.
  [[ ${f:t:l} == *.pkg ]] || continue
  payload=$(/usr/sbin/pkgutil --payload-files "$f") || die "could not read the package: $f"
  if [[ ${f:t} == Titiq.pkg || $payload == *'/Titiq.app/'* ]]; then
    "${VM_DIR:h}/release/check_input_package.zsh" --trace=any "$f" ||
      die "not a package to check: $f"
  fi
done
[[ -n $out ]] || out=$VM_DIR/out/$(date +%Y%m%d-%H%M%S)
[[ -f $VM_KEY ]] || die "no key $VM_KEY; run make_golden.zsh first"
vm_exists $VM_GOLDEN || die "no golden VM $VM_GOLDEN; run make_golden.zsh first"

mkdir -p $out "$VM_STATE"
readonly VM=titiq-run-$$-$(date +%s)
vm_pid=
started=$SECONDS

cleanup() {
  if (( keep )); then
    tart stop --timeout 30 $VM >/dev/null 2>&1 || true
    note "kept the stopped VM $VM"
  else
    vm_destroy $VM
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

main() {
  vm_wait_for_slot $wait_slot
  note "cloning $VM_GOLDEN to $VM"
  tart clone $VM_GOLDEN $VM
  vm_start $VM $out/tart-run.log
  vm_wait_ready $VM 300
  note "ready after $(( SECONDS - started )) s"

  vm_ssh $VM 'rm -rf ~/titiq_vm && mkdir -p ~/titiq_vm/in ~/titiq_vm/out'
  vm_scp $VM $script $puts vm:titiq_vm/in/

  local rc pass boot
  for pass in 1 2 3 4; do
    rc=0
    vm_ssh $VM "cd ~/titiq_vm/in && TITIQ_VM_OUT=~/titiq_vm/out TITIQ_VM_PASS=$pass zsh ./${(q)script:t} ${(j: :)${(@q)args}}" ||
      rc=$?
    (( rc == 100 && pass < 4 )) || break
    note "restarting the VM for a new login session"
    boot=$(vm_ssh $VM 'sysctl -n kern.boottime')
    vm_ssh $VM 'sudo shutdown -r now' >/dev/null 2>&1 || true
    vm_wait_rebooted $VM "$boot" 300
  done
  vm_scp $VM -r 'vm:titiq_vm/out/.' $out/ || note "could not copy the results"
  note "script exit status $rc, $(( SECONDS - started )) s in all; results in $out"
  return $rc
}

args=("$@")
vm_guarded main
