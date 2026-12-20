# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #258, #408: か, Return and う in one call without a mark before them, and
# keys over a candidate list, whose reply holds a commit and a new character.
# Repeated in one document, as an overtaking key needs a chance. The number and order of characters
# tell whether one was lost.
(( ${+functions[observe]} )) || exit 2  # Only from split_textedit.zsh, in the VM.
open_doc QABurstEmpty
trace_mark QABurstEmpty
for i in {1..10}; do
  send_key kaiReturnU; send_key return
  look "empty-$i"; note "empty-$i length16=$(print -rn -- "$observed" | len16) text=$observed"
done
open_doc QABurstList
trace_mark QABurstList
for i in {1..10}; do
  send_key nihonn; send_key space; send_key space; send_key kai; send_key return
  look "list-$i"; note "list-$i length16=$(print -rn -- "$observed" | len16) text=$observed"
done
