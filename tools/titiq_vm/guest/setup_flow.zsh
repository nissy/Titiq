# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause

# setup_action supplies the guest effects or a model. No operation is replayed.
setup_input() {
  setup_ready && setup_steps install expand postinstall && setup_allow
}

setup_ready() { setup_steps open-settings ready-before ready ready-after }
setup_allow() { setup_steps allow-before allow allow-after enabled }

setup_steps() {
  local action ui_result
  (( $# )) || return 4
  for action in "$@"; do
    phase=$action
    ui_result=''
    setup_action "$action" || return 4
    case $action in
      ready|allow)
        local word=$ui_result
        case "$action/$word" in
          ready/ready|allow/clicked) ;;
          */(ready|clicked)) word=ui-error ;;
          *) [[ $word == (${(j:|:)~setup_ui_words}) ]] || word=ui-error ;;
        esac
        # Settle the stop reason before observing, so a slow observation can
        # never hide it.
        [[ $action/$word == (ready/ready|allow/clicked) ]] || phase="$action-$word"
        [[ $action == ready ]] || setup_observe "allow-$word"
        [[ $action/$word == (ready/ready|allow/clicked) ]] || return 4 ;;
      postinstall) setup_observe registered ;;
    esac
  done
  return 0
}

# Every word allow_input.applescript may return. Keep it equal to the list in
# its error handler: setup_test.zsh compares both lists.
readonly -a setup_ui_words=(ready clicked auth foreground window sheet
  question-none question-multiple question-not-list question-mismatch question-error
  notice-missing notice-mismatch
  buttons-count buttons-mismatch buttons-error disabled timeout click-unknown ui-error)

# An enabled row is evidence only for the requested bundle, never for a
# similarly named mode. Missing/disabled rows may still be registering.
setup_source_state() {
  local row found=missing target=${2:-$BUNDLE_ID}
  local -a fields
  source_state=invalid
  [[ -n $1 ]] || return 4
  for row in "${(@f)1}"; do
    fields=("${(@s: :)row}")
    (( ${#fields} == 4 )) || return 4
    [[ -n $fields[1] && $fields[1] != "?" && $fields[1] != *[[:space:]]* &&
       $fields[2] == enabled=(true|false|unknown) && $fields[3] == selected=(true|false) &&
       $fields[4] == selectable=(true|false) ]] || return 4
    [[ $fields[1] == "$target" ]] || continue
    if [[ $found != missing ]]; then found=duplicate; continue; fi
    case $fields[2] in
      enabled=true) found=enabled ;;
      enabled=false) found=disabled ;;
      *) found=unknown ;;
    esac
  done
  source_state=$found
  [[ $found != (duplicate|unknown) ]] || return 4
  return 0
}

# Both identifiers must be judged against the same list. Record both outcomes
# before returning any error, without changing the normal installer's gate.
setup_snapshot() {
  local sources=''
  source_pair=unavailable:unavailable
  setup_read_sources || return 4
  setup_pair "$sources" "$1"
}

setup_pair() {
  local sources=$1 source_state parent rc=0
  setup_source_state "$sources" "$BUNDLE_ID" || rc=4
  parent=$source_state
  setup_source_state "$sources" "$2" || rc=4
  source_pair="${parent}:$source_state"
  return "$rc"
}

# An enabled mode cannot enable its parent. Only an existing, disabled parent
# or an entirely absent source is eligible for a single registration request.
setup_registration() {
  case $1 in
    enabled:enabled) decision=ready ;;
    missing:missing|disabled:(missing|disabled|enabled)) decision=register ;;
    *) decision=stop; return 4 ;;
  esac
}

setup_initial_sources() {
  local source_pair decision
  setup_pair "$1" "$2" && setup_registration "$source_pair" && [[ $decision == register ]]
}

setup_wait_enabled() {
  local source_state
  local -i attempt
  for (( attempt=1; attempt<=50; ++attempt )); do
    sources=''
    if ! setup_read_sources; then
      setup_observe enabled-stopped ''
      return 4
    fi
    # Record the list the gate just read; observation never reads again.
    setup_observe_change enabled-wait "$sources"
    setup_source_state "$sources" || { setup_observe enabled-stopped "$sources"; return 4; }
    [[ $source_state == enabled ]] && return 0
    (( attempt == 50 )) || setup_pause || return 4
  done
  setup_observe enabled-deadline "$sources"
  return 4
}

