#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# run.zsh --put=.../Titiq.pkg --put=.../tis_tool --put=guest/e2e_textedit.zsh \
#   --out=<new directory> guest/split_textedit.zsh <scenario> \
#   <pkg sha256> <tis_tool sha256> [normal|trace]

emulate -L zsh
setopt err_exit no_unset pipe_fail
[[ -n ${SSH_CONNECTION:-} && ${TITIQ_VM_PASS:-0} == [12] &&
   ${TITIQ_VM_OUT:-} == "$HOME/titiq_vm/out" && $PWD == "$HOME/titiq_vm/in" &&
   $HOME == /Users/admin && $(id -un) == admin &&
   $(/usr/sbin/sysctl -n hw.model) == VirtualMac* ]] || exit 4
umask 077
readonly root=$HOME/titiq_vm
readonly profile="$HOME/Library/Application Support/Titiq"
(( $# == 3 || $# == 4 )) || exit 2
readonly scenario=${1:?} pkg_digest=${2:?} tool_digest=${3:?} recording=${4-trace}
[[ $recording == normal || $recording == trace ]] || exit 2
case $scenario in
  daily-on|daily-off)
    target=QADaily; proof=にほん; conversion=日本; expected=にほんいaあ
    if [[ $scenario == daily-on ]]; then proof=日本; fi ;;
  segment|segment-on|segment-off|segment-move-on|segment-move-off)
    target=QASegment; proof=日本; conversion=今日はいい天気; expected=$conversion
    [[ $scenario == segment || $recording == normal ]] || exit 2
    if [[ $scenario == *-off ]]; then proof=にほん; fi ;;
  continue) target=QAContinue1; proof=にほん; conversion=今日は; expected=今日はい ;;
  undo) target=QAUndo; proof=にほん; conversion=日本; expected=日本は ;;
  returnfield) target=QAReturnA; proof=にほん; conversion=日本; expected=日本い ;;
  *) exit 2 ;;
esac

# The standard guest script has no library entry point. Load its functions
# up to the checked main boundary, without running its fresh/upgrade cases.
[[ $(grep -Fxc 'chmod +x ./tis_tool' ./e2e_textedit.zsh) == 1 ]] || exit 2
source <(sed -e '/^chmod +x \.\/tis_tool$/,$d' -e 's/^  sudo /  sudo -n /' \
  -e 's/^  repeat 30 times$/  repeat 100 times/' ./e2e_textedit.zsh)
phase=preflight
trap 'rc=$?; if (( rc != 0 && rc != 3 )); then print -r -- "$phase rc=$rc" >> "$OUT/.safety-stop"; fi' EXIT
stop_check() { step "STOP $phase $*"; exit 4; }
[[ ! -e $OUT/.safety-stop && ! -e $OUT/result.txt ]] ||
  stop_check initial-state
if [[ $TITIQ_VM_PASS == 1 ]]; then
  [[ ! -e $APP && ! -e $profile ]] || stop_check initial-state
else
  [[ $recording == normal && $scenario == daily-* && -d $APP && -d $profile &&
     -f $OUT/relogin.txt && $(<"$OUT/relogin.txt") == "$scenario $pkg_digest $tool_digest" &&
     $(<"$OUT/QAProof-composing.ax") == nihonn ]] || stop_check unexpected-resume
fi
print -r -- "$scenario $recording" > "$OUT/scenario.txt"
if [[ -d /Applications/Microsoft\ Word.app || -d $HOME/Applications/Microsoft\ Word.app ]]; then
  print present > "$OUT/word.txt"
else
  print absent > "$OUT/word.txt"
fi
shasum -a 256 Titiq.pkg tis_tool > "$OUT/digests.txt"
[[ $(awk 'NR==1 {print $1}' "$OUT/digests.txt") == "$pkg_digest" &&
   $(awk 'NR==2 {print $1}' "$OUT/digests.txt") == "$tool_digest" ]] || stop_check digest
pkgutil --check-signature Titiq.pkg > "$OUT/package.txt"
spctl --status > "$OUT/policy.txt"
grep -q 'assessments enabled' "$OUT/policy.txt" || stop_check policy
chmod +x ./tis_tool

