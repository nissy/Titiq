#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs in the throwaway VM over SSH (see ../e2e_textedit.zsh), by run.zsh.
# A first installation ends with a logout (#221), so run.zsh restarts the VM
# after it; an upgrade needs no new login session.
#   1. Fresh install: installs Titiq.pkg, runs its postinstall as a GUI
#      install does (it loads the LaunchAgents, registers the input source
#      and starts Titiq.app) and allows the input source in macOS's
#      confirmation. The installer must ask for a logout. After a new login,
#      selects Titiq's Hiragana input source, types "nihon"
#      and Return into a plain-text TextEdit document, saves it and checks
#      that the file then holds "日本".
#   2. Upgrade: installs Titiq.pkg again while TextEdit stays open, types
#      again at once and checks that a new Titiq process answered. The
#      installer must not ask for a logout.
#   With other.pkg (Mozc or Mozkey, which install Mozc.app): installs it
#   first and starts its converter, checks after each Titiq install that
#   its files are there and its converter still runs, and at the end
#   installs it again and checks that Titiq's files are there, that
#   Titiq's processes still run and that Titiq still types.
# Screenshots, logs and result.txt go to $TITIQ_VM_OUT.
#
#   e2e_textedit.zsh    (Titiq.pkg and tis_tool in the current folder)
#
# Keys go through System Events and screenshots through screencapture. Over
# SSH both need the permissions that the golden VM gives
# /usr/libexec/sshd-keygen-wrapper (see ../make_golden.zsh). TextEdit is not
# scripted: the result is read from the saved file.

emulate -L zsh
setopt err_exit no_unset pipe_fail

source ./textedit_setup.zsh || exit 4
# Every way out records the input stages of an unfinished proof (#221),
# also a failure inside a function (at_end in setup_flow.zsh).
guest_end() { input_record; }
trap 'at_end $?' EXIT
trap 'at_end $?' ZERR

# Selects Hiragana, types into a new TextEdit document $1.txt and checks the
# saved file. $1 also names the screenshots.
type_and_check() {
  local label=$1 doc=$HOME/titiq_vm/$1.txt
  step "$label: opening TextEdit"
  : > $doc
  /usr/bin/open -a TextEdit $doc
  local i
  for (( i = 0; i < 20; i++ )); do
    [[ $(keys 'name of first process whose frontmost is true') == TextEdit ]] && break
    sleep 0.5
  done
  sleep 1

  input_begin $label
  input_select=failed
  ./tis_tool select $HIRAGANA 2>> $OUT/register.log || {
    shot $label-1-select-failed
    fail "cannot select $HIRAGANA; see register.log and input_sources.txt"
  }
  input_select=ok
  # An app takes up an input source selected through TIS only when it is
  # activated again: switch to Finder and back.
  /usr/bin/open -a Finder
  sleep 2
  /usr/bin/open -a TextEdit
  # Let the input method and its converter start.
  sleep 3
  record_startup "$label-before-input"
  local current content
  input_current=unknown
  current=$(./tis_tool current)
  input_current=$(setup_source_word "$current" $HIRAGANA)
  step "$label: selected input source: $current"
  shot $label-1-before
  [[ $current == $HIRAGANA ]] || fail "the selected input source is $current"

  # Key codes of the US layout rather than text.
  step "$label: typing"
  input_typed=unknown
  keys 'key code {45, 34, 4, 31, 45}'  # n i h o n
  sleep 2
  # Commit the live conversion with Return. This check does not send Space.
  shot $label-2-composing
  keys 'key code 36'  # Return
  sleep 1
  shot $label-3-committed
  keys 'keystroke "s" using command down'
  sleep 2
  shot $label-4-saved

  # Command substitution strips trailing newlines, including an accidental
  # Return passed through by the IME. Compare the complete file in the guest.
  # Read with trailing newlines kept, only to name the kind of text.
  if [[ -f $doc && ! -L $doc && -r $doc ]]; then
    content=''
    IFS= read -r -d '' content < "$doc" || true
    input_typed=$(setup_input_kind "$content" "$EXPECTED")
  fi
  printf '%s' "$EXPECTED" | /usr/bin/cmp -s - "$doc" 2>/dev/null ||
    fail "$label: saved text did not match"
  input_record
  step "$label: saved text matched"
}

