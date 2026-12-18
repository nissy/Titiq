#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Model traces for trace_words.awk (#252, #258, #264). Each case is a trace
# written in the shape of src/mac/swift_input/Trace.swift, InputDriver.swift
# and HostCalls.mm, with the judgment it must give.
emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly awk_file=${0:A:h}/trace_words.awk
readonly tmp=$(mktemp -d -t trace_words)
trap 'rm -rf $tmp' EXIT
readonly none=9223372036854775807

# The payload vocabulary the checker reads must still be written by the
# product: a renamed trace word would otherwise turn every judgment unknown.
readonly src=${0:A:h:h:h}/src/mac/swift_input
for pattern in '"wrote id=' 'outcome=' '"send id=' 'kind=\(name)' '"replied id=' \
               'part=\(part)' '"write id='; do
  grep -qF -- "$pattern" $src/Trace.swift || { print -u2 -r -- "FAIL Trace.swift lacks $pattern"; exit 1; }
done
grep -qF 'TitiqTrace("event \(Trace.event(event.kind))' $src/InputDriver.swift
grep -qF 'TitiqTrace("step \(Trace.step(step))' $src/InputDriver.swift
for pattern in 'TRACE_END("mark", "range=%@"' 'TRACE_END("setMark", "length=%lu' 'TRACE_END("insert",' \
               '@"host." name " end "'; do
  grep -qF -- "$pattern" $src/HostCalls.mm || { print -u2 -r -- "FAIL HostCalls.mm lacks $pattern"; exit 1; }
done
grep -q 'case undo$' <(sed -n '/static func step/,/^    }/p' $src/Trace.swift) && {
  print -u2 'FAIL undo is named explicitly; check kind=undo'; exit 1; } || true
grep -qF 'case prepareUndo(UInt64), undo(UInt64)' $src/Contracts.swift

seq=0
line() { print -r -- "100 $(( ++seq )) $*"; }
doc() { print -r -- "0 0 doc $1"; }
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
split_trace() {  # $1: wrote outcome of the remainder, $2: extra mark length
  doc QASplit
  line 'event key field=1 activation=1 op=1 state=editing/editing'
  line 'host.setMark end length=7 selection={7, 0} replacement={0, 0}'
  line "host.mark end range={0, ${2:-7}}"
  line 'step write id=4 action=commit part=prefix proof=continuing field=1'
  line 'host.insert end length=3 replacement={0, 7}'
  line 'event wrote id=4 outcome=confirmed field=1'
  line 'step write id=5 action=mark part=remainder proof=continuing field=1'
  line 'host.setMark end length=4 selection={4, 0} replacement={3, 4}'
  line "event wrote id=5 outcome=$1 field=1"
  line "step idle field=1 activation=1 op=1 state=idle/${3:-idle}"
}
burst_trace() {  # $1: nested key inside the write
  doc QABurst
  line 'event key field=1 activation=1 op=2 state=editing/editing'
  line 'step write id=7 action=commit part=single proof=continuing field=1'
  [[ -z ${1-} ]] || line 'event key field=1 activation=1 op=2 state=editing/editing'
  line 'write.issued id=7'
  line 'host.insert end length=2 replacement={0, 2}'
  line 'event wrote id=7 outcome=confirmed field=1'
  line 'host.setMark end length=1 selection={1, 0} replacement={2, 0}'
  line 'host.mark end range={2, 1}'
}
undo_trace() {  # $1: nested key inside the undo request
  doc QAUndoBurst
  line 'event key field=1 activation=1 op=3 state=idle/idle'
  line 'step send id=9 kind=undo field=1'
  [[ -z ${1-} ]] || line 'event key field=1 activation=1 op=3 state=idle/idle'
  line 'event replied id=9 sent=true consumed=true commit=0 preedit=2'
  line 'step write id=10 action=mark part=single proof=anchored field=1'
  line 'host.setMark end length=2 selection={2, 0} replacement={0, 2}'
  line 'host.mark end range={0, 2}'
  line 'event wrote id=10 outcome=confirmed field=1'
}
texts=$'QASplit text=match\nQABurst text=match\nQAUndoBurst text=match'

{ split_trace confirmed; burst_trace; undo_trace } > $tmp/trace
check normal $'QASplit tail=written moved=none text=match\nQABurst nested=none moved=none text=match\nQAUndoBurst nested=none moved=none text=match' "$texts"

{ split_trace unconfirmed } > $tmp/trace
check waiting 'QASplit tail=waiting moved=none text=match' 'QASplit text=match'
check doubled 'QASplit tail=doubled moved=none text=doubled' 'QASplit text=doubled'
check longer-is-not-doubled 'QASplit tail=unknown moved=none text=longer' 'QASplit text=longer'
check lost 'QASplit tail=lost moved=none text=shorter' 'QASplit text=shorter'
check differ 'QASplit tail=unknown moved=none text=differ' 'QASplit text=differ'
check no-text 'QASplit tail=unknown moved=none text=unknown' ''

