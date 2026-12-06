#!/bin/zsh
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Makes the golden VM that run.zsh clones, from the downloaded Cirrus Labs
# vanilla image, in three steps. Mozcot is not installed in it. See
# docs/mozcot_vm.md.
#
#   make_golden.zsh prepare [--force]   automatic settings, VM left stopped
#   make_golden.zsh grant               opens the VM in a window for the
#                                       permissions that a person must give
#   make_golden.zsh finish              checks them, saves the golden VM
#   make_golden.zsh discard             deletes the unfinished VM
#
# The VM being made is mozcot-golden-build. prepare deletes it on failure;
# after grant it is kept until finish or discard, so that the permissions
# given by hand are not lost. --force makes it again even when the golden VM
# exists (finish then replaces the golden VM).
#
# Before the first run:
#   brew install openai/tools/tart
#   tart clone ghcr.io/cirruslabs/macos-golden-gate-vanilla:latest mozcot-vanilla
#
# prepare (guest/golden_setup.zsh):
#   - SSH login with the key ~/.ssh/mozcot_vm_ed25519 (made here if missing;
#     no other key is used); SSH password login is then turned off. The first
#     connection uses the image's password (admin) through expect(1).
#   - Gatekeeper is turned back on (the vanilla image has it off).
# grant: macOS keeps privacy permissions (TCC) in databases that SIP
#   protects, so no script can write them; SIP stays on. grant asks for them
#   once from an SSH session, which makes macOS list the program, and prints
#   what to turn on in System Settings. They stay in every clone.

emulate -L zsh
setopt err_exit no_unset pipe_fail

source ${0:A:h}/common.zsh

readonly VM=$VM_GOLDEN-build
readonly LOG=$VM_STATE/make_golden.log

action=${1:-}
(( $# )) && shift
force=0
for arg in "$@"; do
  case $arg in
    --force) force=1 ;;
    *) die "unknown argument: $arg" ;;
  esac
done
case $action in
  prepare|grant|finish|discard) ;;
  -h|--help|'') sed -n '2,33p' $0; exit 0 ;;
  *) die "unknown step: $action; see --help" ;;
esac
mkdir -p "$VM_STATE"

# Puts the public key into VM $1 with the image's password. The password is
# passed in the environment, not as an argument.
install_key() {
  local ip
  ip=$(tart ip $1)
  MOZCOT_VM_PASSWORD=admin MOZCOT_VM_PUBKEY="$(<$VM_KEY.pub)" \
    /usr/bin/expect -f - $VM_USER@$ip "$VM_STATE/known_hosts.$1" <<'EXPECT'
set timeout 30
set target [lindex $argv 0]
set known_hosts [lindex $argv 1]
set command "umask 077; mkdir -p ~/.ssh; printf '%s\\n' '$env(MOZCOT_VM_PUBKEY)' >> ~/.ssh/authorized_keys"
spawn -noecho /usr/bin/ssh -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile=$known_hosts -o PubkeyAuthentication=no \
    -o PreferredAuthentications=password,keyboard-interactive \
    -o ConnectTimeout=5 -o LogLevel=ERROR $target $command
expect {
  -re "(?i)password:" { send "$env(MOZCOT_VM_PASSWORD)\r"; exp_continue }
  eof
}
lassign [wait] pid spawnid os_error status
exit $status
EXPECT
}

prepare() {
  vm_wait_for_slot 0
  note "cloning $VM_VANILLA to $VM"
  tart clone $VM_VANILLA $VM
  tart set $VM --cpu $VM_CPU --memory $VM_MEMORY_MB
  vm_start $VM $LOG
  tart ip --wait 300 $VM >/dev/null || die "$VM got no IP address"

  note "installing the SSH key"
  local deadline=$(( SECONDS + 300 ))
  until install_key $VM >>$LOG 2>&1; do
    (( SECONDS < deadline )) || die "could not log in to $VM with the password; see $LOG"
    sleep 5
  done

  vm_wait_ready $VM 300
  note "setting up $VM"
  vm_scp $VM $VM_DIR/guest/golden_setup.zsh vm:/tmp/
  vm_ssh $VM 'zsh /tmp/golden_setup.zsh; rc=$?; rm -f /tmp/golden_setup.zsh; exit $rc'
  note "shutting down $VM"
  vm_shutdown $VM
}

