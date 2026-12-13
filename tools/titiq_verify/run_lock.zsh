# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# One run of the checkers at a time. verify.zsh and compare.zsh start Zenz
# scorers and converters on sockets that every run of the checkers shares
# (titiq-verify-zenz, titiq-verify-cost-v1, in the user's own temporary
# folder), so two runs side by side take each other's scorer. Sourced by both;
# take_checker_lock waits until no other run holds the lock.
#
# The lock is an fcntl lock (zsystem flock) on a file next to those sockets.
# It belongs to the shell that took it and goes away when that shell exits,
# however it exits (Ctrl+C, an error, kill -9), so a stopped run never leaves
# the next one waiting. Programs the shell starts do not hold it.

zmodload -F zsh/system b:zsystem

# Takes the lock for the rest of the calling shell, printing who holds it
# while waiting. $1 is the name to print (verify, verify --manual, compare),
# $2 the tree.
take_checker_lock() {
  local name=$1 tree=$2 temp
  temp=$(/usr/bin/getconf DARWIN_USER_TEMP_DIR) && [[ -d $temp ]] ||
    { print -u2 -- "$name: no temporary folder for the run lock"; return 2 }
  typeset -g CHECKER_LOCK_FILE=${temp:A}/titiq-verify-run.lock
  typeset -g CHECKER_LOCK_FD
  [[ -f $CHECKER_LOCK_FILE ]] || : >> $CHECKER_LOCK_FILE
  if ! zsystem flock -t 0 -f CHECKER_LOCK_FD $CHECKER_LOCK_FILE 2>/dev/null; then
    local holder
    holder=$(<$CHECKER_LOCK_FILE.owner) 2>/dev/null || holder=
    print -u2 -- "$name: waiting for another run of the checkers to finish${holder:+ ($holder)}"
    # There is no limit: a run can take an hour, and --manual stays until its
    # window is closed. Every minute the wait says who still holds the lock,
    # so a stuck run can be found and stopped.
    local -i waited=0 rc
    while true; do
      zsystem flock -t 60 -i 1 -f CHECKER_LOCK_FD $CHECKER_LOCK_FILE 2>/dev/null && break
      rc=$?
      (( rc == 2 )) ||
        { print -u2 -- "$name: could not take the run lock"; return 2 }
      (( waited += 1 ))
      holder=$(<$CHECKER_LOCK_FILE.owner) 2>/dev/null || holder=
      print -u2 -- "$name: still waiting after $waited min${holder:+ ($holder)}"
    done
    print -u2 -- "$name: the other run finished; starting"
  fi
  # Who holds it, for the message above. In a file of its own: opening and
  # closing the locked file again would drop the fcntl lock.
  print -r -- "$name, pid $$, $tree" >| $CHECKER_LOCK_FILE.owner
}

# Call under the checker lock. Keep YYYYMMDD-HHMMSS for the first run,
# then append four digits so ordinary and failed runs still sort by name.
# Either archive may already have pruned the first run of this second.
create_checker_run() {
  local root=$1 stamp name previous
  mkdir -p -- "$root" || return 2
  # ln would create a link inside a real directory or overwrite a file.
  [[ ! -e "$root/latest" || -L "$root/latest" ]] ||
    { print -u2 -- "not a symlink: $root/latest"; return 2 }
  stamp=$(date +%Y%m%d-%H%M%S) || return 2
  name=$stamp
  for previous in "$root"/{,failures/}"$stamp"(|[0-9][0-9][0-9][0-9])(N:t); do
    [[ $previous < $name ]] && continue
    [[ $previous != ${stamp}9999 ]] ||
      { print -u2 -- "too many checker runs for $stamp"; return 2 }
    printf -v name '%s%04d' "$stamp" $(( ${previous#$stamp} + 1 )) || return 2
  done
  mkdir -- "$root/$name" || return 2
  ln -sfn "$name" "$root/latest" || return 2
  print -r -- "$root/$name"
}
