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
  local source_state=unset rc=0
  setup_source_state "$1" || rc=$?
  if [[ $rc != "$2" || ( $rc == 0 && $source_state != "$3" ) ]]; then
    print -u2 -r -- "FAIL source state $source_state/$rc for $1"
    exit 1
  fi
}

check_sources '' 0 pending
check_sources "$mode_row" 0 pending
check_sources "$mode_row"$'\n'"$disabled_row" 0 pending
check_sources "$mode_row"$'\n'"$enabled_row" 0 enabled
check_sources "$enabled_row" 0 enabled
check_sources "$enabled_row"$'\n'"$enabled_row" 4
check_sources "$disabled_row"$'\n'"$enabled_row" 4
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
