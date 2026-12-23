#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs in a throwaway clone of the ready VM over SSH (see ../typing.zsh).
# Titiq is installed and enabled there, so nothing asks for permission.
#   typing.zsh <on|off> <trace|normal> <app>...
# Sets live conversion, updates Titiq to ./Titiq.pkg, and in each app first
# types a trial that must give あ, then the scenes of ./typing_scenes.txt.
# The last line it prints is its answer, "typing-result: <word> <reason>";
# ../typing_flow.zsh says what the words mean.

emulate -L zsh
setopt err_exit no_unset pipe_fail
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

readonly BUNDLE_ID=io.github.nissy.inputmethod.Titiq
readonly HIRAGANA=$BUNDLE_ID.base
readonly APP='/Library/Input Methods/Titiq.app'
source ./setup_guest.zsh || { print 'typing-result: STOP not-the-vm'; exit 4; }
source ./typing_flow.zsh
readonly OUT=$TITIQ_VM_OUT
readonly PAGE=$HOME/titiq_vm/typing.html
readonly TRACE=$HOME/Library/Caches/TitiqSwiftInputTrace.log
live=$1 recording=$2; shift 2
failed=0 compared=0 scenes=0 phase=start guest_ended=0

step() { print -r -- "typing: $*"; }
finish() {  # <word> <reason>
  guest_ended=1
  [[ ! -f $TRACE || $recording != trace ]] || cp "$TRACE" "$OUT/trace.log" || true
  print -r -- "typing-result: $1 $2" | tee "$OUT/result.txt"
  [[ $1 == PASS ]] && exit 0 || exit 1
}
trap 'at_end $?' EXIT
trap 'at_end $?' ZERR

setup_observe() { :; }
setup_observe_change() { :; }

# Nothing waits for a dialog for ever.
script() { /usr/bin/perl -e 'alarm shift; exec @ARGV' 60 /usr/bin/osascript "$@"; }

front() { script -e 'tell application "System Events" to name of first process whose frontmost is true' 2>/dev/null || true; }

# Not with open: while Chrome starts, open waits for it and gives up late.
activate() {  # <app>: brings it to the front, or fails
  local i
  for (( i = 0; i < 40; i++ )); do
    [[ $(front) == "$1" ]] && return 0
    script -e "tell application \"System Events\" to set frontmost of process \"$1\" to true" >/dev/null 2>&1 || true
    sleep 0.5
  done
  return 1
}

# The effects that typing_flow.zsh asks for.
titiq_process() { pgrep -x Titiq || print none; }
crash_reports() { print -rl -- "$HOME"/Library/Logs/DiagnosticReports/Titiq*(N); }
now_selected() { ./tis_tool current; }
record_trial() {
  print -r -- "$1"$'\t'"$2"$'\t'"$3" >> "$OUT/trials.tsv"
  step "trial in $1, try $2: $3"
}
reselect() {  # <app> <try>
  if (( $2 > 1 )); then ./tis_tool select com.apple.keylayout.ABC || true; sleep 0.7; fi
  ./tis_tool select $HIRAGANA || true
  # An app takes the selected source up when it is activated again.
  activate Finder || true
  sleep 1
  activate "$1" || true
  sleep 1
}
type_trial() { send "$1" 0.1 ESC ESC M-a BS W KANA W3 a W RET W && read_field "$1"; }
composing_answer() {  # <app>: the page's title, or TextEdit's marked range
  local as
  if [[ $1 == TextEdit ]]; then
    as='tell application "System Events" to tell process "TextEdit" to value of attribute "AXTextInputMarkedRange" of (value of attribute "AXFocusedUIElement")'
  else
    as="tell application \"System Events\" to name of front window of process \"$1\""
  fi
  script -e "$as" 2>>"$OUT/keys.log" | tee -a "$OUT/composing.txt"
}
install_package() { sudo -n installer -pkg ./Titiq.pkg -target / > "$OUT/installer.log" 2>&1; }
# Installer can leave a newer version in place and still succeed.
same_app() {
  local -a packed
  /usr/sbin/pkgutil --expand-full ./Titiq.pkg "$HOME/titiq_vm/expanded" || return 1
  packed=("$HOME"/titiq_vm/expanded/**/Titiq.app(N/))
  (( $#packed == 1 )) || return 1
  /usr/bin/diff -rq "$packed[1]" "$APP" > "$OUT/app-diff.txt" 2>&1
}
still_enabled() {
  setup_wait_enabled && setup_snapshot $HIRAGANA && [[ $source_pair == enabled:enabled ]]
}

# send <app> <delay> <keys>...: fails when the app is not in front before
# or after the keys.
send() {
  local app=$1 as
  as=$(typing_script "$@") || return 1
  script -e "$as" >/dev/null 2>>"$OUT/keys.log"
}

# The whole field, with a newline at its end if it has one.
read_field() {  # <app>: sets text
  printf '' | /usr/bin/pbcopy
  send "$1" 0.15 M-a M-c W3 || return 1
  sleep 0.4
  text=$(/usr/bin/pbpaste; print -n .)
  text=${text%.}
}

open_app() {
  case $1 in
    TextEdit)
      : > "$HOME/titiq_vm/typing.txt"
      /usr/bin/open -a TextEdit "$HOME/titiq_vm/typing.txt" ;;
    'Google Chrome')
      /usr/bin/open -na 'Google Chrome' --args --user-data-dir="$HOME/titiq_vm/chrome" \
        --no-first-run --no-default-browser-check "file://$PAGE" ;;
    Safari) /usr/bin/open -a Safari "$PAGE" ;;
    *) finish STOP unknown-app ;;
  esac
  sleep 3
  activate "$1"
}

