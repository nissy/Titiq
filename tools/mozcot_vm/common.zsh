# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared settings and helpers of the tools/mozcot_vm scripts. Sourced, not
# run. See docs/mozcot_vm.md.
#
# Environment: MOZCOT_VM_GOLDEN (the golden VM, default mozcot-golden),
# MOZCOT_VM_VANILLA (the downloaded image, default mozcot-vanilla),
# MOZCOT_VM_KEY (default ~/.ssh/mozcot_vm_ed25519).

readonly VM_DIR=${${(%):-%x}:A:h}
readonly VM_GOLDEN=${MOZCOT_VM_GOLDEN:-mozcot-golden}
readonly VM_VANILLA=${MOZCOT_VM_VANILLA:-mozcot-vanilla}
readonly VM_KEY=${MOZCOT_VM_KEY:-$HOME/.ssh/mozcot_vm_ed25519}
# Per-VM known_hosts files live here, outside the repository and outside
# ~/.ssh/known_hosts.
readonly VM_STATE=$HOME/Library/Application\ Support/mozcot-vm
readonly VM_USER=admin
readonly VM_CPU=4
readonly VM_MEMORY_MB=8192
# Virtualization.framework runs at most two macOS VMs at a time.
readonly VM_MAX_RUNNING=2

# Runs function $1 in a subshell with err_exit and returns its status.
# The scripts run their VM steps this way and delete the VM afterwards in an
# EXIT trap of the main shell: zsh 5.9 does not run the EXIT trap when
# err_exit fires inside a function, so a trap alone would leave the VM.
vm_guarded() {
  setopt local_options no_err_exit
  ( setopt err_exit; $1 )
}

die() { print -u2 -- "${ZSH_ARGZERO:t:r}: $*"; exit 2; }
note() { print -- "${ZSH_ARGZERO:t:r}: $*"; }

command -v tart >/dev/null || die "tart not found (brew install openai/tools/tart)"

# Prints the number of macOS VMs that are running now.
vm_running_count() {
  # The last column of the text listing is the state.
  tart list --source local | awk 'NR > 1 && $NF == "running" { n++ } END { print n + 0 }'
}

vm_exists() { tart get $1 >/dev/null 2>&1; }

# Waits until fewer than VM_MAX_RUNNING VMs run, for at most $1 seconds.
vm_wait_for_slot() {
  local deadline=$(( SECONDS + $1 )) n
  while true; do
    n=$(vm_running_count)
    (( n < VM_MAX_RUNNING )) && return 0
    (( SECONDS < deadline )) ||
      die "$n VMs are running already (macOS allows $VM_MAX_RUNNING); see 'tart list'"
    note "waiting: $n VMs are running"
    sleep 15
  done
}

# Starts VM $1 in the background, its output in $2. Nothing is shared with
# this Mac: no folder (no --dir), no clipboard, no audio. With $3 "window" it
# gets a window and keeps running after this script ends; otherwise it has no
# window, and vm_pid is set.
vm_start() {
  if [[ ${3:-} == window ]]; then
    nohup tart run --no-audio --no-clipboard $1 >$2 2>&1 &!
    vm_pid=
  else
    tart run --no-graphics --no-audio --no-clipboard $1 >$2 2>&1 &
    vm_pid=$!
  fi
}

# Shuts VM $1 down from the inside and waits up to 120 s for it to stop;
# stops it from outside after that.
vm_shutdown() {
  local deadline=$(( SECONDS + 120 ))
  vm_ssh $1 'sudo shutdown -h now' >/dev/null 2>&1 || true
  until [[ $(tart list --source local | awk -v n=$1 '$2 == n { print $NF }') == stopped ]]; do
    if (( SECONDS >= deadline )); then
      tart stop --timeout 30 $1 || true
      break
    fi
    sleep 2
  done
}

# Sets the array ssh_opts to the ssh/scp options for VM $1. Each VM gets
# its own known_hosts file: StrictHostKeyChecking=accept-new takes the key on
# the first connection (every clone is a new machine with a new address; the
# VM is reachable only from this Mac, on Tart's host-only NAT) and checks it
# on every later connection to that VM.
vm_ssh_opts() {
  ssh_opts=(-i $VM_KEY -o IdentitiesOnly=yes -o BatchMode=yes
    -o StrictHostKeyChecking=accept-new
    -o "UserKnownHostsFile=$VM_STATE/known_hosts.$1"
    -o ConnectTimeout=5 -o ServerAliveInterval=15 -o LogLevel=ERROR)
}

# Runs a command in VM $1 (the rest of the arguments, as one shell line).
vm_ssh() {
  local vm=$1 ip
  local -a ssh_opts
  shift
  ip=$(tart ip $vm)
  vm_ssh_opts $vm
  /usr/bin/ssh $ssh_opts $VM_USER@$ip "$@"
}

# Copies files: vm_scp <vm> <scp arguments>, with "vm:" before a VM path.
vm_scp() {
  local vm=$1 ip
  local -a ssh_opts
  shift
  ip=$(tart ip $vm)
  vm_ssh_opts $vm
  /usr/bin/scp -q $ssh_opts "${@/#vm:/$VM_USER@$ip:}"
}

# Waits up to $2 seconds until VM $1 answers SSH and its login session is up
# (auto-login: the Dock and Finder run for the user).
vm_wait_ready() {
  local vm=$1 deadline=$(( SECONDS + $2 ))
  tart ip --wait $2 $vm >/dev/null || die "$vm got no IP address"
  until vm_ssh $vm 'pgrep -qxu "$USER" Dock && pgrep -qxu "$USER" Finder' 2>/dev/null; do
    (( SECONDS < deadline )) || die "$vm: no SSH or no login session after $2 s"
    [[ -z ${vm_pid:-} ]] || kill -0 $vm_pid 2>/dev/null || die "$vm stopped while booting"
    sleep 3
  done
}

# Waits up to $3 seconds until VM $1 has started again (its kern.boottime is
# no longer $2) and its login session is up.
vm_wait_rebooted() {
  local vm=$1 old=$2 deadline=$(( SECONDS + $3 )) now
  while true; do
    now=$(vm_ssh $vm 'sysctl -n kern.boottime' 2>/dev/null) || now=
    [[ -n $now && $now != $old ]] && break
    (( SECONDS < deadline )) || die "$vm did not restart within $3 s"
    sleep 3
  done
  vm_wait_ready $vm $(( deadline - SECONDS > 30 ? deadline - SECONDS : 30 ))
}

# Stops VM $1 if it runs and deletes it, with its known_hosts file. Never
# fails, so that it can run from a trap.
vm_destroy() {
  tart stop --timeout 30 $1 >/dev/null 2>&1 || true
  [[ -z ${vm_pid:-} ]] || wait $vm_pid 2>/dev/null || true
  tart delete $1 >/dev/null 2>&1 || true
  rm -f "$VM_STATE/known_hosts.$1"
}
