#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Model traces for trace_words.awk (#252, #258, #264). Each case is a trace
# in the shape that src/mac/swift_input writes, read as nested runs, with the
# judgment it must give.
emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly awk_file=${0:A:h}/trace_words.awk
readonly tmp=$(mktemp -d -t trace_words)
trap 'rm -rf $tmp' EXIT
readonly none=9223372036854775807

# The words the checker reads must still be written by the product: a renamed
# trace word would otherwise turn a judgment unknown or wrong.
readonly src=${0:A:h:h:h}/src/mac/swift_input
has() { grep -qF -- "$2" "$src/$1" || { print -u2 -r -- "FAIL $1 lacks $2"; exit 1; } }
has TraceWords.swift '"wrote id=\(ordinal.rawValue) outcome=\(name(outcome))"'
has TraceWords.swift '"replied id=\(id.rawValue) sent='
has TraceWords.swift '"send id=\(request.id.rawValue) kind=\(name(request.kind))"'
has TraceWords.swift '"write id=\(plan.ordinal.rawValue) action=\(label(plan.action)) part=\(part) proof='
# The word of each completion is checked as compiled by trace_words_unit_test (#362).
has TraceWords.swift 'case .finish(let result): return "finish \(result)"'
has TraceWords.swift 'case .idle: return "idle"'
has TraceWords.swift 'case .openEmptyWordRegister: return "openEmptyWordRegister"'
has Executor.swift 'TitiqTrace("event \(Trace.event(event.kind)) \(core.traceState)")'
has Executor.swift 'TitiqTrace("step \(Trace.step(step)) \(core.traceState)")'
has TraceWords.swift '"replied id=\(id.rawValue) sent=\(reply.sent)'
has HostCalls.mm 'TRACE_END("insert", "length=%lu'
has IMKController.mm 'TitiqTrace(@"imk.handleEvent");'
has HostAdapter.swift 'TitiqTrace("write.issued id=\(plan.ordinal.rawValue)")'
has InputState.swift 'state=\(stage)/\(content)"'
has InputState.swift 'case .remainder(nil, _): content = "unlocated"'
has InputState.swift 'case .remainder(.some, _): content = "remainder"'
has HostCalls.mm 'TRACE_END("mark", "range=%@", NSStringFromRange(*outRange));'
has HostCalls.mm 'TRACE_END("setMark", "length=%lu'
has HostCalls.mm 'TRACE_BEGIN("setMark");'
has HostCalls.mm 'TRACE_BEGIN("insert");'
has Request.swift 'case prepareUndo(UInt64), undo(UInt64)'
has Contracts.swift 'enum WriteAction: Sendable {'
# TraceWordsTests checks the compiled WriteOutcome.attempted for each trace word.
# Every word an event is traced as is either an initial or a result kind in
# the awk: each case of the families of Event.Kind, focus, input and
# addressed, and of a completion's answer, host and server by their own
# cases (#362).
cases() {  # file, first line of the type, the line after it
  local text
  text=$(sed -n "/^$2\$/,/^$3/p" $src/$1 | sed 's|//.*||' | tr '\n' ' ')
  while [[ $text == *'('* ]]; do
    text=$(print -r -- "$text" | sed -E 's/\([^()]*\)//g')
  done
  print -r -- "$text" | grep -oE '(case|,) +[a-zA-Z]+' | grep -oE '[a-zA-Z]+$' | grep -v '^case$'
}
kinds=(${(f)"$(cases Contracts.swift 'struct Event: Sendable {' '    let uptimeNanoseconds')"}
  ${(f)"$(cases Inputs.swift 'enum Focus: Sendable {' '}')"}
  ${(f)"$(cases Inputs.swift 'enum Input: Sendable {' '}')"}
  ${(f)"$(cases Inputs.swift 'enum Addressed: Sendable {' '}')"}
  ${(f)"$(cases Outcome.swift 'enum Outcome: Sendable {' '}')"}
  ${(f)"$(cases Outcome.swift 'enum HostAnswer: Sendable {' '}')"}
  ${(f)"$(cases Outcome.swift 'enum ServerAnswer: Sendable {' '}')"})
