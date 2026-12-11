# Titiq OSS-only postinstall tail. Appended after upstream postflight.sh.
# Remove only the known non-packaged arm64 fastbuild renderer_style.inc left by
# earlier development builds. Keep the app path and its IME registration.
# Quarantine first; verify the actual installed app signature before committing.

_titiq_app='/Library/Input Methods/@@@MAC_PRODUCT_NAME@@@.app'
_titiq_renderer="$_titiq_app/Contents/Resources/@@@MAC_PRODUCT_NAME@@@Renderer.app"
_titiq_res="$_titiq_renderer/Contents/Resources"
_titiq_old_tag='darwin_arm64-fastbuild-macos-arm64-min12.0-ST-fea79f7fcfbc'
_titiq_old_dir="$_titiq_res/bazel-out/$_titiq_old_tag"
_titiq_old_file="$_titiq_old_dir/bin/renderer/renderer_style.inc"

if [ -e "$_titiq_old_file" ] || [ -L "$_titiq_old_file" ]; then
  # Do not follow symlinks anywhere along a root-operated removal path.
  for _titiq_path in \
    "$_titiq_app" "$_titiq_app/Contents" \
    "$_titiq_app/Contents/Resources" "$_titiq_renderer" \
    "$_titiq_renderer/Contents" "$_titiq_res" \
    "$_titiq_res/bazel-out" "$_titiq_old_dir" \
    "$_titiq_old_dir/bin" "$_titiq_old_dir/bin/renderer"; do
    if [ -L "$_titiq_path" ] || [ ! -d "$_titiq_path" ]; then
      echo "Titiq postinstall: unexpected directory or symlink: $_titiq_path" >&2
      exit 1
    fi
  done
  if [ ! -f "$_titiq_old_file" ] || [ -L "$_titiq_old_file" ]; then
    echo 'Titiq postinstall: unexpected stale file type' >&2
    exit 1
  fi

  _titiq_renderer_id=$(/usr/libexec/PlistBuddy \
    -c 'Print :CFBundleIdentifier' \
    "$_titiq_renderer/Contents/Info.plist" 2>/dev/null) || exit 1
  if [ "$_titiq_renderer_id" != '@@@MAC_BUNDLE_ID_PREFIX@@@.Renderer' ]; then
    echo 'Titiq postinstall: renderer identifier mismatch' >&2
    exit 1
  fi

  # A legitimately signed future payload can include this file. Do nothing
  # in that case, and check the enclosing app at the end as usual.
  if ! /usr/bin/codesign --verify --deep --strict "$_titiq_app" >/dev/null 2>&1; then
    # Fail closed on any unexpected additional contents within the legacy tag.
    _titiq_actual_tree=$(/usr/bin/find "$_titiq_old_dir" -print | /usr/bin/sort) || exit 1
    _titiq_expected_tree=$(/usr/bin/printf '%s\n' \
      "$_titiq_old_dir" "$_titiq_old_dir/bin" \
      "$_titiq_old_dir/bin/renderer" "$_titiq_old_file" | /usr/bin/sort)
    if [ "$_titiq_actual_tree" != "$_titiq_expected_tree" ]; then
      echo 'Titiq postinstall: unexpected contents in legacy build directory' >&2
      exit 1
    fi

    _titiq_quarantine_dir=$(/usr/bin/mktemp -d '/private/tmp/titiq-renderer-cleanup.XXXXXXXX') || exit 1
    _titiq_quarantine_file="$_titiq_quarantine_dir/renderer_style.inc"
    _titiq_recovery_pending=yes

    _titiq_restore_on_exit() {
      if [ "$_titiq_recovery_pending" = yes ]; then
        if [ -f "$_titiq_quarantine_file" ] && [ ! -L "$_titiq_quarantine_file" ]; then
          if [ -e "$_titiq_old_file" ] || [ -L "$_titiq_old_file" ]; then
            echo 'Titiq postinstall: CRITICAL: cannot restore stale file; destination occupied' >&2
          elif /bin/mkdir -p "$_titiq_old_dir/bin/renderer" && \
              /bin/mv "$_titiq_quarantine_file" "$_titiq_old_file"; then
            echo 'Titiq postinstall: signature not recovered; legacy file restored' >&2
          else
            echo "Titiq postinstall: CRITICAL: restore failed; quarantined file at $_titiq_quarantine_file" >&2
          fi
        elif [ ! -f "$_titiq_old_file" ]; then
          echo 'Titiq postinstall: CRITICAL: stale file missing from both locations' >&2
        fi
      fi
      /bin/rmdir "$_titiq_quarantine_dir" 2>/dev/null || true
    }

    # Restoration applies to command failures and interrupted execution.
    trap '_titiq_restore_on_exit' 0
    trap 'exit 1' 1 2 3 15

    /bin/mv "$_titiq_old_file" "$_titiq_quarantine_file" || exit 1
    /bin/rmdir "$_titiq_old_dir/bin/renderer" || exit 1
    /bin/rmdir "$_titiq_old_dir/bin" || exit 1
    /bin/rmdir "$_titiq_old_dir" || exit 1

    # The signature outcome, not codesign's diagnostic text, is authoritative.
    # Verify the entire installed app, including the nested renderer.
    if ! /usr/bin/codesign --verify --deep --strict "$_titiq_app"; then
      echo 'Titiq postinstall: signature still invalid after quarantine' >&2
      exit 1
    fi

    # Installed app is valid without the legacy file; commit the migration.
    _titiq_recovery_pending=no
    trap - 0 1 2 3 15
    /bin/rm "$_titiq_quarantine_file" || exit 1
    /bin/rmdir "$_titiq_quarantine_dir" || exit 1
    echo 'Titiq postinstall: one known legacy renderer resource removed; signature valid'
  fi
