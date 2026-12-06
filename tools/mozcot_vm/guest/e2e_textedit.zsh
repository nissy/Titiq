#!/bin/zsh
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs in the throwaway VM over SSH (see ../e2e_textedit.zsh), by run.zsh, in
# two passes:
#   1. Installs Mozc.pkg, registers the input source, allows it in macOS's
#      confirmation and asks run.zsh for a new login session (exit 100):
#      macOS loads the converter's LaunchAgent only at login.
#   2. Selects Mozcot's Hiragana input source, types "nihon" and Return into
#      a plain-text TextEdit document, saves it and checks that the file then
#      holds "日本".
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
readonly DOC=$HOME/mozcot_vm/e2e.txt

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

# Pass 1: install, register, allow; then ask for a new login session.
install_and_allow() {
  { sw_vers; uname -m; spctl --status || true; csrutil status || true; } > $OUT/system.txt 2>&1
  ./tis_tool list > $OUT/input_sources-before.txt

  step "installing Mozc.pkg"
  sudo installer -pkg ./Mozc.pkg -target / > $OUT/installer.log 2>&1 || fail "installer"
  pkgutil --pkg-info org.mozc.pkg.JapaneseInput >> $OUT/installer.log 2>&1 || true

  # The package's postinstall registers the input source only for GUI
  # installs (COMMAND_LINE_INSTALL is 1 here). Do what it does for the
  # logged-in user.
  step "registering the input source"
  "$APP/Contents/MacOS/Mozc" --register_input_source 2> $OUT/register.log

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
  step "asking for a new login session"
  exit 100
}

# Pass 2: select Hiragana, type into TextEdit, check the saved file.
type_and_check() {
  [[ -f $OUT/input_sources.txt ]] || fail "pass 2 without pass 1"
  step "opening TextEdit"
  : > $DOC
  /usr/bin/open -a TextEdit $DOC
  local i
  for (( i = 0; i < 20; i++ )); do
    [[ $(keys 'name of first process whose frontmost is true') == TextEdit ]] && break
    sleep 0.5
  done
  sleep 1

  ./tis_tool select $HIRAGANA 2>> $OUT/register.log || {
    shot 1-select-failed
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
  step "selected input source: $current"
  shot 1-before
  [[ $current == $HIRAGANA ]] || fail "the selected input source is $current"

  # Key codes of the US layout rather than text.
  step "typing"
  keys 'key code {45, 34, 4, 31, 45}'  # n i h o n
  sleep 2
  # Mozcot converts as you type (live conversion): the composition already
  # shows the first candidate, and Space would move to the next one. Return
  # commits what is shown.
  shot 2-composing
  keys 'key code 36'  # Return
  sleep 1
  shot 3-committed
  keys 'keystroke "s" using command down'
  sleep 2
  shot 4-saved

  local text
  text=$(<$DOC)
  cp $DOC $OUT/e2e.txt
  [[ $text == $EXPECTED ]] ||
    fail "the saved document holds \"$text\", expected \"$EXPECTED\""
  print -- "PASS: the saved document holds \"$text\"" > $OUT/result.txt
  step "PASS: the saved document holds \"$text\""
}

chmod +x ./tis_tool
case ${MOZCOT_VM_PASS:-1} in
  1) install_and_allow ;;
  2) type_and_check ;;
  *) fail "unexpected pass ${MOZCOT_VM_PASS}" ;;
esac
