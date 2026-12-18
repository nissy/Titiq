#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause

source ./setup_guest.zsh || return 4
readonly OUT=$TITIQ_VM_OUT
# Titiq's names (src/config.bzl): MACOS_PRODUCT_NAME, MACOS_BUNDLE_ID_PREFIX
# and MACOS_PKG_ID.
readonly PRODUCT=Titiq
readonly BUNDLE_ID=io.github.nissy.inputmethod.Titiq
readonly PKG_ID=io.github.nissy.pkg.Titiq
readonly APP="/Library/Input Methods/$PRODUCT.app"
readonly HIRAGANA=$BUNDLE_ID.base
readonly EXPECTED=日本
# The names of Mozc and Mozkey, for the check with other.pkg.
readonly OTHER_APP='/Library/Input Methods/Mozc.app'
readonly OTHER_ID=org.mozc.inputmethod.Japanese
readonly OTHER_AGENT=/Library/LaunchAgents/$OTHER_ID.Converter.plist

step() { print -- "e2e: $*"; }
shot() { /usr/sbin/screencapture -x $OUT/$1.png || step "screenshot $1 failed"; }
keys() { /usr/bin/osascript -e "tell application \"System Events\" to $1"; }

# The service can be registered before launchd assigns a PID. Observe the
# GUI domain used by postinstall without starting or restarting anything.
record_startup() {
  local name pid pids target=gui/$UID/$BUNDLE_ID.Converter
  print -r -- "[$1]"
  for name in $PRODUCT ${PRODUCT}Converter; do
    if pids=$(pgrep -xu "$UID" "$name" 2>/dev/null); then
      for pid in ${(f)pids}; do
        [[ $pid == <-> ]] && print -r -- "$name pid = $pid"
      done
    else
      print -r -- "$name pgrep status = $?"
    fi
  done
  print -r -- "service = $target"
  # Never save a launchctl dump. Arguments and environment variables are
  # nested under the top-level fields and may contain private information.
  /bin/launchctl print "$target" 2>/dev/null | /usr/bin/awk '
    sub(/^\t/, "") {
      if (/^state = (running|not running|waiting|spawn scheduled|spawning|exited|suspended)$/ ||
          /^(pid|runs|active count|last exit code) = -?[0-9]+$/ ||
          /^last exit code = \(never exited\)$/) print
      if (/^last terminating signal = .*: [0-9]+$/)
        print "last terminating signal = " $NF
    }
  ' || print -r -- "launchctl print status = $?"
} >> $OUT/processes.txt

# Saves what helps to find out why a run failed.
diagnose() {
  record_startup failure || true
  ./tis_tool list | grep -F "$BUNDLE_ID" > "$OUT/titiq-sources-at-failure.txt" || true
  codesign -dv --verbose=2 "$APP" > $OUT/codesign.txt 2>&1 || true
  spctl --assess -vv --type execute "$APP" >> $OUT/codesign.txt 2>&1 || true
}
# Observation only (#221). The last line of a point is its newest state.
setup_record_source() {
  print -r -- "$1 $2" >> "$OUT/source-states.txt"
  print -r -- "$2" > "$OUT/.source-last"
}

# The stages of the Japanese input proof (#221): selection request, the
# selected source read back, and the kind of text that reached a blank
# document. Each is not-run until attempted; a stage that was attempted but
# gave no answer is unknown. Never records the text itself.
input_begin() {
  input_label=$1 input_select=not-run input_current=not-run input_typed=not-run
}
input_record() {
  [[ -n ${input_label-} ]] || return 0
  print -r -- "$input_label select=$input_select current=$input_current typed=$input_typed" \
    >> "$OUT/input-stages.txt" 2>/dev/null || true
  input_label=''
  return 0
}

fail() {
  input_record
  print -- "FAIL: $*" > $OUT/result.txt
  step "FAIL: $*"
  diagnose
  exit 1
}

setup_access() {
  [[ $(/usr/bin/stat -f '%Su' /dev/console) == admin ]]
}

setup_installed() {
  pkgutil --pkg-info "$PKG_ID" >> "$setup_install_log" 2>&1 || return 4
  record_startup postinstall
}

install_and_allow() {
  local setup_work=$HOME/titiq_vm setup_install_log=$OUT/installer.log
  local setup_post_log=$OUT/postinstall.log setup_sources_log=$OUT/input_sources.txt
  { sw_vers; uname -m; spctl --status || true; csrutil status || true; } > "$OUT/system.txt"
  local sources
  phase=initial-sources
  setup_read_sources || fail "input source list unavailable"
  print -r -- "$sources" > "$OUT/input_sources-before.txt"
  setup_initial_sources "$sources" "$HIRAGANA" || fail "unexpected input sources before install"
  if ! setup_input; then
    if [[ $phase == enabled ]]; then shot 0-not-enabled; fi
    fail "input setup stopped at $phase"
  fi
}