# Starts the VM with a window unless it runs, and waits for the session.
start_window() {
  if [[ $(tart list --source local | awk -v n=$VM '$2 == n { print $NF }') != running ]]; then
    vm_wait_for_slot 0
    note "starting $VM in a window"
    vm_start $VM $LOG window
  fi
  vm_wait_ready $VM 300
}

grant() {
  start_window
  vm_scp $VM $VM_DIR/guest/tcc_check.zsh vm:/tmp/
  note "asking for the permissions"
  # In the background: the request waits until the dialog is answered, and
  # the dialog goes away if the SSH session ends.
  nohup zsh -c "source ${(q)VM_DIR}/common.zsh; vm_ssh $VM 'zsh /tmp/tcc_check.zsh --ask'" \
    >>$LOG 2>&1 &!
  cat <<'STEPS'

In the VM window (user admin, password admin). Everything run over SSH counts
as /usr/libexec/sshd-keygen-wrapper for these permissions.
  1. If a dialog asks whether "sshd-keygen-wrapper" may control "System
     Events", click Allow. (Automation)
  2. If a dialog then asks for Accessibility, open System Settings from it.
     In System Settings > Privacy & Security > Accessibility, turn on
     "sshd-keygen-wrapper". If it is not listed: click +, press Cmd+Shift+G,
     type /usr/libexec/sshd-keygen-wrapper, press Return, click Open.
  3. System Settings > Privacy & Security > Screen & System Audio Recording:
     turn on "sshd-keygen-wrapper" (or add it with + as above). If macOS
     offers to quit it, click Later.
  4. Leave the VM running, then run: tools/mozcot_vm/make_golden.zsh finish
STEPS
}

finish() {
  vm_exists $VM || die "no $VM; run prepare and grant first"
  start_window
  vm_scp $VM $VM_DIR/guest/tcc_check.zsh vm:/tmp/
  note "checking the permissions"
  vm_ssh $VM 'zsh /tmp/tcc_check.zsh; rc=$?; rm -f /tmp/tcc_check.zsh; exit $rc' ||
    die "the permissions are not all given; see above, then run finish again"
  note "shutting down $VM"
  vm_shutdown $VM
}

case $action in
  prepare)
    if vm_exists $VM_GOLDEN && (( ! force )); then
      die "$VM_GOLDEN exists; use --force to make it again"
    fi
    if [[ ! -f $VM_KEY ]]; then
      note "making the key $VM_KEY"
      mkdir -p -m 700 ${VM_KEY:h}
      ssh-keygen -q -t ed25519 -N '' -C mozcot-vm -f $VM_KEY
    fi
    vm_destroy $VM
    trap 'vm_destroy $VM' EXIT
    trap 'exit 130' INT TERM HUP
    vm_guarded prepare
    trap - EXIT
    note "prepared $VM; next: $0 grant"
    ;;
  grant)
    vm_exists $VM || die "no $VM; run prepare first"
    vm_guarded grant
    ;;
  finish)
    vm_guarded finish
    if vm_exists $VM_GOLDEN; then
      tart delete $VM_GOLDEN
      rm -f "$VM_STATE/known_hosts.$VM_GOLDEN"
    fi
    tart rename $VM $VM_GOLDEN
    rm -f "$VM_STATE/known_hosts.$VM"
    note "made $VM_GOLDEN"
    ;;
  discard)
    vm_destroy $VM
    note "deleted $VM"
    ;;
esac
