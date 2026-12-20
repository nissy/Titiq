# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #403, #411: Eisu and Kana in one call with other keys, with Titiq's own
# Roman mode as the last Roman source used, which macOS then goes to.
menu_text() {
  /usr/bin/osascript -e 'tell application "System Events" to tell process "TextInputMenuAgent" to return description of UI element 1 of (value of attribute "AXExtrasMenuBar")' 2>/dev/null || print unknown
}
state() { look "$1"; note "$1 tis=${input_source##*.} menu=$(menu_text) text=$observed"; }
menu_pick() {
  phase="menu-$1"
  print -r -- "0 0 press menu" >> "$trace"
  /usr/bin/osascript - "$1" <<'AS'
on run argv
  set AppleScript's text item delimiters to "|"
  tell application "System Events" to tell process "TextInputMenuAgent"
    set el to UI element 1 of (value of attribute "AXExtrasMenuBar")
    click el
    delay 0.6
    set found to {}
    set target to missing value
    repeat with m in menu items of menu 1 of el
      try
        set n to name of m
        set end of found to n
        if target is missing value and n contains (item 1 of argv) then set target to contents of m
      end try
    end repeat
    if target is missing value then
      key code 53
      return "missing:" & (found as text)
    end if
    click target
    return found as text
  end tell
end run
AS
}
typed_a() { press a; state "$1-a"; press return; state "$1-return"; }
open_doc QAModesRoman; trace_mark QAModesRoman
menu_pick '英数 (Titiq)' > /dev/null; state menu
press kana; state kana
for i in 1 2 3; do
  for burst in eisuA kanaA aEisuAKanaA eisuKanaEisuA; do
    press $burst; state "$i-$burst"; press return; state "$i-$burst-return"
  done
  press kana; state "$i-back"
done
press nihonn; state marked; press eisu; state marked-eisu; typed_a marked-eisu
press kana; state end
