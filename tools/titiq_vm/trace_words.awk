# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Judges a group1 trace (split_textedit.zsh group1-on|off, group1web-on|off)
# with fixed words, one line per document (#252, #258, #264):
#   awk -f trace_words.awk text-words.txt trace.log
# With -v settle=<n>, it prints instead whether the trace has its n-th key
# and no run open at the end, so that key's run has ended, by the same
# reading ("settled"), or not yet ("open"), or the document's trace cannot be
# read so ("broken"): the guest waits for a key to be handled.
# text-words.txt holds "<document> text=match|doubled|prefix|marker-lost|
# longer|shorter|differ saved16=<n> expected16=<n>" from the guest: a word for
# the text it observed and the UTF-16 lengths of it and of the expected
# text, as the trace counts them; a Safari page adds what it saw:
# "inserted=0|1 insertcomp=0|1|- ends=<n>". Every word is unknown when the
# trace does not show enough.
#
# The trace is read as the runs of Executor.run, which can nest: a run
# starts with an event of an initial kind, alternates "step <effect>" and the
# event that is its result, and always ends with step finish, idle or
# openEmptyWordRegister. An event of an initial kind that arrives while a
# run waits for the result of its effect starts a nested run inside that
# effect. Lines are "<pid> <sequence> <payload>"; the guest adds
# "0 0 doc <document>" before each document, "0 0 burst begin|end" around
# keys that it sends in one call, "0 0 saved" once its text is observed (in
# TextEdit, saved to disk) and "0 0 end" after it.
# The state a document is left in is read from its own field's lines before
# that end: opening the next document deactivates it.

