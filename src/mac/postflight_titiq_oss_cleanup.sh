# Titiq OSS-only postinstall tail. Appended after upstream postflight.sh.
#
# The package updates @@@MAC_PRODUCT_NAME@@@.app in place instead of replacing
# it, so that macOS keeps the input method registered (google/mozc#1439). The
# Installer then keeps every file of an earlier version that this payload
# lacks, and such a file breaks the app's signature. build_package.py lists
# the payload's app next to this script. Remove, inside the app only, what
# that list does not name. The app folder itself stays.

_titiq_app='/Library/Input Methods/@@@MAC_PRODUCT_NAME@@@.app'
_titiq_script_dir=$(CDPATH= cd -- "$(/usr/bin/dirname -- "$0")" && pwd -P) || exit 1
_titiq_files="$_titiq_script_dir/@@@MAC_PRODUCT_NAME@@@_app_files.txt"

if [ ! -f "$_titiq_files" ] || [ -L "$_titiq_files" ]; then
  echo "Titiq postinstall: no list of the app's files: $_titiq_files" >&2
  exit 1
fi
# Never act through a symlink, and only on Titiq's own app.
if [ -L '/Library/Input Methods' ] || [ -L "$_titiq_app" ] || \
   [ ! -d "$_titiq_app" ]; then
  echo "Titiq postinstall: unexpected app folder: $_titiq_app" >&2
  exit 1
fi
_titiq_app_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
  "$_titiq_app/Contents/Info.plist" 2>/dev/null) || _titiq_app_id=''
if [ "$_titiq_app_id" != '@@@MAC_BUNDLE_ID_PREFIX@@@' ]; then
  echo "Titiq postinstall: unexpected bundle identifier: $_titiq_app_id" >&2
  exit 1
fi

_titiq_tmp=$(/usr/bin/mktemp -d '/private/tmp/titiq-postinstall.XXXXXXXX') || exit 1
trap '/bin/rm -rf "$_titiq_tmp"' EXIT
# find does not follow symlinks: a symlink is listed, never entered.
(cd "$_titiq_app" && /usr/bin/find . -mindepth 1 -print) > "$_titiq_tmp/found" || exit 1
# -u: a name with a newline must not make a shipped path look stale.
LC_ALL=C /usr/bin/sort -u "$_titiq_tmp/found" > "$_titiq_tmp/installed" || exit 1
LC_ALL=C /usr/bin/sort "$_titiq_files" > "$_titiq_tmp/shipped" || exit 1
# The payload was just laid down: every listed path must be there. If not,
# the list does not describe this install, and nothing is removed.
LC_ALL=C /usr/bin/comm -13 "$_titiq_tmp/installed" "$_titiq_tmp/shipped" \
  > "$_titiq_tmp/missing" || exit 1
if [ -s "$_titiq_tmp/missing" ] || [ ! -s "$_titiq_tmp/shipped" ]; then
  echo 'Titiq postinstall: the list of the app'"'"'s files does not match the install' >&2
  exit 1
fi
LC_ALL=C /usr/bin/comm -23 "$_titiq_tmp/installed" "$_titiq_tmp/shipped" \
  > "$_titiq_tmp/stale" || exit 1
