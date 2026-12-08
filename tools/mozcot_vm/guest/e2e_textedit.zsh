#!/bin/zsh
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs in the throwaway VM over SSH (see ../e2e_textedit.zsh), by run.zsh.
# There is no new login session anywhere: the installer must not need one.
#   1. Fresh install: installs Mozc.pkg, runs its postinstall as a GUI
#      install does (it loads the LaunchAgents, registers the input source
#      and starts Mozc.app) and allows the input source in macOS's
#      confirmation. Selects Mozcot's Hiragana input source, types "nihon"
#      and Return into a plain-text TextEdit document, saves it and checks
#      that the file then holds "日本".
#   2. Upgrade: installs Mozc.pkg again while TextEdit stays open, types
#      again and checks that a new Mozc process answered.
# Screenshots, logs and result.txt go to $MOZCOT_VM_OUT.
#
#   e2e_textedit.zsh    (Mozc.pkg and tis_tool in the current folder)
#
# Keys go through System Events and screenshots through screencapture. Over
# SSH both need the permissions that the golden VM gives
# /usr/libexec/sshd-keygen-wrapper (see ../make_golden.zsh). TextEdit is not
# scripted: the result is read from the saved file.

emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly OUT=$MOZCOT_VM_OUT
readonly APP='/Library/Input Methods/Mozc.app'
readonly HIRAGANA=org.mozc.inputmethod.Japanese.base
readonly EXPECTED=日本

step() { print -- "e2e: $*"; }
shot() { /usr/sbin/screencapture -x $OUT/$1.png || step "screenshot $1 failed"; }
keys() { /usr/bin/osascript -e "tell application \"System Events\" to $1"; }
# Saves what helps to find out why a run failed.
diagnose() {
  { pgrep -fl -i mozc || true; } > $OUT/processes.txt
  [[ -d ~/Library/Logs/Mozc ]] && cp -R ~/Library/Logs/Mozc $OUT/mozc-logs || true
  codesign -dv --verbose=2 "$APP" > $OUT/codesign.txt 2>&1 || true
  spctl --assess -vv --type execute "$APP" >> $OUT/codesign.txt 2>&1 || true
  /usr/bin/log show --last 3m --style compact \
    --predicate 'process CONTAINS[c] "mozc" OR eventMessage CONTAINS[c] "mozc"' \
    > $OUT/system-log.txt 2>&1 || true
}
fail() {
  print -- "FAIL: $*" > $OUT/result.txt
  step "FAIL: $*"
  diagnose
  exit 1
}

# Fresh install: install, do what a GUI install does, allow.
install_and_allow() {
  { sw_vers; uname -m; spctl --status || true; csrutil status || true; } > $OUT/system.txt 2>&1
  ./tis_tool list > $OUT/input_sources-before.txt

  step "installing Mozc.pkg"
  sudo installer -pkg ./Mozc.pkg -target / > $OUT/installer.log 2>&1 || fail "installer"
  pkgutil --pkg-info org.mozc.pkg.JapaneseInput >> $OUT/installer.log 2>&1 || true

  # For a command-line install (COMMAND_LINE_INSTALL is 1 above) the
  # package's postinstall does not register the input source. Run the packaged postinstall again as the Installer app runs
  # it: as root, without that variable (sudo does not pass it on).
  step "running the package's postinstall as a GUI install does"
  pkgutil --expand ./Mozc.pkg $HOME/mozcot_vm/expanded > $OUT/postinstall.log 2>&1 ||
    fail "cannot expand the package"
  local postinstall=$HOME/mozcot_vm/expanded/Mozc.pkg/Scripts/postinstall
  [[ -f $postinstall ]] || fail "no postinstall in the package"
  sudo /bin/sh $postinstall ./Mozc.pkg / / >> $OUT/postinstall.log 2>&1 || fail "postinstall"

  # macOS asks before it enables a third-party input source, in a sheet of
  # System Settings. Click its Allow button only when the sheet is exactly
  # that question about Mozcot; anything else fails the run. This happens
  # only here, in the throwaway VM, never in the golden VM or on the host.
  step "allowing Mozcot in the confirmation"
  sleep 2
  shot 0-confirmation
  local allow
  allow=$(/usr/bin/osascript <<'AS'
tell application "System Events"
  repeat 30 times
    if exists process "System Settings" then
      tell process "System Settings"
        repeat with w in windows
          if (count of sheets of w) > 0 then
            set sh to sheet 1 of w
            set texts to value of static texts of sh
            set labels to description of buttons of sh
            if (count of texts) is 0 then return "no text in the sheet"
            set question to item 1 of texts as text
            if question is not "“Mozcot”が“Mozcot”を有効にすることを許可しますか?" then return "unexpected sheet: " & question
            if labels is not {"許可しない", "許可"} then return "unexpected buttons"
            click (first button of sh whose description is "許可")
            return "allowed"
          end if
        end repeat
      end tell
    end if
    delay 0.5
  end repeat
  return "no confirmation sheet"
end tell
AS
  )
  step "confirmation: $allow"
  [[ $allow == allowed ]] || { shot 0-unexpected; fail "confirmation: $allow"; }
  sleep 2
  ./tis_tool list > $OUT/input_sources.txt
  grep -q "^org.mozc.inputmethod.Japanese enabled=true" $OUT/input_sources.txt || {
    shot 0-not-enabled
    fail "Mozcot is not enabled after the confirmation; see input_sources.txt"
  }
}

