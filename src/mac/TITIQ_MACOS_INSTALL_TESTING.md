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

Expected: `TITIQ_PREFLIGHT_FIXTURES=27/27` and exit status 0.

The test reads `src/version.bzl` and
`src/mac/preflight_titiq_release.sh`. Each case makes its **own temporary**
filesystem tree and runs **a transformed copy** of the preinstall script with
fake `pkgutil` and `PlistBuddy` executables. It does not require root or Bazel.
It never runs the unmodified preinstall on the host. The test aborts if
expected hard-coded paths or tool replacements cannot be recognized.

The 27 cases cover clean install, valid orphan receipts, version/downgrade
refusal (including version `0`), wrong receipt identity/volume/location,
residual app directories and LaunchAgents, symlinks, unreadable receipts,
installed-app consistency and non-root installation targets.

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

The installer does not ask for a logout. Its postinstall loads the converter
and renderer LaunchAgents into the running session, registers the input
source after a GUI install and starts `Titiq.app`: until the next login, macOS
does not start an input method that was not installed at login, also not
again after an upgrade stopped it. The VM check
(`docs/titiq_vm.md`) types after a fresh install and after an upgrade
without a new login session. If `Hiragana (Titiq)` still does not appear in
the input source menu after a fresh install, log out and back in.