while IFS= read -r _titiq_stale; do
  case $_titiq_stale in
    ./*/../*|./*/..|./../*|./..) _titiq_stale='' ;;
    ./?*) ;;
    *) _titiq_stale='' ;;
  esac
  if [ -z "$_titiq_stale" ]; then
    echo 'Titiq postinstall: unexpected path in the app' >&2
    exit 1
  fi
  _titiq_stale_path="$_titiq_app/${_titiq_stale#./}"
  # Gone already with a stale folder above it.
  if [ ! -e "$_titiq_stale_path" ] && [ ! -L "$_titiq_stale_path" ]; then
    continue
  fi
  /bin/rm -rf "$_titiq_stale_path" || exit 1
  echo "Titiq postinstall: removed ${_titiq_stale#./}, which this version does not ship"
done < "$_titiq_tmp/stale"
/bin/rm -rf "$_titiq_tmp"
trap - EXIT


# Do not report a successful install if the app's signature does not hold.
if ! /usr/bin/codesign --verify --deep --strict "$_titiq_app"; then
  echo 'Titiq postinstall: installed @@@MAC_PRODUCT_NAME@@@.app failed codesign verification' >&2
  exit 1
fi

# Make the new build usable without a logout, only after the app signature
# passes. An unavailable desktop session must not fail the installation.
# Each step is recorded with a fixed word in one line of the installer log
# (#277); the installation still succeeds, as the files are in place.
_titiq_setup_session() {
  _titiq_session=none
  _titiq_Converter=not-run
  _titiq_Renderer=not-run
  _titiq_registration=not-run
  _titiq_start=not-run
  _titiq_console_user=$(/usr/bin/stat -f%Su /dev/console 2>/dev/null) || _titiq_console_user=''
  _titiq_console_uid=''
  if [ -n "$_titiq_console_user" ] && [ "$_titiq_console_user" != 'root' ] && \
     [ "$_titiq_console_user" != 'loginwindow' ]; then
    _titiq_console_uid=$(/usr/bin/id -u "$_titiq_console_user" 2>/dev/null) || _titiq_console_uid=''
  fi
  if [ -n "$_titiq_console_uid" ]; then
    _titiq_session=user
    # macOS loads LaunchAgents at login. Load the converter and the renderer
    # into the running session. On an upgrade they are loaded already, and
    # launchd keeps the definition it loaded (bootstrap fails): unload them
    # first, so that the new definition (ProcessType and the like) applies
    # without a new login. bootout also stops the job's process, which the
    # preflight part above has stopped already.
    for _titiq_agent in Converter Renderer; do
      _titiq_label="@@@MAC_BUNDLE_ID_PREFIX@@@.$_titiq_agent"
      _titiq_target="gui/$_titiq_console_uid/$_titiq_label"
      /bin/launchctl bootout "$_titiq_target" >/dev/null 2>&1 || true
      # The unload can still be finishing: wait until launchd no longer knows
      # the job (at most 10 s), then load it, trying again for 5 s.
      _titiq_try=0
      while /bin/launchctl print "$_titiq_target" >/dev/null 2>&1 &&
            [ "$_titiq_try" -lt 20 ]; do
        _titiq_try=$((_titiq_try + 1))
        /bin/sleep 0.5
      done
      _titiq_try=0
      _titiq_loaded=loaded
      until /bin/launchctl bootstrap "gui/$_titiq_console_uid" \
          "/Library/LaunchAgents/$_titiq_label.plist" >/dev/null 2>&1; do
        _titiq_try=$((_titiq_try + 1))
        if [ "$_titiq_try" -ge 10 ]; then
          # Not a failed installation: the files are in place and macOS loads
          # the job at the next login. Until then Japanese input does not
          # start, so say so in the installer log.
          echo "Titiq postinstall: could not load $_titiq_label; log out and in again to use Titiq" >&2
          _titiq_loaded=load-failed
          break
        fi
        /bin/sleep 0.5
      done
      eval "_titiq_$_titiq_agent=\$_titiq_loaded"
    done
    # Do not prompt or switch input sources during CLI installs or upgrades
    # where Titiq is already enabled (the executable checks this via TIS).
    if [ "${COMMAND_LINE_INSTALL:-}" != '1' ]; then
      _titiq_line=$(/usr/bin/sudo -u "$_titiq_console_user" \
        "$_titiq_app/Contents/MacOS/@@@MAC_PRODUCT_NAME@@@" --register_input_source 2>/dev/null)
      _titiq_status=$?
      # Record only one line with the fields of RegistrationResult::Line()
      # (input_source_registration.mm), in its order; each value is the word
      # that code chose. postflight_titiq_session_test.zsh compares the two.
      if printf '%s\n' "$_titiq_line" | /usr/bin/grep -Eqx \
          'register=[a-z-]+ id=[a-z-]+ listed=[a-z-]+ state=[a-z-]+ selectable=[a-z-]+ enable=[a-z-]+ select=[a-z-]+' &&
         [ "$(printf '%s\n' "$_titiq_line" | /usr/bin/wc -l | /usr/bin/tr -d ' ')" = 1 ]; then
        _titiq_registration="status=$_titiq_status $_titiq_line"
      else
        _titiq_registration="status=$_titiq_status output=invalid"
      fi
    else
      _titiq_registration=command-line
    fi
    # Until the next login, macOS does not start an input method that was
    # not installed at login, also not again after the upgrade above stopped
    # it: start it here, for GUI and CLI installs alike. This prompts for
    # nothing and starts the new build at once.
    if /bin/launchctl asuser "$_titiq_console_uid" \
        /usr/bin/sudo -u "$_titiq_console_user" \
        /usr/bin/open -g "$_titiq_app" >/dev/null 2>&1; then
      _titiq_start=ok
    else
      _titiq_start=failed
    fi
  fi
  echo "Titiq postinstall: session=$_titiq_session converter=$_titiq_Converter" \
    "renderer=$_titiq_Renderer registration=($_titiq_registration) start=$_titiq_start"
}
_titiq_setup_session
exit 0
