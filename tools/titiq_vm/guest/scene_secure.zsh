# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #285: typing while a background process holds secure input, and in password
# fields (native and Safari). The trace stops meanwhile: no line there is no
# evidence.
(( ${+functions[observe]} )) || exit 2  # Only from split_textedit.zsh, in the VM.
full_shot() { /usr/sbin/screencapture -x "$OUT/$1.png" || :; }
type_list() {
  local k
  for k in nihonn space space return a return; do
    press $k; look "$1-$k"
    note "$1 $k text=$observed tis=${input_source##*.} renderer=$(./vm_tool windows TitiqRenderer | wc -l | tr -d ' ')"
    full_shot "$1-$k-full"
  done
}
open_doc QASecure
trace_mark QASecure
type_list before
./vm_tool hold 60 & holder=$!
sleep 1
note "holder running=$(kill -0 $holder 2>/dev/null && print 1 || print 0)"
type_list held
note "holder still=$(kill -0 $holder 2>/dev/null && print 1 || print 0)"
wait $holder || :
sleep 1
type_list after
# Protection that starts and ends with a mark in the field.
press nihonn; look mid; note "mid text=$observed"
./vm_tool hold 8 & holder=$!
sleep 1
press a; look mid-held; note "mid holder=$(kill -0 $holder 2>/dev/null && print 1 || print 0)"; note "mid-held text=$observed"
wait $holder || :
sleep 1
press i; look mid-after; note "mid-after text=$observed"
press return; look mid-return; note "mid-return text=$observed"
raw_keys() { /usr/bin/osascript -e "tell application \"System Events\" to key code {$1}"; sleep 1; }
phase=native-field
./vm_tool field > /dev/null 2>&1 & native=$!
sleep 3
note "native-password tis=$(./tis_tool current)"
raw_keys 45,34,4,31,45; full_shot native-password
raw_keys 48; note "native-plain tis=$(./tis_tool current)"
raw_keys 45,34,4,31,45,45; full_shot native-plain
raw_keys 36; full_shot native-plain-return
kill $native 2>/dev/null || :
wait $native 2>/dev/null || :
phase=web-field
cat > "$root/QASecureWeb.html" <<'HTML'
<!doctype html><meta charset="utf-8"><title>QASecureWeb</title>
<input id="p" type="password" autocomplete="off" style="font-size:24px"><br><input id="t" style="font-size:24px">
<script>p.focus()</script>
HTML
/usr/bin/open -a Safari "$root/QASecureWeb.html"
sleep 6
note "web-password tis=$(./tis_tool current)"
raw_keys 45,34,4,31,45; full_shot web-password
raw_keys 48; note "web-plain tis=$(./tis_tool current)"
raw_keys 45,34,4,31,45,45; full_shot web-plain
raw_keys 36; full_shot web-plain-return
