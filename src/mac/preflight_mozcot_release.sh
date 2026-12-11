#!/bin/sh
# Mozcot OSS installable preflight. Selected only by explicit release build flag.
# No removal of app, bundles, dictionaries, input sources or preferences.
set -eu
PATH='/usr/bin:/bin:/usr/sbin:/sbin'
export PATH

_mozcot_target='@@@MOZCOT_INSTALL_VERSION@@@'
_mozcot_pkg_id='@@@MAC_PKG_ID@@@'
_mozcot_bundle_id='@@@MAC_BUNDLE_ID_PREFIX@@@'
_mozcot_app='/Library/Input Methods/@@@MAC_PRODUCT_NAME@@@.app'
_mozcot_uninstaller='/Applications/@@@MAC_PRODUCT_NAME@@@/Uninstall@@@MAC_PRODUCT_NAME@@@.app'

_mozcot_fail() {
  echo "Mozcot preinstall: BLOCKED: $*" >&2
  exit 1
}

_mozcot_valid_pkg_version() {
  printf '%s\n' "$1" | /usr/bin/awk -F. '
    NF != 3 { exit 1 }
    {
      for (i = 1; i <= 3; i++) {
        if ($i !~ /^[0-9]+$/ || length($i) > 3) exit 1
        if (length($i) > 1 && substr($i, 1, 1) == "0") exit 1
      }
      if (($1 + 0) < 100 || ($1 + 0) > 199 || ($2 + 0) > 99 || ($3 + 0) > 99) exit 1
    }'
}

_mozcot_not_newer() {
  /usr/bin/awk -v installed="$1" -v target="$2" 'BEGIN {
    if (split(installed, a, /[.]/) != 3 || split(target, b, /[.]/) != 3) exit 1
    for (i = 1; i <= 3; i++) {
      if (a[i] + 0 > b[i] + 0) exit 1
      if (a[i] + 0 < b[i] + 0) exit 0
    }
    exit 0
  }'
}

_mozcot_read_plist() {
  /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null
}

# Distribution declares rootVolumeOnly; ensure package scripts cannot target a
# different volume while inspecting/modifying the running system's input method.
[ "${3:-}" = / ] || _mozcot_fail 'installation target must be the running system root'
_mozcot_valid_pkg_version "$_mozcot_target" || _mozcot_fail 'invalid embedded target version'

# Reject unexpected filesystem objects and symlink redirection, before even a
# read of the installed app's plist as the root-running installer.
for _mozcot_parent in '/Library' '/Library/Input Methods' '/Library/LaunchAgents' '/Applications' '/Applications/@@@MAC_PRODUCT_NAME@@@'; do
  if [ -L "$_mozcot_parent" ]; then
    _mozcot_fail "unexpected symlink: $_mozcot_parent"
  fi
  if [ -e "$_mozcot_parent" ] && [ ! -d "$_mozcot_parent" ]; then
    _mozcot_fail "unexpected non-directory: $_mozcot_parent"
  fi
done
for _mozcot_path in "$_mozcot_app" "$_mozcot_uninstaller"; do
  if [ -L "$_mozcot_path" ]; then
    _mozcot_fail "unexpected app symlink: $_mozcot_path"
  fi
  if [ -e "$_mozcot_path" ] && [ ! -d "$_mozcot_path" ]; then
    _mozcot_fail "unexpected app path type: $_mozcot_path"
  fi
done

