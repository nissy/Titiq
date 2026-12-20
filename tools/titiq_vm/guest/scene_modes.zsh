# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #403, #411, #254-2: the menu bar, the selected source and the letters that
# Titiq types after each way of changing the mode, one line per step.
(( ${+functions[observe]} )) || exit 2  # Only from split_textedit.zsh, in the VM.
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
menu_pick ひらがな; note "menu-items $picked"; state menu-hiragana; typed_a menu-hiragana
press nihonn; state before-menu
menu_pick ひらがな; state menu-marked; press return; state menu-marked-return
# Each of Titiq's modes from the menu, with and without a mark, and the keys
# after it. A source selected through TIS is taken up only when the
# application is activated again, so it says nothing here.
for item in '英数 (Titiq)' カタカナ 半角カナ 全角英数; do
  open_doc "QAModes-${${item%% *}}"; trace_mark "$label"
  menu_pick $item; state menu; typed_a menu
  press eisu; state eisu; typed_a eisu
  press kana; state kana; typed_a kana
  press nihonn; state marked; menu_pick $item; state marked-menu; typed_a marked-menu
  menu_pick ひらがな; state back
done
