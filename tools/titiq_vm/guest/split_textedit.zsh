#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# run.zsh --put=.../Titiq.pkg --put=.../tis_tool \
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
  segment)  target=QASegment; proof=日本; conversion=今日はいい天気; expected=$conversion ;;
  continue) target=QAContinue1; proof=にほん; conversion=今日は; expected=今日はい ;;
  undo) target=QAUndo; proof=にほん; conversion=日本; expected=日本は ;;
  returnfield) target=QAReturnA; proof=にほん; conversion=日本; expected=日本い ;;
  # #252, #258 and #264 in three documents (MS-IME keymap): see
  # docs/titiq_vm.md, "Write timing in TextEdit".
  # The same in Safari pages, and a page that moves the mark (#264): see
  # docs/titiq_vm.md, "Write timing in Safari".
  group1(|_leave)-(on|off)|group1web(|_leave|_hold)-(on|off))
    target=QASplit; proof=にほん; conversion=今日はいい天気; expected=$conversion
    if [[ $scenario == group1*-on ]]; then proof=日本; fi
    [[ $recording == trace ]] || exit 2 ;;
  # The scenes of #297 in scene_<name>.zsh, put next to the package: Kotoeri
  # keymap, with observations of synthetic text in $OUT.
  scene-*-on|scene-*-off)
    target=QAScene; proof=にほん; conversion=日本; expected=$conversion
    scene_file=${${scenario#scene-}%-*}; scene_file=./scene_${scene_file%_load}.zsh
    if [[ $scenario == *-on ]]; then proof=日本; fi
    [[ $recording == trace && -f $scene_file && ! -L $scene_file ]] || exit 2 ;;
  *) exit 2 ;;
esac

source ./textedit_setup.zsh || exit 4
phase=preflight
# A trace holds no text; what it recorded before a stop is still collected.
rescue_trace() {
  [[ ${trace_ours-0} == 1 && -f $trace && ! -L $trace && ! -e $OUT/trace.log ]] &&
    (( $(stat -f %z "$trace") < 4 * 1024 * 1024 )) && mv "$trace" "$OUT/trace.log"
}
# However the run ends (at_end in setup_flow.zsh).
guest_end() {
  rescue_trace || :
  input_record
  if (( $1 != 0 && $1 != 3 )); then print -r -- "$phase rc=$1" >> "$OUT/.safety-stop"; fi
}
trap 'at_end $?' EXIT
trap 'at_end $?' ZERR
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

readonly trace="$HOME/Library/Caches/TitiqSwiftInputTrace.log"
start_trace() {
  phase=trace-setup
  [[ ! -e $trace && ! -L $trace && ! -e $OUT/trace.log ]] || stop_check existing-trace
  [[ $recording == trace ]] || return 0
  ( setopt no_clobber; umask 077; : > "$trace" )
  [[ -f $trace && ! -L $trace && $(stat -f '%Su:%Lp' "$trace") == admin:600 ]] ||
    stop_check bad-trace
  # Only this file, made here, is collected after a stop.
  trace_ours=1
}
# Before the installation, so that the first activation and the proof are in
# it: whether a key reached Titiq at all (#221).
start_trace

if [[ $TITIQ_VM_PASS == 1 ]]; then
  before=$(./tis_tool list)
  setup_initial_sources "$before" "$HIRAGANA" || stop_check unexpected-sources-before-install
  mkdir -p "$profile"
  # config.proto fields 41 (session_keymap) and 69 (use_live_conversion).
  case $scenario in
    segment|group1*-on) printf '\310\002\002\250\004\001' ;;
    group1*-off) printf '\310\002\002\250\004\000' ;;
    daily-on|scene-*-on) printf '\310\002\003\250\004\001' ;;
    continue|undo|returnfield|daily-off|scene-*-off) printf '\310\002\003\250\004\000' ;;
  esac > "$profile/config1.db"
  od -An -tx1 "$profile/config1.db" > "$OUT/config.hex"

  phase=install
  umask 022
  install_and_allow
  umask 077
fi
# #221: the same with half the processors busy, as slow steps may matter.
if [[ $scenario == scene-activation_load-* ]]; then
  for _ in 1 2; do yes < /dev/null > /dev/null 2>&1 & done
fi

