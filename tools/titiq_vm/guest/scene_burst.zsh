# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #258, #408: keys sent in one call from an empty field, and over a
# candidate list, whose reply holds a commit and a new character. Repeated,
# as an overtaking key needs a chance. The number and order of characters
# tell whether one was lost.
open_doc QABurstEmpty
trace_mark QABurstEmpty
want=''
for i in {1..10}; do
  send_key kaiReturnU; send_key return
  look "empty-$i"; note "empty-$i length=${#observed} text=$observed"
done
open_doc QABurstList
trace_mark QABurstList
for i in {1..10}; do
  send_key nihonn; send_key space; send_key space; send_key kai; send_key return
  look "list-$i"; note "list-$i length=${#observed} text=$observed"
done
