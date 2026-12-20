# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #292, #295: what the input menu opens, whether it comes to the front, and
# the word register's initial text.
(( ${+functions[observe]} )) || exit 2  # Only from split_textedit.zsh, in the VM.
front() { /usr/bin/osascript -e 'tell application "System Events" to tell (first process whose frontmost is true) to return (name as text) & " / " & (count of windows) & " / " & (name of front window as text)' 2>&1 || :; }
open_doc QATools; trace_mark QATools
press nihonn; press space; press return; press selectAll; look selected; note "selected=$observed"
for item in 単語登録 単語登録 辞書ツール 設定 について; do
  phase="tools-$item"; menu_pick $item
  sleep 5
  note "$item: front=$(front)"
  /usr/sbin/screencapture -x "$OUT/tools-$item-$SECONDS.png"
  /usr/bin/open -a TextEdit; sleep 1
done
editor ready; look after; note "after=$observed"