if [[ $TITIQ_VM_PASS == 1 ]]; then
  before=$(./tis_tool list)
  [[ $before != *"$BUNDLE_ID enabled=true"* ]] || stop_check enabled-before-install
  mkdir -p "$profile"
  # config.proto fields 41 (session_keymap) and 69 (use_live_conversion).
  case $scenario in
    segment|segment*-on) printf '\310\002\002\250\004\001' ;;
    segment*-off) printf '\310\002\002\250\004\000' ;;
    daily-on) printf '\310\002\003\250\004\001' ;;
    continue|undo|returnfield|daily-off) printf '\310\002\003\250\004\000' ;;
  esac > "$profile/config1.db"
  od -An -tx1 "$profile/config1.db" > "$OUT/config.hex"

  phase=system-settings
  /usr/bin/open -b com.apple.systempreferences
  /usr/bin/osascript <<'AS'
  tell application "System Events"
    repeat 100 times
      if exists process "SecurityAgent" then
        if frontmost of process "SecurityAgent" then error "authentication requested"
      end if
      if exists process "System Settings" then
        tell process "System Settings"
          if frontmost and (count of windows) > 0 then
            repeat with w in windows
              if (count of sheets of w) > 0 then error "unexpected sheet"
            end repeat
            if (count of UI elements of front window) > 0 then return
          end if
        end tell
      end if
      delay 0.2
    end repeat
    error "settings unavailable"
  end tell
AS
  phase=install
  umask 022
  install_and_allow
  umask 077
fi

editor() {
  /usr/bin/osascript - "$label" "$1" "${2:-}" <<'AS'
on run argv
  set docName to item 1 of argv
  set opName to item 2 of argv
  set wanted to item 3 of argv
  tell application "System Events"
    if exists process "SecurityAgent" then
      if frontmost of process "SecurityAgent" then error "authentication requested"
    end if
    if opName is "finder" then
      repeat 60 times
        if frontmost of process "Finder" then return
        delay 0.1
      end repeat
      error "Finder not ready"
    end if
    if opName is "ready" then
      repeat 80 times
        if exists process "TextEdit" then
          tell process "TextEdit"
            if frontmost and (count of windows) > 0 then
              if name of front window contains docName then
                if role of (value of attribute "AXFocusedUIElement") is "AXTextArea" then exit repeat
              end if
            end if
          end tell
        end if
        delay 0.1
      end repeat
    end if
    tell process "TextEdit"
      if not frontmost or name of front window does not contain docName then error "wrong document"
      if (count of sheets of front window) > 0 then error "unexpected sheet"
      set area to value of attribute "AXFocusedUIElement"
      if role of area is not "AXTextArea" then error "not a text area"
      if opName is "ready" then
        set size of front window to {640, 460}
        set position of front window to {100, 100}
      else if opName is "observe" then
        repeat 25 times
          set s to value of area as text
          if wanted is "" or wanted is s then
            delay 0.09
            if (value of area as text) is s then exit repeat
          end if
          delay 0.08
        end repeat
        if not frontmost or name of front window does not contain docName then error "document changed"
        return (value of area as text) & "###END"
      else if opName is "nihonn" then
        key code {45,34,4,31,45,45}
      else if opName is "escape" then
        key code 53
      else if opName is "kyouha" then
        key code {40,16,31,32,4,0}
      else if opName is "kyouhaiitenki" then
        key code {40,16,31,32,4,0,34,34,17,14,45,40,34}
      else if opName is "ctrlN" then
        key code 45 using control down
      else if opName is "right" then
        key code 124
      else if opName is "left" then
        key code 123
      else if opName is "space" then
        key code 49
      else if opName is "return" then
        key code 36
      else if opName is "kanaPair" then
        key code {104,104}
      else if opName is "kana" then
        key code 104
      else if opName is "eisu" then
        key code 102
      else if opName is "delete" then
        key code 51
      else if opName is "h" then
        key code 4
      else if opName is "a" then
        key code 0
      else if opName is "i" then
        key code 34
      else if opName is "save" then
        keystroke "s" using command down
      else
        error "unknown action"
      end if
    end tell
  end tell
end run
AS
}

