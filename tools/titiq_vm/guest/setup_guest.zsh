# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause

# Normal and diagnostic callers provide their own access checks and evidence
# destinations. Never source a guest entry point to get its functions.
[[ -n ${SSH_CONNECTION:-} && $HOME == /Users/admin &&
   ${TITIQ_VM_OUT:-} == "$HOME/titiq_vm/out" && $PWD == "$HOME/titiq_vm/in" &&
   ${PWD:A} == "$PWD" && $(/usr/bin/id -un) == admin &&
   $(/usr/bin/stat -f '%Su' /dev/console) == admin &&
   $(/usr/sbin/sysctl -n hw.model) == VirtualMac* ]] || return 4
source ./setup_flow.zsh || return 4

setup_action() {
  local sources post="$setup_work/expanded/Titiq.pkg/Scripts/postinstall"
  case $1 in
    open-settings) /usr/bin/open -b com.apple.systempreferences ;;
    ready-before|ready-after|allow-before|allow-after) setup_access ;;
    ready|allow)
      ui_result=$(/usr/bin/osascript ./allow_input.applescript "$1") ;;
    install)
      ( umask 022; /usr/bin/sudo -n /usr/sbin/installer -pkg ./Titiq.pkg -target / ) \
        > "$setup_install_log" 2>&1 ;;
    expand)
      /usr/sbin/pkgutil --expand ./Titiq.pkg "$setup_work/expanded" > "$setup_post_log" 2>&1 ;;
    postinstall)
      # A command-line install skips GUI input source registration.
      [[ -f $post && ! -L $post && ${post:A} == "$post" ]] || return 4
      ( umask 022; /usr/bin/sudo -n /bin/sh "$post" ./Titiq.pkg / / ) \
        >> "$setup_post_log" 2>&1 || return 4
      setup_installed ;;
    enabled)
      setup_wait_enabled || return 4
      print -r -- "$sources" > "$setup_sources_log" ;;
    *) return 4 ;;
  esac
}

setup_read_sources() { sources=$(./tis_tool list) }
# Observation reads (#221) are bounded so they can never hold up a step.
setup_observe_read() { sources=$(/usr/bin/perl -e 'alarm 2; exec @ARGV' ./tis_tool list) }
setup_pause() { sleep 0.2 }
