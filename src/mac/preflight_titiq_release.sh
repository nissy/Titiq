#!/bin/sh
# Titiq OSS installable preflight. Selected only by explicit release build flag.
# No removal of app, bundles, dictionaries, input sources or preferences.
set -eu
PATH='/usr/bin:/bin:/usr/sbin:/sbin'
export PATH

_titiq_target='@@@TITIQ_INSTALL_VERSION@@@'
_titiq_pkg_id='@@@MAC_PKG_ID@@@'
_titiq_bundle_id='@@@MAC_BUNDLE_ID_PREFIX@@@'
_titiq_app='/Library/Input Methods/@@@MAC_PRODUCT_NAME@@@.app'
_titiq_uninstaller='/Applications/@@@MAC_PRODUCT_NAME@@@/Uninstall@@@MAC_PRODUCT_NAME@@@.app'

_titiq_fail() {
  echo "Titiq preinstall: BLOCKED: $*" >&2
  exit 1
}

_titiq_valid_pkg_version() {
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

_titiq_not_newer() {
  /usr/bin/awk -v installed="$1" -v target="$2" 'BEGIN {
    if (split(installed, a, /[.]/) != 3 || split(target, b, /[.]/) != 3) exit 1
    for (i = 1; i <= 3; i++) {
      if (a[i] + 0 > b[i] + 0) exit 1
      if (a[i] + 0 < b[i] + 0) exit 0
    }
    exit 0
  }'
}

_titiq_read_plist() {
  /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null
}

# Distribution declares rootVolumeOnly; ensure package scripts cannot target a
# different volume while inspecting/modifying the running system's input method.
[ "${3:-}" = / ] || _titiq_fail 'installation target must be the running system root'
_titiq_valid_pkg_version "$_titiq_target" || _titiq_fail 'invalid embedded target version'

# Reject unexpected filesystem objects and symlink redirection, before even a
# read of the installed app's plist as the root-running installer.
for _titiq_parent in '/Library' '/Library/Input Methods' '/Library/LaunchAgents' '/Applications' '/Applications/@@@MAC_PRODUCT_NAME@@@' '/Applications/@@@MAC_PRODUCT_NAME@@@/.localized'; do
  if [ -L "$_titiq_parent" ]; then
    _titiq_fail "unexpected symlink: $_titiq_parent"
  fi
  if [ -e "$_titiq_parent" ] && [ ! -d "$_titiq_parent" ]; then
    _titiq_fail "unexpected non-directory: $_titiq_parent"
  fi
done
for _titiq_path in "$_titiq_app" "$_titiq_uninstaller"; do
  if [ -L "$_titiq_path" ]; then
    _titiq_fail "unexpected app symlink: $_titiq_path"
  fi
  if [ -e "$_titiq_path" ] && [ ! -d "$_titiq_path" ]; then
    _titiq_fail "unexpected app path type: $_titiq_path"
  fi
done