BEGIN {
  split("activate deactivate key modifier mode submit reedit click cursor registerWord " \
        "toolResult candidate correctionDue", v, " ")
  for (i in v) initial[v[i]] = 1
  split("observed recovered checked readSelection prepared settingsRefreshed externalDone " \
        "cancelledBeforeCall replied wrote presented candidatesPresented scheduled", v, " ")
  for (i in v) result[v[i]] = 1
  # What each document checks, in one place. split: a first half committed
  # alone (#252); burst: Return and a in one call; undo: Kana, Kana, h and a
  # in one call (#258); leave: the mark and selection the application
  # reports right after the caret was moved past a composition (#284);
  # move: a Safari page that puts X before the
  # composition (#264); observe: the same in a textarea, only observed.
  split("QASplit=split QABurst=burst QAUndoBurst=undo QAWSplitT=split QAWSplitE=split " \
        "QAWBurstT=burst QAWBurstE=burst QAWMoveE=move QAWMoveT=observe " \
        "QALeaveA=leave QALeaveC=leave QALeaveD=leave QAWLeaveAT=leave QAWLeaveAE=leave " \
        "QAWLeaveCT=leave QAWLeaveCE=leave QAWLeaveDT=leave QAWLeaveDE=leave", v, " ")
  for (i in v) { split(v[i], kv, "="); kind[kv[1]] = kv[2] }
  burst_keys["burst"] = 2; burst_keys["undo"] = 4
  pid = ""; last_seq = -1
}
# The runs belong to Titiq, not to a document: a run still open when the
# guest starts the next document carries over, and that document's words are
# then unknown, without making its trace unreadable.
function reset_doc() {
  broken = 0; top_runs = 0; carried = depth > 0
  nested = ""
  burst = 0; burst_seen = 0; burst_keys_seen = 0; burst_done = 0
  prefix_ok = 0; prefix_len = -1; remainder_len = -1; remainder_outcome = ""
  content = ""; field = ""; ended = 0; saved = 0; saved_content = ""; doc_unsure = 0
  pending_key = 0; key_unsure = 0; remainder_plans = 0; remainder_writes = 0
  leave_armed = 0; leave_mark = ""; leave_sel = ""; leave_failed = 0
  set_len = -1; set_run = -1; checked_run = -1; mark_loc = -1; compared = 0; moved = 0; relocated = 0; emptied = 0
}
function add_nested(word) {
  if (index("+" nested "+", "+" word "+") == 0) nested = nested == "" ? word : nested "+" word
}
function nested_in(d) {
  if (waiting[d] == "write") add_nested(permitted[d] ? "write-after-permit" : "write-before-permit")
  else add_nested(waiting[d])
}
# stayed: a mark and a caret strictly outside it; edge: the caret at its end
# or start; ended: no mark; inside: the caret
# did not leave the mark; unknown: not reported (protected, an exception or
# no read before the next key).
# The mark is read as TitiqSplitReport does (split_mark.h): empty is ended,
# NSNotFound for both is hidden, and hidden or an unreadable selection is
# unknown. Only the reports before the next key's first write count.
function leave_state(   m, c, nf) {
  nf = "9223372036854775807"
  if (broken || leave_failed || leave_mark == "") return "unknown"
  split(leave_mark, m, ",")
  if (m[2] == nf) return "unknown"
  if (m[2] + 0 == 0) return "ended"
  if (m[1] == nf || leave_sel == "") return "unknown"
  split(leave_sel, c, ",")
  if (c[1] == nf || c[2] == nf) return "unknown"
  # At the mark's end (or start) the edit may go on (EditProof.continuing):
  # only a caret strictly outside it tests #284.
  if (c[1] + 0 > m[1] + m[2] || c[1] + c[2] < m[1] + 0) return "stayed"
  if (c[2] + 0 == 0 && (c[1] + 0 == m[1] + m[2] || c[1] + 0 == m[1] + 0)) return "edge"
  return "inside"
}
function finish_doc(   text, tail, nest, move, held, seen) {
  if (doc == "" || settle != "") return
  text = (doc in texts) ? texts[doc] : "unknown"
  if (broken || depth != 0 || carried) { tail = nest = move = "unknown" }
  else {
    # #252, from the first half's write, the second half's and the state the
    # edit is left in (InputState.traceState: remainder or unlocated while
    # it holds the second half).
    # A plan for the second half that was not attempted (Outcome.attempted)
    # can repeat while the edit holds it; only an attempted write counts.
    # lost and doubled need the lengths to agree with the halves: the saved
    # text is the first half alone, or the whole followed by the second
    # half again.
    held = content == "remainder" || content == "unlocated"
    if (!prefix_ok || content == "" || !ended || !saved || doc_unsure || remainder_plans == 0 ||
        remainder_writes > 1)
      tail = "unknown"
    else if (held) tail = remainder_writes == 0 ? "waiting" : "unknown"
    else if (text == "match" && remainder_outcome == "confirmed") tail = "written"
    else if (text == "match" && remainder_writes == 0) tail = "late"
    else if (text == "doubled" && remainder_len > 0 && saved16[doc] == expected16[doc] + remainder_len)
      tail = "doubled"
    else if (text == "prefix" && prefix_len > 0 && saved16[doc] == prefix_len) tail = "lost"
    else tail = "unknown"
    # #258: what each nested key between the burst markers arrived inside.
    # none needs every key of the one call to have started a run, the effect
    # in question to have run between the markers (a commit's write that
    # reached insertText for a burst, an UNDO request that was sent for an
    # undo), and the text to match.
    if (key_unsure || pending_key) nest = "unknown"
    else if (nested != "") nest = nested
    else if ((kind[doc] in burst_keys) && burst_seen && !burst && burst_keys_seen >= burst_keys[kind[doc]] &&
             burst_done && text == "match") nest = "none"
    else nest = "unknown"
    # #264: a mark the application reports in a later run than our setMark.
    # none needs at least one location compared with an earlier report.
    if (moved) move = text == "match" ? "reported" : "unknown"
    else if (compared == 0 || emptied) move = "unknown"
    else move = "none"
    # A page that put X before the composition: replaced when X is gone,
    # the composition went on after X until the last Return (one end only;
    # WebKit may end it later, after the page's next tick) and the
    # application reported the mark at another location (not only another
    # length); otherwise X stayed and the mark is judged as above.
    if (kind[doc] == "move" && text == "marker-lost")
      move = page[doc, "inserted"] == "1" && page[doc, "insertcomp"] == "1" && page[doc, "ends"] == "1" &&
        relocated ? "replaced" : "unknown"
    else if (kind[doc] == "move" && page[doc, "inserted"] != "1") move = "unknown"
    seen = moved ? "yes" : !compared || emptied ? "unknown" : "no"
  }
  if (broken || depth != 0 || carried) seen = "unknown"
  if (kind[doc] == "split") print doc " tail=" tail " moved=" move " text=" text
  else if (kind[doc] == "move") print doc " moved=" move " text=" text
  else if (kind[doc] == "leave") print doc " leave=" leave_state() " mark=" \
    (leave_mark == "" ? "-" : leave_mark) " sel=" (leave_sel == "" ? "-" : leave_sel) " text=" text
  else if (kind[doc] == "observe")
    print doc " mark-moved=" seen " text=" text " inserted=" page[doc, "inserted"] \
      " insertcomp=" page[doc, "insertcomp"] " ends=" page[doc, "ends"]
  else print doc " nested=" nest " moved=" move " text=" text
}
FILENAME == ARGV[1] {
  if ($2 ~ /^text=(match|doubled|prefix|marker-lost|longer|shorter|differ)$/) {
    texts[$1] = substr($2, 6)
    if ($3 ~ /^saved16=[0-9]+$/) saved16[$1] = substr($3, 9) + 0
    if ($4 ~ /^expected16=[0-9]+$/) expected16[$1] = substr($4, 12) + 0
    for (i = 5; i <= NF; i++)
      if ($i ~ /^(inserted|insertcomp|ends)=[0-9-]+$/) { split($i, kv, "="); page[$1, kv[1]] = kv[2] }
  }
  next
}
$1 == 0 && $2 == 0 && $3 == "doc" { finish_doc(); doc = $4; reset_doc(); next }
doc == "" { next }
# The state when the document was saved; a change before the end, as a later
# run writing the second half would make, leaves it unsure.
$1 == 0 && $2 == 0 && $3 == "saved" { if (saved) broken = 1; saved = 1; saved_content = content; next }
$1 == 0 && $2 == 0 && $3 == "end" {
  if (ended) broken = 1
  if (content != saved_content) doc_unsure = 1
  ended = 1; next
}
# #284: the guest moved the caret; the next reports of the mark and the
# selection tell whether the composition stayed and the caret left it.
$1 == 0 && $2 == 0 && $3 == "leave" { leave_armed = 1; next }
$1 == 0 && $2 == 0 && $3 == "burst" {
  if ($4 == "begin" && !burst_seen) { burst = 1; burst_seen = 1 }
  else if ($4 == "end" && burst) burst = 0
  else broken = 1
  next
}
{
  # One process, and no line missing between two of its lines.
  if ($1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/) { broken = 1; next }
  if (pid == "") pid = $1
  if ($1 != pid || (last_seq >= 0 && $2 + 0 != last_seq + 1)) broken = 1
  last_seq = $2 + 0
  # IMK also reports modifier keys and clicks: a report inside an effect is a
  # key only when Titiq's key run follows at once.
  if (pending_key && !($3 == "event" && $4 == "key")) key_unsure = 1
  if (!($3 == "imk.handleEvent")) pending_key = 0
  # The document's field is that of its first key; its state, from its own
  # lines before the end.
  if (!ended && ($3 == "event" || $3 == "step")) {
    f = ""; c = ""
    for (i = 4; i <= NF; i++) {
      if ($i ~ /^field=/) f = $i
      if ($i ~ /^state=/) { c = $i; sub(/^state=[^\/]*\//, "", c) }
    }
    if (field == "" && $3 == "event" && $4 == "key") field = f
    if (field != "" && f != "" && f != field) doc_unsure = 1
    if (field != "" && f == field && c != "") content = c
  }
}
$3 == "imk.handleEvent" {
  # A key that reaches IMK inside an effect, even one that Titiq then leaves
  # to the application.
  if (depth > 0 && !(depth in waiting)) { broken = 1; next }
  if (depth > 0 && burst) pending_key = 1
  next
}
$3 == "event" && ($4 in initial) {
  if (depth > 0 && !(depth in waiting)) { broken = 1; next }
  if ($4 == "key" && ++keys_total == settle + 0) settle_seen = 1
  if (depth == 0) top_runs++
  else if ($4 == "key" && burst) nested_in(depth)
  if (burst && $4 == "key") burst_keys_seen++
  depth++
  next
}
$3 == "event" && ($4 in result) {
  if (depth == 0 || !(depth in waiting)) { broken = 1; next }
  id = $5; sub(/^id=/, "", id)
  if (($4 == "wrote" || $4 == "replied") && id != wait_id[depth]) { broken = 1; next }
  if ($4 == "wrote" && wait_part[depth] == "prefix" &&
      ($6 == "outcome=confirmed" || $6 ~ /^outcome=prefix\(/)) prefix_ok = 1
  # The effect in question ran: the commit reached insertText, the UNDO was
  # sent.
  if (burst && kind[doc] == "burst" && $4 == "wrote" && waiting[depth] == "write" && inserted[depth])
    burst_done = 1
  if (burst && kind[doc] == "undo" && $4 == "replied" && waiting[depth] == "undo" &&
      $6 == "sent=true") burst_done = 1
  if ($4 == "wrote" && wait_part[depth] == "remainder" && !saved) {
    remainder_plans++
    o = $6; sub(/^outcome=/, "", o)
    if (o != "notAttempted" && o != "occupied" && o != "unproven" && o != "protectionChanged") {
      remainder_writes++
      remainder_outcome = o
    }
  }
  delete waiting[depth]; delete wait_id[depth]; delete permitted[depth]; delete wait_part[depth]
  delete inserted[depth]
  next
}
$3 == "event" { broken = 1; next }
$3 == "step" && ($4 == "finish" || $4 == "idle" || $4 == "openEmptyWordRegister") {
  if (depth == 0 || (depth in waiting)) { broken = 1; next }
  depth--
  next
}
$3 == "step" {
  if (depth == 0 || (depth in waiting)) { broken = 1; next }
  id = $5; sub(/^id=/, "", id); wait_id[depth] = id
  if ($4 == "write") {
    waiting[depth] = $6 == "action=commit" ? "write" : "mark-write"
    p = $0; sub(/.* part=/, "", p); sub(/ .*/, "", p); wait_part[depth] = p
  } else if ($4 == "send" && $6 == "kind=undo") waiting[depth] = "undo"
  else if ($4 == "send" && $6 == "kind=prepareUndo") waiting[depth] = "prepare-undo"
  else waiting[depth] = "other"
  next
}
$3 == "write.issued" {
  id = $4; sub(/^id=/, "", id)
  if (depth > 0 && waiting[depth] == "write" && wait_id[depth] == id) permitted[depth] = 1
  next
}
$3 == "host.setMark" && $4 == "begin" { set_len = -1; next }
$3 == "host.setMark" && $4 == "end" {
  l = $5; sub(/^length=/, "", l); set_len = l + 0; set_run = top_runs
  if (depth > 0 && wait_part[depth] == "remainder") remainder_len = set_len
  next
}
# A commit ends the mark; the next one starts a new location.
$3 == "host.insert" && $4 == "begin" { set_len = -1; mark_loc = -1; next }
$3 == "host.insert" && $4 == "end" {
  l = $5; sub(/^length=/, "", l)
  if (depth > 0 && wait_part[depth] == "prefix") prefix_len = l + 0
  if (depth > 0 && waiting[depth] == "write" && permitted[depth]) inserted[depth] = 1
  next
}
leave_armed && ($3 == "write.issued" || $3 == "host.insert" || $3 == "host.setMark") { leave_armed = 0 }
leave_armed && ($3 == "host.mark" || $3 == "host.selection") && $4 == "exception" { leave_failed = 1 }
leave_armed && $3 == "host.mark" && $4 == "end" && leave_mark == "" {
  r = $0; sub(/.*range=\{/, "", r); sub(/\}.*/, "", r); gsub(/ /, "", r); leave_mark = r
}
leave_armed && $3 == "host.selection" && $4 == "end" && leave_sel == "" {
  r = $0; sub(/.*range=\{/, "", r); sub(/\}.*/, "", r); gsub(/ /, "", r); leave_sel = r
}
$3 == "host.mark" && $4 == "end" {
  # Within the run of our own setMark, IMK can still report the mark before
  # it (HostAdapter.swift). Compare only the first answer of a later run.
  if (set_len < 0 || top_runs == set_run || top_runs == checked_run) next
  checked_run = top_runs
  r = $0; sub(/.*range=\{/, "", r); sub(/\}.*/, "", r); split(r, a, ", ")
  # An empty mark while ours is set: the application ended the composition
  # itself. Not a move, and no ground for none either.
  if (a[1] == "9223372036854775807") next
  if (a[2] + 0 == 0) { emptied = 1; next }
  if (mark_loc >= 0) compared++
  if (a[2] + 0 != set_len || (mark_loc >= 0 && a[1] + 0 != mark_loc)) moved = 1
  if (mark_loc >= 0 && a[1] + 0 != mark_loc) relocated = 1
  mark_loc = a[1] + 0
  next
}
END {
  if (settle != "") {
    print (broken ? "broken" : (settle_seen && depth == 0) ? "settled" : "open")
    exit
  }
  finish_doc()
}
