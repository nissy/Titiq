# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause

# setup_action supplies the guest effects or a model. No operation is replayed.
setup_input() {
  local action ui_result
  for action in open-settings ready-before ready ready-after install expand postinstall \
                allow-before allow allow-after enabled; do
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
  local row count=0
  local -a fields
  for row in "${(@f)1}"; do
    fields=("${(@s: :)row}")
    [[ ${fields[1]:-} == "$BUNDLE_ID" ]] || continue
    (( ++count == 1 && ${#fields} == 4 )) || return 4
    [[ $fields[3] == selected=(true|false) && $fields[4] == selectable=(true|false) ]] || return 4
    case ${fields[2]:-} in
      enabled=true) source_state=enabled ;;
      enabled=false) source_state=pending ;;
      *) return 4 ;;
    esac
  done
  (( count )) || source_state=pending
  return 0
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