ensure_source() {
  [[ $(./tis_tool current) == "${input_source:-$HIRAGANA}" ]] || stop_check input-source
  pgrep -xu "$UID" Titiq >/dev/null || stop_check exited
  pgrep -xu "$UID" TitiqConverter >/dev/null || stop_check converter-exited
}
focus_doc() {
  label=$1
  doc="$root/$label.txt"
  phase="$label-open"
  [[ -f $doc && ! -L $doc ]] || stop_check missing-document
  /usr/bin/open -a TextEdit "$doc"
  editor ready
}
open_doc() {
  phase="$1-create"
  [[ ! -e $root/$1.txt && ! -L $root/$1.txt ]] || stop_check duplicate
  ( setopt no_clobber; : > "$root/$1.txt" ) || stop_check duplicate
  focus_doc "$1"
}
send_key() {
  phase="$label-$1"
  ensure_source
  step "$phase"
  editor "$1"
}
observe() {
  local raw
  phase="$label-$1"
  ensure_source
  raw=$(editor observe "${2:-}") || stop_check unreadable
  [[ $raw == *'###END' ]] || stop_check missing-observation
  observed=${raw%'###END'}
  printf '%s' "$observed" > "$OUT/$phase.ax"
  /usr/sbin/screencapture -x -R80,80,680,620 "$OUT/$phase.png"
  [[ -s "$OUT/$phase.png" ]] || stop_check empty-screenshot
}

if [[ $TITIQ_VM_PASS == 1 ]]; then
  open_doc QAProof
else
  open_doc QAProofRetry
fi
sleep 1
./tis_tool select "$HIRAGANA"
/usr/bin/open -a Finder
editor finder
sleep 2
/usr/bin/open -a TextEdit
editor ready
sleep 3
# TIS may already report Hiragana while the focused editor still types
# Latin text. Explicitly select the menu item in the focused application.
./tis_tool current > "$OUT/source-after-focus.txt"
if [[ $scenario != segment* && $scenario != daily-* ]]; then
  /usr/bin/osascript <<'AS'
tell application "System Events"
  tell process "TextEdit"
    if not frontmost or name of front window does not contain "QAProof" then error "wrong document"
    if role of (value of attribute "AXFocusedUIElement") is not "AXTextArea" then error "not editor"
  end tell
  tell process "TextInputMenuAgent"
    set bar to value of attribute "AXExtrasMenuBar"
    if (count of UI elements of bar) is not 1 then error "input menu"
    set el to UI element 1 of bar
    click el
    repeat 20 times
      if exists (menu item of menu 1 of el whose name contains "Titiq" and name contains "ひらがな") then exit repeat
      delay 0.1
    end repeat
    set targets to menu items of menu 1 of el whose name contains "Titiq" and name contains "ひらがな"
    if (count of targets) is not 1 then error "no unique source"
    set jp to item 1 of targets
    if not (enabled of jp) then error "source disabled"
    click jp
    repeat 60 times
      if description of el contains "Titiq" and description of el contains "ひらがな" then return "confirmed hiragana"
      delay 0.1
    end repeat
    error "input source"
  end tell
end tell
AS
  /usr/bin/open -a TextEdit
  editor ready
fi
record_startup before-input
if [[ $scenario == daily-* || $scenario == segment-* ]]; then
  # Confirm actual Japanese text in the blank editor, not a menu label.
  # The converter can start on demand on this first keystroke.
  phase=proof-input
  editor kana
  [[ $(./tis_tool current) == "$HIRAGANA" ]] || stop_check input-source
  editor nihonn
else
  send_key nihonn
fi
observe composing "$proof"
if [[ $TITIQ_VM_PASS == 1 && $scenario == daily-* && $recording == normal &&
      $observed == nihonn ]]; then
  step "Japanese input unconfirmed (#221), retry the proof after one guest reboot"
  print -r -- "$scenario $pkg_digest $tool_digest" > "$OUT/relogin.txt"
  trap - EXIT
  exit 100
fi
[[ $observed == "$proof" ]] || stop_check unconfirmed-mode
send_key escape
observe reset
if [[ -n $observed ]]; then send_key escape; observe reset2; fi
[[ -z $observed ]] || stop_check proof-pending

phase=trace-setup
readonly trace="$HOME/Library/Caches/TitiqSwiftInputTrace.log"
[[ ! -e $trace && ! -L $trace && ! -e $OUT/trace.log ]] || stop_check existing-trace
if [[ $recording == trace ]]; then
  ( setopt no_clobber; umask 077; : > "$trace" )
  [[ -f $trace && ! -L $trace && $(stat -f '%Su:%Lp' "$trace") == admin:600 ]] ||
    stop_check bad-trace
