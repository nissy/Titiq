#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs the session part of postflight_titiq_oss_cleanup.sh (#277) with fake
# system commands, under /bin/sh as the installer runs it. Only this test
# replaces the commands: the product keeps its absolute paths and offers no
# way to change them.
emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly script=${0:A:h}/postflight_titiq_oss_cleanup.sh
readonly tmp=$(mktemp -d -t titiq_session)
trap 'rm -rf $tmp' EXIT

# The function, from its definition to its closing brace, with the build's
# placeholders filled in and each system command replaced by a fake.
sed -n '/^_titiq_setup_session() {$/,/^}$/p' $script |
  sed -e 's|@@@MAC_BUNDLE_ID_PREFIX@@@|io.github.nissy.inputmethod.Titiq|g' \
      -e 's|@@@MAC_PRODUCT_NAME@@@|Titiq|g' \
      -e 's|/bin/launchctl|fake_launchctl|g' -e 's|/usr/bin/stat|fake_stat|g' \
      -e 's|/usr/bin/id|fake_id|g' -e 's|/usr/bin/sudo|fake_sudo|g' \
      -e 's|/usr/bin/open|fake_open|g' -e 's|/bin/sleep|fake_sleep|g' > $tmp/session.sh
grep -q '^_titiq_setup_session() {$' $tmp/session.sh
[[ $(grep -c '^/' $tmp/session.sh) == 0 ]]
for command in launchctl stat id sudo open sleep; do
  [[ $(<$tmp/session.sh) != *"/$command "* ]] || { print -u2 "FAIL $command not replaced"; exit 1; }
done

cat > $tmp/fakes.sh <<'EOF'
log() { echo "$*" >> "$FAKE_LOG"; }
fake_stat() { [ "$FAKE_USER" != '-' ] || return 1; echo "$FAKE_USER"; }
fake_id() { [ "$FAKE_UID" != '-' ] || return 1; echo "$FAKE_UID"; }
fake_sleep() { log sleep; }
fake_launchctl() {
  case $1 in
    bootout) log "bootout $2"; return 0 ;;
    print) return 1 ;;
    bootstrap)
      _n=${3##*.Titiq.}; _n=${_n%.plist}; log "bootstrap $_n"
      case "$FAKE_FAIL_LOAD" in *"$_n"*) return 1 ;; esac
      return 0 ;;
    asuser) shift 2; "$@" ;;
  esac
}
fake_sudo() {
  shift 2
  case $1 in
    */Contents/MacOS/Titiq)
      log register
      [ -z "$FAKE_REG_OUT" ] || printf '%b' "$FAKE_REG_OUT"
      return "$FAKE_REG_STATUS" ;;
    *) "$@" ;;
  esac
}
fake_open() { log open; return "$FAKE_OPEN_STATUS"; }
EOF

readonly line='register=ok id=ok listed=one state=disabled selectable=yes enable=requested select=ok'
check() {
  local name=$1 want=$2 want_log=$3 out log
  : > $tmp/log
  out=$(cd $tmp && FAKE_LOG=$tmp/log /bin/sh -c \
    '_titiq_app="/Library/Input Methods/Titiq.app"; . ./fakes.sh; . ./session.sh; _titiq_setup_session' \
    2>/dev/null)
  log=$(<$tmp/log)
  if [[ $out != "Titiq postinstall: $want" || ${log//$'\n'/,} != "$want_log" ]]; then
    print -u2 -r -- "FAIL $name"
    print -u2 -r -- "  got:  $out"
    print -u2 -r -- "  want: Titiq postinstall: $want"
    print -u2 -r -- "  log:  ${log//$'\n'/,}"
    print -u2 -r -- "  want: $want_log"
    exit 1
  fi
}
readonly loads='bootout gui/501/io.github.nissy.inputmethod.Titiq.Converter,bootstrap Converter,bootout gui/501/io.github.nissy.inputmethod.Titiq.Renderer,bootstrap Renderer'
ten_tries() { local i out=''; for i in {1..9}; do out+="bootstrap $1,sleep,"; done; print -r -- "${out}bootstrap $1"; }

export FAKE_USER=admin FAKE_UID=501 FAKE_FAIL_LOAD='' FAKE_REG_OUT="$line" FAKE_REG_STATUS=0 FAKE_OPEN_STATUS=0
unset COMMAND_LINE_INSTALL
check gui "session=user converter=loaded renderer=loaded registration=(status=0 $line) start=ok" \
  "$loads,register,open"

FAKE_REG_STATUS=1 FAKE_REG_OUT=${line/listed=one/listed=duplicate} \
  check failed-registration \
  "session=user converter=loaded renderer=loaded registration=(status=1 ${line/listed=one/listed=duplicate}) start=ok" \
  "$loads,register,open"
for bad in '' 'register=ok' "$line\\n$line" 'register=ok id=ok listed=one state=disabled selectable=yes enable=requested select=OK' \
           'Titiq: something went wrong'; do
  FAKE_REG_OUT=$bad FAKE_REG_STATUS=134 check "invalid output '$bad'" \
    "session=user converter=loaded renderer=loaded registration=(status=134 output=invalid) start=ok" \
    "$loads,register,open"
done

FAKE_OPEN_STATUS=1 check failed-start \
  "session=user converter=loaded renderer=loaded registration=(status=0 $line) start=failed" \
  "$loads,register,open"

FAKE_FAIL_LOAD=Converter check failed-load \
  "session=user converter=load-failed renderer=loaded registration=(status=0 $line) start=ok" \
  "bootout gui/501/io.github.nissy.inputmethod.Titiq.Converter,$(ten_tries Converter),bootout gui/501/io.github.nissy.inputmethod.Titiq.Renderer,bootstrap Renderer,register,open"

COMMAND_LINE_INSTALL=1 check command-line \
  "session=user converter=loaded renderer=loaded registration=(command-line) start=ok" \
  "$loads,open"

readonly nothing='session=none converter=not-run renderer=not-run registration=(not-run) start=not-run'
for user in - '' root loginwindow; do
  FAKE_USER=$user check "no session '$user'" "$nothing" ''
done
FAKE_UID=- check no-uid "$nothing" ''
print 'PASS postinstall session steps'
