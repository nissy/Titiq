# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #259, #260, #280, #238: where the candidate window is, and a press on it
# while the list is drawn again, replaced, or its field left. Look at the
# full screenshots.
(( ${+functions[observe]} )) || exit 2  # Only from split_textedit.zsh, in the VM.
full() { /usr/sbin/screencapture -x "$OUT/$1.png"; note "$1 windows=$(./vm_tool windows TitiqRenderer | tr '\n' ';')"; }
move_window() {
  /usr/bin/osascript -e "tell application \"System Events\" to tell process \"TextEdit\" to set position of front window to {$1, $2}"
}
open_doc QAWinWrap; trace_mark QAWinWrap
for i in {1..9}; do press kyouhaiitenki; done
press space; press space; look wrap; full wrap-full; press return
open_doc QAWinBottom; trace_mark QAWinBottom
for i in {1..16}; do press return; done
move_window 100 400
press hashi; press space; press space; look bottom; full bottom-full; press return
open_doc QAWinEmoji; trace_mark QAWinEmoji
print -rn -- '👨‍👩‍👧‍👦👍🏽' | LC_ALL=en_US.UTF-8 /usr/bin/pbcopy
press paste; press hashi; press space; press space; look emoji; full emoji-full; press return
# #238. The press is on the third row of the biggest window.
row() {
  ./vm_tool windows TitiqRenderer | sort -k4,4n | tail -1 | awk -v r=$1 '{print int($1 + $3 / 3), int($2 + 12 + 24 * (r - 1))}'
}
list_open() {
  open_doc "QAPress-$1"; trace_mark "QAPress-$1"
  press hashi; press space; press space; press space; look open; full "press-$1-open"
  at=(${=$(row 3)})
  note "$1 shown=$observed at=${at[*]}"
  (( ${#at} == 2 )) || stop_check no-list
}
done_press() { look "$1"; full "press-$1-after"; note "$1 text=$observed"; press return; look return; note "$1 return=$observed"; }
list_open plain; ./vm_tool down $at; ./vm_tool up $at; done_press plain
list_open redraw; ./vm_tool down $at; press space; ./vm_tool up $at; done_press redraw
list_open drag; ./vm_tool down $at; press space; to=(${=$(row 2)}); ./vm_tool drag $to; ./vm_tool up $to; done_press drag
list_open replaced; ./vm_tool down $at; press kai; ./vm_tool up $at; done_press replaced
list_open left; ./vm_tool down $at; /usr/bin/open -a Finder; editor finder; sleep 1; full press-left-away
./vm_tool up $at; /usr/bin/open -a TextEdit; editor ready; done_press left
list_open secure; ./vm_tool down $at; ./vm_tool hold 4 & holder=$!; sleep 1; full press-secure-held
./vm_tool up $at; wait $holder || :; sleep 1; done_press secure
