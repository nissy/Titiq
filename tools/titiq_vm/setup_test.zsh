#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Exercise only the shared setup decisions. Never load the guest adapter.
emulate -L zsh
setopt err_exit no_unset pipe_fail
source "${0:A:h}/guest/setup_flow.zsh"

readonly -a sequence=(open-settings ready-before ready ready-after install expand
                      postinstall allow-before allow allow-after enabled)

# Record every call, including any duplicate click request or later action
# attempted after a failure. A failed command may still have printed success.
setup_action() {
  calls+=("$1")
  if [[ $1 == "$interrupted" ]]; then
    [[ $response == missing ]] || ui_result=$response
    return "$command_rc"
  fi
  case $1 in
    ready) ui_result=ready ;;
    allow) ui_result=clicked ;;
  esac
  return 0
}

check_setup() {
  local interrupted=$1 response=$2 command_rc=$3 wanted=$4
  local phase=initial rc=0 expected_rc=4
  local -a calls=() expected=()
  local action
  for action in $sequence; do
    expected+=("$action")
    [[ $action != "$interrupted" ]] || break
  done
  if [[ $interrupted == none ]]; then
    expected_rc=0
  fi

  setup_input || rc=$?
  if [[ $rc != $expected_rc || $phase != "$wanted" || "${(j:,:)calls}" != "${(j:,:)expected}" ]]; then
    print -u2 -r -- "FAIL $interrupted ($response, $command_rc): $phase/$rc, expected $wanted/$expected_rc"
    print -u2 -r -- "actions: $calls"
    exit 1
  fi
}

check_split() {
  local interrupted=none phase source_state
  local -a calls=()
  setup_ready && setup_steps install || exit 1
  [[ "$calls" == "open-settings ready-before ready ready-after install" ]] || exit 1
  calls=()
  setup_ready && setup_allow || exit 1
  [[ "$calls" == "open-settings ready-before ready ready-after allow-before allow allow-after enabled" ]] || exit 1
  calls=()
  setup_ready || exit 1
  [[ "$calls" == "open-settings ready-before ready ready-after" ]] || exit 1
  if setup_steps; then exit 1; fi
}

check_split
check_setup none missing 0 enabled
for point in $sequence; do
  case $point in
    ready) check_setup ready ready 1 ready ;;
    allow) check_setup allow clicked 1 allow ;;
    *) check_setup "$point" missing 1 "$point" ;;
  esac
done

for point in ready allow; do
  for reason in auth foreground window sheet question-count question buttons disabled timeout click-unknown ui-error; do
    check_setup "$point" "$reason" 0 "$point-$reason"
  done
  for invalid in missing '' unexpected private/auth /sheet extra/timeout $'clicked\nready'; do
    check_setup "$point" "$invalid" 0 "$point-ui-error"
  done
done
check_setup ready clicked 0 ready-ui-error
check_setup allow ready 0 allow-ui-error
readonly BUNDLE_ID=io.github.nissy.inputmethod.Titiq
readonly enabled_row="$BUNDLE_ID enabled=true selected=false selectable=false"
readonly disabled_row="$BUNDLE_ID enabled=false selected=false selectable=false"
readonly mode_row="$BUNDLE_ID.base enabled=true selected=true selectable=true"
check_sources() {
  local source_state=enabled rc=0
  setup_source_state "$1" "${4:-$BUNDLE_ID}" || rc=$?
  if [[ $rc != "$2" || $source_state != "${3:-invalid}" ]]; then
    print -u2 -r -- "FAIL source state $source_state/$rc for $1"
    exit 1
  fi
}

check_sources '' 4
check_sources ' ' 4
check_sources "$enabled_row"$'\ninvalid' 4
check_sources "$mode_row" 0 enabled "$BUNDLE_ID.base"
check_sources "$mode_row"$'\n'"$mode_row" 4 duplicate "$BUNDLE_ID.base"
check_sources "$mode_row" 0 missing
check_sources "$mode_row"$'\n'"$disabled_row" 0 disabled
check_sources "$mode_row"$'\n'"$enabled_row" 0 enabled
check_sources "$enabled_row" 0 enabled
check_sources "$enabled_row"$'\n'"$enabled_row" 4 duplicate
check_sources "$disabled_row"$'\n'"$enabled_row" 4 duplicate
check_sources "$BUNDLE_ID" 4
check_sources "$BUNDLE_ID enabled=trueish" 4
check_sources "$BUNDLE_ID selected=true enabled=true" 4
check_sources "$BUNDLE_ID enabled=true" 4
check_sources "$enabled_row enabled=false" 4
check_sources "$BUNDLE_ID enabled=true selected=true selectable=unknown" 4
print 'PASS shared input setup decisions'

