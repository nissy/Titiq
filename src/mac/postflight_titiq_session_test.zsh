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
readonly registration=${0:A:h}/input_source_registration.mm
readonly config=${0:A:h:h}/config.bzl
readonly tmp=$(mktemp -d -t titiq_session)
trap 'rm -rf $tmp' EXIT

# The names the build puts in place of the placeholders (_TITIQ_NAMES_SED).
name_of() { sed -n "s/^$1 = \"\(.*\)\"$/\1/p" $config; }
readonly bundle_id=$(name_of MACOS_BUNDLE_ID_PREFIX) product=$(name_of MACOS_PRODUCT_NAME)
[[ -n $bundle_id && -n $product ]] || { print -u2 'FAIL names in config.bzl'; exit 1; }

# The script ends by running the function and succeeding.
[[ $(tail -n 2 $script) == $'_titiq_setup_session\nexit 0' ]] ||
  { print -u2 'FAIL the script does not end with the session steps and exit 0'; exit 1; }

# The postinstall records the registration line only with the fields that
# RegistrationResult::Line() writes, in its order.
fields_code=${(j: :)${(f)"$(sed -n '/RegistrationResult::Line() const {/,/^}/p' $registration |
  grep -oE '" ?[a-z]+="' | tr -d '" =')"}}
fields_script=${(j: :)${(f)"$(grep -oE "'register=.*select=\[a-z-\]\+'" $script |
  grep -oE '[a-z]+=' | tr -d '=')"}}
[[ -n $fields_code && $fields_code == $fields_script ]] || {
  print -u2 -r -- "FAIL fields: Line() writes '$fields_code', the postinstall reads '$fields_script'"
  exit 1
}

# The function, from its definition to its closing brace, with the build's
# placeholders filled in and each system command replaced by a fake.
sed -n '/^_titiq_setup_session() {$/,/^}$/p' $script |
  sed -e "s|@@@MAC_BUNDLE_ID_PREFIX@@@|$bundle_id|g" \
      -e "s|@@@MAC_PRODUCT_NAME@@@|$product|g" \
      -e 's|/bin/launchctl|fake_launchctl|g' -e 's|/usr/bin/stat|fake_stat|g' \
      -e 's|/usr/bin/id|fake_id|g' -e 's|/usr/bin/sudo|fake_sudo|g' \
      -e 's|/usr/bin/open|fake_open|g' -e 's|/bin/sleep|fake_sleep|g' > $tmp/session.sh
grep -q '^_titiq_setup_session() {$' $tmp/session.sh
[[ $(grep -c '^/' $tmp/session.sh) == 0 ]]
for command in launchctl stat id sudo open sleep; do
  [[ $(<$tmp/session.sh) != *"/$command "* ]] || { print -u2 "FAIL $command not replaced"; exit 1; }
done

cat > $tmp/fakes.sh <<'FAKES'
log() { echo "$*" >> "$FAKE_LOG"; }
fake_stat() { [ "$FAKE_USER" != '-' ] || return 1; echo "$FAKE_USER"; }
fake_id() { [ "$FAKE_UID" != '-' ] || return 1; echo "$FAKE_UID"; }
fake_sleep() { log sleep; }
fake_launchctl() {
  case $1 in
    bootout) log "bootout ${2##*.}"; return 0 ;;
    # launchd still knows the job once after bootout, then no longer.
    print)
      if [ -e "$FAKE_DIR/printed.${2##*.}" ]; then return 1; fi
      : > "$FAKE_DIR/printed.${2##*.}"; log "print ${2##*.}"; return 0 ;;
    bootstrap)
      case $3 in
        "/Library/LaunchAgents/$FAKE_BUNDLE_ID".*.plist) ;;
        *) log "bad plist $3"; return 1 ;;
      esac
      _n=${3%.plist}; _n=${_n##*.}; log "bootstrap $_n"
      case "$FAKE_FAIL_LOAD" in *"$_n"*) return 1 ;; esac
      return 0 ;;
    asuser) shift 2; "$@" ;;
  esac
}
fake_sudo() {
  shift 2
  case $1 in
    "/Library/Input Methods/$FAKE_PRODUCT.app/Contents/MacOS/$FAKE_PRODUCT")
      log "register $2"
      echo 'a message on stderr' >&2
      [ -z "$FAKE_REG_OUT" ] || printf '%b' "$FAKE_REG_OUT"
      return "$FAKE_REG_STATUS" ;;
    *) "$@" ;;
  esac
}
fake_open() { log "open $1 $2"; return "$FAKE_OPEN_STATUS"; }
FAKES

