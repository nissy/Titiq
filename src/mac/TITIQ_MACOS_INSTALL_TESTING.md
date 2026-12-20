# Titiq macOS installer: isolated regression tests

The OSS macOS package has two installation gates. A normal guarded build is
**not installable**; an explicitly opted-in build uses the release preinstall
script. Both use [Titiq's own installation paths and identifiers](../../docs/about_branding.md#titiq-branding)
so that Titiq can coexist with Mozc.

## Regression test

From the repository root, run:

```sh
python3 src/mac/preflight_titiq_release_test.py
```

Expected: `TITIQ_PREFLIGHT_FIXTURES=<n>/<n>`, every case passed, and exit status 0.

The test reads `src/version.bzl` and
`src/mac/preflight_titiq_release.sh`. Each case makes its **own temporary**
filesystem tree and runs **a transformed copy** of the preinstall script with
fake `pkgutil` and `PlistBuddy` executables. It does not require root or Bazel.
It never runs the unmodified preinstall on the host. The test aborts if
expected hard-coded paths or tool replacements cannot be recognized.

The cases cover clean install, valid orphan receipts, version/downgrade
refusal (including version `0`), wrong receipt identity/volume/location,
residual apps, LaunchAgents and other installed files, an applications folder
the uninstaller kept with the user's files (#311), symlinks, unreadable
receipts, installed-app consistency and non-root installation targets.

To save machine-readable results without modifying the repository:

```sh
python3 src/mac/preflight_titiq_release_test.py \
  --report /tmp/titiq_preinstall_fixture_results.json
```

**Coverage boundary:** these are synthetic preinstall decision tests, not a
replacement for macOS `pkgbuild`/`productbuild`, codesign verification, UI/TIS
checks or an actual PackageKit reinstall. They do not test the separate
postinstall legacy renderer cleanup.

## Release build safety

The Bazel rule in `src/mac/BUILD.bazel` chooses
`src/mac/preflight_titiq_stage1.sh` for ordinary OSS builds. This blocks
installation. Only an explicit `--config=oss_macos` plus
`--define=TITIQ_INSTALLABLE=1` selects
`src/mac/preflight_titiq_release.sh`. Always inspect the **packaged**
preinstall script and package receipt version before distributing a new PKG.

Titiq's own names (from `src/config.bzl`, see `docs/about_branding.md`):

- App: `/Library/Input Methods/Titiq.app`
- App bundle ID: `io.github.nissy.inputmethod.Titiq`
- Package receipt: `io.github.nissy.pkg.Titiq`
- Uninstaller: `/Applications/Titiq/UninstallTitiq.app`

The uninstaller (`Uninstaller/Uninstall.swift`, #311) asks for administrator
rights before it changes anything, then removes the login item and only what
the package installed: the app, the two LaunchAgents, and in
`/Applications/Titiq` the `ConfigDialog.app` and `DictionaryTool.app` links,
`.localized/en.strings` and `ja.strings`, and last the uninstaller itself.
When anything is not as installed (another kind of file, another link, bundle
ID, label or text) or cannot be read, it changes nothing and reports the
error; so does a login item it could not remove. Login items that cannot be
read (the API is deprecated) do not stop it: the item would start nothing
once the app is gone (#297 checks this on the target macOS).
`/Applications/Titiq` and its `.localized` folder go only when nothing else
is left in them, so files the user put there stay, and the preinstall then
allows a fresh installation. It reports success only when the files are seen
gone afterwards, and the login item, where it can be read, too; the
uninstaller goes only after the rest did, so a removal that did not finish
can be run again. `uninstall_test` checks this on a temporary folder;
`check_package_names_test.py` holds the uninstaller, the preinstall and the
package check to the same items. The real removal as root is left for the
package check (#297).

A first installation, one that finds no `Titiq.app`, ends with a required
logout (`src/mac/installer/distribution.xml`): in the throwaway VM, Hiragana
was sometimes selected while the first keys still gave Latin letters, for a
reason not yet known (#221). An upgrade asks for none, and neither
does installing again before that logout. The command-line
installer only reports the logout. In both cases the postinstall loads the converter
and renderer LaunchAgents into the running session, registers the input
source after a GUI install and starts `Titiq.app`: until the next login, macOS
does not start an input method that was not installed at login, also not
again after an upgrade stopped it. The VM check (`docs/titiq_vm.md`) types in
a new login session after a first installation, and without one after an
upgrade.