fi

# Zenz files of earlier versions that this version no longer ships. The
# Installer keeps files that the new payload lacks, and they break the app's
# signature. Remove exactly these, only as regular files, never through a
# symlink.
_titiq_zenz="$_titiq_app/Contents/Resources/ZenzRuntime"
if [ -d "$_titiq_zenz" ] && [ ! -L "$_titiq_zenz" ] && \
   [ ! -L "$_titiq_app" ] && [ ! -L "$_titiq_app/Contents" ] && \
   [ ! -L "$_titiq_app/Contents/Resources" ]; then
  for _titiq_stale in llama-server mozc_zenz_guard BUILD-CONTRACT.txt; do
    for _titiq_stale_path in "$_titiq_zenz/$_titiq_stale" "$_titiq_zenz/._$_titiq_stale"; do
      if [ -L "$_titiq_stale_path" ]; then
        echo "Titiq postinstall: unexpected symlink: $_titiq_stale_path" >&2
        exit 1
      fi
      if [ -f "$_titiq_stale_path" ]; then
        /bin/rm "$_titiq_stale_path" || exit 1
        echo "Titiq postinstall: removed $_titiq_stale_path of an earlier version"
      fi
    done
  done
fi

# Do not report a successful install if any other stale content breaks signing.
if ! /usr/bin/codesign --verify --deep --strict "$_titiq_app"; then
  echo 'Titiq postinstall: installed @@@MAC_PRODUCT_NAME@@@.app failed codesign verification' >&2
  exit 1
fi

# Make the new build usable without a logout, only after the app signature
# passes. An unavailable desktop session must not fail the installation.
_titiq_console_user=$(/usr/bin/stat -f%Su /dev/console 2>/dev/null) || _titiq_console_user=''
if [ -n "$_titiq_console_user" ] && [ "$_titiq_console_user" != 'root' ] && \
   [ "$_titiq_console_user" != 'loginwindow' ]; then
  _titiq_console_uid=$(/usr/bin/id -u "$_titiq_console_user" 2>/dev/null) || _titiq_console_uid=''
  if [ -n "$_titiq_console_uid" ]; then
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
      until /bin/launchctl bootstrap "gui/$_titiq_console_uid" \
          "/Library/LaunchAgents/$_titiq_label.plist" >/dev/null 2>&1; do
        _titiq_try=$((_titiq_try + 1))
        if [ "$_titiq_try" -ge 10 ]; then
          # Not a failed installation: the files are in place and macOS loads
          # the job at the next login. Until then Japanese input does not
          # start, so say so in the installer log.
          echo "Titiq postinstall: could not load $_titiq_label; log out and in again to use Titiq" >&2
          break
        fi
        /bin/sleep 0.5
      done
    done
    # Do not prompt or switch input sources during CLI installs or upgrades
    # where Titiq is already enabled (the executable checks this via TIS).
    if [ "${COMMAND_LINE_INSTALL:-}" != '1' ]; then
      /usr/bin/sudo -u "$_titiq_console_user" \
        "$_titiq_app/Contents/MacOS/@@@MAC_PRODUCT_NAME@@@" --register_input_source >/dev/null 2>&1 || true
    fi
    # Until the next login, macOS does not start an input method that was
    # not installed at login, also not again after the upgrade above stopped
    # it: start it here, for GUI and CLI installs alike. This prompts for
    # nothing and starts the new build at once.
    /bin/launchctl asuser "$_titiq_console_uid" \
      /usr/bin/sudo -u "$_titiq_console_user" \
      /usr/bin/open -g "$_titiq_app" >/dev/null 2>&1 || true
  fi
fi
exit 0
