# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #306. Only split_textedit.zsh in a fresh guest. Each trace interval
# ends before the next input. Judge learning separately from text.
(( ${+functions[observe]} )) || exit 2
[[ $recording == trace && $scenario == scene-webhistory-(on|off) ]] || exit 2
app=Safari

history_title() {
  local title i
  for i in {1..4}; do
    title=$(editor title) || { sleep 0.1; continue; }
    if [[ $title == *"$label "* && $title == *"stage=$1 "* ]]; then
      note "$how $1: $title"
      return 0
    fi
    sleep 0.1
  done
  stop_check "$how-$1"
}

for how in move blur remove value return navigate; do
  label=QAHistory-$how
  phase="$label-create"
  if [[ $how == navigate ]]; then
    cat > "$root/$label-next.html" <<HTML
<!doctype html><meta charset="utf-8"><title>$label loading</title>
<textarea id="b" rows="3" style="font-size:24px"></textarea>
<script>
const b = document.getElementById('b');
const show = () => document.title = '$label stage=navigated b=' + b.value + ' focus=' + (document.activeElement === b);
b.addEventListener('input', show);
b.addEventListener('compositionend', () => setTimeout(show, 0));
b.focus(); show();
</script>
HTML
  fi
  cat > "$root/$label.html" <<HTML
<!doctype html><meta charset="utf-8"><title>$label loading</title>
<textarea id="a" rows="3" style="font-size:24px"></textarea><br>
<textarea id="b" rows="3" style="font-size:24px"></textarea>
<script>
const a = document.getElementById('a'), b = document.getElementById('b');
const action = '$how';
let stage = 'ready', before = '', timer, composing = false, ends = 0;
function show() {
  document.title = '$label stage=' + stage + ' a=' + (a.isConnected ? a.value : 'removed')
    + ' b=' + b.value + ' focus=' + (document.activeElement.id || 'none') + ' ends=' + ends + ' before=' + before;
}
a.addEventListener('compositionstart', () => { composing = true; });
a.addEventListener('compositionend', () => {
  composing = false; ++ends;
  if (action === 'return') stage = 'changed';
  setTimeout(show, 0);
});
document.addEventListener('input', event => {
  if (event.target === a && composing && (stage === 'ready' || stage === 'marked')) {
    before = a.value; stage = 'marked';
    clearTimeout(timer);
    if (action !== 'return') timer = setTimeout(() => {
      if (!composing || stage !== 'marked') return;
      stage = 'changed';
      if (action === 'move') b.focus();
      if (action === 'blur') a.blur();
      if (action === 'remove') { a.remove(); b.focus(); }
      if (action === 'value') a.value = 'X';
      if (action === 'navigate') location.replace('http://127.0.0.1:18806/next');
      show();
    }, 1400);
  }
  show();
});
a.focus(); show();
</script>
HTML
  trace_mark "$label"
  /usr/bin/open -a Safari "$root/$label.html"
  editor ready
  if [[ $how == navigate ]]; then
    # Change site without leaving the guest. The page ID and process IDs
    # in Safari’s log, when available, tell whether a swap took place.
    # Keep all listener descriptors inside the disposable guest even on
    # safety stop. Fail before typing if the port was already occupied.
    {
      printf 'HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\nContent-Length: %s\r\n\r\n' "$(stat -f %z "$root/$label-next.html")"
      cat "$root/$label-next.html"
    } | /usr/bin/nc -w 5 -l 127.0.0.1 18806 >/dev/null 2>"$OUT/listener.log" &
    listener=$!
    sleep 0.3
    kill -0 "$listener" 2>/dev/null || stop_check listener-failed
  fi
  press nihonn
  if [[ $how == return ]]; then
    history_title marked
    press return
  else
    sleep 2
  fi
  if [[ $how == navigate ]]; then
    history_title navigated
    wait "$listener" || stop_check listener-failed
    /usr/bin/log show --last 45s --info --style compact --predicate 'process == "Safari" AND (eventMessage CONTAINS "WebPageProxy::commitProvisionalPage" OR eventMessage CONTAINS "WebPageProxy::didCommitLoadForFrame" OR eventMessage CONTAINS "processWillSwap")' > "$OUT/navigation.txt" || :
  else
    history_title changed
  fi
  if [[ $how == blur ]]; then
    /usr/bin/osascript -e 'tell application "System Events" to key code 48'
    sleep 0.5
  fi
  trace_mark "$label-next"
  press kyou
  sleep 0.5
  press space
  press return
  sleep 1
  final_title=$(editor title) || stop_check unreadable-title
  note "$how return: $final_title"
  /usr/sbin/screencapture -x "$OUT/$label.png"
done
