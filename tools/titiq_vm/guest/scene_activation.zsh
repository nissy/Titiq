# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #221: Hiragana is selected after a fresh install, yet the first keys give
# Latin letters. Runs right after the proof and judges nothing: scene.txt
# says what the first keys gave and, if they were Latin, which step brought
# Japanese back. trace.log starts before the installation; system-log.txt
# holds what macOS logged about input sources meanwhile.
(( ${+functions[observe]} )) || exit 2  # Only from split_textedit.zsh, in the VM.
# Kana and nihonn into a new document, as the proof does, after the step $2.
retype() {
  open_doc "QAProof-$1"; trace_mark "$1"
  [[ -z ${2-} ]] || $2
  editor keys "${keycodes[kana]}"; editor keys "${keycodes[nihonn]}"
  observe typed
  note "$1=$(setup_input_kind "$observed" "$proof")"
  [[ $observed == *[^[:ascii:]]* ]]
}
refocus() { /usr/bin/open -a Finder; editor finder; sleep 1; /usr/bin/open -a TextEdit; editor ready; }
# The way a user selects it.
from_menu() { menu_pick ひらがな; editor ready; }
relaunch() {
  pkill -x TextEdit || :
  local i; for i in {1..50}; do pgrep -x TextEdit > /dev/null || break; sleep 0.1; done
  /usr/bin/open -a TextEdit "$doc"; editor ready
}
note "first=$(setup_input_kind "$observed" "$proof")"
/usr/sbin/screencapture -x "$OUT/screen.png"
if [[ $observed != *[^[:ascii:]]* ]]; then
  for how in window refocus from_menu relaunch; do
    if retype "$how" "${how#window}"; then note "back=$how"; break; fi
  done
fi
# Names of processes and input sources in a throwaway VM; no typed text.
/usr/bin/log show --last 4m --info --debug --style compact --predicate \
  'process IN {"TextEdit","Titiq","TextInputMenuAgent","TextInputSwitcher","imklaunchagent","System Settings"} AND (subsystem CONTAINS[c] "inputmethod" OR subsystem CONTAINS[c] "HIToolbox" OR subsystem CONTAINS[c] "TextInput" OR sender CONTAINS[c] "InputMethodKit" OR sender CONTAINS[c] "HIToolbox")' \
  > "$OUT/system-log.txt" 2>&1 || note "log=failed"
