#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #221 only. Run once with run.zsh (fresh clone, no --keep), the diagnostic
# Titiq.pkg and tis_tool as --put files, then this script and their SHA-256s.
# The runner copies the whole out directory even on failure. Keep all raw
# observations outside it; publish only fixed statuses and validated trace.

emulate -L zsh
setopt err_exit no_unset pipe_fail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
exec </dev/null >/dev/null 2>&1
[[ -n ${SSH_CONNECTION:-} && ${TITIQ_VM_PASS:-0} == 1 &&
   ${TITIQ_VM_OUT:-} == "$HOME/titiq_vm/out" && $PWD == "$HOME/titiq_vm/in" &&
   $HOME == /Users/admin && $(id -un) == admin && $(stat -f '%Su' /dev/console) == admin &&
   $(sysctl -n hw.model) == VirtualMac* ]] || exit 4
(( $# == 2 )) || exit 2
readonly pkg_digest=$1 tool_digest=$2
[[ ${#pkg_digest} == 64 && $pkg_digest != *[^0-9a-f]* &&
   ${#tool_digest} == 64 && $tool_digest != *[^0-9a-f]* ]] || exit 2

umask 077
readonly out=$TITIQ_VM_OUT root=$HOME/titiq_vm
readonly work=$root/diagnostic-221 doc=$root/diagnostic-221/QAProof.txt
readonly profile="$HOME/Library/Application Support/Titiq"
readonly trace="$HOME/Library/Caches/TitiqSwiftInputTrace.log"
readonly app="/Library/Input Methods/Titiq.app"
readonly bundle=io.github.nissy.inputmethod.Titiq hiragana=io.github.nissy.inputmethod.Titiq.base
readonly tool=$PWD/tis_tool

[[ ${PWD:A} == "$PWD" && -d $out && ${out:A} == "$out" &&
   $(stat -f '%Su' "$out") == admin ]] || exit 4
typeset -a staged
staged=("$out"/*(DN))
(( ! ${#staged} )) || exit 4
chmod 700 "$out" || exit 4
mkdir -m 700 "$work" || exit 4

phase=preflight proof=unknown trace_status=unavailable
finish() {
  trap - EXIT
  printf 'status=unverified\nphase=%s\nproof=%s\ntrace=%s\n' \
    "$phase" "$proof" "$trace_status" > "$work/result.txt" &&
    mv -n "$work/result.txt" "$out/result.txt" || exit 4
  exit 4
}
trap finish EXIT
trap 'exit 4' INT TERM HUP

absent() { [[ ! -e $1 && ! -L $1 ]]; }
no_process() {
  local rc=0
  /usr/bin/pgrep -x "$1" || rc=$?
  (( rc == 1 ))
}
absent "$app" && absent "$HOME$app" && absent "$profile" && absent "$trace" || exit 4
no_process Titiq && no_process TitiqConverter || exit 4
[[ -f Titiq.pkg && ! -L Titiq.pkg && -f $tool && ! -L $tool ]] || exit 4
[[ $(shasum -a 256 < Titiq.pkg) == "$pkg_digest  -" &&
   $(shasum -a 256 < "$tool") == "$tool_digest  -" ]] || exit 4
[[ $(spctl --status) == 'assessments enabled' ]] || exit 4
pkgutil --check-signature Titiq.pkg || exit 4
spctl --assess --type install Titiq.pkg || exit 4
chmod u+x "$tool" || exit 4
before=$("$tool" list) || exit 4
[[ $'\n'$before != *$'\n'"$bundle enabled=true "* &&
   $'\n'$before != *$'\n'"$hiragana enabled=true "* ]] || exit 4

# Set only fields 41 (MS-IME) and 69 (live off), with an empty guest profile.
mkdir "$profile" || exit 4
printf '\310\002\002\250\004\000' > "$profile/config1.db" || exit 4

# Match Trace.mm's existing private sink before installation can activate
# the input method. Do not copy this raw file to the collection directory.
[[ -d ${trace:h} && ${trace:h:A} == ${trace:h} ]] || exit 4
( setopt no_clobber; : > "$trace" ) || exit 4
private_trace() {
  [[ -f $trace && ! -L $trace && $(stat -f '%Su:%Lp:%l' "$trace") == admin:600:1 ]]
}
private_trace || exit 4

settings() {
  osascript - "$1" <<'AS'
on settingsWindow()
  tell application "System Events"
    set frontApps to every application process whose frontmost is true
    if (count of frontApps) is not 1 then error "unknown foreground process"
    tell item 1 of frontApps
      considering case, diacriticals, expansion, hyphens, punctuation and white space
        if bundle identifier is not "com.apple.systempreferences" then error "wrong foreground process"
        if (count of windows) is not 1 then error "unexpected settings windows"
        set w to front window
        if role of w is not "AXWindow" or subrole of w is not "AXStandardWindow" then error "unexpected settings window"
      end considering
      return w
    end tell
  end tell
end settingsWindow

on checkedAllowButton()
  set w to my settingsWindow()
  tell application "System Events"
    if (count of sheets of w) is not 1 then error "unexpected sheet count"
    set sh to sheet 1 of w
    considering case, diacriticals, expansion, hyphens, punctuation and white space
      if role of sh is not "AXSheet" then error "unexpected sheet role"
      set texts to value of static texts of sh
      if texts is not {"“Titiq”が“Titiq”を有効にすることを許可しますか?"} then error "unexpected question"
      if (description of buttons of sh) is not {"許可しない", "許可"} then error "unexpected buttons"
      set allowButton to button 2 of sh
      if role of allowButton is not "AXButton" or description of allowButton is not "許可" then error "wrong approval button"
      if enabled of allowButton is not true then error "approval unavailable"
    end considering
    return allowButton
  end tell
end checkedAllowButton

on run argv
  set allowOne to (item 1 of argv is "allow")
  tell application "System Events"
    repeat 100 times
      if exists process "SecurityAgent" then
        if frontmost of process "SecurityAgent" then error "authentication requested"
      end if
      if exists process "System Settings" then
        tell process "System Settings"
          considering case, diacriticals, expansion, hyphens, punctuation and white space
            if bundle identifier is not "com.apple.systempreferences" then error "wrong settings app"
          end considering
          set windowCount to count of windows
        end tell
        if windowCount > 0 then
          set w to my settingsWindow()
          set sheetCount to count of sheets of w
          if sheetCount > 0 then
            if not allowOne then error "unexpected sheet"
            my checkedAllowButton()
            -- Resolve the only foreground settings window, sheet and exact
            -- enabled button again immediately before issuing the one click.
            set allowButton to my checkedAllowButton()
            click allowButton
            return
          end if
          if not allowOne and (count of UI elements of w) > 0 then return
        end tell
      end if
      delay 0.2
    end repeat
    error "expected settings state not reached"
  end tell
end run
AS
}

phase=settings
open -b com.apple.systempreferences || exit 4
settings ready || exit 4
phase=install
( umask 022; sudo -n installer -pkg ./Titiq.pkg -target / ) || exit 4
pkgutil --expand ./Titiq.pkg "$work/expanded" || exit 4
readonly postinstall=$work/expanded/Titiq.pkg/Scripts/postinstall
[[ -f $postinstall && ! -L $postinstall ]] || exit 4
( umask 022; sudo -n /bin/sh "$postinstall" ./Titiq.pkg / / ) || exit 4
phase=approval
settings allow || exit 4
ready=0
for _ in {1..50}; do
  sources=$("$tool" list) || exit 4
  if [[ $'\n'$sources == *$'\n'"$bundle enabled=true "* ]]; then ready=1; break; fi
  sleep 0.2
done
(( ready )) || exit 4

editor() {
  osascript - "$1" "$doc" "$tool" "$hiragana" <<'AS'
on safeForeground()
  tell application "System Events"
    if exists process "SecurityAgent" then
      if frontmost of process "SecurityAgent" then error "authentication requested"
    end if
    if exists process "System Settings" then
      tell process "System Settings"
        repeat with w in windows
          if (count of sheets of w) > 0 then error "unexpected settings sheet"
        end repeat
      end tell
    end if
  end tell
end safeForeground

on editorArea(docURL)
  my safeForeground()
  tell application "System Events" to tell process "TextEdit"
    if not frontmost or (count of windows) is not 1 then error "wrong editor"
    if bundle identifier is not "com.apple.TextEdit" then error "wrong app"
    set w to front window
    if (count of sheets of w) is not 0 then error "unexpected editor sheet"
    if (value of attribute "AXDocument" of w as text) is not docURL then error "wrong document"
    set area to value of attribute "AXFocusedUIElement"
    if role of area is not "AXTextArea" then error "wrong field"
    return area
  end tell
end editorArea

on run argv
  set op to item 1 of argv
  set docURL to "file://" & (item 2 of argv)
  set sourceCommand to (quoted form of (item 3 of argv)) & " current"
  set sourceID to item 4 of argv
  with timeout of 30 seconds
    if op is "finder" then
      repeat 60 times
        my safeForeground()
        tell application "System Events"
          if frontmost of process "Finder" then return
        end tell
        delay 0.1
      end repeat
      error "Finder not ready"
    end if
    if op is "ready" then
      repeat 60 times
        my safeForeground()
        tell application "System Events"
          if exists process "TextEdit" then
            tell process "TextEdit"
              if frontmost and (count of windows) > 0 then exit repeat
            end tell
          end if
        end tell
        delay 0.1
      end repeat
      my editorArea(docURL)
      return
    end if
    if (do shell script sourceCommand) is not sourceID then error "wrong input source"
    set area to my editorArea(docURL)
    tell application "System Events"
      if op is "kana" or op is "input" then
        if (value of area as text) is not "" then error "nonempty editor"
        if op is "kana" then
          key code 104
        else
          key code {45,34,4,31,45,45}
        end if
        return
      end if
    end tell
    if op is not "observe" then error "unknown operation"
    set lastStatus to "unknown"
    repeat 30 times
      set area to my editorArea(docURL)
      tell application "System Events" to set sample to value of area
      set statusNow to "unknown"
      if class of sample is text then
        considering case and white space
          if sample is "にほん" then set statusNow to "match"
          if sample is "nihonn" then set statusNow to "mismatch"
        end considering
      end if
      if statusNow is not "unknown" and statusNow is lastStatus then
        if (do shell script sourceCommand) is not sourceID then error "source changed"
        my editorArea(docURL)
        return statusNow
      end if
      set lastStatus to statusNow
      delay 0.1
    end repeat
    return "unknown"
  end timeout
end run
AS
}

phase=focus
( setopt no_clobber; : > "$doc" ) || exit 4
open -b com.apple.TextEdit "$doc" || exit 4
editor ready || exit 4
"$tool" select "$hiragana" || exit 4
open -b com.apple.finder || exit 4
editor finder || exit 4
open -b com.apple.TextEdit || exit 4
editor ready || exit 4
phase=kana
editor kana || exit 4
phase=probe
editor input || exit 4
phase=observation
observed=$(editor observe) || exit 4
case $observed in
  match|mismatch|unknown) proof=$observed ;;
  *) exit 4 ;;
esac

# The collector below is deliberately reached only after the single probe.
# No further keys, commit, save, logout or retry are part of this diagnostic.
phase=trace
private_trace || exit 4
trace_bytes=$(stat -f '%z' "$trace") || exit 4
[[ $trace_bytes == <1-65536> ]] || exit 4

# t221-v1: only one producer sequence starting at 1, with no free text.
# The schema has neither ownership correlation nor deactivation events.
# A mark can be from another operation's observation, not the logged key
# result. Even ordered rows cannot certify a single activation's probe.
# Publish validated fragments only, independent of the local text check.
LC_ALL=C awk '
  NR > 512 || $1 != sprintf("%d", NR) ||
  $0 !~ /^[1-9][0-9]* t221-v1 (activation (entered|imk-accepted|imk-rejected|core-accepted|core-not-accepted|prepared|prepare-failed)|kana (before|after) (direct|hiragana|fullKatakana|halfASCII|fullASCII|halfKatakana)|converter (testKey|key|submit|resetContext|toggleKana|commitRaw|getStatus|turnOff|turnOn|mode|correct|callback|candidate|reconvert|prepareUndo|undo) (not-dispatched|no-reply|sent|failed)|mark (present|absent|unknown))$/ {
    invalid = 1
    exit 2
  }
  { print $0 }
  END { if (invalid || !NR) exit 2 }
' "$trace" > "$work/trace.checked" || exit 4
# Reject unrecognised bytes, missing final newlines or modification while
# validating. Only the already-checked copy may go into the runner's out.
private_trace && [[ $(stat -f '%z' "$trace") == "$trace_bytes" ]] &&
  cmp -s "$trace" "$work/trace.checked" || exit 4
mv -n "$work/trace.checked" "$out/trace.log" || exit 4
trace_status=fragment
phase=collected