# Observation only (#221): never changes a decision, an exit status or the
# order of setup actions. Each state is one of missing, disabled, enabled or
# unknown; read failures, duplicates and malformed rows are unknown.
setup_state_word() {
  case $1 in
    missing|disabled|enabled) print -r -- "$1" ;;
    *) print -r -- unknown ;;
  esac
}

# setup_observe <point> [list]: without a list it reads one through the
# bounded setup_observe_read, never the gate's setup_read_sources; with one
# (even empty) it uses that list, so the caller's gate and the record agree.
setup_observe() {
  local sources=''
  if (( $# > 1 )); then
    sources=$2
  else
    setup_observe_read 2>/dev/null || sources=''
  fi
  setup_observe_quiet "$sources"
  setup_record_source "$1" "$observed_sources" 2>/dev/null || true
  return 0
}

# Records only when the pair differs from the last one observed.
setup_observe_change() {
  local before=${observed_sources-}
  setup_observe_quiet "$2"
  [[ $observed_sources == "$before" ]] ||
    setup_record_source "$1" "$observed_sources" 2>/dev/null || true
  return 0
}

# A subshell keeps any error of the observation away from the caller.
setup_observe_quiet() {
  observed_sources=$(setup_observe_line "$1" 2>/dev/null) || observed_sources=''
  [[ $observed_sources == "titiq="(missing|disabled|enabled|unknown)" hiragana="(missing|disabled|enabled|unknown) ]] ||
    observed_sources='titiq=unknown hiragana=unknown'
}
setup_observe_line() {
  local source_pair=unknown:unknown
  setup_pair "$1" "$BUNDLE_ID.base" || true
  print -r -- "titiq=$(setup_state_word "${source_pair%%:*}") hiragana=$(setup_state_word "${source_pair#*:}")"
}

# setup_input_kind <actual> <expected>: a word for what reached a document,
# never the text itself. A caller that could not read the text records
# unknown instead of calling this.
setup_input_kind() {
  if [[ $1 == "$2" ]]; then print -r -- japanese
  elif [[ -z $1 ]]; then print -r -- empty
  elif [[ $1 != *[^[:ascii:]]* ]]; then print -r -- latin
  else print -r -- other
  fi
}

# setup_source_word <selected id> <Hiragana id>: hiragana, other or unknown.
setup_source_word() {
  if [[ $1 == "$2" ]]; then print -r -- hiragana
  elif [[ -z $1 || $1 == "?" || $1 == *[[:space:]]* ]]; then print -r -- unknown
  else print -r -- other
  fi
}

# The stages of a Japanese input proof (#221): the selection request, the
# selected source read back, and the kind of text that reached a blank
# document. Each is not-run until attempted. A stage that was attempted but
# gave no answer is unknown. The caller sets a stage to unknown just before
# attempting it, and calls input_record from its EXIT trap, so every way out
# leaves one line. Never records the text itself.
input_begin() {
  input_label=$1 input_select=not-run input_current=not-run input_typed=not-run
}
# Runs the guest's guest_end with the exit status once, in the main shell,
# however the guest ends. zsh 5.9 skips the EXIT trap when err_exit fires
# inside a function (see vm_guarded in ../common.zsh); ZERR runs exactly
# where err_exit ends the shell. Each guest sets both at its top level,
#   trap 'at_end $?' EXIT; trap 'at_end $?' ZERR
# because traps set from a function here see $? as 0 (zsh 5.9, measured).
at_end() {
  (( ZSH_SUBSHELL == 0 && ! ${guest_ended:-0} )) || return 0
  guest_ended=1
  guest_end $1
}

input_record() {
  [[ -n ${input_label-} ]] || return 0
  setup_record_stage "$input_label select=$input_select current=$input_current typed=$input_typed" \
    2>/dev/null || true
  input_label=''
  return 0
}
