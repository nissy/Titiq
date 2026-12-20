#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Exercise only the shared setup decisions. Never load the guest adapter.
emulate -L zsh
setopt err_exit no_unset pipe_fail
source "${0:A:h}/guest/setup_flow.zsh"
readonly BUNDLE_ID=io.github.nissy.inputmethod.Titiq
readonly enabled_row="$BUNDLE_ID enabled=true selected=false selectable=false"
readonly disabled_row="$BUNDLE_ID enabled=false selected=false selectable=false"
readonly mode_row="$BUNDLE_ID.base enabled=true selected=true selectable=true"

# Observation models (#221). A broken observation must not change anything,
# and it never uses the gate's unbounded reader.
setup_read_sources() { print -u2 'FAIL observation used the gate reader'; exit 1; }
setup_observe_read() {
  (( ++observation_reads ))
  [[ $observation == working ]] || return 1
  sources="$enabled_row"$'\n'"$mode_row"
}
setup_record_source() {
  [[ $observation == working ]] || return 1
  records+=("$1 $2")
  record_phases+=("$1=${phase-}")
}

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
  local phase=initial rc=0 expected_rc=4 observed_sources=''
  local -a calls=() expected=() records=() wanted_records=() record_phases=() wanted_phases=()
  local -i observation_reads=0
  local action
  for action in $sequence; do
    expected+=("$action")
    [[ $action != "$interrupted" ]] || break
  done
  if [[ $interrupted == none ]]; then
    expected_rc=0
  fi

  # Registration is observed after a successful postinstall, the approval
  # after the allow step returned a word. A broken observation still reads
  # once per point and records nothing.
  local -a points=()
  if (( ${expected[(I)postinstall]} )) && [[ $interrupted != postinstall ]]; then
    points+=(registered)
  fi
  if (( ${expected[(I)allow]} )); then
    if [[ $interrupted != allow ]]; then points+=(allow-clicked)
    elif [[ $command_rc == 0 ]]; then points+=("$wanted")
    fi
  fi
  # The stop reason is settled before the observation that follows it.
  if [[ $observation == working ]]; then
    for action in $points; do
      wanted_records+=("$action titiq=enabled hiragana=enabled")
      case $action in
        registered) wanted_phases+=("$action=postinstall") ;;
        allow-clicked) wanted_phases+=("$action=allow") ;;
        *) wanted_phases+=("$action=$action") ;;
      esac
    done
  fi

  setup_input || rc=$?
  if [[ $rc != $expected_rc || $phase != "$wanted" || "${(j:,:)calls}" != "${(j:,:)expected}" ||
        "${(j:,:)records}" != "${(j:,:)wanted_records}" || $observation_reads != ${#points} ||
        "${(j:,:)record_phases}" != "${(j:,:)wanted_phases}" ]]; then
    print -u2 -r -- "FAIL $interrupted ($response, $command_rc): $phase/$rc, expected $wanted/$expected_rc"
    print -u2 -r -- "actions: $calls"
    print -u2 -r -- "records: $records / $wanted_records"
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

for observation in working broken; do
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
  for reason in auth foreground window sheet question-none question-multiple question-not-list \
                question-mismatch question-error notice-missing notice-mismatch \
                buttons-count buttons-mismatch buttons-error \
                disabled timeout click-unknown ui-error; do
    check_setup "$point" "$reason" 0 "$point-$reason"
  done
  for invalid in missing '' unexpected private/auth /sheet extra/timeout $'clicked\nready'; do
    check_setup "$point" "$invalid" 0 "$point-ui-error"
  done
  # The words before #221 split them are no longer answers.
  for old_word in question-count question buttons; do
    check_setup "$point" "$old_word" 0 "$point-ui-error"
  done
done
check_setup ready clicked 0 ready-ui-error
check_setup allow ready 0 allow-ui-error
done
print 'PASS setup order and observation points with working and broken records'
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
set n to "入力ソースのデベロッパは、この入力ソースを使用して入力されたすべての内容にアクセスできるようになります。これには、クレジットカード番号や自宅住所などの機密情報が含まれる可能性があります。"
-- Apple's other wording of the notice, in the same resource. Not observed on the sheet.
set other to "デベロッパは、この入力ソースを使用して入力されたすべての内容にアクセスできます。これには、クレジットカード番号や自宅住所などの機密情報が含まれる可能性があります。"
set labels to {"許可しない", "許可"}
if approvalIssue({q, n}, labels, true) is not "" then error "valid"
if approvalIssue({}, labels, true) is not "question-none" then error "missing"
if approvalIssue({q}, labels, true) is not "notice-missing" then error "no notice"
if approvalIssue({q, n, "warning"}, labels, true) is not "question-multiple" then error "extra"
if approvalIssue(q, labels, true) is not "question-not-list" then error "not a list"
if approvalIssue({n, q}, labels, true) is not "question-mismatch" then error "swapped"
if approvalIssue({q & " ", n}, labels, true) is not "question-mismatch" then error "space"
if approvalIssue({"“titiq”が“Titiq”を有効にすることを許可しますか?", n}, labels, true) is not "question-mismatch" then error "case"
if approvalIssue({missing value, n}, labels, true) is not "question-mismatch" then error "missing value"
if approvalIssue({q, other}, labels, true) is not "notice-mismatch" then error "other notice"
if approvalIssue({q, n & " "}, labels, true) is not "notice-mismatch" then error "notice space"
if approvalIssue({q, missing value}, labels, true) is not "notice-mismatch" then error "notice missing value"
if approvalIssue({q, n}, {"許可", "許可しない"}, true) is not "buttons-mismatch" then error "order"
if approvalIssue({q, n}, labels & {"許可"}, true) is not "buttons-count" then error "extra button"
if approvalIssue({q, n}, "許可", true) is not "buttons-count" then error "button list"
if approvalIssue({q, n}, labels, false) is not "disabled" then error "disabled"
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

# Observation only (#221). Each state word comes from the same single list.
check_observe() {
  local observation=working observed_sources='' observation_reads=0
  local -a records=()
  setup_observe point "$1"
  [[ "${records[*]}" == "point $2" && $observation_reads == 0 ]] || {
    print -u2 -r -- "FAIL observe ${records[*]} for $1, expected $2"; exit 1; }
}
check_observe "$other_row" 'titiq=missing hiragana=missing'
check_observe "$disabled_row"$'\n'"$inactive_mode" 'titiq=disabled hiragana=disabled'
check_observe "$enabled_row"$'\n'"$active_mode" 'titiq=enabled hiragana=enabled'
check_observe "$disabled_row"$'\n'"$active_mode" 'titiq=disabled hiragana=enabled'
check_observe "$enabled_row"$'\n'"$enabled_row"$'\n'"$active_mode" 'titiq=unknown hiragana=enabled'
check_observe "${enabled_row/true/unknown}"$'\n'"$inactive_mode" 'titiq=unknown hiragana=disabled'
check_observe "$enabled_row"$'\n'"$active_mode"$'\ninvalid' 'titiq=unknown hiragana=unknown'
check_observe '' 'titiq=unknown hiragana=unknown'
# A failed read or record is reported as unknown and never as a failure.
setup_observe_read() { (( ++observation_reads )); return 1; }
() {
  local observation=broken observed_sources=x observation_reads=0 rc=0
  local -a records=()
  setup_observe point || rc=$?
  [[ $rc == 0 && $observed_sources == 'titiq=unknown hiragana=unknown' &&
     $observation_reads == 1 && ${#records} == 0 ]] || { print -u2 'FAIL broken observation'; exit 1; }
}

# The registration wait records changes and its end from the lists the gate
# read, never reading again. A broken record changes nothing.
setup_read_sources() {
  (( ++reads ))
  sources=${lists[reads]-$disabled_row}
  (( reads != broken_at ))
}
check_wait_records() {
  local observation=$1 broken_at=$2 wanted_rc=$3 wanted_reads=$4 observed_sources=$5 reads=0 pauses=0 rc=0 sources
  local -a records=() lists=("${(@s:|:)6}") wanted=("${(@s:|:)7}")
  [[ $observation == working ]] || wanted=()
  setup_wait_enabled || rc=$?
  if [[ $rc != "$wanted_rc" || $reads != "$wanted_reads" || "${(j:|:)records}" != "${(j:|:)wanted}" ]]; then
    print -u2 -r -- "FAIL wait records $observation $broken_at $rc/$reads: ${(j:|:)records}"
    exit 1
  fi
}
readonly dd='titiq=disabled hiragana=missing' ee='titiq=enabled hiragana=missing'
for observation in working broken; do
  check_wait_records $observation 0 0 1 '' "$enabled_row" "enabled-wait $ee"
  check_wait_records $observation 0 0 3 "$dd" "$disabled_row|$disabled_row|$enabled_row" "enabled-wait $ee"
  check_wait_records $observation 0 4 50 "$dd" "$disabled_row" "enabled-deadline $dd"
  check_wait_records $observation 2 4 2 "$dd" "$disabled_row" "enabled-stopped titiq=unknown hiragana=unknown"
  check_wait_records $observation 0 4 1 "$dd" "$disabled_row"$'\n'"$disabled_row" \
    "enabled-wait titiq=unknown hiragana=missing|enabled-stopped titiq=unknown hiragana=missing"
done
print 'PASS observation of input source states'

check_word() {
  local got
  got=$($1 "$2" "$3")
  [[ $got == "$4" ]] || { print -u2 -r -- "FAIL $1 '$2' gave $got, expected $4"; exit 1; }
}
check_word setup_input_kind 日本 日本 japanese
check_word setup_input_kind '' 日本 empty
check_word setup_input_kind nihonn 日本 latin
check_word setup_input_kind $'nihon\n' 日本 latin
check_word setup_input_kind $'日本\n' 日本 other
check_word setup_input_kind にほん 日本 other
check_word setup_input_kind にほん にほん japanese
check_word setup_source_word "$BUNDLE_ID.base" "$BUNDLE_ID.base" hiragana
check_word setup_source_word com.apple.keylayout.ABC "$BUNDLE_ID.base" other
check_word setup_source_word "$BUNDLE_ID" "$BUNDLE_ID.base" other
check_word setup_source_word '' "$BUNDLE_ID.base" unknown
check_word setup_source_word '?' "$BUNDLE_ID.base" unknown
check_word setup_source_word $'a\nb' "$BUNDLE_ID.base" unknown
print 'PASS input stage words'

# The guest's answers and the flow's accepted words are one list. The error
# handler passes on exactly the words raised or returned by the checks; the
# observation loop and the run handler add the rest.
readonly guest_dir="${0:A:h}/guest"
readonly script_text="$(<"$guest_dir/allow_input.applescript")"
words_in() { print -r -- "$1" | grep -oE "$2 \"[a-z-]+\"" | sed -E 's/^[a-z]+ "(.*)"$/\1/' | sort -u; }
handler_words=(${(@Q)${(s:, :)${${(M)${(f)script_text}:#*repeat with tagName in \{*}#*\{}%\}*}})
check_text=$(sed '/^on run argv$/,$d' "$guest_dir/allow_input.applescript")
raised=(${(f)"$({ words_in "$check_text" error; words_in "$(sed -n '/^on approvalIssue(/,/^end approvalIssue$/p' "$guest_dir/allow_input.applescript")" return; } | sort -u)"})
handler_words=(${(o)handler_words}) raised=(${(o)raised})
[[ "$handler_words" == "$raised" ]] || {
  print -u2 -r -- "FAIL handler words $handler_words / $raised"; exit 1; }
script_words=(${(ou)handler_words} ${(f)"$(words_in "$script_text" return)"})
script_words=(${(ou)script_words})
sorted_words=(${(o)setup_ui_words})
[[ "$script_words" == "$sorted_words" ]] || {
  print -u2 -r -- "FAIL stop words differ: $script_words / $sorted_words"; exit 1; }
# The documented stop words are the same list, without the two answers.
doc_words=(${(f)"$(sed -n '/^The words are/,/Before #221 split/p' "${0:A:h:h:h}/docs/titiq_vm.md" |
  sed 's/Before #221 split.*//' | grep -oE '`[a-z-]+`' | tr -d '`' | sort -u)"})
stop_only=(${(o)setup_ui_words:#(ready|clicked)})
[[ "$doc_words" == "$stop_only" ]] || {
  print -u2 -r -- "FAIL documented stop words: $doc_words / $stop_only"; exit 1; }
# Observation runs after the authentication check, only while waiting to
# allow, and never between the two button checks and the click.
loop=$(sed -n '/^on observeSettings(/,/^end observeSettings$/p' "$guest_dir/allow_input.applescript")
[[ ${#${(M)${(f)loop}:#*observeSources*}} == 1 &&
   $loop == *'my rejectAuth()'$'\n''      if allowOne then my observeSources(deadline)'$'\n'* ]] || {
  print -u2 -r -- "FAIL observation position"; exit 1; }
[[ ${${loop#*my checkedAllowButton()}%%click allowButton*} != *observe* ]] || exit 1
# Both checks run, the second gives the only button that is clicked.
[[ ${#${(M)${(f)loop}:#*checkedAllowButton()*}} == 2 &&
   $loop == *$'            my checkedAllowButton()\n'*$'            set allowButton to my checkedAllowButton()\n'* &&
   $(print -r -- "$loop" | grep -cE '^[[:space:]]*click ') == 1 && $loop == *$'              click allowButton\n'* &&
   ${${loop#*set allowButton to my checkedAllowButton()}%%click allowButton*} != *allowButton* ]] || {
  print -u2 'FAIL double check before the click'; exit 1; }
grep -q 'observe_sources.zsh; do' "${0:A:h}/run.zsh" || { print -u2 'FAIL helper not sent'; exit 1; }
grep -qx "setup_observe_read() { sources=\$(/usr/bin/perl -e 'alarm 2; exec @ARGV' ./tis_tool list) }" \
  "$guest_dir/setup_guest.zsh" || { print -u2 'FAIL unbounded observation read'; exit 1; }
! grep -q 'setup_read_sources' "$guest_dir/observe_sources.zsh" || { print -u2 'FAIL helper uses gate reader'; exit 1; }
observer=$(sed -n '/^on observeSources(/,/^end observeSources$/p' "$guest_dir/allow_input.applescript")
[[ ${${(f)observer}[2]} == '  try' && ${${(f)observer}[-2]} == '  end try' &&
   $observer == *'if (deadline - now) < 4 then return'* &&
   $observer == *'(now - lastObserved) < 2 then return'* ]] || {
  print -u2 'FAIL observation bounds'; exit 1; }
# The notice is Apple's text, copied exactly (93 characters; SHA-256 of its
# UTF-8 bytes below). Compare it with the macOS resource before changing it.
notice=${${(M)${(f)script_text}:#*item 2 of questions, \"*}#*item 2 of questions, \"}
notice=${notice%%\"*}
[[ -n $notice &&
   $(printf '%s' "$notice" | shasum -a 256 | cut -d' ' -f1) == 03f194cc6c5f3d67b97a83196e502cded1b69d37dded310f7cab66152839c321 ]] || {
  print -u2 'FAIL notice text changed'; exit 1; }
print 'PASS stop words and observation position'

# Input stages (#221): one line per proof on every way out, with not-run for
# stages never attempted and unknown for an attempt without an answer.
setup_record_stage() { stage_lines+=("$1"); }
check_stages() {
  local -a stage_lines=()
  local input_label='' input_select input_current input_typed
  input_begin doc
  eval "$1"
  input_record
  input_record
  [[ "${(j:|:)stage_lines}" == "doc $2" ]] || {
    print -u2 -r -- "FAIL stages ${(j:|:)stage_lines}, expected doc $2"; exit 1; }
}
check_stages ':' 'select=not-run current=not-run typed=not-run'
check_stages 'input_select=failed' 'select=failed current=not-run typed=not-run'
check_stages 'input_select=ok input_current=unknown' 'select=ok current=unknown typed=not-run'
check_stages 'input_select=ok input_current=hiragana input_typed=unknown' 'select=ok current=hiragana typed=unknown'
check_stages 'input_select=ok input_current=other input_typed=latin' 'select=ok current=other typed=latin'
() {
  local -a stage_lines=()
  local input_label=''
  input_record
  setup_record_stage() { return 1; }
  input_begin doc; input_record || exit 1
  (( ${#stage_lines} == 0 )) || exit 1
}
# Each guest records from its EXIT trap, marks a stage unknown before trying
# it, and the e2e check keeps its original exit path for the read-back.
e2e=$(<"$guest_dir/e2e_textedit.zsh")
split=$(<"$guest_dir/split_textedit.zsh")
ends=$'\ntrap \'at_end $?\' EXIT\ntrap \'at_end $?\' ZERR\n'
[[ $e2e == *$'\nguest_end() { input_record; }'$ends* &&
   $split == *$'\nguest_end() {\n  rescue_trace || :\n  input_record\n'*$'\n}'$ends* &&
   $(<"$guest_dir/setup_flow.zsh") == *$'\nat_end() {\n  (( ZSH_SUBSHELL == 0 && ! ${guest_ended:-0} )) || return 0\n  guest_ended=1\n  guest_end $1\n}'* &&
   $e2e == *$'  input_select=failed\n  ./tis_tool select'* &&
   $e2e == *$'  input_current=unknown\n  current=$(./tis_tool current)\n'* &&
   $e2e == *$'  input_typed=unknown\n  keys \'key code {45'* &&
   $split == *$'input_select=failed\n./tis_tool select'* &&
   $split == *$'  input_typed=unknown\n  editor keys "${keycodes[nihonn]}"'* &&
   $split == *$'  input_typed=unknown\n  send_key nihonn'* &&
   $split == *$'[[ -z ${input_label-} ]] || input_current=$(setup_source_word "$now" "$HIRAGANA")\n'* &&
   ${split%%$'\n  trap - EXIT'*} == *$'\ninput_record\n'* ]] || {
  print -u2 'FAIL input stage wiring'; exit 1; }
[[ $(<"$guest_dir/textedit_setup.zsh") != *input_record* ]] || exit 1
print 'PASS input stage records'
