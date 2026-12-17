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
        case "$action/$ui_result" in
          ready/ready|allow/clicked) ;;
          (ready|allow)/(auth|foreground|window|sheet|question-count|question|buttons|disabled|timeout|click-unknown|ui-error))
            phase="$action-$ui_result"
            return 4 ;;
          *) phase="$action-ui-error"; return 4 ;;
        esac ;;
    esac
  done
  return 0
}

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
    setup_read_sources || return 4
    setup_source_state "$sources" || return 4
    [[ $source_state == enabled ]] && return 0
    (( attempt == 50 )) || setup_pause || return 4
  done
  return 4
}
