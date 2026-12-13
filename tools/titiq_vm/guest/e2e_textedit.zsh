#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs in the throwaway VM over SSH (see ../e2e_textedit.zsh), by run.zsh.
# There is no new login session anywhere: the installer must not need one.
#   1. Fresh install: installs Titiq.pkg, runs its postinstall as a GUI
#      install does (it loads the LaunchAgents, registers the input source
#      and starts Titiq.app) and allows the input source in macOS's
#      confirmation. Selects Titiq's Hiragana input source, types "nihon"
#      and Return into a plain-text TextEdit document, saves it and checks
#      that the file then holds "日本".
#   2. Upgrade: installs Titiq.pkg again while TextEdit stays open, types
#      again and checks that a new Titiq process answered.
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

readonly OUT=$TITIQ_VM_OUT
# Titiq's names (src/config.bzl): MACOS_PRODUCT_NAME, MACOS_BUNDLE_ID_PREFIX
# and MACOS_PKG_ID.
readonly PRODUCT=Titiq
readonly BUNDLE_ID=io.github.nissy.inputmethod.Titiq
readonly PKG_ID=io.github.nissy.pkg.Titiq
readonly APP="/Library/Input Methods/$PRODUCT.app"
readonly HIRAGANA=$BUNDLE_ID.base
readonly EXPECTED=日本
# The names of Mozc and Mozkey, for the check with other.pkg.
readonly OTHER_APP='/Library/Input Methods/Mozc.app'
readonly OTHER_ID=org.mozc.inputmethod.Japanese
readonly OTHER_AGENT=/Library/LaunchAgents/$OTHER_ID.Converter.plist

step() { print -- "e2e: $*"; }
shot() { /usr/sbin/screencapture -x $OUT/$1.png || step "screenshot $1 failed"; }
keys() { /usr/bin/osascript -e "tell application \"System Events\" to $1"; }

# The service can be registered before launchd assigns a PID. Observe the
# GUI domain used by postinstall without starting or restarting anything.
record_startup() {
  local name pid pids target=gui/$UID/$BUNDLE_ID.Converter
  print -r -- "[$1]"
  for name in $PRODUCT ${PRODUCT}Converter; do
    if pids=$(pgrep -xu "$UID" "$name" 2>/dev/null); then
      for pid in ${(f)pids}; do
        [[ $pid == <-> ]] && print -r -- "$name pid = $pid"
      done
    else
      print -r -- "$name pgrep status = $?"
    fi
  done
  print -r -- "service = $target"
  # Never save a launchctl dump. Arguments and environment variables are
  # nested under the top-level fields and may contain private information.
  /bin/launchctl print "$target" 2>/dev/null | /usr/bin/awk '
    sub(/^\t/, "") {
      if (/^state = (running|not running|waiting|spawn scheduled|spawning|exited|suspended)$/ ||
          /^(pid|runs|active count|last exit code) = -?[0-9]+$/ ||
          /^last exit code = \(never exited\)$/) print
      if (/^last terminating signal = .*: [0-9]+$/)
        print "last terminating signal = " $NF
    }
  ' || print -r -- "launchctl print status = $?"
} >> $OUT/processes.txt

# Saves what helps to find out why a run failed.
diagnose() {
  record_startup failure || true
  codesign -dv --verbose=2 "$APP" > $OUT/codesign.txt 2>&1 || true
  spctl --assess -vv --type execute "$APP" >> $OUT/codesign.txt 2>&1 || true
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

  step "installing Titiq.pkg"
  sudo installer -pkg ./Titiq.pkg -target / > $OUT/installer.log 2>&1 || fail "installer"
  pkgutil --pkg-info $PKG_ID >> $OUT/installer.log 2>&1 || true

  # For a command-line install (COMMAND_LINE_INSTALL is 1 above) the
  # package's postinstall does not register the input source. Run the packaged postinstall again as the Installer app runs
  # it: as root, without that variable (sudo does not pass it on).
  step "running the package's postinstall as a GUI install does"
  pkgutil --expand ./Titiq.pkg $HOME/titiq_vm/expanded > $OUT/postinstall.log 2>&1 ||
    fail "cannot expand the package"
  local postinstall=$HOME/titiq_vm/expanded/$PRODUCT.pkg/Scripts/postinstall
  [[ -f $postinstall ]] || fail "no postinstall in the package"
  sudo /bin/sh $postinstall ./Titiq.pkg / / >> $OUT/postinstall.log 2>&1 || fail "postinstall"
  record_startup postinstall

  # macOS asks before it enables a third-party input source, in a sheet of
  # System Settings. Click its Allow button only when the sheet is exactly
  # that question about Titiq; anything else fails the run. This happens
  # only here, in the throwaway VM, never in the golden VM or on the host.
  step "allowing Titiq in the confirmation"
  sleep 2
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
            if question is not "“Titiq”が“Titiq”を有効にすることを許可しますか?" then return "unexpected sheet"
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
  [[ $allow == allowed ]] || fail "confirmation: $allow"
  sleep 2
  ./tis_tool list > $OUT/input_sources.txt
  grep -q "^$BUNDLE_ID enabled=true" $OUT/input_sources.txt || {
    shot 0-not-enabled
    fail "Titiq is not enabled after the confirmation; see input_sources.txt"
  }
}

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
  record_startup "$label-before-input"
  local current
  current=$(./tis_tool current)
  step "$label: selected input source: $current"
  shot $label-1-before
  [[ $current == $HIRAGANA ]] || fail "the selected input source is $current"

  # Key codes of the US layout rather than text.
  step "$label: typing"
  keys 'key code {45, 34, 4, 31, 45}'  # n i h o n
  sleep 2
  # Titiq converts as you type (live conversion): the composition already
  # shows the first candidate, and Space would move to the next one. Return
  # commits what is shown.
  shot $label-2-composing
  keys 'key code 36'  # Return
  sleep 1
  shot $label-3-committed
  keys 'keystroke "s" using command down'
  sleep 2
  shot $label-4-saved

  # Command substitution strips trailing newlines, including an accidental
  # Return passed through by the IME. Compare the complete file in the guest.
  printf '%s' "$EXPECTED" | /usr/bin/cmp -s - "$doc" 2>/dev/null ||
    fail "$label: saved text did not match"
  step "$label: saved text matched"
}

# Upgrade: install again while TextEdit stays open. The postinstall stops the
# running Titiq and starts the new one.
upgrade() {
  local before after
  before=$(pgrep -x $PRODUCT) || fail "no $PRODUCT process before the upgrade"
  step "installing Titiq.pkg again"
  sudo installer -pkg ./Titiq.pkg -target / > $OUT/installer-upgrade.log 2>&1 ||
    fail "installer (upgrade)"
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
[[ -f ./other.pkg ]] && other_install first
install_and_allow
[[ -n $other_pid ]] && other_check "fresh install"
type_and_check fresh
upgrade
if [[ -n $other_pid ]]; then
  other_check "upgrade"
  titiq_check_after_other
  print -- "PASS: \"$EXPECTED\" after a fresh install, an upgrade and other.pkg's install, next to other.pkg, with no new login" > $OUT/result.txt
else
  print -- "PASS: \"$EXPECTED\" after a fresh install and after an upgrade, with no new login" > $OUT/result.txt
fi
step "PASS"
