# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #403, #411, #254-2: the menu bar, the selected source and the letters that
# Titiq types after each way of changing the mode, one line per step.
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
open_doc QAModes
trace_mark QAModes
press kana; state start; typed_a kana
press eisu; state eisu; press a; state eisu-a
press kana; state kana2; typed_a kana2
for burst in eisuA kanaA aEisuAKanaA eisuKana a eisuKanaEisuA; do
  press $burst; state "burst-$burst"; press return; state "burst-$burst-return"
done
press kana; state back
press nihonn; state marked; press eisu; state marked-eisu; typed_a marked-eisu
press kana; press nihonn; state marked2
# Eisu and a click in one call (#403).
phase=eisu-click
print -r -- "0 0 press eisu-click" >> "$trace"
/usr/bin/osascript -e 'tell application "System Events" to tell process "TextEdit"' \
  -e 'set a to value of attribute "AXFocusedUIElement"' -e 'set {px, py} to position of a' \
  -e 'set {sx, sy} to size of a' -e 'key code 102' -e 'click at {px + (sx div 2), py + (sy - 30)}' \
  -e 'end tell' > /dev/null
state eisu-click; typed_a eisu-click
# The input menu, without and with a mark.
note "menu-items $(menu_pick ひらがな)"; state menu-hiragana; typed_a menu-hiragana
press nihonn; state before-menu
note "menu-again $(menu_pick ひらがな)"; state menu-marked; press return; state menu-marked-return
# Each of Titiq's modes from the menu, with and without a mark, and the keys
# after it. A source selected through TIS is taken up only when the
# application is activated again, so it says nothing here.
for item in '英数 (Titiq)' カタカナ 半角カナ 全角英数; do
  open_doc "QAModes-${${item%% *}}"; trace_mark "$label"
  menu_pick $item > /dev/null; state menu; typed_a menu
  press eisu; state eisu; typed_a eisu
  press kana; state kana; typed_a kana
  press nihonn; state marked; menu_pick $item > /dev/null; state marked-menu; typed_a marked-menu
  menu_pick ひらがな > /dev/null; state back
done