readonly line='register=ok id=ok listed=one state=disabled selectable=yes enable=requested select=ok'
check() {
  local name=$1 want=$2 want_log=$3 want_err=${4-} out log err
  : > $tmp/log
  rm -f $tmp/printed.*(N)
  out=$(cd $tmp && FAKE_LOG=$tmp/log FAKE_DIR=$tmp /bin/sh -c \
    "_titiq_app='/Library/Input Methods/$product.app'; . ./fakes.sh; . ./session.sh; _titiq_setup_session" \
    2>$tmp/err)
  log=$(<$tmp/log) err=$(<$tmp/err)
  if [[ $out != "Titiq postinstall: $want" || ${log//$'\n'/,} != "$want_log" ||
        $err != "$want_err" ]]; then
    print -u2 -r -- "FAIL $name"
    print -u2 -r -- "  got:  $out"
    print -u2 -r -- "  want: Titiq postinstall: $want"
    print -u2 -r -- "  log:  ${log//$'\n'/,}"
    print -u2 -r -- "  want: $want_log"
    print -u2 -r -- "  err:  $err"
    print -u2 -r -- "  want: $want_err"
    exit 1
  fi
}
export FAKE_BUNDLE_ID=$bundle_id FAKE_PRODUCT=$product
readonly app="/Library/Input Methods/$product.app"
load() { print -r -- "bootout $1,print $1,sleep,bootstrap $1"; }
readonly loads="$(load Converter),$(load Renderer)"
readonly register='register --register_input_source' start="open -g $app"
ten_tries() {
  local i out="bootout $1,print $1,sleep,"
  for i in {1..9}; do out+="bootstrap $1,sleep,"; done
  print -r -- "${out}bootstrap $1"
}

export FAKE_USER=admin FAKE_UID=501 FAKE_FAIL_LOAD='' FAKE_REG_OUT="$line" FAKE_REG_STATUS=0 FAKE_OPEN_STATUS=0
unset COMMAND_LINE_INSTALL
check gui "session=user converter=loaded renderer=loaded registration=(status=0 $line) start=ok" \
  "$loads,$register,$start"

FAKE_REG_STATUS=1 FAKE_REG_OUT=${line/listed=one/listed=duplicate} \
  check failed-registration \
  "session=user converter=loaded renderer=loaded registration=(status=1 ${line/listed=one/listed=duplicate}) start=ok" \
  "$loads,$register,$start"
for bad in '' 'register=ok' "$line\\n$line" "${line/select=ok/select=OK}" \
           "${line/ id=ok/}" "${line/register=ok id=ok/id=ok register=ok}" "$line extra=yes" \
           'Titiq: something went wrong'; do
  FAKE_REG_OUT=$bad FAKE_REG_STATUS=134 check "invalid output '$bad'" \
    "session=user converter=loaded renderer=loaded registration=(status=134 output=invalid) start=ok" \
    "$loads,$register,$start"
done

FAKE_OPEN_STATUS=1 check failed-start \
  "session=user converter=loaded renderer=loaded registration=(status=0 $line) start=failed" \
  "$loads,$register,$start"

FAKE_FAIL_LOAD=Converter check failed-load \
  "session=user converter=load-failed renderer=loaded registration=(status=0 $line) start=ok" \
  "$(ten_tries Converter),$(load Renderer),$register,$start" \
  "Titiq postinstall: could not load $bundle_id.Converter; log out and in again to use Titiq"

COMMAND_LINE_INSTALL=1 check command-line \
  "session=user converter=loaded renderer=loaded registration=(command-line) start=ok" \
  "$loads,$start"

readonly nothing='session=none converter=not-run renderer=not-run registration=(not-run) start=not-run'
for user in - '' root loginwindow; do
  FAKE_USER=$user check "no session '$user'" "$nothing" ''
done
FAKE_UID=- check no-uid "$nothing" ''
print 'PASS postinstall session steps'