# Whether the installer's log $1 asks for a logout (distribution.xml).
asks_logout() { grep -q 'requires logging out' $OUT/$1; }

# Upgrade: install again while TextEdit stays open. The postinstall stops the
# running Titiq and starts the new one.
upgrade() {
  local before after
  before=$(pgrep -x $PRODUCT) || fail "no $PRODUCT process before the upgrade"
  step "installing Titiq.pkg again"
  sudo installer -pkg ./Titiq.pkg -target / > $OUT/installer-upgrade.log 2>&1 ||
    fail "installer (upgrade)"
  asks_logout installer-upgrade.log && fail "the upgrade asks for a logout"
  type_and_check upgrade
  after=$(pgrep -x $PRODUCT) || fail "no $PRODUCT process after the upgrade"
  step "$PRODUCT process: $before before, $after after"
  [[ $before != $after ]] || fail "the upgrade did not restart $PRODUCT (process $before)"
}

# Installs other.pkg and starts its converter (launchd loads it only at the
# next login otherwise).
other_install() {
  step "installing other.pkg ($1)"
  sudo installer -pkg ./other.pkg -target / > $OUT/other-installer-$1.log 2>&1 ||
    fail "installer of other.pkg ($1)"
  other_start
}

other_start() {
  /bin/launchctl bootstrap gui/$UID $OTHER_AGENT 2>/dev/null || true
  /bin/launchctl kickstart gui/$UID/$OTHER_ID.Converter ||
    fail "cannot start the converter of other.pkg"
  sleep 2
  other_pid=$(pgrep -x MozcConverter) || fail "the converter of other.pkg does not run"
  step "other.pkg: MozcConverter $other_pid"
}

# Titiq's installer must leave other.pkg's files and processes alone.
other_check() {
  [[ -d $OTHER_APP && -f $OTHER_AGENT && -d /Applications/Mozc ]] ||
    fail "$1: files of other.pkg are gone"
  local pid
  pid=$(pgrep -x MozcConverter) || fail "$1: the converter of other.pkg was stopped"
  [[ $pid == $other_pid ]] || fail "$1: the converter of other.pkg was restarted"
  step "$1: other.pkg's files and converter ($pid) are untouched"
}

# other.pkg's installer must leave Titiq's files and processes alone.
titiq_check_after_other() {
  local before_app before_converter after_app after_converter
  before_app=$(pgrep -x $PRODUCT) || fail "no $PRODUCT process before other.pkg"
  before_converter=$(pgrep -x ${PRODUCT}Converter) ||
    fail "no ${PRODUCT}Converter process before other.pkg"
  other_install again
  [[ -d $APP && -f /Library/LaunchAgents/$BUNDLE_ID.Converter.plist &&
     -d /Applications/$PRODUCT ]] || fail "other.pkg removed Titiq's files"
  after_app=$(pgrep -x $PRODUCT) || fail "other.pkg stopped $PRODUCT"
  after_converter=$(pgrep -x ${PRODUCT}Converter) ||
    fail "other.pkg stopped ${PRODUCT}Converter"
  [[ $before_app == $after_app && $before_converter == $after_converter ]] ||
    fail "other.pkg restarted Titiq's processes"
  step "other.pkg left Titiq's files and processes alone"
  type_and_check after-other
}

chmod +x ./tis_tool
other_pid=
if [[ $TITIQ_VM_PASS == 1 ]]; then
  [[ -f ./other.pkg ]] && other_install first
  install_and_allow
  asks_logout installer.log || fail "the first installation does not ask for a logout"
  [[ -n $other_pid ]] && other_check "fresh install"
  step "first installation done; a new login session follows"
  exit 100
fi
[[ -f ./other.pkg ]] && other_start
type_and_check fresh
upgrade
if [[ -n $other_pid ]]; then
  other_check "upgrade"
  titiq_check_after_other
  print -- "PASS: \"$EXPECTED\" after a first installation and a new login, and with no new login after an upgrade and other.pkg's install, next to other.pkg" > $OUT/result.txt
else
  print -- "PASS: \"$EXPECTED\" after a first installation and a new login, and after an upgrade with no new login" > $OUT/result.txt
fi
step "PASS"
