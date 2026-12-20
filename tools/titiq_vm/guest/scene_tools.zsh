# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #292, #295: what the input menu opens, whether it comes to the front, and
# the word register's initial text.
pick() {
  phase="tools-$1"
  /usr/bin/osascript - "$1" <<'AS'
on run argv
  tell application "System Events" to tell process "TextInputMenuAgent"
    set el to UI element 1 of (value of attribute "AXExtrasMenuBar")
    click el
    delay 0.8
    repeat with m in menu items of menu 1 of el
      try
        if name of m contains (item 1 of argv) then
          click m
          return "picked " & name of m
        end if
      end try
    end repeat
    key code 53
    return "missing"
  end tell
end run
AS
}
front() { /usr/bin/osascript -e 'tell application "System Events" to tell (first process whose frontmost is true) to return (name as text) & " / " & (count of windows) & " / " & (name of front window as text)' 2>&1 || :; }
open_doc QATools; trace_mark QATools
press nihonn; press space; press return; press selectAll; look selected; note "selected=$observed"
for item in 単語登録 単語登録 辞書ツール 設定 について; do
  got=$(pick $item) || got=failed
  sleep 5
  note "$item: $got; front=$(front)"
  n=${${item}[1,2]}; /usr/sbin/screencapture -x "$OUT/tools-$item-$SECONDS.png"
  /usr/bin/open -a TextEdit; sleep 1
done
editor ready; look after; note "after=$observed"
