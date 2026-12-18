-- Copyright 2026 Titiq contributors.
-- SPDX-License-Identifier: BSD-3-Clause

on exactText(actual, expected)
  if class of actual is not text then return false
  return (id of actual) is (id of expected)
end exactText

on approvalIssue(questions, labels, isEnabled)
  if class of questions is not list then return "question-not-list"
  -- The sheet holds the question and Apple's notice, in this order. The
  -- notice is the ja string of KeyboardSettings.appex (macOS 27) for "The
  -- developer of the input source will be able to access anything you type
  -- with this input source. ..." (#221).
  if (count of questions) is 0 then return "question-none"
  if (count of questions) is 1 then return "notice-missing"
  if (count of questions) is not 2 then return "question-multiple"
  if not my exactText(item 1 of questions, "“Titiq”が“Titiq”を有効にすることを許可しますか?") then return "question-mismatch"
  if not my exactText(item 2 of questions, "入力ソースのデベロッパは、この入力ソースを使用して入力されたすべての内容にアクセスできるようになります。これには、クレジットカード番号や自宅住所などの機密情報が含まれる可能性があります。") then return "notice-mismatch"
  if class of labels is not list or (count of labels) is not 2 then return "buttons-count"
  if not my exactText(item 1 of labels, "許可しない") or not my exactText(item 2 of labels, "許可") then return "buttons-mismatch"
  if class of isEnabled is not boolean or isEnabled is not true then return "disabled"
  return ""
end approvalIssue

on rejectAuth()
  tell application "System Events"
    if exists process "SecurityAgent" then
      tell process "SecurityAgent"
        if frontmost or (count of windows) > 0 then error "auth"
      end tell
    end if
  end tell
end rejectAuth

on settingsWindow()
  my rejectAuth()
  tell application "System Events"
    set frontApps to every application process whose frontmost is true
    if (count of frontApps) is not 1 then error "foreground"
    tell item 1 of frontApps
      if not my exactText(bundle identifier, "com.apple.systempreferences") then error "foreground"
      if (count of windows) is not 1 then error "window"
      set w to front window
      if not my exactText(role of w, "AXWindow") or not my exactText(subrole of w, "AXStandardWindow") then error "window"
      return w
    end tell
  end tell
end settingsWindow

on checkedAllowButton()
  set w to my settingsWindow()
  tell application "System Events"
    if (count of sheets of w) is not 1 then error "sheet"
    set sh to sheet 1 of w
    if (count of sheets of sh) is not 0 or (count of text fields of sh) is not 0 or not my exactText(role of sh, "AXSheet") then error "sheet"
    if (count of buttons of sh) is not 2 then error "buttons-count"
    set allowButton to button 2 of sh
    try
      set questions to value of static texts of sh
    on error
      error "question-error"
    end try
    try
      set labels to description of buttons of sh
      set isEnabled to enabled of allowButton
    on error
      error "buttons-error"
    end try
    set issue to my approvalIssue(questions, labels, isEnabled)
    if issue is not "" then error issue
    if not my exactText(role of allowButton, "AXButton") or not my exactText(description of allowButton, "許可") then error "buttons-mismatch"
    if enabled of allowButton is not true then error "disabled"
    return allowButton
  end tell
end checkedAllowButton

-- Observation only (#221): records the input source states while waiting for
-- the sheet. Never between the two button checks and the click, never a
-- reason to stop. It runs at most every 2 seconds and only while at least 4
-- seconds remain, so it delays the next look at the sheet by at most one read.
property lastObserved : missing value

on observeSources(deadline)
  try
    set now to current date
    if (deadline - now) < 4 then return
    if lastObserved is not missing value and (now - lastObserved) < 2 then return
    set lastObserved to now
    tell current application to do shell script "cd \"$HOME/titiq_vm/in\" && /bin/zsh -f ./observe_sources.zsh allow-wait"
  end try
end observeSources

on observeSettings(allowOne, deadline)
  tell application "System Events"
    repeat 250 times
      if (current date) ≥ deadline then return "timeout"
      my rejectAuth()
      if allowOne then my observeSources(deadline)
      if exists process "System Settings" then
        tell process "System Settings"
          if not my exactText(bundle identifier, "com.apple.systempreferences") then error "foreground"
          set windowCount to count of windows
        end tell
        if windowCount > 0 then
          set w to my settingsWindow()
          if (count of sheets of w) > 0 then
            if not allowOne then return "sheet"
            my checkedAllowButton()
            -- System Events resolves UI references lazily. Recheck all conditions
            -- before the only click, and never retry an uncertain dispatch.
            set allowButton to my checkedAllowButton()
            if (current date) ≥ deadline then return "timeout"
            try
              click allowButton
            on error
              return "click-unknown"
            end try
            return "clicked"
          end if
          if not allowOne and (count of UI elements of w) > 0 then
            if (current date) ≥ deadline then return "timeout"
            return "ready"
          end if
        end if
      end if
      delay 0.2
    end repeat
    return "timeout"
  end tell
end observeSettings

on run argv
  try
    if (count of argv) is not 1 then return "ui-error"
    set allowOne to my exactText(item 1 of argv, "allow")
    if not allowOne and not my exactText(item 1 of argv, "ready") then return "ui-error"
    do shell script "test -n \"$SSH_CONNECTION\" && test \"$HOME\" = /Users/admin && test \"$TITIQ_VM_OUT\" = /Users/admin/titiq_vm/out && test \"$(/usr/bin/id -un)\" = admin && test \"$(/usr/bin/stat -f %Su /dev/console)\" = admin && /usr/sbin/sysctl -n hw.model | /usr/bin/grep -q '^VirtualMac'"
    with timeout of 50 seconds
      return my observeSettings(allowOne, (current date) + 50)
    end timeout
  on error reason
    repeat with tagName in {"auth", "foreground", "window", "sheet", "question-none", "question-multiple", "question-not-list", "question-mismatch", "question-error", "notice-missing", "notice-mismatch", "buttons-count", "buttons-mismatch", "buttons-error", "disabled"}
      if my exactText(reason, contents of tagName) then return contents of tagName
    end repeat
    return "ui-error"
  end try
end run
