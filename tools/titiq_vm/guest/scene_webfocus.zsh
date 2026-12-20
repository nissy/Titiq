# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #306, #346: a Safari page that moves the focus, blurs, removes or replaces
# the field during a composition. The title reports the synthetic text.
(( ${+functions[observe]} )) || exit 2  # Only from split_textedit.zsh, in the VM.
app=Safari
for how in move blur remove value; do
  cat > "$root/QAFocus-$how.html" <<HTML
<!doctype html><meta charset="utf-8"><title>QAFocus-$how</title>
<textarea id="a" rows="3" style="font-size:24px"></textarea><br><textarea id="b" rows="3" style="font-size:24px"></textarea>
<script>
let done = false, ends = 0;
const show = () => document.title = 'QAFocus-$how a=' + (window.gone ?? a.value) + ' b=' + b.value + ' ends=' + ends + ' done=' + done;
document.addEventListener('compositionend', () => { ends++; show(); });
document.addEventListener('input', e => { show();
  if (!done && e.target.id === 'a' && a.value.length >= 2) { done = true; setTimeout(() => {
    if ('$how' === 'move') b.focus();
    if ('$how' === 'blur') a.blur();
    if ('$how' === 'remove') { window.gone = a.value; const f = a; f.remove(); b.focus(); }
    if ('$how' === 'value') a.value = 'X';
    show(); }, 400); } });
a.focus(); show();
</script>
HTML
  label=QAFocus-$how
  trace_mark $label
  /usr/bin/open -a Safari "$root/QAFocus-$how.html"
  editor ready
  press nihonn; sleep 2
  note "$how changed: $(editor title)"
  if [[ $how == blur ]]; then /usr/bin/osascript -e 'tell application "System Events" to key code 48'; sleep 1; fi
  press kyou; sleep 1; note "$how typed: $(editor title)"
  press space; press return; sleep 1; note "$how return: $(editor title)"
  /usr/sbin/screencapture -x "$OUT/$label.png"
done