# Execute only the two pure handlers. Never load the application's run handler.
{
  sed -n '/^on exactText(/,/^end approvalIssue$/p' "${0:A:h}/guest/allow_input.applescript"
  cat <<'MODEL'
set q to "“Titiq”が“Titiq”を有効にすることを許可しますか?"
set labels to {"許可しない", "許可"}
if approvalIssue({q}, labels, true) is not "" then error "valid"
if approvalIssue({}, labels, true) is not "question-count" then error "missing"
if approvalIssue({q, "warning"}, labels, true) is not "question-count" then error "extra"
if approvalIssue({q & " "}, labels, true) is not "question" then error "space"
if approvalIssue({"“titiq”が“Titiq”を有効にすることを許可しますか?"}, labels, true) is not "question" then error "case"
if approvalIssue({q}, {"許可", "許可しない"}, true) is not "buttons" then error "order"
if approvalIssue({q}, labels & {"許可"}, true) is not "buttons" then error "extra button"
if approvalIssue({q}, labels, false) is not "disabled" then error "disabled"
return "PASS approval content"
MODEL
} | /usr/bin/osascript -

setup_read_sources() {
  (( ++reads ))
  sources=$disabled_row
  if (( reads >= ready_at )); then sources=$enabled_row; fi
  (( reads != broken_at ))
}
setup_pause() { (( ++pauses )); }
check_wait() {
  local ready_at=$1 broken_at=$2 reads=0 pauses=0 sources rc=0
  setup_wait_enabled || rc=$?
  [[ $reads == "$3" && $pauses == "$4" && $rc == "$5" ]] || exit 1
}
check_wait 1 0 1 0 0
check_wait 50 0 50 49 0
check_wait 51 0 50 49 4
check_wait 3 3 3 2 4
print 'PASS registration deadline and failed observation'

# A second read could combine observations from two different lists.
# Seed both outputs with stale successes to catch incomplete error paths.
setup_read_sources() {
  (( ++reads ))
  sources=$fixture
  return "$read_rc"
}
check_pair() {
  local fixture=$1 wanted=$2 expected_rc=${3:-0} read_rc=${4:-0} reads=0 rc=0
  local source_pair=enabled:enabled sources="$enabled_row"$'\n'"$mode_row"
  setup_snapshot "$BUNDLE_ID.base" || rc=$?
  if [[ $reads != 1 || $rc != "$expected_rc" || $source_pair != "$wanted" ]]; then
    print -u2 -r -- "FAIL snapshot $source_pair/$rc in $reads reads, expected $wanted/$expected_rc in one"
    exit 1
  fi
}

readonly other_row="com.apple.keylayout.ABC enabled=true selected=true selectable=true"
readonly inactive_mode="$BUNDLE_ID.base enabled=false selected=false selectable=true"
readonly active_mode="$BUNDLE_ID.base enabled=true selected=false selectable=true"
for parent in missing disabled enabled; do
  for mode in missing disabled enabled; do
    rows=("$other_row")
    case $parent in
      disabled) rows+=("$disabled_row") ;;
      enabled) rows+=("$enabled_row") ;;
    esac
    case $mode in
      disabled) rows+=("$inactive_mode") ;;
      enabled) rows+=("$active_mode") ;;
    esac
    check_pair "${(F)rows}" "$parent:$mode"
  done
done
check_pair "$active_mode"$'\n'"$disabled_row" disabled:enabled
check_pair "$enabled_row"$'\n'"$active_mode"$'\n'"$disabled_row" duplicate:enabled 4
check_pair "$inactive_mode"$'\n'"$enabled_row"$'\n'"$active_mode" enabled:duplicate 4
check_pair "$active_mode"$'\n'"$active_mode" missing:duplicate 4
check_pair "$enabled_row"$'\n'"$mode_row"$'\ninvalid' invalid:invalid 4
check_pair '' invalid:invalid 4
check_pair "$enabled_row"$'\n'"$mode_row" unavailable:unavailable 4 1
check_pair '' unavailable:unavailable 4 1
check_pair "${enabled_row/true/unknown}"$'\n'"$active_mode" unknown:enabled 4
check_pair "$enabled_row"$'\n'"${active_mode/true/unknown}" enabled:unknown 4
check_pair "$active_mode"$'\n'"? enabled=false selected=false selectable=false" invalid:invalid 4
print 'PASS independent bundle and Hiragana observations'

check_registration() {
  local decision=ready rc=0
  setup_registration "$1" || rc=$?
  if [[ $decision != "$2" || $rc != "$3" ]]; then
    print -u2 -r -- "FAIL registration $1 gave $decision/$rc, expected $2/$3"
    exit 1
  fi
}
check_registration missing:missing register 0
check_registration missing:disabled stop 4
check_registration missing:enabled stop 4
check_registration disabled:missing register 0
check_registration disabled:disabled register 0
check_registration disabled:enabled register 0
check_registration enabled:missing stop 4
check_registration enabled:disabled stop 4
check_registration enabled:enabled ready 0
for pair in '' enabled disabled: enabled:enabled:extra disabled:duplicate duplicate:enabled \
            unavailable:unavailable invalid:invalid unchecked:unchecked disabled:unknown unknown:enabled; do
  check_registration "$pair" stop 4
done
print 'PASS registration decision and input readiness'

setup_initial_sources "$other_row" "$BUNDLE_ID.base"
setup_initial_sources "$disabled_row"$'\n'"$active_mode" "$BUNDLE_ID.base"
for rows in "$enabled_row" "$active_mode" "${disabled_row/false/unknown}" \
            "$disabled_row"$'\n'"${active_mode/true/unknown}" ''; do
  if setup_initial_sources "$rows" "$BUNDLE_ID.base"; then exit 1; fi
done
print 'PASS initial source checks'