# The application that holds the document: TextEdit, or Safari for the
# group1web pages, whose window name is the page's title.
app=TextEdit
editor() {
  /usr/bin/osascript - "$label" "$1" "${2:-}" "$app" "${3:-}" <<'AS'
on run argv
  set docName to item 1 of argv
  set opName to item 2 of argv
  set wanted to item 3 of argv
  set appName to item 4 of argv
  set modName to item 5 of argv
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
        if exists process appName then
          tell process appName
            if frontmost and (count of windows) > 0 then
              if name of front window contains docName then
                -- A page still loading has no focused element yet.
                try
                  if role of (value of attribute "AXFocusedUIElement") is "AXTextArea" then exit repeat
                end try
              end if
            end if
          end tell
        end if
        delay 0.1
      end repeat
    end if
    tell process appName
      if not frontmost or name of front window does not contain docName then error "wrong document"
      if (count of sheets of front window) > 0 then error "unexpected sheet"
      if opName is "title" then return name of front window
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
      else if opName is "keys" then
        -- Key codes from the table in the script, in one call: Return and
        -- the next key arrive without a pause (#258).
        set AppleScript's text item delimiters to ","
        set codes to {}
        repeat with c in text items of wanted
          set end of codes to (c as integer)
        end repeat
        if modName is "control" then
          key code codes using control down
        else if modName is "command" then
          key code codes using command down
        else
          key code codes
        end if
      else if opName is "clickEnd" then
        -- #284: a click inside the field, below its text and away from the
        -- scroll bar and the corner, puts the caret at the end.
        set {px, py} to position of area
        set {sx, sy} to size of area
        click at {px + (sx div 2), py + sy - 30}
      else if opName is "save" then
        keystroke "s" using command down
      else if opName is "saveMenu" then
        -- Save without a key, which Titiq would see (#252): the item with
        -- Command-S alone in the menu bar.
        set done to false
        repeat with bar in menu bar items of menu bar 1
          repeat with entry in menu items of menu 1 of bar
            try
              if value of attribute "AXMenuItemCmdChar" of entry is "S" and ¬
                value of attribute "AXMenuItemCmdModifiers" of entry is 0 then
                click entry
                set done to true
                exit repeat
              end if
            end try
          end repeat
          if done then exit repeat
        end repeat
        if not done then error "no save item"
      else
        error "unknown action"
      end if
    end tell
  end tell
end run
AS
}

ensure_source() {
  local now
  now=$(./tis_tool current) || now=''
  # The proof records the same read that the gate checks (#221).
  [[ -z ${input_label-} ]] || input_current=$(setup_source_word "$now" "$HIRAGANA")
  [[ $now == "${input_source:-$HIRAGANA}" ]] || stop_check input-source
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
# The keys of each action, sent in one call: "<key codes>[|control]".
typeset -A keycodes=(
  nihonn 45,34,4,31,45,45  escape 53  n 45  ihonn 34,4,31,45,45
  kyouha 40,16,31,32,4,0  kyouhaiitenki 40,16,31,32,4,0,34,34,17,14,45,40,34
  ctrlN '45|control'  space 49  return 36  kanaPair 104,104  returnA 36,0
  kanaPairHA 104,104,4,0  kana 104  eisu 102  delete 51  h 4  a 0  i 34
  kyou 40,16,31,32  right 124
  # The scenes of #297. The names say what is typed.
  eisuA 102,0  kanaA 104,0  aEisuAKanaA 0,102,0,104,0  eisuKana 102,104  eisuKanaEisuA 102,104,102,0
  kai 40,0,34  kaiReturnU 40,0,34,36,32  hashi 4,0,1,4,34
  kouka 40,31,32,40,0  kikan 40,34,40,0,45,45  seika 1,14,34,40,0  shikou 1,4,34,40,31,32
  paste '9|command'  selectAll '0|command'  ctrlDelete '51|control'
)
send_key() {
  local spec codes before
  local -a list
  phase="$label-$1"
  ensure_source
  step "$phase"
  spec=${keycodes[$1]-}
  [[ -n $spec ]] || { editor "$1"; return; }
  codes=${spec%%|*}
  list=(${(s:,:)codes})
  # In Safari, each call waits until Titiq has handled its keys, so the
  # count before the next call is settled (keys_handled).
  if [[ $app == Safari ]]; then before=$(trace_keys); fi
  editor keys "$codes" "${${spec#$codes}#|}"
  if [[ $app == Safari ]]; then keys_handled $(( before + ${#list} )); fi
}
# Where observations and saved copies go: $OUT, which the host collects, or
# for group1 a folder that stays in the guest, so only fixed words leave it.
evidence=$OUT
observe() {
  local raw
  phase="$label-$1"
  ensure_source
  raw=$(editor observe "${2:-}") || stop_check unreadable
  [[ $raw == *'###END' ]] || stop_check missing-observation
  observed=${raw%'###END'}
  printf '%s' "$observed" > "$evidence/$phase.ax"
  /usr/sbin/screencapture -x -R80,80,680,620 "$evidence/$phase.png"
  [[ -s "$evidence/$phase.png" ]] || stop_check empty-screenshot
}

if [[ $TITIQ_VM_PASS == 1 ]]; then
  open_doc QAProof
else
  open_doc QAProofRetry
fi
sleep 1
input_begin "$label"
input_select=failed
./tis_tool select "$HIRAGANA"
input_select=ok
/usr/bin/open -a Finder
editor finder
sleep 2
/usr/bin/open -a TextEdit
editor ready
sleep 3
# TIS may already report Hiragana while the focused editor still types
# Latin text. Explicitly select the menu item in the focused application.
./tis_tool current > "$OUT/source-after-focus.txt"
if [[ $scenario != segment && $scenario != daily-* && $scenario != group1* && $scenario != scene-* ]]; then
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
if [[ $scenario == daily-* || $scenario == group1* || $scenario == scene-* ]]; then
  # Confirm actual Japanese text in the blank editor, not a menu label.
  # The converter can start on demand on this first keystroke.
  phase=proof-input
  editor keys "${keycodes[kana]}"
  input_current=unknown
  proof_source=$(./tis_tool current) || proof_source=''
  input_current=$(setup_source_word "$proof_source" "$HIRAGANA")
  [[ $proof_source == "$HIRAGANA" ]] || stop_check input-source
  input_typed=unknown
  editor keys "${keycodes[nihonn]}"
else
  input_current=unknown
  input_typed=unknown
  send_key nihonn
fi
observe composing "$proof"
input_typed=$(setup_input_kind "$observed" "$proof")
input_record
if [[ $TITIQ_VM_PASS == 1 && $scenario == daily-* && $recording == normal &&
      $observed == nihonn ]]; then
  step "Japanese input unconfirmed (#221), retry the proof after one guest reboot"
  print -r -- "$scenario $pkg_digest $tool_digest" > "$OUT/relogin.txt"
  trap - EXIT ZERR
  exit 100
fi
# #221: what the first keys did, Latin or not, is that scene itself.
if [[ $scenario != scene-activation(|_load)-* ]]; then
  [[ $observed == "$proof" ]] || stop_check unconfirmed-mode
  send_key escape
  observe reset
  if [[ -n $observed ]]; then send_key escape; observe reset2; fi
  [[ -z $observed ]] || stop_check proof-pending

  # The proof has its own file; the scenes start with an empty trace.
  if [[ $recording == trace ]]; then mv "$trace" "$OUT/trace-proof.log"; start_trace; fi
fi
# Titiq's key runs in the trace. Keys have been handled once
# trace_words.awk, reading the runs as the host does, finds the n-th key and
# no run open, so its run has ended.
trace_keys() { grep -c ' event key ' "$trace" || :; }
keys_handled() {
  local i
  for i in {1..100}; do
    case $(awk -v settle=$1 -f ./trace_words.awk /dev/null "$trace") in
      settled) return 0 ;;
      broken) stop_check unreadable-trace ;;
    esac
    sleep 0.1
  done
  stop_check unhandled-key
}
save_doc() {
  local i stored=0
  # group1 saves without a key: Command-S would reach Titiq and resume a
  # held second half, the state it looks at (#252). The other scenarios keep
  # the key, recorded or not.
  if [[ $scenario == group1-* ]]; then send_key saveMenu; else send_key save; fi
  for i in {1..32}; do
    if cmp -s "$evidence/$label-entered.ax" "$doc"; then stored=1; break; fi
    sleep 0.1
  done
  # The trace's state once the file holds the document; without it the
  # trace's words for the document are unknown. The end follows once the
  # text is judged.
  if [[ $recording == trace ]] && (( stored )); then print -r -- "0 0 saved" >> "$trace"; fi
  observe saved
  cp "$doc" "$evidence/$label.saved"
  phase="$label-compare"
  cmp -s "$evidence/$label-entered.ax" "$evidence/$label.saved" &&
    cmp -s "$evidence/$label-saved.ax" "$evidence/$label.saved" &&
    printf '%s' "$1" | cmp -s - "$evidence/$label.saved" || result=3
}
collect_trace() {
  phase=trace-collection
  # Titiq stops writing at 4 MiB (Trace.mm), without a gap in its numbers.
  if [[ ! -f $trace || -L $trace ]] || (( $(stat -f %z "$trace") >= 4 * 1024 * 1024 )) ||
     ! mv "$trace" "$OUT/trace.log" || [[ ! -s $OUT/trace.log ]]; then
    print -r -- "FAIL: trace missing or empty" >> "$OUT/result.txt"
    stop_check missing-trace
  fi
}
# Each document starts with a marker line in the trace, which the host's
# trace_words.awk uses to judge that document alone. The marker carries no
# text. Titiq appends to the same file.
trace_mark() { print -r -- "0 0 doc $1" >> "$trace"; }
# Around keys sent in one call. The end follows the observation, after
# Titiq has handled those keys.
trace_burst() { print -r -- "0 0 burst $1" >> "$trace"; }
# Once the document is saved, before the next one deactivates it.
trace_end() { print -r -- "0 0 end" >> "$trace"; }
# One fixed word for the saved text against the expected text, compared
# byte for byte (a trailing newline differs); the text stays in the guest.
# doubled: the expected text followed again by one of its own endings, as a
# second half written twice would leave it. prefix: only a beginning of the
# expected text, as a lost second half would leave it.
# marker-lost: the text without the mark a page put before it ($2).
text_word() {
  local saved=$evidence/$label.saved word k size want
  if printf '%s' "$1" | cmp -s - "$saved"; then
    word=match
  elif [[ -n ${2-} ]] && printf '%s' "$2" | cmp -s - "$saved"; then
    word=marker-lost
  else
    for (( k = 1; k < ${#1}; k++ )); do
      if printf '%s%s' "$1" "${1:$k}" | cmp -s - "$saved"; then word=doubled; break; fi
    done
    if [[ -z ${word-} ]]; then
      for (( k = 1; k < ${#1}; k++ )); do
        if printf '%s' "${1:0:$k}" | cmp -s - "$saved"; then word=prefix; break; fi
      done
    fi
    if [[ -z ${word-} ]]; then
      size=$(stat -f %z "$saved") want=$(printf '%s' "$1" | wc -c | tr -d ' ')
      if (( size > want )); then word=longer
      elif (( size < want )); then word=shorter
      else word=differ; fi
    fi
  fi
  # UTF-16 lengths, as the trace counts the halves (Trace.swift, HostCalls.mm).
  print -r -- "$label text=$word saved16=$(len16 < "$saved") expected16=$(printf '%s' "$1" | len16)${page_words:+ $page_words}" \
    >> "$OUT/text-words.txt"
  trace_end
}
# The text that must be shown at a step; the run goes on to show the rest.
expect_text() {
  observe "$1" "$2"
  if [[ $observed != "$2" ]]; then
    step "FAIL $phase text mismatch"
    result=3
  fi
}
len16() { print $(( $(iconv -f UTF-8 -t UTF-16LE | wc -c) / 2 )); }
page_words=''
# Copies a screenshot of a display step out of the guest's private folder:
# the text is the fixed synthetic one (#283 display).
display_shot() {
  mkdir -p -m 700 "$OUT/display"
  cp "$evidence/$phase.png" "$OUT/display/$phase.png"
}
# #284: with 前後 in the field and the caret between them, type きょう, then
# (A) leave for Finder, come back and press Right, (C) leave, come
# back and click below the text, or (D) click below the text at once. The
# caret is then past 後, outside the composition if it stays. Then i. The
# trace records the mark and selection reported right after the move
# (trace_words.awk "leave"). Nothing typed may be lost or doubled: the text is
# fixed at each step. Sets $leave_expected.
leave_and_type() {
  local shown=前きょう後
  leave_expected=前きょうい後
  if [[ $scenario == *-on ]]; then shown=前今日後; fi
  send_key kyou
  expect_text typed "$shown"
  if [[ $1 != D ]]; then
    phase="$label-leave"
    /usr/bin/open -a Finder
    editor finder
    sleep 1
    /usr/bin/open -a "$app"
    editor ready
  fi
  expect_text returned "$shown"
  if [[ $1 == A ]]; then send_key right; else send_key clickEnd; fi
  expect_text moved "$shown"
  print -r -- "0 0 leave moved" >> "$trace"
  # The caret stays at the end of the mark (observed in #284), so い goes on
  # before 後. Live conversion converts the whole again, to any word read きょうい.
  send_key i
  if [[ $scenario == *-on ]]; then
    observe typed-i
    if [[ $observed == 前(驚異|脅威|胸囲|教委)後 ]]; then leave_expected=$observed; fi
  fi
  expect_text typed-i "$leave_expected"
}
if [[ $scenario == scene-* ]]; then
  result=0
  chmod +x ./vm_tool
  note() { print -r -- "$*" >> "$OUT/scene.txt"; }
  # A key whose source is looked at afterwards, not required.
  press() { phase="$label-$1"; print -r -- "0 0 press $1" >> "$trace"; editor keys "${${keycodes[$1]}%%|*}" "${${keycodes[$1]#${keycodes[$1]%%|*}}#|}"; }
  # What is shown, by a step name; the source read is the one observe checks.
  look() { sleep 0.5; input_source=$(./tis_tool current); observe "$1" "${2:-}"; }
  menu_text() {
    /usr/bin/osascript -e 'tell application "System Events" to tell process "TextInputMenuAgent" to return description of UI element 1 of (value of attribute "AXExtrasMenuBar")' 2>/dev/null || print unknown
  }
  state() { look "$1"; note "$1 tis=${input_source##*.} menu=$(menu_text) text=$observed"; }
  # Picks the item of the input menu whose name holds $1; a missing one stops
  # the scene. $picked lists the items seen.
  menu_pick() {
    phase="menu-$1"
    print -r -- "0 0 press menu" >> "$trace"
    picked=$(/usr/bin/osascript - "$1" <<'AS'
on run argv
  set AppleScript's text item delimiters to "|"
  tell application "System Events" to tell process "TextInputMenuAgent"
    set el to UI element 1 of (value of attribute "AXExtrasMenuBar")
    click el
    delay 0.6
    set found to {}
    set target to missing value
    repeat with m in menu items of menu 1 of el
      try
        set n to name of m
        set end of found to n
        if target is missing value and n contains (item 1 of argv) then set target to contents of m
      end try
    end repeat
    if target is missing value then
      key code 53
      return "missing:" & (found as text)
    end if
    click target
    return found as text
  end tell
end run
AS
)
    [[ $picked != missing:* ]] || stop_check missing-menu-item
  }
  source "$scene_file"
  if [[ -s $trace ]]; then collect_trace; fi
  print -r -- "Scene ended unjudged ($result). Read scene.txt and the trace." > "$OUT/result.txt"
  exit "$result"
fi
if [[ $scenario == group1web* ]]; then
  result=0
  # The host's checker, put next to the package, decides when a key is handled.
  [[ -f ./trace_words.awk && ! -L ./trace_words.awk ]] || stop_check missing-checker
  shasum -a 256 trace_words.awk >> "$OUT/digests.txt"
  evidence=$root/private
  mkdir -m 700 "$evidence"
  app=Safari
  # The page reports only events in its title, never text: the update
  # number, focus, whether it is composing, the number of composition ends,
  # and for QAWMove* whether it put X before the composition (after the
  # first composed text is in the field, before the next key) and whether
  # the composition went on after that.
  web_page=$(cat <<'HTML'
<!doctype html><meta charset="utf-8"><title>loading</title>
<style>textarea,div{width:500px;height:160px;font:24px sans-serif;border:1px solid #888}</style>
<body><script>
const doc = decodeURIComponent(location.pathname.split('/').pop().replace(/\.html$/, ''));
const area = doc.endsWith('T');
const f = document.createElement(area ? 'textarea' : 'div');
if (!area) { f.contentEditable = 'true'; f.setAttribute('role', 'textbox'); f.setAttribute('aria-multiline', 'true'); }
document.body.appendChild(f);
// #284: 前後 with the caret between them.
if (doc.startsWith('QAWLeave')) {
  if (area) { f.value = '前後'; f.setSelectionRange(1, 1); }
  else {
    f.textContent = '前後';
    const r = document.createRange(); r.setStart(f.firstChild, 1); r.collapse(true);
    const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r);
  }
}
const s = {n: 0, focus: 0, composing: 0, ends: 0, inserted: 0, insertcomp: '-'};
const show = () => { s.n++; document.title = `${doc} n=${s.n} focus=${s.focus} composing=${s.composing} ends=${s.ends} inserted=${s.inserted} insertcomp=${s.insertcomp}`; };
f.addEventListener('focus', () => { s.focus = 1; show(); });
f.addEventListener('blur', () => { s.focus = 0; show(); });
f.addEventListener('compositionstart', () => { s.composing = 1; show(); });
f.addEventListener('compositionupdate', show);
f.addEventListener('compositionend', () => { s.composing = 0; s.ends++; show(); });
f.addEventListener('beforeinput', show);
f.addEventListener('input', e => {
  show();
  const text = area ? f.value : f.textContent;
  if (doc.startsWith('QAWMove') && !s.inserted && e.isComposing && text.length > 0) {
    s.inserted = -1;
    setTimeout(() => {
      if (area) f.setRangeText('X', 0, 0, 'preserve');
      else f.insertBefore(document.createTextNode('X'), f.firstChild);
      s.inserted = 1; show();
      setTimeout(() => { s.insertcomp = s.composing; show(); }, 0);
    }, 0);
  }
});
f.focus();
if (doc.startsWith('QAWLeave') && !area) {
  const r = document.createRange(); r.setStart(f.firstChild, 1); r.collapse(true);
  const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r);
}
// Setting the selection focuses an editable element before the listeners are there.
if (document.activeElement === f) s.focus = 1;
show();
</script>
HTML
)
  page_word() { local w=${${(M)${=1}:#$2=*}#$2=}; print -r -- "$w"; }
  # Waits for a title word; the page sets them as events arrive and Safari
  # shows the title as the window's name a little later. The last title
  # read is left in $title.
  page_wait() {
    local i
    for i in {1..50}; do
      title=$(editor title) || stop_check unreadable-title
      [[ " $title " == *" $1 "* ]] && return 0
      sleep 0.1
    done
    stop_check "page-${1%%=*}"
  }
  web_open() {
    label=$1
    phase="$1-create"
    [[ ! -e $evidence/$1.html ]] || stop_check duplicate
    print -r -- "$web_page" > "$evidence/$1.html"
    trace_mark "$1"
    /usr/bin/open -a Safari "$evidence/$1.html"
    editor ready
    page_wait focus=1
  }
  # The observed text stands for the saved one: after the last Return has
  # been handled in the trace (send_key), the text is read and the field
  # still has focus, "0 0 saved". The page's words come from a title newer
  # than $1, its update number before Return, once the composition has
  # ended; a held second half may keep it going, and then the page's words
  # are left unknown.
  web_done() {
    local i n fresh=''
    phase="$label-done"
    observe entered "$2"
    for i in {1..50}; do
      title=$(editor title) || stop_check unreadable-title
      n=$(page_word "$title" n)
      if [[ $n == <-> && $1 == <-> ]] && (( n > $1 )) &&
         [[ $(page_word "$title" composing) == 0 ]]; then
        fresh=$title; break
      fi
      sleep 0.1
    done
    page_wait focus=1
    print -r -- "0 0 saved" >> "$trace"
    printf '%s' "$observed" > "$evidence/$label.saved"
    if [[ -n $fresh ]]; then
      page_words="inserted=$(page_word "$fresh" inserted) insertcomp=$(page_word "$fresh" insertcomp) ends=$(page_word "$fresh" ends)"
    else
      page_words="inserted=- insertcomp=- ends=-"
    fi
    text_word "$2" "${3-}"
    page_words=''
    [[ -n ${3-} ]] || [[ $(tail -1 "$OUT/text-words.txt") == "$label text=match "* ]] || result=3
  }
  if [[ $scenario == group1web-* ]]; then
  for field in T E; do
    # #252
    web_open QAWSplit$field
    send_key kyouhaiitenki
    observe typed
    send_key space
    observe converted 今日はいい天気
    [[ $observed == 今日はいい天気 ]] || stop_check unconfirmed-conversion
    send_key ctrlN
    observe partial 今日はいい天気
    page_wait focus=1
    before=$(page_word "$title" n)
    send_key return
    web_done "$before" 今日はいい天気
    # #258
    web_open QAWBurst$field
    send_key nihonn
    send_key space
    observe converted 日本
    [[ $observed == 日本 ]] || stop_check unconfirmed-conversion
    trace_burst begin
    send_key returnA
    observe burst 日本あ
    trace_burst end
    page_wait focus=1
    before=$(page_word "$title" n)
    send_key return
    web_done "$before" 日本あ
  done
  # #264: X before the composition after its first character. Only observed
  # in the textarea, where WebKit may end the composition instead.
  for field in E T; do
    web_open QAWMove$field
    send_key n
    page_wait inserted=1
    # The composition after X; the words stay "-" if it never shows.
    for i in {1..50}; do
      title=$(editor title) || stop_check unreadable-title
      [[ $(page_word "$title" insertcomp) != - ]] && break
      sleep 0.1
    done
    send_key ihonn
    observe typed
    send_key space
    observe converted X日本
    page_wait focus=1
    before=$(page_word "$title" n)
    send_key return
    web_done "$before" X日本 日本
  done
  fi
  if [[ $scenario == group1web_leave-* ]]; then
  # #284 in both fields.
  for field in T E; do
    for how in A C D; do
      web_open QAWLeave$how$field
      leave_and_type $how
      page_wait focus=1
      before=$(page_word "$title" n)
      send_key return
      web_done "$before" "$leave_expected"
    done
  done
  fi
  if [[ $scenario == group1web_hold-* ]]; then
  # #283 with the first half held (held=3): a candidate change of the rest,
  # a return from Finder and Undo of the last commit. The first half stays
  # once: prefix=once, else lost or doubled.
  # Whether a line of this document's trace holds $1.
  traced() { awk -v d=$label -v p="$1" '$3 == "doc" {f = $4 == d} f && $0 ~ p {n = 1} END {exit !n}' "$trace"; }
  hold_word() {
    local n
    if [[ $observed == *今日は*今日は* ]]; then n=doubled
    elif [[ $observed == 今日は* ]]; then n=once
    else n=lost; fi
    print -r -- "$label prefix=$n" >> "$OUT/hold-words.txt"
    [[ $n == once ]] || result=3
    # Without held=3 nothing of #283 was tested, whatever the text.
    traced 'held=3 ' && n=3 || { n=none; result=3; }
    print -r -- "$label held=$n" >> "$OUT/hold-words.txt"
  }
  for field in T E; do
    web_open QAWHoldReturn$field
    send_key kyouhaiitenki
    send_key space
    observe converted 今日はいい天気
    [[ $observed == 今日はいい天気 ]] || stop_check unconfirmed-conversion
    send_key ctrlN
    observe partial 今日はいい天気
    phase="$label-leave"
    /usr/bin/open -a Finder
    editor finder
    sleep 1
    /usr/bin/open -a Safari
    editor ready
    observe returned
    display_shot
    page_wait focus=1
    before=$(page_word "$title" n)
    send_key return
    web_done "$before" 今日はいい天気
    hold_word
    web_open QAWHoldUndo$field
    send_key kyouhaiitenki
    send_key space
    observe converted 今日はいい天気
    [[ $observed == 今日はいい天気 ]] || stop_check unconfirmed-conversion
    send_key ctrlN
    send_key return
    expect_text committed 今日はいい天気
    send_key kanaPair
    # Undo brings the last commit back as a mark with the same text, so the
    # trace tells whether it was asked for, and the screenshot what is marked.
    expect_text undone 今日はいい天気
    display_shot
    if traced 'step send .*kind=undo '; then
      print -r -- "$label undo=asked" >> "$OUT/hold-words.txt"
    else
      print -r -- "$label undo=none" >> "$OUT/hold-words.txt"; result=3
    fi
    page_wait focus=1
    before=$(page_word "$title" n)
    send_key return
    web_done "$before" 今日はいい天気
    hold_word
  done
  # Last, as the candidate committed here is learned and changes the next
  # conversion.
  for field in T E; do
    web_open QAWHoldCand$field
    send_key kyouhaiitenki
    send_key space
    observe converted
    base=$observed
    [[ $base == 今日は?* ]] || stop_check unconfirmed-conversion
    send_key ctrlN
    expect_text partial "$base"
    display_shot
    send_key space
    observe candidate
    display_shot
    # The rest shows another candidate; the commit keeps what is shown.
    shown=$observed
    [[ $shown == 今日は(いい|良い|好い|イイ)天気 && $shown != $base ]] || result=3
    page_wait focus=1
    before=$(page_word "$title" n)
    send_key return
    web_done "$before" "$shown"
    hold_word
  done
  fi
  collect_trace
  if (( result == 0 )); then
    print -r -- "Observed text matched. Judge the trace with trace_words.awk." > "$OUT/result.txt"
  else
    print -r -- "FAIL: observed text differed" > "$OUT/result.txt"
  fi
  exit "$result"
fi
if [[ $scenario == group1(|_leave)-* ]]; then
  result=0
  evidence=$root/private
  mkdir -m 700 "$evidence"
  if [[ $scenario == group1-* ]]; then
  # #252: commit only the first segment, then the rest.
  open_doc QASplit
  trace_mark QASplit
  send_key kyouhaiitenki
  observe typed
  send_key space
  observe converted 今日はいい天気
  [[ $observed == 今日はいい天気 ]] || stop_check unconfirmed-conversion
  send_key ctrlN
  observe partial 今日はいい天気
  send_key return
  observe entered 今日はいい天気
  save_doc 今日はいい天気
  text_word 今日はいい天気
  # #258: the next key right after Return, in one call.
  open_doc QABurst
  trace_mark QABurst
  send_key nihonn
  send_key space
  observe converted 日本
  [[ $observed == 日本 ]] || stop_check unconfirmed-conversion
  trace_burst begin
  send_key returnA
  observe burst 日本あ
  trace_burst end
  send_key return
  observe entered 日本あ
  save_doc 日本あ
  text_word 日本あ
  # #258 during UNDO: a committed word in a new document, then Kana twice
  # and the next keys in one call.
  open_doc QAUndoBurst
  trace_mark QAUndoBurst
  send_key nihonn
  send_key space
  observe converted 日本
  [[ $observed == 日本 ]] || stop_check unconfirmed-conversion
  send_key return
  observe committed 日本
  [[ $observed == 日本 ]] || stop_check unconfirmed-commit
  trace_burst begin
  send_key kanaPairHA
  observe after-a 日本は
  trace_burst end
  send_key return
  observe entered 日本は
  save_doc 日本は
  text_word 日本は
  fi
  if [[ $scenario == group1_leave-* ]]; then
  # #284: 前後 with the caret between them.
  for how in A C D; do
    phase="QALeave$how-create"
    [[ ! -e $root/QALeave$how.txt && ! -L $root/QALeave$how.txt ]] || stop_check duplicate
    ( setopt no_clobber; printf '前後' > "$root/QALeave$how.txt" ) || stop_check duplicate
    focus_doc QALeave$how
    trace_mark QALeave$how
    send_key right
    leave_and_type $how
    send_key return
    observe entered "$leave_expected"
    save_doc "$leave_expected"
    text_word "$leave_expected"
  done
  fi
  collect_trace
  if (( result == 0 )); then
    print -r -- "Saved text matched. Judge the trace with trace_words.awk." > "$OUT/result.txt"
  else
    print -r -- "FAIL: saved or displayed text differed" > "$OUT/result.txt"
  fi
  exit "$result"
fi
open_doc "$target"
case $scenario in
  segment)  send_key kyouhaiitenki ;;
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
  segment)  send_key ctrlN; observe partial "$expected" ;;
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
observe entered "$expected"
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
  collect_trace
  if [[ $scenario == undo ]] && ! grep -Eq 'step send id=[0-9]+ kind=undo( |$)' "$OUT/trace.log"; then
    print -r -- "FAIL: no undo approval request in trace" >> "$OUT/result.txt"
    result=3
  fi
fi
exit "$result"