fi
open_doc "$target"
case $scenario in
  segment*) send_key kyouhaiitenki ;;
  continue) send_key kyouha ;;
  undo|returnfield|daily-on|daily-off) send_key nihonn ;;
esac
if [[ $scenario == daily-* ]]; then
  observe typed "$proof"
  [[ $observed == "$proof" ]] || stop_check initial-reading
else
  observe typed
fi
send_key space
observe converted "$conversion"
[[ $observed == "$conversion" ]] || stop_check unconfirmed-conversion
result=0
expect_text() {
  observe "$1" "$2"
  if [[ $observed != "$2" ]]; then
    if [[ $scenario == segment-* ]]; then stop_check segment-text-mismatch; fi
    step "FAIL $phase text mismatch"
    result=3
  fi
}
case $scenario in
  daily-on|daily-off)
    send_key space
    expect_text selected にほん
    send_key return
    expect_text committed にほん
    send_key i
    expect_text extra にほんい
    send_key return
    expect_text second-commit にほんい
    send_key eisu
    input_source=$(./tis_tool current)
    print -r -- "$input_source" > "$OUT/eisu-source.txt"
    [[ $input_source == com.apple.keylayout.ABC || $input_source == "$BUNDLE_ID.Roman" ]] ||
      stop_check unexpected-roman-source
    send_key a
    expect_text latin にほんいa
    send_key space
    expect_text space 'にほんいa '
    send_key delete
    expect_text deleted にほんいa
    send_key kana
    input_source=$HIRAGANA
    send_key a
    expect_text japanese "$expected"
    ;;
  segment*)
    if [[ $scenario == segment-move-* ]]; then
      send_key right
      expect_text right "$conversion"
      send_key left
      expect_text left "$conversion"
    fi
    send_key ctrlN
    if [[ $scenario == segment ]]; then
      observe partial "$expected"
    else
      expect_text partial "$expected"
    fi
    ;;
  continue) send_key i; observe extra "$expected" ;;
  undo)
    send_key return
    observe committed "$conversion"
    [[ $observed == "$conversion" ]] || stop_check unconfirmed-commit
    send_key kanaPair
    observe restored "$conversion"
    send_key h
    observe after-h
    send_key a
    observe after-a "$expected"
    ;;
  returnfield)
    open_doc QAReturnB
    observe away
    focus_doc "$target"
    observe returned "$conversion"
    send_key i
    observe extra "$expected"
    ;;
esac
send_key return
if [[ $scenario == segment-* ]]; then
  expect_text entered "$expected"
else
  observe entered "$expected"
fi
save_doc() {
  local i
  send_key save
  for i in {1..32}; do
    if cmp -s "$OUT/$label-entered.ax" "$doc"; then break; fi
    sleep 0.1
  done
  observe saved
  cp "$doc" "$OUT/$label.saved"
  phase="$label-compare"
  cmp -s "$OUT/$label-entered.ax" "$OUT/$label.saved" &&
    cmp -s "$OUT/$label-saved.ax" "$OUT/$label.saved" &&
    printf '%s' "$1" | cmp -s - "$OUT/$label.saved" || result=3
}
save_doc "$expected"
if [[ $scenario == returnfield ]]; then
  focus_doc QAReturnB
  observe entered
  save_doc ""
  [[ ! -s $OUT/QAReturnB-away.ax ]] || result=3
fi
if (( result == 0 )); then
  print -r -- "Saved text matched. Check intermediate screenshots." > "$OUT/result.txt"
else
  print -r -- "FAIL: saved or displayed text differed" > "$OUT/result.txt"
  result=3
fi
if [[ $recording == trace ]]; then
  phase=trace-collection
  if [[ ! -f $trace || -L $trace ]] || ! mv "$trace" "$OUT/trace.log" ||
     [[ ! -s $OUT/trace.log ]]; then
    print -r -- "FAIL: trace missing or empty" >> "$OUT/result.txt"
    stop_check missing-trace
  fi
  if [[ $scenario == undo ]] && ! grep -Eq 'step send id=[0-9]+ kind=undo( |$)' "$OUT/trace.log"; then
    print -r -- "FAIL: no undo approval request in trace" >> "$OUT/result.txt"
    result=3
  fi
fi
exit "$result"
