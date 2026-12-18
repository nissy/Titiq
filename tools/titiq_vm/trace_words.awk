# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Judges a group1 trace (split_textedit.zsh group1-on|group1-off) with fixed
# words, one line per document (#252, #258, #264):
#   awk -f trace_words.awk text-words.txt trace.log
# text-words.txt holds "<document> text=match|longer|shorter|differ" from the
# guest. Each judgment is unknown when the trace does not show enough.
#
# Trace lines are "<pid> <sequence> <payload>". The guest adds
# "0 0 doc <document>" before each document. Payloads come from
# src/mac/swift_input/Trace.swift, InputDriver.swift and HostCalls.mm.

function reset_doc() {
  pids = ""; npids = 0; bad_seq = 0; last_seq = -1
  delete part; delete outcome; delete open_write
  prefix_seen = 0; remainder_seen = 0; remainder_written = 0
  writes = 0; writes_closed = 0; nested_write = 0
  undo_seen = 0; undo_closed = 0; nested_undo = 0; undo_open = ""
  set_len = -1; mark_loc = -1; marks = 0; moved = 0
}
function open_writes(   id) {
  for (id in open_write) if (open_write[id]) return 1
  return 0
}
function finish_doc(   tail, nested, move, text) {
  if (doc == "") return
  text = (doc in texts) ? texts[doc] : "unknown"
  if (npids != 1 || bad_seq) {
    tail = nested = move = "unknown"
  } else {
    # #252: the second half of a split commit.
    if (!prefix_seen || !remainder_seen) tail = "unknown"
    else if (text == "match") tail = remainder_written ? "written" : "waiting"
    else if (text == "longer") tail = "doubled"
    else if (text == "shorter") tail = "lost"
    else tail = "unknown"
    # #258: a key inside a write (step write .. event wrote) or an UNDO
    # request (step send kind=undo .. event replied).
    if (nested_undo) nested = "undo"
    else if (nested_write) nested = "write"
    else if (writes == 0 || writes_closed < writes) nested = "unknown"
    else if (doc == "QAUndoBurst" && (!undo_seen || !undo_closed)) nested = "unknown"
    else nested = "none"
    # #264: the application changed the mark after our own setMark. Only a
    # report is visible here; TextEdit has no deliberate move to compare a
    # replacement with.
    if (marks == 0) move = "unknown"
    else if (moved) move = (text == "match") ? "reported" : "unknown"
    else move = "none"
  }
  if (doc == "QASplit") print doc " tail=" tail " moved=" move " text=" text
  else print doc " nested=" nested " moved=" move " text=" text
}
FNR == NR {
  if (NF == 2 && $2 ~ /^text=(match|longer|shorter|differ)$/) texts[$1] = substr($2, 6)
  next
}
$1 == 0 && $2 == 0 && $3 == "doc" {
  finish_doc(); doc = $4; reset_doc(); next
}
doc == "" { next }
{
  if ($1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/) { bad_seq = 1; next }
  if (index(" " pids " ", " " $1 " ") == 0) { pids = pids " " $1; npids++ }
  if ($2 + 0 <= last_seq) bad_seq = 1
  last_seq = $2 + 0
}
$3 == "event" && $4 == "key" {
  if (open_writes()) nested_write = 1
  if (undo_open != "") nested_undo = 1
  next
}
$3 == "step" && $4 == "write" {
  id = $5; sub(/^id=/, "", id)
  writes++; open_write[id] = 1
  p = $0; sub(/.* part=/, "", p); sub(/ .*/, "", p); part[id] = p
  if (p == "prefix") prefix_seen = 1
  if (p == "remainder") remainder_seen = 1
  next
}
$3 == "event" && $4 == "wrote" {
  id = $5; sub(/^id=/, "", id)
  o = $6; sub(/^outcome=/, "", o)
  if (open_write[id]) { open_write[id] = 0; writes_closed++ }
  if (part[id] == "remainder" && o == "confirmed") remainder_written = 1
  next
}
$3 == "step" && $4 == "send" && $6 == "kind=undo" {
  id = $5; sub(/^id=/, "", id)
  undo_seen = 1; undo_open = id
  next
}
$3 == "event" && $4 == "replied" {
  id = $5; sub(/^id=/, "", id)
  if (undo_open != "" && id == undo_open) { undo_open = ""; undo_closed = 1 }
  next
}
$3 == "host.setMark" && $4 == "end" {
  l = $5; sub(/^length=/, "", l)
  set_len = l + 0; mark_loc = -1
  next
}
$3 == "host.insert" && $4 == "end" { set_len = -1; mark_loc = -1; next }
$3 == "host.mark" && $4 == "end" {
  # range={location, length}
  r = $0; sub(/.*range=\{/, "", r); sub(/\}.*/, "", r)
  split(r, v, ", ")
  if (v[1] == "9223372036854775807" || set_len < 0) next
  marks++
  if (v[2] + 0 != set_len) moved = 1
  if (mark_loc >= 0 && v[1] + 0 != mark_loc) moved = 1
  mark_loc = v[1] + 0
  next
}
END { finish_doc() }
