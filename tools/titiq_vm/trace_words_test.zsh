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
has Trace.swift '"wrote id=\(ordinal.rawValue) outcome=\(result)"'
has Trace.swift '"replied id=\(id.rawValue) sent='
has Trace.swift '"send id=\(request.id.rawValue) kind=\(name)"'
has Trace.swift '"write id=\(plan.ordinal.rawValue) action=\(label(plan.action)) part=\(part) proof='
has Trace.swift 'case .prefix(let origin): result = "prefix(\(origin.rawValue))"'
has Trace.swift 'case .confirmed: result = "confirmed"'
has Trace.swift 'default: return label(event)'
has Trace.swift 'case .finish(let result): return "finish \(result)"'
has Trace.swift 'case .idle: return "idle"'
has Trace.swift 'case .openEmptyWordRegister: return "openEmptyWordRegister"'
has InputDriver.swift 'TitiqTrace("event \(Trace.event(event.kind)) \(core.traceState)")'
has InputDriver.swift 'TitiqTrace("step \(Trace.step(step)) \(core.traceState)")'
has HostAdapter.swift 'TitiqTrace("write.issued id=\(plan.ordinal.rawValue)")'
has InputState.swift 'state=\(stage)/\(content)"'
has InputState.swift 'case .remainder(nil): content = "unlocated"'
has InputState.swift 'case .remainder(.some): content = "remainder"'
has HostCalls.mm 'TRACE_END("mark", "range=%@", NSStringFromRange(*outRange));'
has HostCalls.mm 'TRACE_END("setMark", "length=%lu'
has HostCalls.mm 'TRACE_BEGIN("setMark");'
has HostCalls.mm 'TRACE_BEGIN("insert");'
has Contracts.swift 'case prepareUndo(UInt64), undo(UInt64)'
has Contracts.swift 'enum WriteAction: Sendable {'
# Every case of Event.Kind is either an initial or a result kind in the awk.
# Event.Kind as one line, without the associated values in parentheses.
kind_text=$(sed -n '/^struct Event: Sendable {$/,/^    let uptimeNanoseconds/p' $src/Contracts.swift |
  sed 's|//.*||' | tr '\n' ' ')
while [[ $kind_text == *'('* ]]; do
  kind_text=$(print -r -- "$kind_text" | sed -E 's/\([^()]*\)//g')
done
kinds=(${(f)"$(print -r -- "$kind_text" | grep -oE '(case|,) +[a-zA-Z]+' | grep -oE '[a-zA-Z]+$' |
  grep -v '^case$')"})
listed=(${=${(f)"$(sed -n '/^BEGIN {$/,/^}$/p' $awk_file | grep -oE '"[a-zA-Z ]+"' | tr -d '"')"}})
for kind in $kinds; do
  (( ${listed[(Ie)$kind]} )) || { print -u2 -r -- "FAIL event kind $kind is not classified"; exit 1; }
done
(( ${#kinds} >= 20 )) || { print -u2 "FAIL could not read Event.Kind"; exit 1; }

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
  key
  line "step observe $st"
  line 'host.mark begin'; line "host.mark end range={${2:-0, $1}}"
  line "event observed $st"
  fin editing editing
}
split_trace() {  # $1 remainder outcome, $2 prefix outcome, $3 final content
  doc QASplit
  mark_run 7
  key
  line "step write id=$(( ++wid )) action=commit part=prefix proof=continuing $st"
  line "write.issued id=$wid"
  line "event wrote id=$wid outcome=${2:-prefix(selection)} $st"
  line "step write id=$(( ++wid )) action=mark part=remainder proof=continuing $st"
  line "event wrote id=$wid outcome=$1 $st"
  fin idle ${3:-idle}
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
texts=$'QASplit text=match\nQABurst text=match\nQAUndoBurst text=match'

{ split_trace confirmed; burst_trace; undo_trace } > $tmp/trace
check normal $'QASplit tail=written moved=none text=match\nQABurst nested=none moved=none text=match\nQAUndoBurst nested=none moved=none text=match' "$texts"

# #252
{ split_trace notAttempted } > $tmp/trace
check late 'QASplit tail=late moved=none text=match' 'QASplit text=match'
{ split_trace confirmed confirmed } > $tmp/trace
check prefix-confirmed 'QASplit tail=written moved=none text=match' 'QASplit text=match'
for held in remainder unlocated; do
  { split_trace unproven '' $held } > $tmp/trace
  check "held $held" 'QASplit tail=waiting moved=none text=prefix' 'QASplit text=prefix'
done
{ split_trace notAttempted } > $tmp/trace
check lost 'QASplit tail=lost moved=none text=prefix' 'QASplit text=prefix'
check shorter-is-not-lost 'QASplit tail=unknown moved=none text=shorter' 'QASplit text=shorter'
check doubled 'QASplit tail=doubled moved=none text=doubled' 'QASplit text=doubled'
check longer-is-not-doubled 'QASplit tail=unknown moved=none text=longer' 'QASplit text=longer'
check no-text 'QASplit tail=unknown moved=none text=unknown' ''
{ split_trace confirmed unconfirmed } > $tmp/trace
check prefix-unconfirmed 'QASplit tail=unknown moved=none text=match' 'QASplit text=match'
{ doc QASplit; line 'event key x'; line "step write id=1 action=commit part=prefix proof=continuing"
  line "event wrote id=1 outcome=confirmed"; line 'step finish handled' } > $tmp/trace
check no-state 'QASplit tail=unknown moved=unknown text=match' 'QASplit text=match'

# #258
{ wid=0; burst_trace 'key; fin' before } > $tmp/trace
check nested-before-permit 'QABurst nested=write-before-permit moved=none text=match' 'QABurst text=match'
{ wid=0; burst_trace 'key; fin' after } > $tmp/trace
check nested-in-insert 'QABurst nested=write-after-permit moved=none text=match' 'QABurst text=match'
{ wid=0; undo_trace 'key; fin' } > $tmp/trace
check nested-undo 'QAUndoBurst nested=undo moved=none text=match' 'QAUndoBurst text=match'
{ wid=0; undo_trace '' cancel } > $tmp/trace
check cancelled-undo 'QAUndoBurst nested=none moved=none text=match' 'QAUndoBurst text=match'
# A key inside prepareUndo or a mark write is named as such.
{ doc QAUndoBurst; burst begin; key; line "step send id=1 kind=prepareUndo $st"; key; fin
  line "event replied id=1 sent=true $st"; fin; key; line "step write id=2 action=mark part=single proof=x $st"
  key; fin; line "event wrote id=2 outcome=confirmed $st"; fin; burst end } > $tmp/trace
check nested-elsewhere 'QAUndoBurst nested=prepare-undo+mark-write moved=unknown text=match' 'QAUndoBurst text=match'
# The keys of the one call did not all reach Titiq.
{ wid=0; doc QABurst; burst begin; commit_run; burst end; mark_run 1 } > $tmp/trace
check missing-key 'QABurst nested=unknown moved=none text=match' 'QABurst text=match'
{ wid=0; burst_trace } > $tmp/trace
check text-differs 'QABurst nested=unknown moved=none text=differ' 'QABurst text=differ'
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
check location-only-once 'QABurst nested=unknown moved=none text=match' 'QABurst text=match'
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
print 'PASS trace words'
