#!/bin/zsh
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs in the VM over SSH (see ../make_golden.zsh grant and finish). Checks
# the privacy permissions that scripts run over SSH need, without changing
# any. Everything run over SSH counts, for TCC, as done by the responsible
# process /usr/libexec/sshd-keygen-wrapper.
#
#   tcc_check.zsh          Check; exit 1 if a permission is missing.
#   tcc_check.zsh --ask    Make the requests, so that macOS shows the dialog
#                          for Apple Events and lists sshd-keygen-wrapper in
#                          System Settings. Waits until the dialog is
#                          answered (the dialog closes when this ends).

emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly SYSTEM_DB='/Library/Application Support/com.apple.TCC/TCC.db'
readonly CLIENT=/usr/libexec/sshd-keygen-wrapper
readonly CLIENT_ID=com.apple.sshd-keygen-wrapper
# Needs Apple Events to System Events, then Accessibility.
readonly UI_SCRIPT='tell application "System Events" to tell process "Finder" to count UI elements'

say() { print -- "tcc_check: $*"; }

# Runs a command for at most $1 seconds; status 124 when it timed out.
limit() {
  local seconds=$1 pid i; shift
  "$@" & pid=$!
  for (( i = 0; i < seconds * 2; i++ )); do
    kill -0 $pid 2>/dev/null || { wait $pid; return; }
    sleep 0.5
  done
  kill $pid 2>/dev/null || true
  wait $pid 2>/dev/null || true
  return 124
}

if [[ ${1:-} == --ask ]]; then
  /usr/sbin/screencapture -x /tmp/tcc_check.png 2>/dev/null || true
  rm -f /tmp/tcc_check.png
  # The Apple Events dialog appears first; after Allow, the same osascript
  # goes on to ask for Accessibility.
  /usr/bin/osascript -e $UI_SCRIPT >/dev/null 2>&1 || true
  say "requests answered"
  exit 0
fi

# The system database holds Accessibility and Screen Recording. SSH sessions
# can read it (the image gives sshd-keygen-wrapper Full Disk Access); SIP
# keeps it read-only. Apple Events are in the user's database, which is not
# readable here on macOS 27, so they are checked by using them.
missing=0
for service in kTCCServiceAccessibility kTCCServiceScreenCapture; do
  value=$(sudo sqlite3 $SYSTEM_DB \
    "SELECT max(auth_value) FROM access WHERE service = '$service'
       AND client IN ('$CLIENT', '$CLIENT_ID');")
  if [[ $value == 2 ]]; then
    say "$service: allowed"
  else
    say "$service: not allowed (auth_value '${value}')"
    missing=1
  fi
done

if limit 20 /usr/bin/osascript -e $UI_SCRIPT >/dev/null; then
  say "System Events over SSH: works"
else
  say "System Events over SSH: refused or waiting for a dialog"
  missing=1
fi

if /usr/sbin/screencapture -x /tmp/tcc_check.png 2>/dev/null && [[ -s /tmp/tcc_check.png ]]; then
  say "screencapture over SSH: works"
else
  say "screencapture over SSH: refused"
  missing=1
fi
rm -f /tmp/tcc_check.png
exit $missing