# Selects Hiragana, types into a new TextEdit document $1.txt and checks the
# saved file. $1 also names the screenshots.
type_and_check() {
  local label=$1 doc=$HOME/mozcot_vm/$1.txt
  step "$label: opening TextEdit"
  : > $doc
  /usr/bin/open -a TextEdit $doc
  local i
  for (( i = 0; i < 20; i++ )); do
    [[ $(keys 'name of first process whose frontmost is true') == TextEdit ]] && break
    sleep 0.5
  done
  sleep 1

  ./tis_tool select $HIRAGANA 2>> $OUT/register.log || {
    shot $label-1-select-failed
    fail "cannot select $HIRAGANA; see register.log and input_sources.txt"
  }
  # An app takes up an input source selected through TIS only when it is
  # activated again: switch to Finder and back.
  /usr/bin/open -a Finder
  sleep 2
  /usr/bin/open -a TextEdit
  # Let the input method and its converter start.
  sleep 3
  local current
  current=$(./tis_tool current)
  step "$label: selected input source: $current"
  shot $label-1-before
  [[ $current == $HIRAGANA ]] || fail "the selected input source is $current"

  # Key codes of the US layout rather than text.
  step "$label: typing"
  keys 'key code {45, 34, 4, 31, 45}'  # n i h o n
  sleep 2
  # Mozcot converts as you type (live conversion): the composition already
  # shows the first candidate, and Space would move to the next one. Return
  # commits what is shown.
  shot $label-2-composing
  keys 'key code 36'  # Return
  sleep 1
  shot $label-3-committed
  keys 'keystroke "s" using command down'
  sleep 2
  shot $label-4-saved

  local text
  text=$(<$doc)
  cp $doc $OUT/$label.txt
  [[ $text == $EXPECTED ]] ||
    fail "$label: the saved document holds \"$text\", expected \"$EXPECTED\""
  step "$label: the saved document holds \"$text\""
}

# Upgrade: install again while TextEdit stays open. The postinstall stops the
# running Mozc and starts the new one.
upgrade() {
  local before after
  before=$(pgrep -x Mozc) || fail "no Mozc process before the upgrade"
  step "installing Mozc.pkg again"
  sudo installer -pkg ./Mozc.pkg -target / > $OUT/installer-upgrade.log 2>&1 ||
    fail "installer (upgrade)"
  type_and_check upgrade
  after=$(pgrep -x Mozc) || fail "no Mozc process after the upgrade"
  step "Mozc process: $before before, $after after"
  [[ $before != $after ]] || fail "the upgrade did not restart Mozc (process $before)"
}

chmod +x ./tis_tool
install_and_allow
type_and_check fresh
upgrade
print -- "PASS: \"$EXPECTED\" after a fresh install and after an upgrade, with no new login" > $OUT/result.txt
step "PASS"