# A receipt is package metadata, NOT proof that its bundle was actually updated:
# an installer can skip a component and still advance the receipt.
_titiq_receipt=''
if _titiq_receipt_info=$(/usr/sbin/pkgutil --pkg-info "$_titiq_pkg_id" 2>/dev/null); then
  _titiq_receipt=$(printf '%s\n' "$_titiq_receipt_info" | /usr/bin/awk '
    /^version: / { n++; v=$2 }
    END { if (n == 1) print v }
  ')
  [ -n "$_titiq_receipt" ] || _titiq_fail 'unparseable existing package receipt'
else
  _titiq_known_receipts=$(/usr/sbin/pkgutil --pkgs 2>/dev/null) || _titiq_fail 'cannot enumerate package receipts'
  if printf '%s\n' "$_titiq_known_receipts" | /usr/bin/grep -Fqx "$_titiq_pkg_id"; then
    _titiq_fail 'package receipt exists but cannot be read'
  fi
fi

if [ -n "$_titiq_receipt" ]; then
  _titiq_valid_pkg_version "$_titiq_receipt" || _titiq_fail "unknown receipt version: $_titiq_receipt"
  _titiq_not_newer "$_titiq_receipt" "$_titiq_target" || \
    _titiq_fail "downgrade refused (receipt $_titiq_receipt > package $_titiq_target)"
fi

if [ ! -d "$_titiq_app" ]; then
  # The official Titiq uninstaller removes application files but historically
  # leaves the package receipt.  A valid receipt alone must not make a fresh
  # installation impossible.  Fail closed if any installed payload remains.
  [ ! -e "$_titiq_uninstaller" ] || _titiq_fail 'uninstaller exists without the main app'
  # The uninstaller keeps the applications folder when the user left
  # something in it (#311), so refuse only what the package installs there.
  # The list is the one in Uninstaller/Uninstall.swift; change both together.
  for _titiq_item in ConfigDialog.app DictionaryTool.app .localized/en.strings .localized/ja.strings; do
    _titiq_item="${_titiq_uninstaller%/*}/$_titiq_item"
    if [ -e "$_titiq_item" ] || [ -L "$_titiq_item" ]; then
      _titiq_fail "installed file remains without the main app: $_titiq_item"
    fi
  done
  for _titiq_agent in \
    '/Library/LaunchAgents/@@@MAC_BUNDLE_ID_PREFIX@@@.Converter.plist' \
    '/Library/LaunchAgents/@@@MAC_BUNDLE_ID_PREFIX@@@.Renderer.plist'; do
    if [ -e "$_titiq_agent" ] || [ -L "$_titiq_agent" ]; then
      _titiq_fail "launch agent remains without the main app: $_titiq_agent"
    fi
  done
  if [ -n "$_titiq_receipt" ]; then
    # Only recover the exact root-volume receipt for our own package.  The
    # version/downgrade policy above still applies.  Do not call --forget:
    # Installer will update the receipt after successful installation.
    printf '%s\n' "$_titiq_receipt_info" | /usr/bin/awk '
      /^package-id: / { ids++; if ($2 != "@@@MAC_PKG_ID@@@" || NF != 2) bad=1 }
      /^volume: / { volumes++; if ($2 != "/" || NF != 2) bad=1 }
      /^location: / { locations++; if ($2 != "/" || NF != 2) bad=1 }
      END { if (ids != 1 || volumes != 1 || locations != 1 || bad) exit 1 }
    ' || _titiq_fail 'unexpected orphan receipt identity, volume or location'
    echo "Titiq preinstall: ALLOW installation over verified orphan receipt $_titiq_receipt -> $_titiq_target"
  else
    echo "Titiq preinstall: ALLOW clean installation of $_titiq_target"
  fi
  exit 0
fi

_titiq_plist="$_titiq_app/Contents/Info.plist"
[ -f "$_titiq_plist" ] && [ ! -L "$_titiq_plist" ] || _titiq_fail 'main bundle Info.plist missing or a symlink'
_titiq_current_id=$(_titiq_read_plist "$_titiq_plist" CFBundleIdentifier) || _titiq_fail 'cannot read bundle ID'
[ "$_titiq_current_id" = "$_titiq_bundle_id" ] || _titiq_fail "unexpected bundle identifier: $_titiq_current_id"
_titiq_current_executable=$(_titiq_read_plist "$_titiq_plist" CFBundleExecutable) || _titiq_fail 'cannot read bundle executable'
[ "$_titiq_current_executable" = '@@@MAC_PRODUCT_NAME@@@' ] || _titiq_fail 'unexpected bundle executable name'
_titiq_current_short=$(_titiq_read_plist "$_titiq_plist" CFBundleShortVersionString) || _titiq_fail 'cannot read current short version'
_titiq_current_build=$(_titiq_read_plist "$_titiq_plist" CFBundleVersion) || _titiq_fail 'cannot read current build version'

if [ -d "$_titiq_uninstaller" ]; then
  _titiq_uninstaller_plist="$_titiq_uninstaller/Contents/Info.plist"
  [ -f "$_titiq_uninstaller_plist" ] && [ ! -L "$_titiq_uninstaller_plist" ] || \
    _titiq_fail 'uninstaller Info.plist missing or a symlink'
  _titiq_uninstaller_id=$(_titiq_read_plist "$_titiq_uninstaller_plist" CFBundleIdentifier) || \
    _titiq_fail 'cannot read uninstaller bundle ID'
  [ "$_titiq_uninstaller_id" = '@@@MAC_BUNDLE_ID_PREFIX@@@.Uninstall@@@MAC_PRODUCT_NAME@@@' ] || \
    _titiq_fail 'unexpected uninstaller bundle ID'
  _titiq_uninstaller_executable=$(_titiq_read_plist "$_titiq_uninstaller_plist" CFBundleExecutable) || \
    _titiq_fail 'cannot read uninstaller executable'
  [ "$_titiq_uninstaller_executable" = 'Uninstall@@@MAC_PRODUCT_NAME@@@' ] || _titiq_fail 'unexpected uninstaller executable name'
fi

_titiq_valid_pkg_version "$_titiq_current_build" || \
  _titiq_fail "unsupported existing app version: $_titiq_current_build"
_titiq_derived_short=$(printf '%s\n' "$_titiq_current_build" | /usr/bin/awk -F. '{ printf "%d.%d.%d", ($1 - 100), $2, $3 }')
[ "$_titiq_current_short" = "$_titiq_derived_short" ] || \
  _titiq_fail 'installed application short/build versions disagree'
[ -n "$_titiq_receipt" ] && [ "$_titiq_receipt" != 0 ] || \
  _titiq_fail 'Titiq app exists without a current-format package receipt'
_titiq_not_newer "$_titiq_current_build" "$_titiq_target" || \
  _titiq_fail "downgrade refused (app $_titiq_current_build > package $_titiq_target)"


echo "Titiq preinstall: ALLOW same-path version $_titiq_current_build -> $_titiq_target"
exit 0