# A receipt is package metadata, NOT proof that its bundle was actually updated.
# This is important for the historical skipped-component incident, when the
# receipt had advanced to 100.7.7 but the app was still Mozc 3.33.6153.
_mozcot_receipt=''
if _mozcot_receipt_info=$(/usr/sbin/pkgutil --pkg-info "$_mozcot_pkg_id" 2>/dev/null); then
  _mozcot_receipt=$(printf '%s\n' "$_mozcot_receipt_info" | /usr/bin/awk '
    /^version: / { n++; v=$2 }
    END { if (n == 1) print v }
  ')
  [ -n "$_mozcot_receipt" ] || _mozcot_fail 'unparseable existing package receipt'
else
  _mozcot_known_receipts=$(/usr/sbin/pkgutil --pkgs 2>/dev/null) || _mozcot_fail 'cannot enumerate package receipts'
  if printf '%s\n' "$_mozcot_known_receipts" | /usr/bin/grep -Fqx "$_mozcot_pkg_id"; then
    _mozcot_fail 'package receipt exists but cannot be read'
  fi
fi

if [ -n "$_mozcot_receipt" ]; then
  _mozcot_valid_pkg_version "$_mozcot_receipt" || _mozcot_fail "unknown receipt version: $_mozcot_receipt"
  _mozcot_not_newer "$_mozcot_receipt" "$_mozcot_target" || \
    _mozcot_fail "downgrade refused (receipt $_mozcot_receipt > package $_mozcot_target)"
fi

if [ ! -d "$_mozcot_app" ]; then
  # The official Mozcot uninstaller removes application files but historically
  # leaves the package receipt.  A valid receipt alone must not make a fresh
  # installation impossible.  Fail closed if any installed payload remains.
  [ ! -e "$_mozcot_uninstaller" ] || _mozcot_fail 'uninstaller exists without the main app'
  [ ! -e '/Applications/@@@MAC_PRODUCT_NAME@@@' ] || _mozcot_fail 'applications directory remains without the main app'
  for _mozcot_agent in \
    '/Library/LaunchAgents/@@@MAC_BUNDLE_ID_PREFIX@@@.Converter.plist' \
    '/Library/LaunchAgents/@@@MAC_BUNDLE_ID_PREFIX@@@.Renderer.plist'; do
    if [ -e "$_mozcot_agent" ] || [ -L "$_mozcot_agent" ]; then
      _mozcot_fail "launch agent remains without the main app: $_mozcot_agent"
    fi
  done
  if [ -n "$_mozcot_receipt" ]; then
    # Only recover the exact root-volume receipt for our own package.  The
    # version/downgrade policy above still applies.  Do not call --forget:
    # Installer will update the receipt after successful installation.
    printf '%s\n' "$_mozcot_receipt_info" | /usr/bin/awk '
      /^package-id: / { ids++; if ($2 != "@@@MAC_PKG_ID@@@" || NF != 2) bad=1 }
      /^volume: / { volumes++; if ($2 != "/" || NF != 2) bad=1 }
      /^location: / { locations++; if ($2 != "/" || NF != 2) bad=1 }
      END { if (ids != 1 || volumes != 1 || locations != 1 || bad) exit 1 }
    ' || _mozcot_fail 'unexpected orphan receipt identity, volume or location'
    echo "Mozcot preinstall: ALLOW installation over verified orphan receipt $_mozcot_receipt -> $_mozcot_target"
  else
    echo "Mozcot preinstall: ALLOW clean installation of $_mozcot_target"
  fi
  exit 0
fi

_mozcot_plist="$_mozcot_app/Contents/Info.plist"
[ -f "$_mozcot_plist" ] && [ ! -L "$_mozcot_plist" ] || _mozcot_fail 'main bundle Info.plist missing or a symlink'
_mozcot_current_id=$(_mozcot_read_plist "$_mozcot_plist" CFBundleIdentifier) || _mozcot_fail 'cannot read bundle ID'
[ "$_mozcot_current_id" = "$_mozcot_bundle_id" ] || _mozcot_fail "unexpected bundle identifier: $_mozcot_current_id"
_mozcot_current_executable=$(_mozcot_read_plist "$_mozcot_plist" CFBundleExecutable) || _mozcot_fail 'cannot read bundle executable'
[ "$_mozcot_current_executable" = '@@@MAC_PRODUCT_NAME@@@' ] || _mozcot_fail 'unexpected bundle executable name'
_mozcot_current_short=$(_mozcot_read_plist "$_mozcot_plist" CFBundleShortVersionString) || _mozcot_fail 'cannot read current short version'
_mozcot_current_build=$(_mozcot_read_plist "$_mozcot_plist" CFBundleVersion) || _mozcot_fail 'cannot read current build version'

if [ -d "$_mozcot_uninstaller" ]; then
  _mozcot_uninstaller_plist="$_mozcot_uninstaller/Contents/Info.plist"
  [ -f "$_mozcot_uninstaller_plist" ] && [ ! -L "$_mozcot_uninstaller_plist" ] || \
    _mozcot_fail 'uninstaller Info.plist missing or a symlink'
  _mozcot_uninstaller_id=$(_mozcot_read_plist "$_mozcot_uninstaller_plist" CFBundleIdentifier) || \
    _mozcot_fail 'cannot read uninstaller bundle ID'
  [ "$_mozcot_uninstaller_id" = '@@@MAC_BUNDLE_ID_PREFIX@@@.Uninstall@@@MAC_PRODUCT_NAME@@@' ] || \
    _mozcot_fail 'unexpected uninstaller bundle ID'
  _mozcot_uninstaller_executable=$(_mozcot_read_plist "$_mozcot_uninstaller_plist" CFBundleExecutable) || \
    _mozcot_fail 'cannot read uninstaller executable'
  [ "$_mozcot_uninstaller_executable" = 'Uninstall@@@MAC_PRODUCT_NAME@@@' ] || _mozcot_fail 'unexpected uninstaller executable name'
fi

# The original Mozc -> Mozcot numbering transition has a known, audited
# predecessor. Do not accept arbitrary 3.x builds as if they were older.
if [ "$_mozcot_current_short" = '3.33.6153' ] && \
   { [ "$_mozcot_current_build" = '3.33.6153.101' ] || \
     [ "$_mozcot_current_build" = '3.33.6153' ]; }; then
  [ -n "$_mozcot_receipt" ] || _mozcot_fail 'legacy app without a recognized package receipt'
  echo "Mozcot preinstall: ALLOW audited legacy Mozc 3.33.6153 migration to $_mozcot_target"
  exit 0
fi

_mozcot_valid_pkg_version "$_mozcot_current_build" || \
  _mozcot_fail "unsupported existing app version: $_mozcot_current_build"
_mozcot_derived_short=$(printf '%s\n' "$_mozcot_current_build" | /usr/bin/awk -F. '{ printf "%d.%d.%d", ($1 - 100), $2, $3 }')
[ "$_mozcot_current_short" = "$_mozcot_derived_short" ] || \
  _mozcot_fail 'installed application short/build versions disagree'
[ -n "$_mozcot_receipt" ] && [ "$_mozcot_receipt" != 0 ] || \
  _mozcot_fail 'Mozcot app exists without a current-format package receipt'
_mozcot_not_newer "$_mozcot_current_build" "$_mozcot_target" || \
  _mozcot_fail "downgrade refused (app $_mozcot_current_build > package $_mozcot_target)"


echo "Mozcot preinstall: ALLOW same-path version $_mozcot_current_build -> $_mozcot_target"
exit 0