scene() {  # <app> <name> <expected> <keys>
  local app=$1 name=$2 wanted=$3 text='' word=typed delay=0.12 part open=unknown
  local -a keys=(${=4})
  if (( ! scenes )); then scenes=1; step "scenes begin"; fi
  if [[ $keys[1] == FAST ]]; then delay=0.02; shift keys; fi
  activate "$app" && send "$app" 0.1 ESC ESC M-a BS W KANA W3 || word=not-in-front
  while [[ $word == typed ]] && (( $#keys )); do
    part=(${keys[1,(i)AWAY]})
    keys=(${keys[$#part+1,-1]})
    if [[ $part[-1] == AWAY ]]; then
      part=(${part[1,-2]})
      (( ! $#part )) || send "$app" $delay $part || word=not-in-front
      activate Finder && sleep 1 && activate "$app" && sleep 1 || word=not-in-front
    else
      send "$app" $delay $part || word=not-in-front
    fi
  done
  sleep 1
  if [[ $word == typed ]]; then
    open=$(composing "$app")
    read_field "$app" || word=not-in-front
  fi
  [[ $word != typed ]] || word=$(typing_judge "$text" "$wanted" "$open")
  /usr/sbin/screencapture -x "$OUT/${app// /-}-$name.png" || true
  print -r -- "$app"$'\t'"$name"$'\t'"$word"$'\t'"${(qqqq)text}"$'\t'"${(qqqq)wanted}"$'\t'"composing=$open" >> "$OUT/results.tsv"
  step "$app $name: $word ${(qqqq)text}"
  [[ $wanted == '?' ]] || (( ++compared ))
  [[ $word == (ok|recorded) ]] || (( ++failed ))
}

phase=base
chmod +x ./tis_tool
source_pair=
setup_snapshot $HIRAGANA && [[ $source_pair == enabled:enabled && -d $APP ]] ||
  finish STOP "base-not-ready-${source_pair/:/-}"

phase=scenes-file
typing_read_scenes ./typing_scenes.txt $live || finish STOP bad-scenes

phase=settings
[[ $live == (on|off) ]] || finish STOP live
profile="$HOME/Library/Application Support/Titiq"
mkdir -p "$profile"
# config.proto field 69 (use_live_conversion). Titiq starts again below.
if [[ $live == on ]]; then printf '\250\004\001'; else printf '\250\004\000'; fi > "$profile/config1.db"
/usr/bin/defaults write com.apple.TextEdit RichText -int 0
if [[ $recording == trace ]]; then ( umask 077; : > "$TRACE" ); fi
cat > "$PAGE" <<'H'
<!DOCTYPE html><meta charset="utf-8"><title>typing</title>
<style>html,body{margin:0;height:100%}textarea{box-sizing:border-box;width:100%;height:100%;font-size:20px}</style>
<textarea autofocus></textarea>
<script>const t=document.querySelector('textarea');t.focus();addEventListener('focus',()=>t.focus());
t.addEventListener('compositionstart',()=>{document.title='composing'});
t.addEventListener('compositionend',()=>{document.title='typing'});</script>
H

phase=update
update_titiq

for app in "$@"; do
  phase=open
  open_app "$app" || unready "open-${app// /-}"
  phase=trial
  if ! trial "$app"; then
    /usr/sbin/screencapture -x "$OUT/trial-${app// /-}.png" || true
    unready "trial-${app// /-}"
  fi
  check_alive "before-${app// /-}"
  phase=scenes
  for (( i = 1; i <= $#scene_names; i++ )); do
    scene "$app" "$scene_names[i]" "$scene_texts[i]" "$scene_keys[i]"
  done
  (( failed )) || check_alive "after-${app// /-}"
done
(( ! failed )) || finish FAIL "scenes-$failed"
(( compared )) || finish STOP nothing-compared
finish PASS "$compared compared, $(( $#scene_names * $# - compared )) recorded"
