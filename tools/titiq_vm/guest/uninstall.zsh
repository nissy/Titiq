#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #311: the package's own uninstaller in the test VM. A cancelled
# authentication changes nothing; run as root (no password is typed), it
# removes the package's items and leaves a user's file in the applications
# folder; then the package installs again. Put next to it what
# split_textedit.zsh needs.
emulate -L zsh
setopt err_exit no_unset pipe_fail
source ./textedit_setup.zsh || exit 4
phase=preflight
note() { print -r -- "$*" >> "$OUT/scene.txt"; }
full() { /usr/sbin/screencapture -x "$OUT/$1.png" || :; }
left() {
  local f
  for f in "$APP" /Library/LaunchAgents/$BUNDLE_ID.{Converter,Renderer}.plist /Applications/$PRODUCT \
           /Applications/$PRODUCT/{ConfigDialog.app,DictionaryTool.app,Uninstall$PRODUCT.app,.localized,memo.txt}; do
    [[ -e $f || -L $f ]] && print -rn -- "${f:t} "
  done
  print
}
click_button() {
  /usr/bin/osascript - "$1" "$2" <<'AS'
on run argv
  tell application "System Events" to tell process (item 1 of argv)
    set frontmost to true
    delay 0.5
    set names to name of buttons of front window
    if item 2 of argv is not "" then click button (item 2 of argv) of front window
    set AppleScript's text item delimiters to "|"
    return (names as text)
  end tell
end run
AS
}
chmod +x ./tis_tool
install_and_allow
tool=/Applications/$PRODUCT/Uninstall$PRODUCT.app
note "installed: $(left)"
print memo | sudo tee /Applications/$PRODUCT/memo.txt > /dev/null
phase=cancel
/usr/bin/open "$tool"; sleep 3; full confirm
name=Uninstall$PRODUCT
note "confirm buttons: $(click_button $name '' 2>&1 || :)"
/usr/bin/osascript -e "tell application \"System Events\" to tell process \"$name\" to click button 1 of front window" > /dev/null 2>&1 || :
sleep 3; full authentication
note "password sheet: $(pgrep -x SecurityAgent > /dev/null && print process || print none)"
/usr/bin/osascript -e 'tell application "System Events" to key code 53' || :
sleep 2; full after-cancel
note "after cancel: $(left) dialog: $(click_button $name '' 2>&1 || :)"
pkill -x $name || :
sleep 1
phase=root
sudo "$tool/Contents/MacOS/$name" > "$OUT/uninstaller.log" 2>&1 &
sleep 4; full root-confirm
note "root confirm buttons: $(click_button $name '' 2>&1 || :)"
/usr/bin/osascript -e "tell application \"System Events\" to tell process \"$name\" to click button 1 of front window" > /dev/null 2>&1 || :
sleep 6; full root-done
note "after root: $(left) dialog: $(click_button $name '' 2>&1 || :)"
sudo pkill -x $name || :
pkgutil --pkg-info $PKG_ID > "$OUT/receipt.txt" 2>&1 || :
phase=reinstall
sudo installer -pkg ./Titiq.pkg -target / > "$OUT/reinstall.log" 2>&1 && note "reinstall ok" || note "reinstall refused"
note "after reinstall: $(left)"
print -r -- "Scene ended. Read scene.txt." > "$OUT/result.txt"