# A remainder still held at the end (holdRemainder) is waiting, not lost.
for held in remainder unlocated; do
  { split_trace unproven 7 $held } > $tmp/trace
  check "held $held" 'QASplit tail=waiting moved=none text=shorter' 'QASplit text=shorter'
done

{ split_trace confirmed 5 } > $tmp/trace
check moved-length 'QASplit tail=written moved=reported text=match' 'QASplit text=match'
check moved-but-text-differs 'QASplit tail=unknown moved=unknown text=differ' 'QASplit text=differ'

{ doc QASplit; line 'event key x'; line 'step write id=1 action=commit part=single proof=continuing' \
  ; line 'event wrote id=1 outcome=confirmed' } > $tmp/trace
check no-split 'QASplit tail=unknown moved=unknown text=match' 'QASplit text=match'

{ burst_trace yes } > $tmp/trace
check nested-write 'QABurst nested=write moved=none text=match' 'QABurst text=match'
{ doc QABurst; line 'event key x'; line 'step write id=7 action=commit part=single proof=continuing'; line 'write.issued id=7' } > $tmp/trace
check permit-without-wrote 'QABurst nested=none moved=unknown text=match' 'QABurst text=match'
{ doc QABurst; line 'event key x'; line 'step write id=7 action=commit part=single proof=continuing'
  line 'event key y'; line 'event wrote id=7 outcome=notAttempted' } > $tmp/trace
check write-interrupted-before-issue 'QABurst nested=write moved=unknown text=match' 'QABurst text=match'
# A key after the permit, or inside a mark write, is not the question.
{ doc QABurst; line 'event key x'; line 'step write id=7 action=commit part=single proof=continuing'
  line 'write.issued id=7'; line 'event key y'; line 'event wrote id=7 outcome=confirmed'
  line 'step write id=8 action=mark part=single proof=continuing'; line 'event key z'
  line 'event wrote id=8 outcome=confirmed' } > $tmp/trace
check key-after-permit 'QABurst nested=none moved=unknown text=match' 'QABurst text=match'
{ doc QABurst; line 'step write id=8 action=mark part=single proof=continuing'; line 'event key z'
  line 'event wrote id=8 outcome=confirmed' } > $tmp/trace
check no-commit 'QABurst nested=unknown moved=unknown text=match' 'QABurst text=match'

{ undo_trace yes } > $tmp/trace
check nested-undo 'QAUndoBurst nested=undo moved=none text=match' 'QAUndoBurst text=match'
{ doc QAUndoBurst; line 'event key x'; line 'step write id=1 action=commit part=single proof=continuing'
  line 'event wrote id=1 outcome=confirmed' } > $tmp/trace
check no-undo 'QAUndoBurst nested=unknown moved=unknown text=match' 'QAUndoBurst text=match'
# Without an UNDO request, a key inside a commit does not answer QAUndoBurst.
{ doc QAUndoBurst; line 'step write id=1 action=commit part=single proof=continuing'; line 'event key y'
  line 'event wrote id=1 outcome=confirmed' } > $tmp/trace
check no-undo-nested-commit 'QAUndoBurst nested=unknown moved=unknown text=match' 'QAUndoBurst text=match'

# The location moves between two answers without a write of ours.
{ doc QABurst; line 'step write id=1 action=commit part=single proof=continuing'; line 'event wrote id=1 outcome=confirmed'
  line 'host.setMark end length=2 selection={2, 0} replacement={0, 0}'
  line 'host.mark end range={3, 2}'; line 'host.mark end range={1, 2}' } > $tmp/trace
check moved-location 'QABurst nested=none moved=reported text=match' 'QABurst text=match'
# NSNotFound answers are not a move.
{ doc QABurst; line 'step write id=1 action=commit part=single proof=continuing'; line 'event wrote id=1 outcome=confirmed'
  line 'host.setMark end length=2 selection={2, 0} replacement={0, 0}'
  line "host.mark end range={$none, 0}"; line 'host.mark end range={3, 2}' } > $tmp/trace
check not-found 'QABurst nested=none moved=none text=match' 'QABurst text=match'

# Two processes, or sequence numbers going back, make every word unknown.
{ split_trace confirmed; print -r -- "200 99 event key x" } > $tmp/trace
check two-processes 'QASplit tail=unknown moved=unknown text=match' 'QASplit text=match'
{ doc QASplit; print -r -- '100 5 event key x'; print -r -- '100 4 event key y' } > $tmp/trace
check sequence-back 'QASplit tail=unknown moved=unknown text=match' 'QASplit text=match'
print 'PASS trace words'
