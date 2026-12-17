#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Only via ../activation_221.zsh. Exit 3 means fragments collected, never
# product success. Exit 4 means stopped or inconclusive; neither is retryable.

emulate -L zsh
setopt err_exit no_unset pipe_fail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
exec </dev/null >/dev/null 2>&1
[[ -n ${SSH_CONNECTION:-} && ${TITIQ_DIAG_221:-0} == 3 &&
   ${TITIQ_VM_OUT:-} == "$HOME/titiq_vm/out" && $PWD == "$HOME/titiq_vm/in" &&
   $HOME == /Users/admin && $(id -un) == admin && $(stat -f '%Su' /dev/console) == admin &&
   $(sysctl -n hw.model) == VirtualMac* ]] || exit 4
(( $# == 3 )) || exit 2
readonly pkg_digest=$1 tool_digest=$2 schema_digest=$3
[[ ${#schema_digest} == 64 && $schema_digest != *[^0-9a-f]* &&
   ${#pkg_digest} == 64 && $pkg_digest != *[^0-9a-f]* &&
   ${#tool_digest} == 64 && $tool_digest != *[^0-9a-f]* ]] || exit 2

umask 077
readonly out=$TITIQ_VM_OUT root=$HOME/titiq_vm
readonly work=$root/diagnostic-221 doc=$root/diagnostic-221/QAProof.txt
readonly profile="$HOME/Library/Application Support/Titiq"
readonly trace="$HOME/Library/Caches/TitiqSwiftInputTrace.log"
readonly app="/Library/Input Methods/Titiq.app"
readonly bundle=io.github.nissy.inputmethod.Titiq hiragana=io.github.nissy.inputmethod.Titiq.base
readonly tool=$PWD/tis_tool

[[ ${PWD:A} == "$PWD" && -d $out && ${out:A} == "$out" &&
   $(stat -f '%Su' "$out") == admin ]] || exit 4
typeset -a staged
staged=("$out"/*(DN))
(( ! ${#staged} )) || exit 4
chmod 700 "$out" || exit 4
mkdir -m 700 "$work" || exit 4

phase=clean-files events=unchecked proof=unknown trace_status=unavailable
finish() {
  local rc=$?
  trap - EXIT
  [[ $rc == 3 && $phase == collected && $trace_status == fragment ]] || rc=4
  printf 'status=unverified\nphase=%s\nproof=%s\ntrace=%s\nevents=%s\n' \
    "$phase" "$proof" "$trace_status" "$events" > "$work/result.txt" &&
    mv -n "$work/result.txt" "$out/result.txt" || exit 4
  exit "$rc"
}
trap finish EXIT
trap 'exit 4' INT TERM HUP

absent() { [[ ! -e $1 && ! -L $1 ]]; }
no_process() {
  local rc=0
  /usr/bin/pgrep -x "$1" || rc=$?
  (( rc == 1 ))
}
absent "$app" && absent "$HOME$app" && absent "$profile" && absent "$trace" || exit 4
phase=clean-processes
no_process Titiq && no_process TitiqConverter || exit 4
phase=payload
[[ -f Titiq.pkg && ! -L Titiq.pkg && -f $tool && ! -L $tool ]] || exit 4
phase=digest
[[ -f trace_221.awk && ! -L trace_221.awk &&
   $(shasum -a 256 < trace_221.awk) == "$schema_digest  -" &&
   $(shasum -a 256 < Titiq.pkg) == "$pkg_digest  -" &&
   $(shasum -a 256 < "$tool") == "$tool_digest  -" ]] || exit 4
phase=policy
[[ $(spctl --status) == 'assessments enabled' ]] || exit 4
phase=signature
pkgutil --check-signature Titiq.pkg || exit 4
phase=tool-mode
chmod u+x "$tool" || exit 4
phase=access
events=other
if result=$("$tool" prepare-221); then
  case $result in
    started|running) events=$result ;;
    *) exit 4 ;;
  esac
else
  case $result in
    guest|ax|secure|missing|target|denied|consent|other) events=$result ;;
  esac
  exit 4
fi
phase=list
before=$("$tool" list) || exit 4
phase=enabled
[[ $'\n'$before != *$'\n'"$bundle enabled=true "* &&
   $'\n'$before != *$'\n'"$hiragana enabled=true "* ]] || exit 4

# Set only fields 41 (MS-IME) and 69 (live off), with an empty guest profile.
phase=profile
mkdir "$profile" || exit 4
phase=config
printf '\310\002\002\250\004\000' > "$profile/config1.db" || exit 4

# Match Trace.mm's existing private sink before installation can activate
# the input method. Do not copy this raw file to the collection directory.
phase=trace-path
[[ -d ${trace:h} && ${trace:h:A} == ${trace:h} ]] || exit 4
phase=trace-create
( setopt no_clobber; : > "$trace" ) || exit 4
private_trace() {
  [[ -f $trace && ! -L $trace && $(stat -f '%Su:%Lp:%l' "$trace") == admin:600:1 ]]
}
phase=trace-mode
private_trace || exit 4

settings() {
  "$tool" check-221 || return 4
  osascript - "$1" <<'AS' || return 4
on rejectAuth()
  tell application "System Events"
    if exists process "SecurityAgent" then
      tell process "SecurityAgent"
        if frontmost or (count of windows) > 0 then error "authentication requested"
      end tell
    end if
  end tell
end rejectAuth

on exactText(actual, expected)
  if class of actual is not text then return false
  return (id of actual) is (id of expected)
end exactText

on settingsWindow()
  my rejectAuth()
  tell application "System Events"
    set frontApps to every application process whose frontmost is true
    if (count of frontApps) is not 1 then error "unknown foreground process"
    tell item 1 of frontApps
      considering case, diacriticals, hyphens, punctuation and white space
        if not my exactText(bundle identifier, "com.apple.systempreferences") then error "wrong foreground process"
        if (count of windows) is not 1 then error "unexpected settings windows"
        set w to front window
        if role of w is not "AXWindow" or subrole of w is not "AXStandardWindow" then error "unexpected settings window"
      end considering
      return w
    end tell
  end tell
end settingsWindow

on checkedAllowButton()
  set w to my settingsWindow()
  tell application "System Events"
    if (count of sheets of w) is not 1 then error "unexpected sheet count"
    set sh to sheet 1 of w
    considering case, diacriticals, hyphens, punctuation and white space
      if (count of sheets of sh) is not 0 or (count of text fields of sh) is not 0 or role of sh is not "AXSheet" then error "unexpected sheet role"
      set texts to value of static texts of sh
      if (count of texts) is not 1 or not my exactText(item 1 of texts, "“Titiq”が“Titiq”を有効にすることを許可しますか?") then error "unexpected question"
      if (count of buttons of sh) is not 2 or not my exactText(description of button 1 of sh, "許可しない") or not my exactText(description of button 2 of sh, "許可") then error "unexpected buttons"
      set allowButton to button 2 of sh
      if role of allowButton is not "AXButton" or description of allowButton is not "許可" then error "wrong approval button"
      if enabled of allowButton is not true then error "approval unavailable"
    end considering
    return allowButton
  end tell
end checkedAllowButton

on run argv
  set allowOne to (item 1 of argv is "allow")
  tell application "System Events"
    repeat 100 times
      my rejectAuth()
      if exists process "System Settings" then
        tell process "System Settings"
          considering case, diacriticals, hyphens, punctuation and white space
            if not my exactText(bundle identifier, "com.apple.systempreferences") then error "wrong settings app"
          end considering
          set windowCount to count of windows
        end tell
        if windowCount > 0 then
          set w to my settingsWindow()
          set sheetCount to count of sheets of w
          if sheetCount > 0 then
            if not allowOne then error "unexpected sheet"
            my checkedAllowButton()
            -- Resolve the only foreground settings window, sheet and exact
            -- enabled button again immediately before issuing the one click.
            set allowButton to my checkedAllowButton()
            click allowButton
            return
          end if
          if not allowOne and (count of UI elements of w) > 0 then return
        end if
      end if
      delay 0.2
    end repeat
    error "expected settings state not reached"
  end tell
end run
AS
  "$tool" check-221 || return 4
}

phase=settings
open -b com.apple.systempreferences || exit 4
settings ready || exit 4
phase=install
( umask 022; sudo -n installer -pkg ./Titiq.pkg -target / ) || exit 4
phase=expand
pkgutil --expand ./Titiq.pkg "$work/expanded" || exit 4
readonly postinstall=$work/expanded/Titiq.pkg/Scripts/postinstall
[[ -f $postinstall && ! -L $postinstall ]] || exit 4
phase=postinstall
( umask 022; sudo -n /bin/sh "$postinstall" ./Titiq.pkg / / ) || exit 4
phase=approval
settings allow || exit 4
phase=enabled-after
ready=0
for _ in {1..50}; do
  sources=$("$tool" list) || exit 4
  if [[ $'\n'$sources == *$'\n'"$bundle enabled=true "* ]]; then ready=1; break; fi
  sleep 0.2
done
(( ready )) || exit 4

phase=document
( setopt no_clobber; : > "$doc" ) || exit 4
open -b com.apple.TextEdit "$doc" || exit 4
phase=probe
observed=$("$tool" probe-221) || exit 4
case $observed in
  match|delayed|mismatch|unknown) proof=$observed ;;
  *) exit 4 ;;
esac

# The collector below is deliberately reached only after the single probe.
# No further keys, commit, save, logout or retry are part of this diagnostic.
phase=trace
private_trace || exit 4
trace_bytes=$(stat -f '%z' "$trace") || exit 4
[[ $trace_bytes == <1-65536> ]] || exit 4

# t221-v2: only one producer sequence starting at 1, with no free text.
# Deactivation start is recorded without owner or event identifiers.
# A mark can be from another operation's observation, not the logged key
# result. Even ordered rows cannot certify a single activation's probe.
# Publish validated fragments only, independent of the local text check.
LC_ALL=C awk -f trace_221.awk "$trace" > "$work/trace.checked" || exit 4
# Reject unrecognised bytes, missing final newlines or modification while
# validating. Only the already-checked copy may go into the runner's out.
private_trace && [[ $(stat -f '%z' "$trace") == "$trace_bytes" ]] &&
  cmp -s "$trace" "$work/trace.checked" || exit 4
mv -n "$work/trace.checked" "$out/trace.log" || exit 4
trace_status=fragment
phase=collected
exit 3