kinds=(${kinds:#(focus|input|addressed|completed|host|server)})
listed=(${=${(f)"$(sed -n '/^BEGIN {$/,/^}$/p' $awk_file | grep -oE '"[a-zA-Z ]+"' | tr -d '"')"}})
for kind in $kinds; do
  # TraceWordsTests verifies that both .native and .key emit "key".
  if [[ $kind == native ]]; then kind=key; fi
  (( ${listed[(Ie)$kind]} )) || { print -u2 -r -- "FAIL event kind $kind is not classified"; exit 1; }
done
(( ${#kinds} >= 25 )) || { print -u2 "FAIL could not read Event.Kind and its answers"; exit 1; }

seq=0
line() { print -r -- "100 $(( ++seq )) $*"; }
doc() { print -r -- "0 0 doc $1"; }
burst() { print -r -- "0 0 burst $1"; }
st='field=1 activation=1 op=1 state=editing/editing'
key() { line "event key $st"; }
fin() { line "step finish handled field=1 activation=1 op=1 state=${1:-idle}/${2:-idle}"; }
check() {
  local name=$1 want=$2 text=$3 got
  print -r -- "$text" > $tmp/text
  got=$(awk -f $awk_file $tmp/text $tmp/trace)
  if [[ $got != "$want" ]]; then
    print -u2 -r -- "FAIL $name"
    print -u2 -r -- "  got:  ${got//$'\n'/ | }"
    print -u2 -r -- "  want: ${want//$'\n'/ | }"
    exit 1
  fi
}
# A run that writes a commit; $1 is run inside the write (before its permit
# when $2 is before, after it when after), $3 is the outcome.
commit_run() {
  local id=$(( ++wid ))
  key
  line "step write id=$id action=commit part=single proof=continuing $st"
  [[ ${2-} == before ]] && eval "$1"
  line "write.issued id=$id"
  [[ ${2-} == after ]] && eval "$1"
  line 'host.insert begin'; line 'host.insert end length=2 replacement={0, 2}'
  line "event wrote id=$id outcome=${3:-confirmed} $st"
  fin
}
mark_run() {  # $1: length set, $2: the application's answer in the next run
  local id=$(( ++wid ))
  key
  line "step write id=$id action=mark part=single proof=continuing $st"
  line "write.issued id=$id"
  line 'host.setMark begin'; line "host.setMark end length=$1 selection={$1, 0} replacement={$none, 0}"
  line "host.mark end range={9, 9}"
  line "event wrote id=$id outcome=confirmed $st"
  fin editing editing
  local run
  for run in 1 2; do  # Two later runs: the second compares the location.
    key
    line "step observe $st"
    line 'host.mark begin'; line "host.mark end range={${2:-0, $1}}"
    line "event observed $st"
    fin editing editing
  done
}
split_trace() {  # $1 remainder outcome, $2 prefix outcome, $3 final content
  doc QASplit
  mark_run 7
  key
  line "step write id=$(( ++wid )) action=commit part=prefix proof=continuing $st"
  line "write.issued id=$wid"
  line 'host.insert begin'; line 'host.insert end length=3 replacement={0, 7}'
  line "event wrote id=$wid outcome=${2:-prefix(selection)} $st"
  line "step write id=$(( ++wid )) action=mark part=remainder proof=continuing $st"
  line 'host.setMark begin'; line "host.setMark end length=4 selection={4, 0} replacement={3, 4}"
  line "event wrote id=$wid outcome=$1 $st"
  fin idle ${3:-idle}
  eval "${4-}"
  print -r -- '0 0 saved'
  eval "${5-}"
  print -r -- '0 0 end'
  # Opening the next document deactivates this one, in another state.
  line "event deactivate field=1 activation=1 op=0 state=idle/idle"; line "step idle field=1 state=idle/idle"
  line "event activate field=2 activation=2 op=0 state=idle/idle"; line "step idle field=2 state=idle/idle"
}
burst_trace() {  # $1 code inside the Return's write, $2 before|after
  doc QABurst
  mark_run 2
  burst begin
  commit_run "${1-}" "${2-}"
  mark_run 1
  burst end
}
undo_trace() {  # $1 code inside the undo request; $2 = cancel to cancel it
  doc QAUndoBurst
  commit_run
  burst begin
  key
  line "step send id=$(( ++wid )) kind=prepareUndo $st"
  line "event replied id=$wid sent=true consumed=true commit=0 preedit=0 $st"
  fin
  key
  line "step send id=$(( ++wid )) kind=undo $st"
  eval "${1-}"
  if [[ ${2-} == cancel ]]; then line "event cancelledBeforeCall $st"
  else line "event replied id=$wid sent=true consumed=true commit=0 preedit=2 $st"; fi
  fin editing editing
  mark_run 2
  mark_run 3
  burst end
}
wid=0
texts=$'QASplit text=match saved16=7 expected16=7\nQABurst text=match\nQAUndoBurst text=match'

{ split_trace confirmed; burst_trace; undo_trace } > $tmp/trace
check normal $'QASplit tail=written moved=none text=match\nQABurst nested=none moved=none text=match\nQAUndoBurst nested=none moved=none text=match' "$texts"

# #252
{ split_trace notAttempted } > $tmp/trace
check late 'QASplit tail=late moved=none text=match' 'QASplit text=match'
# A run between the save and the end that changes the state.
{ split_trace unproven '' unlocated '' 'line "event correctionDue $st"; fin' } > $tmp/trace
check changed-after-save 'QASplit tail=unknown moved=none text=prefix' 'QASplit text=prefix saved16=3 expected16=7'
# Two writes of the second half.
# The second half written again before the save, as a key would make it.
again='key; line "step write id=$(( ++wid )) action=mark part=remainder proof=x $st"
  line "event wrote id=$wid outcome=REPLACE $st"; fin idle STATE'
{ split_trace unproven '' remainder "${${again/REPLACE/unproven}/STATE/remainder}" } > $tmp/trace
check rewritten-held 'QASplit tail=waiting moved=none text=prefix' 'QASplit text=prefix saved16=3 expected16=7'
{ split_trace unproven '' remainder "${${again/REPLACE/confirmed}/STATE/idle}" } > $tmp/trace
check rewritten-written 'QASplit tail=written moved=none text=match' 'QASplit text=match'
# Two attempted writes, or one that was attempted while the edit still holds.
{ split_trace confirmed '' idle "${${again/REPLACE/confirmed}/STATE/idle}" } > $tmp/trace
check two-attempts 'QASplit tail=unknown moved=none text=match' 'QASplit text=match'
{ split_trace unconfirmed '' remainder } > $tmp/trace
check attempted-and-held 'QASplit tail=unknown moved=none text=prefix' 'QASplit text=prefix saved16=3 expected16=7'
{ split_trace unconfirmed } > $tmp/trace
check attempted-unconfirmed 'QASplit tail=unknown moved=none text=match' 'QASplit text=match'
# A plan after the save that is not attempted leaves the held state as it was.
{ split_trace unproven '' remainder '' "${${again/REPLACE/notAttempted}/STATE/remainder}" } > $tmp/trace
check after-save-plan 'QASplit tail=waiting moved=none text=prefix' 'QASplit text=prefix saved16=3 expected16=7'
{ split_trace confirmed confirmed } > $tmp/trace
check prefix-confirmed 'QASplit tail=written moved=none text=match' 'QASplit text=match'
# No SDK call took place. Neither held state counts as a write.
for outcome in notAttempted occupied unproven protectionChanged; do
  for held in remainder unlocated; do
    { split_trace $outcome '' $held } > $tmp/trace
    check "$outcome held $held" 'QASplit tail=waiting moved=none text=prefix' 'QASplit text=prefix'
  done
done
{ split_trace notAttempted } > $tmp/trace
check lost 'QASplit tail=lost moved=none text=prefix' 'QASplit text=prefix saved16=3 expected16=7'
check prefix-of-another-length 'QASplit tail=unknown moved=none text=prefix' 'QASplit text=prefix saved16=6 expected16=7'
check shorter-is-not-lost 'QASplit tail=unknown moved=none text=shorter' 'QASplit text=shorter saved16=3 expected16=7'
check doubled 'QASplit tail=doubled moved=none text=doubled' 'QASplit text=doubled saved16=11 expected16=7'
check doubled-of-another-length 'QASplit tail=unknown moved=none text=doubled' 'QASplit text=doubled saved16=8 expected16=7'
check longer-is-not-doubled 'QASplit tail=unknown moved=none text=longer' 'QASplit text=longer saved16=11 expected16=7'
check no-text 'QASplit tail=unknown moved=none text=unknown' ''
{ split_trace confirmed unconfirmed } > $tmp/trace
check prefix-unconfirmed 'QASplit tail=unknown moved=none text=match' 'QASplit text=match'
{ doc QASplit; line 'event key x'; line "step write id=1 action=commit part=prefix proof=continuing"
  line "event wrote id=1 outcome=confirmed"; line 'step finish handled' } > $tmp/trace
check no-state 'QASplit tail=unknown moved=unknown text=match' 'QASplit text=match'

{ doc QASplit; mark_run 7; key; line "step write id=$(( ++wid )) action=commit part=prefix proof=x $st"
  line "event wrote id=$wid outcome=confirmed $st"; fin; print -r -- '0 0 saved'; print -r -- '0 0 end' } > $tmp/trace
check no-remainder-write 'QASplit tail=unknown moved=none text=match' 'QASplit text=match'
# Another field's lines before the end leave the document's state unsure.
{ split_trace unproven '' remainder | grep -v '^0 0 saved$' } > $tmp/trace
check no-saved 'QASplit tail=unknown moved=none text=prefix' 'QASplit text=prefix saved16=3 expected16=7'
{ split_trace unproven '' remainder | sed 's/^0 0 end$/100 0 event activate field=2 activation=2 op=0 state=idle\/idle\
100 0 step idle field=2 state=idle\/idle\
0 0 end/' | awk '$1 == 100 { $2 = ++n } { print }' } > $tmp/trace
check other-field 'QASplit tail=unknown moved=none text=prefix' 'QASplit text=prefix saved16=3 expected16=7'
{ split_trace unproven '' remainder | grep -v "^0 0 end" } > $tmp/trace
check no-end 'QASplit tail=unknown moved=none text=prefix' 'QASplit text=prefix saved16=3 expected16=7'

# #258
{ wid=0; burst_trace 'key; fin' before } > $tmp/trace
check nested-before-permit 'QABurst nested=write-before-permit moved=none text=match' 'QABurst text=match'
{ wid=0; burst_trace 'key; fin' after } > $tmp/trace
check nested-in-insert 'QABurst nested=write-after-permit moved=none text=match' 'QABurst text=match'
{ wid=0; undo_trace 'key; fin' } > $tmp/trace
check nested-undo 'QAUndoBurst nested=undo moved=none text=match' 'QAUndoBurst text=match'
# IMK reports modifier keys and clicks too: a report inside the write without
# Titiq's key run after it is not known to be a key.
{ wid=0; burst_trace "line imk.handleEvent" after } > $tmp/trace
check report-without-key 'QABurst nested=unknown moved=none text=match' 'QABurst text=match'
{ wid=0; burst_trace "line imk.handleEvent; key; fin" after } > $tmp/trace
check report-with-key 'QABurst nested=write-after-permit moved=none text=match' 'QABurst text=match'
# Reports before each key in the normal flow change nothing.
{ wid=0; burst_trace | awk '$3 == "event" && $4 == "key" { print $1, 0, "imk.handleEvent" } { print }' |
  awk '$1 == 100 { $2 = ++n } { print }' } > $tmp/trace
check reports-before-keys 'QABurst nested=none moved=none text=match' 'QABurst text=match'
# The effect in question did not run: no insert, or the UNDO was not sent.
{ wid=0; doc QABurst; mark_run 2; burst begin; key; line "step write id=$(( ++wid )) action=commit part=single proof=x $st"
  line "event wrote id=$wid outcome=notAttempted $st"; fin; mark_run 1; burst end } > $tmp/trace
check write-not-attempted 'QABurst nested=unknown moved=none text=match' 'QABurst text=match'
{ wid=0; undo_trace | sed 's/preedit=2/preedit=0/; s/sent=true consumed=true commit=0 preedit=0 \(.*\)$/&/' |
  awk '/kind=undo/ { u = 1 } u && /event replied/ { sub(/sent=true/, "sent=false"); u = 0 } { print }' } > $tmp/trace
check undo-not-sent 'QAUndoBurst nested=unknown moved=none text=match' 'QAUndoBurst text=match'
{ wid=0; undo_trace '' cancel } > $tmp/trace
check cancelled-undo 'QAUndoBurst nested=unknown moved=none text=match' 'QAUndoBurst text=match'
# A key inside prepareUndo or a mark write is named as such.
{ doc QAUndoBurst; burst begin; key; line "step send id=1 kind=prepareUndo $st"; key; fin
  line "event replied id=1 sent=true $st"; fin; key; line "step write id=2 action=mark part=single proof=x $st"
  key; fin; line "event wrote id=2 outcome=confirmed $st"; fin; burst end } > $tmp/trace
check nested-elsewhere 'QAUndoBurst nested=prepare-undo+mark-write moved=unknown text=match' 'QAUndoBurst text=match'
# An insert of an earlier document, cut off, does not stand for this one's.
{ wid=0; doc QASplit; key; line "step write id=1 action=commit part=single proof=x $st"; line 'write.issued id=1'
  line 'host.insert end length=1 replacement={0, 1}'; doc QABurst; burst begin; key
  line "step write id=$(( ++wid )) action=commit part=single proof=x $st"; line "event wrote id=$wid outcome=notAttempted $st"
  fin; mark_run 1; burst end } > $tmp/trace
check insert-of-earlier-doc 'QASplit tail=unknown moved=unknown text=match
QABurst nested=unknown moved=unknown text=match' $'QASplit text=match\nQABurst text=match'
# Keys nested outside the burst are not the burst's.
{ wid=0; burst_trace; commit_run 'key; fin' before } > $tmp/trace
check nested-outside-burst 'QABurst nested=none moved=none text=match' 'QABurst text=match'
{ wid=0; burst_trace; commit_run 'line imk.handleEvent' after } > $tmp/trace
check report-outside-burst 'QABurst nested=none moved=none text=match' 'QABurst text=match'
# The keys of the one call did not all reach Titiq.
{ wid=0; doc QABurst; burst begin; commit_run; burst end; mark_run 1 } > $tmp/trace
check missing-key 'QABurst nested=unknown moved=none text=match' 'QABurst text=match'
{ wid=0; burst_trace } > $tmp/trace
check text-differs 'QABurst nested=unknown moved=none text=differ' 'QABurst text=differ'
# Runs of other kinds between the markers do not stand for the keys.
{ wid=0; doc QABurst; burst begin; commit_run; line "event cursor $st"; fin; line "event activate $st"; fin
  burst end } > $tmp/trace
check other-runs 'QABurst nested=unknown moved=unknown text=match' 'QABurst text=match'
# Keys without the commit's write between the markers.
{ wid=0; doc QABurst; commit_run; burst begin; mark_run 1; burst end } > $tmp/trace
check no-write-in-burst 'QABurst nested=unknown moved=none text=match' 'QABurst text=match'
{ wid=0; doc QABurst; commit_run; mark_run 1; mark_run 1 } > $tmp/trace
check no-burst-marks 'QABurst nested=unknown moved=none text=match' 'QABurst text=match'

# Broken shapes make every word unknown.
broken() {
  check "$1" 'QABurst nested=unknown moved=unknown text=match' 'QABurst text=match'
}
{ wid=0; burst_trace; key } > $tmp/trace; broken unfinished-run
{ wid=0; doc QABurst; key; line "step write id=1 action=commit part=single proof=x $st"
  line "event wrote id=2 outcome=confirmed $st"; fin } > $tmp/trace; broken wrong-id
{ wid=0; doc QABurst; key; key; fin; fin } > $tmp/trace; broken key-without-effect
{ wid=0; doc QABurst; line "event wrote id=1 outcome=confirmed $st" } > $tmp/trace; broken result-outside
{ wid=0; burst_trace; print -r -- "200 999 event key x" } > $tmp/trace; broken two-processes
{ wid=0; burst_trace; (( seq += 2 )); key; fin } > $tmp/trace; broken gap
{ wid=0; doc QABurst; burst end } > $tmp/trace; broken stray-burst-end
{ wid=0; burst_trace; line "event somethingNew $st" } > $tmp/trace; broken unknown-event

# #264
{ wid=0; doc QABurst; mark_run 2 '5, 2' } > $tmp/trace
check same-location 'QABurst nested=unknown moved=none text=match' 'QABurst text=match'
# One report alone compares no location.
{ wid=0; doc QABurst; key; line "step write id=1 action=mark part=single proof=x $st"
  line "host.setMark end length=2 selection={2, 0} replacement={$none, 0}"; line "event wrote id=1 outcome=confirmed $st"; fin
  key; line "step observe $st"; line 'host.mark end range={5, 2}'; line "event observed $st"; fin } > $tmp/trace
check location-never-compared 'QABurst nested=unknown moved=unknown text=match' 'QABurst text=match'
{ wid=0; doc QABurst; mark_run 2 '0, 1' } > $tmp/trace
check moved-length 'QABurst nested=unknown moved=reported text=match' 'QABurst text=match'
check moved-text-differs 'QABurst nested=unknown moved=unknown text=differ' 'QABurst text=differ'
{ wid=0; doc QABurst; mark_run 2; key; line "step observe $st"; line 'host.mark end range={3, 2}'
  line "event observed $st"; fin } > $tmp/trace
check moved-location 'QABurst nested=unknown moved=reported text=match' 'QABurst text=match'
{ wid=0; doc QABurst; mark_run 2 "$none, 0" } > $tmp/trace
check not-found 'QABurst nested=unknown moved=unknown text=match' 'QABurst text=match'
# A setMark that did not end leaves no length to compare.
{ wid=0; doc QABurst; mark_run 2; key; line "step write id=9 action=mark part=single proof=x $st"
  line 'host.setMark begin'; line "event wrote id=9 outcome=unconfirmed $st"; fin
  key; line "step observe $st"; line 'host.mark end range={0, 7}'; line "event observed $st"; fin } > $tmp/trace
check set-mark-failed 'QABurst nested=unknown moved=none text=match' 'QABurst text=match'

# Safari pages: the same kinds by name, and a page that put X before the
# composition. The page's words come after the lengths.
{ wid=0; split_trace confirmed | sed 's/^0 0 doc QASplit$/0 0 doc QAWSplitE/' } > $tmp/trace
check web-split 'QAWSplitE tail=written moved=none text=match' 'QAWSplitE text=match saved16=7 expected16=7 inserted=0 insertcomp=- ends=1'
{ wid=0; burst_trace | sed 's/^0 0 doc QABurst$/0 0 doc QAWBurstT/' } > $tmp/trace
check web-burst 'QAWBurstT nested=none moved=none text=match' 'QAWBurstT text=match'
# The mark reported one later after X, as the page would move it.
move() {
  wid=0; doc $1; mark_run 2
  [[ -z ${2-} ]] || { key; line "step observe $st"; line "host.mark end range={$2}"; line "event observed $st"; fin editing editing; }
}
{ move QAWMoveE '1, 2' } > $tmp/trace
check move-kept 'QAWMoveE moved=reported text=match' 'QAWMoveE text=match saved16=3 expected16=3 inserted=1 insertcomp=1 ends=1'
check move-replaced 'QAWMoveE moved=replaced text=marker-lost' 'QAWMoveE text=marker-lost saved16=2 expected16=3 inserted=1 insertcomp=1 ends=1'
# WebKit ended the composition after the page's tick: two ends.
check move-ended-late 'QAWMoveE moved=unknown text=marker-lost' 'QAWMoveE text=marker-lost saved16=2 expected16=3 inserted=1 insertcomp=1 ends=2'
# An empty mark is the composition ending, not a mark moved.
{ move QAWMoveE '0, 0' } > $tmp/trace
check empty-mark 'QAWMoveE moved=unknown text=match' 'QAWMoveE text=match saved16=3 expected16=3 inserted=1 insertcomp=1 ends=1'
{ move QAWMoveE '1, 2' } > $tmp/trace
check move-ended 'QAWMoveE moved=unknown text=marker-lost' 'QAWMoveE text=marker-lost saved16=2 expected16=3 inserted=1 insertcomp=0 ends=1'
check move-not-inserted 'QAWMoveE moved=unknown text=match' 'QAWMoveE text=match saved16=3 expected16=3 inserted=0 insertcomp=- ends=1'
{ move QAWMoveE } > $tmp/trace
check move-still 'QAWMoveE moved=unknown text=marker-lost' 'QAWMoveE text=marker-lost saved16=2 expected16=3 inserted=1 insertcomp=1 ends=1'
check move-none 'QAWMoveE moved=none text=match' 'QAWMoveE text=match saved16=3 expected16=3 inserted=1 insertcomp=1 ends=1'
{ move QAWMoveT '1, 2' } > $tmp/trace
check observe-moved 'QAWMoveT mark-moved=yes text=differ inserted=1 insertcomp=0 ends=2' 'QAWMoveT text=differ saved16=4 expected16=3 inserted=1 insertcomp=0 ends=2'
{ move QAWMoveT '0, 0' } > $tmp/trace
check observe-emptied 'QAWMoveT mark-moved=unknown text=match inserted=1 insertcomp=1 ends=1' 'QAWMoveT text=match saved16=3 expected16=3 inserted=1 insertcomp=1 ends=1'
{ move QAWMoveT; key } > $tmp/trace
check observe-broken 'QAWMoveT mark-moved=unknown text=match inserted=1 insertcomp=1 ends=1' 'QAWMoveT text=match saved16=3 expected16=3 inserted=1 insertcomp=1 ends=1'

# Only a length that changed at the same location is not a move by the page.
{ move QAWMoveE '0, 1' } > $tmp/trace
check length-only 'QAWMoveE moved=unknown text=marker-lost' 'QAWMoveE text=marker-lost saved16=2 expected16=3 inserted=1 insertcomp=1 ends=1'

# settle=<n>: whether the run of the n-th key has ended and none is open.
settle() { awk -v settle=$1 -f $awk_file /dev/null $tmp/trace; }
{ wid=0; burst_trace } > $tmp/trace
[[ $(settle 3) == settled && $(settle 9) == open ]] || { print -u2 "FAIL settle ended"; exit 1; }
{ wid=0; doc QABurst; mark_run 2; key; line "step write id=9 action=commit part=single proof=x $st" } > $tmp/trace
[[ $(settle 4) == open ]] || { print -u2 "FAIL settle open"; exit 1; }
{ wid=0; doc QABurst; mark_run 2; key; line "step observe $st"; key; fin; line "event observed $st" } > $tmp/trace
[[ $(settle 4) == open && $(settle 5) == open ]] || { print -u2 "FAIL settle nested"; exit 1; }
{ wid=0; doc QABurst; mark_run 2; key; fin; (( seq += 2 )); key; fin } > $tmp/trace
[[ $(settle 4) == broken ]] || { print -u2 "FAIL settle broken"; exit 1; }
# A timer's run open when the next document starts carries over: readable,
# settled once it ends, and the new document's words are unknown.
{ wid=0; doc QAWBurstT; mark_run 2; line "event correctionDue $st"; line "step observe $st"
  doc QAWBurstE; line "event observed $st"; fin editing editing; key; fin } > $tmp/trace
[[ $(settle 4) == settled ]] || { print -u2 "FAIL settle carried"; exit 1; }
check carried $'QAWBurstT nested=unknown moved=unknown text=match\nQAWBurstE nested=unknown moved=unknown text=match' $'QAWBurstT text=match\nQAWBurstE text=match'

# The guest's own send_key and keys_handled over pages, with Titiq faked:
# each key is a run in the trace. Every call must settle on its own keys.
cat > $tmp/send_key.zsh <<'EOF'
emulate -L zsh
setopt err_exit no_unset pipe_fail
guest=$1 trace=$2/trace.log app=Safari label=Q seq=0
cd ${guest:A:h:h}
: > $trace
stop_check() { print -r -- "STOP $*"; exit 4; }
ensure_source() { :; }
step() { :; }
eval "$(sed -n '/^typeset -A keycodes=($/,/^)$/p' $guest)"
eval "$(sed -n '/^send_key() {$/,/^}$/p' $guest)"
eval "$(sed -n '/^trace_keys() /p' $guest)"
eval "$(sed -n '/^keys_handled() {$/,/^}$/p' $guest)"
# Titiq answers each key with a run, a moment later.
editor() {
  local -a list=(${(s:,:)2})
  ( sleep 0.2; for k in $list; do
      seq=$(grep -c '^100 ' $trace || :)
      print -r -- "100 $(( seq + 1 )) event key field=1 state=editing/editing" >> $trace
      print -r -- "100 $(( seq + 2 )) step finish handled field=1 state=editing/editing" >> $trace
    done ) &
}
# After each call, every key sent so far has its run ended in the trace.
sent=0
for page in A B; do
  print -r -- "0 0 doc QAWSplit$page" >> $trace
  for op count in nihonn 6 space 1 ctrlN 1 returnA 2 return 1; do
    send_key $op
    (( sent += count ))
    [[ $(trace_keys) == $sent && $(grep '^100 ' $trace | tail -1) == *' step finish '* ]] ||
      { print -r -- "EARLY $op"; exit 5; }
  done
  wait
done
print "keys=$(trace_keys)"
EOF
mkdir -p $tmp/guest_keys
got=$(/bin/zsh -f $tmp/send_key.zsh ${awk_file:h}/guest/split_textedit.zsh $tmp/guest_keys 2>&1) || :
[[ $got == keys=22 ]] || { print -u2 -r -- "FAIL guest send_key: $got"; exit 1; }

# The guest's stop handling: a failure inside a function, which zsh 5.9 ends
# without the EXIT trap, still collects the trace and records the stop, once;
# a failure in a guarded command substitution does neither.
cat > $tmp/end.zsh <<'EOF'
emulate -L zsh
setopt err_exit no_unset pipe_fail
OUT=$1; phase=test; trace=$OUT/t.log; trace_ours=1; : > $trace
input_record() { print rec >> $OUT/rec; }
eval "$(sed -n '/^at_end() {$/,/^}$/p' ${2:h}/setup_flow.zsh)"
eval "$(sed -n '/^rescue_trace() {$/,/^}$/p;/^guest_end() {$/,/^trap .at_end \$?. ZERR$/p' $2)"
f() { x=$(/usr/bin/false) || :; /usr/bin/false; }
f
EOF
mkdir -p $tmp/end
/bin/zsh -f $tmp/end.zsh $tmp/end ${awk_file:h}/guest/split_textedit.zsh 2>/dev/null || :
[[ -f $tmp/end/trace.log && $(<$tmp/end/.safety-stop) == 'test rc=1' && $(<$tmp/end/rec) == rec ]] ||
  { print -u2 "FAIL guest stop handling"; exit 1; }

# #284: the mark and selection reported first after the move.
leave_trace() {  # mark range, selection range, or exception
  local name value
  doc QALeaveA
  key; fin editing editing
  print -r -- '0 0 leave moved'
  key
  line "step observe $st"
  for name value in mark "$1" selection "$2"; do
    line "host.$name begin"
    if [[ $value == exception ]]; then line "host.$name exception"
    elif [[ -n $value ]]; then line "host.$name end range={$value}"; fi
  done
  line "event observed $st"
  fin
  print -r -- '0 0 saved'
}
leave_case() {  # name, word, mark, selection
  leave_trace "$3" "$4" > $tmp/trace
  local got=$(print -r -- 'QALeaveA text=match saved16=5 expected16=5' > $tmp/text; awk -f $awk_file $tmp/text $tmp/trace)
  [[ $got == "QALeaveA leave=$2 "* ]] || { print -u2 -r -- "FAIL leave $1: $got"; exit 1; }
}
leave_case 'after the mark' stayed '1, 3' '5, 0'
leave_case 'before the mark' stayed '1, 3' '0, 0'
leave_case 'at its end' edge '1, 3' '4, 0'
leave_case 'at its start' edge '1, 3' '1, 0'
leave_case 'within it' inside '1, 3' '2, 0'
leave_case 'over its end' inside '1, 3' '3, 2'
leave_case 'no mark left' ended '4, 0' '5, 0'
leave_case 'no such range' unknown "$none, $none" '5, 0'
leave_case 'an exception' unknown exception '5, 0'
leave_case 'no selection' unknown '1, 3' ''

# The guest's text words, from its own text_word, in the C locale as over SSH.
cat > $tmp/text_word.zsh <<'EOF'
emulate -L zsh
setopt err_exit no_unset pipe_fail
OUT=$1 evidence=$1 label=Q page_words=
eval "$(sed -n '/^text_word() {$/,/^}$/p' $2)"
eval "$(grep '^len16() ' $2)"
trace_end() { :; }
for saved in 今日はいい天気 今日は 今日はいい天気いい天気 今日はいい天気x 明日はいい天気 \
             $'今日はいい天気\n' ''; do
  printf '%s' "$saved" > $evidence/Q.saved
  text_word 今日はいい天気
done
printf '%s' 日本 > $evidence/Q.saved
page_words='inserted=1 insertcomp=1 ends=1'
text_word X日本 日本
text_word X日本
EOF
mkdir $tmp/guest
LANG= LC_ALL=C /bin/zsh -f $tmp/text_word.zsh $tmp/guest ${0:A:h}/guest/split_textedit.zsh
[[ $(<$tmp/guest/text-words.txt) == $'Q text=match saved16=7 expected16=7\nQ text=prefix saved16=3 expected16=7\nQ text=doubled saved16=11 expected16=7\nQ text=longer saved16=8 expected16=7\nQ text=differ saved16=7 expected16=7\nQ text=longer saved16=8 expected16=7\nQ text=shorter saved16=0 expected16=7\nQ text=marker-lost saved16=2 expected16=3 inserted=1 insertcomp=1 ends=1\nQ text=shorter saved16=2 expected16=3 inserted=1 insertcomp=1 ends=1' ]] || {
  print -u2 -r -- "FAIL text words: $(<$tmp/guest/text-words.txt)"; exit 1; }
python3 -B "${0:A:h}/trace_nested_test.py"
print 'PASS trace words'
